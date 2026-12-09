# dotfiles-nix

Cross-platform dotfiles managed with Nix flakes and home-manager.

## Supported Platforms

| Configuration | Architecture | Use Case |
|--------------|--------------|----------|
| `aarch64-darwin` | Apple Silicon Mac | nix-darwin + home-manager + Homebrew |
| `x86_64-linux` | Intel/AMD Linux | standalone home-manager |
| `steamdeck` | Steam Deck | standalone home-manager with `deck` persona (see [Steam Deck](#steam-deck)) |
| `aarch64-linux` | ARM Linux (Pi, etc.) | standalone home-manager |
| `wsl` | WSL2 on Windows (x86_64) | standalone home-manager, CLI only (see [WSL](#wsl)) |

## Installation

> **Warning**: Installation requires `sudo` access. The install script and nix-darwin commands modify system-level configurations.

### Quick Install (recommended)

Run the bootstrap script - it handles everything (Nix, cloning, configuration):

```bash
curl -fsSL https://raw.githubusercontent.com/briancorbinxyz/dotfiles-nix/main/install.sh | bash
```

Or, if you prefer to inspect the script first:

```bash
curl -fsSL https://raw.githubusercontent.com/briancorbinxyz/dotfiles-nix/main/install.sh -o install.sh
less install.sh  # review the script
bash install.sh
```

### Manual Install

1. Install [Nix](https://nixos.org/):
```bash
sh <(curl --proto '=https' --tlsv1.2 -sSf -L https://install.determinate.systems/nix) install
```

2. Clone and apply:
```bash
git clone https://github.com/briancorbinxyz/dotfiles-nix.git ~/dotfiles-nix
cd ~/dotfiles-nix
# Then run nix-init command for your platform (see Usage below)
```

## Usage

After initial setup, use the cross-platform aliases:
```bash
nix-init      # First time setup
nix-rebuild   # Subsequent updates
```

### Manual Commands

**macOS (nix-darwin)**:
```bash
# First time (requires sudo and experimental features)
sudo nix --extra-experimental-features "nix-command flakes" run nix-darwin -- switch --flake ~/dotfiles-nix#aarch64-darwin

# Subsequent updates
sudo darwin-rebuild switch --flake ~/dotfiles-nix#aarch64-darwin
```

**Linux (standalone home-manager)** - auto-detects architecture:
```bash
# First time
nix run home-manager/master -- switch --flake ~/dotfiles-nix#$(uname -m)-linux

# Subsequent updates
home-manager switch --flake ~/dotfiles-nix#$(uname -m)-linux
```

### Steam Deck

SteamOS uses an immutable filesystem, so additional steps are required before installing Nix:

```bash
# 1. Disable read-only mode
sudo steamos-readonly disable

# 2. Create Nix directories (must be root-owned)
sudo mkdir -p /nix /nix/var /nix/var/nix /nix/var/nix/db /nix/var/nix/gcroots /nix/var/nix/profiles /nix/var/nix/temproots /nix/var/nix/userpool /nix/var/log/nix /nix/var/log/nix/drvs
sudo chown -R root:root /nix

# 3. Install Nix
sh <(curl --proto '=https' --tlsv1.2 -sSf -L https://install.determinate.systems/nix) install

# 4. Re-enable read-only mode
sudo steamos-readonly enable
```

Then apply the Steam Deck configuration (uses `deck` user persona):

```bash
# First time
nix run home-manager/master -- switch --flake ~/dotfiles-nix#steamdeck

# Subsequent updates
home-manager switch --flake ~/dotfiles-nix#steamdeck
```

> **Note**: SteamOS updates may reset the filesystem. You may need to repeat these steps after major system updates.

### WSL

The `wsl` configuration is the x86_64 Linux setup without the Linux GUI side: no Alacritty, Ghostty, Obsidian, Dropbox, nixGL, Nerd Fonts or Ollama, since Windows provides the terminal, fonts and GUI apps. `copy`/`paste` use the Windows clipboard, `open` runs `explorer.exe`, and `BROWSER` is `wslview` (or `explorer.exe` if wslu is missing).

1. From an admin PowerShell, enable WSL and install Ubuntu (enable virtualization in your BIOS first if `wsl --status` asks for it):
```powershell
wsl --install --no-distribution
wsl --install Ubuntu
```

2. Inside Ubuntu, run the [Quick Install](#quick-install-recommended). It detects WSL and applies `#wsl`. Ubuntu on WSL runs systemd by default, which the Nix daemon needs.

3. On Windows, install [MesloLGS Nerd Font](https://github.com/ryanoasis/nerd-fonts/releases) and set it as the Ubuntu profile's font in Windows Terminal, so the prompt glyphs render.

```bash
# First time
nix run home-manager/master -- switch --impure --flake ~/dotfiles-nix#wsl

# Subsequent updates
home-manager switch --impure --flake ~/dotfiles-nix#wsl
```

### llama.cpp server (WSL + RTX 5090)

The `wsl` host enables `nominix.llama` (`modules/home-manager/tools/llama.nix`): it builds `llama-cpp` with CUDA for Blackwell (sm_120) only, wraps the binaries so they find the Windows GPU driver, and runs `llama-server` as a systemd user service bound to the Tailscale address. Binding to the tailnet is what removes the need for a Windows firewall rule, and makes the API key a second lock rather than the only one.

Three prerequisites cannot be declared by home-manager — they need root or a secret:

1. **systemd inside WSL** (user services need it; recent Ubuntu images have it on):
   ```bash
   cat /etc/wsl.conf        # want: [boot] systemd=true
   ```
   If those lines are missing, add them, run `wsl --shutdown` from Windows, and reopen Ubuntu.

2. **Tailscale**, which needs root for the TUN device and a *system* systemd unit, so it is installed the Ubuntu way rather than with Nix:
   ```bash
   curl -fsSL https://tailscale.com/install.sh | sh
   sudo tailscale up --hostname=llama-5090
   ```

3. **Lingering**, so the service starts with the distro rather than with your first login:
   ```bash
   loginctl enable-linger "$USER"
   ```

Then rebuild. The first run compiles llama.cpp's CUDA kernels locally — nixpkgs' binary cache has no CUDA variant — so expect tens of minutes:

```bash
nix-rebuild              # compiles the CUDA kernels, then starts the service (sd-switch)
exec zsh                 # pick up the new llama-* aliases
llama-key                # the API key, generated at mode 0600 on first activation
llama-log                # follow it: the first start downloads the GGUF
llama-health             # curl /health on the tailnet address
llama-up / llama-down    # start or stop it by hand
```

From the Mac, or any other tailnet device:

```bash
curl http://llama-5090:8080/health
```

Worth knowing:

- **Models download again.** `-hf` saves GGUFs to `~/.cache/llama.cpp` inside Ubuntu, not to the Windows cache, so a model already pulled on the Windows side is fetched a second time.
- **A sleeping PC leaves the tailnet.** Set the Windows power plan to never sleep while plugged in.
- **Lingering is not auto-start.** `enable-linger` keeps the service running with no login session, but only while the WSL VM is up; it does not launch WSL when Windows boots. For that, add a logon scheduled task running `wsl -d Ubuntu -e true`, and remember `wsl --shutdown` stops everything regardless.
- **The GPU driver comes from Windows.** Nix-built CUDA binaries find `libcuda.so.1` only through `/usr/lib/wsl/lib`, so the module puts that on `LD_LIBRARY_PATH` for the llama.cpp binaries alone. `nixGL` cannot help here: it detects drivers through `/proc/driver/nvidia`, which WSL does not have.
- **The server sleeps when idle** after 15 minutes (`--sleep-idle-seconds 900`), releasing VRAM; the next request wakes it, so that one is slow.
- **Flags live in `extraFlags`** on `nominix.llama`, and `llama-serve` passes ad-hoc arguments through to `llama-server`: `llama-serve --port 9090 -c 65536`. Running `llama-serve` in tmux is the easy way to iterate on flags before leaning on the service.
- **To stop Nix building llama.cpp**, set `nominix.llama.package` to a package of your own (e.g. one wrapping an out-of-band `~/llama.cpp` build) or `nominix.llama.cuda = false` for a CPU build; everything else in the module stays the same.

#### From opencode

`modules/home-manager/tools/opencode.nix` registers the server as an OpenAI-compatible provider on every host, deriving the URL, model id and context size from `nominix.llama` so client and server cannot drift. It is added as a *choice*, not the default — pick it with `/models` in opencode, or set `model = "llama/qwen3.6-35b"` in that module to make it the default.

The key cannot live in `config.json` (a world-readable store symlink), so the provider reads `{env:LLAMA_API_KEY}`. Add it on each client to the env file zsh already sources:

```bash
# on the WSL box, where the key was generated
echo 'export LLAMA_API_KEY="$(cat ~/.config/nominix/llama-api-key)"' >> ~/.config/nominix/env

# on the Mac, or any other client
echo 'export LLAMA_API_KEY=<paste from `llama-key`>' >> ~/.config/nominix/env
```

An unset variable resolves to an empty string rather than an error, so a machine without the key still starts opencode normally — the provider just fails to authenticate. The first run also installs `@ai-sdk/openai-compatible` into `~/.config/opencode/node_modules`, which needs network once.

#### From Claude Code

`llama-server` implements Anthropic's `/v1/messages` natively — streaming, `tool_use` and `count_tokens` all answer in Anthropic shape — so Claude Code talks to it directly, with no translation proxy.

`modules/home-manager/tools/claude.nix` builds a `claude-local` wrapper that sets the base URL, credential, model names and context window from `nominix.llama`, then `exec`s whatever `claude` is on `PATH`. Aliases: `cl`, and `clx` for `--dangerously-skip-permissions`. Plain `claude` is untouched and still uses the hosted API.

```bash
cl                     # interactive, against llama-5090
cl -p 'explain this'   # one-shot
```

Worth knowing:

- **It reuses `LLAMA_API_KEY`** (set up as above), falling back to `~/.config/nominix/llama-api-key` so it also works on the server host. The wrapper warns but still starts when neither is present.
- **`ANTHROPIC_AUTH_TOKEN`, not `ANTHROPIC_API_KEY`** — it is sent as `Authorization: Bearer`, which is what `--api-key-file` checks. It outranks a stored claude.ai login, so the subscription session is left intact and simply unused here; Claude Code prints a one-line notice that connectors are disabled because of it.
- **The context window is pinned** to `nominix.llama.contextSize`. Claude Code does not recognise the model name and would otherwise assume 200k — more than the server's `-c`, so auto-compact would hold off past the point `llama-server` can accept the prompt. It still logs a harmless `unrecognized_model` line.
- **Expect it to be slow and token-hungry.** Qwen3.6 is a reasoning model: a single trivial tool call cost ~830 output tokens of thinking. Claude Code is tool-driven throughout, so every step pays that overhead, and the first request after idle also waits for the model to wake.

### Lean 4

`modules/home-manager/tools/lean.nix` installs **elan**, Lean's toolchain multiplexer, rather than nixpkgs' `lean4`. A Lean project pins its exact compiler in a `lean-toolchain` file and Mathlib tracks Lean releases closely, so a single Nix-pinned compiler would break any project wanting a different one; elan reads that file and fetches what it names. Same reasoning as rustup above.

No `PATH` entry is needed, unlike rustup: nixpkgs' elan ships `lean`, `lake`, `leanc`, `leanchecker`, `leanmake` and `leanpkg` as symlinks to the elan binary, which dispatches to the active toolchain. `~/.elan` only holds downloaded toolchains.

Install a toolchain once per machine — until then the shims warn that `~/.elan/toolchains` cannot be canonicalized:

```bash
elan default stable       # or just open a project with a lean-toolchain file
```

Starting a project, with Mathlib:

```bash
lake new myproof math       # the math template wires up Mathlib; `lake new --help` lists the rest
cd myproof
lake exe cache get          # prebuilt oleans, several GB — building Mathlib locally takes hours
lake build
```

Editing is `dotfiles/nvim/lua/plugins/lean.lua` (lean.nvim), lazy-loaded on the `lean` filetype, which Neovim detects natively. The LSP is `lean --server` from the project's own toolchain, so there is no language server to install separately. The infoview showing goal state at the cursor opens automatically, and `\`-abbreviations expand to the unicode Mathlib is written in (`\to`, `\forall`, `\alpha`). VS Code is also installed and has Lean's most mature support, if an interactive session ever wants it.

### TLA+

`modules/home-manager/tools/tlaplus.nix` installs `tlaplus18` (the 1.8 tools on JDK 21; plain `tlaplus` is still 1.7.4 on JDK 8) and `tlafmt`. Each command is a wrapper around `tla2tools.jar` with its JDK baked in, so no Java needs to be on `PATH`:

| Command | What it does |
|---|---|
| `tlc` | Explicit-state model checker |
| `tlasany` | Parser and semantic checker (SANY) |
| `pcal` | PlusCal → TLA+ translator |
| `tlatex` | LaTeX pretty-printer |
| `tlarepl` | REPL for evaluating TLA+ expressions |
| `tlafmt` | Spec formatter |

Checking a spec, with its model in `Spec.cfg` (`INIT`, `NEXT`, `INVARIANT` …):

```bash
pcal Spec.tla             # only if it contains a PlusCal algorithm
tlc -workers auto Spec.tla
```

TLC writes a `states/` directory next to the spec; pass `-metadir` to put it elsewhere.

In Neovim, `*.tla` gets tree-sitter highlighting and `tlafmt` formatting on save (`dotfiles/nvim/lua/plugins/tlaplus.lua`). There is no TLA+ language server. For an IDE, the VS Code extension `tlaplus.vscode-ide` bundles its own tools and replaces the TLA+ Toolbox, whose nixpkgs package is Linux-only. TLAPS (the proof system) and Apalache are not in nixpkgs.

## Structure

```
dotfiles-nix/
├── flake.nix                    # Main flake entry point
├── hosts/                       # Host-specific configurations
│   ├── aarch64-darwin/          # macOS Apple Silicon
│   ├── x86_64-linux/            # Linux x86_64 (+ Steam Deck)
│   ├── aarch64-linux/           # Linux ARM64
│   └── wsl/                     # WSL2 on Windows (CLI only)
├── personas/                    # User personas (briancorbin, deck, etc.)
├── modules/home-manager/        # Shared home-manager modules
│   ├── shell/                   # Zsh, aliases
│   ├── editors/                 # Neovim
│   ├── terminal/                # Alacritty, Ghostty, tmux
│   ├── tools/                   # Git, atuin, bat, fzf
│   └── packages/                # Base + platform-specific packages
└── dotfiles/                    # Raw config files (nvim, etc.)
```

## What's Managed

### Via Nix (all platforms)
- Shell tools: atuin, bat, fd, fzf, git, gh, glab, jq, lsd, pay-respects, ripgrep, tmux, yq, zoxide
- Development: grpcurl, httpie, websocat, hyperfine, bitwarden-cli
- Editor: Neovim with LSP dependencies

### Via Homebrew (macOS only)
- GUI apps: Alacritty, Ghostty, Podman Desktop, Rancher Desktop, VS Code, Obsidian, etc.
- CLI tools: asdf, gemini-cli, mas, node, pixi, pyenv, terraform
- Fonts: MesloLGS Nerd Font

Terraform comes from `hashicorp/tap`, not homebrew-core, which dropped it over the BUSL-1.1 relicence. Homebrew will not load formulae from a non-official tap until they are trusted, but nix-darwin stamps `trusted: true` on every brew it generates and that attribute *grants* trust — `brew bundle` records the formula in `~/.config/homebrew/trust.json` on first install, so no manual `brew trust` step is needed. It trusts the single formula, not the whole tap.

`onActivation.upgrade = true`, so a rebuild upgrades already-installed formulae instead of only adding missing ones. nix-darwin defaults it to `false` to keep repeated `darwin-rebuild switch` runs idempotent, and that is the trade-off accepted here: the Nix side stays reproducible, but the Homebrew layer becomes time-dependent. Upgrades resolve against the local formula index, which `autoUpdate = false` does not refresh — `brew update` pulls newer definitions in.

Rust is not in that list. Both platforms use **rustup**: from Nix on Linux, and from `rustup-init` on macOS. `home.sessionPath` puts `~/.cargo/bin` on `PATH` so the toolchain shims resolve. The Homebrew `rust` formula used to shadow it, pinned at whatever version was first installed.

### Dotfiles (managed via home-manager)
- Zsh with oh-my-zsh and powerlevel10k
- Neovim (LazyVim configuration)
- Alacritty/Ghostty terminal configs
- Git configuration
- tmux configuration

### Notable Aliases

| Alias | Description |
|-------|-------------|
| `brain-sync` | Sync Obsidian vault (Brain) to website repo's `content/` |
| `brain-publish` | Sync, commit, and push to deploy the website |
| `nix-rebuild` | Rebuild nix configuration for current platform |
| `c` / `cr` / `cx` | Claude Code shortcuts |
| `llama-up` / `llama-log` / `llama-health` | Control the llama.cpp server on WSL |
