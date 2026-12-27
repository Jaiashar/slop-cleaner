import XCTest
@testable import SlopCleaner

/// Finished worktrees: removed only when everything in them is safe elsewhere (git remote, or rebuildable),
/// nothing uses them, and their work is done. Uses throwaway git repositories with a local "origin".
final class WorktreeTests: XCTestCase {
    var root: String!
    var main: String { root + "/main" }
    let fm = FileManager.default
    /// Three days from now, so everything made in the test counts as untouched for a day.
    let later = Date().addingTimeInterval(3 * 86400)

    override func setUpWithError() throws {
        root = NSTemporaryDirectory() + "slop-wt-\(UUID().uuidString)"
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        root = realpath(root, &buf) != nil ? String(cString: buf) : root      // the same form git prints
        try git(["init", "-q", "--bare", "-b", "main", root + "/origin.git"], in: root)
        try git(["clone", "-q", root + "/origin.git", main], in: root)
        try write(main + "/.gitignore", "node_modules/\nbuild/\n.env\nnotes.txt\n")
        try write(main + "/README.md", "hi\n")
        try write(main + "/.env", "API_URL=https://example.test\n")
        try git(["add", "."], in: main)
        try git(["commit", "-q", "-m", "first"], in: main)
        try git(["push", "-q", "origin", "main"], in: main)
    }

    override func tearDownWithError() throws { try? fm.removeItem(atPath: root) }

    // MARK: - Helpers

    @discardableResult
    func git(_ args: [String], in dir: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-c", "user.name=Test", "-c", "user.email=test@example.test", "-c", "commit.gpgsign=false"] + args
        p.currentDirectoryURL = URL(fileURLWithPath: dir)
        var env = ProcessInfo.processInfo.environment
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if p.terminationStatus != 0 { throw NSError(domain: "git", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: out]) }
        return out
    }

    func write(_ path: String, _ text: String) throws {
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// A worktree checked out at main's pushed commit (so its work is already merged).
    func worktree(_ name: String) throws -> String {
        let path = root + "/" + name
        try git(["worktree", "add", "-q", "--detach", path, "origin/main"], in: main)
        return path
    }

    func entry(_ path: String) -> Worktrees.Entry {
        Worktrees.list(repo: main).first { $0.path == path }!
    }

    func ctx(now: Date? = nil) -> Worktrees.Context {
        var c = Worktrees.Context(now: now ?? later)
        c.skipPrefixes = []          // the test repos live in the temp folder
        return c
    }

    func verdict(_ path: String, _ c: Worktrees.Context? = nil, prs: Worktrees.PRs = .init()) -> Worktrees.Verdict {
        Worktrees.check(entry(path), repo: main, prs: prs, ctx: c ?? ctx())
    }

    func keepReason(_ v: Worktrees.Verdict) -> String? { if case .keep(let r) = v { return r }; return nil }
    func isRemove(_ v: Worktrees.Verdict) -> Bool { if case .remove = v { return true }; return false }

    // MARK: - Tests

    func testFinishedCleanWorktreeCanGo() throws {
        let wt = try worktree("done")
        let v = verdict(wt)
        XCTAssertTrue(isRemove(v), "\(v)")
        if case .remove(let l) = v {
            XCTAssertEqual(l.repo, main)
            XCTAssertTrue(l.note.contains("merged into origin/main"), l.note)
        }
    }

    func testRebuildableAndCopiedFilesDontBlock() throws {
        let wt = try worktree("deps")
        try write(wt + "/node_modules/left-pad/index.js", "module.exports = 1\n")
        try write(wt + "/build/intermediates/x.o", "obj")
        try write(wt + "/.env", "API_URL=https://example.test\n")       // same as the main folder's
        XCTAssertTrue(isRemove(verdict(wt)), "\(verdict(wt))")
    }

    func testAnythingNotSafeElsewhereKeepsIt() throws {
        let dirty = try worktree("dirty")
        try write(dirty + "/README.md", "changed\n")
        XCTAssertEqual(keepReason(verdict(dirty)), "it has changes that aren't committed")

        let untracked = try worktree("untracked")
        try write(untracked + "/new.swift", "let x = 1\n")
        XCTAssertEqual(keepReason(verdict(untracked)), "it has new files that aren't in git")

        let notes = try worktree("notes")
        try write(notes + "/notes.txt", "my thoughts\n")                  // ignored, and not anywhere else
        XCTAssertEqual(keepReason(verdict(notes)), "it has notes.txt, which isn't in git")

        let env = try worktree("env")
        try write(env + "/.env", "API_KEY=only-here\n")                    // differs from the main folder's
        XCTAssertEqual(keepReason(verdict(env)), "it has .env, which isn't in git")

        let release = try worktree("release")
        try write(release + "/build/outputs/bundle/release/app-release.aab", "binary")
        XCTAssertEqual(keepReason(verdict(release)), "it holds a release build (app-release.aab)")

        let unpushed = try worktree("unpushed")
        try write(unpushed + "/README.md", "more\n")
        try git(["commit", "-q", "-am", "local only"], in: unpushed)
        XCTAssertEqual(keepReason(verdict(unpushed)), "it has commits that aren't pushed")
    }

    func testPushedButUnmergedWorkIsKept() throws {
        let wt = root + "/feature"
        try git(["worktree", "add", "-q", "-b", "feature", wt, "origin/main"], in: main)
        try write(wt + "/README.md", "feature\n")
        try git(["commit", "-q", "-am", "feature"], in: wt)
        try git(["push", "-q", "origin", "feature"], in: wt)
        XCTAssertEqual(keepReason(verdict(wt)), "its work isn't merged yet")

        // With pull request info: an open PR keeps it; a merged one lets it go.
        var prs = Worktrees.PRs(available: true)
        prs.open = ["feature"]
        XCTAssertEqual(keepReason(verdict(wt, prs: prs)), "its pull request is still open")
        prs.open = []
        prs.finishedBranches = ["feature"]
        XCTAssertTrue(isRemove(verdict(wt, prs: prs)))
    }

    func testUseRecencyLocksAndOtherAppsKeepIt() throws {
        let wt = try worktree("busy-thing")
        XCTAssertEqual(keepReason(verdict(wt, ctx(now: Date()))), "used in the last day")

        var c = ctx()
        c.cwds = [wt + "/frontend"]
        XCTAssertEqual(keepReason(verdict(wt, c)), "something is running in it")

        c = ctx()
        c.commandLines = ["node metro --root \(wt)"]
        XCTAssertEqual(keepReason(verdict(wt, c)), "a running command uses it")

        c = ctx()
        c.sessionFolders = [wt]
        XCTAssertEqual(keepReason(verdict(wt, c)), "a Claude session used in the last 3 days works in it")

        c = ctx()
        c.lockWords = ["busy"]
        XCTAssertEqual(keepReason(verdict(wt, c)), "a shared-device lock holder (busy) may still need it")

        let codex = root + "/.codex/worktrees/abc"
        try git(["worktree", "add", "-q", "--detach", codex, "origin/main"], in: main)
        XCTAssertEqual(keepReason(verdict(codex)), "Codex manages it")

        try git(["worktree", "lock", wt], in: main)
        XCTAssertEqual(keepReason(verdict(wt)), "it's locked in git")
    }

    func testTheMainFolderAndTempFoldersAreNeverCandidates() throws {
        XCTAssertEqual(Worktrees.check(entry(main), repo: main, prs: .init(), ctx: ctx()), .skip)
        let wt = try worktree("tmp-like")
        var c = ctx()
        c.skipPrefixes = [root]
        XCTAssertEqual(verdict(wt, c), .skip)
    }

    func testCleanerRemovesThroughGitAndReChecksFirst() throws {
        let done = try worktree("done")
        try write(done + "/node_modules/x/index.js", "1")
        let changed = try worktree("changed")
        guard case .remove(let a) = verdict(done), case .remove(let b) = verdict(changed) else { return XCTFail("both finished") }
        try write(changed + "/README.md", "edited after the scan\n")        // someone started working in it

        let out = DiskCleaner.remove([a, b], paths: DiskPaths(home: root), now: later, worktreeContext: ctx(),
                                     prs: [main: .init()])
        XCTAssertEqual(out.removed.map(\.path), [done])
        XCTAssertFalse(fm.fileExists(atPath: done))
        XCTAssertTrue(fm.fileExists(atPath: changed + "/README.md"), "changed since the scan: left alone")
        XCTAssertFalse(try git(["worktree", "list"], in: main).contains(done), "removed through git, not just deleted")
    }

    func testDeletedRemoteBranchIsNotPublicationProof() throws {
        let wt = try worktree("old-tip")
        try git(["switch", "-qc", "finished-topic"], in: wt)
        try write(wt + "/README.md", "new topic\n")
        try git(["commit", "-qam", "topic"], in: wt)
        try git(["push", "-q", "origin", "finished-topic"], in: wt)
        let topic = entry(wt)
        XCTAssertTrue(Worktrees.published(topic, repo: main, heads: Worktrees.originHeads(main), prs: .init()))

        // Leave the stale tracking ref in place, as it would be after a deletion from another clone.
        try git(["--git-dir", root + "/origin.git", "update-ref", "-d", "refs/heads/finished-topic"], in: main)
        let live = Worktrees.originHeads(main)
        XCTAssertNotNil(live["main"])
        XCTAssertNil(live["finished-topic"])
        XCTAssertEqual(try git(["rev-parse", "origin/finished-topic"], in: main).trimmed, topic.head)
        XCTAssertFalse(Worktrees.published(topic, repo: main, heads: live, prs: .init()))
    }

    func testCleanerKeepsACheckoutThatChangedSinceReview() throws {
        let wt = try worktree("reviewed")
        guard case .remove(let reviewed) = verdict(wt) else { return XCTFail("finished") }
        try git(["switch", "-qc", "new-work"], in: wt)
        let out = DiskCleaner.remove([reviewed], paths: DiskPaths(home: root), now: later,
                                     worktreeContext: ctx(), prs: [main: .init()])
        XCTAssertTrue(out.removed.isEmpty)
        XCTAssertEqual(out.refused.first?.why, "its checkout changed since the scan.")
        XCTAssertTrue(fm.fileExists(atPath: wt))
    }

    func testARemovedWorktreeCanBeBroughtBack() throws {
        let wt = root + "/feature-back"
        try git(["worktree", "add", "-q", "-b", "feature-back", wt, "origin/main"], in: main)
        var prs = Worktrees.PRs(available: true)
        prs.finishedBranches = ["feature-back"]
        guard case .remove(let l) = verdict(wt, prs: prs) else { return XCTFail("finished") }
        let out = DiskCleaner.remove([l], paths: DiskPaths(home: root), now: later, worktreeContext: ctx(), prs: [main: prs])
        XCTAssertEqual(out.removed.count, 1)
        XCTAssertFalse(fm.fileExists(atPath: wt))

        let back = Worktrees.restore(RemovedWorktree(out.removed[0]))
        XCTAssertTrue(back.ok, back.message)
        XCTAssertTrue(fm.fileExists(atPath: wt + "/README.md"))
        XCTAssertEqual(Worktrees.list(repo: main).first { $0.path == wt }?.branch, "feature-back", "back on its branch")

        // Never over something that's already there.
        XCTAssertFalse(Worktrees.restore(RemovedWorktree(out.removed[0])).ok)
    }

    func testReposAreFoundFromWhereThingsRun() throws {
        let wt = try worktree("found")
        let repos = Worktrees.discoverRepos(cwds: [wt + "/sub"], saved: [], home: root)
        XCTAssertEqual(repos, [main])
    }
}

extension WorktreeTests {
    func testKeepDuringRecheckCancelsRemoval() throws {
        let wt = try worktree("kept")
        guard case .remove(let reviewed) = verdict(wt) else { return XCTFail("expected candidate") }
        var checked = false
        let out = DiskCleaner.remove([reviewed], paths: DiskPaths(home: root), now: later,
                                     worktreeContext: ctx(), prs: [main: .init()], stillAllowed: { _ in
            checked = true
            return false
        })
        XCTAssertTrue(checked)
        XCTAssertTrue(out.removed.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: wt))
    }

    func testManagedCheckoutIsExcludedBeforeAnyFilesystemCheck() {
        let entry = Worktrees.Entry(path: root + "/Documents/Codex/unused")
        XCTAssertEqual(Worktrees.check(entry, repo: main, prs: .init(), ctx: ctx()), .keep("Codex manages it"))
    }

    func testIgnoredLinkIsNotAnIndependentCopy() throws {
        let wt = try worktree("linked")
        try fm.createSymbolicLink(atPath: wt + "/.env", withDestinationPath: main + "/.env")
        XCTAssertNotNil(keepReason(verdict(wt)))
    }
}
