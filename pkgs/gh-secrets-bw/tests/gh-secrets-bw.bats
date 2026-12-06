#!/usr/bin/env bats
# gh-secrets-bw against a fake Bitwarden and a fake GitHub. Every way a value can be wrong must
# stop `sync` before a single `gh secret set`; the sound case sets each name in its environment,
# values on stdin only.

load helpers

setup_file() {
  make_fixture_key
}

setup() {
  setup_fakes
}

teardown() {
  teardown_fakes
}

# --- sound -------------------------------------------------------------------------------------

@test "check passes on a sound vault and repository, and says what to sync" {
  run_tool check --repo "$REPO"
  echo "$output"
  [[ $status == 0 ]]
  [[ $output == *"ok    stage/SIGNING_KEY: a private key, $FIXTURE_FPR"* ]]
  [[ $output == *"stage/SIGNING_KEY_PASSWORD: unlocks the key"* ]]
  [[ $output == *"sync  stage/SIGNING_KEY: not on GitHub yet"* ]]
  refute_secret_set
  assert_temp_cleaned
  assert_gnupg_untouched
}

@test "sync sets the right names in the right environments, values on stdin only" {
  run_tool sync --repo "$REPO"
  echo "$output"
  [[ $status == 0 ]]
  local d=$FAKE/gh/$REPO/secrets
  [[ $(cat "$d/stage/SIGNING_KEY") == "$(cat "$BATS_FILE_TMPDIR/key.asc")" ]]
  [[ $(tail -c 1 "$d/stage/SIGNING_KEY") == - ]]
  [[ $(cat "$d/stage/SIGNING_KEY_ID") == "$FIXTURE_SHORT" ]]
  [[ $(cat "$d/stage/SIGNING_KEY_PASSWORD") == "$PASS" ]]
  [[ $(cat "$d/stage/CENTRAL_USERNAME") == "$CENTRAL_USER" ]]
  [[ $(cat "$d/release/CENTRAL_PASSWORD") == "$CENTRAL_PASS" ]]
  [[ $(cat "$d/release/PORTAL_KEY") == "$PORTAL_KEY" ]]
  [[ $(cat "$d/release/PORTAL_SECRET") == "$PORTAL_SECRET" ]]
  # stage has five, release four, and nothing else anywhere.
  [[ $(grep -c "^set $REPO stage " "$FAKE/sets.log") == 5 ]]
  [[ $(grep -c "^set $REPO release " "$FAKE/sets.log") == 4 ]]
  [[ ! -e $FAKE/gh/$REPO/secrets/release/SIGNING_KEY ]]
  ! grep -q "$OTHER" "$FAKE/sets.log"
  # Exact bytes: no newline added.
  [[ $(wc -c <"$d/stage/SIGNING_KEY_ID" | tr -d ' ') == 8 ]]
  assert_no_value_in_argv
  [[ $output == *"set ("* ]]
  # The check workflow ran on its tag, and the tag is gone.
  grep -q "secrets-check.yml --repo $REPO --ref v0-secrets-check" "$FAKE/dispatched.log"
  [[ ! -e $FAKE/gh/$REPO/tag ]]
  [[ $output == *"CI: secrets-check.yml passed"*"/actions/runs/99)"* ]]
  assert_temp_cleaned
  assert_gnupg_untouched
}

@test "sync reports a failed check workflow, and still deletes its tag" {
  touch "$FAKE/gh/$REPO/run-fails"
  run_tool sync --repo "$REPO"
  [[ $status != 0 ]]
  [[ $output == *"FAIL  CI: secrets-check.yml failed"* ]]
  [[ ! -e $FAKE/gh/$REPO/tag ]]
}

@test "sync --dry-run checks and sets nothing" {
  run_tool sync --repo "$REPO" --dry-run
  [[ $status == 0 ]]
  [[ $output == *"would set stage/SIGNING_KEY from \"example.signing.key\" field notes"* ]]
  refute_secret_set
}

@test "every gh call names the repository, and bw alone gets BW_SESSION" {
  run_tool sync --repo "$REPO"
  [[ $status == 0 ]]
  # The fake gh exits 71 if BW_SESSION reaches it; every secret call carries --repo.
  ! grep '^gh secret' "$FAKE/calls.log" | grep -v -- "--repo $REPO"
  ! grep '^gh api' "$FAKE/calls.log" | grep -v -e "repos/$REPO" -e ' user$'
}

# --- each must stop sync before any gh secret set ----------------------------------------------

@test "stops: a locked vault" {
  echo '{"status":"locked"}' >"$FAKE/bw/status.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 ]]
  [[ $output == *"the vault is locked"* && $output == *'fix: export BW_SESSION="$(bw unlock --raw)"'* ]]
  [[ $output == *"nothing was set on GitHub"* ]]
  refute_secret_set
}

@test "stops: not logged in" {
  echo '{"status":"unauthenticated"}' >"$FAKE/bw/status.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"fix: bw login"* ]]
  refute_secret_set
}

@test "stops: a sync that fails" {
  touch "$FAKE/bw/sync-fails"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *'`bw sync` failed'* ]]
  refute_secret_set
}

@test "stops: a missing item" {
  jq 'map(select(.name != "plugin.portal.key"))' "$FAKE/bw/items.json" >"$FAKE/bw/x" && mv "$FAKE/bw/x" "$FAKE/bw/items.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 ]]
  [[ $output == *'release/PORTAL_KEY: no item "plugin.portal.key"'* ]]
  refute_secret_set
}

@test "stops: an item in another folder, and says which and where to move it" {
  echo '[{"id":"folder-1","name":"example.releases"},{"id":"folder-2","name":"release.secrets"}]' >"$FAKE/bw/folders.json"
  jq 'map(if .name == "example.signing.key" then .folderId = "folder-2" else . end)' "$FAKE/bw/items.json" >"$FAKE/bw/x" && mv "$FAKE/bw/x" "$FAKE/bw/items.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 ]]
  [[ $output == *'no item "example.signing.key" in Bitwarden'"'"'s "example.releases" folder; it'"'"'s in "release.secrets"'* ]]
  [[ $output == *'move it to "example.releases"'* ]]
  refute_secret_set
}

@test "stops: a missing field" {
  jq 'map(if .name == "central.token" then .fields = [.fields[] | select(.name != "password")] else . end)' \
    "$FAKE/bw/items.json" >"$FAKE/bw/x" && mv "$FAKE/bw/x" "$FAKE/bw/items.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 ]]
  [[ $output == *'the item has no such field'* && $output == *'add a custom field named exactly "password"'* ]]
  refute_secret_set
}

@test "stops: a missing folder" {
  echo '[]' >"$FAKE/bw/folders.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *'no folder "example.releases"'* ]]
  refute_secret_set
}

@test "stops: an empty value" {
  set_field "plugin.portal.key" secret ""
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"release/PORTAL_SECRET"*": empty"* ]]
  refute_secret_set
}

@test "stops: a value with a trailing newline" {
  set_field "central.token" password "$CENTRAL_PASS"$'\n'
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"begins or ends with a space or a newline"* ]]
  refute_secret_set
}

@test "stops: a token with a line break inside" {
  set_field "central.token" username "central"$'\n'"user"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"a line break or a control character inside it"* ]]
  refute_secret_set
}

@test "stops: a wrong passphrase" {
  set_field "example.signing.key" passphrase "not-the-passphrase"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"doesn't unlock the key in stage/SIGNING_KEY"* ]]
  refute_secret_set
  assert_temp_cleaned
}

@test "stops: a short id that doesn't match the key" {
  set_field "example.signing.key" short-id "DEADBEEF"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"DEADBEEF isn't the key in stage/SIGNING_KEY, whose short id is $FIXTURE_SHORT"* ]]
  [[ $output == *"fix: set the field to $FIXTURE_SHORT"* ]]
  refute_secret_set
}

@test "stops: a whole fingerprint where the short id goes" {
  set_field "example.signing.key" short-id "$FIXTURE_FPR"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"isn't a short key id, 8 hex digits"* ]]
  refute_secret_set
}

@test "stops: an empty export (the key's notes empty)" {
  set_field "example.signing.key" notes ""
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"stage/SIGNING_KEY"*": empty"* ]]
  refute_secret_set
}

@test "stops: a public key where the private key goes" {
  set_field "example.signing.key" notes $'-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nxyz\n-----END PGP PUBLIC KEY BLOCK-----'
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"isn't an armored private key"* ]]
  refute_secret_set
}

@test "stops: a key that's garbage inside its armor" {
  set_field "example.signing.key" notes $'-----BEGIN PGP PRIVATE KEY BLOCK-----\n\nnot a key\n-----END PGP PRIVATE KEY BLOCK-----'
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"gpg can't read it as a key"* ]]
  refute_secret_set
}

@test "stops: a missing environment" {
  rm "$FAKE/gh/$REPO/env/release.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"has no release environment"* ]]
  [[ $output == *"fix: gh-secrets-bw envs --repo $REPO"* ]]
  refute_secret_set
}

@test "stops: an environment any branch may deploy to" {
  jq '.deployment_branch_policy = null' "$FAKE/gh/$REPO/env/stage.json" >"$FAKE/x" && mv "$FAKE/x" "$FAKE/gh/$REPO/env/stage.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"stage lets any branch or tag deploy"* ]]
  refute_secret_set
}

@test "stops: an extra branch allowed to deploy" {
  echo '{"branch_policies":[{"id":1,"name":"v*","type":"tag"},{"id":7,"name":"main","type":"branch"}]}' >"$FAKE/gh/$REPO/policies/stage.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"stage also lets the branch main deploy"* ]]
  [[ $output == *"deployment-branch-policies/7"* ]]
  refute_secret_set
}

@test "stops: release without its required reviewer" {
  jq '.protection_rules = [{type: "branch_policy"}]' "$FAKE/gh/$REPO/env/release.json" >"$FAKE/x" && mv "$FAKE/x" "$FAKE/gh/$REPO/env/release.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"release has no required reviewer"* ]]
  refute_secret_set
}

@test "stops: no --repo, run from inside another repository's folder" {
  mkdir -p "$BATS_TEST_TMPDIR/other/.github"
  cp "$FAKE/gh/$OTHER/secrets.yml" "$BATS_TEST_TMPDIR/other/.github/"
  git -C "$BATS_TEST_TMPDIR/other" init -q
  git -C "$BATS_TEST_TMPDIR/other" remote add origin "https://github.com/$OTHER.git"
  cd "$BATS_TEST_TMPDIR/other"
  run bash "$SCRIPT" sync
  [[ $status == 1 && $output == *"never taken from the folder you're in"* ]]
  [[ ! -s $FAKE/calls.log ]]
  refute_secret_set
}

@test "inside another repository's folder, --repo alone decides, and GH_REPO is ignored" {
  mkdir -p "$BATS_TEST_TMPDIR/other/.github"
  printf 'repo: %s\n' "$OTHER" >"$BATS_TEST_TMPDIR/other/.github/secrets.yml"
  cd "$BATS_TEST_TMPDIR/other"
  GH_REPO=$OTHER run bash "$SCRIPT" sync --repo "$REPO"
  echo "$output"
  [[ $status == 0 ]]
  ! grep -q "$OTHER" "$FAKE/calls.log"
  ! grep -q "$OTHER" "$FAKE/sets.log"
}

@test "stops: a manifest written for another repository" {
  cp "$FAKE/gh/$OTHER/secrets.yml" "$FAKE/gh/$REPO/secrets.yml"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"its repo is $OTHER, not $REPO"* ]]
  refute_secret_set
}

@test "stops: no manifest" {
  rm "$FAKE/gh/$REPO/secrets.yml"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"has no .github/secrets.yml"* ]]
  refute_secret_set
}

@test "stops: a gh login that can't administer the repository" {
  echo '{"permissions":{"admin":false}}' >"$FAKE/gh/$REPO/repo.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"can't administer $REPO"* ]]
  refute_secret_set
}

@test "stops: the key on neither keyserver" {
  echo 404 >"$FAKE/keyserver-code"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"is on neither keyserver"* ]]
  refute_secret_set
}

# --- what check reports ------------------------------------------------------------------------

@test "check says which secrets are older than their Bitwarden item, and which are extra" {
  local d=$FAKE/gh/$REPO/secrets/release
  mkdir -p "$d"
  echo 2025-06-01T00:00:00Z >"$d/PORTAL_KEY.at"
  echo 2026-06-01T00:00:00Z >"$d/PORTAL_SECRET.at"
  echo 2026-06-01T00:00:00Z >"$d/SIGNING_KEY.at"
  run_tool check --repo "$REPO"
  [[ $status == 0 ]]
  [[ $output == *"release/PORTAL_KEY: GitHub's (2025-06-01T00:00:00Z) is older than \"plugin.portal.key\""* ]]
  [[ $output == *"ok    release/PORTAL_SECRET: on GitHub"* ]]
  [[ $output == *"release/SIGNING_KEY is on GitHub but not in .github/secrets.yml"* ]]
}

# --- repository secrets ------------------------------------------------------------------------

@test "sync sets repository secrets beside the environments', values on stdin only" {
  add_repo_block
  run_tool sync --repo "$REPO"
  echo "$output"
  [[ $status == 0 ]]
  local d=$FAKE/gh/$REPO/secrets/@repo
  [[ $(cat "$d/DEPLOY_TOKEN") == "$DEPLOY_TOKEN" ]]
  [[ $(cat "$d/DEPLOY_ACCOUNT_ID") == "$DEPLOY_ACCOUNT" ]]
  [[ $(wc -c <"$d/DEPLOY_TOKEN" | tr -d ' ') == "${#DEPLOY_TOKEN}" ]]
  [[ $(grep -c "^set $REPO @repo " "$FAKE/sets.log") == 2 ]]
  [[ $(grep -c "^set $REPO stage " "$FAKE/sets.log") == 5 ]]
  [[ $(grep -c "^set $REPO release " "$FAKE/sets.log") == 4 ]]
  # The repository's are set without --env, and nothing of theirs reaches an environment.
  grep -qx "gh secret set DEPLOY_TOKEN --repo $REPO" "$FAKE/calls.log"
  [[ ! -e $FAKE/gh/$REPO/secrets/stage/DEPLOY_TOKEN ]]
  [[ $output == *"ok    repo/DEPLOY_TOKEN: set ("* ]]
  assert_no_value_in_argv
  assert_temp_cleaned
  assert_gnupg_untouched
}

@test "a manifest with only repository secrets checks, syncs and needs no environment" {
  repo_only_manifest
  run_tool check --repo "$REPO"
  echo "$output"
  [[ $status == 0 ]]
  [[ $output == *"repo (repository secrets"* ]]
  [[ $output == *"sync  repo/DEPLOY_TOKEN: not on GitHub yet"* ]]
  ! grep -q environments "$FAKE/calls.log"
  run_tool sync --repo "$REPO" --dry-run
  [[ $status == 0 && $output == *'would set repo/DEPLOY_ACCOUNT_ID from "pages.deploy.token" field account-id'* ]]
  refute_secret_set
  run_tool sync --repo "$REPO"
  echo "$output"
  [[ $status == 0 ]]
  [[ $(cat "$FAKE/gh/$REPO/secrets/@repo/DEPLOY_ACCOUNT_ID") == "$DEPLOY_ACCOUNT" ]]
  [[ $(wc -l <"$FAKE/sets.log" | tr -d ' ') == 2 ]]
  ! grep -q -- '--env' "$FAKE/calls.log"
  assert_no_value_in_argv
  run_tool envs --repo "$REPO"
  [[ $status == 0 && $output == *"lists no environments: repository secrets need none"* ]]
}

@test "stops: a missing repository item, before any secret, repository's or environment's" {
  add_repo_block
  jq 'map(select(.name != "pages.deploy.token"))' "$FAKE/bw/items.json" >"$FAKE/bw/x" && mv "$FAKE/bw/x" "$FAKE/bw/items.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 ]]
  [[ $output == *'repo/DEPLOY_TOKEN: no item "pages.deploy.token"'* ]]
  [[ $output == *"nothing was set on GitHub"* ]]
  refute_secret_set
}

@test "stops: a missing repository field" {
  add_repo_block
  jq 'map(if .name == "pages.deploy.token" then .fields = [.fields[] | select(.name != "account-id")] else . end)' \
    "$FAKE/bw/items.json" >"$FAKE/bw/x" && mv "$FAKE/bw/x" "$FAKE/bw/items.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 ]]
  [[ $output == *'repo/DEPLOY_ACCOUNT_ID ("pages.deploy.token" field account-id): the item has no such field'* ]]
  refute_secret_set
}

@test "stops: an environment's missing field stops the repository's secrets too" {
  add_repo_block
  jq 'map(if .name == "plugin.portal.key" then .fields = [.fields[] | select(.name != "secret")] else . end)' \
    "$FAKE/bw/items.json" >"$FAKE/bw/x" && mv "$FAKE/bw/x" "$FAKE/bw/items.json"
  run_tool sync --repo "$REPO"
  [[ $status == 1 ]]
  [[ $output == *"ok    repo/DEPLOY_TOKEN: set, one line"* ]]
  [[ $output == *'release/PORTAL_SECRET ("plugin.portal.key" field secret): the item has no such field'* ]]
  refute_secret_set
}

@test "stops: a repository secret with stray whitespace" {
  repo_only_manifest
  set_field "pages.deploy.token" token "$DEPLOY_TOKEN"$'\n'
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"repo/DEPLOY_TOKEN"*"begins or ends with a space or a newline"* ]]
  refute_secret_set
  set_field "pages.deploy.token" token " $DEPLOY_TOKEN"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"begins or ends with a space or a newline"* ]]
  refute_secret_set
}

@test "check says which repository secrets are older than their Bitwarden item, and which are extra" {
  repo_only_manifest
  local d=$FAKE/gh/$REPO/secrets/@repo
  mkdir -p "$d"
  echo 2025-06-01T00:00:00Z >"$d/DEPLOY_TOKEN.at"
  echo 2026-06-01T00:00:00Z >"$d/DEPLOY_ACCOUNT_ID.at"
  echo 2026-06-01T00:00:00Z >"$d/OLD_TOKEN.at"
  run_tool check --repo "$REPO"
  echo "$output"
  [[ $status == 0 ]]
  [[ $output == *"sync  repo/DEPLOY_TOKEN: GitHub's (2025-06-01T00:00:00Z) is older than \"pages.deploy.token\""* ]]
  [[ $output == *"ok    repo/DEPLOY_ACCOUNT_ID: on GitHub"* ]]
  [[ $output == *"repo/OLD_TOKEN is on GitHub but not in .github/secrets.yml"*"(gh secret delete OLD_TOKEN --repo $REPO)"* ]]
  [[ $output == *"Ready: 1 secret(s) to set"* ]]
}

@test "stops: a signing key in repository secrets, which every branch could read" {
  printf 'repository:\n  secrets:\n    SIGNING_KEY: { item: example.signing.key, field: notes, check: pgp-key }\n    SIGNING_KEY_PASSWORD: { item: example.signing.key, field: passphrase, check: unlocks-key, key: SIGNING_KEY }\n' \
    >>"$FAKE/gh/$REPO/secrets.yml"
  run_tool sync --repo "$REPO"
  echo "$output"
  [[ $status == 1 ]]
  [[ $output == *"repo/SIGNING_KEY has check pgp-key: a signing key in repository secrets"* ]]
  [[ $output == *"repo/SIGNING_KEY_PASSWORD has check unlocks-key"* ]]
  [[ $output == *"put it in an environment only tags may deploy to"* ]]
  refute_secret_set
}

@test "stops: an environment named repo beside repository:" {
  add_repo_block
  sed -i.bak 's/^  stage:/  repo:/' "$FAKE/gh/$REPO/secrets.yml"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"an environment named repo clashes with repository:"* ]]
  refute_secret_set
}

@test "stops: a manifest with neither environments nor repository secrets" {
  printf 'repo: %s\nfolder: example.releases\n' "$REPO" >"$FAKE/gh/$REPO/secrets.yml"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"it lists no environments and no repository secrets"* ]]
  printf 'repo: %s\nrepository:\n  secrets: {}\n' "$REPO" >"$FAKE/gh/$REPO/secrets.yml"
  run_tool sync --repo "$REPO"
  [[ $status == 1 && $output == *"repo lists no secrets"* ]]
  refute_secret_set
}

# --- envs --------------------------------------------------------------------------------------

@test "envs makes missing environments, the tag rule and the reviewer, and is idempotent" {
  rm -rf "$FAKE/gh/$REPO/env" "$FAKE/gh/$REPO/policies"
  run_tool envs --repo "$REPO"
  echo "$output"
  [[ $status == 0 ]]
  [[ $(jq -r '.branch_policies[] | "\(.type) \(.name)"' "$FAKE/gh/$REPO/policies/stage.json") == "tag v*" ]]
  jq -e '.protection_rules[] | select(.type == "required_reviewers") | .reviewers[0].reviewer.id == 4242' "$FAKE/gh/$REPO/env/release.json"
  ! jq -e '.protection_rules[] | select(.type == "required_reviewers")' "$FAKE/gh/$REPO/env/stage.json"
  run_tool envs --repo "$REPO"
  [[ $status == 0 ]]
  [[ $(jq '.branch_policies | length' "$FAKE/gh/$REPO/policies/release.json") == 1 ]]
  [[ $(jq '[.protection_rules[] | select(.type == "required_reviewers")] | length' "$FAKE/gh/$REPO/env/release.json") == 1 ]]
  refute_secret_set
}

# --- keygen ------------------------------------------------------------------------------------

@test "keygen makes, proves and stores a key with real gpg, and never touches ~/.gnupg" {
  echo '[]' >"$FAKE/bw/folders.json"
  echo '[]' >"$FAKE/bw/items.json"
  run_tool keygen example-project --name "Example Person" --email person@example.com
  echo "$output"
  [[ $status == 0 ]]
  [[ $output == *"made the folder \"release.secrets\""* ]]
  [[ $output == *"proved: the exported key, alone, signs with its passphrase"* ]]
  [[ $output == *"read back and compared"* ]]
  local item
  item=$(jq -c '.[] | select(.name == "example-project.signing.key")' "$FAKE/bw/items.json")
  local fpr short
  fpr=$(jq -r '.fields[] | select(.name == "fingerprint") | .value' <<<"$item")
  short=$(jq -r '.fields[] | select(.name == "short-id") | .value' <<<"$item")
  [[ $fpr =~ ^[0-9A-F]{40}$ && $short == "${fpr: -8}" ]]
  [[ $(jq -r '.fields[] | select(.name == "passphrase") | .value' <<<"$item") == GeneratedPassphrase0123456789abcdefABCDE ]]
  [[ $(jq -r .notes <<<"$item") == "-----BEGIN PGP PRIVATE KEY BLOCK-----"* ]]
  [[ $(jq -r '.fields[] | select(.name == "revocation") | .value' <<<"$item") == *"revocation certificate"* ]]
  # The stored key, by itself, unlocks with the stored passphrase and is RSA 4096.
  local h
  h=$(mktemp -d "${GH_SECRETS_BW_TEST_TMP:-/tmp}"/ghsbwv.XXXXXX)
  jq -r .notes <<<"$item" | gpg --homedir "$h" --batch --quiet --import 2>/dev/null
  gpg --homedir "$h" --with-colons --list-secret-keys | grep -q "^sec:[^:]*:4096:1:"
  gpg --homedir "$h" --with-colons --list-secret-keys | grep -q "^uid:.*Example Person (example-project release signing) <person@example.com>"
  echo data >"$h/d"
  gpg --homedir "$h" --batch --pinentry-mode loopback --passphrase-fd 3 --detach-sign "$h/d" \
    3< <(printf 'GeneratedPassphrase0123456789abcdefABCDE')
  gpgconf --homedir "$h" --kill all 2>/dev/null || true
  rm -rf "$h"
  # Sent to both keyservers, and keys.openpgp.org asked to email.
  grep -q 'keyserver.ubuntu.com/pks/add' "$FAKE/curl.log"
  grep -q 'keys.openpgp.org/vks/v1/upload' "$FAKE/curl.log"
  grep -q 'keys.openpgp.org/vks/v1/request-verify' "$FAKE/curl.log"
  assert_no_value_in_argv
  assert_temp_cleaned
  assert_gnupg_untouched
}

@test "keygen takes name and email from its settings" {
  GH_SECRETS_BW_NAME="Setting Person" GH_SECRETS_BW_EMAIL=setting@example.com GH_SECRETS_BW_FOLDER="example.releases" \
    run_tool keygen example-two
  [[ $status == 0 ]]
  [[ $output == *"Setting Person (example-two release signing) <setting@example.com>"* ]]
  jq -e '.[] | select(.name == "example-two.signing.key") | .folderId == "folder-1"' "$FAKE/bw/items.json"
}

@test "keygen --repo stores in the folder the repository's manifest names, where sync looks" {
  echo '[{"id":"folder-1","name":"example.releases"}]' >"$FAKE/bw/folders.json"
  echo '[]' >"$FAKE/bw/items.json"
  GH_SECRETS_BW_FOLDER="release.secrets" run_tool keygen example --repo "$REPO" --name "Example Person" --email person@example.com
  echo "$output"
  [[ $status == 0 ]]
  jq -e '.[] | select(.name == "example.signing.key") | .folderId == "folder-1"' "$FAKE/bw/items.json"
  [[ $(jq length "$FAKE/bw/folders.json") == 1 ]]
}

@test "keygen without --repo says which folder it used" {
  echo '[]' >"$FAKE/bw/folders.json"
  echo '[]' >"$FAKE/bw/items.json"
  run_tool keygen example-three --name "Example Person" --email person@example.com
  [[ $status == 0 && $output == *'no --repo, so the folder is "release.secrets"'* ]]
}

@test "keygen refuses a name or address with quote marks in it, as a user id is public for good" {
  echo '[]' >"$FAKE/bw/items.json"
  run_tool keygen example-four --name "'Example Person'" --email person@example.com
  [[ $status == 1 && $output == *"has quote marks in it"* ]]
  [[ $(jq length "$FAKE/bw/items.json") == 0 ]]
  assert_temp_cleaned
}

@test "keygen refuses to replace a key Bitwarden already has" {
  GH_SECRETS_BW_FOLDER="example.releases" run_tool keygen example --name "Example Person" --email person@example.com
  [[ $status == 1 && $output == *'already has "example.signing.key"'* ]]
  assert_temp_cleaned
}

@test "keygen stops on an empty export, saving nothing" {
  mkdir -p "$BATS_TEST_TMPDIR/gpgbin"
  local real
  real=$(command -v gpg)
  cat >"$BATS_TEST_TMPDIR/gpgbin/gpg" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do [[ \$a == --export-secret-keys ]] && exit 0; done
exec "$real" "\$@"
EOF
  chmod +x "$BATS_TEST_TMPDIR/gpgbin/gpg"
  echo '[]' >"$FAKE/bw/items.json"
  PATH="$BATS_TEST_TMPDIR/gpgbin:$PATH" run_tool keygen example-project --name "Example Person" --email person@example.com
  [[ $status == 1 && $output == *"the export isn't a private key"* ]]
  [[ $(jq length "$FAKE/bw/items.json") == 0 ]]
  ! grep -q 'bw create item' "$FAKE/calls.log"
  [[ ! -s $FAKE/curl.log ]]
  assert_temp_cleaned
  assert_gnupg_untouched
}

@test "keygen stops on a locked vault before making anything" {
  echo '{"status":"locked"}' >"$FAKE/bw/status.json"
  run_tool keygen example-project --name "Example Person" --email person@example.com
  [[ $status == 1 && $output == *"locked"* ]]
  [[ -z $(find "$GH_SECRETS_BW_TMP" -mindepth 1) ]]
}

@test "keygen needs a name and an address" {
  run_tool keygen example-project --name "Example Person"
  [[ $status == 1 && $output == *"--email"* ]]
  run_tool keygen example-project --email person@example.com
  [[ $status == 1 && $output == *"--name"* ]]
}

@test "keyserver reports a key on both servers, or on neither" {
  run_tool keyserver "$FIXTURE_FPR"
  [[ $status == 0 && $output == *"on keys.openpgp.org and keyserver.ubuntu.com"* ]]
  echo 404 >"$FAKE/keyserver-code"
  run_tool keyserver "$FIXTURE_FPR"
  [[ $status == 1 && $output == *"on neither keyserver"* ]]
}

# --- import-key --------------------------------------------------------------------------------

# Your own keyring, at a path short enough for gpg-agent's socket.
import_fixture_into_keyring() {
  GNUPGHOME=$(mktemp -d "${GH_SECRETS_BW_TEST_TMP:-/tmp}"/ghsbwg.XXXXXX)
  export GNUPGHOME
  gpg --batch --quiet --import "$BATS_FILE_TMPDIR/key.asc" 2>/dev/null
}

forget_keyring() {
  gpgconf --kill gpg-agent 2>/dev/null || true
  rm -rf "$GNUPGHOME"
}

@test "import-key moves a key from your keyring into Bitwarden, proved first" {
  import_fixture_into_keyring
  run bash -c 'printf "%s\n" "$1" | bash "$2" import-key example-three "$3" --folder "example.releases"' _ "$PASS" "$SCRIPT" "$FIXTURE_FPR"
  echo "$output"
  forget_keyring
  [[ $status == 0 ]]
  [[ $output == *"proved: the exported key, alone, signs with its passphrase"* ]]
  local item
  item=$(jq -c '.[] | select(.name == "example-three.signing.key")' "$FAKE/bw/items.json")
  [[ $(jq -r '.fields[] | select(.name == "short-id") | .value' <<<"$item") == "$FIXTURE_SHORT" ]]
  [[ $(jq -r '.fields[] | select(.name == "passphrase") | .value' <<<"$item") == "$PASS" ]]
  [[ $(jq -r .notes <<<"$item") == "-----BEGIN PGP PRIVATE KEY BLOCK-----"* ]]
  assert_no_value_in_argv
  assert_temp_cleaned
}

@test "import-key stops on a wrong passphrase, saving nothing" {
  import_fixture_into_keyring
  run bash -c 'printf "wrong\n" | bash "$1" import-key example-three "$2" --folder "example.releases"' _ "$SCRIPT" "$FIXTURE_FPR"
  forget_keyring
  [[ $status == 1 && $output == *"a wrong passphrase?"* ]]
  ! jq -e '.[] | select(.name == "example-three.signing.key")' "$FAKE/bw/items.json"
  assert_temp_cleaned
}

# --- revoke ------------------------------------------------------------------------------------

@test "revoke sends the revoked key to both keyservers and renames the item, kept" {
  run_tool revoke example --repo "$REPO" --yes
  echo "$output"
  [[ $status == 0 ]]
  [[ $output == *"revoked $FIXTURE_FPR in a throwaway keyring"* ]]
  grep -q 'keyserver.ubuntu.com/pks/add' "$FAKE/curl.log"
  grep -q 'keys.openpgp.org/vks/v1/upload' "$FAKE/curl.log"
  ! grep -q 'request-verify' "$FAKE/curl.log"
  # What went out is the public key, revoked: never the private key.
  ! grep -q 'PRIVATE KEY' "$FAKE/posted.log"
  local h
  h=$(mktemp -d "${GH_SECRETS_BW_TEST_TMP:-/tmp}"/ghsbwr.XXXXXX)
  gpg --homedir "$h" --batch --quiet --import <"$FAKE/posted.log" 2>/dev/null || true
  [[ $(gpg --homedir "$h" --with-colons --list-keys "$FIXTURE_FPR" | awk -F: '/^pub:/ { print $2 }') == r ]]
  gpgconf --homedir "$h" --kill all 2>/dev/null || true
  rm -rf "$h"
  # Kept under a new name, everything in it; the old name is free for keygen.
  local renamed
  renamed=$(jq -r '.[] | select(.id == "i1") | .name' "$FAKE/bw/items.json")
  [[ $renamed == "example.signing.key.revoked.$(date +%F)" ]]
  [[ $(jq -r '.[] | select(.id == "i1") | .notes' "$FAKE/bw/items.json") == "-----BEGIN PGP PRIVATE KEY BLOCK-----"* ]]
  [[ $(jq '[.[] | select(.name == "example.signing.key")] | length' "$FAKE/bw/items.json") == 0 ]]
  assert_no_value_in_argv
  assert_temp_cleaned
  assert_gnupg_untouched
}

@test "revoke without a terminal or --yes sends nothing" {
  run_tool revoke example --repo "$REPO" </dev/null
  [[ $status == 1 && $output == *"pass --yes"* ]]
  [[ ! -s $FAKE/curl.log || -z $(grep -E 'pks/add|vks/v1/upload' "$FAKE/curl.log") ]]
  [[ $(jq -r '.[] | select(.id == "i1") | .name' "$FAKE/bw/items.json") == "example.signing.key" ]]
  assert_temp_cleaned
}

@test "revoke stops on a certificate for another key, sending nothing" {
  local h other
  h=$(mktemp -d "${GH_SECRETS_BW_TEST_TMP:-/tmp}"/ghsbwo.XXXXXX)
  gpg --homedir "$h" --batch --quiet --pinentry-mode loopback --passphrase '' \
    --quick-gen-key "Other <other@example.com>" ed25519 sign 1y 2>/dev/null
  other=$(gpg --homedir "$h" --with-colons --list-keys | awk -F: '/^fpr:/ { print $10; exit }')
  set_field "example.signing.key" revocation "$(cat "$h/openpgp-revocs.d/$other.rev")"
  gpgconf --homedir "$h" --kill all 2>/dev/null || true
  rm -rf "$h"
  run_tool revoke example --repo "$REPO" --yes
  echo "$output"
  [[ $status == 1 && $output == *"nothing was done"* ]]
  [[ -z $(grep -E 'pks/add|vks/v1/upload' "$FAKE/curl.log" 2>/dev/null) ]]
  [[ $(jq -r '.[] | select(.id == "i1") | .name' "$FAKE/bw/items.json") == "example.signing.key" ]]
  assert_temp_cleaned
}

@test "revoke stops when the item has no revocation certificate" {
  set_field "example.signing.key" revocation ""
  run_tool revoke example --repo "$REPO" --yes
  [[ $status == 1 && $output == *"no revocation certificate"* ]]
  [[ -z $(grep -E 'pks/add|vks/v1/upload' "$FAKE/curl.log" 2>/dev/null) ]]
}

@test "revoke says how to finish when Bitwarden won't rename the item" {
  touch "$FAKE/bw/edit-fails"
  run_tool revoke example --repo "$REPO" --yes
  [[ $status == 1 && $output == *"rename it to \"example.signing.key.revoked."* ]]
  assert_temp_cleaned
}

@test "check warns on names that aren't lower case and dot separated, and still passes" {
  sed -i.bak -e 's/folder: example.releases/folder: Example Releases/' -e 's/central.token/Central token/g' "$FAKE/gh/$REPO/secrets.yml"
  echo '[{"id":"folder-1","name":"Example Releases"}]' >"$FAKE/bw/folders.json"
  jq 'map(if .name == "central.token" then .name = "Central token" else . end)' "$FAKE/bw/items.json" >"$FAKE/bw/x" && mv "$FAKE/bw/x" "$FAKE/bw/items.json"
  run_tool check --repo "$REPO"
  echo "$output"
  [[ $status == 0 ]]
  [[ $output == *'warn  folder "Example Releases": not lower case and dot separated'* ]]
  [[ $output == *'rename it "example.releases" in Bitwarden'* ]]
  [[ $output == *'warn  item "Central token": not lower case and dot separated'* ]]
  [[ $output == *'rename it "central.token"'* ]]
  [[ $output != *'item "example.signing.key": not'* ]]
}
