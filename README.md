# Attention

A tiny native macOS menu-bar app — an attention hub. It tracks which [Claude Code](https://claude.com/claude-code)
sessions need your attention — and replaces notification banners with something
better: a draggable corner **knob** with a radial fan of session **chips**.

- 🟠 **Knob**: persistent count badge at the bottom-right (drag it anywhere).
  Orange = sessions need input, gray = finished sessions, hidden at zero.
- ✨ **Arrival animation**: a new event materializes a chip (host-app icon +
  full preview card of what Claude last said), lingers a few seconds, then
  absorbs into the knob with a pulse.
- 🪭 **Radial fan**: hover the knob and every pending session fans out as a
  chip ring around it. Hover a chip for a preview card; click to jump to that
  session's terminal window; drag it onto the 🗑 trash chip to dismiss.
- 🎯 **Click-to-focus**: chips activate the app hosting the session (Ghostty,
  Terminal, VS Code, Claude desktop, …) and — with a one-time Accessibility
  grant — raise the exact window.
- 🧩 **Open protocol**: sessions are just JSON files in `~/.claude/attention/`.
  Anything that can write a file can post a chip (CI, cron, scripts).

No Electron, no dependencies, one Swift file. Built from source on your
machine in ~2 seconds.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/moxordo/claude-attention/main/install.sh | bash
```

Requirements: macOS 13+, Xcode Command Line Tools (`xcode-select --install`),
`jq` (`brew install jq`). Claude Code sessions started before installing keep
their old hook config — new sessions pick it up automatically.

Why build from source instead of shipping a binary? Apple auto-denies
Notification Center — and Gatekeeper quarantines downloads — for apps that
aren't notarized. A locally built app has no quarantine flag and needs no
notarization. `swiftc` compiles the single source file in seconds. (See
[docs/DESIGN.md](docs/DESIGN.md) for the full story.)

Uninstall:

```sh
curl -fsSL https://raw.githubusercontent.com/moxordo/claude-attention/main/uninstall.sh | bash
```

## How it works

```
Claude Code hooks (settings.json)          Attention.app
────────────────────────────────           ───────────────────────────────
Notification  ──┐                          watches ~/.claude/attention/
Stop          ──┤→ attention.sh ──writes──→  <session_id>.json
UserPromptSubmit┤     (jq)        deletes    │
SessionEnd    ──┘                            ├─ knob: count badge (drag to move)
                                             ├─ new event → arrival chip animation
                                             ├─ hover → radial fan of session chips
                                             └─ menu bar item: 🔔 N + dropdown list
```

The hook captures, per session: the ai-generated title, the message ("Claude
needs your permission…"), the hosting app's bundle id (`__CFBundleIdentifier`),
and a ≤700-char snippet of Claude's last reply pulled from the transcript —
that's what the preview cards show.

**Dismissal is driven by the same hooks**: answering a session
(`UserPromptSubmit`) or ending it (`SessionEnd`) clears its entry everywhere.
Manual: ⌥-click a chip/menu item, drag a chip to the trash chip, or Dismiss
All. Stale entries (crashed sessions) prune after 24 h.

## Interactions

| gesture | effect |
|---|---|
| hover knob | knob lifts, sessions fan out as chips |
| hover chip | preview card (title · age, message, Claude's last reply) |
| click chip | focus that session's app + window |
| ⌥-click chip | dismiss |
| drag chip → 🗑 | dismiss (trash highlights red; miss = spring back) |
| click knob | pin the fan open (white ring) |
| drag knob | move it anywhere; position persists. Drop near the corner to snap back to auto |
| menu bar 🔔 | dropdown list of all sessions + Settings… |

## Settings

Menu bar item → **Settings…** opens `~/.claude/attention-app/prefs.json`;
edits apply live.

| key | default | meaning |
|---|---|---|
| `arrival_hold_seconds` | 5 | how long the arrival chip lingers |
| `absorb_seconds` | 0.35 | absorb-into-knob animation duration |
| `fan_open_seconds` | 0.28 | fan fly-out duration |
| `fan_stagger_seconds` | 0.03 | per-chip delay on fan open |
| `fan_inner_radius` | 62 | inner chip ring radius (px) |
| `fan_outer_radius` | 108 | outer chip ring radius (px) |
| `knob_lift` | 80 | hover rise off the corner (px, auto mode) |
| `preview_max_lines` | 8 | preview card lines |
| `sound_enabled` | true | Glass sound on needs-input arrivals |
| `knob_x` / `knob_y` | — | saved drag position (absent = auto corner) |

## Posting from other tools

The state directory is the API. Any process can show a chip:

```sh
jq -n --arg t "CI failed" --arg m "deploy-prod #412" \
  '{session_id:"ci-412", state:"needs_input", title:$t, message:$m,
    project:"github-actions", terminal:"com.google.Chrome",
    preview:"Job failed at step terraform apply…", ts: now|floor}' \
  > ~/.claude/attention/ci-412.json
```

`state`: `needs_input` (orange, sound) or `finished` (gray). `terminal`: bundle
id to activate on click. Delete the file to dismiss.

## Tips

- **Duplicate notifications from your terminal?** Claude Code also sends
  desktop notifications through the terminal itself — its `preferredNotifChannel`
  setting defaults to `auto`, which posts native banners via iTerm2, Ghostty,
  and Kitty when the window is unfocused. To make Attention the single source,
  add to `~/.claude/settings.json`:
  `"preferredNotifChannel": "notifications_disabled"`
- Debug log: `~/.claude/attention-app/app.log`
- Rebuild after editing source: `bash app/build.sh`

## License

MIT
