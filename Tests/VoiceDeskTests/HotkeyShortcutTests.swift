import AppKit
import Carbon.HIToolbox
import Testing
@testable import VoiceDeskCore

@Suite("Custom hotkey shortcut model")
struct HotkeyShortcutTests {
    @Test("Requires a modifier unless the key is a function key")
    func modifierRequirement() {
        #expect(HotkeyShortcut.validationError(keyCode: UInt16(kVK_ANSI_J), modifierFlags: []) == .missingModifier)
        #expect(HotkeyShortcut.validationError(keyCode: UInt16(kVK_Space), modifierFlags: [.shift]) == nil)
        #expect(HotkeyShortcut.validationError(keyCode: UInt16(kVK_F5), modifierFlags: []) == nil)
        #expect(HotkeyShortcut.validationError(keyCode: UInt16(kVK_ANSI_J), modifierFlags: [.command]) == nil)
    }

    @Test("Rejects Escape and standalone modifier keys")
    func reservedKeys() {
        #expect(HotkeyShortcut.validationError(keyCode: UInt16(kVK_Escape), modifierFlags: [.command]) == .escapeReserved)
        #expect(HotkeyShortcut.validationError(keyCode: UInt16(kVK_Function), modifierFlags: [.control]) == .modifierOnlyKey)
        #expect(HotkeyShortcut.validationError(keyCode: UInt16(kVK_Shift), modifierFlags: [.shift]) == .modifierOnlyKey)
    }

    @Test("Normalizes modifier flags and matches exact combinations")
    func matchingAndNormalization() {
        let shortcut = HotkeyShortcut(
            keyCode: UInt16(kVK_ANSI_K),
            modifierFlags: [.control, .option, .capsLock, .numericPad]
        )
        #expect(shortcut.modifiersRawValue == NSEvent.ModifierFlags([.control, .option]).rawValue)
        #expect(shortcut.compactLabel == "⌃⌥K")
        #expect(shortcut.matches(keyCode: UInt16(kVK_ANSI_K), modifierFlags: [.control, .option, .capsLock]))
        #expect(!shortcut.matches(keyCode: UInt16(kVK_ANSI_K), modifierFlags: [.control, .option, .shift]))
        #expect(!shortcut.matches(keyCode: UInt16(kVK_ANSI_L), modifierFlags: [.control, .option]))
    }

    @Test("Formats special keys and modifier order predictably")
    func labels() {
        let shortcut = HotkeyShortcut(keyCode: UInt16(kVK_Space), modifierFlags: [.command, .shift, .option])
        #expect(shortcut.compactLabel == "⌥⇧⌘Space")
        #expect(HotkeyShortcut.keyLabel(for: UInt16(kVK_LeftArrow)) == "←")
        #expect(HotkeyShortcut.keyLabel(for: UInt16(kVK_F12)) == "F12")
    }

    @Test("Codable round trip and system conflict hints")
    func persistenceAndHints() throws {
        let shortcut = HotkeyShortcut(keyCode: UInt16(kVK_ANSI_V), modifierFlags: [.control, .command])
        let data = try JSONEncoder().encode(shortcut)
        let decoded = try JSONDecoder().decode(HotkeyShortcut.self, from: data)
        #expect(decoded == shortcut)
        #expect(decoded.systemConflictHint == nil)

        let inputSource = HotkeyShortcut(keyCode: UInt16(kVK_Space), modifierFlags: [.command])
        #expect(inputSource.systemConflictHint != nil)
    }
}
