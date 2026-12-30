import Foundation

/// System permissions used by VoiceDesk, with the exact System Settings destination for each one.
public enum SystemPermission: String, Sendable, CaseIterable {
    case microphone
    case speechRecognition
    case accessibility
    case screenRecording

    public var displayName: String {
        switch self {
        case .microphone: return "麦克风"
        case .speechRecognition: return "语音识别"
        case .accessibility: return "辅助功能"
        case .screenRecording: return "屏幕录制"
        }
    }

    public var settingsURL: URL {
        let pane: String
        switch self {
        case .microphone:
            pane = "Privacy_Microphone"
        case .speechRecognition:
            pane = "Privacy_Speech"
        case .accessibility:
            pane = "Privacy_Accessibility"
        case .screenRecording:
            pane = "Privacy_ScreenCapture"
        }
        // These are fixed Apple URL constants, not user-provided strings.
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }
}

/// Pure policy for the guided authorization flow. Only one settings pane is opened at a time.
public enum PermissionGuidance {
    public static func firstMissing(
        microphoneAuthorized: Bool,
        speechRecognitionAuthorized: Bool,
        accessibilityAuthorized: Bool
    ) -> SystemPermission? {
        if !microphoneAuthorized { return .microphone }
        if !speechRecognitionAuthorized { return .speechRecognition }
        if !accessibilityAuthorized { return .accessibility }
        return nil
    }
}
