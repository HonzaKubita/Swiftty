import Foundation

/// How the two halves of a split lie.
enum SplitAxis: Equatable, Sendable {
    /// Side by side, with an upright divider between them.
    case sideBySide
    /// One above the other, with a level divider between them.
    case stacked
}

/// A way to go from a pane: to the one beside it, or with the divider beside it.
enum SplitDirection: Equatable, Sendable {
    case left, right, up, down

    var axis: SplitAxis { self == .left || self == .right ? .sideBySide : .stacked }
    /// Towards the end of its axis (right, down), not its start.
    var isForward: Bool { self == .right || self == .down }
}

/// How a tab's room is shared between its panes: one pane, or two parts with a divider
/// between them, each of which is one pane or two parts again.
///
/// It is a value: every change makes another tree, and what shows it is told by the tab
/// that holds it.
indirect enum SplitTree<Leaf: Hashable>: Equatable {
    case leaf(Leaf)
    /// - Parameter share: how much of the room is the first part's (0…1).
    case split(id: UUID, axis: SplitAxis, share: Double, first: SplitTree, second: SplitTree)

    /// A part is never squeezed to less than this much of its split.
    static var smallestShare: Double { 0.1 }
    /// How far a key press moves a divider.
    static var step: Double { 0.05 }

    private static func bounded(_ share: Double) -> Double {
        min(max(share, smallestShare), 1 - smallestShare)
    }

    /// The panes, in reading order (left to right, top to bottom).
    var leaves: [Leaf] {
        switch self {
        case .leaf(let leaf): [leaf]
        case .split(_, _, _, let first, let second): first.leaves + second.leaves
        }
    }

    func contains(_ leaf: Leaf) -> Bool {
        switch self {
        case .leaf(let own): own == leaf
        case .split(_, _, _, let first, let second): first.contains(leaf) || second.contains(leaf)
        }
    }

    /// The tree with `new` put beside `leaf`, sharing its room half and half: after it (to
    /// its right, or below it), or before it (to its left, or above it). Unchanged when
    /// `leaf` isn't in it.
    func inserting(_ new: Leaf, beside leaf: Leaf, axis: SplitAxis, before: Bool = false) -> SplitTree {
        switch self {
        case .leaf(let own):
            guard own == leaf else { return self }
            return .split(id: UUID(), axis: axis, share: 0.5, first: before ? .leaf(new) : self, second: before ? self : .leaf(new))
        case .split(let id, let ownAxis, let share, let first, let second):
            return .split(id: id, axis: ownAxis, share: share,
                          first: first.inserting(new, beside: leaf, axis: axis, before: before),
                          second: second.inserting(new, beside: leaf, axis: axis, before: before))
        }
    }

    /// The tree with `new` put on that side of `leaf`.
    func inserting(_ new: Leaf, _ direction: SplitDirection, of leaf: Leaf) -> SplitTree {
        inserting(new, beside: leaf, axis: direction.axis, before: !direction.isForward)
    }

    /// The tree without `leaf`: what shared a split with it gets the split's whole room.
    /// Nil when it was the only pane.
    func removing(_ leaf: Leaf) -> SplitTree? {
        switch self {
        case .leaf(let own):
            return own == leaf ? nil : self
        case .split(let id, let axis, let share, let first, let second):
            guard let first = first.removing(leaf) else { return second }
            guard let second = second.removing(leaf) else { return first }
            return .split(id: id, axis: axis, share: share, first: first, second: second)
        }
    }

    /// The tree with one split's divider somewhere else.
    func settingShare(_ share: Double, ofSplit split: UUID) -> SplitTree {
        guard case .split(let id, let axis, let own, let first, let second) = self else { return self }
        if id == split { return .split(id: id, axis: axis, share: Self.bounded(share), first: first, second: second) }
        return .split(id: id, axis: axis, share: own,
                      first: first.settingShare(share, ofSplit: split),
                      second: second.settingShare(share, ofSplit: split))
    }

    /// The tree with the divider nearest to `leaf` on that direction's axis moved a step
    /// that way. Unchanged when the pane has no divider on that axis.
    func movingDivider(nearest leaf: Leaf, _ direction: SplitDirection) -> SplitTree {
        moved(nearest: leaf, direction)?.tree ?? self
    }

    /// - Returns: the tree with the divider moved, and whether one was (in this part or
    ///   further in); nil when `leaf` isn't in this part.
    private func moved(nearest leaf: Leaf, _ direction: SplitDirection) -> (tree: SplitTree, done: Bool)? {
        switch self {
        case .leaf(let own):
            return own == leaf ? (self, false) : nil
        case .split(let id, let axis, let share, let first, let second):
            if let inner = first.moved(nearest: leaf, direction) {
                if inner.done { return (.split(id: id, axis: axis, share: share, first: inner.tree, second: second), true) }
            } else if let inner = second.moved(nearest: leaf, direction) {
                if inner.done { return (.split(id: id, axis: axis, share: share, first: first, second: inner.tree), true) }
            } else {
                return nil
            }
            // The pane is in this split, and no divider further in was the one: this one is, if it lies that way.
            guard axis == direction.axis else { return (self, false) }
            let next = Self.bounded(share + (direction.isForward ? Self.step : -Self.step))
            return (.split(id: id, axis: axis, share: next, first: first, second: second), true)
        }
    }

    /// Where each pane is, with the tab's room taken as `room`.
    func frames(in room: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [(leaf: Leaf, frame: CGRect)] {
        switch self {
        case .leaf(let leaf):
            return [(leaf, room)]
        case .split(_, let axis, let share, let first, let second):
            let (a, b): (CGRect, CGRect)
            switch axis {
            case .sideBySide: (a, b) = room.divided(atDistance: room.width * share, from: .minXEdge)
            case .stacked: (a, b) = room.divided(atDistance: room.height * share, from: .minYEdge)
            }
            return first.frames(in: a) + second.frames(in: b)
        }
    }

    /// Every split's room and divider, with the tab's room taken as `room`: for drawing the
    /// dividers and for dragging them.
    func splits(in room: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [(id: UUID, axis: SplitAxis, room: CGRect, share: Double)] {
        guard case .split(let id, let axis, let share, let first, let second) = self else { return [] }
        let (a, b): (CGRect, CGRect)
        switch axis {
        case .sideBySide: (a, b) = room.divided(atDistance: room.width * share, from: .minXEdge)
        case .stacked: (a, b) = room.divided(atDistance: room.height * share, from: .minYEdge)
        }
        return [(id, axis, room, share)] + first.splits(in: a) + second.splits(in: b)
    }

    /// The pane next to `leaf` that way: of those that touch its edge there, the one that
    /// shares the most of it (the upper or left one when two share as much). Nil at the
    /// tab's own edge.
    func neighbor(of leaf: Leaf, _ direction: SplitDirection) -> Leaf? {
        let frames = frames()
        guard let own = frames.first(where: { $0.leaf == leaf })?.frame else { return nil }
        let close = 1e-9
        var best: (leaf: Leaf, shared: CGFloat)?
        for (other, frame) in frames where other != leaf {
            let touches: Bool, shared: CGFloat
            switch direction {
            case .left: touches = abs(frame.maxX - own.minX) < close
            case .right: touches = abs(frame.minX - own.maxX) < close
            case .up: touches = abs(frame.maxY - own.minY) < close
            case .down: touches = abs(frame.minY - own.maxY) < close
            }
            switch direction.axis {
            case .sideBySide: shared = min(frame.maxY, own.maxY) - max(frame.minY, own.minY)
            case .stacked: shared = min(frame.maxX, own.maxX) - max(frame.minX, own.minX)
            }
            guard touches, shared > close else { continue }
            if best == nil || shared > best!.shared + close { best = (other, shared) }
        }
        return best?.leaf
    }
}
