// Active keyboard layout lookup via Carbon HIToolbox; always refreshed on the main actor.
import Carbon.HIToolbox
import CoreGraphics
import Foundation

struct LayoutKeyStroke: Sendable, Equatable {
    let keyCode: CGKeyCode
    let shift: Bool
}

/// Process-wide keyboard layout cache refreshed safely on @MainActor and readable from any worker thread.
final class KeyboardLayout: @unchecked Sendable {
    static let shared = KeyboardLayout()

    private let lock = NSLock()
    private var sourceID: String?
    private var mapping: [String: LayoutKeyStroke] = [:]

    /// Refresh the character-to-keyCode mapping for the current macOS keyboard input source on the main thread.
    @MainActor func refresh() {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return }
        let id = TISGetInputSourceProperty(source, kTISPropertyInputSourceID).map {
            Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String
        }
        let alreadyCurrent = lock.withLock { id != nil && id == sourceID }
        if alreadyCurrent { return }
        guard let rawLayout = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return }
        let layoutData = Unmanaged<CFData>.fromOpaque(rawLayout).takeUnretainedValue() as Data
        let computed = Self.buildMapping(from: layoutData, keyboardType: UInt32(LMGetKbdType()))
        lock.withLock {
            sourceID = id
            mapping = computed
        }
    }

    /// Look up the active layout's virtual key code for a single lowercase character, or nil to use the US-ANSI fallback.
    func stroke(for character: String) -> LayoutKeyStroke? {
        lock.withLock { mapping[character] }
    }

    /// Build a printable-character table from a macOS UCKeyboardLayout buffer without mutating global state.
    static func buildMapping(from layoutData: Data, keyboardType: UInt32) -> [String: LayoutKeyStroke] {
        var result: [String: LayoutKeyStroke] = [:]
        // Scan physical ANSI/ISO/JIS printable key codes only; skip keypad, arrows, and function keys.
        let printableCodes: [UInt16] = [
            0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17,
            18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35,
            37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 50,
        ]
        layoutData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
            for (shift, modifierState) in [(false, UInt32(0)), (true, UInt32(shiftKey >> 8) & 0xFF)] {
                for code in printableCodes {
                    var deadKeyState: UInt32 = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    var length = 0
                    let status = UCKeyTranslate(
                        layout, code, UInt16(kUCKeyActionDisplay), modifierState,
                        keyboardType, OptionBits(kUCKeyTranslateNoDeadKeysBit),
                        &deadKeyState, chars.count, &length, &chars
                    )
                    guard status == noErr, length == 1 else { continue }
                    let text = String(utf16CodeUnits: chars, count: length).lowercased()
                    guard !text.isEmpty, result[text] == nil else { continue }
                    result[text] = LayoutKeyStroke(keyCode: CGKeyCode(code), shift: shift)
                }
            }
        }
        return result
    }
}
