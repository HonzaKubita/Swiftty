import Foundation
import Testing
@testable import Swiftty

/// How a tab's room is shared between its panes.
@Suite struct SplitTreeTests {
    typealias Tree = SplitTree<Int>

    /// 1 | 2 side by side, with 3 below 2.
    private let three = Tree.leaf(1).inserting(2, beside: 1, axis: .sideBySide).inserting(3, beside: 2, axis: .stacked)

    private func share(of tree: Tree, depth: Int = 0) -> Double? {
        guard case .split(_, _, let share, _, let second) = tree else { return nil }
        return depth == 0 ? share : self.share(of: second, depth: depth - 1)
    }

    @Test func aNewPaneSharesTheRoomOfTheOneItIsPutBeside() {
        #expect(Tree.leaf(1).leaves == [1])
        #expect(three.leaves == [1, 2, 3])
        let frames = Dictionary(uniqueKeysWithValues: three.frames().map { ($0.leaf, $0.frame) })
        #expect(frames[1] == CGRect(x: 0, y: 0, width: 0.5, height: 1))
        #expect(frames[2] == CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
        #expect(frames[3] == CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
        // Beside a pane that isn't there: nothing changes.
        #expect(three.inserting(9, beside: 7, axis: .stacked) == three)
    }

    @Test func aNewPaneCanGoOnAnySide() {
        let one = Tree.leaf(1)
        #expect(one.inserting(2, .right, of: 1).leaves == [1, 2])
        #expect(one.inserting(2, .left, of: 1).leaves == [2, 1])
        #expect(one.inserting(2, .down, of: 1).leaves == [1, 2])
        #expect(one.inserting(2, .up, of: 1).leaves == [2, 1])
        let frames = Dictionary(uniqueKeysWithValues: one.inserting(2, .up, of: 1).frames().map { ($0.leaf, $0.frame) })
        #expect(frames[2] == CGRect(x: 0, y: 0, width: 1, height: 0.5) && frames[1] == CGRect(x: 0, y: 0.5, width: 1, height: 0.5))
        #expect(one.inserting(2, .left, of: 1).neighbor(of: 1, .left) == 2)
    }

    @Test func aClosedPanesRoomGoesToWhatSharedItsSplit() throws {
        let rest = try #require(three.removing(2))
        #expect(rest.leaves == [1, 3])
        let frames = Dictionary(uniqueKeysWithValues: rest.frames().map { ($0.leaf, $0.frame) })
        #expect(frames[3] == CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
        #expect(try #require(three.removing(1)).leaves == [2, 3])
        // The only pane: nothing is left.
        #expect(Tree.leaf(1).removing(1) == nil)
        #expect(Tree.leaf(1).removing(2) == .leaf(1))
    }

    @Test func thePaneNextToOne() {
        #expect(three.neighbor(of: 1, .right) == 2)   // the upper of the two that touch its edge
        #expect(three.neighbor(of: 2, .left) == 1)
        #expect(three.neighbor(of: 3, .left) == 1)
        #expect(three.neighbor(of: 2, .down) == 3)
        #expect(three.neighbor(of: 3, .up) == 2)
        // At the tab's edge there is none.
        #expect(three.neighbor(of: 1, .left) == nil)
        #expect(three.neighbor(of: 1, .up) == nil)
        #expect(three.neighbor(of: 3, .down) == nil)
        #expect(three.neighbor(of: 3, .right) == nil)
    }

    @Test func theNeighbourIsTheOneThatSharesTheMostOfTheEdge() {
        // 1 | (2 above 3), with 2 taking most of the height: from 1, the pane on the right is 2;
        // with 3 taking most of it, 3.
        guard case .split(_, _, _, _, .split(let inner, _, _, _, _)) = three else { Issue.record("not the tree it should be"); return }
        #expect(three.settingShare(0.8, ofSplit: inner).neighbor(of: 1, .right) == 2)
        #expect(three.settingShare(0.2, ofSplit: inner).neighbor(of: 1, .right) == 3)
    }

    @Test func aKeyMovesTheNearestDividerOnItsAxis() {
        // From pane 3, the upright divider is the outer split's, the level one the inner's.
        #expect(share(of: three.movingDivider(nearest: 3, .left)) == 0.45)
        #expect(share(of: three.movingDivider(nearest: 3, .right)) == 0.55)
        #expect(share(of: three.movingDivider(nearest: 3, .up), depth: 1) == 0.45)
        #expect(share(of: three.movingDivider(nearest: 3, .up)) == 0.5)
        // Pane 1 has no level divider: nothing moves.
        #expect(three.movingDivider(nearest: 1, .down) == three)
        #expect(Tree.leaf(1).movingDivider(nearest: 1, .left) == .leaf(1))
    }

    @Test func aPartIsNeverSqueezedAway() {
        var tree = three
        for _ in 0..<40 { tree = tree.movingDivider(nearest: 1, .left) }
        #expect(share(of: tree) == Tree.smallestShare)
        guard case .split(let outer, _, _, _, _) = tree else { Issue.record("not a split"); return }
        #expect(share(of: tree.settingShare(3, ofSplit: outer)) == 1 - Tree.smallestShare)
        #expect(share(of: tree.settingShare(0.3, ofSplit: outer)) == 0.3)
    }
}

/// Where a dragged tab lands among a window's tabs.
@Suite struct TabOrderTests {
    private let tabs: [(id: Int, host: String)] = [(1, "mac"), (2, "mac"), (3, "mac"), (4, "box"), (5, "box")]

    @Test func aTabGoesJustBeforeOrJustAfterTheOneItIsDroppedBeside() {
        #expect(WindowState.order(of: tabs, dropping: (1, "mac"), beside: 3, after: true) == [2, 3, 1, 4, 5])
        #expect(WindowState.order(of: tabs, dropping: (1, "mac"), beside: 3, after: false) == [2, 1, 3, 4, 5])
        #expect(WindowState.order(of: tabs, dropping: (3, "mac"), beside: 1, after: false) == [3, 1, 2, 4, 5])
        #expect(WindowState.order(of: tabs, dropping: (3, "mac"), beside: 1, after: true) == [1, 3, 2, 4, 5])
        // Beside itself, or where it already is: nothing moves.
        #expect(WindowState.order(of: tabs, dropping: (2, "mac"), beside: 2, after: true) == [1, 2, 3, 4, 5])
        #expect(WindowState.order(of: tabs, dropping: (2, "mac"), beside: 3, after: false) == [1, 2, 3, 4, 5])
    }

    @Test func tabsOfAMachineStayTogether() {
        // Dropped beside another machine's tab, or on empty room: the end of its own machine's tabs.
        #expect(WindowState.order(of: tabs, dropping: (1, "mac"), beside: 5, after: true) == [2, 3, 1, 4, 5])
        #expect(WindowState.order(of: tabs, dropping: (1, "mac"), beside: nil) == [2, 3, 1, 4, 5])
        #expect(WindowState.order(of: tabs, dropping: (5, "box"), beside: 4) == [1, 2, 3, 5, 4])
    }

    @Test func aTabFromAnotherWindowJoinsItsMachinesTabs() {
        #expect(WindowState.order(of: tabs, dropping: (9, "mac"), beside: 2) == [1, 9, 2, 3, 4, 5])
        #expect(WindowState.order(of: tabs, dropping: (9, "mac"), beside: 2, after: true) == [1, 2, 9, 3, 4, 5])
        #expect(WindowState.order(of: tabs, dropping: (9, "mac"), beside: nil) == [1, 2, 3, 9, 4, 5])
        #expect(WindowState.order(of: tabs, dropping: (9, "box"), beside: 1) == [1, 2, 3, 4, 5, 9])
        // A machine the window has no tabs on yet: after them all.
        #expect(WindowState.order(of: tabs, dropping: (9, "new"), beside: 3) == [1, 2, 3, 4, 5, 9])
    }
}
