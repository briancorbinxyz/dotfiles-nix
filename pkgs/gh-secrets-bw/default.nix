# gh-secrets-bw: GitHub Actions secrets, an environment's or the repository's, from Bitwarden.
# Takes only pkgs, so it can move to a flake of its own unchanged. README.md says what it does
# and the manifest's form.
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
      description = "Set GitHub Actions secrets from Bitwarden, checked first";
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
  # The wrapper a home-manager module puts on PATH, around a stand-in that prints what it got:
  # values with spaces and quote marks arrive as written, and the environment still wins.
  wrapperTests =
    let
      stand-in = pkgs.writeShellScriptBin "gh-secrets-bw" ''
        printf '%s|%s|%s\n' "$GH_SECRETS_BW_NAME" "$GH_SECRETS_BW_EMAIL" "$GH_SECRETS_BW_FOLDER"
      '';
      wrapped = import ./wrap.nix {
        inherit pkgs;
        package = stand-in;
        name = "Ann O'Neil";
        email = "ann@example.com";
        folder = "Release secrets";
      };
    in
    pkgs.runCommand "gh-secrets-bw-wrapper-tests" { } ''
      got=$(${wrapped}/bin/gh-secrets-bw)
      want="Ann O'Neil|ann@example.com|Release secrets"
      [ "$got" = "$want" ] || { echo "defaults: got [$got], want [$want]"; exit 1; }
      got=$(GH_SECRETS_BW_FOLDER="Tastic releases" ${wrapped}/bin/gh-secrets-bw)
      want="Ann O'Neil|ann@example.com|Tastic releases"
      [ "$got" = "$want" ] || { echo "override: got [$got], want [$want]"; exit 1; }
      touch $out
    '';
in
package.overrideAttrs (old: {
  passthru = (old.passthru or { }) // {
    inherit tests wrapperTests;
  };
})
