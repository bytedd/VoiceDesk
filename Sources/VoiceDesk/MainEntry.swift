import AppKit
import Foundation
import Speech
import SwiftUI
import VoiceDeskCore

@main
enum VoiceDeskMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())

        if args.contains("--mcp-stdio") {
            let ptcMode = args.contains("--ptc-schema")
            let simMode = args.contains("--enable-sim-scope")
            let gate = CancellationGate()
            var controlServer: LocalControlServer?

            if let sockIdx = args.firstIndex(of: "--control-socket"), sockIdx + 1 < args.count {
                let sockPath = args[sockIdx + 1]
                let server = LocalControlServer(socketPath: sockPath, gate: gate)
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
            defer { controlServer?.stop() }

            let mcp = MCPStdioServer(
                gate: gate,
                options: MCPServerOptions(
                    ptcCompatibleSchema: ptcMode,
                    includeVisualInspect: false,
                    enableSimulationScope: simMode
                )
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

        // Default GUI app launch
        await MainActor.run {
            VoiceDeskGUIApp.main()
        }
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
