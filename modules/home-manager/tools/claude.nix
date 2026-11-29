{
  config,
  pkgs,
  lib,
  ...
}:

# Claude Code CLI (installed via packages/default.nix).
#
# IMPORTANT: ~/.claude/settings.json is an app-owned, READ-WRITE file. Claude
# Code persists state into it at runtime — /model, the /config theme picker and
# /plugin toggles all write it. Symlinking it into the read-only Nix store makes
# those writes fail ("Failed to set model: EACCES: permission denied, open
# '/nix/store/...-home-manager-files/.claude/settings.json'"). See codex.nix for
# the same trap.
#
# Unlike codex's config.toml, this file splits cleanly between keys this repo
# wants to own and keys the app owns, so rather than seeding once we MERGE on
# every activation: the declared keys below are deep-merged OVER the live file,
# so they stay declarative and reach every host, while anything Claude Code
# wrote itself (model, theme, ...) is preserved.
#
# Trade-off: a declared key changed through the UI is reverted on next rebuild.
# That is the point — to change one for good, change it in
# dotfiles/.claude/settings.json. Keys absent from that file are left alone.
#
# statusline-command.sh and the vendored skills stay as plain home.file store
# symlinks: Claude Code only ever reads those, so read-only is correct.
let
  declaredSettings = ../../../dotfiles/.claude/settings.json;

  llama = config.nominix.llama;

  # Claude Code pointed at the local llama.cpp server instead of the Anthropic
  # API. llama-server implements /v1/messages itself — verified against b10809,
  # where streaming, tool_use and count_tokens all answer in Anthropic shape —
  # so no translation proxy is needed, only a different base URL and credential.
  #
  # A wrapper rather than a shellAliases entry: seven exports inline are
  # unreadable, aliases.nix never binds `config` so it cannot read these values
  # anyway, and a real binary also works from fish, scripts and non-interactive
  # shells. Values come from nominix.llama so the server and this client cannot
  # drift (tools/opencode.nix explains the same choice).
  claudeLocal = pkgs.writeShellApplication {
    name = "claude-local";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      if ! command -v claude > /dev/null 2>&1; then
        echo "claude-local: claude is not on PATH (macOS: the claude-code cask)" >&2
        exit 1
      fi

      # Prefer the exported key — clients put it in ~/.config/nominix/env, which
      # zsh sources — and fall back to the key file so this also works when run
      # on the server host itself.
      key="''${LLAMA_API_KEY:-}"
      if [ -z "$key" ] && [ -r "${llama.apiKeyFile}" ]; then
        key="$(head -n 1 "${llama.apiKeyFile}")"
      fi
      if [ -z "$key" ]; then
        echo "claude-local: no LLAMA_API_KEY and no key at ${llama.apiKeyFile}; see README" >&2
      fi

      # ANTHROPIC_AUTH_TOKEN, not ANTHROPIC_API_KEY: the former is sent as
      # "Authorization: Bearer", which is what llama-server's --api-key-file
      # checks. It also outranks any OAuth profile on disk, so a subscription
      # login on this machine is left untouched and simply unused here.
      export ANTHROPIC_BASE_URL="http://${llama.clientHost}:${toString llama.port}"
      export ANTHROPIC_AUTH_TOKEN="$key"

      # One served model fills every slot. Claude Code chooses a Haiku-class
      # model for background work (conversation titles, summaries) independently
      # of the main model, and would otherwise ask for a name this server does
      # not serve. The OPUS/SONNET slots keep /model from doing the same.
      export ANTHROPIC_MODEL="${llama.alias}"
      export ANTHROPIC_DEFAULT_OPUS_MODEL="${llama.alias}"
      export ANTHROPIC_DEFAULT_SONNET_MODEL="${llama.alias}"
      export ANTHROPIC_DEFAULT_HAIKU_MODEL="${llama.alias}"
      export ANTHROPIC_SMALL_FAST_MODEL="${llama.alias}"

      # Claude Code does not know this model, so it would assume a 200k window —
      # larger than the server's -c, which is the dangerous direction: auto-compact
      # would hold off past the point llama-server can still accept the prompt.
      # Taken from nominix.llama.contextSize so the two cannot disagree.
      export CLAUDE_CODE_MAX_CONTEXT_TOKENS=${toString llama.contextSize}

      # Nothing on this path should reach Anthropic.
      export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1

      exec claude "$@"
    '';
  };
in
{
  home.packages = [ claudeLocal ];

  home.file.".claude/statusline-command.sh" = {
    source = ../../../dotfiles/.claude/statusline-command.sh;
    executable = true;
  };

  # Global skills, vendored under dotfiles/.claude/skills/ and symlinked into
  # ~/.claude/skills/ so they're available in every project. Recursive keeps
  # each file individually linked (preserving the scripts' executable bits) and
  # leaves ~/.claude/skills/ writable for per-project or plugin-managed skills.
  home.file.".claude/skills/skill-creator" = {
    source = ../../../dotfiles/.claude/skills/skill-creator;
    recursive = true;
  };

  # After linkGeneration, not just writeBoundary: this generation no longer
  # declares settings.json, so linkGeneration is what removes the stale store
  # symlink. Ordering behind it means we always seed/merge onto its final
  # state instead of racing it for the same path.
  home.activation.mergeClaudeSettings = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    claudeSettings="${config.home.homeDirectory}/.claude/settings.json"

    run mkdir -p "$(dirname "$claudeSettings")"

    if [ -L "$claudeSettings" ]; then
      # The old home.file store symlink Claude Code cannot write to. Drop it so
      # a real, writable file can take its place.
      run rm -f "$claudeSettings"
    fi

    if [ ! -e "$claudeSettings" ]; then
      run install -m 0644 ${declaredSettings} "$claudeSettings"
    elif ! ${pkgs.jq}/bin/jq -e . "$claudeSettings" > /dev/null 2>&1; then
      # Unparseable (interrupted write, or a bad hand-edit). Merging garbage
      # would lose the declared config, so set it aside and re-seed instead.
      run mv "$claudeSettings" "$claudeSettings.corrupt"
      run install -m 0644 ${declaredSettings} "$claudeSettings"
    else
      # `*` deep-merges, so nested objects (statusLine, enabledPlugins) combine
      # key-by-key rather than the declared one replacing the live one whole.
      # Stage beside the target and rename, so a failed jq or an interrupted
      # rebuild can never leave truncated settings behind.
      staged="$claudeSettings.hm-new"
      if ${pkgs.jq}/bin/jq -s '.[0] * .[1]' "$claudeSettings" ${declaredSettings} > "$staged"; then
        chmod 0644 "$staged"
        run mv "$staged" "$claudeSettings"
      fi
      rm -f "$staged"
    fi
  '';
}
