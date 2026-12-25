import Cocoa
import ApplicationServices
import Carbon.HIToolbox

/// SealClip - Private in-memory clipboard bridge for SealTab (macOS)
///
/// Bypasses NSPasteboard entirely for sensitive text:
///   - Cmd + Shift + C : Read selected text via AXUIElement into private memory (zero-on-clear, TTL)
///   - Cmd + Shift + V : Pipe private memory directly into sealtab-chromium X11 clipboard via docker exec
///   - Cmd + Shift + X : Zero private memory and clear container X11 clipboard immediately
///
/// Build (Apple Silicon / Intel, requires Xcode Command Line Tools):
///   swiftc -O macos/sealclip.swift -o /opt/homebrew/bin/sealclip

private final class PrivateBuffer {
    private let queue = DispatchQueue(label: "com.sealtab.sealclip.buffer")
    private var bytes: [UInt8] = []
    private var ttlWorkItem: DispatchWorkItem?
    private let ttlSeconds: TimeInterval

    init(ttlSeconds: TimeInterval) {
        self.ttlSeconds = max(1, ttlSeconds)
    }

    func store(_ text: String) {
        let newBytes = Array(text.utf8)
        queue.sync {
            zeroLocked()
            bytes = newBytes
            scheduleClearLocked()
        }
        print("[SealClip] Captured \(newBytes.count) bytes into private memory (TTL: \(Int(ttlSeconds))s)")
    }

    func snapshot() -> [UInt8]? {
        queue.sync {
            bytes.isEmpty ? nil : bytes
        }
    }

    func clear(reason: String) {
        let hadData = queue.sync { () -> Bool in
            let nonEmpty = !bytes.isEmpty
            zeroLocked()
            return nonEmpty
        }
        if hadData {
            print("[SealClip] Private memory zeroed (\(reason))")
        }
    }

    private func zeroLocked() {
        ttlWorkItem?.cancel()
        ttlWorkItem = nil
        if !bytes.isEmpty {
            for i in bytes.indices {
                bytes[i] = 0
            }
            bytes.removeAll(keepingCapacity: false)
        }
    }

    private func scheduleClearLocked() {
        let item = DispatchWorkItem { [weak self] in
            self?.clear(reason: "TTL expired")
        }
        ttlWorkItem = item
        queue.asyncAfter(deadline: .now() + ttlSeconds, execute: item)
    }
}

private let containerName = ProcessInfo.processInfo.environment["SEALTAB_CONTAINER"] ?? "sealtab-chromium"
private let ttlValue = TimeInterval(ProcessInfo.processInfo.environment["SEALCLIP_TTL"] ?? "30") ?? 30
private let buffer = PrivateBuffer(ttlSeconds: ttlValue)
private var eventTap: CFMachPort?

private func ensureAccessibilityPermission() -> Bool {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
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

private func pipeToContainerClipboard(bytes: [UInt8]) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
        "docker", "exec", "-i", containerName, "sh", "-c",
        "DISPLAY=${DISPLAY:-:1} xclip -selection clipboard 2>/dev/null || DISPLAY=${DISPLAY:-:1} xsel --clipboard --input 2>/dev/null || xclip -selection clipboard 2>/dev/null || xsel --clipboard --input"
    ]

    let stdinPipe = Pipe()
    process.standardInput = stdinPipe
    process.standardOutput = Pipe()
    process.standardError = Pipe()

    do {
        try process.run()
        let data = Data(bytes)
        try stdinPipe.fileHandleForWriting.write(contentsOf: data)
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
        "docker", "exec", containerName, "sh", "-c",
        "printf '' | DISPLAY=${DISPLAY:-:1} xclip -selection clipboard 2>/dev/null || printf '' | DISPLAY=${DISPLAY:-:1} xsel --clipboard --input 2>/dev/null || true"
    ]
    process.standardOutput = Pipe()
    process.standardError = Pipe()
    try? process.run()
    process.waitUntilExit()
}

private func handleHotKey(keyCode: Int64) {
    switch keyCode {
    case Int64(kVK_ANSI_C):
        if let text = readFocusedSelectedText() {
            buffer.store(text)
            NSSound(named: .init("Tink"))?.play()
        } else {
            print("[SealClip] No readable AX selected text (app may not expose kAXSelectedTextAttribute)")
            NSSound.beep()
        }

    case Int64(kVK_ANSI_V):
        guard let secret = buffer.snapshot() else {
            print("[SealClip] Private buffer is empty")
            NSSound.beep()
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = pipeToContainerClipboard(bytes: secret)
            if ok {
                print("[SealClip] Injected \(secret.count) bytes into \(containerName) X11 clipboard (press Ctrl+V in container)")
                DispatchQueue.main.async { NSSound(named: .init("Pop"))?.play() }
            } else {
                print("[SealClip] Injection failed (check container '\(containerName)' and xclip/xsel availability)")
                DispatchQueue.main.async { NSSound.beep() }
            }
        }

    case Int64(kVK_ANSI_X):
        buffer.clear(reason: "manual wipe")
        DispatchQueue.global(qos: .userInitiated).async {
            clearContainerClipboard()
            print("[SealClip] Cleared container clipboard")
            DispatchQueue.main.async { NSSound(named: .init("Bottle"))?.play() }
        }

    default:
        break
    }
}

private let tapCallback: CGEventTapCallBack = { _, type, event, _ in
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
    if keyCode == Int64(kVK_ANSI_C) || keyCode == Int64(kVK_ANSI_V) || keyCode == Int64(kVK_ANSI_X) {
        handleHotKey(keyCode: keyCode)
        return nil
    }

    return Unmanaged.passUnretained(event)
}

signal(SIGINT) { _ in
    buffer.clear(reason: "SIGINT")
    exit(0)
}

signal(SIGTERM) { _ in
    buffer.clear(reason: "SIGTERM")
    exit(0)
}

guard ensureAccessibilityPermission() else {
    print("[SealClip] Please grant Accessibility permission to this binary/Terminal in:")
    print("           System Settings -> Privacy & Security -> Accessibility")
    exit(1)
}

let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
guard let tap = CGEvent.tapCreate(
    tap: .cgSessionEventTap,
    place: .headInsertEventTap,
    options: .defaultTap,
    eventsOfInterest: eventMask,
    callback: tapCallback,
    userInfo: nil
) else {
    print("[SealClip] Failed to create CGEventTap. Verify Accessibility permission.")
    exit(1)
}

eventTap = tap
let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)

print("[SealClip] Running (target: \(containerName), TTL: \(Int(ttlValue))s)")
print("           Cmd+Shift+C : AX copy to private memory (bypasses NSPasteboard)")
print("           Cmd+Shift+V : Inject directly into SealTab container clipboard")
print("           Cmd+Shift+X : Zero private memory & clear container clipboard")
CFRunLoopRun()
