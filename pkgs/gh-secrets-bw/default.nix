# gh-secrets-bw: GitHub Actions environment secrets from Bitwarden. Takes only pkgs, so it can
# move to a flake of its own unchanged. README.md says what it does and the manifest's form.
{ pkgs }:

let
  runtimeInputs = with pkgs; [
    bitwarden-cli
    gh
    gnupg
    yq-go
    jq
    curl
    coreutils
    findutils
    gnugrep
    gawk
    gnused
  ];

  package = pkgs.writeShellApplication {
    name = "gh-secrets-bw";
    inherit runtimeInputs;
    # jq programs are single-quoted on purpose: their $names are jq's.
    excludeShellChecks = [ "SC2016" ];
    text = builtins.readFile ./gh-secrets-bw.sh;
    meta = {
      description = "Set GitHub Actions environment secrets from Bitwarden, checked first";
      mainProgram = "gh-secrets-bw";
    };
  };

  # The tests: fake bw, gh and curl, real gpg. No network.
  tests =
    pkgs.runCommand "gh-secrets-bw-tests"
      {
        nativeBuildInputs = [
          pkgs.bats
          pkgs.bash
          pkgs.git
          pkgs.shellcheck
        ]
        ++ runtimeInputs;
      }
      ''
        cp -r ${./.} src
        chmod -R u+w src
        patchShebangs src
        shellcheck src/gh-secrets-bw.sh src/tests/fakes/*
        export HOME=$TMPDIR GH_SECRETS_BW_TEST_TMP=$TMPDIR
        bats src/tests
        touch $out
      '';
in
package.overrideAttrs (old: {
  passthru = (old.passthru or { }) // {
    inherit tests;
  };
})
