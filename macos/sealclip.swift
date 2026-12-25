import Cocoa
import ApplicationServices
import Carbon.HIToolbox

/// SealClip - Native macOS Menu Bar Tray & Private Clipboard Bridge for SealTab
///
/// Features:
///   - Lives in the macOS Menu Bar (no Dock icon) with live dropdown status:
///       * Private clipboard RAM buffer & live TTL countdown
///       * Container & egress IP health check (periodic + manual refresh)
///       * Live Mihomo proxy node selector submenu (switch imported Clash nodes in 1 click)
///       * Read-only macOS TCC ScreenCapture log monitor with alert indicator
///       * One-click actions: Open Browser, Open Mihomo UI, Clear Clipboards, Ack Alerts
///   - Private in-memory clipboard (bypasses NSPasteboard completely):
///       * Cmd + Shift + C : AXUIElement copy focused selection into private RAM
///       * Cmd + Shift + V : Pipe private RAM directly into sealtab-chromium X11 clipboard
///       * Cmd + Shift + X : Zero private RAM & clear container X11 clipboard
///
/// Build (Apple Silicon / Intel, requires Xcode Command Line Tools):
///   swiftc -O macos/sealclip.swift -o /opt/homebrew/bin/sealclip
///
/// Environment variables:
///   SEALTAB_CONTAINER       : Target container name (default: sealtab-chromium)
///   SEALTAB_PORT            : Local HTTP browser port (default: 3000)
///   SEALTAB_UI_PORT         : Local Mihomo Web UI port (default: 9090)
///   SEALCLIP_TTL            : Seconds before auto-zeroing private RAM (default: 30)
///   SEALCLIP_CHECK_INTERVAL : Egress IP poll interval in seconds (default: 30)

private struct Config {
    static let container = ProcessInfo.processInfo.environment["SEALTAB_CONTAINER"] ?? "sealtab-chromium"
    static let browserPort = ProcessInfo.processInfo.environment["SEALTAB_PORT"] ?? "3000"
    static let uiPort = ProcessInfo.processInfo.environment["SEALTAB_UI_PORT"] ?? "9090"
    static let ttlSeconds = max(1.0, TimeInterval(ProcessInfo.processInfo.environment["SEALCLIP_TTL"] ?? "30") ?? 30)
    static let checkInterval = max(5.0, TimeInterval(ProcessInfo.processInfo.environment["SEALCLIP_CHECK_INTERVAL"] ?? "30") ?? 30)
}

private struct ProxyGroupInfo {
    let groupName: String
    let currentNode: String
    let nodes: [String]
}

private final class PrivateBuffer {
    private let queue = DispatchQueue(label: "com.sealtab.sealclip.buffer")
    private var bytes: [UInt8] = []
    private var expiresAt: Date?
    private let ttlSeconds: TimeInterval
    var onChange: (() -> Void)?

    init(ttlSeconds: TimeInterval) {
        self.ttlSeconds = ttlSeconds
    }

    func store(_ text: String) {
        let newBytes = Array(text.utf8)
        queue.sync {
            zeroLocked()
            bytes = newBytes
            expiresAt = Date().addingTimeInterval(ttlSeconds)
        }
        print("[SealClip] Captured \(newBytes.count) bytes into private memory (TTL: \(Int(ttlSeconds))s)")
        notifyChange()
    }

    func snapshot() -> [UInt8]? {
        queue.sync {
            if let exp = expiresAt, Date() >= exp {
                zeroLocked()
                return nil
            }
            return bytes.isEmpty ? nil : bytes
        }
    }

    func status() -> (byteCount: Int, remainingSeconds: Int) {
        var expired = false
        let result: (Int, Int) = queue.sync {
            guard !bytes.isEmpty, let exp = expiresAt else { return (0, 0) }
            let rem = Int(ceil(exp.timeIntervalSinceNow))
            if rem <= 0 {
                zeroLocked()
                expired = true
                return (0, 0)
            }
            return (bytes.count, rem)
        }
        if expired {
            print("[SealClip] Private memory zeroed (TTL expired)")
            notifyChange()
        }
        return result
    }

    func clear(reason: String) {
        let hadData = queue.sync { () -> Bool in
            let nonEmpty = !bytes.isEmpty
            zeroLocked()
            return nonEmpty
        }
        if hadData {
            print("[SealClip] Private memory zeroed (\(reason))")
            notifyChange()
        }
    }

    private func zeroLocked() {
        expiresAt = nil
        if !bytes.isEmpty {
            for i in bytes.indices {
                bytes[i] = 0
            }
            bytes.removeAll(keepingCapacity: false)
        }
    }

    private func notifyChange() {
        if let cb = onChange {
            DispatchQueue.main.async { cb() }
        }
    }
}

private func sendNotification(title: String, message: String) {
    DispatchQueue.global(qos: .utility).async {
        let escapedTitle = title.replacingOccurrences(of: "\"", with: "\\\"")
        let escapedMsg = message.replacingOccurrences(of: "\"", with: "\\\"")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "display notification \"\(escapedMsg)\" with title \"\(escapedTitle)\""]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }
}

private func pipeToContainerClipboard(bytes: [UInt8]) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
        "docker", "exec", "-i", Config.container, "sh", "-c",
        "DISPLAY=${DISPLAY:-:1} xclip -selection clipboard 2>/dev/null || DISPLAY=${DISPLAY:-:1} xsel --clipboard --input 2>/dev/null || xclip -selection clipboard 2>/dev/null || xsel --clipboard --input"
    ]
    let stdinPipe = Pipe()
    process.standardInput = stdinPipe
    process.standardOutput = Pipe()
    process.standardError = Pipe()

    do {
        try process.run()
        try stdinPipe.fileHandleForWriting.write(contentsOf: Data(bytes))
        try stdinPipe.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus == 0
    } catch {
        print("[SealClip] Failed to exec docker: \(error.localizedDescription)")
        return false
    }
}

private func clearContainerClipboard() {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
        "docker", "exec", Config.container, "sh", "-c",
        "printf '' | DISPLAY=${DISPLAY:-:1} xclip -selection clipboard 2>/dev/null || printf '' | DISPLAY=${DISPLAY:-:1} xsel --clipboard --input 2>/dev/null || true"
    ]
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    try? process.run()
    process.waitUntilExit()
}

private func queryContainerEgressIP() -> (running: Bool, ip: String?) {
    let psProc = Process()
    psProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    psProc.arguments = ["docker", "ps", "--format", "{{.Names}}"]
    let psOut = Pipe()
    psProc.standardOutput = psOut
    psProc.standardError = Pipe()
    do {
        try psProc.run()
        psProc.waitUntilExit()
        let data = psOut.fileHandleForReading.readDataToEndOfFile()
        let names = String(data: data, encoding: .utf8)?
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? []
        if !names.contains(Config.container) {
            return (false, nil)
        }
    } catch {
        return (false, nil)
    }

    let curlProc = Process()
    curlProc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    curlProc.arguments = ["docker", "exec", Config.container, "curl", "-fsS", "--max-time", "6", "https://ip.sb"]
    let curlOut = Pipe()
    curlProc.standardOutput = curlOut
    curlProc.standardError = Pipe()
    do {
        try curlProc.run()
        curlProc.waitUntilExit()
        guard curlProc.terminationStatus == 0 else { return (true, nil) }
        let data = curlOut.fileHandleForReading.readDataToEndOfFile()
        let ip = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (true, (ip?.isEmpty == false) ? ip : nil)
    } catch {
        return (true, nil)
    }
}

private func fetchProxyGroupInfo(completion: @escaping (ProxyGroupInfo?) -> Void) {
    guard let url = URL(string: "http://127.0.0.1:\(Config.uiPort)/proxies") else {
        completion(nil)
        return
    }
    var req = URLRequest(url: url)
    req.timeoutInterval = 4.0
    URLSession.shared.dataTask(with: req) { data, _, _ in
        guard let data = data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxies = root["proxies"] as? [String: Any] else {
            completion(nil)
            return
        }

        func parseGroup(name: String, obj: [String: Any]) -> ProxyGroupInfo? {
            guard let type = obj["type"] as? String, type == "Selector",
                  let all = obj["all"] as? [String], !all.isEmpty else {
                return nil
            }
            let now = (obj["now"] as? String) ?? all[0]
            return ProxyGroupInfo(groupName: name, currentNode: now, nodes: all)
        }

        if let sealTab = proxies["SealTab"] as? [String: Any],
           let info = parseGroup(name: "SealTab", obj: sealTab) {
            completion(info)
            return
        }

        for key in proxies.keys.sorted() {
            if key == "GLOBAL" { continue }
            if let obj = proxies[key] as? [String: Any],
               let info = parseGroup(name: key, obj: obj) {
                completion(info)
                return
            }
        }
        completion(nil)
    }.resume()
}

private func switchProxyNode(group: String, node: String, completion: @escaping (Bool) -> Void) {
    let encodedGroup = group.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? group
    guard let url = URL(string: "http://127.0.0.1:\(Config.uiPort)/proxies/\(encodedGroup)"),
          let body = try? JSONSerialization.data(withJSONObject: ["name": node]) else {
        completion(false)
        return
    }
    var req = URLRequest(url: url)
    req.httpMethod = "PUT"
    req.timeoutInterval = 4.0
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = body

    URLSession.shared.dataTask(with: req) { _, resp, _ in
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        completion(code >= 200 && code < 300)
    }.resume()
}

private func readFocusedSelectedText() -> String? {
    let systemWide = AXUIElementCreateSystemWide()
    var focusedObj: CFTypeRef?
    guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
          let focusedObj = focusedObj,
          CFGetTypeID(focusedObj) == AXUIElementGetTypeID() else {
        return nil
    }

    let focusedElement = unsafeBitCast(focusedObj, to: AXUIElement.self)
    var selectedObj: CFTypeRef?
    guard AXUIElementCopyAttributeValue(focusedElement, kAXSelectedTextAttribute as CFString, &selectedObj) == .success,
          let text = selectedObj as? String,
          !text.isEmpty else {
        return nil
    }
    return text
}

private final class ScreenCaptureWatcher {
    private var process: Process?
    private var pipe: Pipe?
    private var lineBuffer = ""
    private var lastNotifyAt = Date.distantPast
    var onEvent: ((String) -> Void)?

    func start() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        proc.arguments = [
            "stream", "--style", "compact", "--info",
            "--predicate", "subsystem == \"com.apple.TCC\" AND composedMessage CONTAINS \"ScreenCapture\""
        ]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            self?.ingest(chunk)
        }

        do {
            try proc.run()
            self.process = proc
            self.pipe = outPipe
        } catch {
            print("[SealClip] Failed to start log stream: \(error.localizedDescription)")
        }
    }

    func stop() {
        pipe?.fileHandleForReading.readabilityHandler = nil
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        pipe = nil
    }

    private func ingest(_ chunk: String) {
        lineBuffer.append(chunk)
        while let range = lineBuffer.range(of: "\n") {
            let line = String(lineBuffer[..<range.lowerBound])
            lineBuffer.removeSubrange(..<range.upperBound)
            guard line.contains("ScreenCapture") else { continue }

            let now = Date()
            if now.timeIntervalSince(lastNotifyAt) >= 5.0 {
                lastNotifyAt = now
                sendNotification(title: "SealTab ScreenCapture Alert", message: "macOS logged a ScreenCapture TCC event")
            }

            let summary = summarize(line)
            DispatchQueue.main.async { [weak self] in
                self?.onEvent?(summary)
            }
        }
    }

    private func summarize(_ line: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let ts = formatter.string(from: Date())
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count > 72 {
            return "[\(ts)] \(trimmed.prefix(72))..."
        }
        return "[\(ts)] \(trimmed)"
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    private let buffer = PrivateBuffer(ttlSeconds: Config.ttlSeconds)
    private let screenWatcher = ScreenCaptureWatcher()
    private var statusItem: NSStatusItem!
    private var eventTap: CFMachPort?
    private var uiTimer: Timer?
    private var egressTimer: Timer?

    // Menu items updated dynamically
    private var clipStatusItem: NSMenuItem!
    private var egressStatusItem: NSMenuItem!
    private var proxyStatusItem: NSMenuItem!
    private var proxyNodesMenu: NSMenu!
    private var auditStatusItem: NSMenuItem!
    private var auditHistoryMenu: NSMenu!

    // Live state
    private var lastEgressIP: String?
    private var egressStateText = "Egress: Checking..."
    private var proxyGroupInfo: ProxyGroupInfo?
    private var hasEgressAlert = false
    private var hasAuditAlert = false
    private var auditEventCount = 0
    private var recentAuditEvents: [String] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusBar()
        setupEventTap()
        buffer.onChange = { [weak self] in self?.refreshUI() }

        screenWatcher.onEvent = { [weak self] summary in
            guard let self = self else { return }
            self.auditEventCount += 1
            self.hasAuditAlert = true
            self.recentAuditEvents.insert(summary, at: 0)
            if self.recentAuditEvents.count > 8 {
                self.recentAuditEvents.removeLast()
            }
            self.refreshUI()
        }
        screenWatcher.start()

        uiTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshUI()
        }
        egressTimer = Timer.scheduledTimer(withTimeInterval: Config.checkInterval, repeats: true) { [weak self] _ in
            self?.checkEgressNow()
        }
        checkEgressNow()
        refreshUI()

        print("[SealClip] Menu bar tray active (target: \(Config.container), TTL: \(Int(Config.ttlSeconds))s)")
        print("           Cmd+Shift+C : AX copy to private RAM (bypasses NSPasteboard)")
        print("           Cmd+Shift+V : Inject directly into SealTab container clipboard")
        print("           Cmd+Shift+X : Zero private RAM & clear container clipboard")
    }

    func applicationWillTerminate(_ notification: Notification) {
        buffer.clear(reason: "app exit")
        screenWatcher.stop()
        uiTimer?.invalidate()
        egressTimer?.invalidate()
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()

        let header = NSMenuItem(title: "SealTab Tray & Private Clipboard", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(NSMenuItem.separator())

        clipStatusItem = NSMenuItem(title: "Clipboard: Empty", action: nil, keyEquivalent: "")
        clipStatusItem.isEnabled = false
        menu.addItem(clipStatusItem)

        egressStatusItem = NSMenuItem(title: egressStateText, action: nil, keyEquivalent: "")
        egressStatusItem.isEnabled = false
        menu.addItem(egressStatusItem)

        proxyStatusItem = NSMenuItem(title: "Proxy Node: Loading...", action: nil, keyEquivalent: "")
        proxyNodesMenu = NSMenu()
        let emptyProxy = NSMenuItem(title: "No selector group available (run sealtab sync-clash)", action: nil, keyEquivalent: "")
        emptyProxy.isEnabled = false
        proxyNodesMenu.addItem(emptyProxy)
        proxyStatusItem.submenu = proxyNodesMenu
        menu.addItem(proxyStatusItem)

        auditStatusItem = NSMenuItem(title: "ScreenCapture: Monitoring (0 events)", action: nil, keyEquivalent: "")
        auditHistoryMenu = NSMenu()
        let emptyHistory = NSMenuItem(title: "No ScreenCapture events recorded", action: nil, keyEquivalent: "")
        emptyHistory.isEnabled = false
        auditHistoryMenu.addItem(emptyHistory)
        auditStatusItem.submenu = auditHistoryMenu
        menu.addItem(auditStatusItem)

        menu.addItem(NSMenuItem.separator())

        let sc1 = NSMenuItem(title: "Cmd+Shift+C  Private Copy (AX -> RAM)", action: nil, keyEquivalent: "")
        sc1.isEnabled = false
        let sc2 = NSMenuItem(title: "Cmd+Shift+V  Inject -> SealTab Container", action: nil, keyEquivalent: "")
        sc2.isEnabled = false
        let sc3 = NSMenuItem(title: "Cmd+Shift+X  Zero RAM & Clear Container", action: nil, keyEquivalent: "")
        sc3.isEnabled = false
        menu.addItem(sc1)
        menu.addItem(sc2)
        menu.addItem(sc3)

        menu.addItem(NSMenuItem.separator())

        let openBrowser = NSMenuItem(title: "Open SealTab Browser", action: #selector(onOpenBrowser), keyEquivalent: "")
        openBrowser.target = self
        menu.addItem(openBrowser)

        let openUI = NSMenuItem(title: "Open Mihomo Web UI", action: #selector(onOpenUI), keyEquivalent: "")
        openUI.target = self
        menu.addItem(openUI)

        let checkNow = NSMenuItem(title: "Check Egress IP & Nodes Now", action: #selector(onCheckEgress), keyEquivalent: "")
        checkNow.target = self
        menu.addItem(checkNow)

        let clearClip = NSMenuItem(title: "Clear Private & Container Clipboard", action: #selector(onClearClipboard), keyEquivalent: "")
        clearClip.target = self
        menu.addItem(clearClip)

        let ackAlerts = NSMenuItem(title: "Acknowledge Alerts", action: #selector(onAckAlerts), keyEquivalent: "")
        ackAlerts.target = self
        menu.addItem(ackAlerts)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit SealClip", action: #selector(onQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func setupEventTap() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else {
            print("[SealClip] Warning: Accessibility permission not yet granted; hotkeys disabled until granted.")
            return
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo = userInfo else { return Unmanaged.passUnretained(event) }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userInfo).takeUnretainedValue()
            return delegate.handleEventTap(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: selfPtr
        ) else {
            print("[SealClip] Failed to create CGEventTap. Verify Accessibility permission.")
            return
        }

        eventTap = tap
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func handleEventTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        let relevantModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        let currentModifiers = event.flags.intersection(relevantModifiers)
        let targetModifiers: CGEventFlags = [.maskCommand, .maskShift]

        guard currentModifiers == targetModifiers else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        switch keyCode {
        case Int64(kVK_ANSI_C):
            if let text = readFocusedSelectedText() {
                buffer.store(text)
                NSSound(named: .init("Tink"))?.play()
            } else {
                print("[SealClip] No readable AX selected text")
                NSSound.beep()
            }
            return nil

        case Int64(kVK_ANSI_V):
            guard let secret = buffer.snapshot() else {
                print("[SealClip] Private buffer is empty")
                NSSound.beep()
                return nil
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let ok = pipeToContainerClipboard(bytes: secret)
                DispatchQueue.main.async {
                    if ok {
                        print("[SealClip] Injected \(secret.count) bytes into \(Config.container) X11 clipboard")
                        NSSound(named: .init("Pop"))?.play()
                    } else {
                        print("[SealClip] Injection failed")
                        NSSound.beep()
                    }
                }
            }
            return nil

        case Int64(kVK_ANSI_X):
            onClearClipboard()
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func refreshProxyNodes() {
        fetchProxyGroupInfo { [weak self] info in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.proxyGroupInfo = info
                self.rebuildProxyNodesMenu()
            }
        }
    }

    private func rebuildProxyNodesMenu() {
        proxyNodesMenu.removeAllItems()
        guard let info = proxyGroupInfo else {
            proxyStatusItem.title = "Proxy Node: Unavailable"
            let item = NSMenuItem(title: "Start SealTab & run sealtab sync-clash", action: nil, keyEquivalent: "")
            item.isEnabled = false
            proxyNodesMenu.addItem(item)
            return
        }

        proxyStatusItem.title = "Proxy Node: \(info.currentNode)"
        for node in info.nodes.prefix(60) {
            let item = NSMenuItem(title: node, action: #selector(onSelectProxyNode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = node
            item.state = (node == info.currentNode) ? .on : .off
            proxyNodesMenu.addItem(item)
        }
    }

    private func checkEgressNow() {
        refreshProxyNodes()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = queryContainerEgressIP()
            DispatchQueue.main.async {
                guard let self = self else { return }
                if !result.running {
                    self.egressStateText = "Egress: Container stopped"
                    self.hasEgressAlert = false
                } else if let ip = result.ip {
                    if let prev = self.lastEgressIP, prev != ip {
                        sendNotification(title: "SealTab Egress Alert", message: "IP changed: \(prev) -> \(ip)")
                    }
                    self.lastEgressIP = ip
                    self.egressStateText = "Egress IP: \(ip) (Online)"
                    self.hasEgressAlert = false
                } else {
                    self.egressStateText = "Egress: Disconnected (Fail-Closed)"
                    if !self.hasEgressAlert {
                        sendNotification(title: "SealTab Egress Alert", message: "Proxy disconnected (fail-closed active)")
                    }
                    self.hasEgressAlert = true
                }
                self.refreshUI()
            }
        }
    }

    private func refreshUI() {
        let clip = buffer.status()
        if clip.byteCount > 0 {
            clipStatusItem.title = "Clipboard: \(clip.byteCount) bytes in RAM (\(clip.remainingSeconds)s TTL)"
        } else {
            clipStatusItem.title = "Clipboard: Empty"
        }

        egressStatusItem.title = egressStateText

        if auditEventCount == 0 {
            auditStatusItem.title = "ScreenCapture: Monitoring (0 events)"
        } else {
            let prefix = hasAuditAlert ? "ALERT - " : ""
            auditStatusItem.title = "\(prefix)ScreenCapture: \(auditEventCount) event(s)"
        }

        auditHistoryMenu.removeAllItems()
        if recentAuditEvents.isEmpty {
            let item = NSMenuItem(title: "No ScreenCapture events recorded", action: nil, keyEquivalent: "")
            item.isEnabled = false
            auditHistoryMenu.addItem(item)
        } else {
            for entry in recentAuditEvents {
                let item = NSMenuItem(title: entry, action: nil, keyEquivalent: "")
                item.isEnabled = false
                auditHistoryMenu.addItem(item)
            }
        }

        guard let button = statusItem.button else { return }
        let symbolName: String
        var titleSuffix = ""

        if hasAuditAlert || hasEgressAlert {
            symbolName = "exclamationmark.shield.fill"
            titleSuffix = " !"
        } else if clip.byteCount > 0 {
            symbolName = "lock.shield.fill"
            titleSuffix = " \(clip.remainingSeconds)s"
        } else {
            symbolName = "shield"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "SealTab") {
            img.isTemplate = true
            button.image = img
            button.title = titleSuffix
        } else {
            button.title = "SealTab\(titleSuffix)"
        }
    }

    @objc private func onSelectProxyNode(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? String,
              let group = proxyGroupInfo?.groupName else {
            return
        }
        switchProxyNode(group: group, node: node) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if ok {
                    NSSound(named: .init("Pop"))?.play()
                    if let cur = self.proxyGroupInfo {
                        self.proxyGroupInfo = ProxyGroupInfo(groupName: cur.groupName, currentNode: node, nodes: cur.nodes)
                        self.rebuildProxyNodesMenu()
                    }
                    self.egressStateText = "Egress: Switching to \(node)..."
                    self.refreshUI()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        self?.checkEgressNow()
                    }
                } else {
                    NSSound.beep()
                }
            }
        }
    }

    @objc private func onOpenBrowser() {
        if let url = URL(string: "http://127.0.0.1:\(Config.browserPort)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func onOpenUI() {
        if let url = URL(string: "http://127.0.0.1:\(Config.uiPort)/ui") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func onCheckEgress() {
        egressStateText = "Egress: Checking..."
        refreshUI()
        checkEgressNow()
    }

    @objc private func onClearClipboard() {
        buffer.clear(reason: "manual wipe")
        DispatchQueue.global(qos: .userInitiated).async {
            clearContainerClipboard()
            DispatchQueue.main.async { NSSound(named: .init("Bottle"))?.play() }
        }
    }

    @objc private func onAckAlerts() {
        hasAuditAlert = false
        hasEgressAlert = false
        refreshUI()
    }

    @objc private func onQuit() {
        NSApplication.shared.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate

signal(SIGINT) { _ in
    DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
}
signal(SIGTERM) { _ in
    DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
}

app.run()
