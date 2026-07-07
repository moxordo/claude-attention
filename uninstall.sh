#!/usr/bin/env bash
# Removes Claude Attention: app, hook script, and settings.json wiring.
# Leaves ~/.claude/attention/ state and prefs.json in place (delete manually
# if you want a clean slate).
set -euo pipefail

say() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }

say "Stopping app"
pkill -x ClaudeAttention 2>/dev/null || true

say "Removing ~/Applications/Claude Attention.app"
rm -rf "$HOME/Applications/Claude Attention.app"

SETTINGS="$HOME/.claude/settings.json"
CMD="~/.claude/hooks/attention.sh"
if [ -f "$SETTINGS" ] && command -v jq >/dev/null 2>&1; then
  say "Unwiring hooks from settings.json"
  cp "$SETTINGS" "$SETTINGS.bak-claude-attention-uninstall"
  jq --arg cmd "$CMD" '
    .hooks = ((.hooks // {}) | with_entries(
      .value |= map(select((.hooks // []) | any(.command == $cmd) | not))
    ) | with_entries(select(.value | length > 0)))
  ' "$SETTINGS" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"
fi

say "Removing hook script"
rm -f "$HOME/.claude/hooks/attention.sh"

say "Done. Kept: ~/.claude/attention/ (state), ~/.claude/attention-app/prefs.json (settings)."
