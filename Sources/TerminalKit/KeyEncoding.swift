import AppKit
import GhosttyVt

/// Turns keys, pastes and focus changes into the bytes a program in the terminal reads.
/// What they encode to depends on the modes the program has set (application cursor
/// keys, the Kitty keyboard protocol, bracketed paste, …), so the engine does it.
extension TerminalEngine {
    /// When false, Option acts as Meta (alt), as in most terminals.
    public static var optionComposes = false

    /// The bytes for a key event from AppKit; nil when the key sends nothing.
    ///
    /// `text` is what the text input system made of the key: a dead key's accent and the
    /// letter after it come back as one "á". Without it, the text is what the key itself
    /// types. `composing` says the key went into text that is still being composed.
    public func encode(_ e: NSEvent, text composed: String? = nil, composing: Bool = false) -> Data? {
        let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let plain = e.characters(byApplyingModifiers: []) ?? ""
        var text = ""
        var consumed: NSEvent.ModifierFlags = []
        if e.type == .keyDown, !composing {
            // A control character isn't text: the key and its modifiers say what to send.
            if let composed, let scalar = composed.unicodeScalars.first, scalar.value >= 0x20, scalar.value != 0x7F {
                text = composed
                if composed != plain { consumed = flags.intersection([.shift, .option]) }
            } else {
                // Text typed, ignoring control (the encoder applies ctrl itself).
                let typed = e.characters(byApplyingModifiers: flags.subtracting([.control, .command])) ?? ""
                if let scalar = typed.unicodeScalars.first, scalar.value >= 0x20, scalar.value != 0x7F,
                   !(0xF700...0xF8FF).contains(scalar.value) {
                    text = typed
                    if typed != plain { consumed = flags.intersection([.shift, .option]) }
                }
                // Option as Meta: send alt + the plain key, not the special character option makes.
                if flags.contains(.option) && !Self.optionComposes {
                    text = e.characters(byApplyingModifiers: flags.subtracting([.control, .command, .option])) ?? ""
                    if let scalar = text.unicodeScalars.first, scalar.value < 0x20 || (0xF700...0xF8FF).contains(scalar.value) { text = "" }
                    consumed = flags.intersection(.shift)
                }
            }
        }
        let unshifted = plain.unicodeScalars.first.map(\.value) ?? 0
        let action: GhosttyKeyAction = e.type == .keyUp ? GHOSTTY_KEY_ACTION_RELEASE
            : e.isARepeat ? GHOSTTY_KEY_ACTION_REPEAT : GHOSTTY_KEY_ACTION_PRESS
        return encode(key: Self.keys[e.keyCode] ?? GHOSTTY_KEY_UNIDENTIFIED, action: action, mods: Self.mods(flags),
                      consumed: Self.mods(consumed), text: text,
                      unshifted: (0xF700...0xF8FF).contains(unshifted) ? 0 : unshifted, composing: composing)
    }

    /// The bytes for text that no key typed: what the emoji picker, dictation or an input
    /// method hands over. The program reads it as typed text, not as a paste.
    public func encode(text: String) -> Data? {
        encode(key: GHOSTTY_KEY_UNIDENTIFIED, action: GHOSTTY_KEY_ACTION_PRESS, mods: 0, consumed: 0, text: text, unshifted: 0)
    }

    /// The bytes for a key that didn't come from the keyboard (e.g. arrows for wheel scrolling).
    public func encode(key: Key) -> Data? {
        encode(key: key.ghostty, action: GHOSTTY_KEY_ACTION_PRESS, mods: 0, consumed: 0, text: "", unshifted: 0)
    }

    public enum Key {
        case arrowUp, arrowDown
        var ghostty: GhosttyKey {
            switch self {
            case .arrowUp: GHOSTTY_KEY_ARROW_UP
            case .arrowDown: GHOSTTY_KEY_ARROW_DOWN
            }
        }
    }

    private func encode(key: GhosttyKey, action: GhosttyKeyAction, mods: GhosttyMods, consumed: GhosttyMods,
                        text: String, unshifted: UInt32, composing: Bool = false) -> Data? {
        guard let terminal else { return nil }
        if keyEncoder == nil { ghostty_key_encoder_new(nil, &keyEncoder) }
        if keyEvent == nil { ghostty_key_event_new(nil, &keyEvent) }
        guard let keyEncoder, let keyEvent else { return nil }
        ghostty_key_encoder_set_from_terminal(keyEncoder, terminal)
        var optionAsAlt = Self.optionComposes ? GHOSTTY_OPTION_AS_ALT_FALSE : GHOSTTY_OPTION_AS_ALT_TRUE
        ghostty_key_encoder_set(keyEncoder, GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &optionAsAlt)
        ghostty_key_event_set_action(keyEvent, action)
        ghostty_key_event_set_key(keyEvent, key)
        ghostty_key_event_set_mods(keyEvent, mods)
        ghostty_key_event_set_consumed_mods(keyEvent, consumed)
        ghostty_key_event_set_composing(keyEvent, composing)
        ghostty_key_event_set_unshifted_codepoint(keyEvent, unshifted)
        // The event borrows the text: it has to stay alive until the event is encoded.
        var utf8 = Array(text.utf8)
        return utf8.withUnsafeMutableBufferPointer { textBuffer -> Data? in
            ghostty_key_event_set_utf8(keyEvent, GhosttyString(
                ptr: textBuffer.isEmpty ? nil : UnsafePointer(textBuffer.baseAddress), len: textBuffer.count))
            defer { ghostty_key_event_set_utf8(keyEvent, GhosttyString(ptr: nil, len: 0)) }
            var out = [UInt8](repeating: 0, count: 128)
            var written = 0
            var r = ghostty_key_encoder_encode(keyEncoder, keyEvent, &out, out.count, &written)
            if r == GHOSTTY_OUT_OF_SPACE {
                out = [UInt8](repeating: 0, count: written)
                r = ghostty_key_encoder_encode(keyEncoder, keyEvent, &out, out.count, &written)
            }
            guard r == GHOSTTY_SUCCESS, written > 0 else { return nil }
            return Data(out[..<written])
        }
    }

    /// Text to paste, wrapped the way the program asked for (bracketed paste) and made safe.
    public func encode(paste text: String) -> Data {
        var bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return Data() }
        let bracketed = isModeSet(2004)
        return bytes.withUnsafeMutableBufferPointer { input -> Data in
            input.withMemoryRebound(to: CChar.self) { chars in
                var needed = 0
                _ = ghostty_paste_encode(chars.baseAddress, chars.count, bracketed, nil, 0, &needed)
                guard needed > 0 else { return Data() }
                var out = [UInt8](repeating: 0, count: needed)
                var written = 0
                guard ghostty_paste_encode(chars.baseAddress, chars.count, bracketed, &out, out.count, &written) == GHOSTTY_SUCCESS
                else { return Data() }
                return Data(out[..<written])
            }
        }
    }

    /// The focus report, when the program asked for them (mode 1004).
    public func encode(focused: Bool) -> Data? {
        guard isModeSet(1004) else { return nil }
        return Data((focused ? "\u{1b}[I" : "\u{1b}[O").utf8)
    }

    static func mods(_ flags: NSEvent.ModifierFlags) -> GhosttyMods {
        var m: Int32 = 0
        if flags.contains(.shift) { m |= GHOSTTY_MODS_SHIFT }
        if flags.contains(.control) { m |= GHOSTTY_MODS_CTRL }
        if flags.contains(.option) { m |= GHOSTTY_MODS_ALT }
        if flags.contains(.command) { m |= GHOSTTY_MODS_SUPER }
        if flags.contains(.capsLock) { m |= GHOSTTY_MODS_CAPS_LOCK }
        return GhosttyMods(m)
    }

    /// macOS virtual key code → physical key.
    static let keys: [UInt16: GhosttyKey] = [
        0x00: GHOSTTY_KEY_A, 0x0B: GHOSTTY_KEY_B, 0x08: GHOSTTY_KEY_C, 0x02: GHOSTTY_KEY_D, 0x0E: GHOSTTY_KEY_E,
        0x03: GHOSTTY_KEY_F, 0x05: GHOSTTY_KEY_G, 0x04: GHOSTTY_KEY_H, 0x22: GHOSTTY_KEY_I, 0x26: GHOSTTY_KEY_J,
        0x28: GHOSTTY_KEY_K, 0x25: GHOSTTY_KEY_L, 0x2E: GHOSTTY_KEY_M, 0x2D: GHOSTTY_KEY_N, 0x1F: GHOSTTY_KEY_O,
        0x23: GHOSTTY_KEY_P, 0x0C: GHOSTTY_KEY_Q, 0x0F: GHOSTTY_KEY_R, 0x01: GHOSTTY_KEY_S, 0x11: GHOSTTY_KEY_T,
        0x20: GHOSTTY_KEY_U, 0x09: GHOSTTY_KEY_V, 0x0D: GHOSTTY_KEY_W, 0x07: GHOSTTY_KEY_X, 0x10: GHOSTTY_KEY_Y,
        0x06: GHOSTTY_KEY_Z,
        0x1D: GHOSTTY_KEY_DIGIT_0, 0x12: GHOSTTY_KEY_DIGIT_1, 0x13: GHOSTTY_KEY_DIGIT_2, 0x14: GHOSTTY_KEY_DIGIT_3,
        0x15: GHOSTTY_KEY_DIGIT_4, 0x17: GHOSTTY_KEY_DIGIT_5, 0x16: GHOSTTY_KEY_DIGIT_6, 0x1A: GHOSTTY_KEY_DIGIT_7,
        0x1C: GHOSTTY_KEY_DIGIT_8, 0x19: GHOSTTY_KEY_DIGIT_9,
        0x32: GHOSTTY_KEY_BACKQUOTE, 0x2A: GHOSTTY_KEY_BACKSLASH, 0x21: GHOSTTY_KEY_BRACKET_LEFT,
        0x1E: GHOSTTY_KEY_BRACKET_RIGHT, 0x2B: GHOSTTY_KEY_COMMA, 0x18: GHOSTTY_KEY_EQUAL,
        0x0A: GHOSTTY_KEY_INTL_BACKSLASH, 0x5E: GHOSTTY_KEY_INTL_RO, 0x5D: GHOSTTY_KEY_INTL_YEN,
        0x1B: GHOSTTY_KEY_MINUS, 0x2F: GHOSTTY_KEY_PERIOD, 0x27: GHOSTTY_KEY_QUOTE, 0x29: GHOSTTY_KEY_SEMICOLON,
        0x2C: GHOSTTY_KEY_SLASH,
        0x3A: GHOSTTY_KEY_ALT_LEFT, 0x3D: GHOSTTY_KEY_ALT_RIGHT, 0x33: GHOSTTY_KEY_BACKSPACE,
        0x39: GHOSTTY_KEY_CAPS_LOCK, 0x6E: GHOSTTY_KEY_CONTEXT_MENU, 0x3B: GHOSTTY_KEY_CONTROL_LEFT,
        0x3E: GHOSTTY_KEY_CONTROL_RIGHT, 0x24: GHOSTTY_KEY_ENTER, 0x37: GHOSTTY_KEY_META_LEFT,
        0x36: GHOSTTY_KEY_META_RIGHT, 0x38: GHOSTTY_KEY_SHIFT_LEFT, 0x3C: GHOSTTY_KEY_SHIFT_RIGHT,
        0x31: GHOSTTY_KEY_SPACE, 0x30: GHOSTTY_KEY_TAB, 0x75: GHOSTTY_KEY_DELETE, 0x77: GHOSTTY_KEY_END,
        0x72: GHOSTTY_KEY_HELP, 0x73: GHOSTTY_KEY_HOME, 0x79: GHOSTTY_KEY_PAGE_DOWN, 0x74: GHOSTTY_KEY_PAGE_UP,
        0x7D: GHOSTTY_KEY_ARROW_DOWN, 0x7B: GHOSTTY_KEY_ARROW_LEFT, 0x7C: GHOSTTY_KEY_ARROW_RIGHT,
        0x7E: GHOSTTY_KEY_ARROW_UP, 0x47: GHOSTTY_KEY_NUM_LOCK,
        0x52: GHOSTTY_KEY_NUMPAD_0, 0x53: GHOSTTY_KEY_NUMPAD_1, 0x54: GHOSTTY_KEY_NUMPAD_2, 0x55: GHOSTTY_KEY_NUMPAD_3,
        0x56: GHOSTTY_KEY_NUMPAD_4, 0x57: GHOSTTY_KEY_NUMPAD_5, 0x58: GHOSTTY_KEY_NUMPAD_6, 0x59: GHOSTTY_KEY_NUMPAD_7,
        0x5B: GHOSTTY_KEY_NUMPAD_8, 0x5C: GHOSTTY_KEY_NUMPAD_9, 0x45: GHOSTTY_KEY_NUMPAD_ADD,
        0x5F: GHOSTTY_KEY_NUMPAD_COMMA, 0x41: GHOSTTY_KEY_NUMPAD_DECIMAL, 0x4B: GHOSTTY_KEY_NUMPAD_DIVIDE,
        0x4C: GHOSTTY_KEY_NUMPAD_ENTER, 0x51: GHOSTTY_KEY_NUMPAD_EQUAL, 0x43: GHOSTTY_KEY_NUMPAD_MULTIPLY,
        0x4E: GHOSTTY_KEY_NUMPAD_SUBTRACT, 0x35: GHOSTTY_KEY_ESCAPE,
        0x7A: GHOSTTY_KEY_F1, 0x78: GHOSTTY_KEY_F2, 0x63: GHOSTTY_KEY_F3, 0x76: GHOSTTY_KEY_F4, 0x60: GHOSTTY_KEY_F5,
        0x61: GHOSTTY_KEY_F6, 0x62: GHOSTTY_KEY_F7, 0x64: GHOSTTY_KEY_F8, 0x65: GHOSTTY_KEY_F9, 0x6D: GHOSTTY_KEY_F10,
        0x67: GHOSTTY_KEY_F11, 0x6F: GHOSTTY_KEY_F12, 0x69: GHOSTTY_KEY_F13, 0x6B: GHOSTTY_KEY_F14,
        0x71: GHOSTTY_KEY_F15, 0x6A: GHOSTTY_KEY_F16, 0x40: GHOSTTY_KEY_F17, 0x4F: GHOSTTY_KEY_F18,
        0x50: GHOSTTY_KEY_F19, 0x5A: GHOSTTY_KEY_F20, 0x3F: GHOSTTY_KEY_FN,
    ]
}
