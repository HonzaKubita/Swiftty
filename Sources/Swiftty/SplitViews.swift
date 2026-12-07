import SwiftUI

/// A tab's panes, sharing its room as the tab's layout says.
///
/// Every pane is a view of its own in the tab's room, put where the layout says it is: a
/// pane stays the same view when it is split or when its neighbour closes, so it keeps what
/// it shows, and moves and resizes to its new place.
struct TabPanes: View {
    let tab: TabModel
    /// The window (or the Quick Terminal) the tab is shown in.
    let window: WindowState

    /// How panes move to their places when the tab is split, a pane closes or a divider is
    /// moved by a key.
    static let motion = Animation.snappy(duration: 0.28)

    var body: some View {
        GeometryReader { geometry in
            let room = CGRect(origin: .zero, size: geometry.size)
            ZStack(alignment: .topLeading) {
                ForEach(tab.layout.frames(in: room), id: \.leaf) { pane, frame in
                    PaneSlot(pane: pane, tab: tab, window: window)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
                ForEach(tab.layout.splits(in: room), id: \.id) { split in
                    SplitDivider(axis: split.axis, room: split.room, share: split.share) { share in
                        // A drag follows the pointer: it isn't eased into place.
                        var following = Transaction()
                        following.disablesAnimations = true
                        withTransaction(following) { tab.setShare(share, ofSplit: split.id) }
                    } reset: {
                        tab.setShare(0.5, ofSplit: split.id)
                    }
                    .transition(.opacity)
                }
            }
            .frame(width: room.width, height: room.height, alignment: .topLeading)
            .coordinateSpace(.named(SplitDivider.space))
            .animation(Self.motion, value: tab.layout)
        }
    }
}

/// One pane in its place: dimmed a little while another pane has the keyboard, and a click
/// anywhere in it gives it the keyboard.
private struct PaneSlot: View {
    let pane: PaneModel
    let tab: TabModel
    let window: WindowState

    var body: some View {
        PaneView(pane: pane, window: window)
            .overlay {
                // (The click does nothing else: it is taken by this layer.)
                if tab.pane !== pane {
                    // (A shape, which keeps to the pane: a colour would spread under the bar.)
                    Rectangle()
                        .fill(.black.opacity(0.14))
                        .contentShape(.rect)
                        .onTapGesture { tab.focus(pane) }
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: tab.pane === pane)
            .clipped()
    }
}

/// The line between two parts of a split. Dragging it moves it; a double click puts it
/// back in the middle.
private struct SplitDivider: View {
    let axis: SplitAxis
    /// The split's room in the tab's, and how much of it is the first part's.
    let room: CGRect
    let share: Double
    /// The divider was dragged: the first part's share of the split's room is to be this.
    let moved: (Double) -> Void
    let reset: () -> Void

    static let thickness: CGFloat = 1
    /// How wide the strip is that takes the pointer: the line is too thin to hit.
    static let grip: CGFloat = 9
    /// The tab's room, which the drag is measured in.
    static let space = "tab panes"

    var body: some View {
        let isUpright = axis == .sideBySide
        Rectangle()
            .fill(.separator)
            .frame(width: isUpright ? Self.thickness : room.width, height: isUpright ? room.height : Self.thickness)
            .overlay {
                Color.clear
                    .frame(width: isUpright ? Self.grip : nil, height: isUpright ? nil : Self.grip)
                    .contentShape(.rect)
                    .pointerStyle(isUpright ? .columnResize : .rowResize)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space)).onChanged { drag in
                        let length = isUpright ? room.width : room.height
                        guard length > 0 else { return }
                        moved((isUpright ? drag.location.x - room.minX : drag.location.y - room.minY) / length)
                    })
                    .onTapGesture(count: 2, perform: reset)
            }
            .offset(x: isUpright ? room.minX + room.width * share - Self.thickness / 2 : room.minX,
                    y: isUpright ? room.minY : room.minY + room.height * share - Self.thickness / 2)
    }
}
