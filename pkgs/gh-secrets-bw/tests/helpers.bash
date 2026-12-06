# Shared by the tests: a fake Bitwarden vault and a fake GitHub repository, both sound, which
# each test then breaks in one way. Real gpg; fake bw, gh and curl, first on PATH.

TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT=$TESTS_DIR/../gh-secrets-bw.sh
REPO=example-owner/example-project
OTHER=example-owner/other-project
PASS=fixture-passphrase-0123456789abcdefABCDEF
CENTRAL_USER=central-user-token
CENTRAL_PASS=central-password-token-0123
PORTAL_KEY=portal-key-0123
PORTAL_SECRET=portal-secret-4567
DEPLOY_TOKEN=deploy-token-0123456789
DEPLOY_ACCOUNT=deploy-account-abcdef

# One key for the whole file, as making keys is slow.
make_fixture_key() {
  local home
  home=$(mktemp -d "${GH_SECRETS_BW_TEST_TMP:-/tmp}"/ghsbwk.XXXXXX)
  printf '%s' "$PASS" >"$home/pass"
  gpg --homedir "$home" --batch --quiet --pinentry-mode loopback --passphrase-file "$home/pass" \
    --quick-gen-key "Example Person (example release signing) <person@example.com>" ed25519 sign 1y 2>/dev/null
  FIXTURE_FPR=$(gpg --homedir "$home" --with-colons --list-secret-keys | awk -F: '/^fpr:/ { print $10; exit }')
  gpg --homedir "$home" --batch --pinentry-mode loopback --passphrase-file "$home/pass" --armor \
    --export-secret-keys "$FIXTURE_FPR" >"$BATS_FILE_TMPDIR/key.asc"
  printf '%s' "$FIXTURE_FPR" >"$BATS_FILE_TMPDIR/fpr"
  cp "$home/openpgp-revocs.d/$FIXTURE_FPR.rev" "$BATS_FILE_TMPDIR/rev"
  gpgconf --homedir "$home" --kill all 2>/dev/null || true
  rm -rf "$home"
}

setup_fakes() {
  FAKE=$BATS_TEST_TMPDIR/fake
  export FAKE
  mkdir -p "$FAKE/bw" "$FAKE/home/.gnupg"
  : >"$FAKE/calls.log"
  export PATH="$TESTS_DIR/fakes:$PATH"
  export HOME=$FAKE/home
  # A ~/.gnupg that must come out untouched.
  echo "the user's own keyring" >"$HOME/.gnupg/sentinel"
  export GNUPGHOME=$HOME/.gnupg
  GH_SECRETS_BW_TMP=$(mktemp -d "${GH_SECRETS_BW_TEST_TMP:-/tmp}"/ghsbwt.XXXXXX)
  export GH_SECRETS_BW_TMP
  export GH_SECRETS_BW_POLL_SECONDS=0
  export BW_SESSION=fake-session
  unset GH_SECRETS_BW_NAME GH_SECRETS_BW_EMAIL GH_SECRETS_BW_FOLDER EMAIL GH_REPO
  FIXTURE_FPR=$(cat "$BATS_FILE_TMPDIR/fpr")
  FIXTURE_SHORT=${FIXTURE_FPR: -8}

  # Bitwarden: unlocked, one folder, the three items.
  echo '{"status":"unlocked","lastSync":"2026-01-01T00:00:00.000Z"}' >"$FAKE/bw/status.json"
  echo '[{"id":"folder-1","name":"example.releases"}]' >"$FAKE/bw/folders.json"
  printf 'GeneratedPassphrase0123456789abcdefABCDE' >"$FAKE/bw/generate"
  jq -n --rawfile key "$BATS_FILE_TMPDIR/key.asc" --rawfile rev "$BATS_FILE_TMPDIR/rev" --arg pass "$PASS" --arg fpr "$FIXTURE_FPR" \
    --arg short "$FIXTURE_SHORT" --arg cu "$CENTRAL_USER" --arg cp "$CENTRAL_PASS" \
    --arg pk "$PORTAL_KEY" --arg ps "$PORTAL_SECRET" --arg dt "$DEPLOY_TOKEN" --arg da "$DEPLOY_ACCOUNT" '
    def f($n; $v): {name: $n, value: $v, type: 1};
    [ { id: "i1", folderId: "folder-1", type: 2, name: "example.signing.key",
        notes: ($key | rtrimstr("\n")), revisionDate: "2026-01-01T00:00:00.000Z",
        fields: [f("passphrase"; $pass), f("fingerprint"; $fpr), f("short-id"; $short),
          f("revocation"; $rev | rtrimstr("\n"))] },
      { id: "i2", folderId: "folder-1", type: 2, name: "central.token",
        revisionDate: "2026-01-01T00:00:00.000Z", fields: [f("username"; $cu), f("password"; $cp)] },
      { id: "i3", folderId: "folder-1", type: 2, name: "plugin.portal.key",
        revisionDate: "2026-01-01T00:00:00.000Z", fields: [f("key"; $pk), f("secret"; $ps)] },
      { id: "i4", folderId: "folder-1", type: 2, name: "pages.deploy.token",
        revisionDate: "2026-01-01T00:00:00.000Z", fields: [f("token"; $dt), f("account-id"; $da)] } ]' \
    >"$FAKE/bw/items.json"

  # GitHub: the repository, its manifest and both environments as they should be.
  make_repo "$REPO" example
  make_repo "$OTHER" other
}

make_repo() {
  local repo=$1 project=$2 dir=$FAKE/gh/$1
  mkdir -p "$dir/env" "$dir/policies" "$dir/workflows"
  echo '{"permissions":{"admin":true}}' >"$dir/repo.json"
  cat >"$dir/secrets.yml" <<EOF
# names and Bitwarden references only
repo: $repo
folder: example.releases
check-workflow:
  file: secrets-check.yml
  tag: v0-secrets-check
environments:
  stage:
    tags: "v*"
    secrets:
      SIGNING_KEY: { item: $project.signing.key, field: notes, check: pgp-key }
      SIGNING_KEY_ID: { item: $project.signing.key, field: short-id, check: key-id, key: SIGNING_KEY }
      SIGNING_KEY_PASSWORD: { item: $project.signing.key, field: passphrase, check: unlocks-key, key: SIGNING_KEY }
      CENTRAL_USERNAME: { item: central.token, field: username, check: token }
      CENTRAL_PASSWORD: { item: central.token, field: password, check: token }
  release:
    required-reviewer: true
    secrets:
      CENTRAL_USERNAME: { item: central.token, field: username, check: token }
      CENTRAL_PASSWORD: { item: central.token, field: password, check: token }
      PORTAL_KEY: { item: plugin.portal.key, field: key, check: token }
      PORTAL_SECRET: { item: plugin.portal.key, field: secret, check: token }
EOF
  local policy='{"protected_branches":false,"custom_branch_policies":true}'
  jq -n --argjson p "$policy" '{name: "stage", deployment_branch_policy: $p, protection_rules: [{type: "branch_policy"}]}' >"$dir/env/stage.json"
  jq -n --argjson p "$policy" '{name: "release", deployment_branch_policy: $p,
    protection_rules: [{type: "required_reviewers", reviewers: [{type: "User", reviewer: {login: "example-owner"}}]}, {type: "branch_policy"}]}' >"$dir/env/release.json"
  for env in stage release; do
    echo '{"branch_policies":[{"id":1,"name":"v*","type":"tag"}]}' >"$dir/policies/$env.json"
  done
  touch "$dir/workflows/secrets-check.yml"
}

# The repository's own secrets, a preview's deploy token: added to the manifest beside its
# environments, or (repo_only_manifest) in place of them.
REPO_BLOCK='repository:
  secrets:
    DEPLOY_TOKEN: { item: pages.deploy.token, field: token, check: token }
    DEPLOY_ACCOUNT_ID: { item: pages.deploy.token, field: account-id, check: token }'

add_repo_block() {
  printf '%s\n' "$REPO_BLOCK" >>"$FAKE/gh/$REPO/secrets.yml"
}

repo_only_manifest() {
  printf 'repo: %s\nfolder: example.releases\n%s\n' "$REPO" "$REPO_BLOCK" >"$FAKE/gh/$REPO/secrets.yml"
}

# set_field ITEM FIELD VALUE: changes the fake vault. VALUE may hold newlines.
set_field() {
  local tmp=$FAKE/bw/items.tmp
  if [[ $2 == notes ]]; then
    jq --arg i "$1" --arg v "$3" 'map(if .name == $i then .notes = $v else . end)' "$FAKE/bw/items.json" >"$tmp"
  else
    jq --arg i "$1" --arg f "$2" --arg v "$3" \
      'map(if .name == $i then .fields = [.fields[] | if .name == $f then .value = $v else . end] else . end)' \
      "$FAKE/bw/items.json" >"$tmp"
  fi
  mv "$tmp" "$FAKE/bw/items.json"
}

run_tool() {
  run bash "$SCRIPT" "$@"
}

refute_secret_set() {
  if [[ -s $FAKE/sets.log ]] || grep -q '^gh secret set' "$FAKE/calls.log"; then
    echo "a secret was set:" >&2
    cat "$FAKE/calls.log" >&2
    return 1
  fi
}

assert_temp_cleaned() {
  local left
  left=$(find "$GH_SECRETS_BW_TMP" -mindepth 1 2>/dev/null | head -5)
  [[ -z $left ]] || {
    echo "left behind: $left" >&2
    return 1
  }
}

assert_gnupg_untouched() {
  [[ $(find "$HOME/.gnupg" -mindepth 1 | wc -l | tr -d ' ') == 1 ]] || {
    echo "~/.gnupg changed:" >&2
    find "$HOME/.gnupg" >&2
    return 1
  }
  [[ $(cat "$HOME/.gnupg/sentinel") == "the user's own keyring" ]]
}

# No value ever in a command line: none of them appears in any call's arguments.
assert_no_value_in_argv() {
  local v
  for v in "$PASS" "$CENTRAL_USER" "$CENTRAL_PASS" "$PORTAL_KEY" "$PORTAL_SECRET" "$DEPLOY_TOKEN" "$DEPLOY_ACCOUNT" \
    "PGP PRIVATE KEY" GeneratedPassphrase; do
    if grep -qF -- "$v" "$FAKE/calls.log"; then
      echo "a value reached a command line: $v" >&2
      return 1
    fi
  done
}

teardown_fakes() {
  [[ -z ${GH_SECRETS_BW_TMP:-} ]] || rm -rf "$GH_SECRETS_BW_TMP"
}
