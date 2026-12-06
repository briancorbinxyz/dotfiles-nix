# gh-secrets-bw

Setting a release's secrets by hand goes wrong in quiet ways. A failed `gpg` export still
reaches GitHub, because `gh secret set` saves whatever it reads. An unset shell variable makes
gpg export every key you have. A pasted token carries a trailing newline. Each of these shows up
only when a release fails.

`gh-secrets-bw` makes Bitwarden the only place a value is typed. It sets GitHub Actions
secrets from Bitwarden, an environment's or the repository's own, and only after every value has
been checked: if anything is
wrong, nothing reaches GitHub, and each problem says how to fix it. It also makes release signing
keys with no prompts, and proves each key works before saving it.

```sh
bw login                                   # once
export BW_SESSION="$(bw unlock --raw)"     # each shell

gh-secrets-bw keygen my-project --repo me/my-project   # a signing key, into the manifest's folder
gh-secrets-bw envs  --repo me/my-project   # the environments, tag rule and reviewer
gh-secrets-bw check --repo me/my-project   # read only: what's wrong, and what to sync
gh-secrets-bw sync  --repo me/my-project   # check, then set, then prove it in CI
```

The repository is always the `--repo` you give, never the folder you're in. Give `keygen`,
`import-key` and `send-key` the `--repo` too: they then use the Bitwarden folder its manifest
names, the one `check` and `sync` look in. `--folder` overrides it; with neither, they use
`GH_SECRETS_BW_FOLDER` (default "release.secrets") and say so.

## What each command does

- **`keygen <project> [--repo R] [--name N] [--email E] [--folder F]`** makes an RSA 4096 signing key in a
  temporary gpg home, so no other key can leak out and no prompt appears. The passphrase comes
  from `bw generate` and is never shown. Before saving anything, it imports the exported key
  into a second empty home and signs and verifies with it. It saves the item
  `<project>.signing.key`, reads it back and compares. It then sends the public key to
  keyserver.ubuntu.com and keys.openpgp.org. keys.openpgp.org emails the address a link that
  publishes the key's name. Both temporary homes are wiped on every exit. It never reads or
  writes `~/.gnupg`.
- **`check --repo R [--ref REF]`** reads `.github/secrets.yml` from R's default branch (or
  REF), then checks the following, for environment and repository secrets alike, without
  changing anything:
  - Bitwarden is unlocked and synced.
  - Every item and field exists, isn't empty, and has no stray whitespace.
  - Each value passes its check (below).
  - Each signing key is on a keyserver.
  - Each environment exists, only the manifest's tags may deploy to it, and it has a required
    reviewer where the manifest asks for one.
  - It lists which secrets GitHub lacks or holds older than their Bitwarden item.
- **`envs --repo R`** creates the environments, limits deployment to the tag pattern, and adds
  you as the required reviewer where the manifest asks for one. It keeps reviewers already set,
  and is safe to run twice. Repository secrets need no environment, so it leaves them alone.
- **`sync --repo R [--dry-run]`** runs `check` and stops on any problem, before anything is set:
  a problem in one environment stops the repository's secrets too, and the other way round.
  It then sets each secret, giving `gh secret set` the value on stdin (`--env E` for an
  environment's, nothing more for the repository's), and confirms that each secret's updated
  time moved. If the manifest names a check workflow, sync runs it and waits.
  The workflow runs on a throwaway tag, because environments let only tags deploy, and the tag is
  deleted afterwards.
- **`import-key <project> <fingerprint> [--repo R]`** moves a key you already sign with from your own
  keyring into Bitwarden, as `keygen` would have stored it. It asks for the passphrase once,
  hidden, proves the key in an empty home, then saves and compares. It is the one command that
  reads your keyring, and it only exports from it.
- **`send-key <project> [--repo R]`** sends a stored key's public half to both keyservers again.
- **`keyserver <fingerprint>`** says whether each keyserver has a key.
- **`revoke <project> [--repo R] [--yes]`** revokes a stored key for good, using the revocation
  certificate `keygen` saved:
  - it applies the certificate in a throwaway keyring and checks that the key shows as revoked;
  - it asks you to type the key's short id (`--yes` skips that, for use without a terminal);
  - it sends the revoked public key to both keyservers;
  - it renames the item to `<project>.signing.key.revoked.DATE` and keeps it, so `keygen` can make the next key.

## Settings

| Setting | Flag | Default |
| --- | --- | --- |
| `GH_SECRETS_BW_NAME` | `--name` | the persona's `fullName` (home-manager) |
| `GH_SECRETS_BW_EMAIL` | `--email` | the persona's `email` (home-manager) |
| `GH_SECRETS_BW_FOLDER` | `--folder` | `release.secrets`; a manifest's `folder:` wins |

In this flake, enable it with `nominix.gh-secrets-bw.enable = true;` on a host. Its `name`,
`email` and `folder` options set the defaults above. The address should receive mail, because
of keys.openpgp.org's link.

## The manifest: `.github/secrets.yml`

Each repository lists its secrets by name, along with where Bitwarden keeps each value. It never
holds a value.

```yaml
repo: me/my-project              # must match --repo, so a copied manifest can't set the wrong one
folder: release.secrets          # the Bitwarden folder (optional)
check-workflow:                  # optional: run after sync, on a throwaway tag
  file: secrets-check.yml
  tag: v0-secrets-check          # must match the environments' tag pattern
environments:
  stage:
    tags: "v*"                   # the only refs that may deploy (default v*)
    secrets:
      SIGNING_KEY:          { item: my-project.signing.key, field: notes,      check: pgp-key }
      SIGNING_KEY_ID:       { item: my-project.signing.key, field: short-id,   check: key-id,      key: SIGNING_KEY }
      SIGNING_KEY_PASSWORD: { item: my-project.signing.key, field: passphrase, check: unlocks-key, key: SIGNING_KEY }
      REGISTRY_TOKEN:       { item: Registry token,         field: token,      check: token }
  release:
    required-reviewer: true      # envs adds you; check fails without one
    secrets:
      REGISTRY_TOKEN:       { item: Registry token,         field: token,      check: token }
repository:                      # optional: the repository's own secrets, no environment
  secrets:
    PREVIEW_DEPLOY_TOKEN:   { item: pages.token,            field: token,      check: token }
```

A manifest needs `environments:`, `repository:` or both. Output and errors call the repository's
own secrets `repo`, as in `repo/PREVIEW_DEPLOY_TOKEN`, so no environment may be named `repo`
beside a `repository:` block.

### An environment, or the repository?

A repository secret has no deployment rule in front of it. Every workflow run on a branch of
the repository can read it, the default branch or any other, so anyone who can push a branch can
read it. Pull requests from the repository's own branches get it; pull requests from forks don't
(a `pull_request_target` workflow does, so don't check out a fork's code in one).

- Put release credentials in an environment: signing keys, publishing tokens, anything only a
  tag should reach. `envs` and `check` make sure only the manifest's tags may deploy there.
- A repository secret is fine for what every branch needs anyway, such as the deploy token a
  preview site uses on each pull request.

`check` refuses a `pgp-key` or `unlocks-key` check in `repository:`. That isn't a warning
because the tool already refuses an environment that a branch may deploy to, as a branch could
reach its secrets; a repository secret is open to every branch, so a signing key there is the
same mistake, made bigger.

`field` is a custom field's name, or one of `notes`, `login.username` or `login.password`.
Items are found by exact name in the folder. Every value must be non-empty and have no leading
or trailing whitespace. The `check` adds:

| Check | Passes when |
| --- | --- |
| `token` | one line: no space, line break or control character inside |
| `crates-token` | a crates.io token: `cio` and then letters and digits |
| `pgp-key` | an armored private key, exactly one, that gpg reads and that can sign |
| `key-id` | 8 hex digits naming a signing key in `key:` (Gradle's in-memory signing wants these) |
| `unlocks-key` | the passphrase signs with the key in `key:`, and the signature verifies |

## The signing key item

`keygen` writes it. Store it this way if you bring a key of your own:

| Where | What |
| --- | --- |
| notes | the armored private key (`gpg --armor --export-secret-keys <fingerprint>`) |
| `passphrase` (hidden) | its passphrase |
| `fingerprint` | 40 hex digits |
| `short-id` | the fingerprint's last 8 |
| `revocation` (hidden) | the revocation certificate |

The key goes in the notes because Bitwarden caps a custom field at 5,000 characters *after*
encryption ([custom fields](https://bitwarden.com/help/custom-fields/)), about 3,700 before
encryption. A sign-only RSA 4096 key exports to about 3,500, too close to that cap. Notes allow
10,000 encrypted characters.

### Why RSA 4096 and not ed25519

Maven Central's [signing requirements](https://central.sonatype.org/publish/requirements/gpg/)
don't say which algorithms it accepts. Every one of its examples uses RSA. Reports that ed25519
works there are second-hand, and an older one says it was refused. Gradle's in-memory signing
handles RSA keys in releases today. So RSA is the key that is known to work end to end, and it
fits in the notes field.

## Safety

- A value never appears in an argument, an exported variable, a file left behind or the
  terminal. It reaches `gh secret set`, `gpg` (`--passphrase-fd`) and `bw create` on stdin or a
  file descriptor.
- `BW_SESSION` goes to `bw` alone. `GH_REPO` is never passed on.
- Temporary gpg homes live under `/tmp`, because gpg-agent's socket path must be short on macOS.
  They're overwritten and removed on every exit. An SSD may still keep old blocks, but the files
  only ever hold the passphrase-protected key.

## Tests

```sh
nix build .#checks.aarch64-darwin.gh-secrets-bw   # or: bats tests/ with gpg, jq, yq on PATH
```

The tests use fake `bw`, `gh` and `curl` (in `tests/fakes`), which record their arguments, and
real gpg. Each of these stops `sync` before any `gh secret set`:

- a locked vault;
- a missing item, field or folder;
- an empty value;
- a value with a trailing newline;
- a wrong passphrase;
- a short id that doesn't match the key;
- an empty key;
- a missing or open environment;
- a missing reviewer;
- a manifest for another repository;
- a run with no `--repo` inside another repository's folder;
- a missing item or field, or stray whitespace, in a repository secret, and a problem in an
  environment stopping the repository's secrets too;
- a signing key in `repository:`, an environment named `repo` beside it, or a manifest with
  neither block.

Repository secrets are set without `--env`, from stdin, on their own or beside environments, and
`check` says which are missing, older than their Bitwarden item, or not in the manifest.

`keygen` runs for real in temporary homes, and the tests check that `~/.gnupg` is untouched and
that no value reached a command line.
