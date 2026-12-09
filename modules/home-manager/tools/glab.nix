{
  config,
  pkgs,
  lib,
  ...
}:

# GitLab CLI. Home Manager has no `programs.glab`, unlike `programs.gh`.
#
# glab keeps its settings and its per-host login state in one config.yml that it
# rewrites at runtime, so that file must not be a read-only store symlink.
# Defaults are set through the environment instead, and login is a manual step:
#
#   glab auth login --git-protocol ssh [--hostname gitlab.example.com]
#
# The token goes to the OS keyring (plaintext config.yml if there is none).
{
  home.packages = [ pkgs.glab ];

  home.sessionVariables = {
    # Nix owns the version; bump it with `nix flake update nixpkgs`.
    GLAB_CHECK_UPDATE = "false";
  };
}
