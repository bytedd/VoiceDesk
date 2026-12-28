import AVFoundation
import AppKit
import Observation
import Speech
import SwiftUI
import VoiceDeskCore

@MainActor
@Observable
final class VoiceDeskViewModel {
    var capabilities: SpeechCapabilityReport = SpeechEngine.probeCapabilities(localeId: "zh-CN")
    var axTrusted: Bool = AXProbe.isAccessibilityTrusted()
    var isHoldingToTalk: Bool = false
    var partialPreviewText: String = ""
    var confirmedText: String = ""
    var textFallbackDraft: String = ""
    var selectedSessionId: String = ""
    var bridgeConnected: Bool = false
    var statusBanner: String = "待命 · 仅本地离线识别（zh-CN），未绑定宿主桥接前仅预览手动提交"
    var gateSnapshot: GateSnapshot

    @ObservationIgnored let gate = CancellationGate()
    @ObservationIgnored private let dualEsc: DualEscDetector
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var keyMonitor: Any?

    init() {
        self.dualEsc = DualEscDetector(gate: gate, maxIntervalMs: 400)
        self.gateSnapshot = gate.snapshot()
    }

    func refreshPermissions() {
        capabilities = SpeechEngine.probeCapabilities(localeId: "zh-CN")
        axTrusted = AXProbe.isAccessibilityTrusted()
        gateSnapshot = gate.snapshot()
    }

    func installLocalEscMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Esc
                let ts = DispatchTime.now().uptimeNanoseconds
                MainActor.assumeIsolated {
                    self?.handleEscPress(at: ts)
                }
            }
            return event
        }
    }

    func removeLocalEscMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    func handleEscPress(at uptimeNs: UInt64) {
        let res = dualEsc.recordEscPress(at: uptimeNs)
        if res.triggered {
            cancelRecordingIfActive()
            gateSnapshot = gate.snapshot()
            let ms = Double(res.closeLatencyNs ?? 0) / 1_000_000.0
            statusBanner = String(format: "已触发双 Esc 本地急停（闸门关闭 %.3f ms，代次 #%llu）", ms, gateSnapshot.generation)
        }
    }

    func triggerImmediateStop(reason: StopReason = .userStopButton) {
        let res = gate.trip(reason: reason)
        cancelRecordingIfActive()
        gateSnapshot = gate.snapshot()
        let ms = Double(res.closeLatencyNs) / 1_000_000.0
        statusBanner = String(format: "本地急停已生效（%.3f ms，代次 #%llu）· 不经模型直接截断派发", ms, gateSnapshot.generation)
    }

    func requestPermissions() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        _ = await SpeechEngine.requestSpeechAuthorization()
        refreshPermissions()
    }

    /// Push-to-talk press: FIRST pause dispatch gate immediately (Section 2: "按下先暂停派发，不等转写"), then start on-device ASR.
    func beginPushToTalk() {
        guard !isHoldingToTalk else { return }
        _ = gate.trip(reason: .pushToTalkInterrupt)
        gateSnapshot = gate.snapshot()
        refreshPermissions()

        guard capabilities.authorizationStatus == "authorized",
              capabilities.microphoneAuthorizationStatus == "authorized" else {
            statusBanner = "ASR_UNAVAILABLE：缺少麦克风或语音识别授权，已退回文字模式（绝不切云端）"
            return
        }
        guard capabilities.isAvailable, capabilities.supportsOnDeviceRecognition,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              recognizer.supportsOnDeviceRecognition else {
            statusBanner = "ASR_UNAVAILABLE：设备端 zh-CN 离线识别不可用，已退回文字模式（绝不切云端）"
            return
        }

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true

        // SFSpeechAudioBufferRecognitionRequest.append(_:) is documented by Apple for realtime AVAudioNodeTapBlock forwarding,
        // while Speech.framework headers lack a Sendable annotation on the Objective-C request class.
        final class AudioBufferTapForwarder: @unchecked Sendable {
            let request: SFSpeechAudioBufferRecognitionRequest
            init(_ request: SFSpeechAudioBufferRecognitionRequest) { self.request = request }
            func append(_ buffer: AVAudioPCMBuffer) { request.append(buffer) }
        }
        let tapForwarder = AudioBufferTapForwarder(request)
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in
            tapForwarder.append(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            statusBanner = "ASR_UNAVAILABLE：音频引擎启动失败（\(error.localizedDescription)），保留文字模式"
            return
        }

        self.audioEngine = engine
        self.recognitionRequest = request
        self.partialPreviewText = ""
        self.isHoldingToTalk = true
        self.statusBanner = "正在录音（仅本机离线识别，部分结果仅预览、不触发动作）…"

        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errDesc = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let text, !text.isEmpty {
                    if LocalStopPhraseMatcher.isStopCommand(text) {
                        self.triggerImmediateStop(reason: .voiceStopKeyword)
                        return
                    }
                    let resolved = SpeechEngine.resolveSelfCorrection(text)
                    self.partialPreviewText = resolved
                    if isFinal {
                        self.confirmedText = resolved
                        self.teardownAudio(cancelTask: false)
                        self.statusBanner = self.bridgeConnected
                            ? "最终文本已确认，准备投递至绑定会话 \(self.selectedSessionId)"
                            : "最终文本已生成（未启用语音直达桥接：请核对后手动提交，不自动写剪贴板、不模拟回车）"
                    }
                }
                if let errDesc, !isFinal {
                    self.teardownAudio(cancelTask: true)
                    self.statusBanner = "识别中断（\(errDesc)）· 已停止并保留文字模式"
                }
            }
        }
    }

    func finishPushToTalk() {
        guard isHoldingToTalk else { return }
        isHoldingToTalk = false
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        statusBanner = "已松开，正在完成本地离线转写收尾…"
    }

    func cancelRecordingIfActive() {
        guard isHoldingToTalk || recognitionTask != nil || audioEngine != nil else { return }
        partialPreviewText = ""
        teardownAudio(cancelTask: true)
    }

    private func teardownAudio(cancelTask: Bool) {
        isHoldingToTalk = false
        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        if cancelTask {
            recognitionTask?.cancel()
        }
        recognitionTask = nil
    }
}

struct VoiceDeskGUIApp: App {
    @State private var model = VoiceDeskViewModel()

    var body: some Scene {
        Window("VoiceDesk · Skydive Lite Phase 0", id: "main") {
            VoiceDeskRootView(model: model)
                .frame(minWidth: 540, minHeight: 440)
                .onAppear {
                    model.refreshPermissions()
                    model.installLocalEscMonitor()
                }
                .onDisappear {
                    model.cancelRecordingIfActive()
                    model.removeLocalEscMonitor()
                }
        }
    }
}

struct VoiceDeskRootView: View {
    @Bindable var model: VoiceDeskViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("VoiceDesk · Skydive Lite v0.4")
                        .font(.headline)
                    Text(model.statusBanner)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(role: .destructive) {
                    model.triggerImmediateStop(reason: .userStopButton)
                } label: {
                    Label("急停 (双 Esc)", systemImage: "stop.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }

            GroupBox("1. 本机权限与离线边界（按需核验，绝不伪报可用）") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 16) {
                        statusPill("离线 zh-CN", ok: model.capabilities.supportsOnDeviceRecognition && model.capabilities.isAvailable)
                        statusPill("语音权限: \(model.capabilities.authorizationStatus)", ok: model.capabilities.authorizationStatus == "authorized")
                        statusPill("麦克风: \(model.capabilities.microphoneAuthorizationStatus)", ok: model.capabilities.microphoneAuthorizationStatus == "authorized")
                        statusPill("辅助功能 AX", ok: model.axTrusted)
                    }
                    HStack(spacing: 12) {
                        Button("请求麦克风与离线语音权限") {
                            Task { await model.requestPermissions() }
                        }
                        Button("刷新状态") {
                            model.refreshPermissions()
                        }
                        Text("取消代次 #\(model.gateSnapshot.generation) · 派发闸门: \(model.gateSnapshot.isDispatchOpen ? "开启" : "已关闭")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(4)
            }

            GroupBox("2. DSH 会话绑定与入口状态") {
                HStack(spacing: 12) {
                    TextField("目标 DSH Session ID（须显式绑定）", text: $model.selectedSessionId)
                        .textFieldStyle(.roundedBorder)
                    Text(model.bridgeConnected ? "语音直达：已就绪" : "语音直达：未实现/未连接桥接（仅预览）")
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(model.bridgeConnected ? Color.green.opacity(0.15) : Color.orange.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .padding(4)
            }

            GroupBox("3. 按住说话（松开确认，纠错自动丢弃旧草稿）与文字降级") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Button(model.isHoldingToTalk ? "松开结束输入" : "按住开始离线听写") {
                            if model.isHoldingToTalk {
                                model.finishPushToTalk()
                            } else {
                                model.beginPushToTalk()
                            }
                        }
                        .buttonStyle(.borderedProminent)

                        if model.isHoldingToTalk {
                            Button("取消并丢弃音频") {
                                model.cancelRecordingIfActive()
                                model.statusBanner = "已取消本次语音输入并丢弃音频"
                            }
                        }
                    }

                    LabeledContent("部分结果预览:") {
                        Text(model.partialPreviewText.isEmpty ? "（无）" : model.partialPreviewText)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("最终确认文本:") {
                        Text(model.confirmedText.isEmpty ? "（尚未生成）" : model.confirmedText)
                            .textSelection(.enabled)
                    }
                    HStack {
                        TextField("文字降级输入（离线识别不可用时保留文字模式）", text: $model.textFallbackDraft)
                            .textFieldStyle(.roundedBorder)
                        Button("设为待提交文本") {
                            let trimmed = model.textFallbackDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                model.confirmedText = trimmed
                            }
                        }
                    }
                }
                .padding(4)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    @ViewBuilder
    private func statusPill(_ label: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(ok ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(label)
                .font(.caption)
        }
    }
}
