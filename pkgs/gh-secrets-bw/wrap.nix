# The command with a person's defaults: name, address and folder, each set only when the
# environment hasn't set it. makeWrapper quotes each value once, so a value with spaces or
# quote marks arrives exactly as written (a hand-written `"''${X:-'…'}"` kept the quotes).
{
  pkgs,
  package,
  name,
  email,
  folder,
}:

pkgs.runCommand "gh-secrets-bw-wrapped"
  {
    nativeBuildInputs = [ pkgs.makeWrapper ];
    meta.mainProgram = "gh-secrets-bw";
  }
  ''
    makeWrapper ${pkgs.lib.getExe package} $out/bin/gh-secrets-bw \
      --set-default GH_SECRETS_BW_NAME ${pkgs.lib.escapeShellArg name} \
      --set-default GH_SECRETS_BW_EMAIL ${pkgs.lib.escapeShellArg email} \
      --set-default GH_SECRETS_BW_FOLDER ${pkgs.lib.escapeShellArg folder}
  ''
