import XCTest
@testable import Frog

/// A split pane's close button: shown only when split (on hover or focus), and it closes the
/// pane it sits on, not the focused one.
@MainActor
final class PaneCloseButtonTests: XCTestCase {
    func testShownOnlyWhenSplit() {
        XCTAssertFalse(PaneView.showsClose(split: false, hovering: true, focused: true))
        XCTAssertTrue(PaneView.showsClose(split: true, hovering: true, focused: false))
        XCTAssertTrue(PaneView.showsClose(split: true, hovering: false, focused: true))
        XCTAssertFalse(PaneView.showsClose(split: true, hovering: false, focused: false))
    }

    func testClosingAnUnfocusedPaneKeepsFocus() {
        let panes = Panes(Workspace(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), fresh: true))
        panes.split()
        panes.split()
        XCTAssertEqual(panes.items.count, 3)
        let focused = panes.focused
        let other = panes.items.first { $0 !== focused }!
        panes.close(other)
        XCTAssertEqual(panes.items.count, 2)
        XCTAssertFalse(panes.items.contains { $0 === other })
        XCTAssertTrue(panes.focused === focused)
    }
}
