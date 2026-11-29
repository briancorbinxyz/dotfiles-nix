{
  config,
  pkgs,
  lib,
  user,
  ...
}:

{
  imports = [
    ./shell
    ./editors
    ./terminal
    ./tools
    ./packages
    ./wsl.nix
  ];

  programs.home-manager.enable = true;

  home = {
    username = user.name;
    homeDirectory =
      if pkgs.stdenv.hostPlatform.isDarwin then "/Users/${user.name}" else "/home/${user.name}";
    stateVersion = "24.05";

    sessionVariables = {
      EDITOR = "nvim";
      VISUAL = "nvim";
      LANG = "en_US.UTF-8";
    };

    # rustup keeps its shims (cargo, rustc, rust-analyzer, clippy-driver, ...)
    # here, and they are how a toolchain gets selected — rustup itself being on
    # PATH is not enough. Needed on both platforms: Linux gets rustup from Nix
    # (packages/linux.nix), macOS has it from rustup-init, and neither puts this
    # directory on PATH. A missing directory in PATH is simply ignored, so this
    # is harmless on a host without rustup.
    sessionPath = [ "$HOME/.cargo/bin" ];
  };

  xdg.enable = true;
}
