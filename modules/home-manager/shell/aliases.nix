{
  pkgs,
  lib,
  isWsl ? false,
  ...
}:

let
  # Flake output for Linux rebuilds: fixed on WSL, otherwise Steam Deck or by architecture
  linuxTarget =
    if isWsl then "wsl" else ''$([ "$USER" = "deck" ] && echo steamdeck || echo $(uname -m)-linux)'';
in
{
  # Modern tool replacements
  cat = "bat";
  ls = "lsd";
  ll = "lsd -la";
  lt = "lsd --tree";
  tree = "lsd --tree";
  vi = "nvim";
  vim = "nvim";

  # Terraform
  tf = "terraform";

  # Rust REPL
  repl = "evcxr";

  # Benchmarking (hyperfine)
  bench = "hyperfine --warmup 3";
  benchn = "hyperfine --warmup 3 -N";
  benchmd = "hyperfine --warmup 3 --export-markdown";

  # Git shortcuts
  g = "git";
  ga = "git add";
  gc = "git commit";
  gp = "git push";
  gpl = "git pull";
  gst = "git status";
  glog = "git log --oneline --graph --decorate -20";
  uncommit = "git reset --soft HEAD~1";
  amend = "git commit --amend --no-edit";
  wip = "git add -A && git commit -m 'WIP'";

  # Tmux
  tm = "tmux";
  tma = "tmux attach-session";
  tmat = "tmux attach-session -t";
  tmks = "tmux kill-session -a";
  tml = "tmux list-sessions";
  tmn = "tmux new-session";
  tmns = "tmux new -s";
  tms = "tmux new-session -s";

  # System monitoring
  top = "htop";
  sys = "btop"; # Podman
  p = "podman";
  pc = "podman compose";
  pps = "podman ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'";
  pex = "podman exec -it";

  # Network
  di = "dig";
  di4 = "dig +short -4";
  di6 = "dig +short -6";
  diga = "dig +all ANY";
  digs = "dig +short";
  digg = "dig @8.8.8.8 +nocmd any +multiline +noall +answer";
  ip4 = "dig +short myip.opendns.com @resolver1.opendns.com -4";
  ip6 = "dig -6 AAAA +short myip.opendns.com. @resolver1.opendns.com.";

  # Navigation
  ".." = "cd ..";
  "..." = "cd ../..";
  "...." = "cd ../../..";

  # Utility
  path = "echo $PATH | tr ':' '\\n'";
  myip = "curl -s ifconfig.me";
  weather = "curl wttr.in";

  # fd (modern find)
  find = "fd";
  fda = "fd --absolute-path";
  fdc = "fd --ignore-case";
  fdd = "fd --list-details";
  fde = "fd --extension";
  fdf = "fd --follow";
  fdh = "fd --hidden";
  fdn = "fd --glob";
  fdo = "fd --owner";
  fds = "fd --size";
  fdu = "fd --exclude";
  fdx = "fd --exec";

  # FZF + tools
  fzf = "fzf --preview 'bat --style=numbers --color=always --line-range :500 {}'";
  vfd = "nvim $(fd --type f | fzf --preview 'bat --color=always {}')";

  # AI coding assistants
  o = "opencode";
  c = "claude";
  cr = "claude --continue";
  cplan = "claude --plan";
  cx = "claude --dangerously-skip-permissions";
  cv = "claude --verbose";
  # Claude Code against the local llama.cpp server. The wrapper in
  # tools/claude.nix owns the base URL, credential and model names so they
  # cannot drift from the server's; these are only the shorthands.
  cl = "claude-local";
  clx = "claude-local --dangerously-skip-permissions";

  # Website (Brain -> Quartz)
  brain-dry = "~/Documents/GitHub/briancorbinxyz.github.io/sync-content.sh --dry-run";
  brain-sync = "~/Documents/GitHub/briancorbinxyz.github.io/sync-content.sh";
  brain-publish = "~/Documents/GitHub/briancorbinxyz.github.io/sync-content.sh --push";

  # Config editing
  zshrc = "nvim ~/.zshrc";
  reload = "source ~/.zshrc";
}
// lib.optionalAttrs pkgs.stdenv.hostPlatform.isDarwin {
  # macOS-specific aliases
  copy = "pbcopy";
  paste = "pbpaste";
  ports = "lsof -i -P -n | grep LISTEN";

  # Nix rebuild (--impure needed for NOMINIX_* user configuration)
  nix-init = "sudo NOMINIX_USER=\"$NOMINIX_USER\" NOMINIX_FULLNAME=\"$NOMINIX_FULLNAME\" NOMINIX_EMAIL=\"$NOMINIX_EMAIL\" nix --extra-experimental-features 'nix-command flakes' run nix-darwin -- switch --impure --flake ~/dotfiles-nix#aarch64-darwin";
  nix-rebuild = "sudo NOMINIX_USER=\"$NOMINIX_USER\" NOMINIX_FULLNAME=\"$NOMINIX_FULLNAME\" NOMINIX_EMAIL=\"$NOMINIX_EMAIL\" darwin-rebuild switch --impure --flake ~/dotfiles-nix#aarch64-darwin";
  nix-update = "nix flake update && sudo darwin-rebuild switch --flake .#aarch64-darwin";
}
// lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
  # Linux-specific aliases
  ports = "ss -tuln";

  # Nix rebuild (WSL, else auto-detects architecture and Steam Deck)
  # --impure needed for nixGL GPU driver detection
  nix-init = "nix run home-manager/master -- switch --impure --flake ~/dotfiles-nix#${linuxTarget}";
  nix-rebuild = "home-manager switch --impure --flake ~/dotfiles-nix#${linuxTarget}";
  nix-update = "nix flake update && home-manager switch --flake .#${linuxTarget}";
}
// lib.optionalAttrs (pkgs.stdenv.hostPlatform.isLinux && !isWsl) {
  copy = "xclip -selection clipboard";
  paste = "xclip -selection clipboard -o";

  # OpenGL wrapper for GUI apps on non-NixOS
  ghostty = "nixGL ghostty";
}
// lib.optionalAttrs isWsl {
  # Windows clipboard and default apps
  copy = "clip.exe";
  paste = "powershell.exe -NoProfile -Command Get-Clipboard | tr -d '\\r'";
  open = "explorer.exe";
}
