import AppKit
import Foundation
import VoiceDeskCore

/// Full-duplex Skydive continuous voice orchestration, explicit turn FSM, Tier-0 deterministic action routing,
/// local MLX Fast Brain dual-plane routing, and strict Voice vs. Visual DSH channel separation.
@MainActor
extension VoiceDeskViewModel {
    // MARK: - Continuous Voice Controls

    func setContinuousVoiceEnabled(_ enabled: Bool) {
        continuousVoiceEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "VoiceDesk.continuousVoiceEnabled")
        guard isServiceEnabled else {
            onStateChanged?()
            return
        }
        if !enabled {
            stopContinuousSession(resetHUD: true)
        } else if !isContinuousSessionActive {
            Task { await startContinuousSession() }
        }
        onStateChanged?()
    }

    func setVoiceReplyEnabled(_ enabled: Bool) {
        voiceReplyEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "VoiceDesk.voiceReplyEnabled")
        if !enabled {
            assistantSpeaker.stopImmediately()
        }
        onStateChanged?()
    }

    func toggleVoiceReply() {
        setVoiceReplyEnabled(!voiceReplyEnabled)
    }

    func setFollowActiveDshSession(_ enabled: Bool) {
        followActiveDshSession = enabled
        UserDefaults.standard.set(enabled, forKey: "VoiceDesk.followActiveDshSession")
        continuousSessionId = nil
        voiceConversationSessionId = nil
        assistantReplyPreview = ""
        assistantReplyFullText = ""
        recordDiagnostic(.system, summary: enabled ? "会话路由切为：跟随当前 DSH 会话" : "会话路由切为：独立语音助手")
        if isContinuousSessionActive {
            Task { await refreshDshModelState() }
        }
        onStateChanged?()
    }

    func resetCapsulePosition() {
        capsuleController.resetPosition()
        recordDiagnostic(.system, summary: "已重置悬浮胶囊到顶部居中")
    }

    func activateDSHApp() {
        let ws = NSWorkspace.shared
        if let app = ws.runningApplications.first(where: { candidate in
            let name = (candidate.localizedName ?? "").lowercased()
            let bid = (candidate.bundleIdentifier ?? "").lowercased()
            return name.contains("deepseek") || name == "dsh" || bid.contains("deepseek") || bid.contains(".dsh")
        }) {
            _ = app.activate(options: [.activateAllWindows])
            recordDiagnostic(.focus, summary: "已切到 DSH 窗口", detail: app.localizedName)
            return
        }
        if let win = AXProbe.listStandardWindows(limit: 40).first(where: {
            let lower = $0.ownerName.lowercased()
            return lower.contains("deepseek") || lower.contains("dsh") || lower.contains("electron")
        }), let app = NSRunningApplication(processIdentifier: win.ownerPid) {
            _ = app.activate(options: [.activateAllWindows])
            recordDiagnostic(.focus, summary: "已切到宿主窗口", detail: win.ownerName)
        }
    }

    func refreshAudioRouteInfo() {
        currentAudioRoute = assistantSpeaker.refreshAudioRoute()
        isHardwareAECActive = fullDuplexAudioEngine.isHardwareAECActive
    }

    func recordDiagnostic(_ kind: VoiceDiagnosticKind, summary: String, detail: String? = nil) {
        diagnosticsBuffer.record(kind, summary: summary, detail: detail)
        diagnosticEntries = diagnosticsBuffer.snapshot()
    }

    func openDiagnosticsWindow() {
        refreshAudioRouteInfo()
        diagnosticEntries = diagnosticsBuffer.snapshot()
        if diagnosticsWindowController == nil {
            diagnosticsWindowController = VoiceDiagnosticsWindowController()
        }
        diagnosticsWindowController?.show(rootView: VoiceDiagnosticsView(model: self))
    }

    func copyDiagnosticsToClipboard() {
        let text = diagnosticsBuffer.exportText()
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text.isEmpty ? "(暂无日志)" : text, forType: .string)
    }

    func clearDiagnostics() {
        diagnosticsBuffer.clear()
        diagnosticEntries = []
    }

    func revealTurnTraceLogInFinder() {
        let url = turnTraceLogger.fileURL
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let dir = url.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            NSWorkspace.shared.open(dir)
        }
    }

    func toggleContinuousComposer() {
        guard isContinuousSessionActive else { return }
        isContinuousComposerExpanded.toggle()
        if !isContinuousComposerExpanded {
            continuousComposerText = ""
        }
        syncCapsuleUI()
    }

    func submitContinuousTypedPrompt() {
        guard isContinuousSessionActive else { return }
        let text = continuousComposerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        continuousComposerText = ""
        isContinuousComposerExpanded = false
        let (_, _, effects) = sessionFSM.beginUserSpeech(acousticBargeIn: isAssistantSpeaking)
        applyFSMEffects(effects)
        syncCapsuleUI()
        handleContinuousUtterance(text)
    }

    func toggleContinuousSessionFromShortcut() {
        guard isServiceEnabled else { return }
        pauseService(reason: "快捷键暂停", playEarcon: true)
    }

    // MARK: - Session Start / Stop

    func startContinuousSession(autoTriggered: Bool = false) async {
        guard isServiceEnabled, !isContinuousSessionActive else { return }
        continuousVoiceEnabled = true
        UserDefaults.standard.set(true, forKey: "VoiceDesk.continuousVoiceEnabled")

        guard selectedEngine == .appleSpeech else {
            if !autoTriggered {
                capsuleState = .interrupted(
                    reason: "实时连续语音使用 Apple 流式离线识别，请先把离线引擎切到 Apple",
                    isWarning: true
                )
                syncCapsuleUI()
            }
            return
        }

        refreshPermissions()
        if !isSpeechReady, !autoTriggered,
           capabilities.authorizationStatus == "notDetermined"
            || capabilities.microphoneAuthorizationStatus == "notDetermined" {
            await requestPermissions()
            refreshPermissions()
        }
        guard isSpeechReady else {
            if !autoTriggered {
                capsuleState = .fallbackInput(reason: "实时连续语音需要麦克风和 Apple 离线语音识别权限")
                syncCapsuleUI()
            }
            return
        }

        cancelRecordingIfActive()
        cancelAutoHide()

        let client = activeBridgeClient()
        let followActive = followActiveDshSession
        let userPinnedModel = UserDefaults.standard.bool(forKey: "VoiceDesk.userPinnedVoiceModel")
        let now = Date()
        let policy = dedicatedSessionPolicy
        let currentDedicatedSid = dedicatedSessionTracker.sessionId
        let shouldRotate = !followActive && dedicatedSessionTracker.needsForcedRotation(now: now, policy: policy)
        let bootstrap = try? await Task.detached { () throws -> (HostBridgeModelState, HostBridgeSessionState, Bool) in
            if followActive {
                let models = try client.modelState(sessionId: nil)
                let session = try client.sessionState(sessionId: models.sessionId)
                return (models, session, false)
            } else {
                let resolution = try client.resolveRollingDedicatedVoiceSession(
                    cwd: NSHomeDirectory(),
                    currentSessionId: shouldRotate ? nil : currentDedicatedSid,
                    forceNew: shouldRotate,
                    policy: policy,
                    now: now
                )
                let dedicatedSid = resolution.sessionId
                let models = userPinnedModel
                    ? try client.modelState(sessionId: dedicatedSid)
                    : try client.applyPreferredVoiceModel(sessionId: dedicatedSid)
                let session = try client.sessionState(sessionId: dedicatedSid)
                return (models, session, resolution.createdNew)
            }
        }.value

        if let bootstrap {
            applyDshModelState(bootstrap.0)
            bridgeConnected = true
            continuousSessionId = bootstrap.1.sessionId
            if !followActive {
                dedicatedSessionTracker.bind(sessionId: bootstrap.1.sessionId, now: now, resetTurns: bootstrap.2)
                if !userPinnedModel {
                    voiceModelSyncedSessions.insert(bootstrap.1.sessionId)
                }
                if bootstrap.2 {
                    voicePromptConditionedSessions.remove(bootstrap.1.sessionId)
                    recordDiagnostic(.system, summary: "已开启全新独立语音对话", detail: String(bootstrap.1.sessionId.prefix(24)))
                }
            }
            isTargetSessionBusy = bootstrap.1.isBusy
            targetSessionNeedsInput = bootstrap.1.needsInput
            continuousTransientStatus = bootstrap.1.isBusy ? "正在处理现有任务 · 直接说话即可插话" : nil
            if let existingReply = bootstrap.1.assistantReply, !existingReply.streaming {
                baselineReplySeqBySession[bootstrap.1.sessionId] = existingReply.seq
            }
        } else {
            bridgeConnected = false
            continuousSessionId = nil
            isTargetSessionBusy = false
            targetSessionNeedsInput = false
            continuousTransientStatus = nil
        }

        failedContinuousPromptText = nil
        failedContinuousRequestId = nil
        partialPreviewText = ""
        assistantReplyFullText = ""
        assistantReplyPreview = ""
        activeVoiceRoute = nil
        replyAutoCollapseTask?.cancel()
        replyAutoCollapseTask = nil
        activeStreamingReplyKey = ""
        voiceConversationSessionId = nil
        lastUserUtteranceText = ""
        speechSegmenter.reset()
        fastBrainOrchestrator.reset()
        assistantSpeaker.resetTurnHistory()
        isContinuousComposerExpanded = false
        continuousComposerText = ""
        isUserSpeakingContinuousUtterance = false
        isContinuousToolExecuting = false
        continuousGeneration &+= 1
        sessionFSM.startSession(muted: false)
        sessionFSM.setDSHBusy(isTargetSessionBusy)

        configureContinuousVoiceCallbacks()
        isContinuousSessionActive = true
        do {
            try continuousVoiceController.start(localeId: "zh-CN")
        } catch {
            isContinuousSessionActive = false
            continuousSessionId = nil
            _ = sessionFSM.stopSession()
            if !autoTriggered {
                capsuleState = .fallbackInput(reason: "实时麦克风启动失败，可改用文字输入")
                syncCapsuleUI()
            }
            return
        }

        capsuleState = .listening(handsFree: true)
        refreshAudioRouteInfo()
        recordDiagnostic(
            .system,
            summary: isHardwareAECActive ? "全双工语音会话已启动（硬件 VPIO AEC）" : "实时语音会话已启动（软件回声回退）",
            detail: followActiveDshSession ? "模式：跟随当前 DSH 会话" : "模式：独立语音助手"
        )
        syncCapsuleUI()
        startBridgeEventSubscriber()
        startContinuousSessionMonitor()
    }

    func stopContinuousSession(resetHUD: Bool = true) {
        continuousGeneration &+= 1
        let wasActive = isContinuousSessionActive || continuousVoiceController.isRunning
        let effects = sessionFSM.stopSession()
        isContinuousSessionActive = false
        isContinuousComposerExpanded = false
        continuousComposerText = ""
        continuousMonitorTask?.cancel()
        continuousMonitorTask = nil
        continuousDeliveryTail?.cancel()
        continuousDeliveryTail = nil
        bridgeEventSubscriber?.stop()
        bridgeEventSubscriber = nil
        continuousVoiceController.stop()
        applyFSMEffects(effects)
        fastBrainOrchestrator.reset()
        assistantSpeaker.resetTurnHistory()
        isHardwareAECActive = false
        assistantReplyFullText = ""
        assistantReplyPreview = ""
        activeVoiceRoute = nil
        replyAutoCollapseTask?.cancel()
        replyAutoCollapseTask = nil
        activeStreamingReplyKey = ""
        voiceConversationSessionId = nil
        lastUserUtteranceText = ""
        isUserSpeakingContinuousUtterance = false
        isContinuousToolExecuting = false
        isTargetSessionBusy = false
        targetSessionNeedsInput = false
        continuousTransientStatus = nil
        partialPreviewText = ""
        audioLevel = 0
        highlightOverlay.hide()
        annotationOverlay.hide()
        lastAnnotationTimestamp = 0

        guard wasActive, resetHUD else { return }
        transitionToIdle()
    }

    func finishContinuousUtteranceManually() {
        continuousVoiceController.finishCurrentUtteranceManually()
    }

    func retryFailedContinuousPrompt() {
        guard isContinuousSessionActive,
              let text = failedContinuousPromptText,
              let requestId = failedContinuousRequestId else { return }
        failedContinuousPromptText = nil
        failedContinuousRequestId = nil
        enqueueContinuousDelivery(
            text: text,
            sessionId: continuousSessionId,
            requestId: requestId,
            strategyOverride: .queue
        )
    }

    // MARK: - Full-Duplex Callbacks & Explicit FSM Effect Execution

    func configureContinuousVoiceCallbacks() {
        let controller = continuousVoiceController
        controller.onAudioLevel = { [weak self] level in
            guard let self, self.isServiceEnabled, self.isContinuousSessionActive else { return }
            self.audioLevel = self.audioLevel * 0.55 + level * 0.45
        }
        controller.onPartialText = { [weak self] text in
            guard let self, self.isServiceEnabled, self.isContinuousSessionActive else { return }
            self.partialPreviewText = text
        }
        controller.isAssistantSpeakingContext = { [weak self] in
            guard let self else { return false }
            return self.assistantSpeaker.isActivelySpeakingOnSpeakers
        }
        controller.filterEchoFromRecognizedText = { [weak self] recognized in
            guard let self else { return recognized }
            return self.assistantSpeaker.filterRecognizedSpeech(recognized)
        }
        controller.dynamicContextualStringsProvider = { [weak self] in
            self?.latestDesktopContext.asrContextualStrings(maxCount: 96) ?? []
        }
        controller.isBargeInContext = { [weak self] in
            guard let self, self.isServiceEnabled, self.isContinuousSessionActive else { return false }
            return self.pendingConfirmation == nil && self.sessionFSM.hasActiveWork
        }
        controller.canTriggerImmediateStop = { [weak self] in
            guard let self, self.isServiceEnabled, self.isContinuousSessionActive else { return false }
            return self.pendingConfirmation != nil || self.sessionFSM.hasActiveWork
        }
        controller.onSpeechStarted = { [weak self] isBargeIn in
            guard let self, self.isServiceEnabled, self.isContinuousSessionActive else { return }
            self.replyAutoCollapseTask?.cancel()
            self.replyAutoCollapseTask = nil
            self.sessionFSM.setPendingConfirmation(self.pendingConfirmation != nil)
            let (_, confirmedBargeIn, effects) = self.sessionFSM.beginUserSpeech(acousticBargeIn: isBargeIn)
            self.isUserSpeakingContinuousUtterance = true
            self.applyFSMEffects(effects)
            self.refreshDesktopContextAsync(rotateASRIfIdle: false)
            if self.pendingConfirmation == nil {
                if confirmedBargeIn {
                    self.continuousTransientStatus = "已打断 · 正在听你说"
                } else if !self.hasFailedContinuousPrompt && self.bridgeConnected {
                    self.continuousTransientStatus = nil
                }
                if case .listening = self.capsuleState {} else {
                    self.capsuleState = .listening(handsFree: true)
                    self.syncCapsuleUI()
                }
            }
        }
        controller.onBargeInSpeech = { [weak self] in
            guard let self, self.isServiceEnabled, self.isContinuousSessionActive else { return }
            let (_, _, effects) = self.sessionFSM.beginUserSpeech(acousticBargeIn: true)
            self.isUserSpeakingContinuousUtterance = true
            if !effects.isEmpty {
                self.applyFSMEffects(effects)
                self.continuousTransientStatus = "已打断 · 正在听你说"
                self.recordDiagnostic(.tts, summary: "毫秒级全双工打断：已中断旧回合并重新监听")
            } else if self.isAssistantSpeaking {
                self.assistantSpeaker.stopImmediately()
                self.speechSegmenter.reset()
                self.assistantReplyPreview = ""
            }
            self.annotationOverlay.hide()
            self.lastAnnotationTimestamp = 0
        }
        controller.onUtterance = { [weak self] text, _ in
            guard let self, self.isServiceEnabled, self.isContinuousSessionActive else { return }
            self.isUserSpeakingContinuousUtterance = false
            self.partialPreviewText = ""
            self.recordDiagnostic(.asrFinal, summary: text)
            self.handleContinuousUtterance(text)
        }
        controller.onStopCommand = { [weak self] in
            guard let self, self.isServiceEnabled, self.isContinuousSessionActive else { return }
            self.interruptCurrentWorkKeepingSession(reason: .voiceStopKeyword)
        }
        controller.onRouteRestarted = { [weak self] reason in
            guard let self else { return }
            self.refreshAudioRouteInfo()
            self.recordDiagnostic(
                .audioRoute,
                summary: "音频设备变化，已自动恢复全双工引擎",
                detail: "\(reason) · AEC=\(self.isHardwareAECActive) · 输入:\(self.currentAudioRoute.inputDeviceName) / 输出:\(self.currentAudioRoute.outputDeviceName)"
            )
        }
        controller.onEchoFiltered = { [weak self] filtered in
            guard let self else { return }
            self.recordDiagnostic(.echoFiltered, summary: "过滤扬声器回声", detail: filtered)
        }
        controller.onFatalError = { [weak self] message in
            guard let self else { return }
            self.recordDiagnostic(.system, summary: "实时语音异常中断", detail: message)
            self.stopContinuousSession(resetHUD: false)
            self.capsuleState = .interrupted(reason: message, isWarning: true)
            self.syncCapsuleUI()
        }
    }

    func applyFSMEffects(_ effects: [VoiceSessionEffect]) {
        for effect in effects {
            switch effect {
            case .stopPlaybackImmediately:
                assistantSpeaker.stopImmediately()
            case .cancelRemoteSpeechSynthesis:
                fastBrainClient.cancelActiveSpeech()
            case .cancelFastBrainTurn:
                activeFastBrainTurnTask?.cancel()
                activeFastBrainTurnTask = nil
                isFastBrainThinking = false
            case .pauseDesktopExecution:
                pauseDesktopExecutionForBargeIn()
            case .cancelDSHTurn:
                let targetSid = followActiveDshSession
                    ? continuousSessionId
                    : (continuousSessionId ?? dedicatedSessionTracker.sessionId)
                if followActiveDshSession || targetSid != nil {
                    let socketPath = bridgeSocketPath
                    Task.detached {
                        _ = try? HostBridgeClient(socketPath: socketPath).cancelSession(sessionId: targetSid)
                    }
                }
            case .resetSpeechSegmenter:
                speechSegmenter.reset()
            case .clearReplyPreview:
                assistantReplyPreview = ""
            }
        }
    }

    func pauseDesktopExecutionForBargeIn() {
        guard leaseActive || isContinuousToolExecuting else { return }
        _ = gate.trip(reason: .pushToTalkInterrupt)
        leaseActive = false
        leaseAllowedWindowIds.removeAll()
        heartbeatTask?.cancel()
        isContinuousToolExecuting = false
        sessionFSM.setToolExecuting(false)
        highlightOverlay.hide()

        let cPath = controlSocketPath
        let coord = controlCoordinator
        Task.detached {
            _ = try? coord.send(
                ControlCommand(op: "pause_ptt", reason: .pushToTalkInterrupt),
                socketPath: cPath
            )
        }
    }

    // MARK: - Three-Tier Voice Routing (Tier 0 Action -> Tier 1 FastBrain -> Tier 2 DSH)

    func handleContinuousUtterance(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if pendingConfirmation != nil {
            continuousTransientStatus = "请先处理确认卡片，或说「停」"
            return
        }

        let (turnId, alreadyCancelledDSH) = sessionFSM.finishUserSpeech()
        lastUserUtteranceText = trimmed

        // Tier 0: Deterministic local OS actions (< 10 ms, earcon + HUD toast, ZERO monologue).
        let route = VoiceActionRouter.route(
            utterance: trimmed,
            canResolveLocalApp: { query in DynamicAppResolver.hasLocalApplication(matching: query) }
        )
        switch route {
        case .openWeb(let url, let displayName):
            executeTier0LocalAction(
                .openTarget(target: url, displayName: displayName),
                tier0Decision: "openWeb(\(displayName))",
                originalUserText: trimmed,
                turnId: turnId
            )
            return

        case .openTarget(let query):
            executeTier0LocalAction(
                .openTarget(target: query, displayName: query),
                tier0Decision: "openTarget(\(query))",
                originalUserText: trimmed,
                turnId: turnId
            )
            return

        case .clearAnnotation:
            assistantSpeaker.stopImmediately()
            annotationOverlay.hide()
            lastAnnotationTimestamp = 0
            assistantReplyPreview = ""
            activeVoiceRoute = .tier0Direct
            continuousTransientStatus = "已清除屏幕标注"
            if voiceReplyEnabled {
                assistantSpeaker.playEarcon(.actionConfirmed)
            }
            recordDiagnostic(.mcpEvent, summary: "Tier-0 直达：清除屏幕标注")
            turnTraceLogger.record(VoiceTurnTraceRecord(
                turnId: turnId,
                asrText: trimmed,
                route: "tier0",
                tier0Decision: "clearAnnotation",
                screenApp: latestDesktopContext.frontmostAppName,
                screenTitle: latestDesktopContext.windowTitle,
                outcome: "succeeded(已清除屏幕标注)"
            ))
            sessionFSM.markFastBrainThinking(false, turnId: turnId)
            scheduleCapsuleAutoCollapse(afterSeconds: 2.4)
            return

        case .pauseListening:
            turnTraceLogger.record(VoiceTurnTraceRecord(
                turnId: turnId,
                asrText: trimmed,
                route: "tier0",
                tier0Decision: "pauseListening",
                screenApp: latestDesktopContext.frontmostAppName,
                screenTitle: latestDesktopContext.windowTitle,
                outcome: "paused"
            ))
            sessionFSM.markFastBrainThinking(false, turnId: turnId)
            pauseService(reason: "语音口令「\(trimmed)」", playEarcon: true)
            return

        case .local(let localAction):
            executeTier0LocalAction(
                localAction,
                tier0Decision: "local(\(localAction))",
                originalUserText: trimmed,
                turnId: turnId
            )
            return

        case .needsBrain:
            if LocalStopPhraseMatcher.isStopCommand(trimmed) {
                turnTraceLogger.record(VoiceTurnTraceRecord(
                    turnId: turnId,
                    asrText: trimmed,
                    route: "stop_command",
                    tier0Decision: "needsBrain",
                    screenApp: latestDesktopContext.frontmostAppName,
                    screenTitle: latestDesktopContext.windowTitle,
                    outcome: "interrupted"
                ))
                interruptCurrentWorkKeepingSession(reason: .voiceStopKeyword)
                return
            }
            break
        }

        // Tier 1: Local MLX Fast Brain (bounded short spoken reply, strict turnId isolation).
        if localFastBrainEnabled && fastBrainReady && !followActiveDshSession {
            handleUtteranceWithFastBrain(trimmed, turnId: turnId)
            return
        }

        // Tier 2: Direct DSH execution plane (visual streaming, voice-distilled conclusion).
        activeVoiceRoute = .dshAgent(modelHint: dshModelState?.current.model)
        let strategy = VoiceTurnInterruptionPolicy.classify(
            text: trimmed,
            isTargetSessionBusy: isTargetSessionBusy,
            isAssistantSpeaking: isAssistantSpeaking,
            isToolExecuting: isContinuousToolExecuting,
            didAlreadyCancelForCurrentUtterance: alreadyCancelledDSH
        )
        turnTraceLogger.record(VoiceTurnTraceRecord(
            turnId: turnId,
            asrText: trimmed,
            route: "tier2_dsh",
            tier0Decision: "needsBrain",
            screenApp: latestDesktopContext.frontmostAppName,
            screenTitle: latestDesktopContext.windowTitle,
            outcome: "dispatched(\(strategy))"
        ))
        assistantSpeaker.stopImmediately()
        speechSegmenter.reset()
        assistantReplyPreview = ""
        assistantReplyFullText = ""
        let shortQuote = trimmed.count > 18 ? String(trimmed.prefix(18)) + "…" : trimmed
        switch strategy {
        case .interruptAndSend:
            pauseDesktopExecutionForBargeIn()
            continuousTransientStatus = "「\(shortQuote)」· 正在切换处理…"
        case .steer:
            continuousTransientStatus = "「\(shortQuote)」· 已补充至当前任务…"
        case .queue:
            continuousTransientStatus = "「\(shortQuote)」· 正在思考…"
        }
        enqueueContinuousDelivery(
            text: trimmed,
            sessionId: continuousSessionId,
            requestId: UUID().uuidString,
            strategyOverride: strategy
        )
    }

    /// Executes a Tier-0 System-1 local OS action off the main thread.
    /// Succeeds in 10–40 ms with a subtle earcon and ZERO cloud calls;
    /// if missing/ambiguous/high-risk, fail-fast escalates seamlessly to DSH!
    private func executeTier0LocalAction(
        _ action: LocalOSAction,
        tier0Decision: String,
        originalUserText: String,
        turnId: UInt64
    ) {
        replyAutoCollapseTask?.cancel()
        assistantSpeaker.stopImmediately()
        speechSegmenter.reset()
        assistantReplyPreview = ""
        assistantReplyFullText = ""
        activeVoiceRoute = .tier0Direct

        let gen = continuousGeneration
        let snap = latestDesktopContext
        Task { @MainActor [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                await LocalOSSkillExecutor.execute(action)
            }.value
            guard let self, self.isContinuousSessionActive, self.continuousGeneration == gen else { return }
            self.sessionFSM.markFastBrainThinking(false, turnId: turnId)
            self.turnTraceLogger.record(VoiceTurnTraceRecord(
                turnId: turnId,
                asrText: originalUserText,
                route: "tier0",
                tier0Decision: tier0Decision,
                screenApp: snap.frontmostAppName,
                screenTitle: snap.windowTitle,
                outcome: Self.traceOutcomeLabel(outcome)
            ))
            self.handleLocalExecutionOutcome(
                outcome,
                sourceRoute: .tier0Direct,
                originalUserText: originalUserText,
                desktopSummary: snap.compactPromptSummary()
            )
        }
    }

    private static func traceOutcomeLabel(_ outcome: LocalExecutionOutcome) -> String {
        switch outcome {
        case .succeeded(let summary, _): return "succeeded(\(summary))"
        case .annotated(_, let summary): return "annotated(\(summary))"
        case .blocked(let reason): return "blocked(\(reason))"
        case .escalateToDSH(let reason): return "escalated_dsh(\(reason))"
        }
    }

    private func handleLocalExecutionOutcome(
        _ outcome: LocalExecutionOutcome,
        sourceRoute: VoiceRouteBadge,
        originalUserText: String,
        desktopSummary: String
    ) {
        switch outcome {
        case .succeeded(let summary, let detail):
            activeVoiceRoute = sourceRoute
            continuousTransientStatus = summary
            if voiceReplyEnabled {
                assistantSpeaker.playEarcon(.actionConfirmed)
            }
            recordDiagnostic(.mcpEvent, summary: "本地 System-1 直达：\(summary)", detail: detail)
            scheduleCapsuleAutoCollapse(afterSeconds: 2.6)

        case .annotated(let annotation, let summary):
            activeVoiceRoute = sourceRoute
            annotationOverlay.show(annotation)
            continuousTransientStatus = summary
            if voiceReplyEnabled {
                assistantSpeaker.playEarcon(.actionConfirmed)
            }
            recordDiagnostic(.mcpEvent, summary: "本地 AX 指路标注：\(summary)")
            scheduleCapsuleAutoCollapse(afterSeconds: 3.5)

        case .blocked(let reason):
            activeVoiceRoute = sourceRoute
            continuousTransientStatus = reason
            recordDiagnostic(.mcpEvent, summary: "本地隐私护栏拦截", detail: reason)
            scheduleCapsuleAutoCollapse(afterSeconds: 3.2)

        case .escalateToDSH(let reason):
            // Local-First fail-fast escalation: seamlessly hand over to DSH with exact context (no dead end!).
            activeVoiceRoute = .dshAgent(modelHint: dshModelState?.current.model)
            continuousTransientStatus = "本地未直接命中，已转交 DSH…"
            recordDiagnostic(.delivery, summary: "本地未命中，毫秒级升级 DSH", detail: reason)
            let enrichedGoal = "\(originalUserText)（注：本地尝试未直接完成：\(reason)）"
            dispatchGroundedToDSH(
                goal: enrichedGoal,
                desktopSummary: desktopSummary,
                strategy: isTargetSessionBusy ? .steer : .queue
            )
        }
    }

    /// Gently collapses the expanded reply/toast card back into the compact 156pt resting pill
    /// once a turn finishes and the user is idle.
    func scheduleCapsuleAutoCollapse(afterSeconds seconds: Double) {
        replyAutoCollapseTask?.cancel()
        let gen = continuousGeneration
        replyAutoCollapseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard let self,
                  !Task.isCancelled,
                  self.isContinuousSessionActive,
                  self.continuousGeneration == gen,
                  !self.hasContinuousActiveWork,
                  !self.isUserSpeakingContinuousUtterance,
                  !self.isContinuousComposerExpanded,
                  !self.hasContinuousExtraAction,
                  self.pendingConfirmation == nil else {
                return
            }
            self.assistantReplyPreview = ""
            self.continuousTransientStatus = nil
            self.activeVoiceRoute = nil
        }
    }

    // MARK: - DSH Delivery & Visual/Voice Channel Separation

    func enqueueContinuousDelivery(
        text: String,
        sessionId: String?,
        requestId: String,
        strategyOverride: VoiceTurnDeliveryStrategy? = nil,
        isAutoFailoverRetry: Bool = false
    ) {
        if !isAutoFailoverRetry {
            lastDispatchedDSHPayload = text
            dshAutoFailoverAttempts = 0
        }
        let previous = continuousDeliveryTail
        let generation = continuousGeneration
        continuousDeliveryTail = Task { [weak self] in
            if let previous { await previous.value }
            guard let self, !Task.isCancelled,
                  self.isContinuousSessionActive,
                  self.continuousGeneration == generation else { return }
            let strategy = strategyOverride ?? (self.isTargetSessionBusy ? .steer : .queue)
            await self.performContinuousDelivery(
                text: text,
                sessionId: sessionId,
                strategy: strategy,
                requestId: requestId,
                generation: generation
            )
        }
    }

    private func performContinuousDelivery(
        text: String,
        sessionId: String?,
        strategy: VoiceTurnDeliveryStrategy,
        requestId: String,
        generation: UInt64
    ) async {
        let shortQuote = text.count > 18 ? String(text.prefix(18)) + "…" : text
        switch strategy {
        case .interruptAndSend:
            continuousTransientStatus = "「\(shortQuote)」· 正在打断并思考…"
        case .steer:
            continuousTransientStatus = "「\(shortQuote)」· 已补充至当前任务…"
        case .queue:
            continuousTransientStatus = "「\(shortQuote)」· 正在思考…"
        }
        failedContinuousPromptText = nil
        failedContinuousRequestId = nil
        userExplicitlyStoppedGate = false

        let frontWin = frontmostNonSelfWindowId()
        let canReuseLease = leaseActive && !activeTaskId.isEmpty
            && (frontWin == nil || leaseAllowedWindowIds.contains(frontWin!))
        if !canReuseLease {
            let leased = await ensureDefaultGlobalLease()
            recordDiagnostic(.lease, summary: leased ? "已同步刷新全局窗口租约" : "窗口租约刷新失败（将仅纯对话）")
        }

        let followActive = followActiveDshSession
        let now = Date()
        let policy = dedicatedSessionPolicy
        let userPinnedModel = UserDefaults.standard.bool(forKey: "VoiceDesk.userPinnedVoiceModel")
        let deliveryMode = (strategy == .steer) ? "steer" : "queue"
        let shouldCancelFirst = (strategy == .interruptAndSend)

        let shouldRotateDedicated = !followActive
            && !isTargetSessionBusy
            && strategy == .queue
            && dedicatedSessionTracker.needsForcedRotation(now: now, policy: policy)
        let explicitSid: String?
        if followActive {
            explicitSid = sessionId ?? continuousSessionId
        } else if shouldRotateDedicated {
            explicitSid = nil
        } else {
            explicitSid = sessionId ?? continuousSessionId ?? dedicatedSessionTracker.sessionId
        }

        let socketPath = bridgeSocketPath
        let alreadyConditioned = (!shouldRotateDedicated)
            && (explicitSid.map { voicePromptConditionedSessions.contains($0) } ?? false)
        let alreadySyncedModel = (!shouldRotateDedicated)
            && (explicitSid.map { voiceModelSyncedSessions.contains($0) } ?? false)

        let sendOnce = { (shouldInterrupt: Bool) async throws -> (sessionId: String, conditioned: Bool, rotatedNew: Bool, modelState: HostBridgeModelState?) in
            try await Task.detached {
                let client = HostBridgeClient(socketPath: socketPath)
                let targetSid: String
                var rotatedNew = false
                var syncedModelState: HostBridgeModelState?
                if followActive {
                    if let explicitSid, !explicitSid.isEmpty {
                        targetSid = explicitSid
                    } else {
                        targetSid = try client.sessionState(sessionId: nil).sessionId
                    }
                } else if let explicitSid, !explicitSid.isEmpty, !shouldRotateDedicated {
                    targetSid = explicitSid
                    if !userPinnedModel && !alreadySyncedModel {
                        syncedModelState = try? client.applyPreferredVoiceModel(sessionId: targetSid)
                    }
                } else {
                    let resolution = try client.resolveRollingDedicatedVoiceSession(
                        cwd: NSHomeDirectory(),
                        currentSessionId: shouldRotateDedicated ? nil : explicitSid,
                        forceNew: shouldRotateDedicated,
                        policy: policy,
                        now: now
                    )
                    targetSid = resolution.sessionId
                    rotatedNew = resolution.createdNew
                    if !userPinnedModel && (rotatedNew || !alreadySyncedModel || targetSid != explicitSid) {
                        syncedModelState = try? client.applyPreferredVoiceModel(sessionId: targetSid)
                    }
                }
                if shouldInterrupt {
                    _ = try? client.cancelSession(sessionId: targetSid)
                }
                let shouldInjectVoiceHint = !followActive && (rotatedNew || !alreadyConditioned)
                let outgoingText = shouldInjectVoiceHint
                    ? Self.formatDedicatedVoiceFirstTurnPrompt(text)
                    : text
                let result = try client.bindAndPrompt(
                    sessionId: targetSid,
                    requestId: requestId,
                    text: outgoingText,
                    taskId: nil,
                    delivery: deliveryMode,
                    ttlMs: 120_000
                )
                guard result.accepted else { throw HostBridgeError.invalidResponse("prompt was not accepted") }
                return (result.sessionId, shouldInjectVoiceHint, rotatedNew, syncedModelState)
            }.value
        }

        let applySentSuccess: (_ sent: (sessionId: String, conditioned: Bool, rotatedNew: Bool, modelState: HostBridgeModelState?), _ isRetry: Bool) -> Void = { sent, isRetry in
            if !sent.sessionId.isEmpty {
                if sent.rotatedNew {
                    self.speechSegmenter.reset()
                    self.assistantReplyFullText = ""
                    self.assistantReplyPreview = ""
                    self.activeStreamingReplyKey = ""
                    self.recordDiagnostic(.system, summary: "已自动滚动新建独立语音对话", detail: String(sent.sessionId.prefix(24)))
                }
                self.continuousSessionId = sent.sessionId
                self.voiceConversationSessionId = sent.sessionId
                if !followActive {
                    self.dedicatedSessionTracker.recordTurn(sessionId: sent.sessionId, now: now)
                }
                if sent.conditioned {
                    self.voicePromptConditionedSessions.insert(sent.sessionId)
                }
                if let syncedModelState = sent.modelState {
                    self.applyDshModelState(syncedModelState)
                    self.voiceModelSyncedSessions.insert(sent.sessionId)
                    self.activeVoiceRoute = .dshAgent(modelHint: syncedModelState.current.model)
                }
            }
            self.bridgeConnected = true
            self.isTargetSessionBusy = true
            self.sessionFSM.setDSHBusy(true)
            self.dshTurnWatchdog.markDispatched(
                sessionId: sent.sessionId,
                promptText: text,
                nowUptime: ProcessInfo.processInfo.systemUptime
            )
            if isRetry {
                self.recordDiagnostic(.delivery, summary: "重试发送成功：\(shortQuote)", detail: "session=\(sent.sessionId.prefix(20))")
            } else {
                self.recordDiagnostic(
                    .delivery,
                    summary: "已发送（\(deliveryMode)\(shouldCancelFirst ? "+cancel" : "")）：\(shortQuote)",
                    detail: "session=\(sent.sessionId.prefix(20))"
                )
            }
        }

        do {
            let sent = try await sendOnce(shouldCancelFirst)
            applySentSuccess(sent, false)
            return
        } catch {}

        try? await Task.sleep(for: .seconds(1.0))
        guard !Task.isCancelled, isContinuousSessionActive, continuousGeneration == generation else { return }
        do {
            let sent = try await sendOnce(false)
            applySentSuccess(sent, true)
        } catch {
            failedContinuousPromptText = text
            failedContinuousRequestId = requestId
            continuousTransientStatus = "未连通 DSH · 可点「重试」"
            recordDiagnostic(.delivery, summary: "发送失败（未连通 DSH）", detail: error.localizedDescription)
        }
    }

    nonisolated static func formatDedicatedVoiceFirstTurnPrompt(_ userText: String) -> String {
        """
        <voicedesk_voice_mode>
        用户正在使用 VoiceDesk 实时语音助手与你协同：你的完整输出会显示在屏幕上，VoiceDesk 语音通道只会提炼第一句结论播报。请遵守：
        1) 第一句话务必直接给出一句极简口语结论（≤ 28 字），细节与代码放后面；
        2) 若用户语音存在中英同音误听，请优先结合 <screen_context> 自动消歧；
        3) 打开网页或应用优先一步直达，查代码/Actions 等优先用直接工具，避免多余试探；
        4) 需要指给用户看屏幕位置时，主动调用 mcp__skydive__annotate 高亮指向控件。
        </voicedesk_voice_mode>
        \(userText)
        """
    }

    func startBridgeEventSubscriber() {
        bridgeEventSubscriber?.stop()
        let sub = HostBridgeEventSubscriber(socketPath: bridgeSocketPath) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.isContinuousSessionActive else { return }
                self.bridgeConnected = true
                self.applyBridgeStreamEvent(event)
            }
        }
        bridgeEventSubscriber = sub
        sub.start()
    }

    private func applyBridgeStreamEvent(_ event: HostBridgeStreamEvent) {
        switch event {
        case .ready(let lastSid):
            if followActiveDshSession, let lastSid, !lastSid.isEmpty, continuousSessionId == nil {
                continuousSessionId = lastSid
            }
            if continuousTransientStatus?.contains("等待连接 DSH") == true {
                continuousTransientStatus = nil
            }

        case .sessionSwitched(let sid):
            if followActiveDshSession, !sid.isEmpty {
                continuousSessionId = sid
                voiceConversationSessionId = sid
                recordDiagnostic(.system, summary: "已跟随切换到当前 DSH 会话", detail: String(sid.prefix(24)))
            }

        case .assistantDelta(let sid, let seq, _, let fullText):
            guard let activeVoiceSid = voiceConversationSessionId, activeVoiceSid == sid else {
                baselineReplySeqBySession[sid] = max(baselineReplySeqBySession[sid] ?? 0, seq)
                return
            }
            continuousSessionId = sid
            ingestAssistantReply(sessionId: sid, seq: seq, fullText: fullText, isFinal: false)

        case .assistantDone(let sid, let seq, let fullText):
            guard let activeVoiceSid = voiceConversationSessionId, activeVoiceSid == sid else {
                baselineReplySeqBySession[sid] = max(baselineReplySeqBySession[sid] ?? 0, seq)
                return
            }
            ingestAssistantReply(sessionId: sid, seq: seq, fullText: fullText, isFinal: true)

        case .turnError(let sid, let code, let message):
            guard let activeVoiceSid = voiceConversationSessionId, activeVoiceSid == sid else { return }
            dshTurnWatchdog.clear()
            isTargetSessionBusy = false
            isContinuousToolExecuting = false
            sessionFSM.setDSHBusy(false)
            sessionFSM.setToolExecuting(false)
            let isRateLimit = (code == "RATE_LIMIT") || message.contains("429") || message.lowercased().contains("usage limit")
            if isRateLimit, attemptAutomaticDSHProviderFailover(sessionId: sid, reasonDetail: message) {
                return
            }
            let friendly = isRateLimit
                ? "后台可用模型均触发限流（429），请稍后再试或手动切模型。"
                : "后台 DSH 执行出错：\(String(message.prefix(48)))"
            continuousTransientStatus = friendly
            assistantReplyPreview = friendly
            assistantReplyFullText = message
            recordDiagnostic(.system, summary: "DSH 回合报错（\(code ?? "ERROR")）", detail: message)
            if voiceReplyEnabled && !isUserSpeakingContinuousUtterance {
                assistantSpeaker.enqueue(sentences: [isRateLimit ? "后台可用模型额度都暂时受限，请稍后再试。" : "后台执行出错，请看屏幕。"])
            }
        }
    }

    /// Automatically switches the active DSH voice session to a healthy alternate provider on HTTP 429 rate limits
    /// (e.g. `kimi-coding/kimi-k3.2-flash` -> `deepseek-account/deepseek-flash`) and immediately replays the turn once.
    private func attemptAutomaticDSHProviderFailover(sessionId: String, reasonDetail: String) -> Bool {
        guard dshAutoFailoverAttempts < 1,
              let payloadToReplay = lastDispatchedDSHPayload,
              !payloadToReplay.isEmpty else {
            return false
        }
        dshAutoFailoverAttempts += 1
        let now = ProcessInfo.processInfo.systemUptime
        // Expire old cooldowns and mark the failing provider unavailable for 5 minutes.
        rateLimitedProvidersUntil = rateLimitedProvidersUntil.filter { $0.value > now }
        if let failingProvider = dshModelState?.current.provider, !failingProvider.isEmpty {
            rateLimitedProvidersUntil[failingProvider] = now + 300.0
        }
        let avoided = Set(rateLimitedProvidersUntil.keys)
        let socketPath = bridgeSocketPath
        let cachedState = dshModelState
        let gen = continuousGeneration

        continuousTransientStatus = "当前后台模型限流，正在自动切换备用模型重试…"
        recordDiagnostic(.system, summary: "触发 429 限流，自动切换备用 DSH 模型重试", detail: reasonDetail)

        Task { @MainActor [weak self] in
            guard let self else { return }
            let failoverResult: (HostBridgeModelState, BridgeModelSelection)? = await Task.detached {
                let client = HostBridgeClient(socketPath: socketPath)
                let state: HostBridgeModelState
                if let cachedState, !cachedState.providers.isEmpty {
                    state = cachedState
                } else if let fetched = try? client.modelState(sessionId: sessionId) {
                    state = fetched
                } else {
                    return nil
                }
                var allAvoided = avoided
                allAvoided.insert(state.current.provider)
                guard let fallback = state.nextFallbackModel(avoidingProviders: allAvoided) else {
                    return nil
                }
                guard let updated = try? client.selectModel(sessionId: sessionId, selection: fallback) else {
                    return nil
                }
                var nextState = state
                nextState.current = updated.selected
                return (nextState, updated.selected)
            }.value

            guard self.isContinuousSessionActive, self.continuousGeneration == gen else { return }
            if let (updatedState, selected) = failoverResult {
                self.applyDshModelState(updatedState)
                let label = "\(selected.provider)/\(selected.model)"
                self.continuousTransientStatus = "已自动切到 \(selected.model)，正在继续处理…"
                self.recordDiagnostic(.system, summary: "已自动切换 DSH 模型并重放指令", detail: label)
                self.enqueueContinuousDelivery(
                    text: payloadToReplay,
                    sessionId: sessionId,
                    requestId: UUID().uuidString,
                    strategyOverride: .queue,
                    isAutoFailoverRetry: true
                )
            } else {
                let msg = "后台可用模型均触发限流（429），请稍后再试或手动切模型。"
                self.continuousTransientStatus = msg
                self.assistantReplyPreview = msg
                if self.voiceReplyEnabled && !self.isUserSpeakingContinuousUtterance {
                    self.assistantSpeaker.enqueue(sentences: ["后台可用模型额度都暂时受限，请稍后再试。"])
                }
            }
        }
        return true
    }

    /// Strict Voice vs. Visual separation for DSH replies:
    ///   - Streaming deltas update ONLY the visual HUD preview silently (never narrating raw agent logs/Markdown).
    ///   - On `isFinal`, `VoiceResponseDistiller` distills the conclusion to <= 65 chars (unless user asked for full readout).
    private func ingestAssistantReply(sessionId: String, seq: Int, fullText: String, isFinal: Bool) {
        if let baseline = baselineReplySeqBySession[sessionId], seq <= baseline {
            return
        }
        dshTurnWatchdog.markAssistantOutput(for: sessionId)
        let key = "\(sessionId)#\(seq)"
        if activeStreamingReplyKey != key {
            activeStreamingReplyKey = key
        }
        assistantReplyFullText = fullText
        activeVoiceRoute = .dshAgent(modelHint: dshModelState?.current.model)
        if !isUserSpeakingContinuousUtterance {
            let preview = AssistantSubtitleFormatter.formatCapsulePreview(fullText)
            if !preview.isEmpty {
                assistantReplyPreview = preview
                continuousTransientStatus = nil
            }
        }

        if isFinal {
            baselineReplySeqBySession[sessionId] = seq
            let maxChars = VoiceBudgetPolicy.maxSpokenCharacters(for: .dshResult, userText: lastUserUtteranceText)
            let distilled = VoiceResponseDistiller.distillForSpeech(fullText, maxChars: maxChars)
            if !distilled.isEmpty {
                fastBrainOrchestrator.recordExchange(user: "[后台完成]", assistant: distilled)
                if voiceReplyEnabled && !isUserSpeakingContinuousUtterance {
                    assistantSpeaker.enqueue(sentences: [distilled])
                    recordDiagnostic(.tts, summary: "DSH 结论提炼播报（\(distilled.count)字）", detail: distilled)
                } else {
                    scheduleCapsuleAutoCollapse(afterSeconds: 5.0)
                }
            } else {
                scheduleCapsuleAutoCollapse(afterSeconds: 4.0)
            }
        }
    }

    // MARK: - Local MLX Fast Brain & Neural TTS Dual-Brain Orchestration

    func setLocalFastBrainEnabled(_ enabled: Bool) {
        localFastBrainEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "VoiceDesk.localFastBrainEnabled")
        if enabled {
            startLocalFastBrainMonitor()
        } else {
            fastBrainHealthTask?.cancel()
            fastBrainHealthTask = nil
            activeFastBrainTurnTask?.cancel()
            activeFastBrainTurnTask = nil
            isFastBrainThinking = false
            fastBrainReady = false
            fastBrainVisionReady = false
            neuralTTSReady = false
            assistantSpeaker.useNeuralTTS = false
            fastBrainStatusText = "已关闭"
            fastBrainProcessManager.stop()
            recordDiagnostic(.system, summary: "已关闭本地 MLX 快脑，切回直连 DSH")
        }
        onStateChanged?()
    }

    func setLocalVisionEnabled(_ enabled: Bool) {
        localVisionEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "VoiceDesk.localVisionEnabled")
        recordDiagnostic(.system, summary: enabled ? "已开启本地 MLX 视觉链路（Tier-1.5）" : "已关闭本地 MLX 视觉链路")
        onStateChanged?()
    }

    func startLocalFastBrainMonitor() {
        fastBrainHealthTask?.cancel()
        fastBrainStatusText = "正在启动本地 MLX 快脑…"
        let client = fastBrainClient
        fastBrainHealthTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let launched = await self.fastBrainProcessManager.ensureStarted(client: client)
            if !launched {
                self.fastBrainReady = false
                self.fastBrainVisionReady = false
                self.neuralTTSReady = false
                self.assistantSpeaker.useNeuralTTS = false
                self.fastBrainStatusText = "未找到服务/模型 · 自动回退 DSH"
                return
            }

            var wasReady = self.fastBrainReady
            while !Task.isCancelled && self.localFastBrainEnabled {
                let health = await client.checkHealth()
                guard !Task.isCancelled else { break }
                if let health {
                    let visionOK = health.visionReady ?? false
                    self.fastBrainReady = health.llmReady
                    self.fastBrainVisionReady = visionOK
                    self.neuralTTSReady = health.ttsReady
                    self.assistantSpeaker.useNeuralTTS = health.ttsReady
                    if health.llmReady && health.ttsReady {
                        self.fastBrainStatusText = visionOK
                            ? "Qwen3.5-4B (图文) + Qwen3-TTS 已就绪"
                            : "Qwen3.5-4B + Qwen3-TTS 已就绪"
                    } else if health.llmReady {
                        self.fastBrainStatusText = visionOK
                            ? "Qwen3.5-4B (图文) 已就绪（系统音色）"
                            : "Qwen3.5-4B 已就绪（系统音色）"
                    } else {
                        self.fastBrainStatusText = "正在加载本地模型（\(health.loadingStatus ?? "loading")）…"
                    }
                    if !wasReady && health.llmReady {
                        wasReady = true
                        self.recordDiagnostic(
                            .system,
                            summary: "本地 MLX 快脑就绪",
                            detail: "\(health.llmModel ?? "Qwen3.5-4B") · 视觉=\(visionOK) · 神经音色=\(health.ttsReady)"
                        )
                    }
                } else {
                    self.fastBrainReady = false
                    self.fastBrainVisionReady = false
                    self.neuralTTSReady = false
                    self.assistantSpeaker.useNeuralTTS = false
                    self.fastBrainStatusText = self.fastBrainProcessManager.isManagedProcessRunning
                        ? "正在加载本地模型…"
                        : "本地服务未连通 · 自动回退 DSH"
                    wasReady = false
                }
                let sleepMs = self.fastBrainReady && self.neuralTTSReady ? 8000 : 1200
                try? await Task.sleep(for: .milliseconds(sleepMs))
            }
        }
    }

    private func handleUtteranceWithFastBrain(_ text: String, turnId: UInt64) {
        replyAutoCollapseTask?.cancel()
        activeFastBrainTurnTask?.cancel()
        assistantSpeaker.stopImmediately()
        let maxChars = VoiceBudgetPolicy.maxSpokenCharacters(for: .fastBrain, userText: text)
        speechSegmenter = AssistantSpeechSegmenter(softSplitMinLength: 16, maxSpokenCharactersPerTurn: maxChars)
        assistantReplyPreview = ""
        assistantReplyFullText = ""
        activeVoiceRoute = .localFastBrain
        failedContinuousPromptText = nil
        failedContinuousRequestId = nil
        isFastBrainThinking = true
        sessionFSM.markFastBrainThinking(true, turnId: turnId)

        let shortQuote = text.count > 18 ? String(text.prefix(18)) + "…" : text
        continuousTransientStatus = "「\(shortQuote)」· 快脑响应中…"

        fastBrainReplySeq &+= 1
        let replySeq = fastBrainReplySeq
        let client = fastBrainClient
        let startNs = DispatchTime.now().uptimeNanoseconds

        activeFastBrainTurnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sessionFSM.isCurrentTurn(turnId) {
                    self.isFastBrainThinking = false
                    self.sessionFSM.markFastBrainThinking(false, turnId: turnId)
                }
            }

            let nowUptime = ProcessInfo.processInfo.systemUptime
            let snapshot: DesktopContextSnapshot
            if (nowUptime - self.latestDesktopContext.capturedAtUptime) <= 0.5 {
                snapshot = self.latestDesktopContext
            } else {
                let fresh = await Task.detached(priority: .userInitiated) {
                    DesktopContextReader.capture(timeBudgetMs: 15.0)
                }.value
                guard !Task.isCancelled, self.isContinuousSessionActive, self.sessionFSM.isCurrentTurn(turnId) else { return }
                self.latestDesktopContext = fresh
                snapshot = fresh
            }

            let desktopSummary = snapshot.compactPromptSummary()
            let contextMode = ScreenContextRelevancePolicy.mode(for: text)
            let context = FastBrainOrchestrator.RuntimeContext(
                desktopSummary: desktopSummary,
                dshBusy: self.isTargetSessionBusy,
                dshNeedsInput: self.targetSessionNeedsInput,
                hasPendingConfirmation: self.pendingConfirmation != nil
            )
            let messages = self.fastBrainOrchestrator.buildTurnMessages(
                userText: text,
                context: context,
                contextMode: contextMode
            )
            let maxTokens = VoiceBudgetPolicy.isVerboseReadoutRequested(in: text) ? 140 : 96

            do {
                let decision = try await client.streamChat(
                    messages: messages,
                    maxTokens: maxTokens,
                    temperature: 0.15
                ) { [weak self] visibleSpoken in
                    Task { @MainActor [weak self] in
                        guard let self,
                              !Task.isCancelled,
                              self.isContinuousSessionActive,
                              self.sessionFSM.isCurrentTurn(turnId) else { return }
                        if self.fastBrainLoggedFirstTokenSeq != replySeq && !visibleSpoken.isEmpty {
                            self.fastBrainLoggedFirstTokenSeq = replySeq
                            let ttftMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
                            self.recordDiagnostic(
                                .tts,
                                summary: String(format: "本地快脑首字 %.0f ms（桌面采集 %.0f ms）", ttftMs, snapshot.captureDurationMs)
                            )
                        }
                        if !visibleSpoken.isEmpty, !self.isUserSpeakingContinuousUtterance {
                            self.assistantReplyFullText = visibleSpoken
                            self.assistantReplyPreview = AssistantSubtitleFormatter.formatCapsulePreview(visibleSpoken)
                            self.continuousTransientStatus = nil
                            if self.voiceReplyEnabled {
                                let sentences = self.speechSegmenter.ingest(seq: replySeq, fullText: visibleSpoken, isFinal: false)
                                if !sentences.isEmpty {
                                    self.assistantSpeaker.enqueue(sentences: sentences)
                                }
                            }
                        }
                    }
                }
                guard !Task.isCancelled, self.isContinuousSessionActive, self.sessionFSM.isCurrentTurn(turnId) else { return }

                let latencyMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0

                // Deterministic grounding check BEFORE speaking or executing any action:
                // blocks screen-context hijacks (e.g. substituting an unrelated current window title/button).
                let guardResult = FastBrainActionGrounder.validate(
                    action: decision.action,
                    userText: text,
                    snapshot: snapshot
                )
                if case .rejectScreenHijack(let reason) = guardResult {
                    self.assistantSpeaker.stopImmediately()
                    self.speechSegmenter.reset()
                    self.assistantReplyPreview = ""
                    self.assistantReplyFullText = ""
                    self.recordDiagnostic(.system, summary: "快脑接地校验拦截：疑似屏幕上下文串台，已转交 DSH", detail: reason)
                    self.turnTraceLogger.record(VoiceTurnTraceRecord(
                        turnId: turnId,
                        asrText: text,
                        route: "tier1_fastbrain",
                        tier0Decision: "needsBrain",
                        screenContextMode: contextMode.rawValue,
                        screenApp: snapshot.frontmostAppName,
                        screenTitle: snapshot.windowTitle,
                        fastBrainLatencyMs: latencyMs,
                        fastBrainAction: decision.action.traceSummary,
                        fastBrainSpoken: decision.spokenReply,
                        guardDecision: "rejected_screen_hijack",
                        outcome: "escalated_dsh"
                    ))
                    self.dispatchGroundedToDSH(
                        goal: text,
                        desktopSummary: contextMode == .minimalGlobal ? "" : desktopSummary,
                        strategy: self.isTargetSessionBusy ? .steer : .queue
                    )
                    return
                }

                // Stateless local OS actions NEVER speak speculative LLM text or pollute chat history;
                // verified feedback comes deterministically from the executor (earcon + HUD summary).
                if decision.action.isStatelessLocalAction {
                    self.assistantSpeaker.stopImmediately()
                    self.speechSegmenter.reset()
                    self.assistantReplyPreview = ""
                    self.assistantReplyFullText = ""
                } else {
                    let spokenToEmit: String
                    if !decision.spokenReply.isEmpty {
                        spokenToEmit = decision.spokenReply
                    } else if case .inspectScreen = decision.action {
                        spokenToEmit = "我看一下。"
                    } else {
                        spokenToEmit = ""
                    }
                    if !spokenToEmit.isEmpty {
                        self.assistantReplyFullText = spokenToEmit
                        self.assistantReplyPreview = AssistantSubtitleFormatter.formatCapsulePreview(spokenToEmit)
                        self.continuousTransientStatus = nil
                        if self.voiceReplyEnabled {
                            let tail = self.speechSegmenter.ingest(seq: replySeq, fullText: spokenToEmit, isFinal: true)
                            if !tail.isEmpty {
                                self.assistantSpeaker.enqueue(sentences: tail)
                            }
                        }
                    }
                    switch decision.action {
                    case .none, .dispatchDSH:
                        self.fastBrainOrchestrator.recordExchange(user: text, assistant: spokenToEmit)
                    default:
                        break
                    }
                }

                self.executeFastBrainAction(
                    decision.action,
                    spokenReply: decision.spokenReply,
                    originalUserText: text,
                    desktopSummary: contextMode == .minimalGlobal ? "" : desktopSummary,
                    snapshot: snapshot,
                    contextMode: contextMode,
                    latencyMs: latencyMs,
                    turnId: turnId
                )
                if case .inspectScreen = decision.action {
                    return
                }
                if !self.voiceReplyEnabled || !self.assistantSpeaker.isSpeaking {
                    self.scheduleCapsuleAutoCollapse(afterSeconds: 5.0)
                }
            } catch {
                guard !Task.isCancelled, self.isContinuousSessionActive, self.sessionFSM.isCurrentTurn(turnId) else { return }
                self.recordDiagnostic(.system, summary: "本地快脑异常，自动回退直连 DSH", detail: error.localizedDescription)
                self.turnTraceLogger.record(VoiceTurnTraceRecord(
                    turnId: turnId,
                    asrText: text,
                    route: "tier1_fastbrain",
                    tier0Decision: "needsBrain",
                    screenContextMode: contextMode.rawValue,
                    screenApp: snapshot.frontmostAppName,
                    screenTitle: snapshot.windowTitle,
                    outcome: "error_fallback_dsh(\(error.localizedDescription))"
                ))
                self.dispatchGroundedToDSH(
                    goal: text,
                    desktopSummary: desktopSummary,
                    strategy: self.isTargetSessionBusy ? .steer : .queue
                )
            }
        }
    }

    private func dispatchGroundedToDSH(
        goal: String,
        desktopSummary: String,
        strategy: VoiceTurnDeliveryStrategy
    ) {
        activeVoiceRoute = .dshAgent(modelHint: dshModelState?.current.model)
        let payload: String
        if desktopSummary.isEmpty {
            payload = goal
        } else {
            payload = "<screen_context>\n\(desktopSummary)\n</screen_context>\n\(goal)"
        }
        enqueueContinuousDelivery(
            text: payload,
            sessionId: continuousSessionId,
            requestId: UUID().uuidString,
            strategyOverride: strategy
        )
    }

    private func executeFastBrainAction(
        _ action: FastBrainAction,
        spokenReply: String,
        originalUserText: String,
        desktopSummary: String,
        snapshot: DesktopContextSnapshot,
        contextMode: ScreenContextMode,
        latencyMs: Double,
        turnId: UInt64
    ) {
        let logTrace: (String) -> Void = { outcome in
            self.turnTraceLogger.record(VoiceTurnTraceRecord(
                turnId: turnId,
                asrText: originalUserText,
                route: "tier1_fastbrain",
                tier0Decision: "needsBrain",
                screenContextMode: contextMode.rawValue,
                screenApp: snapshot.frontmostAppName,
                screenTitle: snapshot.windowTitle,
                fastBrainLatencyMs: latencyMs,
                fastBrainAction: action.traceSummary,
                fastBrainSpoken: spokenReply,
                guardDecision: "passed",
                outcome: outcome
            ))
        }

        switch action {
        case .none:
            recordDiagnostic(.delivery, summary: "本地快脑直接回复（无需 DSH）", detail: spokenReply)
            logTrace("replied_direct")

        case .inspectScreen(let question):
            logTrace("inspect_screen")
            handleLocalVisionInspection(
                question: question,
                originalUserText: originalUserText,
                desktopSummary: snapshot.compactPromptSummary(),
                turnId: turnId
            )

        case .openTarget(let target):
            recordDiagnostic(.mcpEvent, summary: "快脑发起打开：\(target)", detail: spokenReply)
            let gen = continuousGeneration
            Task { @MainActor [weak self] in
                let outcome = await Task.detached(priority: .userInitiated) {
                    await LocalOSSkillExecutor.execute(.openTarget(target: target, displayName: target))
                }.value
                guard let self, self.isContinuousSessionActive, self.continuousGeneration == gen else { return }
                logTrace(Self.traceOutcomeLabel(outcome))
                self.handleLocalExecutionOutcome(
                    outcome,
                    sourceRoute: .localFastBrain,
                    originalUserText: originalUserText,
                    desktopSummary: desktopSummary
                )
            }

        case .localAction(let localAction):
            recordDiagnostic(.mcpEvent, summary: "快脑发起本地动作", detail: "\(spokenReply) | \(localAction)")
            let gen = continuousGeneration
            Task { @MainActor [weak self] in
                let outcome = await Task.detached(priority: .userInitiated) {
                    await LocalOSSkillExecutor.execute(localAction)
                }.value
                guard let self, self.isContinuousSessionActive, self.continuousGeneration == gen else { return }
                logTrace(Self.traceOutcomeLabel(outcome))
                self.handleLocalExecutionOutcome(
                    outcome,
                    sourceRoute: .localFastBrain,
                    originalUserText: originalUserText,
                    desktopSummary: desktopSummary
                )
            }

        case .clearAnnotation:
            annotationOverlay.hide()
            lastAnnotationTimestamp = 0
            continuousTransientStatus = "已清除屏幕标注"
            if voiceReplyEnabled {
                assistantSpeaker.playEarcon(.actionConfirmed)
            }
            recordDiagnostic(.mcpEvent, summary: "已清除屏幕标注")
            logTrace("succeeded(已清除屏幕标注)")

        case .cancelDSH:
            logTrace("cancelled_dsh")
            interruptCurrentWorkKeepingSession(reason: .voiceStopKeyword)

        case .pauseListening:
            logTrace("paused_listening")
            pauseService(reason: "快脑暂停「\(originalUserText)」", playEarcon: true)

        case .dispatchDSH(let goal, let mode):
            lastDispatchedDSHGoal = goal
            let strategy: VoiceTurnDeliveryStrategy = (mode == "steer" && isTargetSessionBusy) ? .steer : .queue
            recordDiagnostic(.delivery, summary: "快脑异步派发至 DSH 执行面", detail: goal)
            logTrace("dispatched_dsh(\(mode))")
            dispatchGroundedToDSH(goal: goal, desktopSummary: desktopSummary, strategy: strategy)
        }
    }

    /// Tier-1.5 on-device MLX VLM visual inspection (`Qwen3.5-4B` vision tower):
    /// captures the current frontmost window (strictly gated by `PrivacyGuard`), answers locally with zero cloud upload,
    /// and only escalates visually-enriched goals to DSH when multi-step actions are genuinely needed.
    private func handleLocalVisionInspection(
        question: String,
        originalUserText: String,
        desktopSummary: String,
        turnId: UInt64
    ) {
        guard localVisionEnabled && fastBrainVisionReady else {
            let reason = !localVisionEnabled ? "本地视觉开关已关闭" : "本地 MLX 视觉未就绪"
            recordDiagnostic(.delivery, summary: "\(reason)，转交 DSH 处理")
            dispatchGroundedToDSH(
                goal: originalUserText,
                desktopSummary: desktopSummary,
                strategy: isTargetSessionBusy ? .steer : .queue
            )
            return
        }

        replyAutoCollapseTask?.cancel()
        activeFastBrainTurnTask?.cancel()
        activeVoiceRoute = .localVision
        continuousTransientStatus = "本地视觉看屏中…"
        isFastBrainThinking = true
        sessionFSM.markFastBrainThinking(true, turnId: turnId)

        fastBrainReplySeq &+= 1
        let replySeq = fastBrainReplySeq
        let maxChars = VoiceBudgetPolicy.maxSpokenCharacters(for: .fastBrain, userText: originalUserText)
        speechSegmenter = AssistantSpeechSegmenter(softSplitMinLength: 16, maxSpokenCharactersPerTurn: maxChars)
        let client = fastBrainClient
        let ownPid = getpid()
        let startNs = DispatchTime.now().uptimeNanoseconds

        activeFastBrainTurnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sessionFSM.isCurrentTurn(turnId) {
                    self.isFastBrainThinking = false
                    self.sessionFSM.markFastBrainThinking(false, turnId: turnId)
                }
            }

            let captureResult = await Task.detached(priority: .userInitiated) {
                VisionInspector.captureFrontmostWindowForLocalVision(ownPid: ownPid, maxDimension: 896)
            }.value
            guard !Task.isCancelled, self.isContinuousSessionActive, self.sessionFSM.isCurrentTurn(turnId) else { return }

            switch captureResult {
            case .permissionMissing:
                self.screenRecordingTrusted = false
                let msg = "需要屏幕录制权限才能本地看屏，请在菜单栏授权。"
                self.continuousTransientStatus = msg
                self.assistantReplyPreview = msg
                self.recordDiagnostic(.system, summary: "本地视觉缺少屏幕录制权限（未上传云端）")
                if self.voiceReplyEnabled && !self.isUserSpeakingContinuousUtterance {
                    self.assistantSpeaker.enqueue(sentences: [msg])
                } else {
                    self.scheduleCapsuleAutoCollapse(afterSeconds: 4.0)
                }

            case .privacyBlocked(let reason):
                let msg = "当前窗口受隐私护栏保护，无法截屏查看。"
                self.continuousTransientStatus = msg
                self.assistantReplyPreview = msg
                self.recordDiagnostic(.mcpEvent, summary: "本地视觉隐私护栏拦截", detail: reason)
                if self.voiceReplyEnabled && !self.isUserSpeakingContinuousUtterance {
                    self.assistantSpeaker.enqueue(sentences: [msg])
                } else {
                    self.scheduleCapsuleAutoCollapse(afterSeconds: 4.0)
                }

            case .unavailable(let reason):
                self.recordDiagnostic(.delivery, summary: "本地视觉截屏不可用，转交 DSH", detail: reason)
                self.dispatchGroundedToDSH(
                    goal: originalUserText,
                    desktopSummary: desktopSummary,
                    strategy: self.isTargetSessionBusy ? .steer : .queue
                )

            case .captured(let payload, let appName, let windowTitle):
                self.screenRecordingTrusted = true
                let dataURI = "data:\(payload.mimeType);base64,\(payload.dataBase64)"
                let visionUserText = FastBrainOrchestrator.buildVisionUserPrompt(
                    userText: originalUserText,
                    question: question,
                    appName: appName,
                    windowTitle: windowTitle,
                    desktopSummary: desktopSummary
                )
                let maxTokens = VoiceBudgetPolicy.isVerboseReadoutRequested(in: originalUserText) ? 180 : 120
                self.recordDiagnostic(
                    .system,
                    summary: "本地 MLX 视觉截屏完成（\(payload.width)×\(payload.height)）",
                    detail: "\(appName) · \(payload.byteCount / 1024) KB · 零云端"
                )
                do {
                    let decision = try await client.streamVisionChat(
                        userText: visionUserText,
                        imageDataURI: dataURI,
                        maxTokens: maxTokens,
                        temperature: 0.15
                    ) { [weak self] visibleSpoken in
                        Task { @MainActor [weak self] in
                            guard let self,
                                  !Task.isCancelled,
                                  self.isContinuousSessionActive,
                                  self.sessionFSM.isCurrentTurn(turnId) else { return }
                            if self.fastBrainLoggedFirstTokenSeq != replySeq && !visibleSpoken.isEmpty {
                                self.fastBrainLoggedFirstTokenSeq = replySeq
                                let ttftMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
                                self.recordDiagnostic(
                                    .tts,
                                    summary: String(format: "本地视觉首字 %.0f ms（%@）", ttftMs, appName)
                                )
                            }
                            if !visibleSpoken.isEmpty, !self.isUserSpeakingContinuousUtterance {
                                self.assistantReplyFullText = visibleSpoken
                                self.assistantReplyPreview = AssistantSubtitleFormatter.formatCapsulePreview(visibleSpoken)
                                self.continuousTransientStatus = nil
                                if self.voiceReplyEnabled {
                                    let sentences = self.speechSegmenter.ingest(seq: replySeq, fullText: visibleSpoken, isFinal: false)
                                    if !sentences.isEmpty {
                                        self.assistantSpeaker.enqueue(sentences: sentences)
                                    }
                                }
                            }
                        }
                    }
                    guard !Task.isCancelled, self.isContinuousSessionActive, self.sessionFSM.isCurrentTurn(turnId) else { return }

                    if !decision.spokenReply.isEmpty {
                        self.assistantReplyFullText = decision.spokenReply
                        self.assistantReplyPreview = AssistantSubtitleFormatter.formatCapsulePreview(decision.spokenReply)
                        self.continuousTransientStatus = nil
                        if self.voiceReplyEnabled {
                            let tail = self.speechSegmenter.ingest(seq: replySeq, fullText: decision.spokenReply, isFinal: true)
                            if !tail.isEmpty {
                                self.assistantSpeaker.enqueue(sentences: tail)
                            }
                        }
                    }
                    self.fastBrainOrchestrator.recordExchange(user: originalUserText, assistant: decision.spokenReply)
                    if case .dispatchDSH(let goal, let mode) = decision.action {
                        self.lastDispatchedDSHGoal = goal
                        let strategy: VoiceTurnDeliveryStrategy = (mode == "steer" && self.isTargetSessionBusy) ? .steer : .queue
                        self.recordDiagnostic(.delivery, summary: "本地视觉提炼后升级 DSH 执行面", detail: goal)
                        self.dispatchGroundedToDSH(goal: goal, desktopSummary: desktopSummary, strategy: strategy)
                    } else if !self.voiceReplyEnabled || !self.assistantSpeaker.isSpeaking {
                        self.scheduleCapsuleAutoCollapse(afterSeconds: 5.5)
                    }
                } catch {
                    guard !Task.isCancelled, self.isContinuousSessionActive, self.sessionFSM.isCurrentTurn(turnId) else { return }
                    self.recordDiagnostic(.system, summary: "本地 MLX 视觉推理异常，自动转交 DSH", detail: error.localizedDescription)
                    self.dispatchGroundedToDSH(
                        goal: originalUserText,
                        desktopSummary: desktopSummary,
                        strategy: self.isTargetSessionBusy ? .steer : .queue
                    )
                }
            }
        }
    }

    // MARK: - Background Session Monitor

    func startContinuousSessionMonitor() {
        continuousMonitorTask?.cancel()
        let socketPath = bridgeSocketPath
        continuousMonitorTask = Task { [weak self] in
            let monitorClient = HostBridgeClient(socketPath: socketPath, timeoutSec: 3)
            defer { monitorClient.disconnect() }
            var failureCount = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { break }
                let currentPinnedSid = self?.continuousSessionId
                let followActive = self?.followActiveDshSession ?? false
                let trackedDedicatedSid = self?.dedicatedSessionTracker.sessionId
                let policy = self?.dedicatedSessionPolicy ?? .default
                let now = Date()
                let userPinnedModel = UserDefaults.standard.bool(forKey: "VoiceDesk.userPinnedVoiceModel")
                let shouldRotate = !followActive
                    && currentPinnedSid == nil
                    && (self?.dedicatedSessionTracker.needsForcedRotation(now: now, policy: policy) ?? false)
                let snapshot = try? await Task.detached { () throws -> (HostBridgeSessionState, Bool, HostBridgeModelState?) in
                    let sid: String?
                    var createdNew = false
                    var syncedModelState: HostBridgeModelState?
                    if let currentPinnedSid, !currentPinnedSid.isEmpty {
                        sid = currentPinnedSid
                    } else if followActive {
                        sid = nil
                    } else {
                        let resolution = try monitorClient.resolveRollingDedicatedVoiceSession(
                            cwd: NSHomeDirectory(),
                            currentSessionId: shouldRotate ? nil : trackedDedicatedSid,
                            forceNew: shouldRotate,
                            policy: policy,
                            now: now
                        )
                        sid = resolution.sessionId
                        createdNew = resolution.createdNew
                        if createdNew, !userPinnedModel {
                            syncedModelState = try? monitorClient.applyPreferredVoiceModel(sessionId: resolution.sessionId)
                        }
                    }
                    let state = try monitorClient.sessionState(sessionId: sid)
                    return (state, createdNew, syncedModelState)
                }.value
                guard !Task.isCancelled, let self, self.isContinuousSessionActive else { break }

                guard let (snapshot, createdNew, syncedModelState) = snapshot else {
                    failureCount += 1
                    if failureCount >= 4 {
                        self.bridgeConnected = false
                        if !self.hasFailedContinuousPrompt,
                           self.continuousTransientStatus?.contains("等待连接 DSH") == true {
                            self.continuousTransientStatus = nil
                        }
                    }
                    continue
                }

                if let syncedModelState {
                    self.applyDshModelState(syncedModelState)
                    self.voiceModelSyncedSessions.insert(snapshot.sessionId)
                }

                let reconnected = !self.bridgeConnected
                failureCount = 0
                self.bridgeConnected = true
                if reconnected {
                    Task { [weak self] in await self?.refreshDshModelState() }
                }

                let sessionChanged = (self.continuousSessionId != snapshot.sessionId)
                if sessionChanged {
                    self.continuousSessionId = snapshot.sessionId
                    if !followActive {
                        self.dedicatedSessionTracker.bind(sessionId: snapshot.sessionId, now: now, resetTurns: createdNew)
                    }
                    if let existingReply = snapshot.assistantReply, !existingReply.streaming,
                       self.baselineReplySeqBySession[snapshot.sessionId] == nil {
                        self.baselineReplySeqBySession[snapshot.sessionId] = existingReply.seq
                    }
                } else if let reply = snapshot.assistantReply {
                    if self.voiceConversationSessionId == snapshot.sessionId {
                        self.ingestAssistantReply(
                            sessionId: snapshot.sessionId,
                            seq: reply.seq,
                            fullText: reply.text,
                            isFinal: !reply.streaming
                        )
                    } else if !reply.streaming {
                        self.baselineReplySeqBySession[snapshot.sessionId] = max(
                            self.baselineReplySeqBySession[snapshot.sessionId] ?? 0,
                            reply.seq
                        )
                    }
                }

                let wasBusy = self.isTargetSessionBusy
                self.isTargetSessionBusy = snapshot.isBusy
                self.targetSessionNeedsInput = snapshot.needsInput
                self.sessionFSM.setDSHBusy(snapshot.isBusy)
                if self.continuousTransientStatus?.contains("等待连接 DSH") == true {
                    self.continuousTransientStatus = nil
                }

                if let alert = self.dshTurnWatchdog.evaluate(
                    sessionId: snapshot.sessionId,
                    isBusy: snapshot.isBusy,
                    needsInput: snapshot.needsInput,
                    isToolExecuting: self.isContinuousToolExecuting,
                    nowUptime: ProcessInfo.processInfo.systemUptime
                ) {
                    switch alert {
                    case .emptyTurnEnded(let failedPrompt):
                        if self.attemptAutomaticDSHProviderFailover(sessionId: snapshot.sessionId, reasonDetail: "empty_turn_ended: \(failedPrompt)") {
                            break
                        }
                        self.failedContinuousPromptText = failedPrompt
                        self.failedContinuousRequestId = UUID().uuidString
                        let msg = "后台模型未返回结果（可能额度限流），请切换模型或点「重试」"
                        self.continuousTransientStatus = msg
                        self.assistantReplyPreview = msg
                        self.recordDiagnostic(.system, summary: "检测到 DSH 空回合异常结束", detail: failedPrompt)
                        if self.voiceReplyEnabled && !self.isUserSpeakingContinuousUtterance {
                            self.assistantSpeaker.enqueue(sentences: ["后台模型没有返回结果，请切换模型或重试。"])
                        }
                    case .stalledWaiting:
                        if !self.isUserSpeakingContinuousUtterance {
                            self.continuousTransientStatus = "后台处理较慢 · 可继续等待、换模型或说「停」"
                            self.recordDiagnostic(.system, summary: "DSH 后台等待超 18 秒无输出")
                        }
                    }
                } else if wasBusy, !snapshot.isBusy, !self.hasFailedContinuousPrompt,
                          !self.isUserSpeakingContinuousUtterance {
                    self.continuousTransientStatus = nil
                }
            }
        }
    }
}
