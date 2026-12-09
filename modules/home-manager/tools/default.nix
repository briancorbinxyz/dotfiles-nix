{
  config,
  pkgs,
  lib,
  ...
}:

{
  imports = [
    ./git.nix
    ./atuin.nix
    ./bat.nix
    ./claude.nix
    ./codex.nix
    ./direnv.nix
    ./fzf.nix
    ./gh-secrets-bw.nix
    ./glab.nix
    ./gradle.nix
    ./lean.nix
    ./tlaplus.nix
    ./llama.nix
    ./opencode.nix
    ./fnm.nix
    ./starship.nix
  ];
}
