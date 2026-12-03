// UC Status — minimalist menu bar monitor for Universal Control.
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

enum Level { case ok, bad, warn, neutral }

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

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let queue = DispatchQueue(label: "ucstatus.refresh")
    var snap: Snapshot?
    var busy = false
    var lastLogRead = Date.distantPast
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        setIcon(ok: nil)
        rebuildMenu()
        refresh(force: true)
        timer = Timer(timeInterval: 20, repeats: true) { [weak self] _ in self?.refresh(force: false) }
        RunLoop.main.add(timer!, forMode: .common)
    }

    func menuWillOpen(_ menu: NSMenu) { refresh(force: false) }

    // Logs are the slow part (~1–3s), so read them at most every 60s unless forced.
    func refresh(force: Bool) {
        guard !busy else { return }
        busy = true
        let readLogs = force || Date().timeIntervalSince(lastLogRead) > 60
        let prevPeer = snap?.peer
        queue.async {
            let s = takeSnapshot(includeLogs: readLogs, previousPeer: prevPeer)
            DispatchQueue.main.async {
                if readLogs { self.lastLogRead = Date() }
                self.snap = s
                self.busy = false
                self.setIcon(ok: s.connected)
                self.rebuildMenu()
            }
        }
    }

    func setIcon(ok: Bool?) {
        let name = (ok == false) ? "cursorarrow.slash" : "cursorarrow.rays"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Universal Control")
        img?.isTemplate = true
        item.button?.image = img
        item.button?.toolTip = ok == true ? "Universal Control: connected" : "Universal Control: not connected"
    }

    // MARK: Menu

    func rowItem(_ r: Row) -> NSMenuItem {
        let color: NSColor = {
            switch r.level {
            case .ok: return .systemGreen
            case .bad: return .systemRed
            case .warn: return .systemOrange
            case .neutral: return .tertiaryLabelColor
            }
        }()
        let para = NSMutableParagraphStyle()
        para.tabStops = [NSTextTab(textAlignment: .right, location: 230)]
        let font = NSFont.menuFont(ofSize: 0)
        let t = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 9), .baselineOffset: 1])
        t.append(NSAttributedString(string: r.label, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        t.append(NSAttributedString(string: "\t" + r.value, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        t.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: t.length))
        let mi = NSMenuItem(title: r.label, action: nil, keyEquivalent: "")
        mi.attributedTitle = t
        mi.isEnabled = true   // enabled so text isn't greyed; no action = does nothing
        return mi
    }

    func action(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        mi.target = self
        return mi
    }

    func rebuildMenu() {
        menu.removeAllItems()
        guard let s = snap else {
            menu.addItem(withTitle: "Checking…", action: nil, keyEquivalent: "").isEnabled = false
            menu.addItem(.separator())
            menu.addItem(action("Quit", #selector(quit), key: "q"))
            return
        }

        let header = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        header.attributedTitle = NSAttributedString(
            string: s.connected ? "Universal Control · Connected" : "Universal Control · Not connected",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 13)])
        header.isEnabled = true
        menu.addItem(header)
        menu.addItem(.separator())

        let peerValue: String
        let peerLevel: Level
        if s.peer.valid {
            peerValue = "\(s.peer.model ?? "Mac") · linked"; peerLevel = .ok
        } else if s.peer.available || s.peer.model != nil {
            peerValue = "\(s.peer.model ?? "Mac") · link failing"; peerLevel = .bad
        } else {
            peerValue = "none seen"; peerLevel = .warn
        }

        var rows: [Row] = [
            Row(label: "Universal Control", value: s.ucPID.map { "pid \($0)" } ?? "not running", level: s.ucPID != nil ? .ok : .bad),
            Row(label: "Continuity daemons", value: (s.sharingd && s.rapportd) ? "running" : "down", level: (s.sharingd && s.rapportd) ? .ok : .bad),
            Row(label: "Peer", value: peerValue, level: peerLevel),
            Row(label: "AWDL link", value: s.awdlUp ? "up" : "down", level: s.awdlUp ? .ok : .bad),
            Row(label: "Wi-Fi", value: s.wifiOn ? "on" : "off", level: s.wifiOn ? .ok : .bad),
            Row(label: "Bluetooth", value: s.btOn ? "on" : "off", level: s.btOn ? .ok : .bad),
            Row(label: "Handoff", value: s.handoff ? "on" : "off", level: s.handoff ? .ok : .bad),
            Row(label: "AirDrop", value: s.airdrop, level: s.airdrop == "Off" ? .warn : .neutral),
        ]
        if let ts = s.tailscale {
            rows.append(Row(label: "Tailscale VPN", value: ts ? "connected" : "off", level: ts ? .warn : .neutral))
        }
        rows.forEach { menu.addItem(rowItem($0)) }

        if let e = s.peer.lastError, !s.peer.valid {
            let mi = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            mi.attributedTitle = NSAttributedString(
                string: "Last error \(s.peer.lastErrorTime ?? ""): \(e)",
                attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
            mi.isEnabled = true
            menu.addItem(mi)
        }

        menu.addItem(.separator())
        menu.addItem(action("Restart Universal Control", #selector(restartUC), key: "r"))
        menu.addItem(action("Full Restart (+ Continuity)", #selector(restartFull)))
        menu.addItem(action("Reset AWDL Link…", #selector(resetAWDL)))
        if let ts = s.tailscale {
            menu.addItem(action(ts ? "Disconnect Tailscale" : "Connect Tailscale", #selector(toggleTailscale)))
        }
        menu.addItem(.separator())
        menu.addItem(action("Watch Live Errors", #selector(watchLog)))
        menu.addItem(action("Refresh", #selector(manualRefresh)))
        let upd = NSMenuItem(title: "Updated " + DateFormatter.localizedString(from: s.updated, dateStyle: .none, timeStyle: .medium), action: nil, keyEquivalent: "")
        upd.isEnabled = false
        menu.addItem(upd)
        menu.addItem(action("Quit", #selector(quit), key: "q"))
    }

    // MARK: Actions

    func after(_ seconds: Double, _ work: @escaping () -> Void) {
        queue.async {
            work()
            Thread.sleep(forTimeInterval: seconds)
            DispatchQueue.main.async { self.refresh(force: true) }
        }
    }

    // UniversalControl ignores SIGTERM, so SIGKILL; launchd relaunches it.
    @objc func restartUC() {
        after(3) { sh("pkill -KILL -f '^\(ucPath)'") }
    }

    @objc func restartFull() {
        after(4) {
            sh("pkill -KILL -f '^\(ucPath)'; pkill -f '^/usr/libexec/sharingd'; pkill -f '^/usr/libexec/rapportd'")
        }
    }

    @objc func resetAWDL() {
        after(3) {
            runAsAdmin("ifconfig awdl0 down; sleep 1; ifconfig awdl0 up; pkill -KILL -f '^\(ucPath)'")
        }
    }

    @objc func toggleTailscale() {
        let up = snap?.tailscale == true
        after(3) {
            if FileManager.default.isExecutableFile(atPath: tailscaleCLI) {
                sh("'\(tailscaleCLI)' \(up ? "down" : "up")")
            } else {
                sh("scutil --nc \(up ? "stop" : "start") Tailscale")
            }
        }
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

    @objc func manualRefresh() { refresh(force: true) }
    @objc func quit() { NSApp.terminate(nil) }
}

if CommandLine.arguments.contains("--dump") {
    let s = takeSnapshot(includeLogs: true, previousPeer: nil)
    print("""
    connected=\(s.connected) uc=\(s.ucPID ?? "nil") sharingd=\(s.sharingd) rapportd=\(s.rapportd)
    awdl=\(s.awdlUp) wifi=\(s.wifiOn) bt=\(s.btOn) handoff=\(s.handoff) airdrop=\(s.airdrop) tailscale=\(String(describing: s.tailscale))
    peer: model=\(s.peer.model ?? "nil") available=\(s.peer.available) valid=\(s.peer.valid)
    lastError: \(s.peer.lastErrorTime ?? "") \(s.peer.lastError ?? "nil")
    """)
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
