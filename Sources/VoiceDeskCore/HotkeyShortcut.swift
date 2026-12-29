import AppKit
import Carbon.HIToolbox
import Foundation

public enum HotkeyValidationError: LocalizedError, Equatable, Sendable {
    case escapeReserved
    case modifierOnlyKey
    case missingModifier

    public var errorDescription: String? {
        switch self {
        case .escapeReserved:
            return "Esc 用于取消，不能设为快捷键"
        case .modifierOnlyKey:
            return "请再按一个字母、数字或功能键"
        case .missingModifier:
            return "请搭配修饰键（⌃ ⌥ ⌘ ⇧）一起按，避免影响打字"
        }
    }
}

/// A configurable global hotkey combination persisted as Codable keyCode + modifier flags.
public struct HotkeyShortcut: Codable, Equatable, Sendable {
    public static let relevantModifiers: NSEvent.ModifierFlags = [.control, .option, .command, .shift]

    public let keyCode: UInt16
    public let modifiersRawValue: UInt

    public init(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifiersRawValue = modifierFlags.intersection(Self.relevantModifiers).rawValue
    }

    public var modifierFlags: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifiersRawValue).intersection(Self.relevantModifiers)
    }

    public func matches(keyCode candidateKeyCode: UInt16, modifierFlags candidateFlags: NSEvent.ModifierFlags) -> Bool {
        guard candidateKeyCode == keyCode else { return false }
        return candidateFlags.intersection(Self.relevantModifiers) == modifierFlags
    }

    public func matches(event: NSEvent) -> Bool {
        matches(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
    }

    public static func validationError(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags
    ) -> HotkeyValidationError? {
        if keyCode == UInt16(kVK_Escape) {
            return .escapeReserved
        }
        let modifierOnlyCodes: Set<UInt16> = [
            UInt16(kVK_Shift), UInt16(kVK_RightShift), UInt16(kVK_Command), UInt16(kVK_RightCommand),
            UInt16(kVK_Option), UInt16(kVK_RightOption), UInt16(kVK_Control), UInt16(kVK_RightControl),
            UInt16(kVK_CapsLock), UInt16(kVK_Function)
        ]
        if modifierOnlyCodes.contains(keyCode) {
            return .modifierOnlyKey
        }
        let relevant = modifierFlags.intersection(relevantModifiers)
        if relevant.isEmpty && !isFunctionKey(keyCode) {
            return .missingModifier
        }
        return nil
    }

    /// Advisory warning for combinations commonly claimed by macOS itself.
    public var systemConflictHint: String? {
        let flags = modifierFlags
        if keyCode == UInt16(kVK_Space) && (flags == [.command] || flags == [.control]) {
            return "该组合可能被系统输入法切换占用"
        }
        if keyCode == UInt16(kVK_Tab) && flags == [.command] {
            return "⌘Tab 由系统切换应用占用，可能无法触发"
        }
        return nil
    }

    /// Compact macOS menu-style label such as `⌃⌥J`, `⌥Space`, or `F5`.
    public var compactLabel: String {
        Self.modifierPrefix(for: modifierFlags) + Self.keyLabel(for: keyCode)
    }

    public static func modifierPrefix(for flags: NSEvent.ModifierFlags) -> String {
        let relevant = flags.intersection(relevantModifiers)
        var prefix = ""
        if relevant.contains(.control) { prefix += "⌃" }
        if relevant.contains(.option) { prefix += "⌥" }
        if relevant.contains(.shift) { prefix += "⇧" }
        if relevant.contains(.command) { prefix += "⌘" }
        return prefix
    }

    public static func isFunctionKey(_ keyCode: UInt16) -> Bool {
        functionKeyLabels[keyCode] != nil
    }

    public static func keyLabel(for keyCode: UInt16) -> String {
        if let label = specialKeyLabels[keyCode] { return label }
        if let label = functionKeyLabels[keyCode] { return label }
        if let label = ansiKeyLabels[keyCode] { return label }
        return "键\(keyCode)"
    }

    private static let specialKeyLabels: [UInt16: String] = [
        UInt16(kVK_Return): "↵",
        UInt16(kVK_Tab): "Tab",
        UInt16(kVK_Space): "Space",
        UInt16(kVK_Delete): "⌫",
        UInt16(kVK_ForwardDelete): "⌦",
        UInt16(kVK_Home): "Home",
        UInt16(kVK_End): "End",
        UInt16(kVK_PageUp): "PgUp",
        UInt16(kVK_PageDown): "PgDn",
        UInt16(kVK_LeftArrow): "←",
        UInt16(kVK_UpArrow): "↑",
        UInt16(kVK_RightArrow): "→",
        UInt16(kVK_DownArrow): "↓"
    ]

    private static let functionKeyLabels: [UInt16: String] = [
        UInt16(kVK_F1): "F1", UInt16(kVK_F2): "F2", UInt16(kVK_F3): "F3", UInt16(kVK_F4): "F4",
        UInt16(kVK_F5): "F5", UInt16(kVK_F6): "F6", UInt16(kVK_F7): "F7", UInt16(kVK_F8): "F8",
        UInt16(kVK_F9): "F9", UInt16(kVK_F10): "F10", UInt16(kVK_F11): "F11", UInt16(kVK_F12): "F12",
        UInt16(kVK_F13): "F13", UInt16(kVK_F14): "F14", UInt16(kVK_F15): "F15", UInt16(kVK_F16): "F16",
        UInt16(kVK_F17): "F17", UInt16(kVK_F18): "F18", UInt16(kVK_F19): "F19", UInt16(kVK_F20): "F20"
    ]

    private static let ansiKeyLabels: [UInt16: String] = [
        UInt16(kVK_ANSI_A): "A", UInt16(kVK_ANSI_B): "B", UInt16(kVK_ANSI_C): "C", UInt16(kVK_ANSI_D): "D",
        UInt16(kVK_ANSI_E): "E", UInt16(kVK_ANSI_F): "F", UInt16(kVK_ANSI_G): "G", UInt16(kVK_ANSI_H): "H",
        UInt16(kVK_ANSI_I): "I", UInt16(kVK_ANSI_J): "J", UInt16(kVK_ANSI_K): "K", UInt16(kVK_ANSI_L): "L",
        UInt16(kVK_ANSI_M): "M", UInt16(kVK_ANSI_N): "N", UInt16(kVK_ANSI_O): "O", UInt16(kVK_ANSI_P): "P",
        UInt16(kVK_ANSI_Q): "Q", UInt16(kVK_ANSI_R): "R", UInt16(kVK_ANSI_S): "S", UInt16(kVK_ANSI_T): "T",
        UInt16(kVK_ANSI_U): "U", UInt16(kVK_ANSI_V): "V", UInt16(kVK_ANSI_W): "W", UInt16(kVK_ANSI_X): "X",
        UInt16(kVK_ANSI_Y): "Y", UInt16(kVK_ANSI_Z): "Z",
        UInt16(kVK_ANSI_0): "0", UInt16(kVK_ANSI_1): "1", UInt16(kVK_ANSI_2): "2", UInt16(kVK_ANSI_3): "3",
        UInt16(kVK_ANSI_4): "4", UInt16(kVK_ANSI_5): "5", UInt16(kVK_ANSI_6): "6", UInt16(kVK_ANSI_7): "7",
        UInt16(kVK_ANSI_8): "8", UInt16(kVK_ANSI_9): "9",
        UInt16(kVK_ANSI_Minus): "-", UInt16(kVK_ANSI_Equal): "=",
        UInt16(kVK_ANSI_LeftBracket): "[", UInt16(kVK_ANSI_RightBracket): "]",
        UInt16(kVK_ANSI_Backslash): "\\", UInt16(kVK_ANSI_Semicolon): ";",
        UInt16(kVK_ANSI_Quote): "'", UInt16(kVK_ANSI_Comma): ",",
        UInt16(kVK_ANSI_Period): ".", UInt16(kVK_ANSI_Slash): "/",
        UInt16(kVK_ANSI_Grave): "`"
    ]
}
