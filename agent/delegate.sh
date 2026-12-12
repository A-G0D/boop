#!/usr/bin/env bash
# Hands a task to a worker agent and prints its answer.
#   delegate.sh <deepseek|haiku> "<task>" [workdir]
# deepseek: headless Claude Code pointed at DeepSeek's Anthropic-compatible API (cheap bulk work; default).
# haiku:    headless Claude Code on Claude Haiku (when DeepSeek is not enough).
# Workers are read-only: they can read, search and run a few harmless inspection commands, nothing else.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)/core/boop_env.sh"
export PATH="$HOME/.local/bin:$HOME/.local/share/mise/installs/jq/latest:/opt/homebrew/bin:/usr/local/bin:$PATH"
ENGINE=${1:?engine: deepseek|haiku}
TASK=${2:?task}
DIR=${3:-$HOME}
TOOLS="Read,Glob,Grep,Bash(ls:*),Bash(git status:*),Bash(git log:*),Bash(git diff:*),Bash(cat:*),Bash(wc:*),Bash(df:*),Bash(du:*)"
SYS=${DELEGATE_SYS:-"You are a worker for a voice assistant. Investigate with the read-only tools you have, then answer in at most six plain sentences. No markdown, no lists."}
# Optional web research: DELEGATE_MCP=<mcp json that serves only agent/mcp/research_tools.py> adds those tools to the worker.
# The worker still never gets the built-in WebSearch/WebFetch, Agent, edit or write tools.
EXTRA=()
if [ -n "${DELEGATE_MCP:-}" ] && [ -f "$DELEGATE_MCP" ]; then
  TOOLS="$TOOLS,mcp__tandem-research"
  EXTRA=(--mcp-config "$DELEGATE_MCP" --strict-mcp-config)
fi
cd "$DIR" 2>/dev/null || cd "$HOME"

boop_local_mode && ENGINE=local   # local mode wins over the engine the caller asked for
case "$ENGINE" in
  local)
    # validated here (stderr of the worker is discarded below); a bad URL/model is reported, never routed to the cloud
    boop_load_local || { echo "The local engine is not set up: check BOOP_LOCAL_URL and BOOP_LOCAL_MODEL."; exit 1; }
    # DELEGATE_THINKING=<tokens>: unset/0 = 0 (no thinking field is sent to the local server), >0 = budget.
    if [ "${DELEGATE_THINKING:-0}" -gt 0 ] 2>/dev/null; then export MAX_THINKING_TOKENS="$DELEGATE_THINKING"; else export MAX_THINKING_TOKENS=0; fi
    OUT=$(LG_WORKER=1 boop_local_exec claude -p "$TASK" --model "$BOOP_LOCAL_MODEL" --output-format json --setting-sources project \
        --permission-mode default --allowedTools "$TOOLS" \
        --disallowedTools "WebFetch,WebSearch,Agent,Task,Workflow" \
        --append-system-prompt "$SYS" ${EXTRA[@]+"${EXTRA[@]}"} --no-session-persistence </dev/null 2>/dev/null)
    ;;
  deepseek)
    boop_load_deepseek_key
    : "${DEEPSEEK_API_KEY:?DEEPSEEK_API_KEY not set}"
    MODEL=${DEEPSEEK_MODEL:-deepseek-flash}
    # DELEGATE_THINKING=<tokens>: unset/0 = thinking off (DeepSeek needs thinking:{type:disabled}), >0 = budget.
    if [ "${DELEGATE_THINKING:-0}" -gt 0 ] 2>/dev/null; then export MAX_THINKING_TOKENS="$DELEGATE_THINKING"; unset CLAUDE_CODE_EXTRA_BODY
    else export MAX_THINKING_TOKENS=0 CLAUDE_CODE_EXTRA_BODY='{"thinking":{"type":"disabled"}}'; fi
    OUT=$(env -u ANTHROPIC_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN -u CLAUDE_CODE_USE_BEDROCK -u CLAUDE_CODE_USE_VERTEX \
      ANTHROPIC_BASE_URL="${DEEPSEEK_BASE_URL:-https://api.deepseek.com/anthropic}" \
      ANTHROPIC_AUTH_TOKEN=$DEEPSEEK_API_KEY \
      ANTHROPIC_MODEL="$MODEL" ANTHROPIC_DEFAULT_OPUS_MODEL="$MODEL" ANTHROPIC_DEFAULT_SONNET_MODEL="$MODEL" \
      ANTHROPIC_DEFAULT_HAIKU_MODEL="$MODEL" ANTHROPIC_SMALL_FAST_MODEL="$MODEL" CLAUDE_CODE_SUBAGENT_MODEL="$MODEL" \
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 API_TIMEOUT_MS=300000 UG_OFF=1 LG_WORKER=1 \
      claude -p "$TASK" --model "$MODEL" --output-format json --setting-sources project \
        --permission-mode default --allowedTools "$TOOLS" \
        --disallowedTools "WebFetch,WebSearch,Agent,Task,Workflow" \
        --append-system-prompt "$SYS" ${EXTRA[@]+"${EXTRA[@]}"} --no-session-persistence </dev/null 2>/dev/null)
    ;;
  haiku)
    OUT=$(env -u ANTHROPIC_BASE_URL -u ANTHROPIC_AUTH_TOKEN -u ANTHROPIC_MODEL -u ANTHROPIC_DEFAULT_OPUS_MODEL -u ANTHROPIC_DEFAULT_SONNET_MODEL -u ANTHROPIC_DEFAULT_HAIKU_MODEL -u ANTHROPIC_SMALL_FAST_MODEL -u CLAUDE_CODE_SUBAGENT_MODEL UG_OFF=1 claude -p "$TASK" --model haiku --output-format json --setting-sources project \
        --permission-mode default --allowedTools "$TOOLS" \
        --disallowedTools "WebFetch,WebSearch,Agent,Task,Workflow" \
        --append-system-prompt "$SYS" ${EXTRA[@]+"${EXTRA[@]}"} --no-session-persistence </dev/null 2>/dev/null)
    ;;
  *) echo "unknown engine $ENGINE" >&2; exit 2 ;;
esac
if command -v jq >/dev/null 2>&1; then printf '%s' "$OUT" | jq -r '.result // .error // "The worker returned nothing."'; else printf '%s' "$OUT"; fi
