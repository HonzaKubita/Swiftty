import AppKit
import GhosttyVt

/// Turns what the mouse does over the terminal into the bytes a program reads, for the
/// programs that ask to hear of it (an editor, a full-screen prompt that puts its caret
/// where you click). Which of it they hear, and how it is written, depends on the modes
/// the program has set, so the library does it.
extension TerminalEngine {
    enum MouseAction {
        case press, release, motion
        var ghostty: GhosttyMouseAction {
            switch self {
            case .press: GHOSTTY_MOUSE_ACTION_PRESS
            case .release: GHOSTTY_MOUSE_ACTION_RELEASE
            case .motion: GHOSTTY_MOUSE_ACTION_MOTION
            }
        }
    }

    enum MouseButton {
        case left, middle, wheelUp, wheelDown
        var ghostty: GhosttyMouseButton {
            switch self {
            case .left: GHOSTTY_MOUSE_BUTTON_LEFT
            case .middle: GHOSTTY_MOUSE_BUTTON_MIDDLE
            case .wheelUp: GHOSTTY_MOUSE_BUTTON_FOUR
            case .wheelDown: GHOSTTY_MOUSE_BUTTON_FIVE
            }
        }
    }

    /// Whether the program asked for the mouse: clicks and drags are then its own.
    public var wantsMouse: Bool { value(GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, as: Bool.self) ?? false }

    /// The bytes for something the mouse did; nil when the program didn't ask for it.
    /// - Parameters:
    ///   - button: the button it was done with; nil for the pointer moving with none held.
    ///   - position: where, in pixels from the top left corner of the grid.
    ///   - cell: the size of a cell in pixels.
    func encode(mouse action: MouseAction, button: MouseButton?, at position: CGPoint, cell: (width: Int, height: Int),
                flags: NSEvent.ModifierFlags = []) -> Data? {
        guard let terminal, wantsMouse, cell.width > 0, cell.height > 0 else { return nil }
        if mouseEncoder == nil {
            ghostty_mouse_encoder_new(nil, &mouseEncoder)
            // The pointer moving within a cell is not news.
            var yes = true
            if let mouseEncoder { ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &yes) }
        }
        if mouseEvent == nil { ghostty_mouse_event_new(nil, &mouseEvent) }
        guard let mouseEncoder, let mouseEvent else { return nil }
        ghostty_mouse_encoder_set_from_terminal(mouseEncoder, terminal)
        var size = GhosttyMouseEncoderSize()
        size.size = MemoryLayout<GhosttyMouseEncoderSize>.size
        size.screen_width = UInt32(columns * cell.width)
        size.screen_height = UInt32(rows * cell.height)
        size.cell_width = UInt32(cell.width)
        size.cell_height = UInt32(cell.height)
        ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size)
        // (A drag goes on being reported outside the grid, a pointer that only moves does not.)
        var held = button != nil && action != .release
        ghostty_mouse_encoder_set(mouseEncoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &held)

        ghostty_mouse_event_set_action(mouseEvent, action.ghostty)
        if let button {
            ghostty_mouse_event_set_button(mouseEvent, button.ghostty)
        } else {
            ghostty_mouse_event_clear_button(mouseEvent)
        }
        ghostty_mouse_event_set_mods(mouseEvent, Self.mods(flags))
        ghostty_mouse_event_set_position(mouseEvent, GhosttyMousePosition(x: Float(position.x), y: Float(position.y)))
        var out = [UInt8](repeating: 0, count: 128)
        var written = 0
        guard ghostty_mouse_encoder_encode(mouseEncoder, mouseEvent, &out, out.count, &written) == GHOSTTY_SUCCESS,
              written > 0 else { return nil }
        return Data(out[..<written])
    }

    // MARK: Cells

    /// The library's reference to a cell of the viewport. Good until the terminal changes.
    private func gridRef(row: Int, column: Int) -> GhosttyGridRef? {
        guard let terminal, (0..<rows).contains(row), (0..<columns).contains(column) else { return nil }
        var point = GhosttyPoint()
        point.tag = GHOSTTY_POINT_TAG_VIEWPORT
        point.value.coordinate = GhosttyPointCoordinate(x: UInt16(column), y: UInt32(row))
        var ref = GhosttyGridRef()
        return ghostty_terminal_grid_ref(terminal, point, &ref) == GHOSTTY_SUCCESS ? ref : nil
    }

    /// The address the program put behind the text of a viewport cell (OSC 8), if it did.
    func hyperlink(row: Int, column: Int) -> String? {
        guard var ref = gridRef(row: row, column: column) else { return nil }
        var length = 0
        guard ghostty_grid_ref_hyperlink_uri(&ref, nil, 0, &length) == GHOSTTY_OUT_OF_SPACE, length > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: length)
        guard ghostty_grid_ref_hyperlink_uri(&ref, &bytes, bytes.count, &length) == GHOSTTY_SUCCESS else { return nil }
        return String(decoding: bytes[..<length], as: UTF8.self)
    }

    // MARK: Selection

    /// The mouse went down where a selection may start. A second and third press soon after
    /// at the same place select the word and the line.
    /// - Parameters:
    ///   - position: in pixels from the top left corner of the grid.
    ///   - time: when, in seconds, on a clock that only goes forward.
    func beginSelection(at position: CGPoint, cell: (width: Int, height: Int), time: TimeInterval, repeatInterval: TimeInterval) {
        select(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS, at: position, cell: cell) { event in
            var time = UInt64(max(time, 0) * 1e9), interval = UInt64(max(repeatInterval, 0) * 1e9), distance = Double(cell.width)
            ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_TIME_NS, &time)
            ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REPEAT_INTERVAL_NS, &interval)
            ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REPEAT_DISTANCE, &distance)
        }
    }

    /// The mouse moved with the button held: the selection reaches to it.
    /// - Parameter rectangle: select a block of columns, not the text between the two ends.
    func extendSelection(to position: CGPoint, cell: (width: Int, height: Int), rectangle: Bool) {
        select(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG, at: position, cell: cell) { event in
            var rectangle = rectangle
            var geometry = GhosttySelectionGestureGeometry(columns: UInt32(columns), cell_width: UInt32(cell.width), padding_left: 0,
                                                           screen_height: UInt32(rows * cell.height))
            ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_RECTANGLE, &rectangle)
            ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_GEOMETRY, &geometry)
        }
    }

    /// The button came up: the selection stays as it is.
    func endSelection() {
        guard let terminal, let selectionGesture else { return }
        var event: GhosttySelectionGestureEvent?
        guard ghostty_selection_gesture_event_new(nil, &event, GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_RELEASE) == GHOSTTY_SUCCESS,
              let event else { return }
        defer { ghostty_selection_gesture_event_free(event) }
        ghostty_selection_gesture_event(selectionGesture, terminal, event, nil)
    }

    private func select(_ type: GhosttySelectionGestureEventType, at position: CGPoint, cell: (width: Int, height: Int),
                        options: (GhosttySelectionGestureEvent) -> Void) {
        guard let terminal, cell.width > 0, cell.height > 0 else { return }
        if selectionGesture == nil { ghostty_selection_gesture_new(nil, &selectionGesture) }
        // Outside the grid, the nearest cell in it.
        let row = min(max(Int((position.y / CGFloat(cell.height)).rounded(.down)), 0), rows - 1)
        let column = min(max(Int((position.x / CGFloat(cell.width)).rounded(.down)), 0), columns - 1)
        var event: GhosttySelectionGestureEvent?
        guard let selectionGesture, var ref = gridRef(row: row, column: column),
              ghostty_selection_gesture_event_new(nil, &event, type) == GHOSTTY_SUCCESS, let event else { return }
        defer { ghostty_selection_gesture_event_free(event) }
        var point = GhosttySurfacePosition(x: position.x, y: position.y)
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_REF, &ref)
        ghostty_selection_gesture_event_set(event, GHOSTTY_SELECTION_GESTURE_EVENT_OPT_POSITION, &point)
        options(event)
        var selection = GhosttySelection()
        if ghostty_selection_gesture_event(selectionGesture, terminal, event, &selection) == GHOSTTY_SUCCESS {
            ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &selection)
        } else {
            ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, nil)
        }
    }

    public var hasSelection: Bool { value(GHOSTTY_TERMINAL_DATA_SELECTION, as: GhosttySelection.self) != nil }

    func clearSelection() {
        guard let terminal else { return }
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SELECTION, nil)
    }

    /// The selected text: lines that wrapped joined, blanks at their ends left out.
    public var selectedText: String? {
        guard let terminal, var selection = value(GHOSTTY_TERMINAL_DATA_SELECTION, as: GhosttySelection.self) else { return nil }
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS, let formatter else { return nil }
        defer { ghostty_formatter_free(formatter) }
        var yes = true
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &yes)
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_TRIM, &yes)
        ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &selection)
        var ptr: UnsafeMutablePointer<UInt8>?
        var length = 0
        guard ghostty_formatter_format_alloc(formatter, nil, &ptr, &length) == GHOSTTY_SUCCESS, let ptr else { return nil }
        defer { ghostty_free(nil, ptr, length) }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: length), as: UTF8.self)
    }
}
