import AppKit
import Foundation
import Speech
import SwiftUI
import VoiceDeskCore

@main
enum VoiceDeskMain {
    static func main() async {
        var args = Array(CommandLine.arguments.dropFirst())
        // Workaround for LaunchServices `open --args` dropping argv on some macOS versions: optional env JSON array.
        if let raw = ProcessInfo.processInfo.environment["VOICEDESK_EXTRA_ARGS"],
           let data = raw.data(using: .utf8),
           let extra = try? JSONDecoder().decode([String].self, from: data) {
            args.append(contentsOf: extra)
        }

        if args.contains("--mcp-stdio") {
            let ptcMode = args.contains("--ptc-schema")
            let simMode = args.contains("--enable-sim-scope")
            let visualMode = args.contains("--enable-visual-inspect")
            let parsedStage: ExecutionStage = {
                for (idx, arg) in args.enumerated() {
                    if arg.hasPrefix("--stage="), let s = ExecutionStage.parse(String(arg.dropFirst("--stage=".count))) {
                        return s
                    }
                    if arg == "--stage", idx + 1 < args.count, let s = ExecutionStage.parse(args[idx + 1]) {
                        return s
                    }
                }
                return visualMode ? .p3 : .p1
            }()
            let gate = CancellationGate()
            let confirmationLedger = SideEffectConfirmationLedger()
            let overlayTracker = ExecutionOverlayTracker()
            var controlServer: LocalControlServer?

            if let sockIdx = args.firstIndex(of: "--control-socket"), sockIdx + 1 < args.count {
                let sockPath = args[sockIdx + 1]
                let server = LocalControlServer(
                    socketPath: sockPath,
                    gate: gate,
                    confirmationLedger: confirmationLedger,
                    overlayTracker: overlayTracker
                )
                do {
                    try server.start()
                    controlServer = server
                } catch {
                    if let data = "[skydive-mcp] failed to bind control socket: \(error)\n".data(using: .utf8) {
                        FileHandle.standardError.write(data)
                    }
                    exit(2)
                }
            }
            // Install SIGTERM/SIGINT graceful shutdown so DSH termination trips the gate and cleans control.sock.
            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)
            let sigQueue = DispatchQueue(label: "voicedesk.mcp.signals")
            let serverForSignal = controlServer
            let installSignal: (Int32) -> DispatchSourceSignal = { sig in
                let src = DispatchSource.makeSignalSource(signal: sig, queue: sigQueue)
                src.setEventHandler {
                    _ = gate.trip(reason: .controlChannelDisconnected)
                    serverForSignal?.stop()
                    exit(0)
                }
                src.resume()
                return src
            }
            let termSource = installSignal(SIGTERM)
            let intSource = installSignal(SIGINT)
            defer {
                termSource.cancel()
                intSource.cancel()
                controlServer?.stop()
            }

            let mcp = MCPStdioServer(
                gate: gate,
                options: MCPServerOptions(
                    stage: parsedStage,
                    ptcCompatibleSchema: ptcMode,
                    includeVisualInspect: visualMode,
                    enableSimulationScope: simMode
                ),
                overlayTracker: overlayTracker,
                confirmationLedger: confirmationLedger
            )
            mcp.runStdioLoop()
            return
        }

        if args.contains("--probe-capabilities") {
            let speech = SpeechEngine.probeCapabilities(localeId: "zh-CN")
            let report: [String: JSONValue] = [
                "locale": .string(speech.localeIdentifier),
                "recognizer_initialized": .bool(speech.recognizerInitialized),
                "is_available": .bool(speech.isAvailable),
                "supports_on_device_recognition": .bool(speech.supportsOnDeviceRecognition),
                "speech_auth_status": .string(speech.authorizationStatus),
                "mic_auth_status": .string(speech.microphoneAuthorizationStatus),
                "ax_trusted": .bool(AXProbe.isAccessibilityTrusted())
            ]
            if let str = try? JSONValue.object(report).encodeString() {
                print(str)
            }
            return
        }

        if args.contains("--list-windows") {
            setvbuf(stdout, nil, _IOLBF, 0)
            let list = AXProbe.listStandardWindows(limit: 200)
            let items: [JSONValue] = list.map { w in
                .object([
                    "windowId": .int(w.windowId),
                    "ownerPid": .int(Int(w.ownerPid)),
                    "ownerName": .string(w.ownerName),
                    "alias": .string(w.alias)
                ])
            }
            let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            print((try? JSONValue.object([
                "windows": .array(items),
                "frontmost_pid": .int(Int(frontPid))
            ]).encodeString()) ?? "{}")
            return
        }

        if let idx = args.firstIndex(of: "--activate-window"), idx + 2 < args.count,
           let pid = pid_t(args[idx + 1]), let windowId = Int(args[idx + 2]) {
            setvbuf(stdout, nil, _IOLBF, 0)
            // Pure AppKit + AX activation: never uses Apple Events / AppleScript.
            if #available(macOS 14.0, *) {
                NSRunningApplication(processIdentifier: pid)?.activate()
            }
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.5)
            AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            // Enable Chromium/Electron web content accessibility when supported (ignored on native AppKit apps).
            AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            if let win = findAXWindowElement(windowId: windowId) {
                _ = AXUIElementPerformAction(win.element, "AXRaise" as CFString)
                AXUIElementSetAttributeValue(win.element, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(win.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            try? await Task.sleep(for: .milliseconds(250))
            return
        }

        if let idx = args.firstIndex(of: "--press-sheet-button"), idx + 2 < args.count,
           let windowId = Int(args[idx + 1]) {
            setvbuf(stdout, nil, _IOLBF, 0)
            // Test-setup helper: presses a button inside a window sheet via AXPress (used to dismiss first-run prompts).
            let title = args[idx + 2]
            guard let win = findAXWindowElement(windowId: windowId) else {
                print(#"{"ok":false,"error":"window_not_found"}"#)
                exit(2)
            }
            // Find sheet root from window directly via AX children (we walk AX children for AXSheet).
            let sheetBox = findSheetInWindow(win.element)
            guard let sheet = sheetBox else {
                print(#"{"ok":true,"pressed":false,"reason":"no_sheet"}"#)
                return
            }
            let pressed = pressButtonTitled(in: sheet, title: title)
            print((try? JSONValue.object(["ok": .bool(true), "pressed": .bool(pressed)]).encodeString()) ?? "{}")
            return
        }

        if let idx = args.firstIndex(of: "--dump-ax-window"), idx + 1 < args.count,
           let windowId = Int(args[idx + 1]) {
            setvbuf(stdout, nil, _IOLBF, 0)
            // Independent read-only verifier dump (does not use PlanExecutor or act path).
            guard let win = findAXWindowElement(windowId: windowId) else {
                print(#"{"ok":false,"error":"window_not_found"}"#)
                exit(2)
            }
            var pidVal: pid_t = 0
            AXUIElementGetPid(win.element, &pidVal)
            let store = ScopeStore()
            let backend = LiveAXBackend(scopeStore: store)
            let rec = store.createScope(windowId: windowId, ownerPid: pidVal, axWindow: win)
            do {
                let scan = try backend.scanScope(scope: rec.scopeId, withinHandle: nil)
                let items = scan.root.flatten().map { node in
                    JSONValue.object(node.snapshot.summaryDictionary(ref: node.handle, maxTextLength: 500))
                }
                let payload: JSONValue = .object([
                    "ok": .bool(true),
                    "scan_complete": .bool(scan.isComplete),
                    "items": .array(items)
                ])
                print((try? payload.encodeString()) ?? "{}")
            } catch {
                print(#"{"ok":false,"error":"scan_failed"}"#)
                exit(3)
            }
            return
        }

        if args.contains("--selftest") {
            let code = await runSelfTest()
            exit(code)
        }

        if let benchIdx = args.firstIndex(of: "--bench-0a"), benchIdx + 1 < args.count {
            let manifestPath = args[benchIdx + 1]
            let concurrentAX = args.contains("--concurrent-ax")
            let requestAuth = args.contains("--request-speech-auth")
            let outPath: String? = {
                if let outIdx = args.firstIndex(of: "--out"), outIdx + 1 < args.count {
                    return args[outIdx + 1]
                }
                return nil
            }()
            let exitCode = await runBenchmark0A(
                manifestPath: manifestPath,
                concurrentAX: concurrentAX,
                requestAuth: requestAuth,
                outputPath: outPath
            )
            exit(exitCode)
        }

        // One-shot request-file bridge for `open` LaunchServices launches where sandbox strips argv/env.
        // The file is deleted atomically upon consumption so subsequent normal GUI launches never re-trigger it.
        let reqFile = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("bench0a_request.json")
        if FileManager.default.fileExists(atPath: reqFile.path) {
            do {
                let data = try Data(contentsOf: reqFile)
                try FileManager.default.removeItem(at: reqFile)
                struct BenchRequest: Decodable {
                    let manifestPath: String
                    let concurrentAX: Bool?
                    let requestAuth: Bool?
                    let outputPath: String?
                }
                let req = try JSONDecoder().decode(BenchRequest.self, from: data)
                let exitCode = await runBenchmark0A(
                    manifestPath: req.manifestPath,
                    concurrentAX: req.concurrentAX ?? false,
                    requestAuth: req.requestAuth ?? false,
                    outputPath: req.outputPath
                )
                exit(exitCode)
            } catch {
                FileHandle.standardError.write("Failed to read bench0a_request.json: \(error)\n".data(using: .utf8)!)
                exit(2)
            }
        }

        // Default GUI app launch
        await MainActor.run {
            VoiceDeskGUIApp.main()
        }
    }

    /// Finds an AX window element matching a CoreGraphics window number via frame/PID matching (pure AX + CGWindowInfo).
    private static func findAXWindowElement(windowId: Int) -> AXElementBox? {
        guard AXIsProcessTrusted() else { return nil }
        let windows = AXProbe.listStandardWindows(limit: 200)
        guard let target = windows.first(where: { $0.windowId == windowId }) else { return nil }
        let backend = LiveAXBackend(scopeStore: ScopeStore())
        if let box = backend.resolveWindowElement(windowId: windowId, pid: target.ownerPid) {
            return box
        }
        // Fallback only when unambiguous: single AX window for this owner PID.
        let appEl = AXUIElementCreateApplication(target.ownerPid)
        var winsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
              let wins = winsRef as? [AXUIElement], wins.count == 1 else { return nil }
        return AXElementBox(wins[0])
    }

    private static func findSheetInWindow(_ root: AXUIElement) -> AXUIElement? {
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(root, kAXRoleAttribute as CFString, &roleRef) == .success,
           (roleRef as? String) == "AXSheet" {
            return root
        }
        var kidsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXChildrenAttribute as CFString, &kidsRef) == .success,
              let kids = kidsRef as? [AXUIElement] else { return nil }
        for k in kids {
            if let found = findSheetInWindow(k) { return found }
        }
        return nil
    }

    private static func pressButtonTitled(in root: AXUIElement, title: String) -> Bool {
        var roleRef: CFTypeRef?
        var titleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(root, kAXRoleAttribute as CFString, &roleRef)
        AXUIElementCopyAttributeValue(root, kAXTitleAttribute as CFString, &titleRef)
        if (roleRef as? String) == "AXButton", (titleRef as? String) == title {
            return AXUIElementPerformAction(root, kAXPressAction as CFString) == .success
        }
        var kidsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXChildrenAttribute as CFString, &kidsRef) == .success,
              let kids = kidsRef as? [AXUIElement] else { return false }
        for k in kids {
            if pressButtonTitled(in: k, title: title) { return true }
        }
        return false
    }

    private static func runSelfTest() async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        // 1. Validate all 3 Appendix A2 examples
        let ex1 = #"{"scope":"w7","rev":12,"steps":[{"op":"find","where":{"role":"AXTextArea","editable":true}},{"op":"assert_unique"},{"op":"do","action":"fill","text":"三点开会"},{"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}}]}"#
        let ex2 = #"{"scope":"w8","rev":3,"steps":[{"op":"find","where":{"role":"AXTextField","placeholder":"搜索","editable":true}},{"op":"assert_unique"},{"op":"do","action":"fill","text":"Q-734"},{"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}},{"op":"await","target":{"role":"AXStaticText","text":"记录 Q-734"},"check":{"attr":"exists","eq":true},"timeout_ms":3000}]}"#
        let ex3 = #"{"scope":"w9","rev":5,"steps":[{"op":"find","where":{"role":"AXTextField","subrole":"AXSearchField","editable":true}},{"op":"assert_unique"},{"op":"do","action":"fill","text":"Q-842"},{"op":"verify","target":"last_action","check":{"attr":"value","equals_input":true}},{"op":"find","where":{"role":"AXTextField","subrole":"AXSearchField","editable":true}},{"op":"assert_unique"},{"op":"do","action":"submit","intent":"search"},{"op":"await","target":{"role":"AXStaticText","text":"记录 Q-842"},"check":{"attr":"exists","eq":true},"timeout_ms":3000}]}"#

        for (i, raw) in [ex1, ex2, ex3].enumerated() {
            guard let val = try? JSONValue.parse(raw),
                  case .success = PlanValidator.validateActArguments(val) else {
                print("FAIL example_\(i + 1)_validation")
                return 1
            }
        }
        print("PASS v0.4_canonical_examples")

        // 2. Dual-Esc gate closure latency (< 50 ms)
        let gate = CancellationGate()
        let esc = DualEscDetector(gate: gate, maxIntervalMs: 400)
        var maxMs = 0.0
        for i in 0..<100 {
            gate.grantLease(TaskLease(
                taskId: "t-\(i)",
                sessionId: "s-1",
                taskGeneration: gate.currentGeneration(),
                allowedWindowIds: [-999],
                allowIsolatedWrite: true,
                allowIsolatedSearchSubmit: false,
                ttlMs: 5000
            ))
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = esc.recordEscPress(at: t0)
            let t1 = DispatchTime.now().uptimeNanoseconds
            let res = esc.recordEscPress(at: t1)
            guard res.triggered, let latNs = res.closeLatencyNs else {
                print("FAIL dual_esc_trigger")
                return 1
            }
            let ms = Double(latNs) / 1_000_000.0
            if ms > maxMs { maxMs = ms }
        }
        guard maxMs < 50.0 else {
            print("FAIL dual_esc_latency maxMs=\(maxMs)")
            return 1
        }
        print(String(format: "PASS dual_esc_100x max_ms=%.4f", maxMs))

        // 3. Control socket disconnect-to-stop (`断连即停`)
        let sockPath = "/tmp/voicedesk-selftest-\(getpid()).sock"
        let ctrlGate = CancellationGate()
        let server = LocalControlServer(socketPath: sockPath, gate: ctrlGate)
        do {
            try server.start()
            let client = LocalControlClient()
            try client.connectSocket(at: sockPath)
            let grant = try client.send(ControlCommand(
                op: "grant_lease",
                taskId: "task-1",
                sessionId: "sess-1",
                allowedWindowIds: [-999],
                allowIsolatedWrite: true,
                ttlMs: 10_000
            ))
            guard grant.ok, ctrlGate.snapshot().isDispatchOpen else {
                print("FAIL control_socket_lease")
                server.stop()
                return 1
            }
            client.disconnect()
            try await Task.sleep(for: .milliseconds(30))
            let afterDrop = ctrlGate.snapshot()
            server.stop()
            guard !afterDrop.isDispatchOpen, afterDrop.lastStopReason == .controlChannelDisconnected else {
                print("FAIL disconnect_to_stop snap=\(afterDrop)")
                return 1
            }
            print("PASS control_socket_disconnect_to_stop")
        } catch {
            server.stop()
            print("FAIL control_socket error=\(error)")
            return 1
        }

        return 0
    }

    private static func runBenchmark0A(
        manifestPath: String,
        concurrentAX: Bool,
        requestAuth: Bool,
        outputPath: String?
    ) async -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        if requestAuth && SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await SpeechEngine.requestSpeechAuthorization()
        }

        let capabilities = SpeechEngine.probeCapabilities(localeId: "zh-CN")
        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: URL(fileURLWithPath: manifestPath))
        } catch {
            FileHandle.standardError.write("Failed to read 0A manifest: \(error)\n".data(using: .utf8)!)
            return 2
        }

        let cases: [BenchmarkCorpusCase]
        do {
            cases = try JSONDecoder().decode([BenchmarkCorpusCase].self, from: manifestData)
        } catch {
            FileHandle.standardError.write("Failed to decode 0A manifest: \(error)\n".data(using: .utf8)!)
            return 2
        }

        let workload = ConcurrentAXWorkload()
        if concurrentAX {
            workload.start(intervalMs: 25)
        }

        var results: [BenchmarkCaseResult] = []
        results.reserveCapacity(cases.count)
        for item in cases {
            let res = await SpeechEngine.benchmarkAudioFile(item: item, concurrentAX: concurrentAX)
            results.append(res)
        }

        let axMetrics: AXWorkloadMetrics? = concurrentAX ? workload.stop() : nil

        struct Benchmark0ABundle: Codable {
            let timestampISO8601: String
            let concurrentAX: Bool
            let capabilities: SpeechCapabilityReport
            let axWorkload: AXWorkloadMetrics?
            let totalCases: Int
            let okCases: Int
            let blockedCases: Int
            let results: [BenchmarkCaseResult]
        }

        let okCount = results.filter { $0.status == "ok" }.count
        let blockedCount = results.filter { $0.status == "blocked" }.count
        let bundle = Benchmark0ABundle(
            timestampISO8601: ISO8601DateFormatter().string(from: Date()),
            concurrentAX: concurrentAX,
            capabilities: capabilities,
            axWorkload: axMetrics,
            totalCases: results.count,
            okCases: okCount,
            blockedCases: blockedCount,
            results: results
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let outData = try? encoder.encode(bundle) else {
            return 3
        }
        if let outputPath {
            try? outData.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
        }
        print(String(decoding: outData, as: UTF8.self))
        return 0
    }
}
