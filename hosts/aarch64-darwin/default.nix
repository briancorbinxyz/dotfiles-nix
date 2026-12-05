{
  config,
  pkgs,
  lib,
  inputs,
  user,
  ...
}:

{
  system.stateVersion = 5;
  nixpkgs.hostPlatform = "aarch64-darwin";

  system.primaryUser = user.name;

  nix = {
    settings = {
      experimental-features = "nix-command flakes";
      trusted-users = [
        "root"
        user.name
      ];
    };
  };

  # System packages (installed for all users)
  environment.systemPackages = with pkgs; [
    vim
    git
  ];

  # Enable zsh as system shell
  programs.zsh.enable = true;

  # Authenticate `sudo` with Touch ID instead of typing a password. nix-darwin
  # manages /etc/pam.d/sudo_local, which Apple keeps across OS updates — unlike
  # editing /etc/pam.d/sudo directly, which every major update reverts.
  #
  # reattach loads pam_reattach, which forwards the request to the GUI login
  # session. Without it Touch ID silently falls back to a password prompt inside
  # tmux (terminal/tmux.nix), which is where most of these sudos get typed.
  #
  # NOTE: this does NOT let Claude Code run `nix-rebuild` — sudo still needs a
  # controlling terminal to prompt on, and session commands have none. See
  # CLAUDE.md; nix-rebuild stays a run-it-yourself command.
  security.pam.services.sudo_local = {
    touchIdAuth = true;
    reattach = true;
  };

  # Set Git commit hash for darwin-version
  system.configurationRevision = inputs.self.rev or inputs.self.dirtyRev or null;

  # macOS system preferences
  system.defaults = {
    dock = {
      autohide = true;
      mru-spaces = false;
      minimize-to-application = true;
      show-recents = false;
    };

    finder = {
      AppleShowAllExtensions = true;
      FXEnableExtensionChangeWarning = false;
      FXPreferredViewStyle = "Nlsv";
      ShowPathbar = true;
    };

    NSGlobalDomain = {
      AppleShowAllExtensions = true;
      InitialKeyRepeat = 14;
      KeyRepeat = 1;
      NSAutomaticSpellingCorrectionEnabled = false;
      NSAutomaticCapitalizationEnabled = false;
    };

    trackpad = {
      Clicking = true;
      TrackpadRightClick = true;
    };
  };

  # GitHub Actions release secrets from Bitwarden (pkgs/gh-secrets-bw): off unless a host
  # turns it on. Its key identity defaults to the persona's name and email.
  home-manager.users.${user.name}.nominix.gh-secrets-bw.enable = true;

  # Homebrew integration (for GUI apps and tools better via Homebrew)
  homebrew = {
    enable = true;
    onActivation = {
      autoUpdate = false;
      cleanup = "none";

      # Without this, nix-darwin passes --no-upgrade to `brew bundle` and an
      # already-installed formula never moves again: the brews list becomes a
      # floor rather than a version. That is nix-darwin's default so that
      # repeated `darwin-rebuild switch` runs are idempotent — which is the
      # trade-off being accepted here. Rebuilds can now change installed
      # versions, so a rebuild is no longer a no-op.
      #
      # Note this upgrades against the local formula index, which autoUpdate =
      # false above deliberately does not refresh; `brew update` is what pulls
      # newer definitions in.
      upgrade = true;
    };

    # homebrew-core dropped terraform when HashiCorp relicensed it to BUSL-1.1,
    # so it comes from HashiCorp's own tap (official prebuilt binaries from
    # releases.hashicorp.com, darwin_arm64 included).
    #
    # Homebrew refuses to load formulae from a non-official tap until they are
    # trusted. No manual `brew trust` is needed here: nix-darwin stamps every
    # brew it emits with `trusted: true`, and that attribute *grants* trust
    # rather than asserting it — brew bundle records the formula in
    # ~/.config/homebrew/trust.json on first install (the formula alone, not the
    # whole tap). Worth knowing before adding any less reputable tap below.
    taps = [ "hashicorp/tap" ];

    # CLI tools that work better via Homebrew on macOS.
    #
    # No "rust" here on purpose. It pinned rustc at 1.94.0 (installed 2026-03)
    # while shadowing the rustup install in ~/.cargo, which carries a current
    # stable plus nightly and pinned toolchains. Rust now comes from rustup on
    # both platforms — see home.sessionPath in modules/home-manager/default.nix,
    # and packages/linux.nix, which gets rustup from Nix.
    brews = [
      "asdf"
      "awscli"
      "gemini-cli"
      "mas"
      "node"
      "pixi"
      "podman"
      "pyenv"
      # Tap-qualified, kept in terraform's alphabetical slot; see taps above.
      "hashicorp/tap/terraform"
    ];

    # GUI applications
    casks = [
      "alacritty"
      "claude"
      "claude-code"
      "dropbox"
      "font-meslo-lg-nerd-font"
      "ghostty"
      "github"
      "google-chrome"
      "obsidian"
      "ollama-app"
      "podman-desktop"
      "rancher"
      "session-manager-plugin"
      "tailscale-app"
      "termius"
      "visual-studio-code"
      "zoom"
      "zotero"
    ];
  };
}
