#!/usr/bin/env bash
# Claude Code attention hook — feeds the "Claude Attention" menu bar app.
# Wired (in ~/.claude/settings.json) to: Notification, Stop, UserPromptSubmit, SessionEnd.
#
# Maintains ~/.claude/attention/<session_id>.json — one file per session that
# currently needs the user. The app watches the directory, posts the banner
# (as itself, not Script Editor), and shows the pending list in the menu bar.
#
# Supersedes notify.sh (osascript-based; kept on disk as a rollback).

# UserPromptSubmit stdout is injected into the conversation as context — stay silent.
exec 1>/dev/null 2>&1

input=$(cat)
dir="$HOME/.claude/attention"
app="$HOME/Applications/Claude Attention.app"
mkdir -p "$dir"

event=$(printf '%s' "$input" | jq -r '.hook_event_name // empty')
sid=$(printf '%s' "$input" | jq -r '.session_id // empty')
[ -z "$sid" ] && exit 0
file="$dir/$sid.json"

case "$event" in
  UserPromptSubmit|SessionEnd)
    # User responded or session ended — this session no longer needs attention.
    rm -f "$file"
    exit 0
    ;;
  Notification)
    state="needs_input"
    message=$(printf '%s' "$input" | jq -r '.message // "Claude needs your input"')
    ;;
  Stop)
    state="finished"
    message="Finished — waiting for you"
    ;;
  *)
    exit 0
    ;;
esac

cwd=$(printf '%s' "$input" | jq -r '.cwd // empty')
transcript=$(printf '%s' "$input" | jq -r '.transcript_path // empty')
project=$(basename "${cwd:-Claude}")

# Session name: last ai-title record in the transcript. Null until Claude Code
# names the session a few turns in — fall back to the project dir.
# Preview: first ~300 chars of Claude's most recent text reply, so hovering a
# chip shows what the session was saying when it stopped.
title=""
preview=""
if [ -n "$transcript" ] && [ -f "$transcript" ]; then
  title=$(grep '"type":"ai-title"' "$transcript" 2>/dev/null | tail -1 | jq -r '.aiTitle // empty' 2>/dev/null)
  # Look back far enough to skip runs of tool_use-only records, and take the
  # last non-empty text — Claude's narration right before it stopped/asked.
  preview=$(grep '"type":"assistant"' "$transcript" 2>/dev/null | tail -40 \
    | jq -rs '[.[] | .message.content[]? | select(.type == "text") | .text | select(length > 1)] | last // ""' 2>/dev/null \
    | tr '\n\t' '  ')
fi
[ -z "$title" ] && title="$project"

# __CFBundleIdentifier = bundle id of the app this session runs in (Terminal,
# iTerm2, VS Code, Claude desktop, ...). Lets the app focus the right window
# on click. Empty for headless background jobs.
jq -n \
  --arg sid "$sid" --arg state "$state" --arg message "$message" \
  --arg title "$title" --arg project "$project" --arg cwd "$cwd" \
  --arg terminal "${__CFBundleIdentifier:-}" --arg preview "$preview" \
  --argjson ts "$(date +%s)" \
  '{session_id: $sid, state: $state, message: $message, title: $title,
    project: $project, cwd: $cwd, terminal: $terminal,
    preview: ($preview | .[0:700]), ts: $ts}' \
  > "$file.tmp" && mv -f "$file.tmp" "$file"   # mv so the dir-watcher sees an event

if [ -d "$app" ]; then
  pgrep -xq ClaudeAttention || open -g "$app"
else
  # App not built — fall back to the legacy osascript banner.
  esc() { printf '%s' "$1" | sed 's/"/\\"/g'; }
  osascript -e "display notification \"$(esc "$message")\" with title \"$(esc "$title")\" subtitle \"$(esc "$project")\" sound name \"Glass\""
fi
exit 0
