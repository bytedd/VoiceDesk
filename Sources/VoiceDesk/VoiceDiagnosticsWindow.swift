import AppKit
import SwiftUI
import VoiceDeskCore

/// Lightweight non-blocking diagnostics window showing real-time audio route,
/// headphone echo-bypass state, live mic level, session/lease state, and recent ring-buffer events.
@MainActor
final class VoiceDiagnosticsWindowController {
    private var window: NSWindow?
    private var hostingController: NSHostingController<AnyView>?

    func show<Content: View>(rootView: Content) {
        let wrapped = AnyView(rootView)
        if let win = window, let hosting = hostingController {
            hosting.rootView = wrapped
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: wrapped)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "VoiceDesk 实时语音诊断"
        win.isReleasedWhenClosed = false
        win.minSize = NSSize(width: 440, height: 320)
        win.contentViewController = hosting
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        self.hostingController = hosting
        self.window = win
    }

    func close() {
        window?.close()
    }
}

struct VoiceDiagnosticsView: View {
    @Bindable var model: VoiceDeskViewModel
    @State private var copiedNotice = false

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Live hardware & route summary
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    statusChip(
                        title: model.currentAudioRoute.isHeadphoneOutput
                            ? "耳机模式（物理隔离）"
                            : (model.isHardwareAECActive ? "全双工硬件 AEC（VPIO）" : "扬声器回退模式（软件滤除）"),
                        icon: model.currentAudioRoute.isHeadphoneOutput
                            ? "headphones"
                            : (model.isHardwareAECActive ? "waveform.badge.mic" : "speaker.wave.2.fill"),
                        tint: (model.currentAudioRoute.isHeadphoneOutput || model.isHardwareAECActive) ? .green : .orange
                    )
                    statusChip(
                        title: model.leaseActive ? "Lease 活跃" : "Lease 未开启",
                        icon: model.leaseActive ? "lock.open.fill" : "lock.fill",
                        tint: model.leaseActive ? .accentColor : .secondary
                    )
                    statusChip(
                        title: model.bridgeConnected ? "DSH 已连通" : "DSH 未连通",
                        icon: "bolt.horizontal.fill",
                        tint: model.bridgeConnected ? .green : .red
                    )
                    Spacer()
                }

                HStack(spacing: 14) {
                    infoPair("输入设备", model.currentAudioRoute.inputDeviceName)
                    infoPair("输出设备", model.currentAudioRoute.outputDeviceName)
                }

                HStack(spacing: 14) {
                    infoPair("路由模式", model.followActiveDshSession ? "跟随当前 DSH 会话" : "独立语音助手")
                    infoPair("会话 ID", model.continuousSessionId.map { String($0.prefix(24)) } ?? "未绑定")
                }

                HStack(spacing: 8) {
                    Text("实时音量")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule()
                                .fill(model.audioLevel > 0.25 ? Color.green : Color.accentColor)
                                .frame(width: max(2, geo.size.width * min(1.0, max(0.0, model.audioLevel))))
                        }
                    }
                    .frame(height: 7)
                    Text(String(format: "%.0f%%", min(100, model.audioLevel * 100)))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )

            // Toolbar row
            HStack(spacing: 8) {
                Text("最近事件（\(model.diagnosticEntries.count)）")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if copiedNotice {
                    Text("已复制")
                        .font(.system(size: 11))
                        .foregroundStyle(.green)
                }
                Button("追踪文件") {
                    model.revealTurnTraceLogInFinder()
                }
                .controlSize(.small)
                .help("在 Finder 中打开结构化回合追踪日志 (~/.voicedesk/logs/voice-turns.jsonl)")
                Button("刷新设备") {
                    model.refreshAudioRouteInfo()
                }
                .controlSize(.small)
                Button("复制日志") {
                    model.copyDiagnosticsToClipboard()
                    copiedNotice = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedNotice = false
                    }
                }
                .controlSize(.small)
                Button("清空") {
                    model.clearDiagnostics()
                }
                .controlSize(.small)
            }

            // Event ring buffer list
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if model.diagnosticEntries.isEmpty {
                        Text("暂无诊断记录。说话、切换耳机或执行操作后会实时记录在这里。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 24)
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else {
                        ForEach(model.diagnosticEntries.reversed()) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(Self.timeFormatter.string(from: entry.timestamp))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 78, alignment: .leading)
                                Text(entry.kind.rawValue)
                                    .font(.system(size: 10, weight: .semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(kindColor(entry.kind).opacity(0.14)))
                                    .foregroundStyle(kindColor(entry.kind))
                                    .frame(width: 66, alignment: .center)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.summary)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                    if let detail = entry.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 3)
                            Divider().opacity(0.3)
                        }
                    }
                }
                .padding(8)
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.03))
            )
        }
        .padding(14)
        .frame(minWidth: 460, minHeight: 340)
    }

    private func infoPair(_ title: String, _ value: String) -> some View {
        HStack(spacing: 4) {
            Text("\(title)：")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statusChip(title: String, icon: String, tint: Color) -> some View {
        Label(title, systemImage: icon)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(tint.opacity(0.12)))
    }

    private func kindColor(_ kind: VoiceDiagnosticKind) -> Color {
        switch kind {
        case .asrFinal, .asrPartial: return .blue
        case .echoFiltered: return .orange
        case .stopCommand: return .red
        case .audioRoute: return .purple
        case .delivery: return .accentColor
        case .tts: return .teal
        case .lease, .focus: return .green
        case .mcpEvent, .system: return .secondary
        }
    }
}
