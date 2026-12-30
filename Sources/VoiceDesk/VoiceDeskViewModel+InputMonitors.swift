import AVFoundation
import AppKit
import Speech
import VoiceDeskCore

/// Thread-safe PCM accumulator for local `sherpa-onnx` recording (resampled to 16kHz mono float).
final class SherpaPCMRecorderBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples16k: [Float] = []

    func append(buffer: AVAudioPCMBuffer, inputSampleRate: Double) -> Double {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }

        var sum: Float = 0
        for i in 0..<frameLength {
            let s = channelData[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(frameLength))
        let level = min(1.0, max(0.0, Double(rms) * 8.0))

        let ratio = max(1.0, inputSampleRate / 16_000.0)
        var resampled: [Float] = []
        resampled.reserveCapacity(Int(Double(frameLength) / ratio) + 1)
        var pos = 0.0
        while Int(pos) < frameLength {
            resampled.append(channelData[Int(pos)])
            pos += ratio
        }

        lock.lock()
        if samples16k.count < 16_000 * 60 {
            samples16k.append(contentsOf: resampled)
        }
        lock.unlock()
        return level
    }

    func drainSamples() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let copy = samples16k
        samples16k.removeAll(keepingCapacity: false)
        return copy
    }
}

@MainActor
extension VoiceDeskViewModel {
    // MARK: - Global Hotkey, Esc Cancel, Dual-Esc & Human Takeover Monitors

    func installMonitors() {
        removeMonitors()

        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let ts = DispatchTime.now().uptimeNanoseconds
            let keyCode = event.keyCode
            let isRepeat = event.isARepeat
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isServiceEnabled else { return false }
                if self.isRecordingHotkey { return false }
                if keyCode == 53 {
                    return self.handleEscPress(at: ts)
                }
                if self.isContinuousSessionActive, !isRepeat,
                   keyCode == 2,
                   event.modifierFlags.intersection([.option, .control, .command, .shift]) == [.command] {
                    self.toggleContinuousComposer()
                    return true
                }
                if self.continuousVoiceEnabled, !isRepeat, self.activeHotkeyShortcut.matches(event: event) {
                    self.hotkeyCurrentlyHeld = false
                    self.toggleContinuousSessionFromShortcut()
                    return true
                }
                if !isRepeat && self.activeHotkeyShortcut.matches(event: event) && !self.hotkeyCurrentlyHeld {
                    self.hotkeyCurrentlyHeld = true
                    self.beginPushToTalk(handsFree: false)
                    return true
                }
                return false
            }
            return consumed ? nil : event
        }

        localKeyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            let keyCode = event.keyCode
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld, keyCode == self.activeHotkeyShortcut.keyCode else { return }
                self.hotkeyCurrentlyHeld = false
                self.handlePushToTalkRelease()
            }
            return event
        }

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld else { return }
                let relevant = event.modifierFlags.intersection([.option, .control, .command, .shift])
                if !relevant.contains(self.activeHotkeyShortcut.modifierFlags) {
                    self.hotkeyCurrentlyHeld = false
                    self.handlePushToTalkRelease()
                }
            }
            return event
        }

        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let ts = DispatchTime.now().uptimeNanoseconds
            let keyCode = event.keyCode
            let isRepeat = event.isARepeat
            MainActor.assumeIsolated {
                guard let self, self.isServiceEnabled else { return }
                if self.isRecordingHotkey { return }
                if keyCode == 53 {
                    _ = self.handleEscPress(at: ts)
                    return
                }
                if self.isContinuousSessionActive, !isRepeat,
                   keyCode == 2,
                   event.modifierFlags.intersection([.option, .control, .command, .shift]) == [.control, .option] {
                    self.toggleContinuousComposer()
                    return
                }
                if !isRepeat && self.activeHotkeyShortcut.matches(event: event) && !self.hotkeyCurrentlyHeld {
                    if self.continuousVoiceEnabled {
                        self.toggleContinuousSessionFromShortcut()
                        return
                    }
                    self.hotkeyCurrentlyHeld = true
                    self.beginPushToTalk(handsFree: false)
                    return
                }
                // Human keyboard takeover during active execution: in Skydive mode, stop ONLY the action and keep mic listening!
                if self.isContinuousToolExecuting {
                    self.interruptCurrentWorkKeepingSession(reason: .humanInputTakeover)
                } else if case .executing = self.capsuleState {
                    self.triggerImmediateStop(reason: .humanInputTakeover, showHUD: true)
                }
            }
        }

        globalKeyUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyUp) { [weak self] event in
            let keyCode = event.keyCode
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld, keyCode == self.activeHotkeyShortcut.keyCode else { return }
                self.hotkeyCurrentlyHeld = false
                self.handlePushToTalkRelease()
            }
        }

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.hotkeyCurrentlyHeld else { return }
                let relevant = event.modifierFlags.intersection([.option, .control, .command, .shift])
                if !relevant.contains(self.activeHotkeyShortcut.modifierFlags) {
                    self.hotkeyCurrentlyHeld = false
                    self.handlePushToTalkRelease()
                }
            }
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .mouseMoved]) { [weak self] event in
            let evType = event.type
            let isSynthetic = (event.cgEvent?.getIntegerValueField(.eventSourceUserData) == SyntheticEventTag.userDataMagic)
            MainActor.assumeIsolated {
                guard let self, self.isServiceEnabled else { return }
                if isSynthetic {
                    // Ignore VoiceDesk's own synthetic CGEvent clicks/scrolls so Phase 2/3 actions don't self-interrupt.
                    self.lastMouseLocation = NSEvent.mouseLocation
                    return
                }
                if case .listening = self.capsuleState {
                    self.isHoveringCancelZone = self.capsuleController.isMouseInCancelZone()
                    let loc = NSEvent.mouseLocation
                    if self.isContinuousSessionActive, self.isContinuousToolExecuting {
                        if let frame = self.capsuleController.currentFrame, frame.contains(loc) {
                            self.lastMouseLocation = loc
                            return
                        }
                        if evType == .leftMouseDown || evType == .rightMouseDown {
                            self.interruptCurrentWorkKeepingSession(reason: .humanInputTakeover)
                            return
                        }
                        if evType == .mouseMoved {
                            if let prev = self.lastMouseLocation {
                                if hypot(loc.x - prev.x, loc.y - prev.y) > 45.0 {
                                    self.lastMouseLocation = loc
                                    self.interruptCurrentWorkKeepingSession(reason: .humanInputTakeover)
                                }
                            } else {
                                self.lastMouseLocation = loc
                            }
                        }
                    } else {
                        self.lastMouseLocation = loc
                    }
                    return
                }
                let loc = NSEvent.mouseLocation
                // Dismiss transient toast capsules immediately when the user clicks anywhere outside them.
                if evType == .leftMouseDown || evType == .rightMouseDown {
                    switch self.capsuleState {
                    case .interrupted, .completed:
                        if let frame = self.capsuleController.currentFrame, !frame.contains(loc) {
                            self.transitionToIdle()
                        }
                        return
                    default:
                        break
                    }
                }
                // Human mouse takeover during active execution: click anywhere outside the capsule, or large mouse movement (> 45pt).
                guard case .executing = self.capsuleState else {
                    self.lastMouseLocation = loc
                    return
                }
                if let frame = self.capsuleController.currentFrame, frame.contains(loc) {
                    return // Clicking Stop inside capsule is handled by the button itself.
                }
                if evType == .leftMouseDown || evType == .rightMouseDown {
                    self.triggerImmediateStop(reason: .humanInputTakeover, showHUD: true)
                    return
                }
                if evType == .mouseMoved {
                    if let prev = self.lastMouseLocation {
                        let dist = hypot(loc.x - prev.x, loc.y - prev.y)
                        if dist > 45.0 {
                            self.lastMouseLocation = loc
                            self.triggerImmediateStop(reason: .humanInputTakeover, showHUD: true)
                        }
                    } else {
                        self.lastMouseLocation = loc
                    }
                }
            }
        }
    }

    func removeMonitors() {
        if let m = localKeyDownMonitor { NSEvent.removeMonitor(m); localKeyDownMonitor = nil }
        if let m = localKeyUpMonitor { NSEvent.removeMonitor(m); localKeyUpMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let m = globalKeyDownMonitor { NSEvent.removeMonitor(m); globalKeyDownMonitor = nil }
        if let m = globalKeyUpMonitor { NSEvent.removeMonitor(m); globalKeyUpMonitor = nil }
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }
        cancelHotkeyRecording()
        hotkeyCurrentlyHeld = false
    }

    @discardableResult
    func handleEscPress(at uptimeNs: UInt64) -> Bool {
        if isContinuousSessionActive {
            // 1. Collapse inline typing bar if expanded.
            if isContinuousComposerExpanded {
                isContinuousComposerExpanded = false
                continuousComposerText = ""
                syncCapsuleUI()
                return true
            }
            // 2. Discard current half-spoken draft utterance without closing mic.
            if !partialPreviewText.isEmpty {
                continuousVoiceController.discardCurrentUtterance()
                partialPreviewText = ""
                isUserSpeakingContinuousUtterance = false
                continuousTransientStatus = "已取消当前半句 · 继续聆听中"
                return true
            }
            // 3. Stop active desktop action, confirmation, TTS playback, or running generation WITHOUT closing mic.
            if pendingConfirmation != nil || isContinuousToolExecuting || isTargetSessionBusy || isAssistantSpeaking {
                interruptCurrentWorkKeepingSession(reason: .dualEsc)
                return true
            }
            // 4. When quietly listening in background, never hijack Esc from the user's frontmost app (e.g. Vim/VS Code/Chrome).
            return false
        }
        // Single Esc while listening immediately discards audio and hides capsule (Spec Section 3).
        if case .listening = capsuleState {
            hotkeyCurrentlyHeld = false
            cancelRecordingIfActive()
            transitionToIdle()
            return true
        }
        if case .fallbackInput = capsuleState {
            fallbackDraftText = ""
            transitionToIdle()
            return true
        }
        if case .interrupted = capsuleState {
            transitionToIdle()
            return true
        }
        if case .completed = capsuleState {
            transitionToIdle()
            return true
        }
        // Double Esc within 300ms during thinking/executing/awaitingConfirmation immediately trips gate (Spec Section 5).
        let res = dualEsc.recordEscPress(at: uptimeNs)
        if res.triggered {
            triggerImmediateStop(reason: .dualEsc, showHUD: true)
            return true
        }
        return false
    }

    /// Stops any active desktop action, confirmation, TTS speech, and DSH turn while keeping Skydive continuous listening hot.
    func interruptCurrentWorkKeepingSession(reason: StopReason) {
        guard isContinuousSessionActive else {
            triggerImmediateStop(reason: reason, showHUD: true)
            return
        }
        let sessionToCancel: String?
        let shouldCancelBridge: Bool
        if followActiveDshSession {
            sessionToCancel = continuousSessionId
            shouldCancelBridge = true
        } else {
            // Dedicated mode: ONLY cancel VoiceDesk's own session, never wildcard-cancel running coding tasks.
            sessionToCancel = continuousSessionId ?? dedicatedSessionTracker.sessionId
            shouldCancelBridge = (sessionToCancel != nil)
        }
        userExplicitlyStoppedGate = true
        dshTurnWatchdog.clear()
        _ = sessionFSM.triggerExplicitStop()
        activeFastBrainTurnTask?.cancel()
        activeFastBrainTurnTask = nil
        isFastBrainThinking = false
        assistantSpeaker.stopImmediately()
        speechSegmenter.reset()
        _ = gate.trip(reason: reason)
        leaseActive = false
        leaseAllowedWindowIds.removeAll()
        pendingConfirmation = nil
        heartbeatTask?.cancel()
        isContinuousToolExecuting = false
        isTargetSessionBusy = false
        highlightOverlay.hide()
        annotationOverlay.hide()
        lastAnnotationTimestamp = 0
        assistantReplyPreview = ""
        recordDiagnostic(.stopCommand, summary: "已打断当前动作并重新开始监听", detail: reason.rawValue)
        sendRemoteStop(reason: reason, cancelBridgeSession: shouldCancelBridge, sessionId: sessionToCancel)

        switch reason {
        case .humanInputTakeover:
            continuousTransientStatus = "已打断（键鼠接管）· 重新监听中"
        case .voiceStopKeyword:
            continuousTransientStatus = "已打断 · 重新监听中"
        case .dualEsc:
            continuousTransientStatus = "已按 Esc 打断 · 重新监听中"
        default:
            continuousTransientStatus = "已打断 · 重新监听中"
        }
        capsuleState = .listening(handsFree: true)
        syncCapsuleUI()
        scheduleCapsuleAutoCollapse(afterSeconds: 2.2)
    }

    func triggerImmediateStop(reason: StopReason = .userStopButton, showHUD: Bool = true) {
        let sessionToCancel: String?
        let shouldCancelBridge: Bool
        if followActiveDshSession {
            sessionToCancel = isContinuousSessionActive ? continuousSessionId : nil
            shouldCancelBridge = true
        } else {
            // Dedicated mode: ONLY cancel VoiceDesk's own dedicated session; never wildcard-cancel background DSH coding sessions.
            sessionToCancel = continuousSessionId ?? dedicatedSessionTracker.sessionId
            shouldCancelBridge = (sessionToCancel != nil)
        }
        assistantSpeaker.stopImmediately()
        speechSegmenter.reset()
        stopContinuousSession(resetHUD: false)
        _ = gate.trip(reason: reason)
        cancelRecordingIfActive()
        leaseActive = false
        pendingConfirmation = nil
        heartbeatTask?.cancel()
        highlightOverlay.hide()
        annotationOverlay.hide()
        lastAnnotationTimestamp = 0
        sendRemoteStop(reason: reason, cancelBridgeSession: shouldCancelBridge, sessionId: sessionToCancel)

        if showHUD {
            let text: String
            switch reason {
            case .humanInputTakeover: text = "已由用户接管暂停"
            case .dualEsc: text = "已双 Esc 中断执行"
            case .voiceStopKeyword: text = "已语音「停」中断"
            default: text = "已停止执行"
            }
            capsuleState = .interrupted(reason: text, isWarning: false)
            syncCapsuleUI()
        }
    }

    func sendRemoteStop(
        reason: StopReason,
        cancelBridgeSession: Bool,
        sessionId: String? = nil
    ) {
        let cPath = controlSocketPath
        let client = activeBridgeClient()
        let coord = controlCoordinator
        Task.detached {
            _ = try? coord.send(ControlCommand(op: "cancel", reason: reason), socketPath: cPath)
            if cancelBridgeSession {
                _ = try? client.cancelSession(sessionId: sessionId)
            }
        }
    }

    // MARK: - Phase 2 Confirmation Actions

    func approvePendingConfirmation() async {
        guard let req = pendingConfirmation else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)

        // Restore focus to the authorized target window BEFORE approving so PlanExecutor's `isWindowFocused` never deadlocks!
        let targetPid: pid_t? = req.targetOwnerPid ?? previousFrontmostAppBeforeConfirmation?.processIdentifier
        let targetApp: NSRunningApplication? = targetPid.flatMap { NSRunningApplication(processIdentifier: $0) }
            ?? previousFrontmostAppBeforeConfirmation
        previousFrontmostAppBeforeConfirmation = nil

        // Drop key focus from VoiceDesk's confirmation panel first.
        pendingConfirmation = nil
        capsuleState = isContinuousSessionActive
            ? .listening(handsFree: true)
            : .executing(summary: "正在恢复窗口焦点并执行…")
        syncCapsuleUI()

        if let targetApp, !targetApp.isTerminated, targetApp.processIdentifier != getpid() {
            let pid = targetApp.processIdentifier
            _ = targetApp.activate(options: [.activateAllWindows])
            if let winId = req.targetWindowId {
                let appEl = AXUIElementCreateApplication(pid)
                var winsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
                   let wins = winsRef as? [AXUIElement],
                   let firstWin = wins.first {
                    _ = winId
                    _ = AXUIElementPerformAction(firstWin, kAXRaiseAction as CFString)
                    _ = AXUIElementSetAttributeValue(firstWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                }
            }
            for _ in 0..<8 {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            recordDiagnostic(.focus, summary: "确认前已恢复目标窗口焦点", detail: targetApp.localizedName ?? "pid=\(pid)")
        }

        let cPath = controlSocketPath
        let coord = controlCoordinator
        do {
            let reply = try await Task.detached {
                try coord.send(ControlCommand(
                    op: "approve_confirmation",
                    confirmationId: req.confirmationId,
                    planHash: req.planHash
                ), socketPath: cPath)
            }.value
            pendingConfirmation = reply.pendingConfirmation
            if reply.ok {
                capsuleState = isContinuousSessionActive
                    ? .listening(handsFree: true)
                    : .executing(summary: "正在执行已确认动作…")
                syncCapsuleUI()
            } else {
                capsuleState = .interrupted(reason: "目标窗口已变化，确认已失效，请重来", isWarning: true)
                syncCapsuleUI()
            }
        } catch {
            pendingConfirmation = nil
            capsuleState = .interrupted(reason: "MCP 连接已断开", isWarning: true)
            syncCapsuleUI()
        }
    }

    func rejectPendingConfirmation() async {
        guard let req = pendingConfirmation else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        let cPath = controlSocketPath
        let coord = controlCoordinator
        do {
            let reply = try await Task.detached {
                try coord.send(ControlCommand(
                    op: "reject_confirmation",
                    confirmationId: req.confirmationId
                ), socketPath: cPath)
            }.value
            pendingConfirmation = reply.pendingConfirmation
        } catch {
            pendingConfirmation = nil
        }
        if isContinuousSessionActive {
            continuousTransientStatus = "已取消该高危操作 · 继续聆听中"
            capsuleState = .listening(handsFree: true)
            syncCapsuleUI()
            return
        }
        capsuleState = .interrupted(reason: "已取消该高危操作", isWarning: false)
        syncCapsuleUI()
    }

    // MARK: - Push-to-Talk Local Speech (zh-CN, Strictly On-Device)

    func triggerSpeakFromMenuBar() {
        if !isServiceEnabled {
            startService(userInitiated: true)
            return
        }
        if continuousVoiceEnabled {
            pauseService(reason: "菜单栏暂停", playEarcon: false)
            return
        }
        if isHoldingToTalk {
            finishPushToTalk()
        } else {
            beginPushToTalk(handsFree: true)
        }
    }

    func beginPushToTalk(handsFree: Bool = false) {
        guard isServiceEnabled, !isHoldingToTalk else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        cancelAutoHide()

        // Pressing talk key immediately pauses any in-flight MCP dispatch (Spec Section 5).
        _ = gate.trip(reason: .pushToTalkInterrupt)
        leaseActive = false
        leaseAllowedWindowIds.removeAll()
        heartbeatTask?.cancel()
        let cPath = controlSocketPath
        let coord = controlCoordinator
        Task.detached {
            _ = try? coord.send(ControlCommand(op: "pause_ptt", reason: .pushToTalkInterrupt), socketPath: cPath)
        }

        // Avoid blocking main thread on hotkey press when permissions are already cached as ready.
        if !isSpeechReady {
            refreshPermissions()
        } else {
            refreshPermissionsAsync()
        }

        if selectedEngine == .sherpaOnnx {
            beginSherpaRecording(handsFree: handsFree)
            return
        }

        if capabilities.authorizationStatus == "notDetermined"
            || capabilities.microphoneAuthorizationStatus == "notDetermined" {
            Task { await requestPermissions() }
            capsuleState = .interrupted(reason: "请先授予麦克风与语音识别权限", isWarning: true)
            syncCapsuleUI()
            return
        }

        guard capabilities.authorizationStatus == "authorized",
              capabilities.microphoneAuthorizationStatus == "authorized" else {
            capsuleState = .fallbackInput(reason: "缺少麦克风或语音权限，已切文字降级（绝不切云端）")
            syncCapsuleUI()
            return
        }

        let recognizer = cachedSpeechRecognizer ?? SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        cachedSpeechRecognizer = recognizer
        guard capabilities.isAvailable, capabilities.supportsOnDeviceRecognition,
              let recognizer,
              recognizer.supportsOnDeviceRecognition else {
            capsuleState = .fallbackInput(reason: "本机离线中文听写不可用，已切文字降级（绝不切云端）")
            syncCapsuleUI()
            return
        }

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true

        final class AudioBufferTapForwarder: @unchecked Sendable {
            let request: SFSpeechAudioBufferRecognitionRequest
            let onLevel: @Sendable (Double) -> Void
            init(_ request: SFSpeechAudioBufferRecognitionRequest, onLevel: @escaping @Sendable (Double) -> Void) {
                self.request = request
                self.onLevel = onLevel
            }
            func append(_ buffer: AVAudioPCMBuffer) {
                request.append(buffer)
                guard let channelData = buffer.floatChannelData?[0] else { return }
                let frameLength = Int(buffer.frameLength)
                guard frameLength > 0 else { return }
                var sum: Float = 0
                for i in 0..<frameLength {
                    let s = channelData[i]
                    sum += s * s
                }
                let rms = sqrt(sum / Float(frameLength))
                onLevel(min(1.0, max(0.0, Double(rms) * 8.0)))
            }
        }
        let tapForwarder = AudioBufferTapForwarder(request) { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.isHoldingToTalk else { return }
                self.audioLevel = self.audioLevel * 0.5 + level * 0.5
            }
        }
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
            capsuleState = .fallbackInput(reason: "麦克风启动失败，已切文字降级")
            syncCapsuleUI()
            return
        }

        self.audioEngine = engine
        self.recognitionRequest = request
        self.partialPreviewText = ""
        self.audioLevel = 0.1
        self.isHoldingToTalk = true
        self.isHoveringCancelZone = false
        self.capsuleState = .listening(handsFree: handsFree)
        self.syncCapsuleUI()

        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errDesc = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let text, !text.isEmpty {
                    if LocalStopPhraseMatcher.isStopCommand(text) {
                        self.triggerImmediateStop(reason: .voiceStopKeyword, showHUD: true)
                        return
                    }
                    let resolved = SpeechEngine.resolveSelfCorrection(text)
                    self.partialPreviewText = resolved
                    if isFinal {
                        self.finishTimeoutTask?.cancel()
                        self.teardownAudio(cancelTask: false)
                        Task { await self.deliverTextToDSH(resolved) }
                    }
                }
                if let errDesc, !isFinal {
                    self.finishTimeoutTask?.cancel()
                    self.teardownAudio(cancelTask: true)
                    self.capsuleState = .fallbackInput(reason: "离线识别中断（\(errDesc)），可改用文字提交")
                    self.syncCapsuleUI()
                }
            }
        }
    }

    private func beginSherpaRecording(handsFree: Bool) {
        guard capabilities.microphoneAuthorizationStatus == "authorized" else {
            capsuleState = .fallbackInput(reason: "缺少麦克风权限，已切文字降级")
            syncCapsuleUI()
            return
        }
        guard sherpaCapabilities.isReady else {
            capsuleState = .fallbackInput(reason: "sherpa-onnx 离线引擎未就绪，已切文字降级")
            syncCapsuleUI()
            return
        }

        let engine = AVAudioEngine()
        let pcmBuf = SherpaPCMRecorderBuffer()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        let sampleRate = format.sampleRate

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            let level = pcmBuf.append(buffer: buffer, inputSampleRate: sampleRate)
            Task { @MainActor [weak self] in
                guard let self, self.isHoldingToTalk else { return }
                self.audioLevel = self.audioLevel * 0.5 + level * 0.5
            }
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            capsuleState = .fallbackInput(reason: "麦克风启动失败，已切文字降级")
            syncCapsuleUI()
            return
        }

        self.audioEngine = engine
        self.sherpaBuffer = pcmBuf
        self.partialPreviewText = "正在本地录音（sherpa-onnx）…"
        self.audioLevel = 0.1
        self.isHoldingToTalk = true
        self.isHoveringCancelZone = false
        self.capsuleState = .listening(handsFree: handsFree)
        self.syncCapsuleUI()
    }

    func handlePushToTalkRelease() {
        guard isHoldingToTalk else { return }
        if capsuleController.isMouseInCancelZone() || isHoveringCancelZone {
            cancelRecordingIfActive()
            transitionToIdle()
            return
        }
        finishPushToTalk()
    }

    func finishPushToTalk() {
        guard isHoldingToTalk else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        isHoldingToTalk = false
        audioLevel = 0.0
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil

        if selectedEngine == .sherpaOnnx {
            let samples = sherpaBuffer?.drainSamples() ?? []
            sherpaBuffer = nil
            capsuleState = .thinking
            syncCapsuleUI()
            Task {
                let res: Result<String, ExecutionErrorCode> = await Task.detached {
                    guard let wavUrl = SherpaASRBridge.writeMono16kWav(samples: samples) else {
                        return .failure(.asrUnavailable)
                    }
                    defer { try? FileManager.default.removeItem(at: wavUrl) }
                    return SherpaASRBridge.transcribeWav(wavPath: wavUrl.path)
                }.value
                switch res {
                case .success(let text):
                    if LocalStopPhraseMatcher.isStopCommand(text) {
                        triggerImmediateStop(reason: .voiceStopKeyword, showHUD: true)
                        return
                    }
                    await deliverTextToDSH(text)
                case .failure:
                    capsuleState = .fallbackInput(reason: "sherpa-onnx 转写失败，已切文字降级")
                    syncCapsuleUI()
                }
            }
            return
        }

        recognitionRequest?.endAudio()
        let latestPartial = partialPreviewText.trimmingCharacters(in: .whitespacesAndNewlines)
        capsuleState = .thinking
        syncCapsuleUI()

        finishTimeoutTask?.cancel()
        finishTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard let self, !Task.isCancelled else { return }
            if self.recognitionTask != nil {
                self.teardownAudio(cancelTask: true)
                if !latestPartial.isEmpty {
                    await self.deliverTextToDSH(latestPartial)
                } else {
                    self.transitionToIdle()
                }
            }
        }
    }

    func cancelRecordingIfActive() {
        guard isHoldingToTalk || recognitionTask != nil || audioEngine != nil || sherpaBuffer != nil else { return }
        partialPreviewText = ""
        sherpaBuffer = nil
        finishTimeoutTask?.cancel()
        teardownAudio(cancelTask: true)
    }

    private func teardownAudio(cancelTask: Bool) {
        isHoldingToTalk = false
        audioLevel = 0.0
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
