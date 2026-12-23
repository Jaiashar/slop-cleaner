import Combine
import XCTest
@testable import SlopCleaner

/// The UI's state may only change on the main thread. A sweep once changed it from a background thread,
/// which could leave Combine's lock held forever and freeze the app (December 23, 2026).
final class MainThreadTests: XCTestCase {
    func testSweepChangesStateOnlyOnTheMainThread() {
        let state = AppState()
        state.loadDemo(tab: .now)       // demo: the live tick is ignored, so nothing real is closed or announced
        let lock = NSLock()
        var changes = 0, offMain = 0
        let watch = state.objectWillChange.sink {
            lock.lock(); defer { lock.unlock() }
            changes += 1
            if !Thread.isMainThread { offMain += 1 }
        }
        defer { watch.cancel() }

        // Things that don't exist: each goes through the whole re-check and is found to have already stopped.
        let ids = (0..<3).map { "test-gone-\($0)" }
        let sweep = Suggestion(id: "test-sweep", thingID: nil, severity: .info, symbol: "", title: "", detail: "",
                               evidence: [], action: .sweep(ids: ids), actionTitle: "", notify: false, ignoreLabel: "")
        state.perform(sweep)
        XCTAssertTrue(state.running.contains("test-sweep"))

        let finished = expectation(description: "sweep finished")
        let done = state.$running.dropFirst().filter { !$0.contains("test-sweep") }.first().sink { _ in finished.fulfill() }
        defer { done.cancel() }
        wait(for: [finished], timeout: 60)

        lock.lock(); defer { lock.unlock() }
        XCTAssertGreaterThan(changes, ids.count)
        XCTAssertEqual(offMain, 0, "\(offMain) of \(changes) state changes came from a background thread")
    }
}
