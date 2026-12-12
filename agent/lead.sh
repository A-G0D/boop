#!/usr/bin/env bash
# Starts Tandem's lead agent: headless Claude Code on DeepSeek (default) or Claude Haiku.
#   TANDEM_LEAD=deepseek|haiku|local  lead.sh <claude arguments...>
# The DeepSeek key is read here (env, keychain, ~/.config/boop/config.env), never by the app itself.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)/core/boop_env.sh"
export PATH="$HOME/.local/bin:$HOME/.local/share/mise/installs/jq/latest:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
ENGINE=${TANDEM_LEAD:-deepseek}
# Thinking: TANDEM_THINKING=off|on (default: on only when MAX_THINKING_TOKENS > 0). Fixed for the process lifetime.
# DeepSeek thinks unless the request says thinking:{type:disabled}; MAX_THINKING_TOKENS=0 alone does not stop it.
THINK=${TANDEM_THINKING:-}
[ -z "$THINK" ] && { [ "${MAX_THINKING_TOKENS:-0}" -gt 0 ] 2>/dev/null && THINK=on || THINK=off; }
if [ "$THINK" = "off" ]; then
  export MAX_THINKING_TOKENS=0
  [ "$ENGINE" = "deepseek" ] && export CLAUDE_CODE_EXTRA_BODY='{"thinking":{"type":"disabled"}}'
fi
if [ "$ENGINE" = "deepseek" ]; then
  boop_load_deepseek_key
  # TANDEM_BASE_URL: audit/test override ; wins over the configured value
  : "${DEEPSEEK_API_KEY:?DEEPSEEK_API_KEY not set}"
  MODEL=${DEEPSEEK_MODEL:-deepseek-flash}
  exec env -u ANTHROPIC_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN -u CLAUDE_CODE_USE_BEDROCK -u CLAUDE_CODE_USE_VERTEX \
    ANTHROPIC_BASE_URL="${TANDEM_BASE_URL:-${DEEPSEEK_BASE_URL:-https://api.deepseek.com/anthropic}}" \
    ANTHROPIC_AUTH_TOKEN=$DEEPSEEK_API_KEY \
    ANTHROPIC_MODEL="$MODEL" ANTHROPIC_DEFAULT_OPUS_MODEL="$MODEL" ANTHROPIC_DEFAULT_SONNET_MODEL="$MODEL" \
    ANTHROPIC_DEFAULT_HAIKU_MODEL="$MODEL" ANTHROPIC_SMALL_FAST_MODEL="$MODEL" CLAUDE_CODE_SUBAGENT_MODEL="$MODEL" \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 API_TIMEOUT_MS=300000 UG_OFF=1 \
    claude "$@" --model "$MODEL"
elif [ "$ENGINE" = "local" ]; then
  # local: same CLI against a server on this Mac (BOOP_LOCAL_URL / BOOP_LOCAL_MODEL). TANDEM_BASE_URL is ignored; no fallback.
  boop_load_local || exit 1
  boop_local_exec claude "$@" --model "$BOOP_LOCAL_MODEL"
  exit 1
elif [ "$ENGINE" = "haiku" ]; then
  exec env UG_OFF=1 claude "$@" --model haiku
else
  echo "Unknown TANDEM_LEAD '$ENGINE' (use deepseek, haiku or local)." >&2
  exit 2
fi
