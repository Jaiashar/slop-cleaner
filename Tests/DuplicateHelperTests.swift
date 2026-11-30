import XCTest
@testable import SlopCleaner

/// Two copies of Xcode's DeviceHub fight over the clipboard. Only the newer copy may be stopped, only from a
/// click, and only through a narrow Guard path that leaves every other rule in place.
final class DuplicateHelperTests: XCTestCase {
    let hub = "/Applications/Xcode.app/Contents/Applications/DeviceHub.app/Contents/MacOS/DeviceHub"
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func facts(path: String? = nil, older: Bool = true, front: Bool = false, app: Bool = false, clients: Int = 0) -> Guard.Facts {
        var f = Guard.Facts(pid: 5000, uid: getuid(), name: "DeviceHub", path: path ?? hub, applePlatform: true,
                            isFrontmost: front, isRegularApp: app, externalClients: clients)
        f.olderCopyRunning = older
        return f
    }

    func testOnlyTheNewerCopyOfTheExactHelper() {
        XCTAssertTrue(Guard.isSingleInstanceHelper(hub))
        XCTAssertTrue(Guard.isSingleInstanceHelper("/Applications/Xcode-beta.app/Contents/Applications/DeviceHub.app/Contents/MacOS/DeviceHub"))
        XCTAssertFalse(Guard.isSingleInstanceHelper("/Users/x/Applications/Xcode.app/Contents/Applications/DeviceHub.app/Contents/MacOS/DeviceHub"))
        XCTAssertFalse(Guard.isSingleInstanceHelper("/Applications/Xcode.app/Contents/MacOS/Xcode"))
        XCTAssertFalse(Guard.isSingleInstanceHelper("/Applications/Xcode.app/Contents/Applications/Simulator.app/Contents/MacOS/Simulator"))

        XCTAssertNil(Guard.refusal(facts(), kind: .duplicateHelper))
        XCTAssertNotNil(Guard.refusal(facts(older: false), kind: .duplicateHelper), "the first copy is the one in use")
        XCTAssertNotNil(Guard.refusal(facts(app: true), kind: .duplicateHelper), "open as an app: yours to quit")
        XCTAssertNotNil(Guard.refusal(facts(front: true), kind: .duplicateHelper))
        XCTAssertNotNil(Guard.refusal(facts(clients: 1), kind: .duplicateHelper))
        XCTAssertNotNil(Guard.refusal(facts(path: "/Applications/Xcode.app/Contents/MacOS/Xcode"), kind: .duplicateHelper))
        var other = facts(); other.uid = 0
        XCTAssertNotNil(Guard.refusal(other, kind: .duplicateHelper), "never another user's")
    }

    func testTheOtherPathsStillRefuseIt() {
        // Without the duplicate path, it's part of an app and Apple-signed: never stopped.
        XCTAssertNotNil(Guard.refusal(facts(), kind: .signal))
        XCTAssertNotNil(Guard.refusal(facts(), kind: .politeAppQuit))
    }

    func proc(_ pid: Int32, ageMinutes: Double) -> ProcessSnapshot {
        ProcessSnapshot(pid: pid, ppid: 1, uid: 501, name: "DeviceHub", path: hub, args: [], cwd: nil,
                        startTime: now.addingTimeInterval(-ageMinutes * 60), cpu: 0, memory: 200 << 20)
    }

    func context(_ procs: [ProcessSnapshot]) -> RuleContext {
        RuleContext(things: Classifier.classify(procs).things, stats: SystemStats(), history: History(), now: now,
                    thresholds: .make(.normal), driven: [], locks: { _ in nil }, frontmostPID: nil, selfPID: 99999)
    }

    func testCardOffersToQuitTheNewestCopy() {
        let s = Rules.evaluate(context([proc(755, ageMinutes: 700), proc(35043, ageMinutes: 660)]))
            .first { $0.id == "duplicate:DeviceHub" }
        XCTAssertNotNil(s)
        XCTAssertEqual(s?.action, .stopDuplicate(pid: 35043, start: now.addingTimeInterval(-660 * 60)))
        XCTAssertTrue(s?.notify ?? false)
        XCTAssertTrue(AppState.sweepTargets([s!]).isEmpty, "never part of a sweep")
    }

    func testNoCardForOneCopyOrAFreshRestart() {
        XCTAssertNil(Rules.evaluate(context([proc(755, ageMinutes: 700)])).first { $0.id == "duplicate:DeviceHub" })
        XCTAssertNil(Rules.evaluate(context([proc(755, ageMinutes: 700), proc(900, ageMinutes: 1)]))
            .first { $0.id == "duplicate:DeviceHub" }, "a copy that just started may be a restart")
    }
}
