{
  config,
  pkgs,
  lib,
  ...
}:

# TLA+, for specifying and model-checking concurrent and distributed designs.
#
# tlaplus18 rather than tlaplus: the latter is still 1.7.4 on JDK 8, while
# tlaplus18 is the 1.8 line on JDK 21. Both wrap the same tla2tools.jar, with
# its JDK baked into each wrapper, so no Java needs to be on PATH. That covers:
#
#   tlc       the explicit-state model checker
#   tlasany   the parser / semantic checker (SANY)
#   pcal      the PlusCal -> TLA+ translator
#   tlatex    the LaTeX pretty-printer
#   tlarepl   an interactive REPL for evaluating TLA+ expressions
#
# tlafmt formats specs; Neovim runs it through conform
# (dotfiles/nvim/lua/plugins/tlaplus.lua).
#
# Not installed:
#
#   - The TLA+ Toolbox. nixpkgs' tlaplusToolbox is Linux-only, and the Eclipse
#     IDE has been frozen at 1.7.4 since development moved to the VS Code
#     extension (tlaplus.vscode-ide), which bundles its own tools.
#   - TLAPS (tlapm), the proof system. It is not in nixpkgs.
#   - Apalache, the symbolic model checker. It is not in nixpkgs either.

{
  home.packages = with pkgs; [
    tlaplus18
    tlafmt
  ];
}
