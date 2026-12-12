#!/usr/bin/env bash
# Runs one background coding task in an isolated git worktree.  task_worker.sh <engine> <worktree> <prompt-file> <jobdir>
# The worker can read, edit inside the worktree, run the project's own test/typecheck commands and commit.
# It cannot push, browse the web, or spawn further agents. It reports to <jobdir>/done.json and a notification.
set -uo pipefail
export PATH="$HOME/.local/bin:$HOME/.local/share/mise/installs/jq/latest:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
for d in "$HOME"/.local/share/mise/installs/node/22/bin "$HOME"/.local/share/mise/installs/pnpm/*; do [ -d "$d" ] && PATH="$PATH:$d"; done
. "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)/core/boop_env.sh"
ENGINE=$1 WT=$2 PROMPT=$3 JOB=$4
echo $$ > "$JOB/pid"
TOOLS="Read,Glob,Grep,Edit,Write,Bash(git status:*),Bash(git diff:*),Bash(git add:*),Bash(git commit:*),Bash(git log:*),Bash(ls:*),Bash(cat:*),Bash(rg:*),Bash(pnpm test:*),Bash(pnpm typecheck:*),Bash(npm test:*),Bash(cargo check:*),Bash(cargo test:*),Bash(cargo build:*)"
cd "$WT" || exit 1
boop_local_mode && ENGINE=local   # local mode wins over the engine the caller asked for
if [ "$ENGINE" = "local" ]; then
  # a bad URL/model lands in err.log and done.json (exit 1); never routed to the cloud
  if boop_load_local 2> "$JOB/err.log"; then
    ( BOOP_LOCAL_TIMEOUT_MS=900000 LG_WORKER=1 boop_local_exec claude -p "$(cat "$PROMPT")" --model "$BOOP_LOCAL_MODEL" --output-format json --setting-sources project \
        --permission-mode acceptEdits --allowedTools "$TOOLS" --disallowedTools "WebFetch,WebSearch,Agent,Task,Workflow" \
        --no-session-persistence > "$JOB/out.json" 2> "$JOB/err.log" < /dev/null )
  else
    false
  fi
elif [ "$ENGINE" = "deepseek" ]; then
  boop_load_deepseek_key
  MODEL=${DEEPSEEK_MODEL:-deepseek-flash}
  env -u ANTHROPIC_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN \
    ANTHROPIC_BASE_URL="${DEEPSEEK_BASE_URL:-https://api.deepseek.com/anthropic}" ANTHROPIC_AUTH_TOKEN=${DEEPSEEK_API_KEY:-} \
    ANTHROPIC_MODEL="$MODEL" ANTHROPIC_DEFAULT_OPUS_MODEL="$MODEL" ANTHROPIC_DEFAULT_SONNET_MODEL="$MODEL" \
    ANTHROPIC_DEFAULT_HAIKU_MODEL="$MODEL" ANTHROPIC_SMALL_FAST_MODEL="$MODEL" CLAUDE_CODE_SUBAGENT_MODEL="$MODEL" \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 API_TIMEOUT_MS=900000 UG_OFF=1 LG_WORKER=1 \
    claude -p "$(cat "$PROMPT")" --model "$MODEL" --output-format json --setting-sources project \
      --permission-mode acceptEdits --allowedTools "$TOOLS" --disallowedTools "WebFetch,WebSearch,Agent,Task,Workflow" \
      --no-session-persistence > "$JOB/out.json" 2> "$JOB/err.log" < /dev/null
else
  env -u ANTHROPIC_BASE_URL -u ANTHROPIC_AUTH_TOKEN -u ANTHROPIC_MODEL -u ANTHROPIC_DEFAULT_OPUS_MODEL -u ANTHROPIC_DEFAULT_SONNET_MODEL -u ANTHROPIC_DEFAULT_HAIKU_MODEL -u ANTHROPIC_SMALL_FAST_MODEL -u CLAUDE_CODE_SUBAGENT_MODEL UG_OFF=1 claude -p "$(cat "$PROMPT")" --model haiku --output-format json --setting-sources project \
      --permission-mode acceptEdits --allowedTools "$TOOLS" --disallowedTools "WebFetch,WebSearch,Agent,Task,Workflow" \
      --no-session-persistence > "$JOB/out.json" 2> "$JOB/err.log" < /dev/null
fi
rc=$?
BASE=$(jq -r '.base // empty' "$JOB/meta.json")
SUMMARY=$(jq -r '.result // "The worker returned no summary."' "$JOB/out.json" 2>/dev/null || echo "The worker returned no summary.")
DIFFSTAT=$(git -C "$WT" diff --stat "${BASE:-HEAD}" 2>/dev/null | tail -6)
BRANCH=$(git -C "$WT" rev-parse --abbrev-ref HEAD)
jq -n --arg s "$SUMMARY" --arg d "$DIFFSTAT" --arg b "$BRANCH" --argjson rc "$rc" '{summary:$s,diffstat:$d,branch:$b,exit:$rc}' > "$JOB/done.json"
PROJECT=$(jq -r '.project' "$JOB/meta.json")
osascript -e "display notification \"Finished: $PROJECT\" with title \"Tandem task done\"" >/dev/null 2>&1
