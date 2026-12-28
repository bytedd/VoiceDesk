import AVFoundation
import Foundation

/// Selectable local-only ASR engine (SPEC Section 1 & 2: single active local engine, never cloud fallback).
public enum ASREngineKind: String, Sendable, Codable, CaseIterable, Identifiable {
    case appleSpeech = "apple_speech"
    case sherpaOnnx = "sherpa_onnx"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleSpeech: return "Apple 离线语音 (zh-CN)"
        case .sherpaOnnx: return "sherpa-onnx 本地引擎"
        }
    }
}

public struct SherpaCapabilityReport: Sendable, Codable, Equatable {
    public let runtimeFound: Bool
    public let runtimePath: String?
    public let modelFound: Bool
    public let modelDir: String?
    public let isReady: Bool
    public let detail: String

    public init(
        runtimeFound: Bool,
        runtimePath: String?,
        modelFound: Bool,
        modelDir: String?,
        isReady: Bool,
        detail: String
    ) {
        self.runtimeFound = runtimeFound
        self.runtimePath = runtimePath
        self.modelFound = modelFound
        self.modelDir = modelDir
        self.isReady = isReady
        self.detail = detail
    }
}

/// Strictly local offline bridge to `sherpa-onnx` (reusing DSH's bundled `sherpa-onnx-darwin-arm64` runtime when present).
/// Zero cloud fallback: returns `ASR_UNAVAILABLE` if local runtime or ONNX model files are missing.
public enum SherpaASRBridge {
    public static var defaultRuntimeSearchPaths: [String] {
        var paths: [String] = []
        if let env = ProcessInfo.processInfo.environment["VOICEDESK_SHERPA_RUNTIME_DIR"], !env.isEmpty {
            paths.append(env)
        }
        paths.append("/Applications/DeepSeek Harness.app/Contents/Resources/app.asar.unpacked/dsh/node_modules/sherpa-onnx-darwin-arm64")
        paths.append("/Applications/DeepSeek Harness.app/Contents/Resources/app.asar.unpacked/dsh/node_modules/sherpa-onnx-node")
        return paths
    }

    public static var defaultModelSearchPaths: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var paths: [String] = []
        if let env = ProcessInfo.processInfo.environment["VOICEDESK_SHERPA_MODEL_DIR"], !env.isEmpty {
            paths.append(env)
        }
        paths.append("\(home)/.voicedesk/models/sherpa-onnx")
        paths.append("\(home)/.dsh/models/sherpa-onnx")
        paths.append("\(home)/.dsh/models/sensevoice")
        return paths
    }

    /// Passive local probe (no network, no TCC prompt).
    public static func probe(
        runtimeSearchPaths: [String] = defaultRuntimeSearchPaths,
        modelSearchPaths: [String] = defaultModelSearchPaths
    ) -> SherpaCapabilityReport {
        let fm = FileManager.default
        let foundRuntime = runtimeSearchPaths.first { fm.fileExists(atPath: $0) }
        let foundModel = modelSearchPaths.first { dir in
            hasValidOnnxModel(in: dir)
        }

        if let rt = foundRuntime, let md = foundModel {
            return SherpaCapabilityReport(
                runtimeFound: true,
                runtimePath: rt,
                modelFound: true,
                modelDir: md,
                isReady: true,
                detail: "本机 sherpa-onnx 运行时与离线模型均已就绪"
            )
        }
        if foundRuntime != nil && foundModel == nil {
            return SherpaCapabilityReport(
                runtimeFound: true,
                runtimePath: foundRuntime,
                modelFound: false,
                modelDir: nil,
                isReady: false,
                detail: "已检测到 DSH 内置 sherpa-onnx 运行时，但未找到离线模型（请将 model.int8.onnx 与 tokens.txt 放到 ~/.voicedesk/models/sherpa-onnx/）"
            )
        }
        return SherpaCapabilityReport(
            runtimeFound: false,
            runtimePath: nil,
            modelFound: foundModel != nil,
            modelDir: foundModel,
            isReady: false,
            detail: "未检测到本机 sherpa-onnx 运行时，已拒绝云端回退"
        )
    }

    public static func hasValidOnnxModel(in dir: String) -> Bool {
        let fm = FileManager.default
        let tokens = (dir as NSString).appendingPathComponent("tokens.txt")
        let modelInt8 = (dir as NSString).appendingPathComponent("model.int8.onnx")
        let modelFp32 = (dir as NSString).appendingPathComponent("model.onnx")
        return fm.fileExists(atPath: tokens) && (fm.fileExists(atPath: modelInt8) || fm.fileExists(atPath: modelFp32))
    }

    /// Writes 16kHz mono float PCM samples to a temporary WAV file (caller deletes immediately after transcription).
    public static func writeMono16kWav(samples: [Float]) -> URL? {
        guard !samples.isEmpty else { return nil }
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vd-sherpa-\(UUID().uuidString.prefix(8)).wav")

        let sampleRate: UInt32 = 16_000
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * 2)
        let chunkSize = 36 + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))
        data.append("RIFF".data(using: .ascii)!)
        var cs = chunkSize.littleEndian
        data.append(Data(bytes: &cs, count: 4))
        data.append("WAVEfmt ".data(using: .ascii)!)
        var subchunk1 = UInt32(16).littleEndian
        data.append(Data(bytes: &subchunk1, count: 4))
        var audioFormat = UInt16(1).littleEndian
        data.append(Data(bytes: &audioFormat, count: 2))
        var nc = numChannels.littleEndian
        data.append(Data(bytes: &nc, count: 2))
        var sr = sampleRate.littleEndian
        data.append(Data(bytes: &sr, count: 4))
        var br = byteRate.littleEndian
        data.append(Data(bytes: &br, count: 4))
        var ba = blockAlign.littleEndian
        data.append(Data(bytes: &ba, count: 2))
        var bps = bitsPerSample.littleEndian
        data.append(Data(bytes: &bps, count: 2))
        data.append("data".data(using: .ascii)!)
        var ds = dataSize.littleEndian
        data.append(Data(bytes: &ds, count: 4))

        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            var pcm = Int16(clamped * 32767.0).littleEndian
            data.append(Data(bytes: &pcm, count: 2))
        }

        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Runs local offline `sherpa-onnx` transcription on a WAV file via `tools/sherpa_transcribe.mjs`.
    /// Never uses network; returns `.failure(.asrUnavailable)` when runtime/model/node is missing.
    public static func transcribeWav(
        wavPath: String,
        scriptPath: String? = nil,
        timeoutSec: Double = 10.0
    ) -> Result<String, ExecutionErrorCode> {
        let cap = probe()
        guard cap.isReady, let modelDir = cap.modelDir else {
            return .failure(.asrUnavailable)
        }
        guard FileManager.default.fileExists(atPath: wavPath) else {
            return .failure(.asrUnavailable)
        }
        guard let nodeBin = findNodeBinary(),
              let script = scriptPath ?? findTranscribeScript() else {
            return .failure(.asrUnavailable)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodeBin)
        proc.arguments = [script, "--wav", wavPath, "--model-dir", modelDir]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()

        do {
            try proc.run()
        } catch {
            return .failure(.asrUnavailable)
        }

        let deadline = Date().addingTimeInterval(timeoutSec)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if proc.isRunning {
            proc.terminate()
            return .failure(.timeout)
        }
        guard proc.terminationStatus == 0 else {
            return .failure(.asrUnavailable)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: outData, encoding: .utf8),
              let json = try? JSONValue.parse(text),
              json.objectValue?["ok"]?.boolValue == true,
              let transcript = json.objectValue?["text"]?.stringValue else {
            return .failure(.asrUnavailable)
        }
        return .success(SpeechEngine.resolveSelfCorrection(transcript))
    }

    private static func findNodeBinary() -> String? {
        let candidates = [
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
            "/usr/bin/node"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func findTranscribeScript() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["VOICEDESK_SHERPA_SCRIPT"], fm.fileExists(atPath: env) {
            return env
        }
        let cwdCandidate = (fm.currentDirectoryPath as NSString).appendingPathComponent("tools/sherpa_transcribe.mjs")
        if fm.fileExists(atPath: cwdCandidate) { return cwdCandidate }
        let bundleSibling = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("tools/sherpa_transcribe.mjs").path
        if fm.fileExists(atPath: bundleSibling) { return bundleSibling }
        return nil
    }
}
