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
