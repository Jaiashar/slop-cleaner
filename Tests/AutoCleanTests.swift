import XCTest
@testable import SlopCleaner

/// Automatic cleanup is never a surprise and never a flood: worktrees get a heads-up and can be kept,
/// each check has limits, and only the rebuildable kinds are on until you choose otherwise.
final class AutoCleanTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let gb: UInt64 = 1_073_741_824

    func wt(_ name: String, daysOld: Double = 5, bytes: UInt64 = 2 * 1_073_741_824) -> Leftover {
        Leftover(kind: .finishedWorktrees, path: "/Users/x/wt/\(name)", bytes: bytes,
                 lastUsed: now.addingTimeInterval(-daysOld * 86400), note: "detached · merged", repo: "/Users/x/repo")
    }

    func testWorktreesAreAnnouncedBeforeTheyGo() {
        let found = [wt("a"), wt("b")]
        // First sighting: announced, nothing removed.
        var p = AutoClean.planWorktrees(found: found, due: [:], isKept: { _ in false }, now: now)
        XCTAssertEqual(p.announced.map(\.path), found.map(\.path))
        XCTAssertTrue(p.ready.isEmpty)
        XCTAssertEqual(p.due["/Users/x/wt/a"], now.addingTimeInterval(AutoClean.worktreeHeadsUp))

        // Ten minutes later: still waiting, not announced again.
        p = AutoClean.planWorktrees(found: found, due: p.due, isKept: { _ in false }, now: now.addingTimeInterval(600))
        XCTAssertTrue(p.announced.isEmpty)
        XCTAssertTrue(p.ready.isEmpty)

        // After the heads-up: ready (each one is still re-checked by the cleaner right before).
        p = AutoClean.planWorktrees(found: found, due: p.due, isKept: { _ in false }, now: now.addingTimeInterval(31 * 60))
        XCTAssertEqual(Set(p.ready.map(\.path)), Set(found.map(\.path)))
    }

    func testKeptAndNoLongerFinishedWorktreesAreDropped() {
        let first = AutoClean.planWorktrees(found: [wt("a"), wt("b")], due: [:], isKept: { _ in false }, now: now)
        let later = now.addingTimeInterval(3600)
        // "a" was kept; "b" stopped qualifying (someone started working in it).
        let p = AutoClean.planWorktrees(found: [wt("a")], due: first.due, isKept: { $0.hasSuffix("/a") }, now: later)
        XCTAssertTrue(p.ready.isEmpty)
        XCTAssertTrue(p.due.isEmpty)
        // If "b" qualifies again later, it gets a fresh heads-up.
        let again = AutoClean.planWorktrees(found: [wt("b")], due: p.due, isKept: { _ in false }, now: later)
        XCTAssertEqual(again.announced.map(\.path), ["/Users/x/wt/b"])
        XCTAssertTrue(again.ready.isEmpty)
    }

    func testAtMostTenWorktreesPerCheckOldestFirst() {
        let found = (0..<25).map { wt("w\($0)", daysOld: Double($0)) }
        let due = Dictionary(uniqueKeysWithValues: found.map { ($0.path, now.addingTimeInterval(-1)) })
        let p = AutoClean.planWorktrees(found: found, due: due, isKept: { _ in false }, now: now)
        XCTAssertEqual(p.ready.count, AutoClean.maxWorktreesPerRun)
        XCTAssertEqual(p.ready.first?.path, "/Users/x/wt/w24", "oldest first")
    }

    func testCachesGoInStepsWhenThereIsAnUnusualAmount() {
        let items = (0..<5).map { i in
            Leftover(kind: .testAttachments, path: "/x/\(i)", bytes: 80 * gb, lastUsed: now.addingTimeInterval(-Double(i) * 3600))
        }
        let step = AutoClean.capped(items)
        XCTAssertEqual(step.count, 2, "160 GB of 400 GB this check, the rest at the next ones")
        XCTAssertEqual(step.first?.path, "/x/4", "oldest first")
        let huge = [Leftover(kind: .testAttachments, path: "/x/big", bytes: 300 * gb, lastUsed: now)]
        XCTAssertEqual(AutoClean.capped(huge).count, 1, "a single big item still moves forward")
    }

    func testOnlyRebuildableKindsAreOnByDefault() {
        XCTAssertEqual(Preferences.defaultDiskAuto(saved: nil), Set(LeftoverKind.rebuildableKinds.map(\.rawValue)))
        XCTAssertFalse(Preferences.defaultDiskAuto(saved: nil).contains(LeftoverKind.finishedWorktrees.rawValue))
        XCTAssertEqual(Preferences.defaultDiskAuto(saved: []), [], "once you turn things off, they stay off")
    }

    func testTheNowCardLeavesAutomaticKindsAndKeptWorktreesOut() {
        var r = DiskReport()
        r.items = [Leftover(kind: .gradleCache, path: "/g", bytes: 9 * gb, lastUsed: now),
                   wt("a"), wt("kept-one")]
        let plenty = DiskSpace(free: 400 * gb, total: 2000 * gb)
        // Gradle cache is automatic, so it isn't on the card; the kept worktree never is.
        var s = AppState.diskSuggestions(r, space: plenty, auto: ["gradleCache"], kept: ["/Users/x/wt/kept-one"])
        XCTAssertTrue(s.isEmpty, "2 GB left on the card is under the 5 GB bar: \(s.map(\.title))")
        // When space is low, everything that can go is shown (automatic or not), still never the kept one.
        let low = DiskSpace(free: 30 * gb, total: 2000 * gb)
        s = AppState.diskSuggestions(r, space: low, auto: ["gradleCache"], kept: ["/Users/x/wt/kept-one"])
        XCTAssertEqual(s.first?.id, "disk-leftovers")
        XCTAssertEqual(s.first?.items, ["Unused Gradle build cache · 9.0 GB", "Finished git worktrees (1) · 2.0 GB"])
    }

    func testRemovedWorktreeRecordsKeepWhatsNeededToBringThemBack() {
        var l = wt("a")
        l.branch = "feature"; l.head = "abc123"
        let r = RemovedWorktree(l, at: now)
        XCTAssertEqual(r.path, "/Users/x/wt/a")
        XCTAssertEqual(r.repo, "/Users/x/repo")
        XCTAssertEqual(r.branch, "feature")
        XCTAssertEqual(r.head, "abc123")
        let data = try! JSONEncoder().encode([r])
        XCTAssertEqual(try! JSONDecoder().decode([RemovedWorktree].self, from: data), [r])
    }
}
