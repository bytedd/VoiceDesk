import AppKit
import SwiftUI
import VoiceDeskCore

// MARK: - Control Layer: Modern Control Center Popover (Zero Dock Icon, Zero Persistent Window, Zero Session Binding)

struct MenuBarPopoverView: View {
    @Bindable var model: VoiceDeskViewModel
    let onClose: () -> Void
    let onQuit: () -> Void

    @State private var isHoveringSpeak = false
    @State private var isHoveringQuit = false
    @State private var isRefreshing = false

    private let hotkeyColumns = [
        GridItem(.flexible(), spacing: 7),
        GridItem(.flexible(), spacing: 7)
    ]

    var body: some View {
        VStack(spacing: 12) {
            headerSection
            speakHeroButton
            permissionsSection
            hotkeySection
            settingsCard
            footerBar
        }
        .padding(14)
        .frame(width: 316)
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: model.isServiceEnabled)
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: model.isHoldingToTalk)
        .animation(.easeOut(duration: 0.16), value: model.hotkeyPreset)
    }

    // 1. Header: App Badge + Live Status + Native Switch
    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        model.isServiceEnabled
                            ? LinearGradient(
                                colors: [Color.accentColor, Color.accentColor.opacity(0.75)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            : LinearGradient(
                                colors: [Color.primary.opacity(0.14), Color.primary.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                    )
                    .frame(width: 34, height: 34)

                Image(systemName: model.isServiceEnabled ? "waveform" : "waveform.slash")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(model.isServiceEnabled ? Color.white : Color.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("VoiceDesk")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.primary)

                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isServiceEnabled ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6.5, height: 6.5)
                    Text(headerStatusLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.secondary)
                }
            }

            Spacer()

            if model.isServiceEnabled && !model.continuousVoiceEnabled {
                Button {
                    onClose()
                    model.pauseService(reason: "菜单栏暂停", playEarcon: false)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "pause.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("暂停")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.07))
                    )
                }
                .buttonStyle(.plain)
                .help("暂停（停止监听与所有后台运行，需在菜单栏手动开启）")
            }
        }
    }

    private var headerStatusLabel: String {
        if !model.isServiceEnabled { return "已暂停" }
        if model.continuousVoiceEnabled { return "监听中" }
        return "待命中"
    }

    // 2. Hero Primary Action Button (Single unmistakable 开启 / 暂停 / 立即说话 control)
    private var speakHeroButton: some View {
        Button {
            onClose()
            model.triggerSpeakFromMenuBar()
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.22))
                        .frame(width: 28, height: 28)
                    Image(systemName: heroIcon)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(heroTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.white)
                    Text(heroSubtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.white.opacity(0.84))
                }

                Spacer()

                if model.isServiceEnabled {
                    Text(model.isCustomHotkeySelected
                         ? model.activeHotkeyShortcut.compactLabel
                         : shortHotkeyLabel(model.hotkeyPreset))
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.white.opacity(0.20))
                        )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(heroBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
            )
            .scaleEffect(isHoveringSpeak ? 1.008 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { isHoveringSpeak = $0 }
    }

    private var heroBackground: AnyShapeStyle {
        if !model.isServiceEnabled {
            return AnyShapeStyle(LinearGradient(
                colors: [
                    Color.accentColor.opacity(isHoveringSpeak ? 1.0 : 0.92),
                    Color.accentColor.opacity(isHoveringSpeak ? 0.86 : 0.76)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
        }
        if model.isHoldingToTalk || model.continuousVoiceEnabled {
            return AnyShapeStyle(LinearGradient(
                colors: [Color.red, Color.red.opacity(0.82)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
        }
        return AnyShapeStyle(LinearGradient(
            colors: [
                Color.accentColor.opacity(isHoveringSpeak ? 1.0 : 0.92),
                Color.accentColor.opacity(isHoveringSpeak ? 0.86 : 0.76)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        ))
    }

    private var heroIcon: String {
        if !model.isServiceEnabled { return "play.fill" }
        if model.continuousVoiceEnabled { return "pause.fill" }
        return model.isHoldingToTalk ? "stop.fill" : "mic.fill"
    }

    private var heroTitle: String {
        if !model.isServiceEnabled { return "开启" }
        if model.continuousVoiceEnabled { return "暂停" }
        return model.isHoldingToTalk ? "结束说话并发送" : "立即说话"
    }

    private var heroSubtitle: String {
        if !model.isServiceEnabled {
            return "已静默休眠 · 点击手动开启监听与后台服务"
        }
        if model.continuousVoiceEnabled {
            return "停止监听与所有后台运行 · 需在菜单栏手动开启"
        }
        return model.isHoldingToTalk ? "点击完成本次语音指令" : "按住快捷键或点击免手触发"
    }

    // 3. Permissions 3-Card Grid
    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("系统权限")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if model.needsAuthorization {
                    Button {
                        Task { await model.requestPermissions() }
                    } label: {
                        HStack(spacing: 4) {
                            if model.activePermissionRequest != nil {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                            Text(model.activePermissionRequest == nil ? "一键授权" : "正在授权")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.orange)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(model.activePermissionRequest != nil)
                    .help("依次请求所需权限；若已拒绝，则打开对应的系统设置")
                }
            }

            HStack(spacing: 7) {
                PermissionTile(
                    icon: model.micPermissionOK ? "mic.fill" : "mic.slash.fill",
                    title: "麦克风",
                    granted: model.micPermissionOK,
                    statusLabel: microphoneStatusLabel,
                    busy: model.activePermissionRequest != nil
                ) {
                    Task { await model.requestPermission(.microphone) }
                }
                .disabled(model.micPermissionOK || model.activePermissionRequest != nil)

                PermissionTile(
                    icon: model.selectedEngine == .sherpaOnnx ? "cpu" : "waveform.and.mic",
                    title: model.selectedEngine == .sherpaOnnx ? "本地模型" : "离线语音",
                    granted: model.speechPermissionOK,
                    statusLabel: speechStatusLabel,
                    busy: model.activePermissionRequest != nil && model.selectedEngine == .appleSpeech
                ) {
                    if model.selectedEngine == .sherpaOnnx {
                        model.showSherpaSetup()
                    } else {
                        Task { await model.requestPermission(.speechRecognition) }
                    }
                }
                .disabled(model.speechPermissionOK || model.activePermissionRequest != nil)

                PermissionTile(
                    icon: "hand.raised.fill",
                    title: "辅助功能",
                    granted: model.axTrusted,
                    statusLabel: model.axTrusted ? "已授权" : "去设置",
                    busy: model.activePermissionRequest != nil
                ) {
                    Task { await model.requestPermission(.accessibility) }
                }
                .disabled(model.axTrusted || model.activePermissionRequest != nil)
            }

            if let notice = model.permissionNotice {
                permissionNoticeView(notice)
            }
        }
    }

    private var microphoneStatusLabel: String {
        switch model.capabilities.microphoneAuthorizationStatus {
        case "authorized": return "已授权"
        case "notDetermined": return "授权"
        case "restricted": return "受限制"
        default: return "去设置"
        }
    }

    private var speechStatusLabel: String {
        if model.selectedEngine == .sherpaOnnx {
            return model.speechPermissionOK ? "已就绪" : "去配置"
        }
        switch model.capabilities.authorizationStatus {
        case "authorized": return model.speechPermissionOK ? "已就绪" : "检查资源"
        case "notDetermined": return "授权"
        case "restricted": return "受限制"
        default: return "去设置"
        }
    }

    private func permissionNoticeView(_ notice: PermissionNotice) -> some View {
        let icon: String
        let color: Color
        switch notice.tone {
        case .info:
            icon = "info.circle.fill"
            color = .accentColor
        case .success:
            icon = "checkmark.circle.fill"
            color = .green
        case .error:
            icon = "exclamationmark.circle.fill"
            color = .orange
        }

        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                .padding(.top, 1)
            Text(notice.text)
                .font(.system(size: 10.5))
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                model.clearPermissionNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.secondary)
            }
            .buttonStyle(.plain)
            .help("关闭提示")
            .accessibilityLabel("关闭权限提示")
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(color.opacity(0.08))
        )
        .help(notice.text)
    }

    // 4. Visual Keycap Hotkey Picker
    private var hotkeySection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(model.continuousVoiceEnabled ? "暂停快捷键（运行中点按暂停）" : "按住说话快捷键")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.secondary)

            LazyVGrid(columns: hotkeyColumns, spacing: 7) {
                ForEach(HotkeyPreset.allCases) { preset in
                    let selected = (!model.isCustomHotkeySelected && preset == model.hotkeyPreset)
                    Button {
                        model.setHotkeyPreset(preset)
                    } label: {
                        HStack(spacing: 5) {
                            Text(shortHotkeyLabel(preset))
                                .font(.system(size: 11.5, weight: selected ? .semibold : .medium, design: .rounded))
                                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                            Spacer(minLength: 0)
                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(selected ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.045))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(
                                    selected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                                    lineWidth: selected ? 1.1 : 0.7
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            Button {
                if model.isRecordingHotkey {
                    model.cancelHotkeyRecording()
                } else {
                    model.startHotkeyRecording()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(customRowHighlight ? Color.accentColor : Color.secondary)
                    Text("自定义")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.secondary)
                    Spacer(minLength: 4)
                    Text(customShortcutTrailingLabel)
                        .font(.system(size: 11.5, weight: customRowHighlight ? .semibold : .medium, design: .rounded))
                        .foregroundStyle(customRowHighlight ? Color.accentColor : Color.primary)
                    if model.isCustomHotkeySelected && !model.isRecordingHotkey {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(customRowHighlight ? Color.accentColor.opacity(0.13) : Color.primary.opacity(0.045))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(
                            customRowHighlight ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                            lineWidth: customRowHighlight ? 1.1 : 0.7
                        )
                )
            }
            .buttonStyle(.plain)
            .help("点击后按下新的快捷键组合，Esc 取消录制")
            .accessibilityLabel("自定义快捷键")

            if let hint = customHotkeyHint {
                Text(hint.text)
                    .font(.system(size: 10))
                    .foregroundStyle(hint.isWarning ? Color.orange : Color.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var customRowHighlight: Bool {
        model.isRecordingHotkey || model.isCustomHotkeySelected
    }

    private var customShortcutTrailingLabel: String {
        if model.isRecordingHotkey { return "按下快捷键…" }
        return model.customHotkey?.compactLabel ?? "点击录制"
    }

    private var customHotkeyHint: (text: String, isWarning: Bool)? {
        if model.isRecordingHotkey {
            if let error = model.hotkeyRecordingError {
                return (error, true)
            }
            return ("请按下新组合键（需含修饰键，Esc 取消）", false)
        }
        if model.isCustomHotkeySelected, let conflict = model.customHotkey?.systemConflictHint {
            return (conflict, true)
        }
        return nil
    }

    // 5. Grouped Model, Engine, Phase 3 Crop & Connection Health Card
    private var settingsCard: some View {
        VStack(spacing: 0) {
            modelSection

            if let error = model.dshModelError {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.orange)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .help(error)
            }

            Divider().opacity(0.45).padding(.horizontal, 12)

            HStack(spacing: 8) {
                Text("触发方式")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.primary)
                Spacer()
                HStack(spacing: 2) {
                    triggerModeSegment(title: "持续监听", continuous: true)
                    triggerModeSegment(title: "按住说话", continuous: false)
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 12)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("语音播报")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary)
                    Text("本机流式朗读回复 · 开口或按 Esc 打断")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.voiceReplyEnabled },
                    set: { model.setVoiceReplyEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel("语音播报")
                .help("开启或关闭本机语音朗读回复（不影响麦克风监听）")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 12)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("本地快脑 & 真人音色 (MLX)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary)
                    Text(model.localFastBrainEnabled ? model.fastBrainStatusText : "已关闭 · 语音直连 DSH")
                        .font(.system(size: 10))
                        .foregroundStyle(model.fastBrainReady ? Color.green : Color.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.localFastBrainEnabled },
                    set: { model.setLocalFastBrainEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel("本地快脑")
                .help("使用 LLM_Models/ 下的本地 Qwen3.5-4B + Qwen3-TTS 实现秒级开口与真人音色，复杂任务异步交给 DSH")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 12)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("跟随当前 DSH 会话")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary)
                    Text(model.followActiveDshSession ? "语音直接口述到当前活跃编程会话" : "默认独立语音会话 · 30 分钟/20 轮自动滚动，不碰编程任务")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.followActiveDshSession },
                    set: { model.setFollowActiveDshSession($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel("跟随当前 DSH 会话")
                .help("关闭时使用独立语音助手会话；开启时直接附着到当前活跃 DSH 会话")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 12)

            // Engine segmented pill
            HStack(spacing: 8) {
                Text("离线引擎")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.primary)
                Spacer()
                HStack(spacing: 2) {
                    engineSegment(title: "Apple", kind: .appleSpeech)
                    engineSegment(title: "sherpa", kind: .sherpaOnnx)
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 12)

            // Tier-1.5 Local MLX Vision toggle (on-device Qwen3.5-4B, zero cloud upload)
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("本地视觉看屏 (MLX)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary)
                    Text(localVisionSubtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(localVisionSubtitleColor)
                }
                Spacer(minLength: 4)
                if model.localFastBrainEnabled && model.localVisionEnabled && !model.screenRecordingTrusted {
                    Button("去授权") {
                        Task { await model.requestPermission(.screenRecording) }
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize()
                    .help("开启「屏幕录制」权限后，本地 Qwen3.5-4B 可按需看屏（零云端上传）")
                }
                Toggle("", isOn: Binding(
                    get: { model.localVisionEnabled },
                    set: { model.setLocalVisionEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(!model.localFastBrainEnabled)
                .accessibilityLabel("本地视觉看屏")
                .help("按需使用本机 Qwen3.5-4B 原生视觉看当前前台窗口，零像素上传云端")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 12)

            // Phase 3 Cloud Visual Crop toggle (DSH fallback)
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("云端视觉裁剪兜底 (DSH)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.primary)
                    Text(model.allowVisualCrop ? "已开启 · 允许将裁剪截图发给 DSH 模型" : "默认关闭 · 仅本地 OCR / MLX 看屏")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { model.allowVisualCrop },
                    set: { newVal in
                        model.allowVisualCrop = newVal
                        Task { _ = await model.ensureDefaultGlobalLease() }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel("云端视觉裁剪兜底")
                .help("仅在本地 AX / OCR 与本地 MLX 视觉都无法处理时，授权 MCP 向后台 DSH 发送裁剪区域 PNG")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().opacity(0.45).padding(.horizontal, 12)

            // Connection Status Strip + Diagnostics + Reset Position + Refresh
            HStack(spacing: 4) {
                connectionPill(label: "MCP", connected: model.controlConnected)
                connectionPill(label: "DSH", connected: model.bridgeConnected)
                if model.localFastBrainEnabled {
                    connectionPill(label: "MLX", connected: model.fastBrainReady)
                }
                Spacer(minLength: 2)
                if model.bridgeConnected && !model.followActiveDshSession {
                    Button("新对话") {
                        Task { await model.startFreshDedicatedVoiceSession() }
                    }
                    .font(.system(size: 10, weight: .medium))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .fixedSize()
                    .help("立即新开一个干净的 VoiceDesk 独立语音对话（不影响当前编程会话）")
                }
                Button("诊断") {
                    onClose()
                    model.openDiagnosticsWindow()
                }
                .font(.system(size: 10, weight: .medium))
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .fixedSize()
                .help("查看音频设备、耳机免回声状态、实时音量与最近语音事件日志")

                if model.isContinuousSessionActive {
                    Button {
                        model.resetCapsulePosition()
                    } label: {
                        Image(systemName: "arrow.up.to.line.compact")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.secondary)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.primary.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                    .help("重置悬浮胶囊位置到屏幕顶部居中")
                }
                Button {
                    isRefreshing = true
                    model.refreshPermissions()
                    Task {
                        await model.probeConnections()
                        _ = await model.ensureDefaultGlobalLease()
                        try? await Task.sleep(for: .milliseconds(350))
                        isRefreshing = false
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                        .rotationEffect(.degrees(isRefreshing ? 360 : 0))
                        .animation(isRefreshing ? .linear(duration: 0.6).repeatForever(autoreverses: false) : .default, value: isRefreshing)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .help("刷新权限与连接状态")
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
        )
    }

    private var localVisionSubtitle: String {
        if !model.localFastBrainEnabled {
            return "需先开启本地快脑 (MLX)"
        }
        if !model.localVisionEnabled {
            return "已关闭 · 看屏任务直交 DSH"
        }
        if !model.screenRecordingTrusted {
            return "需授权「屏幕录制」才能本地看屏"
        }
        if model.fastBrainVisionReady {
            return "Qwen3.5-4B 原生看屏 · 零云端上传"
        }
        return model.isServiceEnabled ? "等待 MLX 视觉就绪 · 零云端上传" : "已暂停 · 零云端上传"
    }

    private var localVisionSubtitleColor: Color {
        if model.localFastBrainEnabled && model.localVisionEnabled {
            if !model.screenRecordingTrusted { return .orange }
            if model.fastBrainVisionReady { return .green }
        }
        return .secondary
    }

    private var modelSection: some View {
        HStack(spacing: 8) {
            Text("执行模型")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.primary)
            Spacer()
            Menu {
                Button("恢复默认") {
                    Task { await model.restoreDshDefaultModel() }
                }
                .disabled(model.isUsingDshDefaultModel)

                Text(model.dshEffectiveDefaultLabel)

                Divider()

                if model.isDshModelLoading, model.dshModelState == nil {
                    Text("正在读取模型…")
                } else if model.dshModelState?.providers.isEmpty != false {
                    Text("暂无可用模型")
                } else {
                    ForEach(model.dshModelState?.providers ?? []) { provider in
                        Section(provider.name) {
                            ForEach(provider.models) { item in
                                Button {
                                    Task { await model.selectDshModel(provider: item.provider, model: item.model) }
                                } label: {
                                    HStack {
                                        Text(item.name)
                                        Spacer()
                                        if model.dshModelState?.current.provider == item.provider,
                                           model.dshModelState?.current.model == item.model {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if let failures = model.dshModelState?.failures, !failures.isEmpty {
                    Divider()
                    Text("部分提供方不可用：\(failures.joined(separator: "、"))")
                }
            } label: {
                HStack(spacing: 4) {
                    if model.isDshModelLoading || model.isSelectingDshModel {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(model.dshCurrentModelTitle)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 168)
                }
            }
            .menuStyle(.borderlessButton)
            .disabled(
                !model.bridgeConnected
                || model.isSelectingDshModel
                || (model.isDshModelLoading && model.dshModelState == nil)
            )
            .accessibilityLabel("执行模型")
            .accessibilityValue(model.dshCurrentModelTitle)
            .help("默认优先使用 DSH 辅助模型，未设置时退化到默认主模型；也可手动指定当前会话模型")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func triggerModeSegment(title: String, continuous: Bool) -> some View {
        let active = (model.continuousVoiceEnabled == continuous)
        return Button {
            if model.continuousVoiceEnabled != continuous {
                model.setContinuousVoiceEnabled(continuous)
            }
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(active ? Color(nsColor: .controlBackgroundColor) : Color.clear)
                        .shadow(color: active ? Color.black.opacity(0.08) : .clear, radius: 1.5, y: 0.5)
                )
        }
        .buttonStyle(.plain)
    }

    private func engineSegment(title: String, kind: ASREngineKind) -> some View {
        let active = (model.selectedEngine == kind)
        return Button {
            if model.selectedEngine != kind, model.isContinuousSessionActive {
                model.stopContinuousSession(resetHUD: false)
            }
            model.selectedEngine = kind
            model.refreshPermissions()
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                        .fill(active ? Color(nsColor: .controlBackgroundColor) : Color.clear)
                        .shadow(color: active ? Color.black.opacity(0.08) : .clear, radius: 1.5, y: 0.5)
                )
        }
        .buttonStyle(.plain)
    }

    private func connectionPill(label: String, connected: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(connected ? Color.green : Color.secondary.opacity(0.45))
                .frame(width: 5.5, height: 5.5)
            Text(label)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(connected ? Color.primary : Color.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 5.5)
        .padding(.vertical, 3)
        .background(
            Capsule().fill(connected ? Color.green.opacity(0.11) : Color.primary.opacity(0.05))
        )
        .fixedSize()
    }

    // 6. Footer Bar
    private var footerBar: some View {
        HStack {
            HStack(spacing: 4) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.secondary.opacity(0.8))
                Text("纯本地离线 · 零云端")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.secondary)
            }

            Spacer()

            Button {
                onQuit()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "power")
                        .font(.system(size: 10, weight: .semibold))
                    Text("退出")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(isHoveringQuit ? Color.red : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHoveringQuit ? Color.red.opacity(0.10) : Color.clear)
                )
            }
            .buttonStyle(.plain)
            .keyboardShortcut("q", modifiers: .command)
            .onHover { isHoveringQuit = $0 }
        }
        .padding(.top, 2)
    }

    private func shortHotkeyLabel(_ preset: HotkeyPreset) -> String {
        switch preset {
        case .optionSpace: return "⌥ Space"
        case .controlSpace: return "⌃ Space"
        case .optionCommandSpace: return "⌥ ⌘ Space"
        case .controlOptionSpace: return "⌃ ⌥ Space"
        }
    }
}

private struct PermissionTile: View {
    let icon: String
    let title: String
    let granted: Bool
    let statusLabel: String
    let busy: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                HStack {
                    Image(systemName: icon)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(granted ? Color.green : Color.orange)
                    Spacer()
                    if busy {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(granted ? Color.green : Color.orange)
                    }
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    Text(busy ? "请稍候" : statusLabel)
                        .font(.system(size: 10))
                        .foregroundStyle(granted || busy ? Color.secondary : Color.orange)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        granted
                            ? Color.primary.opacity(isHovering ? 0.075 : 0.045)
                            : Color.orange.opacity(isHovering ? 0.14 : 0.09)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        granted ? Color.primary.opacity(0.08) : Color.orange.opacity(0.35),
                        lineWidth: 0.8
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help("\(title)：\(statusLabel)")
    }
}
