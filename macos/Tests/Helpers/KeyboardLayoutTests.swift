import AppKit
import Carbon
import Testing
@testable import Ghostty

@MainActor
struct KeyboardLayoutTests {
    @Test(arguments: [
        0x00, // W3C KeyA
        0x12, // W3C Digit1
        0x32, // W3C Backquote
    ])
    func characterHandlesKeyCode(keyCode: UInt16) {
        #expect(KeyboardLayout.character(for: keyCode, modifiers: []) != nil)
    }

    @Test func characterRejectsInvalidKeyCode() {
        #expect(KeyboardLayout.character(for: UInt16.max, modifiers: []) == nil)
    }

    /// The current input source types Latin letters. Under a Hangul or kana source KeyA gives the same letter with or
    /// without Shift (10/29: 2-Set Korean gave 'ㅁ' twice), so the case check below would fail for the layout, not
    /// the code. Switching the source here would change it for the whole Mac (every app the owner types in), so the
    /// test is skipped instead.
    static var latinInputSource: Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable) else { return false }
        return CFBooleanGetValue(unsafeBitCast(pointer, to: CFBoolean.self))
    }

    @Test(.enabled("needs a Latin input source (ABC, U.S., ...)") { await KeyboardLayoutTests.latinInputSource })
    func characterAppliesModifiers() throws {
        let keyCode: UInt16 = 0x00 // W3C KeyA
        let unmodified = try #require(KeyboardLayout.character(for: keyCode, modifiers: []))
        let shifted = try #require(KeyboardLayout.character(for: keyCode, modifiers: .shift))
        #expect(shifted != unmodified)
        #expect(String(shifted).lowercased() == String(unmodified).lowercased())
    }
}
