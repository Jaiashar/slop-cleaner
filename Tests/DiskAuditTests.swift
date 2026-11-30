import XCTest
@testable import SlopCleaner

/// Runs the real disk check on this Mac, read-only (nothing is deleted), and writes what it would clear and
/// why each worktree is kept, for a human to read: $TMPDIR/disk-audit.txt. A reason on nearly every worktree
/// is a blind spot worth a look, the same way InsightAuditTests finds them for processes.
final class DiskAuditTests: XCTestCase {
    func testAuditThisMac() throws {
        let now = Date()
        let items = DiskScanner(now: now).scan()
        let ctx = Worktrees.liveContext(now: now)
        let repos = Worktrees.discoverRepos(cwds: ctx.cwds, saved: UserDefaults(suiteName: "io.github.jaiashar.slopcleaner")?
            .stringArray(forKey: "worktreeRepos") ?? [])
        let w = Worktrees.scan(repos: repos, ctx: ctx)
        let space = DiskSpace.full()
        let tm = DiskScanner.timeMachine()

        var lines = ["free \(Format.bytes(space.free)) of \(Format.bytes(space.total)), purgeable \(Format.bytes(space.purgeable))",
                     "time machine: \(tm.snapshots) local snapshots, backup drive missing: \(tm.driveMissing)",
                     "repos: \(repos.joined(separator: ", "))", ""]
        for k in LeftoverKind.allCases {
            let mine = (items + w.items).filter { $0.kind == k }
            lines.append("\(k.title): \(mine.count) items, \(Format.bytes(mine.reduce(0) { $0 + $1.bytes }))")
            for l in mine.sorted(by: { $0.bytes > $1.bytes }).prefix(k == .finishedWorktrees ? 100 : 5) {
                lines.append("  \(Format.bytes(l.bytes))\t\(l.path)\t\(l.note)")
            }
        }
        lines.append("")
        let byReason = Dictionary(grouping: w.kept, by: \.reason).sorted { $0.value.count > $1.value.count }
        lines.append("worktrees kept, by reason:")
        for (reason, list) in byReason {
            lines.append("  \(list.count)\t\(reason)")
            for k in list.prefix(3) { lines.append("      \(k.path)") }
        }
        // Hard expectations, whatever this Mac holds.
        for l in items + w.items {
            XCTAssertTrue(l.path.hasPrefix(NSHomeDirectory() + "/"), l.path)
            XCTAssertNil(DiskCleaner.refusal(l, paths: DiskPaths(), now: now), "found but the cleaner would refuse: \(l.path)")
            XCTAssertFalse(l.path.contains("/.codex/"), "Codex's own worktrees are never candidates")
        }
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("disk-audit.txt")
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        print("DISK-AUDIT \(url.path)")
    }
}
