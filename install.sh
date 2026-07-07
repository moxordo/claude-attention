#!/usr/bin/env bash
# Claude Attention installer.
#
#   curl -fsSL https://raw.githubusercontent.com/moxordo/claude-attention/main/install.sh | bash
#
# Builds the app FROM SOURCE on your machine (swiftc) — deliberately: we can't
# notarize, and a downloaded prebuilt binary would be quarantined by
# Gatekeeper. A locally built app has no quarantine flag and just runs.
#
# What it does:
#   1. Builds Claude Attention.app -> ~/Applications
#   2. Installs the hook script  -> ~/.claude/hooks/attention.sh
#   3. Wires Notification/Stop/UserPromptSubmit/SessionEnd hooks into
#      ~/.claude/settings.json (idempotent merge; backup written first)
#   4. Launches the app and posts a test notification
set -euo pipefail

REPO="moxordo/claude-attention"
BRANCH="main"

say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || fail "macOS only."
command -v swiftc >/dev/null 2>&1 || fail "swiftc not found — install Xcode Command Line Tools first: xcode-select --install"
command -v jq >/dev/null 2>&1 || fail "jq not found — install it first: brew install jq"

# Locate sources: local checkout if run from the repo, otherwise fetch tarball.
SRC=""
CLEANUP=""
if [ -f "${BASH_SOURCE[0]:-/dev/null}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/app/main.swift" ]; then
  SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  say "Installing from local checkout: $SRC"
else
  TMP="$(mktemp -d)"
  CLEANUP="$TMP"
  say "Fetching $REPO@$BRANCH"
  curl -fsSL "https://github.com/$REPO/archive/refs/heads/$BRANCH.tar.gz" | tar -xz -C "$TMP"
  SRC="$TMP/$(ls "$TMP" | head -1)"
fi

# 1. Build the app.
say "Building Claude Attention.app (swiftc)"
bash "$SRC/app/build.sh"

# 2. Hook script.
say "Installing hook -> ~/.claude/hooks/attention.sh"
mkdir -p "$HOME/.claude/hooks" "$HOME/.claude/attention"
install -m 0755 "$SRC/hooks/attention.sh" "$HOME/.claude/hooks/attention.sh"

# 3. Wire hooks into settings.json (append-if-absent per event; preserves
#    everything else in the file, including other hooks).
SETTINGS="$HOME/.claude/settings.json"
CMD="~/.claude/hooks/attention.sh"
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
cp "$SETTINGS" "$SETTINGS.bak-claude-attention"
say "Wiring hooks into settings.json (backup: $SETTINGS.bak-claude-attention)"
jq --arg cmd "$CMD" '
  def ensure(ev):
    .hooks[ev] = ((.hooks[ev] // [])
      | if any(.[]?; any(.hooks[]?; .command == $cmd)) then .
        else . + [{"hooks": [{"type": "command", "command": $cmd}]}] end);
  .hooks = (.hooks // {})
  | ensure("Notification") | ensure("Stop")
  | ensure("UserPromptSubmit") | ensure("SessionEnd")
' "$SETTINGS" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"

# 4. Smoke test: post a demo entry through the real hook path.
say "Posting a test notification"
printf '%s' '{"hook_event_name":"Notification","session_id":"install-test","message":"Claude Attention installed — drag me to the trash chip!","cwd":"'"$HOME"'","transcript_path":""}' \
  | "$HOME/.claude/hooks/attention.sh"

[ -n "$CLEANUP" ] && rm -rf "$CLEANUP"

say "Done. Look for the orange knob at the bottom-right of your screen."
echo "    • Hover the knob to fan out sessions; drag chips to the trash chip to dismiss."
echo "    • Settings: menu bar sparkle icon -> Settings…"
echo "    • Note: Claude Code sessions started before this install keep their old"
echo "      hook config — new sessions pick it up automatically."
echo "    • Dismiss the test chip by dragging it to the trash (or ⌥-click)."
