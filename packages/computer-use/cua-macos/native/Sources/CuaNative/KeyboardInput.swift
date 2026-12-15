// Keyboard semantics follow DSH's MIT-licensed Cua Driver adaptation.
import AppKit
import CoreGraphics
import Foundation

/// Process-directed text and chords, with explicit system delivery for keystrokes, media keys, text and held keys.
final class KeyboardInput {
    private struct Key {
        let keyCode: CGKeyCode
        let flag: CGEventFlags
    }

    /// Maximum UTF-16 code units guaranteed per CoreGraphics CGEvent.keyboardSetUnicodeString call.
    static let maxUnicodeChunkUTF16 = 20

    private let connection: UUID
    private let held: HeldInputs
    private let postProcess: (CGEvent, Int32) -> Void
    private let system: SystemKeyboardInput
    private let textEventInterval: Double
    private let checkCancellation: @Sendable () throws -> Void
    private let layout: KeyboardLayout?

    init(post: @escaping (CGEvent, Int32) -> Void, textEventInterval: Double, held: HeldInputs = HeldInputs(), connection: UUID = UUID(), system: SystemKeyboardInput? = nil, layout: KeyboardLayout? = nil, checkCancellation: @escaping @Sendable () throws -> Void = {}) {
        self.connection = connection
        self.held = held
        self.postProcess = post
        self.system = system ?? SystemKeyboardInput(post: held.systemEvents.post)
        self.textEventInterval = textEventInterval
        self.checkCancellation = checkCancellation
        self.layout = layout
    }

    private func post(_ event: CGEvent, _ pid: Int32, _ useSystemInput: Bool = false) {
        if useSystemInput { system.post(event) }
        else { postProcess(event, pid) }
    }

    /// Refuses a key down that cannot be sent, before anything is sent, and returns the process that a first press
    /// goes to. A key that this connection already holds for `app` repeats to the recipient of its first press, so
    /// it resolves none. `keyDown` makes the same checks again when it sends the key.
    func validateKeyDown(_ name: String, app: String, useSystemInput: Bool = false,
                         recipient: () throws -> ProcessIdentity) throws -> ProcessIdentity? {
        let owner = HeldInputs.Owner(connection: connection, app: app)
        let code = try keyCode(name)
        let down = try Self.keyEvent(source: CGEventSource.agentInput(), code: code, down: true, flags: [])
        if let holder = try held.validateRepeat(owner: owner, name: name, code: code, down: down, system: useSystemInput) {
            try NativePlatform.verify(holder)
            if useSystemInput { try system.validateTarget(holder.pid) }
            return nil
        }
        let target = try recipient()
        try NativePlatform.verify(target)
        if useSystemInput {
            try system.validateTarget(target.pid)
            try system.requireReleased([code])
        }
        try held.requireKeyAvailable(owner: owner, recipient: target, name: name, code: code, system: useSystemInput)
        return target
    }

    func keyDown(_ name: String, app: String, useSystemInput: Bool = false,
                 preparePost: (Int32) -> (() -> Void)? = { _ in nil }, recipient: () throws -> ProcessIdentity) throws {
        let owner = HeldInputs.Owner(connection: connection, app: app)
        let code = try keyCode(name)
        let source = try CGEventSource.agentInput()
        let down = try Self.keyEvent(source: source, code: code, down: true, flags: [])
        try checkCancellation()
        func prepare(_ pid: Int32) throws -> (() -> Void)? {
            let report = preparePost(pid)
            if useSystemInput { try system.validateTarget(pid) }
            return report
        }
        if try held.repeatIfHeld(owner: owner, name: name, code: code, down: down, system: useSystemInput,
                                 preparePost: prepare, checkCancellation: checkCancellation) { return }
        let target = try recipient()
        let up = try Self.keyEvent(source: source, code: code, down: false, flags: [])
        try NativePlatform.verify(target)
        let report = try prepare(target.pid)
        if useSystemInput { try system.requireReleased([code]) }
        try held.keyDown(owner: owner, recipient: target, name: name, code: code, flag: Self.namedModifier(name)?.flag ?? [],
                         down: down, up: up, system: useSystemInput, report: report, checkCancellation: checkCancellation,
                         post: { [postProcess, system] event in
                             if useSystemInput { system.post(event) } else { postProcess(event, target.pid) }
                         })
    }

    func keyUp(_ name: String, app: String, useSystemInput: Bool = false,
               preparePost: (Int32) -> (() -> Void)? = { _ in nil }, recipientIfUnheld: () throws -> ProcessIdentity) throws -> Bool {
        try held.keyUp(owner: .init(connection: connection, app: app), name: name, code: keyCode(name), system: useSystemInput,
                       preparePost: preparePost, recipientIfUnheld: recipientIfUnheld)
    }

    /// A chord or media key whose events are prepared and whose keys are free; `post` / `postAsync` sends it.
    struct KeyPress {
        fileprivate let events: [(down: CGEvent, up: CGEvent)]
        fileprivate let mediaCode: Int32?
        fileprivate let pid: Int32
        fileprivate let useSystemInput: Bool
        fileprivate let repeatCount: Int
    }

    /// A text whose physical keys are free; `post` / `postAsync` types it.
    struct TextInput {
        fileprivate let steps: [(physical: CGKeyCode?, utf16: [UniChar])]
        fileprivate let pid: Int32
        fileprivate let source: CGEventSource
        fileprivate let flags: CGEventFlags
        fileprivate let alreadyHeld: [CGKeyCode: CGEventFlags]
        fileprivate let useSystemInput: Bool
    }

    /// Prepare every event before dispatch. On cancellation, release only the keys this call pressed.
    func pressKey(_ name: String, modifiers: [String], to pid: Int32, useSystemInput: Bool = false, repeatCount: Int = 1) throws {
        try post(resolvePress(name, modifiers: modifiers, to: pid, useSystemInput: useSystemInput, repeatCount: repeatCount))
    }

    /// Cooperative async variant using Task.sleep so AXWorker does not block its serial executor thread.
    func pressKeyAsync(_ name: String, modifiers: [String], to pid: Int32, useSystemInput: Bool = false, repeatCount: Int = 1,
                       isolation: isolated (any Actor)? = #isolation) async throws {
        try await postAsync(resolvePress(name, modifiers: modifiers, to: pid, useSystemInput: useSystemInput, repeatCount: repeatCount))
    }

    private static func validateRepeatCount(_ repeatCount: Int) throws {
        guard (1...50).contains(repeatCount) else {
            throw RequestParameters.invalid("pressKey repeat must be an integer from 1 to 50")
        }
    }

    /// Prepare every event of a chord (or media key) and refuse keys that are held, before anything is sent.
    func resolvePress(_ name: String, modifiers: [String], to pid: Int32, useSystemInput: Bool = false, repeatCount: Int = 1) throws -> KeyPress {
        try Self.validateRepeatCount(repeatCount)
        if let mediaCode = Self.mediaKeyCode(name) {
            guard modifiers.isEmpty else {
                throw RequestParameters.invalid("Media key '\(name)' does not accept modifiers")
            }
            return KeyPress(events: [], mediaCode: mediaCode, pid: pid, useSystemInput: true, repeatCount: repeatCount)
        }
        try checkCancellation()
        var chord = try modifiers.map(Self.modifier)
        let isPlus = name == "+" || name.lowercased() == "plus"
        let resolvedName = isPlus ? "=" : name
        if isPlus { chord.append(try Self.modifier("shift")) }
        let stroke = try resolveKeyStroke(resolvedName)
        if stroke.shift { chord.append(try Self.modifier("shift")) }
        let code = stroke.keyCode
        chord.append(Key(keyCode: code, flag: Self.namedModifier(name)?.flag ?? []))
        let alreadyHeld = held.snapshot(pid: pid, system: useSystemInput)
        guard alreadyHeld[code] == nil else {
            throw RequestParameters.invalid("Key '\(name)' is already held for this target. Use pressKey after the holder releases it.")
        }
        var selected = Set(alreadyHeld.keys)
        var flags = alreadyHeld.values.reduce(useSystemInput ? system.currentFlags() : CGEventFlags()) { $0.union($1) }
        var events: [(down: CGEvent, up: CGEvent)] = []
        let source = try CGEventSource.agentInput()
        for key in chord {
            guard selected.insert(key.keyCode).inserted else { continue }
            let releasedFlags = flags
            flags.formUnion(key.flag)
            events.append((
                down: try Self.keyEvent(source: source, code: key.keyCode, down: true, flags: flags),
                up: try Self.keyEvent(source: source, code: key.keyCode, down: false, flags: releasedFlags)
            ))
        }
        if useSystemInput {
            try system.validateTarget(pid)
            try system.requireReleased(events.map { CGKeyCode($0.down.getIntegerValueField(.keyboardEventKeycode)) })
        }
        return KeyPress(events: events, mediaCode: nil, pid: pid, useSystemInput: useSystemInput, repeatCount: repeatCount)
    }

    /// Send a prepared chord or media key. On cancellation, release only the keys this call pressed.
    func post(_ press: KeyPress, willPost: (Int32) -> Void = { _ in }) throws {
        if let mediaCode = press.mediaCode {
            for index in 0..<press.repeatCount {
                try checkCancellation()
                willPost(press.pid)
                try Self.postMediaKey(mediaCode, post: system.post)
                if index + 1 < press.repeatCount { Thread.sleep(forTimeInterval: 0.016) }
            }
            return
        }
        for iteration in 0..<press.repeatCount {
            var pressed = 0
            do {
                defer {
                    for index in (0..<pressed).reversed() {
                        post(press.events[index].up, press.pid, press.useSystemInput)
                        if index > 0 { Thread.sleep(forTimeInterval: 0.008) }
                    }
                }
                for event in press.events {
                    try checkCancellation()
                    if press.useSystemInput { try system.validateTarget(press.pid) }
                    willPost(press.pid)
                    post(event.down, press.pid, press.useSystemInput)
                    pressed += 1
                    Thread.sleep(forTimeInterval: 0.008)
                }
            }
            if iteration + 1 < press.repeatCount { Thread.sleep(forTimeInterval: 0.012) }
        }
        try checkCancellation()
    }

    /// Cooperative async variant of `post(_:willPost:)` using Task.sleep.
    func postAsync(_ press: KeyPress, willPost: (Int32) -> Void = { _ in },
                   isolation: isolated (any Actor)? = #isolation) async throws {
        if let mediaCode = press.mediaCode {
            for index in 0..<press.repeatCount {
                try checkCancellation()
                willPost(press.pid)
                try Self.postMediaKey(mediaCode, post: system.post)
                if index + 1 < press.repeatCount { try await Task.sleep(for: .milliseconds(16)) }
            }
            return
        }
        for iteration in 0..<press.repeatCount {
            var pressed = 0
            do {
                defer {
                    for index in (0..<pressed).reversed() {
                        post(press.events[index].up, press.pid, press.useSystemInput)
                    }
                }
                for event in press.events {
                    try checkCancellation()
                    if press.useSystemInput { try system.validateTarget(press.pid) }
                    willPost(press.pid)
                    post(event.down, press.pid, press.useSystemInput)
                    pressed += 1
                    try await Task.sleep(for: .milliseconds(8))
                }
            }
            if iteration + 1 < press.repeatCount { try await Task.sleep(for: .milliseconds(12)) }
        }
        try checkCancellation()
    }

    /// Split text into typing steps: Return/Tab physical keys and extended grapheme clusters chunked within CoreGraphics's 20-UTF16 limit.
    static func typingSteps(for text: String) -> [(physical: CGKeyCode?, utf16: [UniChar])] {
        var steps: [(physical: CGKeyCode?, utf16: [UniChar])] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        for character in normalized {
            if character == "\n" || character == "\r" {
                steps.append((36, []))
            } else if character == "\t" {
                steps.append((48, []))
            } else {
                let units = Array(String(character).utf16)
                var offset = 0
                while offset < units.count {
                    let end = min(offset + maxUnicodeChunkUTF16, units.count)
                    steps.append((nil, Array(units[offset..<end])))
                    offset = end
                }
            }
        }
        return steps
    }

    /// Refuse a held physical key that `text` needs, before anything is typed. Line breaks and tabs use their physical
    /// keys; extended grapheme clusters are chunked within CoreGraphics's 20-UTF16 limit.
    func resolveText(_ text: String, to pid: Int32, useSystemInput: Bool = false) throws -> TextInput {
        try checkCancellation()
        let source = try CGEventSource.agentInput()
        let alreadyHeld = held.snapshot(pid: pid, system: useSystemInput)
        let flags = alreadyHeld.values.reduce(useSystemInput ? system.currentFlags() : CGEventFlags()) { $0.union($1) }
        if useSystemInput { try system.validateTarget(pid) }
        let steps = Self.typingSteps(for: text)
        for step in steps {
            if let physical = step.physical {
                guard alreadyHeld[physical] == nil else {
                    throw RequestParameters.invalid("Release the held physical key before typing text with its key code")
                }
                if useSystemInput { try system.requireReleased([physical]) }
            }
        }
        return TextInput(steps: steps, pid: pid, source: source, flags: flags, alreadyHeld: alreadyHeld, useSystemInput: useSystemInput)
    }

    /// Send extended grapheme clusters as down/up pairs; line breaks and tabs use their physical keys.
    func typeText(_ text: String, to pid: Int32, useSystemInput: Bool = false) throws {
        try post(resolveText(text, to: pid, useSystemInput: useSystemInput))
    }

    /// Cooperative async variant using Task.sleep so long text does not block AXWorker's executor thread.
    func typeTextAsync(_ text: String, to pid: Int32, useSystemInput: Bool = false,
                       isolation: isolated (any Actor)? = #isolation) async throws {
        try await postAsync(resolveText(text, to: pid, useSystemInput: useSystemInput))
    }

    /// Type a resolved text synchronously. On cancellation, release the key that is down.
    func post(_ text: TextInput, willPost: (_ last: Bool) -> Void = { _ in }) throws {
        let steps = text.steps
        let pid = text.pid
        let useSystemInput = text.useSystemInput
        for (index, step) in steps.enumerated() {
            try checkCancellation()
            if useSystemInput { try system.validateTarget(pid) }
            let (down, up) = try buildTypePair(step: step, source: text.source, flags: text.flags,
                                               alreadyHeld: text.alreadyHeld, useSystemInput: useSystemInput)
            var keyHeld = false
            do {
                defer {
                    if keyHeld {
                        post(up, pid, useSystemInput)
                        if textEventInterval > 0 { Thread.sleep(forTimeInterval: textEventInterval) }
                    }
                }
                try checkCancellation()
                willPost(index + 1 == steps.count)
                post(down, pid, useSystemInput)
                keyHeld = true
                if textEventInterval > 0 { Thread.sleep(forTimeInterval: textEventInterval) }
                try checkCancellation()
                post(up, pid, useSystemInput)
                keyHeld = false
                if textEventInterval > 0 { Thread.sleep(forTimeInterval: textEventInterval) }
            }
        }
        try checkCancellation()
    }

    /// Cooperative async variant of `post(_:willPost:)` using Task.sleep.
    func postAsync(_ text: TextInput, willPost: (_ last: Bool) -> Void = { _ in },
                   isolation: isolated (any Actor)? = #isolation) async throws {
        let steps = text.steps
        let pid = text.pid
        let useSystemInput = text.useSystemInput
        let interval = textEventInterval > 0 ? Duration.nanoseconds(Int64((textEventInterval * 1_000_000_000).rounded())) : nil
        for (index, step) in steps.enumerated() {
            try checkCancellation()
            if useSystemInput { try system.validateTarget(pid) }
            let (down, up) = try buildTypePair(step: step, source: text.source, flags: text.flags,
                                               alreadyHeld: text.alreadyHeld, useSystemInput: useSystemInput)
            var keyHeld = false
            do {
                defer {
                    if keyHeld {
                        post(up, pid, useSystemInput)
                    }
                }
                try checkCancellation()
                willPost(index + 1 == steps.count)
                post(down, pid, useSystemInput)
                keyHeld = true
                if let interval { try await Task.sleep(for: interval) }
                try checkCancellation()
                post(up, pid, useSystemInput)
                keyHeld = false
                if let interval { try await Task.sleep(for: interval) }
            }
        }
        try checkCancellation()
    }

    private func buildTypePair(step: (physical: CGKeyCode?, utf16: [UniChar]), source: CGEventSource,
                               flags: CGEventFlags, alreadyHeld: [CGKeyCode: CGEventFlags], useSystemInput: Bool) throws -> (CGEvent, CGEvent) {
        if let physical = step.physical {
            guard alreadyHeld[physical] == nil else {
                throw RequestParameters.invalid("Release the held physical key before typing text with its key code")
            }
            if useSystemInput { try system.requireReleased([physical]) }
            return (
                try Self.keyEvent(source: source, code: physical, down: true, flags: flags),
                try Self.keyEvent(source: source, code: physical, down: false, flags: flags)
            )
        }
        // Unicode events use virtualKey 0 when no physical key mapping is needed; never conflict with held 'a' (kVK_ANSI_A == 0).
        var code: CGKeyCode = 0
        var eventFlags = flags
        if useSystemInput, step.utf16.count == 1, let scalar = UnicodeScalar(step.utf16[0]), scalar.isASCII {
            let text = String(scalar)
            let lower = text.lowercased()
            if let mapped = layout?.stroke(for: lower) ?? Self.staticPrintableKeyCode(lower).map({ LayoutKeyStroke(keyCode: $0, shift: false) }) {
                if alreadyHeld[mapped.keyCode] == nil {
                    code = mapped.keyCode
                    if mapped.shift || (text != lower) { eventFlags.formUnion(.maskShift) }
                }
            }
        }
        let down = try Self.keyEvent(source: source, code: code, down: true, flags: eventFlags)
        let up = try Self.keyEvent(source: source, code: code, down: false, flags: eventFlags)
        step.utf16.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
            up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
        }
        return (down, up)
    }

    static func keyEvent(
        source: CGEventSource, code: CGKeyCode, down: Bool, flags: CGEventFlags
    ) throws -> CGEvent {
        // CoreGraphics creates FlagsChanged for modifier virtual keys.
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
            throw NativeFailure(code: "NATIVE_ERROR", message: "Could not create keyboard event")
        }
        event.flags = flags
        return event
    }

    static func isMediaKey(_ name: String) -> Bool { mediaKeyCode(name) != nil }

    private static func mediaKeyCode(_ name: String) -> Int32? {
        switch name.lowercased() {
        case "volume_up": return 0      // NX_KEYTYPE_SOUND_UP
        case "volume_down": return 1    // NX_KEYTYPE_SOUND_DOWN
        case "brightness_up": return 2  // NX_KEYTYPE_BRIGHTNESS_UP
        case "brightness_down": return 3 // NX_KEYTYPE_BRIGHTNESS_DOWN
        case "mute": return 7           // NX_KEYTYPE_MUTE
        case "play_pause": return 16    // NX_KEYTYPE_PLAY
        case "next_track": return 17    // NX_KEYTYPE_NEXT
        case "prev_track": return 18    // NX_KEYTYPE_PREVIOUS
        default: return nil
        }
    }

    private static func postMediaKey(_ keyType: Int32, post: (CGEvent) -> Void) throws {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = Int((keyType << 16) | (down ? 0xA00 : 0xB00))
            guard let nsEvent = NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1
            ), let cgEvent = nsEvent.cgEvent else {
                throw NativeFailure(code: "NATIVE_ERROR", message: "Could not create system media key event")
            }
            post(cgEvent)
        }
    }

    private static func namedModifier(_ name: String) -> Key? {
        switch name.lowercased() {
        case "command", "cmd": return Key(keyCode: 55, flag: .maskCommand)
        case "right_command", "right_cmd": return Key(keyCode: 54, flag: .maskCommand)
        case "shift": return Key(keyCode: 56, flag: .maskShift)
        case "right_shift": return Key(keyCode: 60, flag: .maskShift)
        case "option", "alt": return Key(keyCode: 58, flag: .maskAlternate)
        case "right_option", "right_alt": return Key(keyCode: 61, flag: .maskAlternate)
        case "control", "ctrl": return Key(keyCode: 59, flag: .maskControl)
        case "right_control", "right_ctrl": return Key(keyCode: 62, flag: .maskControl)
        case "fn": return Key(keyCode: 63, flag: .maskSecondaryFn)
        default: return nil
        }
    }

    private static func modifier(_ name: String) throws -> Key {
        guard let modifier = namedModifier(name) else {
            throw NativeFailure(code: "INVALID_ARGUMENT", message: "Unsupported key modifier: \(name)")
        }
        return modifier
    }

    static func modifierFlags(_ names: [String]) throws -> CGEventFlags {
        try names.reduce(into: CGEventFlags()) { flags, name in flags.formUnion(try modifier(name).flag) }
    }

    private func resolveKeyStroke(_ key: String) throws -> LayoutKeyStroke {
        if let fixed = Self.fixedKeyCode(key) { return LayoutKeyStroke(keyCode: fixed, shift: false) }
        let lower = key.lowercased()
        if lower.count == 1, let mapped = layout?.stroke(for: lower) { return mapped }
        if let staticCode = Self.staticPrintableKeyCode(lower) { return LayoutKeyStroke(keyCode: staticCode, shift: false) }
        throw RequestParameters.invalid("Unknown key name: \(key)")
    }

    private func keyCode(_ key: String) throws -> CGKeyCode {
        try resolveKeyStroke(key).keyCode
    }

    static func keyCode(_ key: String) throws -> CGKeyCode {
        if let fixed = fixedKeyCode(key) { return fixed }
        if let printable = staticPrintableKeyCode(key.lowercased()) { return printable }
        throw RequestParameters.invalid("Unknown key name: \(key)")
    }

    private static func fixedKeyCode(_ key: String) -> CGKeyCode? {
        if let modifier = namedModifier(key) { return modifier.keyCode }
        switch key.lowercased() {
        case "kp_0": return 82
        case "kp_1": return 83
        case "kp_2": return 84
        case "kp_3": return 85
        case "kp_4": return 86
        case "kp_5": return 87
        case "kp_6": return 88
        case "kp_7": return 89
        case "kp_8": return 91
        case "kp_9": return 92
        case "kp_decimal": return 65
        case "kp_separator": return 95
        case "kp_multiply": return 67
        case "kp_add": return 69
        case "kp_clear": return 71
        case "kp_divide": return 75
        case "kp_enter": return 76
        case "kp_subtract": return 78
        case "kp_equal": return 81
        case "return", "enter": return 36
        case "tab": return 48
        case "space": return 49
        case "delete", "backspace": return 51
        case "escape", "esc": return 53
        case "capslock": return 57
        case "help", "insert": return 114
        case "home": return 115
        case "pageup": return 116
        case "del", "forward_delete": return 117
        case "end": return 119
        case "pagedown": return 121
        case "left", "left_arrow": return 123
        case "right", "right_arrow": return 124
        case "down", "down_arrow": return 125
        case "up", "up_arrow": return 126
        case "f1": return 122
        case "f2": return 120
        case "f3": return 99
        case "f4": return 118
        case "f5": return 96
        case "f6": return 97
        case "f7": return 98
        case "f8": return 100
        case "f9": return 101
        case "f10": return 109
        case "f11": return 103
        case "f12": return 111
        case "f13": return 105
        case "f14": return 107
        case "f15": return 113
        case "f16": return 106
        case "f17": return 64
        case "f18": return 79
        case "f19": return 80
        case "f20": return 90
        default: return nil
        }
    }

    private static func staticPrintableKeyCode(_ key: String) -> CGKeyCode? {
        switch key {
        case "a": return 0
        case "s": return 1
        case "d": return 2
        case "f": return 3
        case "h": return 4
        case "g": return 5
        case "z": return 6
        case "x": return 7
        case "c": return 8
        case "v": return 9
        case "b": return 11
        case "q": return 12
        case "w": return 13
        case "e": return 14
        case "r": return 15
        case "y": return 16
        case "t": return 17
        case "1": return 18
        case "2": return 19
        case "3": return 20
        case "4": return 21
        case "6": return 22
        case "5": return 23
        case "=": return 24
        case "9": return 25
        case "7": return 26
        case "-": return 27
        case "8": return 28
        case "0": return 29
        case "]": return 30
        case "o": return 31
        case "u": return 32
        case "[": return 33
        case "i": return 34
        case "p": return 35
        case "l": return 37
        case "j": return 38
        case "'": return 39
        case "k": return 40
        case ";": return 41
        case "\\": return 42
        case ",": return 43
        case "/": return 44
        case "n": return 45
        case "m": return 46
        case ".": return 47
        case "`": return 50
        default: return nil
        }
    }
}
