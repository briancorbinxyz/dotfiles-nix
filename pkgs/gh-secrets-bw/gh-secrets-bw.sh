#!/usr/bin/env bash
# gh-secrets-bw: a release's GitHub Actions secrets, from Bitwarden.
#
# Bitwarden is the only place a value is typed. This sets GitHub from it, and only once every
# value has been checked: nothing reaches GitHub while anything is wrong. A value never appears in
# an argument, an exported variable, a file left behind or the terminal; it goes to `gh secret
# set` and `gpg` on stdin or a file descriptor.
#
#   gh-secrets-bw keygen <project> [--repo R] [--name N] [--email E] [--folder F]
#                                                   a signing key, into Bitwarden
#   gh-secrets-bw check --repo OWNER/NAME [--ref R] what's wrong, and how to fix it (read only)
#   gh-secrets-bw envs  --repo OWNER/NAME [--ref R] the environments, tag rule and reviewer
#                                                   (repository secrets need none)
#   gh-secrets-bw sync  --repo OWNER/NAME [--ref R] [--dry-run]
#                                                   check, then set every secret and prove it
#   gh-secrets-bw import-key <project> <fingerprint> [--repo R] [--folder F]
#                                                   a key you already have, into Bitwarden
#   gh-secrets-bw send-key <project> [--repo R] [--folder F]   the project's public key to the keyservers
#   gh-secrets-bw keyserver <fingerprint>           whether the keyservers have a key
#   gh-secrets-bw revoke <project> [--repo R] [--folder F] [--yes]
#                                                   revoke the project's key for good, so keygen can replace it
#
# Each repository lists its secrets in .github/secrets.yml, read from GitHub (its default branch,
# or --ref): names and where Bitwarden keeps each value, never a value (README.md). Secrets go to
# environments (`environments:`), or to the repository itself (`repository:`), which every
# workflow on a branch of the repo can read. The repository is always the --repo given, never
# the folder this runs in.
#
# Bitwarden: `bw login` once, then `export BW_SESSION="$(bw unlock --raw)"` in the shell that
# runs this. Settings, each overridden by its flag: GH_SECRETS_BW_NAME and GH_SECRETS_BW_EMAIL,
# the signing key's user id; GH_SECRETS_BW_FOLDER, the Bitwarden folder ("release.secrets"),
# which a manifest's `folder:` overrides.
# jq programs are single-quoted on purpose: their $names are jq's, not the shell's.
# shellcheck disable=SC2016
set -euo pipefail

readonly PROG=gh-secrets-bw
readonly KEY_ALGO=rsa4096 # README.md: Central documents RSA; ed25519 is unconfirmed there
readonly KEY_EXPIRY=3y
readonly DEFAULT_FOLDER=${GH_SECRETS_BW_FOLDER:-release.secrets}
readonly KEY_HEADER="-----BEGIN PGP PRIVATE KEY BLOCK-----"
readonly KEY_FOOTER="-----END PGP PRIVATE KEY BLOCK-----"
# Short, as gpg-agent's socket must fit in 104 bytes on macOS.
readonly TMP_ROOT=${GH_SECRETS_BW_TMP:-/tmp}
readonly KEYS_OPENPGP=${GH_SECRETS_BW_KEYS_OPENPGP:-https://keys.openpgp.org}
readonly KEYS_UBUNTU=${GH_SECRETS_BW_KEYS_UBUNTU:-https://keyserver.ubuntu.com}
readonly WAIT_SECONDS=${GH_SECRETS_BW_POLL_SECONDS:-5}

if ((BASH_VERSINFO[0] < 4)); then
  echo "$PROG: needs bash 4 or later, not $BASH_VERSION (the Nix package brings its own)" >&2
  exit 2
fi

# Never inherited: gh would take its repository from it.
unset GH_REPO

# ---------------------------------------------------------------------------------------------
# Output

PROBLEMS=0
WARNINGS=0
PENDING=0

say() { printf '%s\n' "$*"; }
ok() { printf '  ok    %s\n' "$*"; }
note() { printf '  note  %s\n' "$*"; }
todo() {
  printf '  sync  %s\n' "$*"
  PENDING=$((PENDING + 1))
}
warn() {
  printf '  warn  %s\n' "$1"
  [[ -z ${2:-} ]] || printf '        fix: %s\n' "$2"
  WARNINGS=$((WARNINGS + 1))
}
# fail WHAT FIX: a problem, and exactly how to fix it.
fail() {
  printf '  FAIL  %s\n        fix: %s\n' "$1" "$2"
  PROBLEMS=$((PROBLEMS + 1))
}
die() {
  printf '%s: %s\n' "$PROG" "$*" >&2
  exit 1
}
usage() {
  cat >&2 <<EOF
usage:
  $PROG keygen <project> [--repo R] [--name N] [--email E] [--folder F]
  $PROG check --repo OWNER/NAME [--ref R]
  $PROG envs  --repo OWNER/NAME [--ref R]
  $PROG sync  --repo OWNER/NAME [--ref R] [--dry-run]
  $PROG import-key <project> <fingerprint> [--repo R] [--folder F]
  $PROG send-key <project> [--repo R] [--folder F]
  $PROG keyserver <fingerprint>
  $PROG revoke <project> [--repo R] [--folder F] [--yes]
EOF
  exit 2
}

# ---------------------------------------------------------------------------------------------
# Temporary gpg homes, wiped and removed on every way out

HOMES=()
NEW_HOME=

new_home() {
  NEW_HOME=$(mktemp -d "$TMP_ROOT/ghsbw.XXXXXX")
  chmod 700 "$NEW_HOME"
  HOMES+=("$NEW_HOME")
}

wipe_home() {
  local dir=$1 file size
  [[ -d $dir ]] || return 0
  GNUPGHOME=$dir gpgconf --homedir "$dir" --kill gpg-agent >/dev/null 2>&1 || true
  while IFS= read -r -d '' file; do
    size=$(wc -c <"$file" 2>/dev/null || echo 0)
    dd if=/dev/zero of="$file" bs=1024 count=$(((size + 1023) / 1024)) conv=notrunc 2>/dev/null || true
  done < <(find "$dir" -type f -print0 2>/dev/null)
  rm -rf "$dir"
}

cleanup() {
  local dir
  for dir in "${HOMES[@]+"${HOMES[@]}"}"; do
    wipe_home "$dir"
  done
  HOMES=()
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------------------------
# The tools, each given only what it needs: BW_SESSION goes to bw alone.

bw_() { bw --nointeraction "$@"; }
gh_() { env -u BW_SESSION -u GH_REPO gh "$@"; }
curl_() { env -u BW_SESSION curl --silent --show-error --max-time 30 "$@"; }
# gpg_ HOME ARGS: gpg in that home and no other, so ~/.gnupg is never read or written.
gpg_() {
  local home=$1
  shift
  env -u BW_SESSION GNUPGHOME="$home" gpg --homedir "$home" --batch --no-tty --quiet "$@"
}

need_tools() {
  local tool missing=()
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  ((${#missing[@]} == 0)) ||
    die "not on PATH: ${missing[*]} (the Nix package brings them: nix-rebuild)"
}

# capture VAR CMD...: CMD's stdout exactly, trailing newlines too (a plain $(...) drops them).
capture() {
  local -n _out=$1
  shift
  local _got
  _got=$(
    "$@"
    printf x
  ) || return
  _out=${_got%x}
}

# ---------------------------------------------------------------------------------------------
# Bitwarden

# Unlocked and synced, or it says what to run.
bw_ready() {
  local status state
  if ! status=$(bw_ status 2>/dev/null); then
    fail "Bitwarden's CLI didn't answer \`bw status\`" "run \`bw status\` and fix what it says"
    return 1
  fi
  state=$(printf '%s' "$status" | jq -r '.status // "unknown"')
  case $state in
  unlocked) ;;
  unauthenticated)
    fail "Bitwarden: not logged in" "bw login, then: export BW_SESSION=\"\$(bw unlock --raw)\""
    return 1
    ;;
  locked)
    fail "Bitwarden: the vault is locked, or BW_SESSION isn't set in this shell" \
      "export BW_SESSION=\"\$(bw unlock --raw)\", then run this again in the same shell"
    return 1
    ;;
  *)
    fail "Bitwarden: status \"$state\"" "bw login, then: export BW_SESSION=\"\$(bw unlock --raw)\""
    return 1
    ;;
  esac
  if ! bw_ sync >/dev/null 2>&1; then
    fail "Bitwarden: \`bw sync\` failed, so the vault may be out of date" \
      "run \`bw sync\` and fix what it says (a network problem, or log in again)"
    return 1
  fi
  ok "Bitwarden: unlocked and synced"
}

# folder_id NAME: the folder's id in FOLDER_ID, or empty.
FOLDER_ID=
folder_id() {
  local folders
  FOLDER_ID=
  folders=$(bw_ list folders --search "$1") || return 1
  FOLDER_ID=$(printf '%s' "$folders" | jq -r --arg n "$1" '[.[] | select(.name == $n)] | if length == 1 then .[0].id else "" end')
}

# The folder's items, values and all, in memory only.
ITEMS='[]'
load_items() {
  local folder=$1
  if ! folder_id "$folder"; then
    fail "Bitwarden: couldn't list folders" "run \`bw list folders\` and fix what it says"
    return 1
  fi
  if [[ -z $FOLDER_ID ]]; then
    fail "Bitwarden: no folder \"$folder\" (or more than one)" \
      "make one folder named exactly \"$folder\" in Bitwarden and move the release items into it"
    return 1
  fi
  if ! capture ITEMS bw_ list items --folderid "$FOLDER_ID"; then
    fail "Bitwarden: couldn't list the items in \"$folder\"" "run \`bw list items --folderid $FOLDER_ID\` and fix what it says"
    return 1
  fi
}

# The value of an item's field, from a JSON list of items on stdin. Prints a status line (ok,
# missing-item, duplicate-item, missing-field, duplicate-field), then the value exactly.
readonly JQ_RESOLVE='
  [.[] | select(.name == $item)] as $m
  | if ($m | length) == 0 then "missing-item\n"
    elif ($m | length) > 1 then "duplicate-item\n"
    else $m[0] as $i
      | if $field == "notes" then ($i.notes // "") as $v | "ok\n" + $v
        elif $field == "login.username" then "ok\n" + ($i.login.username // "")
        elif $field == "login.password" then "ok\n" + ($i.login.password // "")
        else [($i.fields // [])[] | select(.name == $field)] as $f
          | if ($f | length) == 0 then "missing-field\n"
            elif ($f | length) > 1 then "duplicate-field\n"
            else "ok\n" + (($f[0].value // "") | tostring) end
        end
    end'

RESOLVED=
RESOLVE_STATUS=
# resolve JSON ITEM FIELD: RESOLVE_STATUS and RESOLVED (the value). JSON goes to jq on stdin.
resolve() {
  local json=$1 out
  capture out jq -j --arg item "$2" --arg field "$3" "$JQ_RESOLVE" < <(printf '%s' "$json")
  RESOLVE_STATUS=${out%%$'\n'*}
  RESOLVED=${out#*$'\n'}
}

item_revision() {
  printf '%s' "$ITEMS" | jq -r --arg item "$1" '[.[] | select(.name == $item)][0].revisionDate // ""'
}

# ---------------------------------------------------------------------------------------------
# The manifest, .github/secrets.yml, from GitHub

MANIFEST=
REPO=
REF=

valid_repo() { [[ $1 =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; }

# Each thing wrong with a manifest, one a line. The repository's own secrets are checked as an
# environment's are, under the label repo; a signing key there is refused, as every branch of the
# repo could read it, which check_env refuses for an environment too.
readonly JQ_MANIFEST_ERRORS='
  def checks: ["pgp-key", "key-id", "unlocks-key", "token", "crates-token"];
  def secret_errors($env; $secrets):
    $secrets | to_entries[] | .key as $name | .value
    | (if (.item | type) != "string" or (.field | type) != "string"
       then "\($env)/\($name) needs an item and a field" else empty end),
      (.check as $c | if (checks | index([$c])) == null
       then "\($env)/\($name) has check \($c // "none"), not one of \(checks | join(", "))" else empty end),
      (if (.check == "key-id" or .check == "unlocks-key")
          and ($secrets[.key // ""].check // "") != "pgp-key"
       then "\($env)/\($name) needs key: naming a pgp-key secret in \($env)" else empty end);
  def block($label; $s):
    if ($s | type) != "object" or ($s | length) == 0 then "\($label) lists no secrets"
    else secret_errors($label; $s) end;
  (.environments // {}) as $envs | .repository as $repo_block
  | (if .repo != $repo then "its repo is \(.repo // "missing"), not \($repo)" else empty end),
    (if ($envs | type) != "object" then "environments: isn'"'"'t a map of environment names"
     elif ($envs | length) == 0 and $repo_block == null
     then "it lists no environments and no repository secrets"
     else $envs | to_entries[] | block(.key; .value.secrets // {}) end),
    (if $repo_block == null then empty
     elif ($repo_block | type) != "object" then "repository: needs secrets: under it"
     else block("repo"; $repo_block.secrets // {}),
       (($repo_block.secrets // {}) | if type == "object" then to_entries[] else empty end
        | select(.value.check == "pgp-key" or .value.check == "unlocks-key")
        | "repo/\(.key) has check \(.value.check): a signing key in repository secrets can be read by every workflow on every branch of the repo; put it in an environment only tags may deploy to"),
       (if ($envs | type) == "object" and ($envs | has("repo"))
        then "an environment named repo clashes with repository:, which check and sync call repo; rename the environment" else empty end)
     end)'

load_manifest() {
  local yaml path="repos/$REPO/contents/.github/secrets.yml" errors
  [[ -z $REF ]] || path+="?ref=$REF"
  if ! yaml=$(gh_ api -H "Accept: application/vnd.github.raw+json" "$path" 2>&1); then
    if [[ $yaml == *"404"* ]]; then
      fail "$REPO has no .github/secrets.yml${REF:+ at $REF}" \
        "merge the repository's secrets.yml (names and Bitwarden items, no values), or pass --ref <branch>"
    else
      fail "GitHub: couldn't read $REPO's .github/secrets.yml: ${yaml//$'\n'/ }" \
        "check \`gh auth status\` and that $REPO exists"
    fi
    return 1
  fi
  if ! MANIFEST=$(printf '%s\n' "$yaml" | yq -o=json '.' - 2>/dev/null); then
    fail "$REPO's .github/secrets.yml isn't YAML" "fix the file in $REPO"
    return 1
  fi
  if ! errors=$(printf '%s' "$MANIFEST" | jq -r --arg repo "$REPO" "$JQ_MANIFEST_ERRORS"); then
    fail "$REPO's .github/secrets.yml couldn't be checked" "fix the file in $REPO (README.md shows its form)"
    return 1
  fi
  if [[ -n $errors ]]; then
    while IFS= read -r line; do
      fail "$REPO's .github/secrets.yml: $line" "fix .github/secrets.yml in $REPO"
    done <<<"$errors"
    return 1
  fi
  ok "$REPO: .github/secrets.yml read${REF:+ at $REF}"
}

manifest() { printf '%s' "$MANIFEST" | jq -r "$@"; }
# The label the repository's own secrets go by; the manifest refuses an environment of that name.
readonly REPO_SCOPE=repo
envs_of() { manifest '(.environments // {}) | keys_unsorted[]'; }
# Where secrets go: repo first, when the manifest has repository:, then each environment.
scopes_of() {
  manifest --arg r "$REPO_SCOPE" '(if .repository then $r else empty end), ((.environments // {}) | keys_unsorted[])'
}
is_repo_scope() { [[ $1 == "$REPO_SCOPE" && $(manifest '.repository != null') == true ]]; }
# scope TAB name TAB item TAB field TAB check TAB key, one secret a line
secrets_of() {
  manifest --arg env "$1" --arg r "$REPO_SCOPE" '
    (if $env == $r and .repository then .repository.secrets else .environments[$env].secrets end)
    | to_entries[] | [$env, .key, .value.item, .value.field, .value.check, (.value.key // "")] | @tsv'
}
# scope_flag SCOPE: the gh secret arguments that name it: --env ENV, or nothing for the repository.
scope_flag() {
  SCOPE_ARGS=()
  is_repo_scope "$1" || SCOPE_ARGS=(--env "$1")
}

# ---------------------------------------------------------------------------------------------
# Values and their checks

declare -A VALUES=()   # env/NAME -> value
declare -A KEY_HOME=() # env/NAME of a pgp-key -> the gpg home it was imported into
declare -A KEY_FPR=()  # env/NAME of a pgp-key -> its primary key's fingerprint
declare -A KEY_SIGNERS=()
declare -A ITEM_OF=()
declare -A FIELD_OF=()

where() { printf '"%s" field %s' "$1" "$2"; }

# folders_holding ITEM: the names of the other folders that hold an item named ITEM, quoted and
# joined, or nothing. Only ids and names are read.
folders_holding() {
  local items folders
  items=$(bw_ list items --search "$1" 2>/dev/null) || return 0
  folders=$(bw_ list folders 2>/dev/null) || return 0
  jq -rn --arg n "$1" --argjson items "$items" --argjson folders "$folders" '
    [ $items[] | select(.name == $n) | .folderId as $f
      | ([ $folders[] | select(.id == $f) | .name ] | first // "no folder") ]
    | unique | map("\"" + . + "\"") | join(", ")'
}

# The value of one secret, checked as its type needs: VALUES gets it when it's sound.
check_value() {
  local env=$1 name=$2 item=$3 field=$4 check=$5 value at
  at="$env/$name ($(where "$item" "$field"))"
  ITEM_OF[$env/$name]=$item
  FIELD_OF[$env/$name]=$field
  resolve "$ITEMS" "$item" "$field"
  case $RESOLVE_STATUS in
  ok) ;;
  missing-item)
    local elsewhere
    elsewhere=$(folders_holding "$item")
    if [[ -n $elsewhere ]]; then
      fail "$env/$name: no item \"$item\" in Bitwarden's \"$FOLDER\" folder; it's in $elsewhere" \
        "move it to \"$FOLDER\", the folder $REPO's .github/secrets.yml names"
    else
      fail "$env/$name: no item \"$item\" in Bitwarden's \"$FOLDER\" folder" \
        "make it (or move it there), named exactly \"$item\"; the manifest's comments say what goes in it"
    fi
    return
    ;;
  duplicate-item)
    fail "$env/$name: more than one item named \"$item\" in \"$FOLDER\"" "delete or rename all but one"
    return
    ;;
  missing-field)
    fail "$at: the item has no such field" \
      "add a custom field named exactly \"$field\" to \"$item\" in Bitwarden"
    return
    ;;
  duplicate-field)
    fail "$at: the item has two fields with that name" "delete one of them in Bitwarden"
    return
    ;;
  *)
    fail "$at: couldn't be read (${RESOLVE_STATUS:-no answer from jq})" "run \`bw list items\` and check the item"
    return
    ;;
  esac
  value=$RESOLVED
  if [[ -z $value ]]; then
    fail "$at: empty" "enter the value in Bitwarden, in that field of \"$item\""
    return
  fi
  if [[ $value =~ ^[[:space:]] || $value =~ [[:space:]]$ ]]; then
    fail "$at: begins or ends with a space or a newline" \
      "edit \"$item\" in Bitwarden and delete the space, tab or blank line before or after the value"
    return
  fi
  case $check in
  token)
    if [[ $value == *[[:space:][:cntrl:]]* ]]; then
      fail "$at: has a space, a line break or a control character inside it" \
        "paste the token again into \"$item\", as one line"
      return
    fi
    ;;
  crates-token)
    if ! [[ $value =~ ^cio[A-Za-z0-9]{20,}$ ]]; then
      fail "$at: isn't a crates.io token (cio followed by letters and digits)" \
        "make a token at https://crates.io/settings/tokens and paste it into \"$item\""
      return
    fi
    ;;
  pgp-key)
    check_key "$env" "$name" "$at" "$value" || return
    ;;
  esac
  VALUES[$env/$name]=$value
}

# check_key ENV NAME AT VALUE: a private key that parses, imported into a home of its own.
check_key() {
  local env=$1 name=$2 at=$3 value=$4 listing secs fpr signers
  if [[ $value != "$KEY_HEADER"* || $value != *"$KEY_FOOTER" ]]; then
    fail "$at: isn't an armored private key (it must begin $KEY_HEADER and end $KEY_FOOTER)" \
      "put the whole private key in the item's notes, as \`gh-secrets-bw keygen\` does; a public key won't do"
    return 1
  fi
  new_home
  if ! gpg_ "$NEW_HOME" --import < <(printf '%s\n' "$value") >/dev/null 2>&1; then
    fail "$at: gpg can't read it as a key" "export the key again (or make a new one with \`gh-secrets-bw keygen\`)"
    return 1
  fi
  listing=$(gpg_ "$NEW_HOME" --with-colons --list-secret-keys 2>/dev/null || true)
  secs=$(printf '%s\n' "$listing" | grep -c '^sec:' || true)
  if [[ $secs != 1 ]]; then
    fail "$at: holds $secs secret keys, not one" "store only the release key, exported by its fingerprint"
    return 1
  fi
  # A primary key's fingerprint is the fpr line after sec; a signing key is any that can sign.
  fpr=$(printf '%s\n' "$listing" | awk -F: '/^sec:/ { s = 1; next } s && /^fpr:/ { print $10; exit }')
  signers=$(printf '%s\n' "$listing" | awk -F: '
    /^(sec|ssb):/ { cap = $12; want = (cap ~ /s/) }
    /^fpr:/ && want { print $10; want = 0 }')
  if [[ -z $signers ]]; then
    fail "$at: no key in it can sign" "make the key with \`gh-secrets-bw keygen\`, which makes a signing key"
    return 1
  fi
  KEY_HOME[$env/$name]=$NEW_HOME
  KEY_FPR[$env/$name]=$fpr
  KEY_SIGNERS[$env/$name]=$signers
  ok "$env/$name: a private key, $fpr"
}

# check_key_id ENV NAME AT VALUE KEYNAME: the short id Gradle wants, of a key that can sign.
check_key_id() {
  local env=$1 name=$2 value=$3 keyname=$4 at=$5 upper
  if [[ -z ${KEY_HOME[$env/$keyname]:-} ]]; then
    fail "$at: can't be checked, as $env/$keyname isn't a sound key" "fix $env/$keyname first"
    unset 'VALUES[$env/$name]'
    return
  fi
  upper=${value^^}
  if ! [[ $upper =~ ^[0-9A-F]{8}$ ]]; then
    fail "$at: isn't a short key id, 8 hex digits (Gradle refuses a longer one)" \
      "set it to the last 8 digits of the fingerprint, ${KEY_FPR[$env/$keyname]: -8}"
    unset 'VALUES[$env/$name]'
    return
  fi
  if ! grep -q "$upper\$" <<<"${KEY_SIGNERS[$env/$keyname]}"; then
    fail "$at: $value isn't the key in $env/$keyname, whose short id is ${KEY_FPR[$env/$keyname]: -8}" \
      "set the field to ${KEY_FPR[$env/$keyname]: -8} in Bitwarden"
    unset 'VALUES[$env/$name]'
    return
  fi
  ok "$env/$name: names the key in $env/$keyname"
}

# check_unlocks ENV NAME AT VALUE KEYNAME: the passphrase opens the key: it signs, and the
# signature verifies.
check_unlocks() {
  local env=$1 name=$2 value=$3 keyname=$4 at=$5 home signer status
  home=${KEY_HOME[$env/$keyname]:-}
  if [[ -z $home ]]; then
    fail "$at: can't be checked, as $env/$keyname isn't a sound key" "fix $env/$keyname first"
    unset 'VALUES[$env/$name]'
    return
  fi
  signer=${KEY_SIGNERS[$env/$keyname]%%$'\n'*}
  printf 'gh-secrets-bw\n' >"$home/proof"
  if ! gpg_ "$home" --pinentry-mode loopback --passphrase-fd 3 --local-user "$signer!" \
    --detach-sign --output "$home/proof.sig" "$home/proof" 3< <(printf '%s' "$value") 2>/dev/null; then
    fail "$at: doesn't unlock the key in $env/$keyname" \
      "put the key's passphrase in that field (or, if it's lost, make a new key with \`gh-secrets-bw keygen\`)"
    unset 'VALUES[$env/$name]'
    return
  fi
  status=$(gpg_ "$home" --status-fd 1 --verify "$home/proof.sig" "$home/proof" 2>/dev/null || true)
  if ! grep -q "^\[GNUPG:\] VALIDSIG $signer " <<<"$status"; then
    fail "$at: the key signed, but the signature doesn't verify" "make a new key with \`gh-secrets-bw keygen\`"
    unset 'VALUES[$env/$name]'
    return
  fi
  ok "$env/$name: unlocks the key, which signs and verifies"
}

# ---------------------------------------------------------------------------------------------
# Keyservers

# keyserver_code URL: the HTTP status, or 000.
http_code() {
  curl_ --output /dev/null --write-out '%{http_code}' "$1" 2>/dev/null || printf '000'
}

# check_keyservers FPR LABEL: Central checks signatures against these.
check_keyservers() {
  local fpr=${1^^} label=$2 openpgp ubuntu
  openpgp=$(http_code "$KEYS_OPENPGP/vks/v1/by-fingerprint/$fpr")
  ubuntu=$(http_code "$KEYS_UBUNTU/pks/lookup?op=get&options=mr&search=0x$fpr")
  if [[ $openpgp == 200 && $ubuntu == 200 ]]; then
    ok "$label: on keys.openpgp.org and keyserver.ubuntu.com"
  elif [[ $openpgp == 404 && $ubuntu == 404 ]]; then
    fail "$label: $fpr is on neither keyserver, so Central can't check its signatures" \
      "gh-secrets-bw send-key <project>"
  elif [[ $openpgp == 000 || $ubuntu == 000 ]]; then
    warn "$label: couldn't reach a keyserver (keys.openpgp.org $openpgp, keyserver.ubuntu.com $ubuntu)" \
      "check the network, then run this again"
  else
    warn "$label: keys.openpgp.org says $openpgp, keyserver.ubuntu.com says $ubuntu (200 is there)" \
      "gh-secrets-bw send-key <project>; a new key can take a few minutes to show"
  fi
}

# ---------------------------------------------------------------------------------------------
# GitHub

declare -A ENV_OK=()

repo_admin() {
  local json admin
  if ! json=$(gh_ api "repos/$REPO" 2>&1); then
    fail "GitHub: can't read $REPO: ${json//$'\n'/ }" "check the name, and \`gh auth status\`"
    return 1
  fi
  admin=$(printf '%s' "$json" | jq -r '.permissions.admin // false')
  if [[ $admin != true ]]; then
    fail "GitHub: your gh login can't administer $REPO, so it can't set its secrets" \
      "gh auth login as the repository's owner"
    return 1
  fi
}

# check_env ENV: it exists, only v* tags may deploy, and a reviewer if the manifest asks for one.
check_env() {
  local env=$1 json policy policies want_reviewer reviewers tags
  want_reviewer=$(manifest --arg e "$env" '.environments[$e]["required-reviewer"] // false')
  tags=$(manifest --arg e "$env" '.environments[$e].tags // "v*"')
  if ! json=$(gh_ api "repos/$REPO/environments/$env" 2>&1); then
    if [[ $json == *404* ]]; then
      fail "GitHub: $REPO has no $env environment" "gh-secrets-bw envs --repo $REPO"
    else
      fail "GitHub: couldn't read the $env environment: ${json//$'\n'/ }" "check \`gh auth status\`"
    fi
    return
  fi
  local bad=0
  policy=$(printf '%s' "$json" | jq -c '.deployment_branch_policy')
  if [[ $policy != '{"protected_branches":false,"custom_branch_policies":true}' &&
    $policy != '{"custom_branch_policies":true,"protected_branches":false}' ]]; then
    fail "GitHub: $env lets any branch or tag deploy (policy $policy), not only $tags tags" \
      "gh-secrets-bw envs --repo $REPO"
    bad=1
  else
    policies=$(gh_ api "repos/$REPO/environments/$env/deployment-branch-policies" 2>/dev/null |
      jq -r '.branch_policies[] | "\(.type // "branch") \(.name) \(.id)"' || true)
    local found=0
    while read -r type pname pid; do
      [[ -n $type ]] || continue
      if [[ "$type $pname" == "tag $tags" ]]; then
        found=1
        continue
      fi
      fail "GitHub: $env also lets the $type $pname deploy, which could reach its secrets" \
        "gh api -X DELETE repos/$REPO/environments/$env/deployment-branch-policies/$pid"
      bad=1
    done <<<"$policies"
    if ((found == 0)); then
      fail "GitHub: $env has no rule letting $tags tags deploy" "gh-secrets-bw envs --repo $REPO"
      bad=1
    fi
  fi
  reviewers=$(printf '%s' "$json" | jq '[.protection_rules[]? | select(.type == "required_reviewers") | .reviewers[]?] | length')
  if [[ $want_reviewer == true && $reviewers == 0 ]]; then
    fail "GitHub: $env has no required reviewer, so a tag would publish unapproved" \
      "gh-secrets-bw envs --repo $REPO"
    bad=1
  fi
  if ((bad == 0)); then
    ENV_OK[$env]=1
    ok "GitHub: $env, only $tags tags deploy${reviewers:+$([[ $reviewers != 0 ]] && printf ', with a required reviewer')}"
  fi
}

# secret_times SCOPE: "NAME updatedAt" lines, from GitHub: an environment's, or the repository's.
SCOPE_ARGS=()
secret_times() {
  scope_flag "$1"
  gh_ secret list "${SCOPE_ARGS[@]}" --repo "$REPO" --json name,updatedAt |
    jq -r '.[] | "\(.name) \(.updatedAt)"'
}

# compare_secrets SCOPE: which of GitHub's secrets are missing, older than Bitwarden's item, or
# not in the manifest.
compare_secrets() {
  local env=$1 times name item revision updated listed
  [[ -n ${ENV_OK[$env]:-} ]] || return 0
  if ! times=$(secret_times "$env" 2>&1); then
    fail "GitHub: couldn't list $env's secrets: ${times//$'\n'/ }" "check \`gh auth status\`"
    return
  fi
  listed=$(secrets_of "$env" | cut -f2)
  scope_flag "$env" # for the delete command below, as secret_times ran in a subshell
  while IFS=$'\t' read -r _ name item _ _ _; do
    updated=$(awk -v n="$name" '$1 == n { print $2 }' <<<"$times")
    revision=$(item_revision "$item")
    if [[ -z $updated ]]; then
      todo "$env/$name: not on GitHub yet"
    elif [[ -n $revision && ${updated:0:19} < ${revision:0:19} ]]; then
      todo "$env/$name: GitHub's ($updated) is older than \"$item\" in Bitwarden ($revision)"
    else
      ok "$env/$name: on GitHub, set $updated"
    fi
  done < <(secrets_of "$env")
  while read -r name _; do
    [[ -n $name ]] || continue
    grep -qx "$name" <<<"$listed" ||
      note "$env/$name is on GitHub but not in .github/secrets.yml: delete it if nothing uses it (gh secret delete $name${SCOPE_ARGS[*]:+ ${SCOPE_ARGS[*]}} --repo $REPO)"
  done <<<"$times"
}

# ---------------------------------------------------------------------------------------------
# Commands

parse_repo_args() {
  DRY_RUN=
  while (($#)); do
    case $1 in
    --repo)
      [[ $# -ge 2 ]] || usage
      REPO=$2
      shift 2
      ;;
    --repo=*)
      REPO=${1#--repo=}
      shift
      ;;
    --ref)
      [[ $# -ge 2 ]] || usage
      REF=$2
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    *) usage ;;
    esac
  done
  [[ -n $REPO ]] ||
    die "which repository? Pass --repo OWNER/NAME: it's never taken from the folder you're in"
  valid_repo "$REPO" || die "--repo $REPO isn't OWNER/NAME"
}

FOLDER=
# The whole check. Returns non-zero when anything stops a sync.
run_check() {
  local env name item field check key
  say "Checking $REPO's release secrets"
  bw_ready || return 1
  repo_admin || return 1
  load_manifest || return 1
  FOLDER=$(manifest --arg d "$DEFAULT_FOLDER" ".folder // \$d")
  load_items "$FOLDER" || return 1
  check_names
  while read -r env; do
    if is_repo_scope "$env"; then
      say "$env (repository secrets: every workflow on a branch of the repo can read them):"
    else
      say "$env:"
    fi
    # Keys first, as the id and passphrase are checked against them.
    while IFS=$'\t' read -r _ name item field check key; do
      [[ $check == pgp-key ]] && check_value "$env" "$name" "$item" "$field" "$check"
    done < <(secrets_of "$env")
    while IFS=$'\t' read -r _ name item field check key; do
      [[ $check == pgp-key ]] && continue
      check_value "$env" "$name" "$item" "$field" "$check"
      [[ -n ${VALUES[$env/$name]+set} ]] || continue
      case $check in
      key-id) check_key_id "$env" "$name" "${VALUES[$env/$name]}" "$key" "$env/$name ($(where "$item" "$field"))" ;;
      unlocks-key) check_unlocks "$env" "$name" "${VALUES[$env/$name]}" "$key" "$env/$name ($(where "$item" "$field"))" ;;
      *) ok "$env/$name: set, one line" ;;
      esac
    done < <(secrets_of "$env")
    local k
    for k in "${!KEY_FPR[@]}"; do
      [[ $k == "$env/"* ]] && check_keyservers "${KEY_FPR[$k]}" "$k"
    done
    if is_repo_scope "$env"; then
      ENV_OK[$env]=1 # no deployment rules: it's the repository's
    else
      check_env "$env"
    fi
    compare_secrets "$env"
  done < <(scopes_of)
  ((PROBLEMS == 0))
}

# Names in Bitwarden are lower case and dot separated (release.secrets, maven.central.token), as
# keygen names keys (<project>.signing.key). Others still work, with a warning.
readonly NAME_RE='^[a-z0-9]+(-[a-z0-9]+)*(\.[a-z0-9]+(-[a-z0-9]+)*)*$'
dotted() { [[ $1 =~ $NAME_RE ]]; }
dotted_like() { printf '%s' "${1,,}" | tr -s ' _' '..'; }
check_names() {
  local name
  dotted "$FOLDER" ||
    warn "folder \"$FOLDER\": not lower case and dot separated" \
      "rename it \"$(dotted_like "$FOLDER")\" in Bitwarden, and the manifest's folder: to match"
  while IFS= read -r name; do
    dotted "$name" ||
      warn "item \"$name\": not lower case and dot separated" \
        "rename it \"$(dotted_like "$name")\" in Bitwarden, and in the manifest to match"
  done < <(manifest '[((.environments // {})[].secrets[]), ((.repository.secrets // {})[]) | .item] | unique[]')
}

cmd_check() {
  need_tools bw gh gpg jq yq curl
  parse_repo_args "$@"
  if run_check; then
    if ((PENDING > 0)); then
      say "Ready: $PENDING secret(s) to set. Run: gh-secrets-bw sync --repo $REPO"
    else
      say "All good: GitHub has every secret, as Bitwarden has it."
    fi
  else
    say "$PROBLEMS problem(s): fix each as its line says, then run this again."
    exit 1
  fi
}

cmd_envs() {
  need_tools gh jq yq
  parse_repo_args "$@"
  say "Environments for $REPO"
  repo_admin || exit 1
  load_manifest || exit 1
  local env want tags json reviewers body me policies
  while read -r env; do
    want=$(manifest --arg e "$env" '.environments[$e]["required-reviewer"] // false')
    tags=$(manifest --arg e "$env" '.environments[$e].tags // "v*"')
    reviewers=0
    if json=$(gh_ api "repos/$REPO/environments/$env" 2>/dev/null); then
      reviewers=$(printf '%s' "$json" | jq '[.protection_rules[]? | select(.type == "required_reviewers") | .reviewers[]?] | length')
    fi
    # Leaving reviewers out of the PUT keeps the ones it has.
    body='{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
    if [[ $want == true && $reviewers == 0 ]]; then
      me=$(gh_ api user | jq -r .id)
      body=$(jq -cn --argjson id "$me" '{deployment_branch_policy: {protected_branches: false, custom_branch_policies: true}, reviewers: [{type: "User", id: $id}]}')
    fi
    gh_ api -X PUT "repos/$REPO/environments/$env" --input - <<<"$body" >/dev/null ||
      die "couldn't create or update the $env environment"
    policies=$(gh_ api "repos/$REPO/environments/$env/deployment-branch-policies" | jq -r '.branch_policies[] | "\(.type // "branch") \(.name)"')
    if ! grep -qxF "tag $tags" <<<"$policies"; then
      jq -cn --arg n "$tags" '{name: $n, type: "tag"}' |
        gh_ api -X POST "repos/$REPO/environments/$env/deployment-branch-policies" --input - >/dev/null ||
        die "couldn't add the $tags tag rule to $env"
    fi
    check_env "$env"
  done < <(envs_of)
  ((PROBLEMS == 0)) || exit 1
  [[ -n $(envs_of) ]] || say "The manifest lists no environments: repository secrets need none."
  say "Done: each environment as .github/secrets.yml says."
}

# The secrets-check workflow, on a tag of main's head that only the repository's owner can push,
# as the environments let only v* tags deploy. The tag is deleted once it has run.
CHECK_TAG=
run_check_workflow() {
  local file tag sha seen run_id runs i
  file=$(manifest '.["check-workflow"].file // ""')
  [[ -n $file ]] || {
    note "the manifest names no check-workflow, so none runs"
    return 0
  }
  tag=$(manifest '.["check-workflow"].tag // "v0-secrets-check"')
  if ! gh_ api "repos/$REPO/actions/workflows/$file" >/dev/null 2>&1; then
    warn "$REPO has no $file workflow on its default branch, so the secrets weren't tried in CI" \
      "merge the repository's $file, then: gh-secrets-bw sync --repo $REPO"
    return 0
  fi
  sha=$(gh_ api "repos/$REPO/commits/HEAD" | jq -r .sha)
  gh_ api -X DELETE "repos/$REPO/git/refs/tags/$tag" >/dev/null 2>&1 || true
  jq -cn --arg ref "refs/tags/$tag" --arg sha "$sha" '{ref: $ref, sha: $sha}' |
    gh_ api -X POST "repos/$REPO/git/refs" --input - >/dev/null ||
    die "couldn't make the tag $tag for $file (only the repository's owner may push v* tags)"
  CHECK_TAG=$tag
  list_runs() {
    gh_ run list --repo "$REPO" --workflow "$file" --event workflow_dispatch \
      --json databaseId,headBranch --limit 20
  }
  # The run is the one on the tag that wasn't there before: no clock is compared.
  seen=$(list_runs | jq -c '[.[].databaseId]')
  gh_ workflow run "$file" --repo "$REPO" --ref "$tag" >/dev/null || die "couldn't start $file"
  say "Started $file on $tag; waiting for it"
  run_id=''
  for ((i = 0; i < 60; i++)); do
    runs=$(list_runs)
    run_id=$(printf '%s' "$runs" | jq -r --arg t "$tag" --argjson seen "$seen" \
      '[.[] | select(.headBranch == $t and ((.databaseId as $id | $seen | index([$id])) == null))][0].databaseId // ""')
    [[ -n $run_id ]] && break
    sleep "$WAIT_SECONDS"
  done
  [[ -n $run_id ]] || die "$file didn't start within $((60 * WAIT_SECONDS)) seconds: see https://github.com/$REPO/actions"
  if gh_ run watch "$run_id" --repo "$REPO" --exit-status --interval 10 >/dev/null; then
    ok "CI: $file passed with the new secrets (https://github.com/$REPO/actions/runs/$run_id)"
  else
    fail "CI: $file failed with the new secrets" \
      "read https://github.com/$REPO/actions/runs/$run_id, fix the item in Bitwarden, and sync again"
  fi
}

delete_check_tag() {
  [[ -n $CHECK_TAG ]] || return 0
  gh_ api -X DELETE "repos/$REPO/git/refs/tags/$CHECK_TAG" >/dev/null 2>&1 ||
    say "$PROG: couldn't delete the tag $CHECK_TAG: gh api -X DELETE repos/$REPO/git/refs/tags/$CHECK_TAG" >&2
  CHECK_TAG=
}

cmd_sync() {
  need_tools bw gh gpg jq yq curl
  parse_repo_args "$@"
  if ! run_check; then
    say "Stopped: $PROBLEMS problem(s), so nothing was set on GitHub. Fix each as its line says."
    exit 1
  fi
  local env name before after was now
  if [[ -n $DRY_RUN ]]; then
    say "Dry run: these would be set, and nothing was."
    while read -r env; do
      while IFS=$'\t' read -r _ name _ _ _ _; do
        say "  would set $env/$name from $(where "${ITEM_OF[$env/$name]}" "${FIELD_OF[$env/$name]}")"
      done < <(secrets_of "$env")
    done < <(scopes_of)
    exit 0
  fi
  trap 'delete_check_tag; cleanup' EXIT
  say "Setting $REPO's secrets"
  while read -r env; do
    before=$(secret_times "$env")
    while IFS=$'\t' read -r _ name _ _ _ _; do
      [[ -n ${VALUES[$env/$name]+set} ]] || die "internal: $env/$name wasn't checked"
      scope_flag "$env"
      printf '%s' "${VALUES[$env/$name]}" | gh_ secret set "$name" "${SCOPE_ARGS[@]}" --repo "$REPO" >/dev/null 2>&1 ||
        die "gh couldn't set $env/$name; the secrets before it are set. Fix gh (gh auth status) and sync again"
    done < <(secrets_of "$env")
    after=$(secret_times "$env")
    while IFS=$'\t' read -r _ name _ _ _ _; do
      was=$(awk -v n="$name" '$1 == n { print $2 }' <<<"$before")
      now=$(awk -v n="$name" '$1 == n { print $2 }' <<<"$after")
      if [[ -z $now ]]; then
        fail "$env/$name: GitHub doesn't list it after setting it" "run sync again; if it's still missing, set it in Settings → Secrets and variables → Actions"
      elif [[ $now == "$was" ]]; then
        fail "$env/$name: GitHub's updated time didn't move ($now)" "run sync again"
      else
        ok "$env/$name: set ($now)"
      fi
    done < <(secrets_of "$env")
  done < <(scopes_of)
  ((PROBLEMS == 0)) || {
    say "$PROBLEMS secret(s) didn't take."
    exit 1
  }
  run_check_workflow
  delete_check_tag
  ((PROBLEMS == 0)) || exit 1
  say "Done: $REPO's secrets are Bitwarden's${WARNINGS:+$([[ $WARNINGS != 0 ]] && printf ', with %s warning(s) above' "$WARNINGS")}."
}

# ---------------------------------------------------------------------------------------------
# keygen

valid_project() { [[ $1 =~ ^[a-z0-9][a-z0-9-]*$ ]]; }

# send_public PUBKEY EMAIL: to keyserver.ubuntu.com, and to keys.openpgp.org, which emails a link
# that publishes the key's name.
send_public() {
  local pub=$1 email=$2 resp code sent=0
  if printf '%s' "$pub" | curl_ --fail --output /dev/null --data-urlencode keytext@- "$KEYS_UBUNTU/pks/add"; then
    ok "sent to keyserver.ubuntu.com"
    sent=$((sent + 1))
  else
    warn "keyserver.ubuntu.com didn't take the key" "gh-secrets-bw send-key <project>"
  fi
  if resp=$(printf '%s' "$pub" | jq -Rs '{keytext: .}' |
    curl_ --fail -H 'Content-Type: application/json' --data-binary @- "$KEYS_OPENPGP/vks/v1/upload"); then
    ok "sent to keys.openpgp.org"
    sent=$((sent + 1))
    if [[ -n $email ]]; then
      code=$(printf '%s' "$resp" | jq -c --arg a "$email" '{token, addresses: [$a]}' |
        curl_ -H 'Content-Type: application/json' --data-binary @- --output /dev/null \
          --write-out '%{http_code}' "$KEYS_OPENPGP/vks/v1/request-verify" || printf '000')
      if [[ $code == 200 ]]; then
        ok "keys.openpgp.org emailed $email: click its link, or the key stays nameless there"
      else
        warn "keys.openpgp.org didn't send its email (HTTP $code)" \
          "upload the public key at https://keys.openpgp.org/upload and ask for the email there"
      fi
    fi
  else
    warn "keys.openpgp.org didn't take the key" "gh-secrets-bw send-key <project>"
  fi
  ((sent > 0))
}

# key_item_slot ITEM FOLDER: Bitwarden ready, the folder there (made if need be) in FOLDER_ID,
# and no item of that name yet, as a key is never overwritten.
key_item_slot() {
  local item=$1 folder=$2
  bw_ready || exit 1
  folder_id "$folder" || die "couldn't list Bitwarden's folders"
  if [[ -z $FOLDER_ID ]]; then
    capture FOLDER_ID bw_create_folder "$folder" || die "couldn't make the folder \"$folder\""
    FOLDER_ID=${FOLDER_ID%$'\n'}
    ok "made the folder \"$folder\""
  fi
  capture ITEMS bw_ list items --folderid "$FOLDER_ID" || die "couldn't list \"$folder\""
  if [[ $(printf '%s' "$ITEMS" | jq --arg n "$item" '[.[] | select(.name == $n)] | length') != 0 ]]; then
    die "Bitwarden already has \"$item\": nothing was done. To replace it, rename the old item (keep it until the new key has released), then run this again"
  fi
}

# prove_and_store ITEM FOLDER ARMORED PASS FPR SHORT REVOCATION: the key, alone in a fresh home,
# signs with the passphrase and verifies; then it's saved, read back and compared.
prove_and_store() {
  local item=$1 folder=$2 armored=$3 pass=$4 fpr=$5 short=$6 revocation=$7
  # Proof, before anything is saved: the export alone, in a second home, signs with the passphrase.
  local prove status
  new_home
  prove=$NEW_HOME
  gpg_ "$prove" --import < <(printf '%s\n' "$armored") >/dev/null 2>&1 || die "the exported key doesn't import"
  [[ $(gpg_ "$prove" --with-colons --list-secret-keys | awk -F: '/^fpr:/ { print $10; exit }') == "$fpr" ]] ||
    die "the exported key isn't the one made"
  printf 'gh-secrets-bw\n' >"$prove/proof"
  gpg_ "$prove" --pinentry-mode loopback --passphrase-fd 3 --local-user "$fpr" --detach-sign \
    --output "$prove/proof.sig" "$prove/proof" 3< <(printf '%s' "$pass") 2>/dev/null ||
    die "the exported key doesn't sign with its passphrase: nothing was saved"
  status=$(gpg_ "$prove" --status-fd 1 --verify "$prove/proof.sig" "$prove/proof" 2>/dev/null || true)
  grep -q "^\[GNUPG:\] VALIDSIG $fpr " <<<"$status" || die "the signature doesn't verify: nothing was saved"
  ok "proved: the exported key, alone, signs with its passphrase and verifies"

  # Saved, then read back and compared.
  local created id stored
  capture created bw_create_key_item "$item" "$FOLDER_ID" "$armored" "$pass" "$fpr" "$short" "$revocation" ||
    die "Bitwarden didn't save \"$item\": run this again"
  id=$(printf '%s' "$created" | jq -r '.id // ""')
  [[ -n $id ]] || die "Bitwarden saved no id for \"$item\""
  capture stored bw_ get item "$id" || die "couldn't read \"$item\" back from Bitwarden"
  stored="[$stored]"
  local field want
  for field in notes passphrase fingerprint short-id revocation; do
    case $field in
    notes) want=$armored ;;
    passphrase) want=$pass ;;
    fingerprint) want=$fpr ;;
    short-id) want=$short ;;
    revocation) want=$revocation ;;
    esac
    resolve "$stored" "$item" "$field"
    [[ $RESOLVE_STATUS == ok && $RESOLVED == "$want" ]] ||
      die "\"$item\" in Bitwarden doesn't hold the $field that was saved: delete the item and run this again"
  done
  ok "saved in Bitwarden as \"$item\" (in \"$folder\"), read back and compared"
}

# key_folder REPO FOLDER: the folder a key command stores in, in KEY_FOLDER. --folder wins;
# then the folder REPO's manifest names, so keygen and sync agree; then the default.
KEY_FOLDER=
key_folder() {
  local repo=$1 folder=$2
  if [[ -n $folder ]]; then
    KEY_FOLDER=$folder
  elif [[ -n $repo ]]; then
    REPO=$repo
    valid_repo "$REPO" || die "--repo $REPO isn't OWNER/NAME"
    load_manifest || die "couldn't read the folder from $REPO's .github/secrets.yml (above)"
    KEY_FOLDER=$(manifest --arg d "$DEFAULT_FOLDER" '.folder // $d')
  else
    KEY_FOLDER=$DEFAULT_FOLDER
    note "no --repo, so the folder is \"$KEY_FOLDER\"; pass --repo OWNER/NAME to use the one its .github/secrets.yml names"
  fi
}

cmd_keygen() {
  need_tools bw gpg gpgconf jq curl
  local project='' email=${GH_SECRETS_BW_EMAIL:-} who=${GH_SECRETS_BW_NAME:-} folder='' repo=''
  while (($#)); do
    case $1 in
    --email | --name | --folder | --repo)
      [[ $# -ge 2 ]] || usage
      case $1 in
      --email) email=$2 ;;
      --name) who=$2 ;;
      --folder) folder=$2 ;;
      --repo) repo=$2 ;;
      esac
      shift 2
      ;;
    -*) usage ;;
    *)
      [[ -z $project ]] || usage
      project=$1
      shift
      ;;
    esac
  done
  [[ -n $project ]] || usage
  valid_project "$project" || die "$project isn't a project name (lower case, digits, dashes)"
  [[ $email =~ ^[^[:space:]\<\>@]+@[^[:space:]\<\>@]+\.[^[:space:]\<\>@]+$ ]] ||
    die "which address goes on the key? Pass --email ADDR (keys.openpgp.org mails it a link), or set GH_SECRETS_BW_EMAIL"
  [[ -n $who && $who != *[\<\>\(\)]* ]] ||
    die "whose key is it? Pass --name \"Your Name\", or set GH_SECRETS_BW_NAME"
  [[ $who != *[\'\"]* && $email != *[\'\"]* ]] ||
    die "the name or address has quote marks in it ($who <$email>): a key's user id is public for good, so fix the setting first"
  key_folder "$repo" "$folder"
  folder=$KEY_FOLDER
  local item="$project.signing.key" uid="$who ($project release signing) <$email>"
  say "A signing key for $project: $uid"
  key_item_slot "$item" "$folder"

  local pass
  capture pass bw_ generate --uppercase --lowercase --number --length 40 || die "bw generate failed"
  pass=${pass%$'\n'}
  [[ $pass =~ ^[A-Za-z0-9]{40}$ ]] || die "bw generate didn't give a 40-character passphrase"

  # The key, made where no other key is.
  local make
  new_home
  make=$NEW_HOME
  gpg_ "$make" --pinentry-mode loopback --passphrase-fd 3 \
    --quick-gen-key "$uid" "$KEY_ALGO" sign "$KEY_EXPIRY" 3< <(printf '%s' "$pass") 2>/dev/null ||
    die "gpg couldn't make the key"
  local listing fpr short
  listing=$(gpg_ "$make" --with-colons --list-secret-keys)
  [[ $(grep -c '^sec:' <<<"$listing") == 1 ]] || die "gpg made $(grep -c '^sec:' <<<"$listing") keys, not one"
  fpr=$(awk -F: '/^fpr:/ { print $10; exit }' <<<"$listing")
  [[ $fpr =~ ^[0-9A-F]{40}$ ]] || die "gpg gave no fingerprint for the new key"
  short=${fpr: -8}
  ok "made $KEY_ALGO key $fpr (short id $short)"

  local armored revocation pub
  capture armored gpg_ "$make" --pinentry-mode loopback --passphrase-fd 3 --armor \
    --export-secret-keys "$fpr" 3< <(printf '%s' "$pass") || die "gpg couldn't export the key"
  armored=${armored%$'\n'}
  [[ $armored == "$KEY_HEADER"* && $armored == *"$KEY_FOOTER" ]] ||
    die "the export isn't a private key (it was empty, or gpg refused it): nothing was saved"
  [[ -s $make/openpgp-revocs.d/$fpr.rev ]] || die "gpg made no revocation certificate"
  capture revocation cat "$make/openpgp-revocs.d/$fpr.rev"
  revocation=${revocation%$'\n'}
  capture pub gpg_ "$make" --armor --export "$fpr"

  prove_and_store "$item" "$folder" "$armored" "$pass" "$fpr" "$short" "$revocation"
  unset pass armored revocation

  send_public "$pub" "$email" || warn "neither keyserver took the key" "gh-secrets-bw send-key $project"
  say ""
  say "Fingerprint: $fpr"
  say "Next: list it under RELEASING.md's \"Signing keys\", click keys.openpgp.org's email, then"
  say "      gh-secrets-bw envs --repo <owner>/$project && gh-secrets-bw sync --repo <owner>/$project"
}

# import-key: a key that already signs releases, from your own keyring into Bitwarden, so a
# project can move without making a new key. The one command that reads your keyring, and it
# only exports from it. The passphrase is asked for once, hidden (or read from stdin when that
# isn't a terminal), and goes to gpg on a file descriptor.
cmd_import_key() {
  need_tools bw gpg gpgconf jq
  local project='' fpr='' folder='' repo=''
  while (($#)); do
    case $1 in
    --folder | --repo)
      [[ $# -ge 2 ]] || usage
      if [[ $1 == --folder ]]; then folder=$2; else repo=$2; fi
      shift 2
      ;;
    -*) usage ;;
    *)
      if [[ -z $project ]]; then project=$1; elif [[ -z $fpr ]]; then fpr=$1; else usage; fi
      shift
      ;;
    esac
  done
  [[ -n $project && -n $fpr ]] || usage
  valid_project "$project" || die "$project isn't a project name (lower case, digits, dashes)"
  key_folder "$repo" "$folder"
  folder=$KEY_FOLDER
  fpr=${fpr#0x}
  fpr=${fpr^^}
  [[ $fpr =~ ^[0-9A-F]{40}$ ]] ||
    die "give the key's whole fingerprint, 40 hex digits (gpg --list-secret-keys shows it)"
  local item="$project.signing.key" listing
  listing=$(env -u BW_SESSION gpg --batch --with-colons --list-secret-keys "$fpr" 2>/dev/null) ||
    die "your keyring has no secret key $fpr"
  [[ $(grep -c '^sec:' <<<"$listing") == 1 &&
    $(awk -F: '/^sec:/ { s = 1; next } s && /^fpr:/ { print $10; exit }' <<<"$listing") == "$fpr" ]] ||
    die "$fpr isn't exactly one primary key in your keyring"
  say "Moving $fpr into Bitwarden as \"$item\""
  key_item_slot "$item" "$folder"

  local pass
  if [[ -t 0 ]]; then
    read -rs -p "The key's passphrase (not shown): " pass
    printf '\n' >&2
  else
    IFS= read -r pass || true
  fi
  [[ -n $pass ]] || die "no passphrase given: nothing was done"

  local armored revocation='' revfile=${GNUPGHOME:-$HOME/.gnupg}/openpgp-revocs.d/$fpr.rev
  capture armored env -u BW_SESSION gpg --batch --pinentry-mode loopback --passphrase-fd 3 --armor \
    --export-secret-keys "$fpr" 3< <(printf '%s' "$pass") 2>/dev/null || true
  armored=${armored%$'\n'}
  [[ $armored == "$KEY_HEADER"* && $armored == *"$KEY_FOOTER" ]] ||
    die "gpg didn't export the key (a wrong passphrase?): nothing was saved"
  if [[ -r $revfile ]]; then
    capture revocation cat "$revfile"
    revocation=${revocation%$'\n'}
  else
    warn "no revocation certificate at $revfile, so none is saved" \
      "gpg --gen-revoke $fpr, and paste it into the item's revocation field"
  fi
  prove_and_store "$item" "$folder" "$armored" "$pass" "$fpr" "${fpr: -8}" "$revocation"
  unset pass armored revocation
  say "Next: gh-secrets-bw check --repo <owner>/$project, then sync"
}

# bw_create_folder NAME: the new folder's id.
bw_create_folder() {
  bw_ get template folder | jq -c --arg n "$1" '.name = $n' | bw_ encode | bw_ create folder | jq -r .id
}

# bw_create_key_item NAME FOLDER ARMORED PASS FPR SHORT REVOCATION: the values reach jq and bw
# on stdin only, joined by the unit separator, which none of them holds.
bw_create_key_item() {
  local name=$1 folder=$2 v
  for v in "${@:3}"; do
    [[ $v != *$'\x1f'* ]] || return 1
  done
  printf '%s\x1f%s\x1f%s\x1f%s\x1f%s' "$3" "$4" "$5" "$6" "$7" |
    jq -Rsc --arg name "$name" --arg folder "$folder" '
      split("\u001f") as [$key, $pass, $fpr, $short, $rev]
      | { type: 2, secureNote: { type: 0 }, name: $name, folderId: $folder, notes: $key,
          favorite: false, reprompt: 0, login: null, card: null, identity: null,
          fields: [
            { name: "passphrase", value: $pass, type: 1 },
            { name: "fingerprint", value: $fpr, type: 0 },
            { name: "short-id", value: $short, type: 0 },
            { name: "revocation", value: $rev, type: 1 } ] }' |
    bw_ encode | bw_ create item
}

cmd_send_key() {
  need_tools bw gpg gpgconf jq curl
  local project='' folder='' repo='' item fpr pub email
  while (($#)); do
    case $1 in
    --folder | --repo)
      [[ $# -ge 2 ]] || usage
      if [[ $1 == --folder ]]; then folder=$2; else repo=$2; fi
      shift 2
      ;;
    -*) usage ;;
    *)
      [[ -z $project ]] || usage
      project=$1
      shift
      ;;
    esac
  done
  [[ -n $project ]] || usage
  valid_project "$project" || die "$project isn't a project name"
  key_folder "$repo" "$folder"
  folder=$KEY_FOLDER
  item="$project.signing.key"
  FOLDER=$folder
  bw_ready || exit 1
  load_items "$folder" || exit 1
  resolve "$ITEMS" "$item" notes
  [[ $RESOLVE_STATUS == ok && $RESOLVED == "$KEY_HEADER"* ]] ||
    die "no armored key in \"$item\"'s notes in \"$folder\""
  new_home
  gpg_ "$NEW_HOME" --import < <(printf '%s\n' "$RESOLVED") >/dev/null 2>&1 || die "gpg can't read \"$item\""
  fpr=$(gpg_ "$NEW_HOME" --with-colons --list-secret-keys | awk -F: '/^fpr:/ { print $10; exit }')
  email=$(gpg_ "$NEW_HOME" --with-colons --list-secret-keys | awk -F: '/^uid:/ { print $10; exit }' | sed -n 's/.*<\(.*\)>.*/\1/p')
  capture pub gpg_ "$NEW_HOME" --armor --export "$fpr"
  say "Sending $fpr"
  send_public "$pub" "$email" || exit 1
}

cmd_keyserver() {
  need_tools curl
  [[ $# == 1 ]] || usage
  local fpr=${1#0x}
  fpr=${fpr^^}
  [[ $fpr =~ ^[0-9A-F]{40}$ ]] || die "give the whole fingerprint, 40 hex digits (gpg --list-keys shows it)"
  check_keyservers "$fpr" "$fpr"
  ((PROBLEMS == 0))
}

# revoke: the project's key, revoked with the certificate keygen saved, sent to both keyservers;
# then its item is renamed "<item>.revoked.DATE", kept as a record, so keygen can make the next.
# Revoking can't be undone, so it asks for the key's short id first (or --yes, without a terminal).
cmd_revoke() {
  need_tools bw gpg gpgconf jq curl
  local project='' folder='' repo='' yes=0
  while (($#)); do
    case $1 in
    --folder | --repo)
      [[ $# -ge 2 ]] || usage
      if [[ $1 == --folder ]]; then folder=$2; else repo=$2; fi
      shift 2
      ;;
    --yes)
      yes=1
      shift
      ;;
    -*) usage ;;
    *)
      [[ -z $project ]] || usage
      project=$1
      shift
      ;;
    esac
  done
  [[ -n $project ]] || usage
  valid_project "$project" || die "$project isn't a project name"
  key_folder "$repo" "$folder"
  folder=$KEY_FOLDER
  local item="$project.signing.key" armored fpr revocation id
  FOLDER=$folder
  bw_ready || exit 1
  load_items "$folder" || exit 1
  resolve "$ITEMS" "$item" notes
  [[ $RESOLVE_STATUS == ok && $RESOLVED == "$KEY_HEADER"* ]] ||
    die "no armored key in \"$item\"'s notes in \"$folder\""
  armored=$RESOLVED
  resolve "$ITEMS" "$item" fingerprint
  [[ $RESOLVE_STATUS == ok && $RESOLVED =~ ^[0-9A-F]{40}$ ]] || die "\"$item\" has no fingerprint field"
  fpr=$RESOLVED
  resolve "$ITEMS" "$item" revocation
  [[ $RESOLVE_STATUS == ok && $RESOLVED == *"BEGIN PGP PUBLIC KEY BLOCK"* ]] ||
    die "\"$item\" has no revocation certificate: make one with gpg --gen-revoke and paste it into its revocation field"
  revocation=$RESOLVED
  id=$(printf '%s' "$ITEMS" | jq -r --arg n "$item" '[.[] | select(.name == $n)][0].id // ""')
  [[ -n $id ]] || die "couldn't find \"$item\"'s id"

  # Revoked first in a throwaway home, and checked, before anything leaves this machine.
  local home pub
  new_home
  home=$NEW_HOME
  gpg_ "$home" --import < <(printf '%s\n' "$armored") >/dev/null 2>&1 || die "gpg can't read \"$item\""
  unset armored
  [[ $(gpg_ "$home" --with-colons --list-keys | awk -F: '/^fpr:/ { print $10; exit }') == "$fpr" ]] ||
    die "\"$item\"'s key isn't $fpr, the fingerprint it lists: nothing was done"
  # gpg puts a colon before the certificate's BEGIN line so it can't be imported by accident.
  gpg_ "$home" --import < <(printf '%s\n' "$revocation" | sed 's/^:-----BEGIN/-----BEGIN/') >/dev/null 2>&1 ||
    die "gpg didn't take \"$item\"'s revocation certificate: nothing was done"
  [[ $(gpg_ "$home" --with-colons --list-keys "$fpr" | awk -F: '/^pub:/ { print $2; exit }') == r ]] ||
    die "the certificate isn't for $fpr, so it isn't revoked: nothing was done"
  capture pub gpg_ "$home" --armor --export "$fpr"
  ok "revoked $fpr in a throwaway keyring"

  if ((!yes)); then
    [[ -t 0 ]] || die "revoking can't be undone: pass --yes to revoke $fpr without a terminal"
    local typed
    read -r -p "Revoke $fpr for good? Type its short id (${fpr: -8}) to go on: " typed
    [[ $typed == "${fpr: -8}" ]] || die "not revoked: nothing was sent"
  fi
  send_public "$pub" "" || die "neither keyserver took the revocation: run this again"

  local stamp renamed edited
  stamp=$(date +%F)
  renamed="$item.revoked.$stamp"
  capture edited bw_rename_item "$id" "$renamed" ||
    die "revoked, but Bitwarden didn't rename \"$item\": rename it to \"$renamed\" by hand before keygen"
  [[ $(printf '%s' "$edited" | jq -r '.name // ""') == "$renamed" ]] ||
    die "revoked, but \"$item\" didn't come back renamed: rename it to \"$renamed\" by hand before keygen"
  ok "renamed \"$item\" to \"$renamed\" (kept as a record)"
  say ""
  say "Revoked: $fpr. keys.openpgp.org shows it at once; keyserver.ubuntu.com within minutes."
  say "Next: gh-secrets-bw keygen $project${repo:+ --repo $repo}, then sync"
}

# bw_rename_item ID NAME: the item, edited on stdin, as bw returns it.
bw_rename_item() {
  bw_ get item "$1" | jq -c --arg n "$2" '.name = $n' | bw_ encode | bw_ edit item "$1"
}

main() {
  (($#)) || usage
  local cmd=$1
  shift
  case $cmd in
  keygen) cmd_keygen "$@" ;;
  import-key) cmd_import_key "$@" ;;
  check) cmd_check "$@" ;;
  envs) cmd_envs "$@" ;;
  sync) cmd_sync "$@" ;;
  send-key) cmd_send_key "$@" ;;
  keyserver) cmd_keyserver "$@" ;;
  revoke) cmd_revoke "$@" ;;
  -h | --help | help) usage ;;
  *) usage ;;
  esac
}

main "$@"
