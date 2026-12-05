{
  config,
  pkgs,
  lib,
  user,
  ...
}:

# gh-secrets-bw: GitHub Actions environment secrets from Bitwarden (pkgs/gh-secrets-bw). Off
# unless a host enables it. Its defaults come from the persona: the signing key's user id is the
# persona's name and email, each overridable here or with --name/--email.

let
  cfg = config.nominix.gh-secrets-bw;
  package = import ../../../pkgs/gh-secrets-bw { inherit pkgs; };
  wrapped = import ../../../pkgs/gh-secrets-bw/wrap.nix {
    inherit pkgs package;
    inherit (cfg) name email folder;
  };
in
{
  options.nominix.gh-secrets-bw = {
    enable = lib.mkEnableOption "gh-secrets-bw, GitHub Actions secrets from Bitwarden";

    name = lib.mkOption {
      type = lib.types.str;
      default = user.fullName;
      description = "The name on signing keys made by `gh-secrets-bw keygen`.";
    };

    email = lib.mkOption {
      type = lib.types.str;
      default = user.email;
      description = ''
        The address on signing keys. keys.openpgp.org mails it a link that publishes the key's
        name, so it should be one that receives mail.
      '';
    };

    folder = lib.mkOption {
      type = lib.types.str;
      default = "Release secrets";
      description = "The Bitwarden folder for items, unless a repository's manifest names one.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ wrapped ];
  };
}
