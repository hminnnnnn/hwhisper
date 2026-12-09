import AppKit
import SwiftUI
import HwhisperCore

/// The pasteboard the app's copy buttons write to. An agent session gets a
/// private named one: pressing "복사" in a test must not overwrite what the
/// user copied (it did, once, before this existed).
enum AppPasteboard {
    static var board: NSPasteboard {
        ProcessInfo.processInfo.arguments.contains("--agent")
            ? NSPasteboard(name: NSPasteboard.Name("hwhisper.agent.\(getpid())"))
            : .general
    }
}

/// Headless UI driver for agents: `HwhisperMac --agent` reads one JSON
/// command per line on stdin and answers one JSON line per command on stdout.
///
/// Why in-process: hwhisper is a native AppKit/SwiftUI app, which Playwright
/// cannot attach to (it drives browsers and Electron only). Driving it from
/// outside through the Accessibility API needs a TCC grant and still works on
/// windows the user can see. Inside the process the same accessibility tree is
/// reachable with no permission, and the window can stay fully transparent
/// and click-through, so nothing appears on the user's screen, nothing takes
/// focus, and no global hotkey or menu-bar item exists (함정 1, 41).
///
/// Commands (all fields but `cmd` optional):
///   {"cmd":"open","section":"history"}        main view in an invisible window
///   {"cmd":"size","w":1000,"h":700}
///   {"cmd":"theme","value":"light"}
///   {"cmd":"tree","filter":"복사"}            accessibility elements (role, label, frame)
///   {"cmd":"press","label":"전체 보기","nth":0,"role":"AXButton"}
///   {"cmd":"set","label":"히스토리 검색","value":"회의"}   text fields, toggles
///   {"cmd":"scroll","to":0.5}                 first scroll area, 0 = top … 1 = bottom
///   {"cmd":"snapshot","path":"/abs/out.png"}  renders the window, toolbar included
///   {"cmd":"pasteboard","contains":"회의"}    length/changeCount, match — never the text
///   {"cmd":"wait","ms":300}
///   {"cmd":"quit"}
///
/// Every answer carries `ms` (command wall time), and for actions `settleMs`
/// (until the accessibility tree stops changing) and `maxStallMs` (longest
/// main-thread stall seen by a watchdog thread while the command ran) — the
/// responsiveness numbers.
///
/// Data: a temporary history database with neutral sample dictations, unless
/// `--agent-real-data` is passed. Snapshots of real data stay local.
@MainActor
final class AgentDriver {
    static let shared = AgentDriver()

    private var window: NSWindow?
    private var historyStore: SQLiteHistoryStore?
    private var dictionary: FilePersonalDictionary?
    private var section = "home"
    private let watchdog = MainThreadWatchdog()
    /// Removed on exit, with the defaults restored, so a session leaves
    /// nothing behind (each one used to leave a 16K temp DB, and toolbar
    /// toggles pressed by the agent stuck in the debug defaults domain).
    private var tempDirectory: URL?
    private var savedDefaults: [String: Any]?
    private var defaultsDomain: String { Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName }

    func start() {
        let realData = ProcessInfo.processInfo.arguments.contains("--agent-real-data")
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hwhisper")
        if realData {
            historyStore = SQLiteHistoryStore(databaseURL: support.appendingPathComponent("history.sqlite3"))
            dictionary = FilePersonalDictionary(fileURL: support.appendingPathComponent("dictionary.json"))
        } else {
            Self.removeStaleTempDirectories()
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("hwhisper-agent-\(UUID().uuidString)")
            tempDirectory = temp
            try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            historyStore = SQLiteHistoryStore(databaseURL: temp.appendingPathComponent("history.sqlite3"))
            dictionary = FilePersonalDictionary(fileURL: temp.appendingPathComponent("dictionary.json"))
        }
        savedDefaults = UserDefaults.standard.persistentDomain(forName: defaultsDomain) ?? [:]
        watchdog.start()
        let store = historyStore
        Task { @MainActor in
            if !realData, let store { await Self.seed(store) }
            self.emit(["event": "ready", "data": realData ? "real" : "sample"])
            self.readCommands()
        }
    }

    // MARK: - Command loop

    private func readCommands() {
        // Blocking reads stay off the main thread; each line hops to main.
        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                let semaphore = DispatchSemaphore(value: 0)
                Task { @MainActor [weak self] in
                    await self?.handle(trimmed)
                    semaphore.signal()
                }
                semaphore.wait()
            }
            Task { @MainActor in AgentDriver.shared.finish() }
        }
    }

    /// Leaves no trace: temp data removed, defaults as they were.
    func finish() -> Never {
        if let tempDirectory { try? FileManager.default.removeItem(at: tempDirectory) }
        if let savedDefaults { UserDefaults.standard.setPersistentDomain(savedDefaults, forName: defaultsDomain) }
        AppPasteboard.board.releaseGlobally()
        exit(0)
    }

    /// Sessions killed before they could clean up (client crash, kill -9).
    private static func removeStaleTempDirectories() {
        let temp = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? []
        for name in names where name.hasPrefix("hwhisper-agent-") {
            let url = temp.appendingPathComponent(name)
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(modified) > 600 { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func handle(_ line: String) async {
        guard let data = line.data(using: .utf8),
              let command = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let name = command["cmd"] as? String else {
            emit(["ok": false, "error": "not a JSON object with \"cmd\"", "line": line])
            return
        }
        let started = Date()
        watchdog.reset()
        var reply: [String: Any] = ["cmd": name]
        do {
            try await run(name, command, into: &reply)
            reply["ok"] = true
        } catch {
            reply["ok"] = false
            reply["error"] = "\(error)"
        }
        reply["ms"] = Int(Date().timeIntervalSince(started) * 1000)
        reply["maxStallMs"] = watchdog.maxStallMs
        // Self-check that the session stayed invisible. Watching the user's
        // frontmost app can't answer that — it changes whenever they switch
        // apps — so check this process directly: never active, and no window
        // of ours on screen with any opacity.
        reply["intrusive"] = intrusion() ?? NSNull()
        emit(reply)
        if name == "quit" { finish() }
    }

    private struct DriverError: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    private func run(_ name: String, _ c: [String: Any], into reply: inout [String: Any]) async throws {
        switch name {
        case "open":
            section = c["section"] as? String ?? section
            openWindow()
            reply["settleMs"] = await settle()
        case "size":
            guard let window else { throw DriverError("open first") }
            let w = c["w"] as? Double ?? 1000, h = c["h"] as? Double ?? 700
            window.setContentSize(NSSize(width: w, height: h))
            reply["settleMs"] = await settle()
        case "theme":
            AppTheme.current = (c["value"] as? String) == "light" ? .light : .dark
            AppTheme.apply()
            window?.appearance = AppTheme.current.nsAppearance
            reply["settleMs"] = await settle()
        case "tree":
            let filter = c["filter"] as? String
            reply["elements"] = elements().filter { e in
                guard let filter else { return true }
                return e.label.localizedCaseInsensitiveContains(filter) || e.role.contains(filter)
            }.map(\.json)
        case "press":
            let element = try find(c)
            let result = AXUIElementPerformAction(element.ref, kAXPressAction as CFString)
            guard result == .success else { throw DriverError("press refused (\(result.rawValue)) by \(element.role) \"\(element.label)\"") }
            reply["pressed"] = element.json
            reply["settleMs"] = await settle()
        case "set":
            let element = try find(c)
            let value: CFTypeRef
            switch c["value"] {
            case let b as Bool: value = b as CFBoolean
            case let n as NSNumber: value = n
            case let t as String: value = t as CFString
            default: throw DriverError("value must be a string, number or bool")
            }
            let result = AXUIElementSetAttributeValue(element.ref, kAXValueAttribute as CFString, value)
            guard result == .success else { throw DriverError("set refused (\(result.rawValue)) by \(element.role)") }
            reply["set"] = element.json
            reply["settleMs"] = await settle()
        case "scroll":
            guard let bar = elements().first(where: { $0.role == "AXScrollBar" && $0.frame.height > $0.frame.width }) else {
                throw DriverError("no vertical scroll bar")
            }
            AXUIElementSetAttributeValue(bar.ref, kAXValueAttribute as CFString, NSNumber(value: c["to"] as? Double ?? 1))
            reply["settleMs"] = await settle()
        case "snapshot":
            guard let path = c["path"] as? String else { throw DriverError("path required") }
            reply["size"] = try snapshot(to: URL(fileURLWithPath: path))
        case "pasteboard":
            // The session's private pasteboard (AppPasteboard), never the
            // user's. Still no contents echoed — length and a match against
            // an expected string are enough to verify a copy button.
            let current = AppPasteboard.board.string(forType: .string)
            reply["length"] = current?.count ?? 0
            reply["changeCount"] = AppPasteboard.board.changeCount
            if let expect = c["expect"] as? String { reply["matches"] = current == expect }
            if let contains = c["contains"] as? String { reply["matches"] = current?.contains(contains) ?? false }
        case "wait":
            try await Task.sleep(nanoseconds: UInt64((c["ms"] as? Double ?? 300) * 1_000_000))
        case "quit":
            break
        default:
            throw DriverError("unknown cmd \(name)")
        }
    }

    private func intrusion() -> String? {
        if NSApp.isActive { return "app became active" }
        let pid = getpid()
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list where (info[kCGWindowOwnerPID as String] as? Int32) == pid {
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0 { return "window \(info[kCGWindowNumber as String] ?? "?") visible (alpha \(alpha))" }
        }
        return nil
    }

    // MARK: - Invisible window

    private func openWindow() {
        guard let historyStore, let dictionary else { return }
        let root = MainView(historyStore: historyStore, personalDictionary: dictionary, initialSection: section)
        if let window {
            window.contentView = NSHostingView(rootView: root)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.appearance = AppTheme.current.nsAppearance
        window.backgroundColor = Brand.inkDeepNSColor
        window.contentView = NSHostingView(rootView: root)
        window.isReleasedWhenClosed = false
        // Laid out and rendered like any window, but never seen or clicked:
        // fully transparent, click-through, out of the window cycle and
        // Mission Control, never key.
        window.alphaValue = ProcessInfo.processInfo.environment["AGENT_ALPHA"].flatMap(Double.init).map { CGFloat($0) } ?? 0
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.transient, .ignoresCycle, .canJoinAllSpaces]
        window.orderFrontRegardless()
        self.window = window
    }

    private func snapshot(to url: URL) throws -> [Int] {
        guard let window, let frameView = window.contentView?.superview else { throw DriverError("open first") }
        frameView.layoutSubtreeIfNeeded()
        let bounds = frameView.bounds
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { throw DriverError("no bitmap") }
        frameView.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw DriverError("png encode failed") }
        try png.write(to: url)
        return [rep.pixelsWide, rep.pixelsHigh]
    }

    // MARK: - Accessibility tree

    /// Walked through the AX C API on this process's own pid. SwiftUI only
    /// builds its accessibility tree for an AX client: walking NSAccessibility
    /// objects in-process saw 6 elements (window chrome only) where the AX API
    /// sees ~100 (every card, label and button).
    struct Element {
        let ref: AXUIElement
        let role: String
        let label: String
        let frame: CGRect   // window coordinates, top-left origin
        let index: Int

        var json: [String: Any] {
            ["i": index, "role": role, "label": label,
             "frame": [Int(frame.minX), Int(frame.minY), Int(frame.width), Int(frame.height)]]
        }
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    private static func frame(of element: AXUIElement) -> CGRect {
        var origin = CGPoint.zero, size = CGSize.zero
        if let v: AXValue = attribute(element, kAXPositionAttribute) { AXValueGetValue(v, .cgPoint, &origin) }
        if let v: AXValue = attribute(element, kAXSizeAttribute) { AXValueGetValue(v, .cgSize, &size) }
        return CGRect(origin: origin, size: size)
    }

    private func elements() -> [Element] {
        guard let window else { return [] }
        let app = AXUIElementCreateApplication(getpid())
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let windows: [AXUIElement] = Self.attribute(app, kAXWindowsAttribute) else { return [] }
        // Our window's top-left in the AX (top-left origin) screen space.
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        let windowTop = CGPoint(x: window.frame.minX, y: screenHeight - window.frame.maxY)
        var out: [Element] = []
        func walk(_ element: AXUIElement, depth: Int) {
            guard depth < 80 else { return }
            let role: String = Self.attribute(element, kAXRoleAttribute) ?? ""
            let candidates: [String?] = [Self.attribute(element, kAXDescriptionAttribute),
                                         Self.attribute(element, kAXTitleAttribute),
                                         Self.attribute(element, kAXValueAttribute),
                                         Self.attribute(element, kAXPlaceholderValueAttribute)]
            let label = candidates.compactMap { $0 }.first { !$0.isEmpty } ?? ""
            let screen = Self.frame(of: element)
            let frame = screen.offsetBy(dx: -windowTop.x, dy: -windowTop.y)
            if !role.isEmpty, role != "AXGroup" || !label.isEmpty {
                out.append(Element(ref: element, role: role, label: label, frame: frame, index: out.count))
            }
            for child in (Self.attribute(element, kAXChildrenAttribute) as [AXUIElement]?) ?? [] {
                walk(child, depth: depth + 1)
            }
        }
        for w in windows { walk(w, depth: 0) }
        return out
    }

    private func find(_ c: [String: Any]) throws -> Element {
        let all = elements()
        if let i = c["i"] as? Int, all.indices.contains(i) { return all[i] }
        guard let label = c["label"] as? String else { throw DriverError("label or i required") }
        let role = c["role"] as? String
        let matches = all.filter {
            $0.label.localizedCaseInsensitiveContains(label) && (role == nil || $0.role == role)
        }
        let nth = c["nth"] as? Int ?? 0
        guard matches.indices.contains(nth) else {
            throw DriverError("no element \"\(label)\"\(role.map { " role \($0)" } ?? "") #\(nth) (found \(matches.count))")
        }
        return matches[nth]
    }

    /// Milliseconds until the UI stops changing: the accessibility tree's
    /// signature is sampled every 16ms and must hold for three samples.
    private func settle(limitMs: Int = 3000) async -> Int {
        let start = Date()
        var last = ""
        var stable = 0
        var settledAt = start
        while Date().timeIntervalSince(start) * 1000 < Double(limitMs) {
            try? await Task.sleep(nanoseconds: 16_000_000)
            let signature = elements().map { "\($0.role)|\($0.label)|\(Int($0.frame.minY))|\(Int($0.frame.height))" }
                .joined(separator: "\n")
            if signature == last {
                stable += 1
                if stable >= 3 { break }
            } else {
                last = signature
                stable = 0
                settledAt = Date()
            }
        }
        return Int(settledAt.timeIntervalSince(start) * 1000)
    }

    // MARK: - Output

    private func emit(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        print(line)
        fflush(stdout)
    }

    // MARK: - Sample data

    private static func seed(_ store: SQLiteHistoryStore) async {
        let long = String(repeating: "회의 메모를 정리해서 팀 채널에 공유해 주세요. 다음 주 일정은 화요일로 옮기고, 자료는 금요일까지 받기로 했습니다. ", count: 10)
        let now = Date()
        let samples: [(String, String?, Double, String)] = [
            ("음 회의 메모 정리해서 어 공유해 줘", "회의 메모 정리해서 공유해 줘.", 2, "inserted"),
            ("그 " + long, long, 5, "inserted"),
            ("오늘 일정 어 확인해 줘", "오늘 일정 확인해 줘.", 9, "inserted"),
            ("파일 이름 바꿔 줘", nil, 12, "clipboard"),
            ("어제 보낸 자료 음 다시 찾아 줘", "어제 보낸 자료 다시 찾아 줘.", 60 * 26, "inserted"),
        ]
        for (raw, refined, minutes, outcome) in samples {
            try? await store.save(HistoryItem(rawText: raw, refinedText: refined, targetBundleID: "com.apple.TextEdit",
                                              outcome: outcome, durationSeconds: 8,
                                              createdAt: now.addingTimeInterval(-minutes * 60)))
        }
    }
}

/// Measures how long the main thread goes without servicing its queue: a
/// background thread posts a no-op every 10ms and records the longest gap.
final class MainThreadWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var maxStall: Double = 0

    var maxStallMs: Int { lock.lock(); defer { lock.unlock() }; return Int(maxStall) }

    func reset() { lock.lock(); maxStall = 0; lock.unlock() }

    func start() {
        Thread.detachNewThread { [self] in
            while true {
                let sent = Date()
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { done.signal() }
                done.wait()
                let gap = Date().timeIntervalSince(sent) * 1000
                lock.lock(); maxStall = max(maxStall, gap); lock.unlock()
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }
}
