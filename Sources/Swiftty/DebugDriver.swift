#if DEBUG
import AppKit

/// Drives the app from inside, for trying things without a person at the keyboard (debug
/// builds only): SWIFTTY_DEBUG_SCRIPT holds steps separated by ";;".
///
///     wait 1.5            let that many seconds pass
///     run LINE            run a line in the front tab, as if typed and Return pressed
///     type TEXT           press those keys (\n is Return)
///     key cmd+s           press one key: a letter, or esc, return, tab, delete, up, down, left, right, space
///     press Save          click the button (or segment) with that title, in any window
///     dump                write the buttons and texts on screen to the error output
///     mark NAME           write "MARK NAME" (something outside can wait for it, then take a picture)
///     frame X Y W H       move the front window there (screen points, counted from the bottom left)
///
/// What happens is read from the outside: the error output, files, pictures of the window.
@MainActor
enum DebugDriver {
    static func start(model: AppModel) {
        guard let script = ProcessInfo.processInfo.environment["SWIFTTY_DEBUG_SCRIPT"] else { return }
        // SwiftUI only describes its views to accessibility once something asks for it the
        // way an assistive app does.
        for attribute in ["AXEnhancedUserInterface", "AXManualAccessibility"] {
            (NSApp as AnyObject).accessibilitySetValue?(true, forAttribute: NSAccessibility.Attribute(rawValue: attribute))
        }
        let steps = script.components(separatedBy: ";;").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        Task { @MainActor in
            for step in steps {
                let word = step.prefix { $0 != " " }
                let rest = String(step.dropFirst(word.count).drop { $0 == " " })
                switch word {
                case "wait":
                    try? await Task.sleep(for: .milliseconds(Int((Double(rest) ?? 1) * 1000)))
                case "run":
                    let pane = NSApp.windows.compactMap { model.state(for: $0) }.first?.selectedTab?.pane
                    pane?.submit(rest) { accepted in log("RUN \(rest) accepted=\(accepted)") }
                case "type":
                    for character in rest.replacingOccurrences(of: "\\n", with: "\r") { press(String(character)) }
                case "key":
                    key(rest)
                case "press":
                    log("PRESS \(rest) \(click(rest) ? "ok" : "NOT FOUND")")
                case "dump":
                    dump(pane: NSApp.windows.compactMap { model.state(for: $0) }.first?.selectedTab?.pane)
                case "look":
                    // The Edit / View switch.
                    if let session = NSApp.windows.compactMap({ model.state(for: $0) }).first?.selectedTab?.pane.session {
                        session.mode = rest == "edit" ? .edit : session.lookingMode
                    }
                case "click":
                    let numbers = rest.split(separator: " ").compactMap { Double($0) }
                    if numbers.count == 2 { click(x: numbers[0], y: numbers[1]) }
                case "mark":
                    log("MARK \(rest)")
                case "frame":
                    let n = rest.split(separator: " ").compactMap { Double($0) }
                    if n.count == 4 { (NSApp.keyWindow ?? NSApp.mainWindow)?.setFrame(NSRect(x: n[0], y: n[1], width: n[2], height: n[3]), display: true) }
                default:
                    log("UNKNOWN STEP \(step)")
                }
                // Let what the step set off happen before the next one.
                try? await Task.sleep(for: .milliseconds(60))
            }
            log("SCRIPT DONE")
        }
    }

    private static func log(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    private static let codes: [String: (code: UInt16, characters: String)] = [
        "esc": (53, "\u{1b}"), "return": (36, "\r"), "tab": (48, "\t"), "delete": (51, "\u{7f}"), "space": (49, " "),
        "up": (126, "\u{F700}"), "down": (125, "\u{F701}"), "left": (123, "\u{F702}"), "right": (124, "\u{F703}"),
    ]

    private static func key(_ spec: String) {
        var flags: NSEvent.ModifierFlags = []
        var parts = spec.split(separator: "+").map(String.init)
        var name = parts.popLast() ?? ""
        if name.count > 1 { name = name.lowercased() }
        for part in parts {
            switch part.lowercased() {
            case "cmd": flags.insert(.command)
            case "alt", "opt": flags.insert(.option)
            case "shift": flags.insert(.shift)
            case "ctrl": flags.insert(.control)
            default: break
            }
        }
        if let known = codes[name] {
            press(known.characters, code: known.code, flags: flags)
        } else {
            press(name, flags: flags)
        }
    }

    private static func press(_ characters: String, code: UInt16? = nil, flags: NSEvent.ModifierFlags = []) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let code = code ?? (characters == "\r" ? 36 : characters == "s" ? 1 : characters == "f" ? 3 : 0)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                               isARepeat: false, keyCode: code) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    // MARK: What is on screen, through accessibility (asked from inside, no permission needed)

    private static func elements() -> [NSAccessibilityProtocol] {
        var out: [NSAccessibilityProtocol] = []
        func walk(_ element: Any, depth: Int) {
            guard depth < 60, out.count < 4000, let element = element as? NSAccessibilityProtocol else { return }
            out.append(element)
            for child in element.accessibilityChildren() ?? [] { walk(child, depth: depth + 1) }
        }
        for window in NSApp.windows where window.isVisible {
            walk(window, depth: 0)
            for sheet in window.sheets { walk(sheet, depth: 0) }
        }
        return out
    }

    private static func title(_ element: NSAccessibilityProtocol) -> String {
        for text in [element.accessibilityTitle(), element.accessibilityLabel(), element.accessibilityValue() as? String] {
            if let text, !text.isEmpty { return text }
        }
        return ""
    }

    private static let pressable: Set<NSAccessibility.Role> = [.button, .radioButton, .checkBox, .menuItem, .popUpButton]

    private static func click(_ wanted: String) -> Bool {
        for element in elements() {
            guard let role = element.accessibilityRole(), pressable.contains(role), title(element) == wanted else { continue }
            if let button = (element as? NSButton) ?? ((element as? NSCell)?.controlView as? NSButton) {
                button.performClick(nil)
                return true
            }
            if element.accessibilityPerformPress() { return true }
        }
        return false
    }

    /// A real click, at a point counted from the window's top left corner.
    private static func click(x: Double, y: Double) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let point = NSPoint(x: x, y: Double(window.frame.height) - y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    private static func dump(pane: PaneModel?) {
        var lines: [String] = []
        if let window = NSApp.keyWindow { lines.append("  window \(Int(window.frame.width))x\(Int(window.frame.height)) first responder: \(window.firstResponder.map { String(describing: type(of: $0)) } ?? "-")") }
        if let pane {
            lines.append("  prompt: \(pane.promptText.debugDescription) blocks: \(pane.blocks.count) last: \(pane.blocks.last.map { "\($0.command) → \($0.note?.text ?? "exit \(String(describing: $0.exitCode))")" } ?? "-")")
            if let s = pane.session {
                lines.append("  DOC \(s.document.shownPath) mode=\(s.mode) edited=\(s.isEdited) new=\(s.isNew) canSave=\(s.canSave) canSwitch=\(s.canSwitch) mustSave=\(s.mustSaveToLook) asking=\(s.askingToClose) local=\(s.local?.lastPathComponent ?? "-") fetched=\(s.fetched) failed=\(s.fetchFailed) problem=\(s.problem ?? "-") chars=\(s.text.count)")
            } else {
                lines.append("  DOC none")
            }
            if let b = pane.browser {
                lines.append("  BROWSER \(b.folder) items=\(b.items.count) first=\(b.items.prefix(3).map(\.name)) hidden=\(b.showsHidden) problem=\(b.problem ?? "-") cwd=\(pane.cwd)")
            } else {
                lines.append("  BROWSER none cwd=\(pane.cwd)")
            }
        }
        for element in elements() {
            guard let role = element.accessibilityRole() else { continue }
            let text = title(element).replacingOccurrences(of: "\n", with: "⏎")
            guard !text.isEmpty else { continue }
            switch role {
            case .button, .radioButton, .checkBox, .popUpButton:
                var state = element.isAccessibilityEnabled() ? "" : " (disabled)"
                if role == .radioButton, (element.accessibilityValue() as? NSNumber)?.boolValue == true { state += " (selected)" }
                lines.append("  [\(text)]\(state)")
            case .staticText, .textField, .textArea:
                lines.append("  \(role == .textArea ? "TEXT" : "text"): \(text.prefix(160))")
            default:
                break
            }
        }
        log("DUMP\n" + lines.joined(separator: "\n") + "\nEND DUMP")
    }
}
#endif
