import AppKit
import SwiftUI
import VoiceDeskCore

// MARK: - Top-Center Capsule HUD SwiftUI View (7-State Machine)

struct CapsuleHUDView: View {
    @Bindable var model: VoiceDeskViewModel
    @FocusState private var isComposerFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            switch model.capsuleState {
            case .idle:
                EmptyView()
            case .listening(let handsFree):
                listeningView(handsFree: handsFree)
            case .thinking:
                thinkingView
            case .executing(let summary):
                executingView(summary: summary)
            case .awaitingConfirmation:
                confirmationCardView
            case .completed(let summary):
                completedView(summary: summary)
            case .interrupted(let reason, let isWarning):
                interruptedView(reason: reason, isWarning: isWarning)
            case .fallbackInput(let reason):
                fallbackInputView(reason: reason)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: capsuleCornerRadius, style: .continuous)
                .fill(.regularMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: capsuleCornerRadius, style: .continuous)
                        .fill(surfaceTintColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: capsuleCornerRadius, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: isExpandedCard ? 1.0 : 0.75)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: capsuleCornerRadius, style: .continuous))
        .padding(4)
        .onChange(of: model.continuousCapsulePanelSize) { _, _ in
            model.syncContinuousCapsuleFrame()
        }
    }

    private var surfaceTintColor: Color {
        if colorScheme == .dark {
            return Color.black.opacity(0.42)
        }
        // Guarantees crisp light-mode contrast even when floating over macOS's black menu bar / notch.
        return Color.white.opacity(0.55)
    }

    private var capsuleCornerRadius: CGFloat {
        if isExpandedCard { return 18 }
        if case .listening = model.capsuleState, model.isContinuousSessionActive {
            return model.hasContinuousRichContent ? 18 : 16
        }
        return 22
    }

    private var isExpandedCard: Bool {
        switch model.capsuleState {
        case .awaitingConfirmation, .fallbackInput: return true
        case .listening: return model.isContinuousSessionActive && (model.isContinuousComposerExpanded || model.hasContinuousRichContent)
        default: return false
        }
    }

    private var borderColor: Color {
        switch model.capsuleState {
        case .listening:
            if let route = model.activeVoiceRoute {
                return routeAccentColor(route).opacity(0.42)
            }
            return Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12)
        case .awaitingConfirmation: return Color.orange.opacity(0.70)
        case .completed: return Color.green.opacity(0.45)
        case .interrupted(_, let warn): return warn ? Color.orange.opacity(0.45) : Color.primary.opacity(0.14)
        default: return Color.primary.opacity(0.14)
        }
    }

    private func routeAccentColor(_ route: VoiceRouteBadge) -> Color {
        switch route {
        case .tier0Direct:
            return colorScheme == .dark
                ? Color(red: 0.28, green: 0.88, blue: 0.50)
                : Color(red: 0.08, green: 0.56, blue: 0.26)
        case .localFastBrain:
            return colorScheme == .dark
                ? Color(red: 0.30, green: 0.80, blue: 0.98)
                : Color(red: 0.00, green: 0.46, blue: 0.74)
        case .localVision:
            return colorScheme == .dark
                ? Color(red: 0.24, green: 0.88, blue: 0.76)
                : Color(red: 0.00, green: 0.54, blue: 0.50)
        case .dshAgent:
            return colorScheme == .dark
                ? Color(red: 0.62, green: 0.58, blue: 1.00)
                : Color(red: 0.34, green: 0.28, blue: 0.82)
        }
    }

    // 1. Listening Capsule
    private func listeningView(handsFree: Bool) -> some View {
        if model.isContinuousSessionActive {
            return AnyView(continuousListeningView)
        }
        return AnyView(standardListeningView(handsFree: handsFree))
    }

    private var continuousPrimaryDisplayLine: (text: String, isPrimaryTone: Bool, fullHelp: String) {
        let hint = model.continuousSubheadline
        if model.pendingConfirmation != nil || model.hasFailedContinuousPrompt || !model.bridgeConnected {
            let line = model.continuousStatusLine
            return (line, true, "\(line)\n\(hint)")
        }
        if !model.partialPreviewText.isEmpty {
            return (model.partialPreviewText, true, "\(model.partialPreviewText)\n\(hint)")
        }
        if model.targetSessionNeedsInput {
            let line = model.continuousStatusLine
            return (line, true, "\(line)\n\(hint)")
        }
        if !model.assistantReplyPreview.isEmpty {
            let full = model.assistantReplyFullText.isEmpty ? model.assistantReplyPreview : model.assistantReplyFullText
            return (model.assistantReplyPreview, true, "\(full)\n\(hint)")
        }
        let line = model.continuousStatusLine
        let isPrimary = model.hasContinuousActiveWork || (model.continuousTransientStatus != nil && !model.continuousTransientStatus!.isEmpty)
        return (line, isPrimary, "\(line)\n\(hint)")
    }

    private var continuousListeningView: some View {
        let primaryLine = continuousPrimaryDisplayLine
        let hasActiveWork = model.hasContinuousActiveWork
        let contentSize = model.continuousCapsuleContentSize
        let isCompactPill = !model.hasContinuousRichContent && !model.isContinuousComposerExpanded

        return VStack(spacing: 0) {
            if isCompactPill {
                // True Dynamic-Island compact resting pill (156 x 32 pt):
                // Pure status indicator + concise status + keyboard + single unified Pause button.
                HStack(spacing: 6) {
                    continuousLeftIndicator
                        .frame(width: 22, height: 22)
                        .background(
                            Circle().fill(Color.primary.opacity(0.06))
                        )

                    Text(primaryLine.text)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(primaryLine.fullHelp)

                    HStack(spacing: 2) {
                        CapsuleIconButton(
                            systemName: "keyboard",
                            style: .subtle,
                            iconSize: 11,
                            iconWeight: .medium,
                            helpText: "展开打字输入框 (⌃⌥D)",
                            accessibilityLabel: "打字"
                        ) {
                            model.toggleContinuousComposer()
                        }

                        CapsuleIconButton(
                            systemName: "pause.fill",
                            style: .subtle,
                            iconSize: 9.5,
                            iconWeight: .semibold,
                            helpText: "暂停（停止监听与所有后台运行，需在菜单栏手动开启）",
                            accessibilityLabel: "暂停"
                        ) {
                            model.pauseService(reason: "胶囊暂停", playEarcon: true)
                        }
                    }
                }
                .padding(.leading, 6)
                .padding(.trailing, 5)
                .frame(height: 32)
            } else {
                // Compact Dynamic-Island active card (268 x 58 pt):
                // Row 1: Status indicator + Explicit Route Pill (`直达` / `快脑` / `DSH`) + Interrupt / Voice / Type / Pause.
                // Row 2: Full-width crisp transcript / reply line without fighting icons for space!
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        continuousLeftIndicator
                            .frame(width: 20, height: 20)
                            .background(
                                Circle().fill(Color.primary.opacity(0.06))
                            )

                        if let route = model.activeVoiceRoute {
                            routeBadgePill(route)
                        } else {
                            Text(model.partialPreviewText.isEmpty ? model.continuousStatusLine : "正在听")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        if model.targetSessionNeedsInput && model.pendingConfirmation == nil {
                            Button {
                                model.activateDSHApp()
                            } label: {
                                Text("切到 DSH")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Color.white)
                                    .padding(.horizontal, 7)
                                    .frame(height: 19)
                                    .background(Capsule().fill(Color.orange))
                            }
                            .buttonStyle(.plain)
                            .help("切到 DSH 窗口处理待确认权限或提问")
                        }

                        if model.hasFailedContinuousPrompt {
                            Button {
                                model.retryFailedContinuousPrompt()
                            } label: {
                                Text("重试")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Color.white)
                                    .padding(.horizontal, 7)
                                    .frame(height: 19)
                                    .background(Capsule().fill(Color.accentColor))
                            }
                            .buttonStyle(.plain)
                            .help("重试刚才未发出的语音指令")
                        }

                        HStack(spacing: 2) {
                            if hasActiveWork {
                                CapsuleIconButton(
                                    systemName: "stop.fill",
                                    style: .destructive,
                                    iconSize: 8.5,
                                    iconWeight: .bold,
                                    helpText: "打断当前动作与播报，重新开始监听 (Esc)",
                                    accessibilityLabel: "打断"
                                ) {
                                    model.interruptCurrentWorkKeepingSession(reason: .userStopButton)
                                }
                            }

                            CapsuleIconButton(
                                systemName: model.voiceReplyEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                                style: model.voiceReplyEnabled ? .subtle : .muted,
                                iconSize: 10.5,
                                iconWeight: .medium,
                                helpText: model.voiceReplyEnabled ? "关闭语音播报" : "开启语音播报",
                                accessibilityLabel: "语音播报"
                            ) {
                                model.toggleVoiceReply()
                            }

                            CapsuleIconButton(
                                systemName: "keyboard",
                                style: model.isContinuousComposerExpanded ? .tinted(.accentColor) : .subtle,
                                iconSize: 10.5,
                                iconWeight: .medium,
                                helpText: "展开或收起打字输入框 (⌃⌥D)",
                                accessibilityLabel: "打字"
                            ) {
                                model.toggleContinuousComposer()
                            }

                            CapsuleIconButton(
                                systemName: "pause.fill",
                                style: .subtle,
                                iconSize: 9.5,
                                iconWeight: .semibold,
                                helpText: "暂停（停止监听与所有后台运行，需在菜单栏手动开启）",
                                accessibilityLabel: "暂停"
                            ) {
                                model.pauseService(reason: "胶囊暂停", playEarcon: true)
                            }
                        }
                    }

                    if !model.isContinuousComposerExpanded {
                        Text(primaryLine.text)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(primaryLine.isPrimaryTone ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 2)
                            .help(primaryLine.fullHelp)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 7)
                .padding(.bottom, model.isContinuousComposerExpanded ? 6 : 8)
            }

            if model.isContinuousComposerExpanded {
                Divider().opacity(0.30)
                HStack(spacing: 6) {
                    TextField("输入指令，回车发送…", text: $model.continuousComposerText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.system(size: 12))
                        .focused($isComposerFocused)
                        .onSubmit {
                            model.submitContinuousTypedPrompt()
                        }

                    let canSendTyped = !model.continuousComposerText
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                    Button {
                        model.submitContinuousTypedPrompt()
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(canSendTyped ? Color.white : Color.secondary)
                            .frame(width: 22, height: 22)
                            .background(
                                Circle().fill(
                                    canSendTyped ? Color.accentColor : Color.primary.opacity(0.08)
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSendTyped)
                    .help("发送输入内容 (Return)")
                    .accessibilityLabel("发送")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .onAppear {
                    isComposerFocused = true
                }
            }
        }
        .frame(width: contentSize.width, height: contentSize.height)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: isCompactPill)
        .contextMenu {
            if model.hasContinuousActiveWork {
                Button("打断") {
                    model.interruptCurrentWorkKeepingSession(reason: .userStopButton)
                }
            }
            Button("暂停") {
                model.pauseService(reason: "胶囊右键暂停", playEarcon: true)
            }
            Divider()
            Button(model.isContinuousComposerExpanded ? "收起打字框" : "展开打字框") {
                model.toggleContinuousComposer()
            }
            Button(model.voiceReplyEnabled ? "关闭语音播报" : "开启语音播报") {
                model.toggleVoiceReply()
            }
            Button("重置胶囊位置") {
                model.resetCapsulePosition()
            }
        }
    }

    private func routeBadgePill(_ route: VoiceRouteBadge) -> some View {
        let tint = routeAccentColor(route)
        return HStack(spacing: 3) {
            Image(systemName: route.systemImage)
                .font(.system(size: 8.5, weight: .bold))
            Text(route.shortTitle)
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(
            Capsule().fill(tint.opacity(colorScheme == .dark ? 0.20 : 0.13))
        )
        .help(route.helpDescription)
    }

    @ViewBuilder
    private var continuousLeftIndicator: some View {
        if model.isContinuousToolExecuting {
            Image(systemName: "bolt.fill")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(Color.accentColor)
                .symbolEffect(.pulse)
        } else if model.isAssistantSpeaking {
            compactSpeakingBars
        } else if !model.bridgeConnected {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.secondary)
        } else if model.isTargetSessionBusy && model.partialPreviewText.isEmpty && model.assistantReplyPreview.isEmpty {
            ProgressView()
                .controlSize(.mini)
        } else {
            compactWaveformBars
        }
    }

    private var compactSpeakingBars: some View {
        let heights: [CGFloat] = [8, 14, 12, 7]
        return HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                Capsule()
                    .fill(Color.accentColor.gradient)
                    .frame(width: 2.5, height: heights[i])
            }
        }
    }

    private var compactWaveformBars: some View {
        let lvl = max(0.15, model.audioLevel)
        let heights: [CGFloat] = [
            CGFloat(4 + lvl * 8),
            CGFloat(7 + lvl * 9),
            CGFloat(10 + lvl * 6),
            CGFloat(5 + lvl * 9)
        ]
        return HStack(spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                Capsule()
                    .fill(Color.red.gradient)
                    .frame(width: 2.5, height: min(16, heights[i]))
                    .animation(.easeOut(duration: 0.08), value: model.audioLevel)
            }
        }
    }

    private func standardListeningView(handsFree: Bool) -> some View {
        HStack(spacing: 12) {
            waveformBars
                .frame(width: 28, height: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.partialPreviewText.isEmpty ? "正在聆听（松手发送 · Esc 取消）…" : model.partialPreviewText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(model.partialPreviewText.isEmpty ? Color.secondary : Color.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if handsFree {
                Button {
                    model.finishPushToTalk()
                } label: {
                    Text("发送")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.accentColor))
                }
                .buttonStyle(.plain)
            }

            Button {
                model.cancelRecordingIfActive()
                model.transitionToIdle()
            } label: {
                Text("取消")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(model.isHoveringCancelZone ? Color.white : Color.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().fill(model.isHoveringCancelZone ? Color.red : Color.primary.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 392, height: 60)
    }

    private var waveformBars: some View {
        let lvl = max(0.15, model.audioLevel)
        let heights: [CGFloat] = [
            CGFloat(6 + lvl * 12),
            CGFloat(10 + lvl * 14),
            CGFloat(14 + lvl * 10),
            CGFloat(8 + lvl * 13)
        ]
        return HStack(spacing: 3) {
            ForEach(0..<4, id: \.self) { i in
                Capsule()
                    .fill(Color.red.gradient)
                    .frame(width: 3.5, height: min(22, heights[i]))
                    .animation(.easeOut(duration: 0.08), value: model.audioLevel)
            }
        }
    }

    // 2. Thinking Capsule
    private var thinkingView: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text("正在规划…")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary)
            Spacer()
            stopPillButton
        }
        .padding(.horizontal, 16)
        .frame(width: 272, height: 40)
    }

    // 3. Executing Capsule
    private func executingView(summary: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(Color.accentColor)
                .symbolEffect(.pulse)
            Text(summary)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            stopPillButton
        }
        .padding(.horizontal, 16)
        .frame(width: 332, height: 42)
    }

    private var stopPillButton: some View {
        Button {
            model.triggerImmediateStop(reason: .userStopButton, showHUD: true)
        } label: {
            Text("打断")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.red))
        }
        .buttonStyle(.plain)
    }

    // 4. Phase 2 Independent Confirmation Card (Expanded downward from capsule)
    private var confirmationCardView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text("高危操作需独立确认")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if let hash = model.pendingConfirmation?.planHash {
                    Text("#\(hash.prefix(8))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color.secondary)
                }
            }

            if let req = model.pendingConfirmation {
                VStack(alignment: .leading, spacing: 5) {
                    let appWindow = [req.appName, req.windowTitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                    confirmRow("目标窗口", appWindow.isEmpty ? req.targetSummary : appWindow)
                    confirmRow("动作类型", req.actionTypeLabel ?? req.actionSummary)
                    confirmRow("操作内容", req.contentPreview)
                    confirmRow("执行后果", req.consequence)
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { await model.approvePendingConfirmation() }
                } label: {
                    Text("确认执行")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.orange))
                }
                .buttonStyle(.plain)

                Button {
                    Task { await model.rejectPendingConfirmation() }
                } label: {
                    Text("取消")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.primary.opacity(0.10)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(width: 422)
    }

    private func confirmRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color.secondary)
                .frame(width: 52, alignment: .leading)
            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(Color.primary)
                .lineLimit(2)
        }
    }

    // 5. Completed Capsule
    private func completedView(summary: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.green)
            Text(summary)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                model.transitionToIdle()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .frame(width: 320, height: 40)
        .contentShape(Rectangle())
        .onTapGesture {
            model.transitionToIdle()
        }
    }

    // 6. Interrupted / Error Capsule
    private func interruptedView(reason: String, isWarning: Bool) -> some View {
        let isPermissionPrompt = reason.contains("权限")
        return HStack(spacing: 8) {
            Image(systemName: isWarning ? "exclamationmark.circle.fill" : "pause.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isWarning ? Color.orange : Color.secondary)
            Text(reason)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if isPermissionPrompt {
                Button {
                    Task { await model.requestPermissions() }
                } label: {
                    Text("去授权")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.orange))
                }
                .buttonStyle(.plain)
            }
            Button {
                model.transitionToIdle()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .frame(width: isPermissionPrompt ? 412 : 360, height: 42)
        .contentShape(Rectangle())
        .onTapGesture {
            model.transitionToIdle()
        }
    }

    // 7. Fallback Manual Text Input Capsule (only when offline ASR or DSH Bridge is unavailable)
    private func fallbackInputView(reason: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "keyboard")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                Spacer()
                Button {
                    model.fallbackDraftText = ""
                    model.transitionToIdle()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.secondary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                TextField("输入指令并手动提交给 DSH 当前会话…", text: $model.fallbackDraftText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
                    .onSubmit {
                        let txt = model.fallbackDraftText
                        Task { await model.deliverTextToDSH(txt) }
                    }

                Button("提交") {
                    let txt = model.fallbackDraftText
                    Task { await model.deliverTextToDSH(txt) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.fallbackDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 422)
    }
}

private struct CapsuleIconButton: View {
    enum Style {
        case subtle
        case muted
        case tinted(Color)
        case destructive
    }

    let systemName: String
    let style: Style
    var iconSize: CGFloat = 11.5
    var iconWeight: Font.Weight = .medium
    let helpText: String
    let accessibilityLabel: String
    let action: () -> Void

    @State private var isHovered = false

    private var foregroundColor: Color {
        switch style {
        case .subtle:
            return isHovered ? Color.primary : Color.primary.opacity(0.75)
        case .muted:
            return isHovered ? Color.primary.opacity(0.85) : Color.secondary
        case .tinted(let color):
            return color
        case .destructive:
            return Color.white
        }
    }

    private var backgroundColor: Color {
        switch style {
        case .subtle, .muted:
            return isHovered ? Color.primary.opacity(0.10) : Color.clear
        case .tinted(let color):
            return color.opacity(isHovered ? 0.24 : 0.16)
        case .destructive:
            return isHovered ? Color.red : Color.red.opacity(0.92)
        }
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: iconWeight))
                .foregroundStyle(foregroundColor)
                .frame(width: 20, height: 20)
                .background(Circle().fill(backgroundColor))
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .help(helpText)
        .accessibilityLabel(accessibilityLabel)
    }
}

