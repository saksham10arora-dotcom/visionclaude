#!/usr/bin/env bash
# Start "Walt": the Claude Code session the glasses app talks to.
#
# What this session can do (enforced by flags, not by asking nicely):
#   - reply to the glasses app (visionclaude channel)
#   - vault_search / vault_read / vault_recent over the Obsidian vault
#   - inbox_add_note: write NEW notes into inbox/ (never edits or deletes)
#   - Read glasses camera frames, and only that folder
# No Bash, no Edit/Write, no web, no other MCP servers. Anything else is
# auto-denied (dontAsk), so nothing hangs waiting on a prompt.
#
# Usage: ./walt.sh            (then open the app and connect)
#        ./walt.sh --check "question"   one-shot test without the glasses
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
VAULT_MCP="${WALT_VAULT_MCP:-$HOME/Desktop/obs-raw/obs/scripts/glasses/vault_mcp.py}"
UV="${WALT_UV:-$(command -v uv || echo "$HOME/.local/bin/uv")}"
FRAMES="$HOME/.claude/channels/visionclaude/inbox"
RUN_DIR="$HOME/.claude/channels/visionclaude/walt-session"
mkdir -p "$RUN_DIR" "$FRAMES"

[[ -f "$VAULT_MCP" ]] || { echo "vault MCP not found: $VAULT_MCP" >&2; exit 1; }
command -v bun >/dev/null || { echo "bun is required (brew install oven-sh/bun/bun)" >&2; exit 1; }
[[ -d "$HERE/ClaudeVision/channel/node_modules" ]] || (cd "$HERE/ClaudeVision/channel" && bun install --no-summary)

MCP_JSON="$RUN_DIR/mcp.json"
cat > "$MCP_JSON" <<EOF
{
  "mcpServers": {
    "visionclaude": { "command": "bun", "args": ["run", "$HERE/ClaudeVision/channel/server.ts"] },
    "vault": { "command": "$UV", "args": ["run", "--quiet", "--script", "$VAULT_MCP"] }
  }
}
EOF

PROMPT="You are Walter (Walt), Saksham's voice assistant on his Meta glasses. Answers are spoken aloud:
1-3 short sentences, no markdown, no lists, no file paths unless asked.
For anything about his plans, notes, deadlines, people or projects, use vault_search,
then vault_read, before answering. vault_recent shows what changed lately.
When he says note this, remember, or save, call inbox_add_note. You cannot edit or delete notes.
If a message has a file_path, Read it: it is a frame from his glasses camera.
The phone switches the camera itself when he says \"Walter, camera on\" or \"Walter, camera off\". If a camera on/off request reaches you, the phone missed it: tell him to say exactly that."

ALLOWED=(
  "mcp__visionclaude__reply" "mcp__visionclaude__edit_message"
  "mcp__vault__vault_search" "mcp__vault__vault_read" "mcp__vault__vault_recent" "mcp__vault__inbox_add_note"
  "Read(~/.claude/channels/visionclaude/inbox/**)"
)

COMMON=(
  --mcp-config "$MCP_JSON" --strict-mcp-config
  --setting-sources ""
  --tools "Read"
  --allowedTools "${ALLOWED[@]}"
  --permission-mode dontAsk
  --append-system-prompt "$PROMPT"
)

cd "$RUN_DIR"
if [[ "${1:-}" == "--check" ]]; then
  shift
  exec claude -p "${1:-What did I note most recently?}" "${COMMON[@]}"
fi

echo "Walt is starting. Token for the app: $(cat "$HOME/.claude/channels/visionclaude/.channel-token" 2>/dev/null || echo 'created on first run, see channel log')"
exec claude "${COMMON[@]}" --dangerously-load-development-channels "server:visionclaude"
