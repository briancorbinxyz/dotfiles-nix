{
  config,
  pkgs,
  lib,
  ...
}:

# Lean 4, for proofs and Mathlib.
#
# elan rather than nixpkgs' lean4, for the same reason rust comes from rustup:
# a Lean project pins its exact compiler in a `lean-toolchain` file, and Mathlib
# tracks Lean releases closely. A Nix-pinned lean4 gives exactly one version, so
# any project wanting a different one fails to build. elan reads lean-toolchain
# and installs/switches to the right toolchain on demand.
#
# No sessionPath entry is needed here, unlike rustup: nixpkgs' elan already
# ships `lean`, `lake`, `leanc`, `leanchecker`, `leanmake` and `leanpkg` as
# symlinks to the elan binary, which dispatches to the active toolchain. So the
# Nix profile provides the shims and ~/.elan only holds downloaded toolchains.
#
# Two things Nix deliberately does not own:
#
#   1. The toolchains. `elan default stable` on a new machine, or just open a
#      project with a lean-toolchain file and elan fetches what it names.
#   2. Mathlib. It is a per-project lake dependency, and `lake exe cache get`
#      pulls prebuilt oleans — several GB, so it does not belong in a profile.
#
# Editor support is dotfiles/nvim/lua/plugins/lean.lua (lean.nvim). The LSP is
# `lean --server` from the active toolchain, so there is no separate language
# server package to install.

{
  home.packages = [ pkgs.elan ];
}
