import Foundation
import VoiceDeskCore
import os

/// Manages the lifecycle of VoiceDesk's local MLX Voice Brain service (`services/mlx-voice-brain/server.py`)
/// backed by models stored in `<repo>/LLM_Models/`. Starts automatically on loopback `127.0.0.1:11435`
/// and terminates cleanly when VoiceDesk quits.
@MainActor
final class MLXBrainProcessManager {
    nonisolated private static let logger = Logger(subsystem: "com.voicedesk.skydive-lite", category: "MLXBrain")

    let baseURL: URL
    private let port: Int
    private var process: Process?
    private var isStopping: Bool = false

    init(port: Int = 11435) {
        self.port = port
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
    }

    var isManagedProcessRunning: Bool {
        process?.isRunning ?? false
    }

    /// Resolves `<repo>/services/mlx-voice-brain` relative to `VoiceDesk.app` (or current working directory).
    static func resolveServiceDirectory() -> URL? {
        var candidates: [URL] = []
        let bundleURL = Bundle.main.bundleURL
        // e.g. `/Users/pony/work/tools/VoiceDesk/build/VoiceDesk.app` -> `../..`
        let repoFromBundle = bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        candidates.append(repoFromBundle.appendingPathComponent("services/mlx-voice-brain"))
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("services/mlx-voice-brain"))
        if let envDir = ProcessInfo.processInfo.environment["VOICEDESK_MLX_SERVICE_DIR"], !envDir.isEmpty {
            candidates.insert(URL(fileURLWithPath: envDir), at: 0)
        }
        return candidates.first { url in
            FileManager.default.fileExists(atPath: url.appendingPathComponent("server.py").path)
        }
    }

    static func resolveModelsRoot(serviceDir: URL) -> URL {
        if let envDir = ProcessInfo.processInfo.environment["VOICEDESK_MODELS_ROOT"], !envDir.isEmpty {
            return URL(fileURLWithPath: envDir)
        }
        return serviceDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("LLM_Models")
    }

    static func resolveUVBinary() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/uv",
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/uv"),
            "/usr/local/bin/uv"
        ]
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }).map { URL(fileURLWithPath: $0) }
    }

    /// Ensures the local MLX server is running (reusing an already-healthy loopback instance if present).
    func ensureStarted(client: FastBrainClient) async -> Bool {
        if await client.checkHealth() != nil {
            return true
        }
        if isManagedProcessRunning {
            return true
        }
        guard let serviceDir = Self.resolveServiceDirectory(),
              let uvURL = Self.resolveUVBinary() else {
            Self.logger.warning("Cannot start MLX Voice Brain: missing services/mlx-voice-brain or uv binary")
            return false
        }
        let modelsRoot = Self.resolveModelsRoot(serviceDir: serviceDir)
        let proc = Process()
        proc.executableURL = uvURL
        proc.currentDirectoryURL = serviceDir
        proc.arguments = [
            "run", "--no-sync",
            "--directory", serviceDir.path,
            "python", "server.py",
            "--host", "127.0.0.1",
            "--port", String(port)
        ]
        var env = ProcessInfo.processInfo.environment
        env["VOICEDESK_MODELS_ROOT"] = modelsRoot.path
        env["PYTHONUNBUFFERED"] = "1"
        let existingPath = env["PATH"] ?? "/usr/bin:/bin"
        if !existingPath.contains("/opt/homebrew/bin") {
            env["PATH"] = "/opt/homebrew/bin:\(existingPath)"
        }
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, let line = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
                Self.logger.info("\(line, privacy: .public)")
            }
        }
        proc.terminationHandler = { [weak self] _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.isStopping {
                    Self.logger.warning("Managed MLX Voice Brain process exited unexpectedly")
                }
                self.process = nil
            }
        }

        isStopping = false
        do {
            try proc.run()
            self.process = proc
            Self.logger.notice("Launched managed MLX Voice Brain pid=\(proc.processIdentifier, privacy: .public) models=\(modelsRoot.path, privacy: .public)")
            return true
        } catch {
            Self.logger.error("Failed to launch MLX Voice Brain: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func stop() {
        isStopping = true
        guard let proc = process else { return }
        process = nil
        if proc.isRunning {
            proc.terminate()
            Self.logger.notice("Stopped managed MLX Voice Brain pid=\(proc.processIdentifier, privacy: .public)")
        }
    }
}
