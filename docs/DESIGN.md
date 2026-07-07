# Design Decisions

A decision log for Claude Attention. Each entry: the problem, what we chose,
why, and what we learned the hard way. This app was designed iteratively in a
single evening with Claude Code driving; the sequence below mirrors that
evolution.

## 1. Why not `osascript display notification`

The original setup was a Claude Code `Notification` hook running
`osascript -e "display notification …"`. macOS attributes every notification
to the **bundle that posts it**, and AppleScript notifications are delivered
through Script Editor's bundle — so banners carried Script Editor's icon and
clicking them opened Script Editor. There is no flag to change this; the only
fix is posting from an app bundle you own.

## 2. Why not `UNUserNotificationCenter` (the war story)

The obvious "right" way — a small app bundle posting native notifications —
does not work for hobby apps on modern macOS (verified on macOS 26.6):

- `requestAuthorization` returns `UNErrorDomain Code=1` ("Notifications are
  not allowed for this application") **immediately, without ever showing the
  permission prompt**, for apps that aren't notarized.
- Tried and failed: ad-hoc signing, real Apple Development identity signing,
  fresh bundle id, `/Applications` vs `~/Applications`, `lsregister -f`,
  restarting `usernoted`. The denial is policy, not cache.
- Trap: `UNUserNotificationCenter.add()` **succeeds silently** when denied —
  the banner just never renders. If you ever gate on native notifications,
  gate on `getNotificationSettings`, not on `add()` errors.
- Notification permission is not TCC — there's no `tccutil reset` for it, and
  no CLI escape hatch at all.

Decision: own the entire presentation layer with `NSPanel`s. Floating panels
need **zero permissions**, and owning them turned out to be the feature — the
knob/fan/drag interactions below are impossible with Notification Center.

## 3. File-based state as the protocol

One JSON file per session in `~/.claude/attention/` — written and deleted by
a single hook script wired to four Claude Code hook events:

| event | meaning | action |
|---|---|---|
| `Notification` | needs permission / waiting for input | write `state: needs_input` |
| `Stop` | turn finished | write `state: finished` |
| `UserPromptSubmit` | user answered | delete |
| `SessionEnd` | session over | delete |

Why files and not IPC: crash-safe (state survives app restarts), inspectable
(`cat` the dir), trivially integratable (anything that writes a file can post
a notification chip), and the app just needs a directory watcher
(`DispatchSource` on the dir fd) plus a 15 s poll as belt-and-suspenders.

Two subtleties:
- Writes go to a temp file then `mv` — rename generates a directory event
  (overwriting a file in place does not) and readers never see partial JSON.
- The hook stays silent (`exec 1>/dev/null`) because `UserPromptSubmit`
  stdout is injected into the conversation context.

## 4. What the hook captures

Beyond title/message: the hosting app's bundle id from
`__CFBundleIdentifier` (macOS sets it for every process launched from an app
bundle — the terminal's shell inherits it, Claude Code inherits from the
shell, the hook inherits from Claude Code), and a **preview** — the last
non-empty assistant text block from the transcript JSONL (look back ~40
records to skip runs of tool-calls; cap 700 chars). The preview is what makes
hover cards useful: you see what Claude was saying when it stopped.

## 5. Presentation evolution: banners → deck → knob + chips

- v1: banner cards, stacked. Screen real estate scaled linearly with pending
  sessions.
- v2: macOS-style collapsed deck with hover-expand. Better, still card-shaped.
- v3 (current): **persistent knob + radial chip fan + arrival animations**.
  Banners deleted entirely. Rationale: banners are transient but attention
  debt is not — a knob with a count is the honest representation. A "new
  notification" is just a chip joining the knob (arrival animation with a
  preview card that lingers `arrival_hold_seconds`, then absorbs; the knob
  pulses). On relaunch, pre-existing entries are seeded without replaying
  arrivals.

## 6. Radial fan geometry

Chips sit on rings around the knob (defaults 62 / 108 px). Nothing about the
arc is hardcoded:

- **Adaptive arcs**: sample each ring every 5°, keep angles where a chip
  fully fits on-screen, take the longest contiguous run. A corner knob gets a
  half-circle automatically; a mid-screen knob gets a full circle.
- **Geometric capacity**: chips per ring = arc span ÷ the angular width one
  chip subtends at that radius (`2·asin((chip/2 + gap) / r)`). Tightening the
  radii reduces capacity instead of overlapping chips.
- **Hover lift**: in auto-corner mode the knob rises (`knob_lift`) before
  fanning, buying arc room. The mouse-watchdog treats the whole
  corner-to-raised column as "inside" — otherwise the knob rises away from
  the cursor and immediately yo-yos closed.
- The last fan slot is the 🗑 **trash chip**: drag a session chip onto it to
  dismiss (red highlight on proximity, spring-back to the chip's remembered
  home rect on a miss). Session-state changes mid-drag defer the fan rebuild
  until the drop, so the dragged panel isn't torn down under the cursor.

## 7. Hover state across many small windows

Enter/exit tracking events are unreliable for this: a panel that closes under
the cursor never fires `mouseExited`, leaking any counter. Rule adopted
everywhere: **events are triggers; decisions re-check reality** — every
open/close decision recomputes `NSEvent.mouseLocation` against live panel
frames (inflated for travel slack) on a 0.3 s timer.

## 8. Click-to-focus and AX window raising

Clicking a chip activates the captured bundle id, then (given a one-time
Accessibility grant) walks the app's AX windows and raises the one whose
title contains the session's project / cwd basename / ai-title. Limitations
accepted: AX enumerates windows, not tabs — background tabs match only when
active; Accessibility for a non-notarized app must be enabled manually in
System Settings after the first prompt.

## 9. Draggability and prefs

Borderless panels have no title bar, so dragging is hand-rolled in the shared
`HotView`: record mouse-down point + window origin, move by delta, 3 px
threshold separates clicks from drags (click fires on mouse-up only if no
drag). The knob's dropped position persists in `prefs.json`; dropping within
60 px of the auto corner snaps back to automatic placement. All tunables
(hold time, animation durations, ring radii, lift, preview lines, sound)
live in the same JSON file, surfaced via a menu "Settings…" item and
**live-reloaded** by mtime check — no rebuild, no restart.

## 10. Animation performance

Two fixes that mattered when animations felt laggy:
- **`hasShadow = false` on chip windows** — macOS recomputes a window's
  shadow on every frame of a window-move animation; shadows are the dominant
  stutter source for many small moving windows.
- `animator().setFrame(_, display: false)` — don't force a redraw per frame
  for static content.

If it ever needs to be smoother still, the structural upgrade is rendering
all chips as `CALayer`s inside one large transparent window (one compositing
surface instead of N windows).

## 11. Distribution: build-from-source one-liner

No notarization (requires a paid Developer ID) means a **downloaded** binary
would be quarantined by Gatekeeper and notification-blocked. A **locally
built** binary has no quarantine flag and runs as-is. Since the app is one
Swift file compiling in ~2 s with the Xcode CLT, `install.sh` builds from
source — this is not a compromise; it's the only distribution that works
without an Apple Developer subscription, and it doubles as the dev loop
(`bash app/build.sh`).

The installer merges hook wiring into `~/.claude/settings.json` with jq,
append-if-absent per event, preserving all other user hooks; a backup is
written first.

## 12. Known coexistence quirk

Claude Code also notifies through the terminal itself: its
`preferredNotifChannel` setting defaults to `auto`, which posts native
desktop notifications via iTerm2, Ghostty, and Kitty when the window is
unfocused. Those fire on their own schedule (notably turn-completion)
independent of hooks — so you can see a bare "Ghostty" notification with no
matching chip. For a single source of truth, set in `~/.claude/settings.json`:
`"preferredNotifChannel": "notifications_disabled"`. (The old
`claude config set` CLI for this no longer exists; it's a settings key now.)

## 13. Naming

The app began life as "Claude Attention". Once the file protocol made it a
general-purpose attention hub — anything that writes a JSON file gets a chip —
the bundle was rebranded to plain **Attention** (`com.moxordo.attention`,
binary `attention`, `~/Applications/Attention.app`). The repo slug keeps the
original name for URL stability; the Claude Code hook remains the flagship
integration.
