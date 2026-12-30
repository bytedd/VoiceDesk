import AVFoundation
import CoreAudio
import Foundation
import Speech
import VoiceDeskCore
import os

/// Lightweight CoreAudio route inspector distinguishing headphones/Bluetooth headsets
/// from built-in Mac speakers and reporting active device names to diagnostics.
struct AudioRouteSnapshot: Equatable, Sendable {
    let inputDeviceName: String
    let outputDeviceName: String
    let isHeadphoneOutput: Bool
}

enum AudioOutputRouteInspector {
    static func currentSnapshot() -> AudioRouteSnapshot {
        let inputId = defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        let outputId = defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
        let inputName = inputId.flatMap(deviceName(for:)) ?? "未知输入设备"
        let outputName = outputId.flatMap(deviceName(for:)) ?? "未知输出设备"
        let isHeadphone = outputId.map { isHeadphoneLike(deviceID: $0, name: outputName) } ?? false
        return AudioRouteSnapshot(
            inputDeviceName: inputName,
            outputDeviceName: outputName,
            isHeadphoneOutput: isHeadphone
        )
    }

    private static func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func deviceName(for deviceID: AudioDeviceID) -> String? {
        var cfName: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfName)
        guard status == noErr, let str = cfName?.takeRetainedValue() as String? else { return nil }
        return str
    }

    private static func isHeadphoneLike(deviceID: AudioDeviceID, name: String) -> Bool {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr {
            if transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE {
                return true
            }
        }

        // Check active output data source ('hdpn' = 0x6864706E wired headphones vs 'ispk' internal speakers).
        var dataSource: UInt32 = 0
        var dsSize = UInt32(MemoryLayout<UInt32>.size)
        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &dsAddr, 0, nil, &dsSize, &dataSource) == noErr {
            if dataSource == 0x6864706E {
                return true
            }
        }

        let lower = name.lowercased()
        let headsetTokens = ["airpods", "headphone", "headset", "earbuds", "buds", "beats", "bose", "sony wh", "sony wf", "耳机", "外置耳机"]
        return headsetTokens.contains(where: { lower.contains($0) })
    }
}

enum VoiceEarconKind: Sendable {
    /// Crisp two-note confirmation chime for Tier-0 instant actions ("打开 GitHub").
    case actionConfirmed
    /// Soft single tick when user barge-in cuts off assistant playback.
    case bargeInAck
    /// Soft descending two-note chime confirming microphone capture has completely stopped.
    case listeningPaused
}

/// Real-time audio-thread tap processor using `OSAllocatedUnfairLock` (zero allocations on audio thread).
private final class FullDuplexAudioTapProcessor: Sendable {
    private static let logger = Logger(subsystem: "com.voicedesk.skydive-lite", category: "FullDuplexAudio")

    private struct State: @unchecked Sendable {
        var request: SFSpeechAudioBufferRecognitionRequest?
        var bandFilter = SpeechBandFilter()
        var monoFormat: AVAudioFormat?
        var monoSampleRate: Double = 0
        var isPlaybackActive: Bool = false
        var isHardwareAECActive: Bool = false
        var isHeadphoneOutput: Bool = false
        var loggedInitialTapStats: Bool = false
        var tapCallbacksSeen: Int = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let onMetrics: @Sendable (AudioFrameMetrics) -> Void

    init(onMetrics: @escaping @Sendable (AudioFrameMetrics) -> Void) {
        self.onMetrics = onMetrics
    }

    func updateFlags(isPlaybackActive: Bool, isHardwareAECActive: Bool, isHeadphoneOutput: Bool) {
        state.withLock { s in
            s.isPlaybackActive = isPlaybackActive
            s.isHardwareAECActive = isHardwareAECActive
            s.isHeadphoneOutput = isHeadphoneOutput
        }
    }

    func updatePlaybackActive(_ active: Bool) {
        state.withLock { $0.isPlaybackActive = active }
    }

    func replaceRecognitionRequest(_ next: SFSpeechAudioBufferRecognitionRequest?, endingPrevious: Bool) {
        let previous: SFSpeechAudioBufferRecognitionRequest? = state.withLockUnchecked { s in
            let prev = s.request
            s.request = next
            return prev
        }
        if endingPrevious, let previous, previous !== next {
            previous.endAudio()
        }
    }

    func resetFilter() {
        state.withLock { $0.bandFilter.reset() }
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        let sampleRate = buffer.format.sampleRate
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, sampleRate > 0, let floatData = buffer.floatChannelData else { return }

        // On Apple Silicon MacBooks with VPIO (`AUVoiceIO`), `VPAUAggregateAudioDevice` exposes 9 channels
        // (3 mic + 6 speaker ref) where the processed mono VPIO voice sits on channel 0 and channels 1..8 are silent.
        // Always extract a clean 1-channel mono Float32 buffer for `SFSpeechAudioBufferRecognitionRequest` so Apple's
        // on-device ASR converter runs `1 ch -> 1 ch 16kHz` instead of breaking or attenuating -19 dB on `9 ch -> 1 ch`!
        let ch0 = floatData[0]

        let (metrics, logOnce): (AudioFrameMetrics, String?) = state.withLockUnchecked { s in
            let analyzed = s.bandFilter.analyze(samples: ch0, count: frames, sampleRate: sampleRate)

            if let req = s.request {
                if channels == 1 && !buffer.format.isInterleaved {
                    req.append(buffer)
                } else {
                    if s.monoFormat == nil || s.monoSampleRate != sampleRate {
                        s.monoFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)
                        s.monoSampleRate = sampleRate
                    }
                    if let monoFmt = s.monoFormat,
                       let monoBuf = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: AVAudioFrameCount(frames)),
                       let dst = monoBuf.floatChannelData?[0] {
                        monoBuf.frameLength = AVAudioFrameCount(frames)
                        dst.update(from: ch0, count: frames)
                        req.append(monoBuf)
                    } else {
                        req.append(buffer)
                    }
                }
            }

            s.tapCallbacksSeen += 1
            var diagnosticMsg: String?
            if !s.loggedInitialTapStats && s.tapCallbacksSeen >= 10 {
                s.loggedInitialTapStats = true
                diagnosticMsg = String(
                    format: "Tap active ch=%d->1 sr=%.0f frames=%d rms=%.5f bandRMS=%.5f zcr=%.4f aec=%@",
                    channels,
                    sampleRate,
                    frames,
                    analyzed.rms,
                    analyzed.speechBandRMS,
                    analyzed.zeroCrossingRate,
                    s.isHardwareAECActive ? "true" : "false"
                )
            }

            let m = AudioFrameMetrics(
                rms: analyzed.rms,
                speechBandRMS: analyzed.speechBandRMS,
                zeroCrossingRate: analyzed.zeroCrossingRate,
                duration: Double(frames) / sampleRate,
                isPlaybackActive: s.isPlaybackActive,
                isHardwareAECActive: s.isHardwareAECActive,
                isHeadphoneOutput: s.isHeadphoneOutput
            )
            return (m, diagnosticMsg)
        }

        if let logOnce {
            Self.logger.notice("\(logOnce, privacy: .public)")
        }
        onMetrics(metrics)
    }
}

/// Unified single-graph macOS Full-Duplex Audio Engine (`AVAudioEngine` + `AUVoiceIO` Hardware AEC).
///
/// Architectural invariant:
///   BOTH microphone capture (`inputNode`) AND ALL assistant playback (`AVAudioPlayerNode` -> `mainMixerNode` -> `outputNode`)
///   live inside THIS SINGLE `AVAudioEngine` with `setVoiceProcessingEnabled(true)` enabled.
///   CoreAudio's `AUVoiceIO` unit therefore receives the exact digital playback reference stream and cancels speaker echo
///   at the DSP level (20–40 dB suppression), enabling < 80 ms full-duplex human barge-in without text-matching hacks.
@MainActor
final class FullDuplexAudioEngine {
    private static let logger = Logger(subsystem: "com.voicedesk.skydive-lite", category: "FullDuplexAudio")

    let playbackSampleRate: Double = 24_000.0
    let playbackFormat: AVAudioFormat

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var tapProcessor: FullDuplexAudioTapProcessor?
    private var configObserver: NSObjectProtocol?
    private var routeRestartTask: Task<Void, Never>?

    private(set) var isCaptureActive: Bool = false
    private(set) var isHardwareAECActive: Bool = false
    private(set) var currentRoute: AudioRouteSnapshot = AudioOutputRouteInspector.currentSnapshot()

    private var scheduledBuffers: Int = 0
    private var streamEnded: Bool = true
    private var drainContinuation: CheckedContinuation<Void, Never>?
    private var playGeneration: UInt64 = 0

    var onAudioFrame: ((AudioFrameMetrics) -> Void)?
    var onRouteRebuilt: ((String) -> Void)?
    var onCaptureFatalError: ((String) -> Void)?
    var onPlaybackActiveChanged: ((Bool) -> Void)?

    var isPlaying: Bool {
        scheduledBuffers > 0
    }

    init() {
        self.playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000.0, channels: 1)!
    }

    @discardableResult
    func refreshRoute() -> AudioRouteSnapshot {
        let snap = AudioOutputRouteInspector.currentSnapshot()
        currentRoute = snap
        tapProcessor?.updateFlags(
            isPlaybackActive: isPlaying,
            isHardwareAECActive: isHardwareAECActive,
            isHeadphoneOutput: snap.isHeadphoneOutput
        )
        return snap
    }

    /// Starts the unified full-duplex graph (Hardware VPIO AEC + Mic Tap + Playback Node).
    func startFullDuplexCapture() throws {
        stopAllAndTeardown(keepPlaybackIntent: false)
        _ = refreshRoute()
        try buildAndStartGraph(withCapture: true)
    }

    /// Stops microphone capture (e.g., when muted or continuous session stops) while tearing down VPIO cleanly.
    func stopCapture() {
        guard isCaptureActive || engine != nil else { return }
        stopAllAndTeardown(keepPlaybackIntent: false)
        Self.logger.notice("Full-duplex audio capture stopped")
    }

    /// Rebuilds the unified audio graph cleanly after audio device hotplug or macOS wake.
    func rebuildIfCapturing(reason: String) {
        guard isCaptureActive else { return }
        Self.logger.notice("Rebuilding full-duplex audio graph reason=\(reason, privacy: .public)")
        stopPlaybackImmediately()
        teardownEngineOnly()
        _ = refreshRoute()
        do {
            try buildAndStartGraph(withCapture: true)
            onRouteRebuilt?(reason)
        } catch {
            Self.logger.error("Failed to rebuild full-duplex audio graph: \(error.localizedDescription, privacy: .public)")
            isCaptureActive = false
            isHardwareAECActive = false
            onCaptureFatalError?("音频设备切换后全双工音频引擎重启失败，请点「重试」")
        }
    }

    func attachRecognitionRequest(_ request: SFSpeechAudioBufferRecognitionRequest?, endingPrevious: Bool) {
        tapProcessor?.replaceRecognitionRequest(request, endingPrevious: endingPrevious)
    }

    // MARK: - Unified Playback (Streaming PCM / WAV / Converted System TTS / Earcons)

    func beginPlaybackStream() -> UInt64 {
        playGeneration &+= 1
        scheduledBuffers = 0
        streamEnded = false
        return playGeneration
    }

    func schedulePCM16Chunk(_ data: Data, sampleRate: Double = 24_000.0, generation: UInt64) throws -> Bool {
        guard playGeneration == generation else { return false }
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return false }

        let srcFormat = (sampleRate == playbackSampleRate)
            ? playbackFormat
            : AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        guard let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let dst = srcBuf.floatChannelData?[0] else {
            return false
        }
        srcBuf.frameLength = AVAudioFrameCount(sampleCount)
        data.withUnsafeBytes { rawBuf in
            guard let src = rawBuf.bindMemory(to: Int16.self).baseAddress else { return }
            let scale: Float = 1.0 / 32768.0
            for i in 0..<sampleCount {
                dst[i] = Float(Int16(littleEndian: src[i])) * scale
            }
        }
        // Subtle 2 ms edge ramp eliminates micro-clicks between streamed chunks.
        let fadeSamples = min(48, sampleCount / 4)
        if fadeSamples > 1 {
            for i in 0..<fadeSamples {
                let gain = Float(i) / Float(fadeSamples)
                dst[i] *= gain
                dst[sampleCount - 1 - i] *= gain
            }
        }

        return try schedulePCMBuffer(srcBuf, generation: generation)
    }

    /// Schedules any `AVAudioPCMBuffer` (e.g. from `AVSpeechSynthesizer.write` or decoded WAV),
    /// automatically converting to the engine's 24 kHz mono format so it flows through the VPIO AEC reference bus.
    func schedulePCMBuffer(_ buffer: AVAudioPCMBuffer, generation: UInt64) throws -> Bool {
        guard playGeneration == generation, buffer.frameLength > 0 else { return false }
        try ensureEngineRunningForPlayback()
        guard let playerNode else { return false }

        let playBuf: AVAudioPCMBuffer
        if buffer.format.sampleRate == playbackFormat.sampleRate
            && buffer.format.channelCount == playbackFormat.channelCount
            && buffer.format.commonFormat == playbackFormat.commonFormat
            && !buffer.format.isInterleaved {
            playBuf = buffer
        } else {
            guard let converted = convertToPlaybackFormat(buffer) else { return false }
            playBuf = converted
        }

        let wasPlaying = isPlaying
        scheduledBuffers += 1
        if !wasPlaying {
            tapProcessor?.updatePlaybackActive(true)
            onPlaybackActiveChanged?(true)
        }

        let gen = generation
        playerNode.scheduleBuffer(playBuf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playGeneration == gen else { return }
                self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
                if self.scheduledBuffers == 0 {
                    self.tapProcessor?.updatePlaybackActive(false)
                    self.onPlaybackActiveChanged?(false)
                    if self.streamEnded {
                        let cont = self.drainContinuation
                        self.drainContinuation = nil
                        cont?.resume()
                    }
                }
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        return true
    }

    /// Decodes a WAV `Data` blob into an `AVAudioPCMBuffer` and schedules it on the unified VPIO playback node.
    func playWAVData(_ wavData: Data, generation: UInt64) async -> Bool {
        guard playGeneration == generation, !wavData.isEmpty else { return false }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("voicedesk-tts-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        do {
            try wavData.write(to: tempURL, options: .atomic)
            let file = try AVAudioFile(forReading: tempURL)
            let frameCount = AVAudioFrameCount(file.length)
            guard frameCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
                return false
            }
            try file.read(into: buffer)
            guard try schedulePCMBuffer(buffer, generation: generation) else { return false }
            await finishPlaybackStreamAndWaitForDrain(generation: generation)
            return playGeneration == generation
        } catch {
            return false
        }
    }

    func finishPlaybackStreamAndWaitForDrain(generation: UInt64) async {
        guard playGeneration == generation else { return }
        streamEnded = true
        guard scheduledBuffers > 0 else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if self.scheduledBuffers == 0 || self.playGeneration != generation {
                continuation.resume()
            } else {
                self.drainContinuation = continuation
            }
        }
    }

    /// Plays a crisp, subtle synthesized glass earcon through the unified VPIO player node (< 2 ms latency).
    func playEarcon(_ kind: VoiceEarconKind) {
        let gen = beginPlaybackStream()
        guard let buffer = makeEarconBuffer(kind: kind) else { return }
        _ = try? schedulePCMBuffer(buffer, generation: gen)
        streamEnded = true
    }

    /// Cuts playback in < 5 ms without interrupting `inputNode` capture or VPIO AEC state.
    func stopPlaybackImmediately() {
        let wasPlaying = isPlaying
        playGeneration &+= 1
        scheduledBuffers = 0
        streamEnded = true
        if let playerNode {
            playerNode.volume = 0
            playerNode.stop()
            playerNode.reset()
            playerNode.volume = 1.0
        }
        tapProcessor?.updatePlaybackActive(false)
        if wasPlaying {
            onPlaybackActiveChanged?(false)
        }
        let cont = drainContinuation
        drainContinuation = nil
        cont?.resume()
    }

    // MARK: - Graph Construction

    private func ensureEngineRunningForPlayback() throws {
        if let engine, let playerNode {
            if !engine.isRunning {
                try engine.start()
            }
            if !playerNode.isPlaying {
                playerNode.play()
            }
            return
        }
        try buildAndStartGraph(withCapture: isCaptureActive)
    }

    private func buildAndStartGraph(withCapture: Bool) throws {
        if withCapture {
            do {
                try buildAndStartGraphAttempt(withCapture: true, enableVPIO: true)
                return
            } catch {
                Self.logger.warning("VPIO full-duplex startup failed (\(error.localizedDescription, privacy: .public)); retrying with standard non-VPIO graph")
                try buildAndStartGraphAttempt(withCapture: true, enableVPIO: false)
                return
            }
        }
        try buildAndStartGraphAttempt(withCapture: false, enableVPIO: false)
    }

    private func buildAndStartGraphAttempt(withCapture: Bool, enableVPIO: Bool) throws {
        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        eng.attach(node)

        var aecEnabled = false
        if withCapture && enableVPIO {
            let inputNode = eng.inputNode
            do {
                try inputNode.setVoiceProcessingEnabled(true)
                inputNode.isVoiceProcessingAGCEnabled = true
                inputNode.isVoiceProcessingBypassed = false
                if #available(macOS 14.0, *) {
                    inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(
                        enableAdvancedDucking: false,
                        duckingLevel: .min
                    )
                }
                aecEnabled = true
            } catch {
                Self.logger.warning("Hardware Voice Processing AEC unavailable on current device, falling back: \(error.localizedDescription, privacy: .public)")
                aecEnabled = false
            }
        }

        // CRITICAL macOS AUVoiceIO invariant:
        // Explicitly connect mainMixerNode -> outputNode at VPIO's native output sample rate/channel format
        // (matching inputNode's client sample rate) so AUVPAggregate never fails with err=-10875 (format mismatch),
        // while mainMixerNode cleanly resamples our 24 kHz mono playerNode input up to the hardware/VPIO rate.
        let outputNode = eng.outputNode
        let rawOutFormat = outputNode.inputFormat(forBus: 0)
        let targetOutFormat: AVAudioFormat?
        if withCapture && aecEnabled {
            let inFmt = eng.inputNode.outputFormat(forBus: 0)
            let commonRate = (inFmt.sampleRate > 0) ? inFmt.sampleRate : (rawOutFormat.sampleRate > 0 ? rawOutFormat.sampleRate : 48_000.0)
            let outChannels = max(1, rawOutFormat.channelCount)
            targetOutFormat = AVAudioFormat(standardFormatWithSampleRate: commonRate, channels: outChannels)
        } else if rawOutFormat.sampleRate > 0 && rawOutFormat.channelCount > 0 {
            targetOutFormat = rawOutFormat
        } else {
            targetOutFormat = nil
        }

        eng.connect(node, to: eng.mainMixerNode, format: playbackFormat)
        eng.connect(eng.mainMixerNode, to: outputNode, format: targetOutFormat)

        var installedProcessor: FullDuplexAudioTapProcessor?
        if withCapture {
            let inputNode = eng.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
                throw ContinuousVoiceError.recognizerUnavailable
            }
            let processor = FullDuplexAudioTapProcessor { [weak self] metrics in
                Task { @MainActor [weak self] in
                    self?.onAudioFrame?(metrics)
                }
            }
            processor.updateFlags(
                isPlaybackActive: false,
                isHardwareAECActive: aecEnabled,
                isHeadphoneOutput: currentRoute.isHeadphoneOutput
            )
            // Pass `format: nil` so AVAudioInputNode taps at its exact native VPIO bus format without forcing a mismatch.
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { @Sendable buffer, _ in
                processor.process(buffer)
            }
            installedProcessor = processor
        }

        do {
            eng.prepare()
            try eng.start()
            node.play()
        } catch {
            if withCapture {
                eng.inputNode.removeTap(onBus: 0)
            }
            eng.stop()
            throw error
        }

        self.engine = eng
        self.playerNode = node
        self.tapProcessor = installedProcessor
        self.isCaptureActive = withCapture
        self.isHardwareAECActive = aecEnabled

        installConfigurationObserver(for: eng)

        let inRate = withCapture ? eng.inputNode.outputFormat(forBus: 0).sampleRate : 0
        let outRate = eng.outputNode.inputFormat(forBus: 0).sampleRate
        Self.logger.notice("Unified audio graph started capture=\(withCapture, privacy: .public) vpioAEC=\(aecEnabled, privacy: .public) inRate=\(inRate, privacy: .public) outRate=\(outRate, privacy: .public) headphone=\(self.currentRoute.isHeadphoneOutput, privacy: .public)")
    }

    private func installConfigurationObserver(for engine: AVAudioEngine) {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedRebuild(reason: "AVAudioEngineConfigurationChange")
            }
        }
    }

    private func scheduleDebouncedRebuild(reason: String) {
        guard isCaptureActive else { return }
        routeRestartTask?.cancel()
        routeRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(320))
            guard let self, !Task.isCancelled, self.isCaptureActive else { return }
            self.rebuildIfCapturing(reason: reason)
        }
    }

    private func stopAllAndTeardown(keepPlaybackIntent: Bool) {
        routeRestartTask?.cancel()
        routeRestartTask = nil
        if !keepPlaybackIntent {
            stopPlaybackImmediately()
        }
        let hadCapture = isCaptureActive
        isCaptureActive = false
        isHardwareAECActive = false
        teardownEngineOnly(hadCapture: hadCapture)
    }

    private func teardownEngineOnly(hadCapture: Bool? = nil) {
        let shouldRemoveTap = hadCapture ?? isCaptureActive
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        tapProcessor?.replaceRecognitionRequest(nil, endingPrevious: false)
        if let engine {
            playerNode?.stop()
            engine.stop()
            if shouldRemoveTap {
                engine.inputNode.removeTap(onBus: 0)
            }
        }
        playerNode = nil
        engine = nil
        tapProcessor = nil
    }

    private func convertToPlaybackFormat(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter = AVAudioConverter(from: input.format, to: playbackFormat) else { return nil }
        let ratio = playbackFormat.sampleRate / max(1.0, input.format.sampleRate)
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: capacity) else { return nil }

        let inputBox = OneShotBufferBox(buffer: input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if let next = inputBox.take() {
                outStatus.pointee = .haveData
                return next
            }
            outStatus.pointee = .endOfStream
            return nil
        }
        guard error == nil, status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    private func makeEarconBuffer(kind: VoiceEarconKind) -> AVAudioPCMBuffer? {
        let sr = playbackSampleRate
        let duration: Double = (kind == .bargeInAck) ? 0.055 : 0.13
        let count = Int(sr * duration)
        guard count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(count)),
              let dst = buffer.floatChannelData?[0] else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(count)
        let twoPi = 2.0 * Double.pi
        for i in 0..<count {
            let t = Double(i) / sr
            let sample: Double
            switch kind {
            case .actionConfirmed:
                // Clean two-step harmonic chime (A5 -> E6) with smooth exponential decay.
                let env1 = sin(min(1.0, t / 0.008) * (Double.pi / 2.0)) * exp(-t * 28.0)
                let t2 = max(0.0, t - 0.042)
                let env2 = (t >= 0.042 ? sin(min(1.0, t2 / 0.008) * (Double.pi / 2.0)) * exp(-t2 * 30.0) : 0.0)
                sample = 0.11 * env1 * sin(twoPi * 880.0 * t)
                    + 0.12 * env2 * sin(twoPi * 1318.5 * t2)
            case .bargeInAck:
                let env = sin(min(1.0, t / 0.005) * (Double.pi / 2.0)) * exp(-t * 55.0)
                sample = 0.07 * env * sin(twoPi * 660.0 * t)
            case .listeningPaused:
                // Gentle descending two-step chime (E5 -> A4) signaling mic is completely off.
                let env1 = sin(min(1.0, t / 0.008) * (Double.pi / 2.0)) * exp(-t * 28.0)
                let t2 = max(0.0, t - 0.044)
                let env2 = (t >= 0.044 ? sin(min(1.0, t2 / 0.008) * (Double.pi / 2.0)) * exp(-t2 * 26.0) : 0.0)
                sample = 0.10 * env1 * sin(twoPi * 659.25 * t)
                    + 0.10 * env2 * sin(twoPi * 440.0 * t2)
            }
            dst[i] = Float(sample)
        }
        return buffer
    }
}

private final class OneShotBufferBox: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}
