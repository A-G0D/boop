# shellcheck shell=bash
# Shared configuration for Boop's shell helpers. Source it; it defines variables and functions and prints nothing.
# Mirrors core/boop_config.py (same locations, same lookup order). Secrets are never echoed to the terminal.
#
#   BOOP_ROOT        repo root (default: the parent of this core/ folder)
#   BOOP_STATE       generated state (default <root>/.boop)
#   BOOP_CONFIG_DIR  default ~/.config/boop; config file = $BOOP_CONFIG_DIR/config.env (KEY=VALUE, mode 0600)

BOOP_ROOT=${BOOP_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
BOOP_STATE=${BOOP_STATE:-$BOOP_ROOT/.boop}
BOOP_CONFIG_DIR=${BOOP_CONFIG_DIR:-$HOME/.config/boop}
BOOP_CONFIG_FILE="$BOOP_CONFIG_DIR/config.env"
BOOP_KEYCHAIN_SERVICE=${BOOP_KEYCHAIN_SERVICE:-boop}
export BOOP_ROOT

# boop_env_get FILE NAME: prints the value of NAME from a KEY=VALUE file without executing it.
boop_env_get() {
  [ -f "$1" ] || return 1
  local line
  line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?$2[[:space:]]*=" "$1" 2>/dev/null | tail -1) || return 1
  [ -n "$line" ] || return 1
  line=${line#*=}
  line=${line#"${line%%[![:space:]]*}"}; line=${line%"${line##*[![:space:]]}"}
  line=${line#\"}; line=${line%\"}; line=${line#\'}; line=${line%\'}
  printf '%s' "$line"
}

# boop_setting NAME [DEFAULT]: env first, then config.env.
boop_setting() {
  local v=${!1:-}
  [ -z "$v" ] && v=$(boop_env_get "$BOOP_CONFIG_FILE" "$1" 2>/dev/null)
  printf '%s' "${v:-${2:-}}"
}

boop_keychain_get() {
  /usr/bin/security find-generic-password -s "$BOOP_KEYCHAIN_SERVICE" -a "$1" -w 2>/dev/null
}

# boop_load_deepseek_key: exports DEEPSEEK_API_KEY from env -> Keychain -> config.env. Returns 1 if none.
boop_load_deepseek_key() {
  local k=${DEEPSEEK_API_KEY:-}
  [ -z "$k" ] && k=$(boop_keychain_get deepseek)
  [ -z "$k" ] && k=$(boop_env_get "$BOOP_CONFIG_FILE" DEEPSEEK_API_KEY 2>/dev/null)
  [ -n "$k" ] || return 1
  export DEEPSEEK_API_KEY="$k"
  # optional overrides that used to come from the same .env
  local v
  for v in DEEPSEEK_MODEL DEEPSEEK_BASE_URL; do
    if [ -z "${!v:-}" ]; then
      local x; x=$(boop_env_get "$BOOP_CONFIG_FILE" "$v" 2>/dev/null)
      [ -n "$x" ] && export "$v=$x"
    fi
  done
  return 0
}

# boop_load_anthropic_key: optional. Exports ANTHROPIC_API_KEY (env -> Keychain -> config.env) for the Claude Haiku
# engine and the vision helper. Without it those use the `claude` CLI's own login, if any.
boop_load_anthropic_key() {
  local k=${ANTHROPIC_API_KEY:-}
  [ -z "$k" ] && k=$(boop_keychain_get anthropic)
  [ -z "$k" ] && k=$(boop_env_get "$BOOP_CONFIG_FILE" ANTHROPIC_API_KEY 2>/dev/null)
  [ -n "$k" ] || return 1
  export ANTHROPIC_API_KEY="$k"
}

# boop_local_mode: true when the app asked for the local engine (TANDEM_LEAD=local). No cloud model may be called then.
boop_local_mode() { [ "${TANDEM_LEAD:-}" = "local" ]; }

# boop_load_local: validates BOOP_LOCAL_URL (env -> config.env, default http://127.0.0.1:11434) and BOOP_LOCAL_MODEL (no default)
# and exports both. Only http(s) to exactly 127.0.0.1 / localhost / [::1], optional numeric port, optional plain path.
# Anything else (userinfo, lookalike hosts, whitespace, query, fragment) is refused. Returns 1 with a message on stderr.
boop_load_local() {
  local url model re_url re_model
  re_url='^https?://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]{1,5})?(/[A-Za-z0-9._~%/-]*)?$'
  re_model='^[A-Za-z0-9][A-Za-z0-9._:/@+-]*$'
  url=$(boop_setting BOOP_LOCAL_URL http://127.0.0.1:11434)
  model=$(boop_setting BOOP_LOCAL_MODEL)
  if [[ ! $url =~ $re_url ]]; then
    echo "Local engine: BOOP_LOCAL_URL is not allowed. Use http://127.0.0.1:PORT (or localhost / [::1]); nothing else is accepted." >&2
    return 1
  fi
  if [ -z "$model" ]; then
    echo "Local engine: BOOP_LOCAL_MODEL is not set. Set it to the model name your local server serves (env or config.env)." >&2
    return 1
  fi
  if [[ ! $model =~ $re_model ]]; then
    echo "Local engine: BOOP_LOCAL_MODEL has characters that are not allowed in a model name." >&2
    return 1
  fi
  url=${url%/}
  export BOOP_LOCAL_URL="$url" BOOP_LOCAL_MODEL="$model"
}

# boop_local_exec CMD...: validates the local settings, then execs CMD with the local routing environment and no cloud
# credentials or proxies. Never falls back: on a bad setting it prints the reason and returns 1 without running CMD.
# Run it in a subshell when the caller must continue, e.g. OUT=$(boop_local_exec claude ...). Optional BOOP_LOCAL_TIMEOUT_MS.
boop_local_exec() {
  boop_load_local || return 1
  local m=$BOOP_LOCAL_MODEL
  exec env -u ANTHROPIC_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN -u CLAUDE_CODE_USE_BEDROCK -u CLAUDE_CODE_USE_VERTEX \
    -u CLAUDE_CODE_USE_FOUNDRY -u ANTHROPIC_CUSTOM_HEADERS -u DEEPSEEK_API_KEY -u DEEPSEEK_BASE_URL -u CLAUDE_CODE_EXTRA_BODY \
    -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u http_proxy -u https_proxy -u all_proxy \
    "NO_PROXY=127.0.0.1,localhost,::1,[::1]" "no_proxy=127.0.0.1,localhost,::1,[::1]" \
    ANTHROPIC_BASE_URL="$BOOP_LOCAL_URL" ANTHROPIC_AUTH_TOKEN=local \
    ANTHROPIC_MODEL="$m" ANTHROPIC_DEFAULT_OPUS_MODEL="$m" ANTHROPIC_DEFAULT_SONNET_MODEL="$m" \
    ANTHROPIC_DEFAULT_HAIKU_MODEL="$m" ANTHROPIC_SMALL_FAST_MODEL="$m" CLAUDE_CODE_SUBAGENT_MODEL="$m" \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 API_TIMEOUT_MS="${BOOP_LOCAL_TIMEOUT_MS:-300000}" UG_OFF=1 \
    "$@"
}
