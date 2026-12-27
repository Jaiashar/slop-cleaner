import Darwin
import XCTest
@testable import SlopCleaner

final class CPUResponseTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func proc(_ pid: Int32, _ name: String, parent: Int32 = 1, path: String? = nil, args: [String] = [],
              cpu: Double = 90, age: Double = 3600) -> ProcessSnapshot {
        ProcessSnapshot(pid: pid, ppid: parent, uid: getuid(), name: name, path: path ?? "/usr/bin/" + name,
                        args: [name] + args, cwd: nil, startTime: now.addingTimeInterval(-age), cpu: cpu, memory: 0)
    }

    func emulator(headless: Bool = true, age: Double = 3600) -> Thing {
        let args = ["-avd", "Pixel", "-port", "5630"] + (headless ? ["-no-window"] : [])
        return Classifier.classify([proc(33, "qemu-system-aarch64", args: args, cpu: 730, age: age)]).things[0]
    }

    func testHotHeadlessEmulatorHasShortLimitEvenAfterManyRestarts() {
        let t = emulator(), h = History(), memory = UsageMemory()
        h.seed(id: t.id, cpu: 730, minutes: 12, endingAt: now)
        for _ in 0..<11 {
            memory.markClosed(t, now: now.addingTimeInterval(-600))
            memory.observe(t, inUseNow: false, now: now)
        }
        let pick = memory.pick(for: t, history: h, now: now)
        XCTAssertEqual(pick.seconds, 600)
        XCTAssertGreaterThan(memory.pick(for: emulator(headless: false), history: h, now: now).seconds, 600)
        XCTAssertGreaterThan(memory.pick(for: emulator(age: 60), history: h, now: now).seconds, 600)

        var c = RuleContext(things: [t], stats: SystemStats(), history: h, now: now, thresholds: .make(.normal),
                            driven: [], locks: { _ in nil }, frontmostPID: nil)
        func eligible(_ setting: Double = Automation.smart) -> Bool {
            var i = Rules.insights(c)[t.id]!
            i.smart = pick
            return Automation.eligible(i, idleLimit: Automation.limit(setting: setting, insight: i)!)
        }
        XCTAssertTrue(eligible())
        XCTAssertFalse(eligible(0.5))
        c.driven = ["*android"]
        XCTAssertFalse(eligible())
        c.driven = []
        c.locks = { _ in QALock(holder: "QA", since: self.now, stale: false) }
        XCTAssertFalse(eligible())
        XCTAssertEqual(HeatSource.of(t, insight: Rules.insights(c)[t.id]), .work)
        c.locks = { _ in nil }
        h.markClient(t.id, at: now.addingTimeInterval(-120))
        XCTAssertFalse(eligible())
        h.markDriven("emulator-5630", at: now.addingTimeInterval(-30))
        XCTAssertFalse(eligible())
    }

    func testShortBurstSamplingGapAndCoolingCancelFastLimit() {
        let t = emulator(), h = History(), memory = UsageMemory()
        func limit() -> TimeInterval { memory.pick(for: t, history: h, now: now).seconds }
        h.seed(id: t.id, cpu: 730, minutes: 3, endingAt: now)
        XCTAssertGreaterThan(limit(), 600)
        h.seed(id: t.id, cpu: 730, minutes: 10, endingAt: now.addingTimeInterval(-90))
        h.record(things: [t], systemCPU: 0.97, driven: [], frontmostPID: nil, at: now)
        XCTAssertGreaterThan(limit(), 600)
        h.seed(id: t.id, cpu: 730, minutes: 10, endingAt: now.addingTimeInterval(-20))
        var cool = t
        cool.processes[0].cpu = 2
        h.record(things: [cool], systemCPU: 0.97, driven: [], frontmostPID: nil, at: now)
        XCTAssertGreaterThan(limit(), 600)
    }

    func testStaleSerialDoesNotHideLiveNameReservation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["emulator-5630", "Pixel"] {
            let folder = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try name.write(to: folder.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
            let stamp = name == "Pixel" ? now : now.addingTimeInterval(-7200)
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: folder.path)
        }
        let lock = QALocks(root: dir.path).lock(for: ["emulator-5630", "Pixel"], now: now)
        XCTAssertEqual(lock?.holder, "Pixel")
        XCTAssertEqual(lock?.stale, false)
    }

    func testOnlyBusySearchesFromDesktopAgentAreLoweredAndRestored() {
        var changes: [(Int32, Bool)] = []
        let policy = SearchPriority { target, on in changes.append((target.pid, on)); return true }
        let agent = proc(40, "claude", path: "/Users/test/Library/Application Support/Claude/claude-code-fixed/a/claude.app/Contents/MacOS/claude")
        let processes = [agent, proc(41, "zsh", parent: 40), proc(42, "grep", parent: 41),
                         proc(43, "git", parent: 41, args: ["log", "-Stest"]), proc(44, "git", parent: 41, args: ["push"]),
                         proc(45, "rg"), proc(46, "node", parent: 41), proc(47, "rg", parent: 46),
                         proc(48, "grep", parent: 41, cpu: 1), proc(49, "Python", parent: 41)]
        func tick(_ offset: Double, _ cpu: Double, enabled: Bool = true) {
            policy.update(enabled: enabled, cpu: cpu, procs: processes, now: now.addingTimeInterval(offset))
        }
        tick(0, 0)
        tick(10, 0.97)
        XCTAssertTrue(changes.isEmpty)
        tick(20, 0.96)
        XCTAssertEqual(changes.map(\.0), [42, 43])
        tick(30, 0.82)
        XCTAssertEqual(policy.lowered.count, 2)
        tick(40, 0.74)
        XCTAssertTrue(policy.lowered.isEmpty)
        XCTAssertEqual(changes.map(\.1), [true, true, false, false])
        tick(50, 0.99)
        tick(60, 0.99)
        tick(70, 0.99, enabled: false)
        XCTAssertTrue(policy.lowered.isEmpty)
        XCTAssertEqual(changes.count, 8)
    }

    func testFinishedSearchIsNotRestoredOnAReusedPID() {
        var changes = [Bool]()
        let policy = SearchPriority { _, on in changes.append(on); return true }
        let agent = proc(40, "claude", path: "/Users/test/Library/Application Support/Claude/claude-code/a/claude.app/Contents/MacOS/claude")
        let procs = [agent, proc(42, "rg", parent: 40)]
        for offset in [0.0, 10, 20] {
            policy.update(enabled: true, cpu: 0.97, procs: procs, now: now.addingTimeInterval(offset))
        }
        policy.update(enabled: true, cpu: 0.4, procs: [proc(42, "rg", age: 1)], now: now.addingTimeInterval(30))
        XCTAssertEqual(changes, [true])
        XCTAssertTrue(policy.lowered.isEmpty)
    }

    func testNativePriorityAndIdentityCheckOnThrowawayChild() throws {
        let child = Process()
        let input = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
        child.arguments = ["test"]
        child.standardInput = input
        try child.run()
        defer { input.fileHandleForWriting.closeFile(); child.waitUntilExit() }
        let pid = child.processIdentifier
        let sampler = ProcessSampler()
        let p = try XCTUnwrap(sampler.sample().first { $0.pid == pid })
        let target = SearchPriority.Target(p)
        XCTAssertFalse(SearchPriority.setBackground(.init(proc(pid, "grep")), true))
        XCTAssertTrue(SearchPriority.setBackground(target, true))
        XCTAssertFalse(SearchPriority.setBackground(target, true))
        XCTAssertTrue(SearchPriority.setBackground(target, false))
        XCTAssertTrue(child.isRunning)
    }
}

extension CPUResponseTests {
    func testReservationBeginsBeforeOwnerFileIsWritten() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("device"), withIntermediateDirectories: true)
        XCTAssertEqual(QALocks(root: root.path).lock(for: ["device"])?.stale, false)
    }

    func testBundledRipgrepOnlyMatchesItsOwnCodexParent() {
        let root = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/"
        let codex = proc(40, "codex", path: root + "CodexCLI.app/Contents/MacOS/codex")
        let rg = proc(41, "rg", parent: 40, path: root + "codex-path/rg")
        let byPID = [codex.pid: codex]
        XCTAssertTrue(SearchPriority.isSearch(rg, byPID: byPID))
        XCTAssertFalse(SearchPriority.isSearch(rg, byPID: [40: proc(40, "codex")]))
        XCTAssertFalse(SearchPriority.isSearch(proc(42, "rg", parent: 40, path: "/Applications/Editor.app/bin/rg"), byPID: byPID))
        XCTAssertFalse(SearchPriority.isSearch(proc(43, "git", parent: 40, args: ["checkout", "log"]), byPID: byPID))
        XCTAssertTrue(SearchPriority.isSearch(proc(44, "git", parent: 40, args: ["grep", "pattern"]), byPID: byPID))
    }
}
