import AppKit
import XCTest
@testable import Komo

final class WindowReferenceTests: XCTestCase {
    // Record AppKit requests without displaying or focusing a real window.
    private final class RecordingWindow: NSWindow {
        var minimized = false
        var actions: [String] = []
        override var isMiniaturized: Bool { minimized }

        override func deminiaturize(_ sender: Any?) {
            actions.append("restore")
            minimized = false
        }

        override func makeKeyAndOrderFront(_ sender: Any?) {
            actions.append("front")
        }
    }

    @MainActor
    func testEveryClickRaisesOnlyTheAttachedWindowAndRestoresFirst() async throws {
        _ = NSApplication.shared
        let main = RecordingWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        let reference = WindowReference()
        let anchor = try XCTUnwrap(main.contentView)
        reference.anchor = anchor

        main.minimized = true
        reference.bringForward()
        reference.bringForward()
        XCTAssertEqual(main.actions, ["restore", "front", "front"])

        main.contentView = nil
        reference.bringForward()
        XCTAssertEqual(main.actions.count, 3)
    }
}
