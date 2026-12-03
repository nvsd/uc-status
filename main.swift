// UC Status: a menu bar app that shows whether Universal Control is connected
// and offers one-click fixes when it is not.
// Build: ./build.sh   (produces UCStatus.app)

import AppKit

// MARK: - Shell helpers

@discardableResult
func sh(_ cmd: String) -> (out: String, code: Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-f", "-c", cmd]   // -f: skip user rc files
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return ("", -1) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), p.terminationStatus)
}

func runAsAdmin(_ cmd: String) {
    let escaped = cmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    var err: NSDictionary?
    NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?.executeAndReturnError(&err)
}

let ucPath = "/System/Library/CoreServices/UniversalControl.app/Contents/MacOS/UniversalControl"
let tailscaleCLI = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

// MARK: - Status model

enum Level { case ok, bad, warn }

struct Row {
    let label: String
    let value: String
    let level: Level
}

struct Peer {
    var model: String?
    var available = false
    var valid = false
    var lastError: String?
    var lastErrorTime: String?
}

struct Snapshot {
    var ucPID: String?
    var sharingd = false
    var rapportd = false
    var awdlUp = false
    var wifiOn = false
    var btOn = false
    var handoff = false
    var airdrop = "?"
    var tailscale: Bool?          // nil = not installed
    var peer = Peer()
    var updated = Date()

    var connected: Bool { ucPID != nil && peer.valid }
}

func pid(for path: String) -> String? {
    let r = sh("pgrep -f '^\(path)' | head -1")
    return r.out.isEmpty ? nil : r.out
}

func wifiDevice() -> String {
    let r = sh("networksetup -listallhardwareports | awk '/Wi-Fi/{getline; print $2; exit}'")
    return r.out.isEmpty ? "en0" : r.out
}

// Peer state is logged mostly when UniversalControl starts, so read from its start
// time (capped at 2h) rather than a short fixed window.
func logStart(for pid: String?) -> String {
    let fmtOut = DateFormatter()
    fmtOut.locale = Locale(identifier: "en_US_POSIX")
    fmtOut.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let cap = Date().addingTimeInterval(-2 * 3600)
    guard let pid else { return fmtOut.string(from: Date().addingTimeInterval(-600)) }
    let raw = sh("LC_ALL=C ps -o lstart= -p \(pid)").out
        .split(whereSeparator: { $0 == " " }).joined(separator: " ")
    let fmtIn = DateFormatter()
    fmtIn.locale = Locale(identifier: "en_US_POSIX")
    fmtIn.dateFormat = "EEE MMM d HH:mm:ss yyyy"
    let started = fmtIn.date(from: raw) ?? Date().addingTimeInterval(-600)
    return fmtOut.string(from: max(started.addingTimeInterval(-5), cap))
}

func readPeer(ucPID: String?) -> Peer {
    var peer = Peer()
    let logs = sh("/usr/bin/log show --start '\(logStart(for: ucPID))' --style compact --predicate 'process == \"UniversalControl\" AND subsystem == \"com.apple.universalcontrol\"'").out
    for line in logs.split(separator: "\n") {
        let s = String(line)
        if s.contains("Device Lost"), s.contains("MeDeviceIsMe") {
            peer.available = false
            peer.valid = false
        }
        if let r = s.range(of: "Device Found"), s.contains("MeDeviceIsMe"),
           let md = s[r.upperBound...].range(of: "Md ") {
            let rest = s[md.upperBound...]
            // "Md Mac17,8, SV 715" → "Mac17,8"
            var m = String(rest.prefix { $0 != " " })
            if m.hasSuffix(",") { m.removeLast() }
            peer.model = m
            peer.available = true
        }
        if s.contains(": Device Available") { peer.available = true }
        if let r = s.range(of: "available=") {
            let tail = s[r.lowerBound...]
            peer.available = tail.contains("available=true")
            peer.valid = tail.contains("valid=true")
        }
        // Error lines in compact style have " E  " after the timestamp.
        if s.contains(" E  "), (s.contains("Failed") || s.contains("Failure")) {
            // e.g. "...: Initial Sync Failed: RPErrorDomain (-6727) <private>"
            let msg = s.components(separatedBy: "] ").last ?? s
            let short = msg.replacingOccurrences(of: " <private>", with: "")
                .components(separatedBy: ": ").dropFirst().joined(separator: ": ")
            peer.lastError = short.isEmpty ? msg : short
            peer.lastErrorTime = String(s.dropFirst(11).prefix(8))   // HH:mm:ss
        }
    }
    return peer
}

func takeSnapshot(includeLogs: Bool, previousPeer: Peer?) -> Snapshot {
    var s = Snapshot()
    s.ucPID = pid(for: ucPath)
    s.sharingd = pid(for: "/usr/libexec/sharingd") != nil
    s.rapportd = pid(for: "/usr/libexec/rapportd") != nil

    let awdl = sh("ifconfig awdl0 | head -1").out
    if let open = awdl.firstIndex(of: "<"), let close = awdl.firstIndex(of: ">") {
        let flags = awdl[awdl.index(after: open)..<close].split(separator: ",")
        s.awdlUp = flags.contains("UP") && flags.contains("RUNNING")
    }

    s.wifiOn = sh("networksetup -getairportpower \(wifiDevice())").out.hasSuffix("On")
    s.btOn = sh("system_profiler SPBluetoothDataType | grep -m1 'State:'").out.hasSuffix("On")
    s.handoff = sh("defaults -currentHost read com.apple.coreservices.useractivityd ActivityAdvertisingAllowed").out != "0"
    let ad = sh("defaults read com.apple.sharingd DiscoverableMode").out
    s.airdrop = ad.isEmpty ? "Contacts Only" : ad

    let nc = sh("scutil --nc list | grep -i tailscale").out
    if !nc.isEmpty { s.tailscale = nc.contains("(Connected)") }

    s.peer = includeLogs ? readPeer(ucPID: s.ucPID) : (previousPeer ?? Peer())
    return s
}

// MARK: - Diagnosis

enum Fix { case restartUC, restartContinuity, resetAWDL, disconnectTailscale }

/// Why Universal Control isn't connected, and the mildest fix likely to help.
/// Checked in order, so the first thing that's wrong is the one reported.
func diagnose(_ s: Snapshot) -> (reason: String, fix: Fix?) {
    if !s.wifiOn { return ("Wi-Fi Off", nil) }
    if !s.btOn { return ("Bluetooth Off", nil) }
    if !s.handoff { return ("Handoff Off", nil) }
    if s.ucPID == nil { return ("Universal Control Not Running", .restartUC) }
    if !(s.sharingd && s.rapportd) { return ("Continuity Services Stopped", .restartContinuity) }
    if !s.awdlUp { return ("Wireless Link Down", .resetAWDL) }
    if s.tailscale == true { return ("Tailscale Connected", .disconnectTailscale) }
    if s.peer.available || s.peer.model != nil { return ("Link Failing", .restartUC) }
    return ("Other Mac Not Found", nil)
}

/// The rows of the Diagnostics submenu, always in the same order.
func checks(_ s: Snapshot) -> [Row] {
    let services = s.sharingd && s.rapportd
    var rows = [
        Row(label: "Universal Control", value: s.ucPID != nil ? "Running" : "Not Running", level: s.ucPID != nil ? .ok : .bad),
        Row(label: "Continuity Services", value: services ? "Running" : "Stopped", level: services ? .ok : .bad),
        Row(label: "Wireless Link (AWDL)", value: s.awdlUp ? "Up" : "Down", level: s.awdlUp ? .ok : .bad),
        Row(label: "Wi-Fi", value: s.wifiOn ? "On" : "Off", level: s.wifiOn ? .ok : .bad),
        Row(label: "Bluetooth", value: s.btOn ? "On" : "Off", level: s.btOn ? .ok : .bad),
        Row(label: "Handoff", value: s.handoff ? "On" : "Off", level: s.handoff ? .ok : .bad),
        Row(label: "AirDrop", value: s.airdrop, level: s.airdrop == "Off" ? .warn : .ok),
    ]
    if let ts = s.tailscale {
        rows.append(Row(label: "Tailscale", value: ts ? "Connected" : "Off", level: ts ? .warn : .ok))
    }
    return rows
}

func describe(_ s: Snapshot) -> String {
    """
    connected=\(s.connected) uc=\(s.ucPID ?? "nil") sharingd=\(s.sharingd) rapportd=\(s.rapportd)
    awdl=\(s.awdlUp) wifi=\(s.wifiOn) bt=\(s.btOn) handoff=\(s.handoff) airdrop=\(s.airdrop) tailscale=\(String(describing: s.tailscale))
    peer: model=\(s.peer.model ?? "nil") available=\(s.peer.available) valid=\(s.peer.valid)
    lastError: \(s.peer.lastErrorTime ?? "") \(s.peer.lastError ?? "nil")
    """
}

func shortTime(_ date: Date) -> String {
    DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
}

/// "07:55:48" from the log → "7:55 AM" in the user's own time format.
func shortTime(logTime: String) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm:ss"
    guard let d = f.date(from: logTime) else { return logTime }
    return shortTime(d)
}

// MARK: - Menu row views
// Rows that only show information use custom views, so they don't highlight on
// hover the way actions do. Everything clickable is a standard menu item.

let rowInset: CGFloat = 16

extension Level {
    var symbolName: String {
        switch self {
        case .ok: return "checkmark.circle.fill"
        case .bad: return "xmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        }
    }
    var color: NSColor {
        switch self {
        case .ok: return .systemGreen
        case .bad: return .systemRed
        case .warn: return .systemOrange
        }
    }
}

func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    return l
}

func symbol(_ name: String, size: CGFloat, color: NSColor) -> NSImageView {
    let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: .medium))
    let v = NSImageView(image: img ?? NSImage())
    v.contentTintColor = color
    v.setContentHuggingPriority(.required, for: .horizontal)
    return v
}

/// Wraps content in a menu-item-sized view with the same side insets as standard items.
func rowItem(_ content: NSView, height: CGFloat, spoken: String) -> NSMenuItem {
    let width = max(300, content.fittingSize.width + 2 * rowInset)
    let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
    container.autoresizingMask = [.width]
    content.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(content)
    NSLayoutConstraint.activate([
        content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: rowInset),
        content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -rowInset),
        content.centerYAnchor.constraint(equalTo: container.centerYAnchor),
    ])
    container.setAccessibilityElement(true)
    container.setAccessibilityRole(.staticText)
    container.setAccessibilityLabel(spoken)
    let mi = NSMenuItem()
    mi.view = container
    mi.isEnabled = false
    return mi
}

/// Title plus one status line. `level` picks the status symbol; nil shows a spinner.
func headerItem(status: String, level: Level?) -> NSMenuItem {
    let lead: NSView
    if let level {
        lead = symbol(level.symbolName, size: 12, color: level.color)
    } else {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.sizeToFit()
        spinner.startAnimation(nil)
        lead = spinner
    }
    let line = NSStackView(views: [lead, label(status, size: 12, color: .secondaryLabelColor)])
    line.spacing = 5
    let stack = NSStackView(views: [label("Universal Control", weight: .semibold), line])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 3
    return rowItem(stack, height: 48, spoken: "Universal Control: \(status)")
}

final class CircleIcon: NSView {
    private let fill: NSColor

    init(symbolName: String, fill: NSColor, tint: NSColor) {
        self.fill = fill
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        wantsLayer = true
        let icon = symbol(symbolName, size: 13, color: tint)
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 28),
            heightAnchor.constraint(equalToConstant: 28),
            icon.centerXAnchor.constraint(equalTo: centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // Set colors here so they follow light and dark appearance.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.cornerRadius = 14
        layer?.backgroundColor = fill.cgColor
    }
}

func deviceItem(_ s: Snapshot?, working: Bool) -> NSMenuItem {
    let linked = s?.connected == true && !working
    let model = s?.peer.model ?? "Mac"
    let detail: String
    if working {
        detail = "\(model) · Waiting to Reconnect"
    } else if linked {
        detail = "\(model) · Linked"
    } else if let s, s.peer.available || s.peer.model != nil {
        detail = "\(model) · Nearby, Not Linked"
    } else {
        detail = s == nil ? "Checking…" : "Not Found Nearby"
    }
    let icon = CircleIcon(symbolName: "laptopcomputer",
                          fill: linked ? .controlAccentColor : .quaternaryLabelColor,
                          tint: linked ? .white : .labelColor)
    let text = NSStackView(views: [label("Other Mac"), label(detail, size: 11, color: .secondaryLabelColor)])
    text.orientation = .vertical
    text.alignment = .leading
    text.spacing = 1
    let stack = NSStackView(views: [icon, text])
    stack.spacing = 9
    return rowItem(stack, height: 38, spoken: "Other Mac: \(detail)")
}

func checkItem(_ r: Row) -> NSMenuItem {
    let name = label(r.label, weight: r.level == .bad ? .semibold : .regular)
    name.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let value = label(r.value, color: .secondaryLabelColor)
    value.setContentHuggingPriority(.required, for: .horizontal)
    value.setContentCompressionResistancePriority(.required, for: .horizontal)
    let stack = NSStackView(views: [symbol(r.level.symbolName, size: 13, color: r.level.color), name, value])
    stack.spacing = 8
    stack.distribution = .fill   // the name stretches, so the value sits at the right edge
    return rowItem(stack, height: 24, spoken: "\(r.label): \(r.value)")
}

func textItem(_ text: String) -> NSMenuItem {
    rowItem(label(text, size: 12, color: .secondaryLabelColor), height: 22, spoken: text)
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()
    let queue = DispatchQueue(label: "ucstatus.refresh")
    var snap: Snapshot?
    var busy = false
    var forceQueued = false
    var working: String?          // shown while a fix runs, until the check after it finishes
    var fixDone = true
    var menuOpen = false
    var shownKey: String?
    var lastLogRead = Date.distantPast
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        menu.minimumWidth = 300
        item.menu = menu
        render()
        refresh(force: true)
        timer = Timer(timeInterval: 20, repeats: true) { [weak self] _ in self?.refresh(force: false) }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        refresh(force: false)
    }

    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    // Logs are the slow part (~1–3s), so read them at most every 60s unless forced.
    func refresh(force: Bool) {
        if busy {
            forceQueued = forceQueued || force
            return
        }
        busy = true
        let readLogs = force || Date().timeIntervalSince(lastLogRead) > 60
        let prevPeer = snap?.peer
        queue.async {
            let s = takeSnapshot(includeLogs: readLogs, previousPeer: prevPeer)
            DispatchQueue.main.async {
                if readLogs { self.lastLogRead = Date() }
                self.snap = s
                self.busy = false
                if self.forceQueued {
                    self.forceQueued = false
                    self.refresh(force: true)
                } else if readLogs && self.fixDone {
                    self.working = nil
                }
                self.render()
            }
        }
    }

    func render() {
        updateIcon()
        // Rebuilding closes an open submenu, so leave an open menu alone unless something changed.
        let key = (snap.map(describe) ?? "") + "|" + (working ?? "")
        if menuOpen && key == shownKey { return }
        shownKey = key
        rebuildMenu()
    }

    // A template image, so the system colors it for light and dark menu bars.
    // The state is in the shape, not in a color.
    func updateIcon() {
        let name: String
        let state: String
        if let working {
            name = "cursorarrow.motionlines"; state = working
        } else if let s = snap {
            name = s.connected ? "cursorarrow.rays" : "cursorarrow.slash"
            state = s.connected ? "Connected" : "Not Connected"
        } else {
            name = "cursorarrow.motionlines"; state = "Checking…"
        }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Universal Control: \(state)")
        img?.isTemplate = true
        item.button?.image = img
        item.button?.toolTip = "Universal Control: \(state)"
    }

    // MARK: Menu

    func action(_ title: String, _ sel: Selector, key: String = "", badge: String? = nil, enabled: Bool = true) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        mi.target = self
        mi.isEnabled = enabled
        if let badge { mi.badge = NSMenuItemBadge(string: badge) }
        return mi
    }

    func rebuildMenu() {
        menu.removeAllItems()
        let s = snap
        let isWorking = working != nil
        let diagnosis = s.flatMap { $0.connected ? nil : diagnose($0) }

        if let working {
            menu.addItem(headerItem(status: working, level: nil))
        } else if let s {
            if s.connected {
                menu.addItem(headerItem(status: "Connected", level: .ok))
            } else {
                menu.addItem(headerItem(status: "Not Connected · \(diagnosis?.reason ?? "")", level: .warn))
            }
        } else {
            menu.addItem(headerItem(status: "Checking…", level: nil))
        }
        menu.addItem(.separator())
        menu.addItem(deviceItem(s, working: isWorking))
        menu.addItem(.separator())

        // Mildest fix first. The one that matches the problem gets a "Suggested" badge;
        // the items never move, so they are always where you expect them.
        let fix = isWorking ? nil : diagnosis?.fix
        func suggested(_ f: Fix) -> String? { fix == f ? "Suggested" : nil }
        menu.addItem(.sectionHeader(title: "Fix Connection"))
        menu.addItem(action("Restart Universal Control", #selector(restartUC), key: "r",
                            badge: suggested(.restartUC), enabled: !isWorking))
        menu.addItem(action("Restart Continuity Services", #selector(restartContinuity),
                            badge: suggested(.restartContinuity), enabled: !isWorking))
        menu.addItem(action("Reset Wireless Link…", #selector(resetAWDL),
                            badge: suggested(.resetAWDL), enabled: !isWorking))
        if let ts = s?.tailscale {
            menu.addItem(action(ts ? "Disconnect Tailscale" : "Connect Tailscale", #selector(toggleTailscale),
                                badge: ts ? suggested(.disconnectTailscale) : nil, enabled: !isWorking))
        }
        menu.addItem(.separator())

        let diagnostics = NSMenuItem(title: "Diagnostics", action: nil, keyEquivalent: "")
        diagnostics.submenu = diagnosticsMenu(s)
        if let s {
            let issues = checks(s).filter { $0.level == .bad }.count
            if issues > 0 { diagnostics.badge = NSMenuItemBadge(string: issues == 1 ? "1 Issue" : "\(issues) Issues") }
        }
        menu.addItem(diagnostics)
        menu.addItem(action("Universal Control Settings…", #selector(openDisplaysPane)))
        menu.addItem(.separator())
        menu.addItem(action("Quit UC Status", #selector(quit), key: "q"))
    }

    func diagnosticsMenu(_ s: Snapshot?) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        m.minimumWidth = 280
        guard let s else {
            m.addItem(textItem("Checking…"))
            return m
        }
        checks(s).forEach { m.addItem(checkItem($0)) }
        m.addItem(.separator())
        if !s.connected, let error = s.peer.lastError {
            let when = s.peer.lastErrorTime.map { " · " + shortTime(logTime: $0) } ?? ""
            m.addItem(.sectionHeader(title: "Last Error" + when))
            m.addItem(textItem(error))
            m.addItem(action("Copy Error Details", #selector(copyErrorDetails)))
        }
        m.addItem(action("Watch Live Errors", #selector(watchLog)))
        m.addItem(.separator())
        m.addItem(action("Check Again", #selector(checkAgain), badge: "Checked " + shortTime(s.updated)))
        return m
    }

    // MARK: Actions

    /// Runs a fix off the main thread, gives things a moment to settle, then checks again.
    /// The menu shows `label` with a spinner until that check has finished.
    func run(_ label: String, settle seconds: Double, _ work: @escaping () -> Void) {
        guard working == nil else { return }
        working = label
        fixDone = false
        render()
        queue.async {
            work()
            Thread.sleep(forTimeInterval: seconds)
            DispatchQueue.main.async {
                self.fixDone = true
                self.refresh(force: true)
            }
        }
    }

    // UniversalControl ignores SIGTERM, so SIGKILL; launchd relaunches it.
    @objc func restartUC() {
        run("Restarting Universal Control…", settle: 3) { sh("pkill -KILL -f '^\(ucPath)'") }
    }

    @objc func restartContinuity() {
        run("Restarting Continuity Services…", settle: 4) {
            sh("pkill -KILL -f '^\(ucPath)'; pkill -f '^/usr/libexec/sharingd'; pkill -f '^/usr/libexec/rapportd'")
        }
    }

    @objc func resetAWDL() {
        run("Resetting Wireless Link…", settle: 3) {
            runAsAdmin("ifconfig awdl0 down; sleep 1; ifconfig awdl0 up; pkill -KILL -f '^\(ucPath)'")
        }
    }

    @objc func toggleTailscale() {
        let up = snap?.tailscale == true
        run(up ? "Disconnecting Tailscale…" : "Connecting Tailscale…", settle: 3) {
            if FileManager.default.isExecutableFile(atPath: tailscaleCLI) {
                sh("'\(tailscaleCLI)' \(up ? "down" : "up")")
            } else {
                sh("scutil --nc \(up ? "stop" : "start") Tailscale")
            }
        }
    }

    @objc func checkAgain() {
        run("Checking…", settle: 0) {}
    }

    @objc func copyErrorDetails() {
        guard let s = snap else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("UC Status\n" + describe(s), forType: .string)
    }

    @objc func watchLog() {
        let path = NSTemporaryDirectory() + "uc-live-errors.command"
        let script = """
        #!/bin/zsh
        echo "Universal Control errors (Ctrl-C to stop)"
        /usr/bin/log stream --style compact --predicate 'process == "UniversalControl" AND messageType == error'
        """
        try? script.write(toFile: path, atomically: true, encoding: .utf8)
        sh("chmod +x '\(path)'; open -a Terminal '\(path)'")
    }

    // Universal Control's options live in the Displays pane of System Settings.
    @objc func openDisplaysPane() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc func quit() { NSApp.terminate(nil) }
}

// `UCStatus --dump` prints one check as text and exits, for debugging without the menu.
if CommandLine.arguments.contains("--dump") {
    let s = takeSnapshot(includeLogs: true, previousPeer: nil)
    print(describe(s))
    if s.connected {
        print("status: Connected")
    } else {
        let d = diagnose(s)
        print("status: Not Connected · \(d.reason) (suggested fix: \(d.fix.map { "\($0)" } ?? "none"))")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
