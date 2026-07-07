import AppKit
import ApplicationServices
import QuartzCore

// Claude Attention — menu bar app that surfaces Claude Code sessions needing input.
//
// Data source: ~/.claude/attention/*.json, one file per session, written by
// ~/.claude/hooks/attention.sh (Notification/Stop events) and removed by the
// same script (UserPromptSubmit/SessionEnd events).
//
// Notification UX: a persistent corner knob shows the count of sessions that
// need attention. New events animate a chip (host-app icon + preview card)
// that absorbs into the knob. Hovering the knob fans all sessions out as
// radial chips; clicking a chip focuses the session's terminal window.
// No Notification Center involvement — macOS auto-denies non-notarized apps.

let home = NSHomeDirectory()
let attentionDir = home + "/.claude/attention"
let supportDir = home + "/.claude/attention-app"   // prefs.json + app.log
let logFile = supportDir + "/app.log"

func alog(_ s: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "\(ts) \(s)\n"
    if let h = FileHandle(forWritingAtPath: logFile) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        h.closeFile()
    } else {
        try? line.write(toFile: logFile, atomically: true, encoding: .utf8)
    }
}

struct SessionEntry: Codable {
    var session_id: String
    var state: String          // "needs_input" | "finished"
    var message: String
    var title: String
    var project: String
    var cwd: String?
    var terminal: String?      // bundle id of the app hosting the session, if known
    var preview: String?       // snippet of Claude's last reply in that session
    var ts: Double
}

func relTime(_ ts: Double) -> String {
    let d = max(0, Int(Date().timeIntervalSince1970 - ts))
    if d < 60 { return "\(d)s" }
    if d < 3600 { return "\(d / 60)m" }
    return "\(d / 3600)h \(d % 3600 / 60)m"
}

// Icon of the app hosting the session (Ghostty, Terminal, VS Code, Claude
// desktop, ...); headless sessions fall back to our own icon.
func hostIcon(_ e: SessionEntry) -> NSImage {
    if let bid = e.terminal, !bid.isEmpty,
       let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
        return NSWorkspace.shared.icon(forFile: url.path)
    }
    return NSApp.applicationIconImage ?? NSImage()
}

// MARK: - Hot view (click / alt-click / hover / optional drag)

final class HotView: NSView {
    var onClick: (() -> Void)?
    var onAltClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?
    // Borderless panels have no title bar to drag — hand-rolled: move the
    // window by the mouse delta, with a 3px threshold so clicks stay clicks.
    var draggable = false
    var onDragStart: (() -> Void)?
    var onDragMove: ((NSPoint) -> Void)?
    var onDragEnd: ((NSPoint) -> Void)?
    private var pressPoint: NSPoint?
    private var windowStart: NSPoint?
    private var dragging = false

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func mouseDown(with event: NSEvent) {
        pressPoint = NSEvent.mouseLocation
        windowStart = window?.frame.origin
        dragging = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard draggable, let s = pressPoint, let w0 = windowStart, let win = window else { return }
        let m = NSEvent.mouseLocation
        if !dragging && (abs(m.x - s.x) > 3 || abs(m.y - s.y) > 3) {
            dragging = true
            onDragStart?()
        }
        if dragging {
            let origin = NSPoint(x: w0.x + m.x - s.x, y: w0.y + m.y - s.y)
            win.setFrameOrigin(origin)
            onDragMove?(origin)
        }
    }
    override func mouseUp(with event: NSEvent) {
        if dragging {
            if let o = window?.frame.origin { onDragEnd?(o) }
        } else if event.modifierFlags.contains(.option) {
            onAltClick?()
        } else {
            onClick?()
        }
        pressPoint = nil; windowStart = nil; dragging = false
    }
}

// MARK: - Config (user-tunable via prefs.json, surfaced in the menu as Settings…)

struct Config {
    var arrivalHold: Double = 5.0     // seconds the arrival chip lingers before absorbing
    var absorbDur: Double = 0.35      // absorb-into-knob animation duration
    var fanOpenDur: Double = 0.28     // fan chip fly-out duration
    var fanStagger: Double = 0.03     // per-chip stagger when the fan opens
    var fanInnerRadius: Double = 62   // inner chip ring radius (px from knob center)
    var fanOuterRadius: Double = 108  // outer chip ring radius
    var knobLift: Double = 80         // how far the knob rises on hover (auto mode)
    var previewMaxLines: Int = 8      // lines of Claude's last reply in hover cards
    var soundEnabled: Bool = true     // Glass sound on needs-input arrivals
}

// MARK: - Corner knob with radial session fan and arrival animations

final class KnobPanel {
    static let shared = KnobPanel()
    let size: CGFloat = 34
    private let chipSize: CGFloat = 40
    // How far the knob rises off the corner while the fan is open (auto mode
    // only) — buys room for the fan; tunable via prefs (knob_lift).
    private var lift: CGFloat { CGFloat(config.knobLift) }
    private(set) var visibleNow = false
    var onFocus: ((SessionEntry) -> Void)?
    var onDismiss: ((SessionEntry) -> Void)?

    private var entries: [SessionEntry] = []
    private var panel: NSPanel?
    private var circle: HotView?
    private var countLabel: NSTextField?

    private var chips: [(panel: NSPanel, e: SessionEntry, home: NSRect)] = []
    private var trashChip: NSPanel?
    private var draggingChip: NSPanel?
    private var pendingRebuild = false
    private var radialOpen = false
    private var pinned = false
    private var watchTimer: Timer?
    private var outsideTicks = 0
    private var labelPanel: NSPanel?
    private var arrivals: [NSPanel] = []

    // User-pinned knob position (dragged); nil → auto bottom-right corner.
    private var customOrigin: NSPoint?
    private(set) var config = Config()
    private var prefsRaw: [String: Any] = [:]
    private var prefsMtime: Date?
    private let prefsPath = supportDir + "/prefs.json"

    private let claudeOrange = NSColor(calibratedRed: 0.85, green: 0.47, blue: 0.28, alpha: 1)

    private init() {
        loadPrefs()
        ensureSettingsFile()
    }

    // MARK: prefs

    private func loadPrefs() {
        if let data = FileManager.default.contents(atPath: prefsPath),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            prefsRaw = obj
        } else {
            prefsRaw = [:]
        }
        if let x = (prefsRaw["knob_x"] as? NSNumber)?.doubleValue,
           let y = (prefsRaw["knob_y"] as? NSNumber)?.doubleValue {
            customOrigin = NSPoint(x: x, y: y)
        } else {
            customOrigin = nil
        }
        var c = Config()
        func num(_ k: String) -> Double? { (prefsRaw[k] as? NSNumber)?.doubleValue }
        if let v = num("arrival_hold_seconds") { c.arrivalHold = v }
        if let v = num("absorb_seconds") { c.absorbDur = v }
        if let v = num("fan_open_seconds") { c.fanOpenDur = v }
        if let v = num("fan_stagger_seconds") { c.fanStagger = v }
        if let v = num("fan_inner_radius") { c.fanInnerRadius = v }
        if let v = num("fan_outer_radius") { c.fanOuterRadius = v }
        if let v = num("knob_lift") { c.knobLift = v }
        if let v = (prefsRaw["preview_max_lines"] as? NSNumber)?.intValue { c.previewMaxLines = v }
        if let v = prefsRaw["sound_enabled"] as? Bool { c.soundEnabled = v }
        config = c
        prefsMtime = (try? FileManager.default.attributesOfItem(atPath: prefsPath))?[.modificationDate] as? Date
    }

    // Re-read prefs.json when it changed on disk — settings edits apply live.
    func reloadPrefsIfChanged() {
        let m = (try? FileManager.default.attributesOfItem(atPath: prefsPath))?[.modificationDate] as? Date
        guard m != prefsMtime else { return }
        loadPrefs()
        position()
        alog("prefs reloaded (hold=\(config.arrivalHold)s sound=\(config.soundEnabled))")
    }

    private func writePrefs() {
        if let data = try? JSONSerialization.data(withJSONObject: prefsRaw,
                                                  options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: prefsPath))
        }
    }

    private func savePrefs() {   // knob position; preserves all other keys
        if let c = customOrigin {
            prefsRaw["knob_x"] = Double(c.x)
            prefsRaw["knob_y"] = Double(c.y)
        } else {
            prefsRaw.removeValue(forKey: "knob_x")
            prefsRaw.removeValue(forKey: "knob_y")
        }
        writePrefs()
    }

    // Make every tunable visible in the file so Settings… shows what exists.
    private func ensureSettingsFile() {
        // NSDecimalNumber(string:) keeps the JSON clean (0.35, not 0.34999…).
        let defaults: [String: Any] = [
            "arrival_hold_seconds": NSDecimalNumber(string: "\(config.arrivalHold)"),
            "absorb_seconds": NSDecimalNumber(string: "\(config.absorbDur)"),
            "fan_open_seconds": NSDecimalNumber(string: "\(config.fanOpenDur)"),
            "fan_stagger_seconds": NSDecimalNumber(string: "\(config.fanStagger)"),
            "fan_inner_radius": NSDecimalNumber(string: "\(config.fanInnerRadius)"),
            "fan_outer_radius": NSDecimalNumber(string: "\(config.fanOuterRadius)"),
            "knob_lift": NSDecimalNumber(string: "\(config.knobLift)"),
            "preview_max_lines": config.previewMaxLines,
            "sound_enabled": config.soundEnabled,
        ]
        var changed = false
        for (k, v) in defaults where prefsRaw[k] == nil {
            prefsRaw[k] = v
            changed = true
        }
        if changed { writePrefs() }
    }

    func openSettings() {
        ensureSettingsFile()
        NSWorkspace.shared.open(URL(fileURLWithPath: prefsPath))
    }

    func resetPosition() {
        customOrigin = nil
        savePrefs()
        position()
        alog("knob position reset to auto corner")
    }

    // MARK: panels

    // shadow: window shadows are recomputed every frame of a window-move
    // animation and are the main source of stutter — chips fly shadowless.
    private func makePanel(_ w: CGFloat, _ h: CGFloat, shadow: Bool = true) -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = shadow
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return p
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = makePanel(size, size)
        let v = HotView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        v.wantsLayer = true
        v.layer?.cornerRadius = size / 2
        // Center anchor so the pulse animation scales around the middle.
        v.layer?.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        v.layer?.position = CGPoint(x: size / 2, y: size / 2)
        v.onHover = { [weak self] inside in if inside { self?.openRadial() } }
        v.onClick = { [weak self] in self?.togglePin() }
        v.draggable = true
        v.onDragStart = { [weak self] in self?.closeRadial() }
        v.onDragEnd = { [weak self] o in self?.dragEnded(o) }

        let l = NSTextField(labelWithString: "")
        l.frame = NSRect(x: 0, y: (size - 16) / 2 - 1, width: size, height: 16)
        l.alignment = .center
        l.font = .systemFont(ofSize: 13, weight: .bold)
        l.textColor = .white
        v.addSubview(l)

        p.contentView = v
        panel = p
        circle = v
        countLabel = l
    }

    func update(_ newEntries: [SessionEntry]) {
        entries = newEntries
        let needs = entries.filter { $0.state == "needs_input" }.count
        let total = entries.count
        guard total > 0 else { closeRadial(); hide(); return }
        ensurePanel()
        guard let panel, let circle, let countLabel else { return }
        countLabel.stringValue = total > 99 ? "99+" : "\(total)"
        countLabel.font = .systemFont(ofSize: total > 9 ? 11 : 13, weight: .bold)
        circle.layer?.backgroundColor = (needs > 0 ? claudeOrange : NSColor.systemGray).cgColor
        circle.toolTip = "\(needs) need input · \(total - needs) finished — hover to fan out, click to pin, drag to move"
        position()
        if !visibleNow {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                panel.animator().alphaValue = 1
            }
            visibleNow = true
            alog("knob shown total=\(total) needs=\(needs)")
        }
        if radialOpen {
            // Never tear down panels mid-drag; resync after the drop instead.
            if draggingChip != nil { pendingRebuild = true }
            else { rebuildChips(stagger: false) }
        }
    }

    func hide() {
        guard visibleNow, let panel else { return }
        visibleNow = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            panel.animator().alphaValue = 0
        }, completionHandler: { panel.orderOut(nil) })
        alog("knob hidden")
    }

    // MARK: positioning

    private func screenVF() -> NSRect? {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.screens.first
        return screen?.visibleFrame
    }

    // Screen the fan should be laid out against: wherever the knob actually is.
    private func fanVF() -> NSRect? {
        panel?.screen?.visibleFrame ?? screenVF()
    }

    private func autoCorner(_ vf: NSRect) -> NSPoint {
        NSPoint(x: vf.maxX - size - 12, y: vf.minY + 12)
    }

    private func knobOrigin(raised: Bool) -> NSPoint {
        if let c = customOrigin,
           NSScreen.screens.contains(where: { $0.frame.intersects(
               NSRect(x: c.x, y: c.y, width: size, height: size)) }) {
            return c   // user-pinned position; never lifts
        }
        guard let vf = screenVF() else { return .zero }
        let corner = autoCorner(vf)
        return NSPoint(x: corner.x, y: corner.y + (raised ? lift : 0))
    }

    private func position() {
        panel?.setFrameOrigin(knobOrigin(raised: radialOpen))
    }

    private func dragEnded(_ origin: NSPoint) {
        if let vf = panel?.screen?.visibleFrame ?? screenVF() {
            let corner = autoCorner(vf)
            // Dropped near the default corner → back to automatic placement.
            if hypot(origin.x - corner.x, origin.y - corner.y) < 60 {
                customOrigin = nil
                savePrefs()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.2
                    self.panel?.animator().setFrameOrigin(corner)
                }
                alog("knob snapped back to auto corner")
                return
            }
        }
        customOrigin = origin
        savePrefs()
        alog("knob pinned at (\(Int(origin.x)), \(Int(origin.y)))")
    }

    // MARK: radial fan

    // Longest contiguous arc of the ring on which a chip fully fits on screen.
    // Corner placement yields the familiar half-circle; mid-screen placement
    // yields a full circle. Returns (startDeg, spanDeg).
    private func bestArc(center: NSPoint, r: CGFloat, vf: NSRect) -> (a0: CGFloat, span: CGFloat)? {
        let stepDeg: CGFloat = 5
        let n = Int(360 / stepDeg)
        var ok = [Bool](repeating: false, count: n)
        for k in 0..<n {
            let a = CGFloat(k) * stepDeg * .pi / 180
            let rect = NSRect(x: center.x + r * cos(a) - chipSize / 2 - 4,
                              y: center.y + r * sin(a) - chipSize / 2 - 4,
                              width: chipSize + 8, height: chipSize + 8)
            ok[k] = vf.contains(rect)
        }
        guard ok.contains(true) else { return nil }
        if !ok.contains(false) { return (0, 360) }
        var bestStart = 0, bestLen = 0, curStart = 0, curLen = 0
        for i in 0..<(2 * n) {
            if ok[i % n] {
                if curLen == 0 { curStart = i }
                curLen += 1
                if curLen > bestLen && curLen <= n { bestLen = curLen; bestStart = curStart }
            } else {
                curLen = 0
            }
        }
        return (CGFloat(bestStart) * stepDeg, CGFloat(bestLen - 1) * stepDeg)
    }

    private func chipTargets(_ n: Int) -> [NSRect] {
        guard let vf = fanVF() else { return [] }
        let o = knobOrigin(raised: customOrigin == nil)
        let c = NSPoint(x: o.x + size / 2, y: o.y + size / 2)
        var rects: [NSRect] = []
        var remaining = n
        for r in [CGFloat(config.fanInnerRadius), CGFloat(config.fanOuterRadius)] {
            guard remaining > 0, r > chipSize / 2, let arc = bestArc(center: c, r: r, vf: vf) else { continue }
            // Capacity from geometry: chips per ring = arc span ÷ the angular
            // width one chip occupies at this radius (plus a small gap) — so
            // tighter rings hold fewer chips instead of overlapping.
            let minSpacing = 2 * asin(min(1, (chipSize / 2 + 2) / r)) * 180 / .pi
            let capacity = arc.span >= 355 ? Int(360 / minSpacing) : Int(arc.span / minSpacing) + 1
            let count = min(remaining, max(capacity, 1))
            for j in 0..<count {
                let a: CGFloat
                if arc.span >= 355 {
                    a = (arc.a0 + arc.span * CGFloat(j) / CGFloat(count)) * .pi / 180
                } else {
                    let t = count <= 1 ? 0.5 : CGFloat(j) / CGFloat(count - 1)
                    a = (arc.a0 + arc.span * t) * .pi / 180
                }
                rects.append(NSRect(x: c.x + r * cos(a) - chipSize / 2,
                                    y: c.y + r * sin(a) - chipSize / 2,
                                    width: chipSize, height: chipSize))
            }
            remaining -= count
        }
        return rects
    }

    private func makeChipPanel(_ e: SessionEntry, interactive: Bool) -> NSPanel {
        let p = makePanel(chipSize, chipSize, shadow: false)
        let v = HotView(frame: NSRect(x: 0, y: 0, width: chipSize, height: chipSize))
        v.wantsLayer = true
        v.layer?.cornerRadius = chipSize / 2
        v.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        // Host-app icon inside; ring color carries the state.
        v.layer?.borderWidth = 2
        v.layer?.borderColor = (e.state == "needs_input" ? claudeOrange : NSColor.systemGray).cgColor
        if interactive {
            v.toolTip = "\(e.title) — \(e.message)\nclick: focus · ⌥-click: dismiss · drag to 🗑"
            v.onClick = { [weak self] in self?.onFocus?(e); self?.closeRadial() }
            v.onAltClick = { [weak self] in self?.hideChipLabel(); self?.onDismiss?(e) }
            v.onHover = { [weak self, weak p] inside in
                guard let p else { return }
                if inside { self?.showChipLabel(e, near: p.frame) } else { self?.hideChipLabel() }
            }
            v.draggable = true
            v.onDragStart = { [weak self, weak p] in
                self?.hideChipLabel()
                self?.draggingChip = p
            }
            v.onDragMove = { [weak self, weak p] _ in
                guard let self, let p else { return }
                self.setTrashHighlight(self.isOverTrash(p))
            }
            v.onDragEnd = { [weak self, weak p] _ in
                guard let self, let p else { return }
                self.chipDragEnded(p, e)
            }
        }
        let iconInset: CGFloat = 6
        let iv = NSImageView(frame: NSRect(x: iconInset, y: iconInset,
                                           width: chipSize - 2 * iconInset,
                                           height: chipSize - 2 * iconInset))
        iv.image = hostIcon(e)
        iv.imageScaling = .scaleProportionallyUpOrDown
        v.addSubview(iv)
        p.contentView = v
        return p
    }

    private func openRadial() {
        guard !radialOpen, !entries.isEmpty else { return }
        radialOpen = true
        // Lift off the corner to make room — only in auto mode; a user-pinned
        // knob stays where it was put and the arc adapts instead.
        if customOrigin == nil, let panel {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrameOrigin(self.knobOrigin(raised: true))
            }
        }
        rebuildChips(stagger: true)
        outsideTicks = 0
        watchTimer?.invalidate()
        watchTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            self?.watchMouse()
        }
        alog("radial open (\(chips.count) chips)")
    }

    private func closeRadial() {
        guard radialOpen else { return }
        radialOpen = false
        pinned = false
        circle?.layer?.borderWidth = 0
        watchTimer?.invalidate(); watchTimer = nil
        hideChipLabel()
        // Chips converge on the resting knob position while it descends.
        let restO = knobOrigin(raised: false)
        if let panel {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                panel.animator().setFrameOrigin(restO)
            }
        }
        let center = NSRect(x: restO.x + (size - chipSize) / 2,
                            y: restO.y + (size - chipSize) / 2,
                            width: chipSize, height: chipSize)
        var closing = chips.map { $0.panel }
        if let tp = trashChip { closing.append(tp) }
        chips = []
        trashChip = nil
        draggingChip = nil
        for p in closing {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                p.animator().setFrame(center, display: false)
                p.animator().alphaValue = 0
            }, completionHandler: { p.orderOut(nil) })
        }
    }

    private func rebuildChips(stagger: Bool) {
        chips.forEach { $0.panel.orderOut(nil) }
        chips = []
        trashChip?.orderOut(nil)
        trashChip = nil
        guard panel != nil else { return }
        let shown = Array(entries.prefix(15))
        let targets = chipTargets(shown.count + 1)   // last slot = trash chip
        let raisedO = knobOrigin(raised: customOrigin == nil)
        let center = NSRect(x: raisedO.x + (size - chipSize) / 2,
                            y: raisedO.y + (size - chipSize) / 2,
                            width: chipSize, height: chipSize)

        func flyOut(_ p: NSPanel, to target: NSRect, index: Int) {
            p.setFrame(center, display: false)
            p.alphaValue = stagger ? 0 : 1
            if !stagger { p.setFrame(target, display: true) }
            p.orderFrontRegardless()
            if stagger {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * config.fanStagger) { [weak self, weak p] in
                    guard let self, self.radialOpen, let p else { return }
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = self.config.fanOpenDur
                        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                        p.animator().setFrame(target, display: false)
                        p.animator().alphaValue = 1
                    }
                }
            }
        }

        let sessionCount = min(shown.count, max(0, targets.count - 1))
        for i in 0..<sessionCount {
            let e = shown[i]
            let p = makeChipPanel(e, interactive: true)
            chips.append((p, e, targets[i]))
            flyOut(p, to: targets[i], index: i)
        }
        if let trashTarget = targets.last {
            let tp = makeTrashPanel()
            trashChip = tp
            flyOut(tp, to: trashTarget, index: sessionCount)
        }
        if entries.count > 15 { alog("radial overflow: \(entries.count - 15) entries not shown as chips") }
    }

    // MARK: drag-to-trash

    private func makeTrashPanel() -> NSPanel {
        let p = makePanel(chipSize, chipSize, shadow: false)
        let v = HotView(frame: NSRect(x: 0, y: 0, width: chipSize, height: chipSize))
        v.wantsLayer = true
        v.layer?.cornerRadius = chipSize / 2
        v.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        v.layer?.borderWidth = 2
        v.layer?.borderColor = NSColor.systemGray.withAlphaComponent(0.6).cgColor
        v.toolTip = "Drag a chip here to dismiss it"
        let iv = NSImageView(frame: NSRect(x: 10, y: 10, width: chipSize - 20, height: chipSize - 20))
        iv.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Dismiss")
        iv.contentTintColor = .secondaryLabelColor
        iv.imageScaling = .scaleProportionallyUpOrDown
        v.addSubview(iv)
        p.contentView = v
        return p
    }

    private func setTrashHighlight(_ on: Bool) {
        guard let v = trashChip?.contentView as? HotView else { return }
        v.layer?.borderColor = on ? NSColor.systemRed.cgColor
                                  : NSColor.systemGray.withAlphaComponent(0.6).cgColor
        v.layer?.borderWidth = on ? 3 : 2
        v.layer?.backgroundColor = on ? NSColor.systemRed.withAlphaComponent(0.18).cgColor
                                      : NSColor.controlBackgroundColor.cgColor
    }

    private func isOverTrash(_ p: NSPanel) -> Bool {
        guard let t = trashChip?.frame else { return false }
        let f = p.frame
        return hypot(f.midX - t.midX, f.midY - t.midY) < chipSize + 4
    }

    private func chipDragEnded(_ p: NSPanel, _ e: SessionEntry) {
        draggingChip = nil
        let hit = isOverTrash(p)
        setTrashHighlight(false)
        if hit, let t = trashChip?.frame {
            // Sink into the trash, then remove the entry everywhere.
            let sink = NSRect(x: t.midX - 4, y: t.midY - 4, width: 8, height: 8)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                p.animator().setFrame(sink, display: false)
                p.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                p.orderOut(nil)
                self?.onDismiss?(e)
            })
            alog("chip dragged to trash: \(e.session_id) [\(e.title)]")
        } else {
            // Dropped elsewhere — spring back home.
            if let home = chips.first(where: { $0.panel === p })?.home {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.25
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    p.animator().setFrame(home, display: false)
                }
            }
            if pendingRebuild {
                pendingRebuild = false
                rebuildChips(stagger: false)
            }
        }
    }

    private func togglePin() {
        pinned.toggle()
        if pinned && !radialOpen { openRadial() }
        circle?.layer?.borderColor = NSColor.white.withAlphaComponent(0.9).cgColor
        circle?.layer?.borderWidth = pinned ? 2 : 0
    }

    private func watchMouse() {
        guard draggingChip == nil else { outsideTicks = 0; return }   // never close mid-drag
        let m = NSEvent.mouseLocation
        var frames = chips.map { $0.panel.frame }
        if let f = trashChip?.frame { frames.append(f) }
        if let f = panel?.frame { frames.append(f) }
        if customOrigin == nil, let vf = screenVF() {
            // Auto mode: the knob rises away from the cursor on open — count the
            // whole corner-to-raised column as inside so it doesn't yo-yo.
            let corner = autoCorner(vf)
            frames.append(NSRect(x: corner.x, y: corner.y, width: size, height: lift + size))
        }
        if let lp = labelPanel, lp.isVisible { frames.append(lp.frame) }
        let inside = frames.contains { NSMouseInRect(m, $0.insetBy(dx: -26, dy: -26), false) }
        if inside {
            outsideTicks = 0
        } else {
            outsideTicks += 1
            if outsideTicks >= 2 && !pinned { closeRadial() }
        }
    }

    // MARK: arrival animation (the "notification")

    // A new event shows a chip near the knob with its preview card for a
    // readable beat, then the chip absorbs into the knob, which pulses.
    func announceArrival(_ e: SessionEntry) {
        ensurePanel()
        guard !radialOpen else { pulseKnob(); return }   // fan already live-updates
        let ko = knobOrigin(raised: false)
        let kCenter = NSPoint(x: ko.x + size / 2, y: ko.y + size / 2)
        var start = NSPoint(x: kCenter.x - 84,
                            y: kCenter.y + 60 + CGFloat(arrivals.count) * 50)
        if let vf = fanVF() {
            start.x = max(vf.minX + chipSize, min(start.x, vf.maxX - chipSize))
            start.y = max(vf.minY + chipSize, min(start.y, vf.maxY - chipSize - 8))
        }
        let startRect = NSRect(x: start.x - chipSize / 2, y: start.y - chipSize / 2,
                               width: chipSize, height: chipSize)
        let p = makeChipPanel(e, interactive: false)
        p.setFrame(startRect, display: false)
        p.alphaValue = 0
        p.orderFrontRegardless()
        arrivals.append(p)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            p.animator().alphaValue = 1
        }
        // Clicking the arrival chip jumps straight to the session.
        (p.contentView as? HotView)?.onClick = { [weak self] in self?.onFocus?(e) }
        showChipLabel(e, near: startRect)
        let lbl = labelPanel
        if e.state == "needs_input" && config.soundEnabled { NSSound(named: "Glass")?.play() }

        DispatchQueue.main.asyncAfter(deadline: .now() + config.arrivalHold) { [weak self] in
            guard let self else { return }
            if self.labelPanel === lbl { self.hideChipLabel() }
            // Absorb into wherever the knob is NOW (it may have been dragged).
            let kf = self.panel?.frame ?? NSRect(origin: ko, size: NSSize(width: self.size, height: self.size))
            let target = NSRect(x: kf.midX - self.chipSize / 2, y: kf.midY - self.chipSize / 2,
                                width: self.chipSize, height: self.chipSize)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = self.config.absorbDur
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                p.animator().setFrame(target, display: false)
                p.animator().alphaValue = 0.1
            }, completionHandler: {
                p.orderOut(nil)
                self.arrivals.removeAll { $0 === p }
                self.pulseKnob()
            })
        }
        alog("arrival chip for \(e.session_id) [\(e.title)] (\(e.state)) hold=\(config.arrivalHold)s")
    }

    private func pulseKnob() {
        guard let layer = circle?.layer else { return }
        let a = CABasicAnimation(keyPath: "transform.scale")
        a.fromValue = 1.0
        a.toValue = 1.3
        a.duration = 0.14
        a.autoreverses = true
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(a, forKey: "pulse")
    }

    // MARK: chip detail card (hover / arrival preview)

    private func showChipLabel(_ e: SessionEntry, near chipFrame: NSRect) {
        hideChipLabel()
        let preview = (e.preview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let w: CGFloat = 340
        var h: CGFloat = 50
        var pv: NSTextField?
        if !preview.isEmpty {
            // What Claude last said in that session — the actual context you
            // need to decide whether it's worth switching to.
            let f = NSTextField(wrappingLabelWithString: preview)
            f.font = .systemFont(ofSize: 10)
            f.textColor = .secondaryLabelColor
            f.maximumNumberOfLines = config.previewMaxLines
            f.cell?.truncatesLastVisibleLine = true
            let maxH = CGFloat(config.previewMaxLines) * 14 + 6
            let fit = f.sizeThatFits(NSSize(width: w - 20, height: maxH + 20))
            let pvH = min(fit.height, maxH)
            f.frame = NSRect(x: 10, y: 8, width: w - 20, height: pvH)
            pv = f
            h = 54 + pvH + 8
        }
        let p = makePanel(w, h)
        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .active
        root.wantsLayer = true
        root.layer?.cornerRadius = 10
        root.layer?.masksToBounds = true

        let t = NSTextField(labelWithString: "\(e.title) · \(relTime(e.ts))")
        t.frame = NSRect(x: 10, y: h - 24, width: w - 20, height: 16)
        t.font = .systemFont(ofSize: 12, weight: .semibold)
        t.lineBreakMode = .byTruncatingTail
        root.addSubview(t)

        let msg = NSTextField(labelWithString: e.message)
        msg.frame = NSRect(x: 10, y: h - 42, width: w - 20, height: 15)
        msg.font = .systemFont(ofSize: 10, weight: .medium)
        msg.textColor = e.state == "needs_input" ? claudeOrange : .secondaryLabelColor
        msg.lineBreakMode = .byTruncatingTail
        root.addSubview(msg)

        if let pv { root.addSubview(pv) }

        p.contentView = root
        let vf = fanVF()
        let minX = (vf?.minX ?? 0) + 8
        let x = max(chipFrame.minX - w - 10, minX)
        var y = chipFrame.midY - h / 2
        if let vf { y = min(max(y, vf.minY + 8), vf.maxY - h - 8) }
        p.setFrameOrigin(NSPoint(x: x, y: y))
        p.orderFrontRegardless()
        labelPanel = p
    }

    private func hideChipLabel() {
        labelPanel?.orderOut(nil)
        labelPanel = nil
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    var entriesById: [String: SessionEntry] = [:]
    var announcedKeys: [String: String] = [:]   // session_id -> last announced key
    var firstReload = true                      // seed keys on launch, don't re-announce
    var dirSource: DispatchSourceFileSystemObject?
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        try? FileManager.default.createDirectory(atPath: attentionDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: supportDir, withIntermediateDirectories: true)

        // Keep the log small.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logFile),
           let size = attrs[.size] as? Int, size > 512 * 1024 {
            try? FileManager.default.removeItem(atPath: logFile)
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu

        KnobPanel.shared.onFocus = { [weak self] e in self?.focus(e) }
        KnobPanel.shared.onDismiss = { [weak self] e in self?.dismiss(e.session_id) }

        watchDir()
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.reload() }
        reload()
        alog("launched, watching \(attentionDir)")
    }

    // MARK: - Directory watching

    func watchDir() {
        let fd = open(attentionDir, O_EVTONLY)
        guard fd >= 0 else { alog("failed to open dir for watching"); return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .link, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in self?.reload() }
        src.setCancelHandler { close(fd) }
        src.resume()
        dirSource = src
    }

    // MARK: - State

    func reload() {
        KnobPanel.shared.reloadPrefsIfChanged()
        let fm = FileManager.default
        let now = Date().timeIntervalSince1970
        var entries: [SessionEntry] = []
        for f in (try? fm.contentsOfDirectory(atPath: attentionDir)) ?? [] where f.hasSuffix(".json") {
            let p = attentionDir + "/" + f
            guard let data = fm.contents(atPath: p),
                  let e = try? JSONDecoder().decode(SessionEntry.self, from: data) else { continue }
            if now - e.ts > 86_400 {           // prune entries older than 24h (crashed sessions)
                try? fm.removeItem(atPath: p)
                continue
            }
            entries.append(e)
        }
        entries.sort { a, b in
            if a.state != b.state { return a.state == "needs_input" }
            return a.ts > b.ts
        }
        entriesById = Dictionary(entries.map { ($0.session_id, $0) }, uniquingKeysWith: { a, _ in a })

        // Knob first: arrival animations target its current position.
        KnobPanel.shared.update(entries)

        for sid in announcedKeys.keys where entriesById[sid] == nil {
            announcedKeys.removeValue(forKey: sid)
        }
        for e in entries {
            let key = "\(e.state)|\(Int(e.ts))|\(e.message)"
            let headless = (e.terminal ?? "").isEmpty
            // Announce every needs-input; announce turn-finished only for
            // headless (background) sessions — interactive finishes would fire
            // after every single reply.
            let shouldAnnounce = e.state == "needs_input" || (e.state == "finished" && headless)
            if shouldAnnounce && announcedKeys[e.session_id] != key {
                announcedKeys[e.session_id] = key
                // Entries that predate this app launch aren't news — count them
                // in the knob but don't replay their arrival animations.
                if !firstReload { KnobPanel.shared.announceArrival(e) }
            }
        }
        firstReload = false

        updateStatus(entries)
        rebuildMenu(entries)
    }

    // MARK: - Menu bar item

    func updateStatus(_ entries: [SessionEntry]) {
        guard let button = statusItem.button else { return }
        let needs = entries.filter { $0.state == "needs_input" }.count
        let done = entries.count - needs
        func symbol(_ name: String, _ desc: String) -> NSImage? {
            let img = NSImage(systemSymbolName: name, accessibilityDescription: desc)
            img?.isTemplate = true
            return img
        }
        if needs > 0 {
            button.image = symbol("bell.badge.fill", "Claude needs input")
            button.title = " \(needs)"
        } else if done > 0 {
            button.image = symbol("checkmark.circle", "Sessions finished")
            button.title = " \(done)"
        } else {
            button.image = symbol("sparkle", "Claude Attention")
            button.title = ""
        }
        button.imagePosition = .imageLeading
    }

    func rebuildMenu(_ entries: [SessionEntry]) {
        menu.removeAllItems()
        let needs = entries.filter { $0.state == "needs_input" }
        let done = entries.filter { $0.state == "finished" }

        if entries.isEmpty {
            menu.addItem(withTitle: "No sessions need attention", action: nil, keyEquivalent: "")
        }
        if !needs.isEmpty {
            menu.addItem(header("Needs input"))
            needs.forEach { addSessionItems($0, emoji: "🔔") }
        }
        if !done.isEmpty {
            if !needs.isEmpty { menu.addItem(.separator()) }
            menu.addItem(header("Finished"))
            done.forEach { addSessionItems($0, emoji: "✅") }
        }
        menu.addItem(.separator())
        let dismissAll = NSMenuItem(title: "Dismiss All", action: #selector(dismissAllAction), keyEquivalent: "")
        dismissAll.target = self
        menu.addItem(dismissAll)
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettingsAction), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let resetPos = NSMenuItem(title: "Reset Knob Position", action: #selector(resetKnobAction), keyEquivalent: "")
        resetPos.keyEquivalentModifierMask = [.option]
        resetPos.isAlternate = true
        resetPos.target = self
        menu.addItem(resetPos)
        menu.addItem(NSMenuItem(title: "Quit Claude Attention",
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    func header(_ t: String) -> NSMenuItem {
        let h = NSMenuItem(title: t, action: nil, keyEquivalent: "")
        h.isEnabled = false
        return h
    }

    func addSessionItems(_ e: SessionEntry, emoji: String) {
        var msg = e.message
        if msg.count > 70 { msg = String(msg.prefix(67)) + "…" }
        let it = NSMenuItem(title: "\(emoji) \(e.title) — \(msg)  (\(relTime(e.ts)))",
                            action: #selector(focusAction(_:)), keyEquivalent: "")
        it.target = self
        it.representedObject = e.session_id
        it.toolTip = "project: \(e.project)\n\(e.cwd ?? "")\nclick: focus session · ⌥-click: dismiss"
        menu.addItem(it)

        let alt = NSMenuItem(title: "🗑 Dismiss “\(e.title)”",
                             action: #selector(dismissAction(_:)), keyEquivalent: "")
        alt.keyEquivalentModifierMask = [.option]
        alt.isAlternate = true
        alt.target = self
        alt.representedObject = e.session_id
        menu.addItem(alt)
    }

    func menuWillOpen(_ menu: NSMenu) { reload() }

    // MARK: - Actions

    @objc func focusAction(_ sender: NSMenuItem) {
        guard let sid = sender.representedObject as? String, let e = entriesById[sid] else { return }
        focus(e)
    }

    @objc func dismissAction(_ sender: NSMenuItem) {
        guard let sid = sender.representedObject as? String else { return }
        dismiss(sid)
    }

    @objc func dismissAllAction() {
        for sid in entriesById.keys { try? FileManager.default.removeItem(atPath: attentionDir + "/\(sid).json") }
        reload()
    }

    @objc func openSettingsAction() { KnobPanel.shared.openSettings() }

    @objc func resetKnobAction() { KnobPanel.shared.resetPosition() }

    func focus(_ e: SessionEntry) {
        if let bid = e.terminal, !bid.isEmpty {
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                running.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                // After activation settles, raise the specific window whose title
                // matches this session (needs a one-time Accessibility grant).
                let pid = running.processIdentifier
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.raiseMatchingWindow(pid: pid, entry: e)
                }
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        }
        // A finished session is acknowledged by looking at it; needs-input stays
        // listed until the hook clears it (i.e. you actually answered).
        if e.state == "finished" { dismiss(e.session_id) }
    }

    // Raise the app window whose title mentions this session's project, cwd
    // basename, or ai-title. Works when the session owns the window or its
    // active tab (AX can't enumerate background tabs). Falls back silently to
    // plain app activation when Accessibility isn't granted.
    func raiseMatchingWindow(pid: pid_t, entry: SessionEntry) {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        guard AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary) else {
            alog("AX not granted — app-level focus only")
            return
        }
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        var needles = [entry.title.lowercased()]
        if let cwd = entry.cwd, !cwd.isEmpty {
            needles.append((cwd as NSString).lastPathComponent.lowercased())
        }
        needles.append(entry.project.lowercased())
        needles = needles.filter { !$0.isEmpty }
        for w in windows {
            var t: CFTypeRef?
            guard AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t) == .success,
                  let title = (t as? String)?.lowercased(), !title.isEmpty else { continue }
            if needles.contains(where: { title.contains($0) }) {
                AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(w, kAXRaiseAction as CFString)
                alog("AX raised window '\(title)' for \(entry.session_id)")
                return
            }
        }
        alog("AX: no window title matched \(needles) — app-level focus only")
    }

    func dismiss(_ sid: String) {
        try? FileManager.default.removeItem(atPath: attentionDir + "/\(sid).json")
        reload()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
