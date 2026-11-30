import Foundation

/// The only place Slop Cleaner deletes files. Every removal is checked again right before, on facts read at
/// that moment: a plain path inside your home folder, not a link, yours, the exact shape and place of its kind,
/// and unused for at least the kind's minimum. Worktrees also re-run their whole check and are removed through
/// git (`git worktree remove`, which itself refuses anything with changes), never by deleting the folder.
enum DiskCleaner {
    struct Outcome {
        var removed: [Leftover] = []
        var refused: [(item: Leftover, why: String)] = []
        var bytes: UInt64 { removed.reduce(0) { $0 + $1.bytes } }
    }

    /// nil = allowed. Otherwise why it's left alone.
    static func refusal(_ l: Leftover, paths: DiskPaths, now: Date = Date()) -> String? {
        let p = l.path
        guard DiskScanner.isPlain(p) else { return "its path isn't a plain path." }
        guard p.hasPrefix(paths.home + "/") else { return "it's outside your home folder." }
        var st = stat()
        guard lstat(p, &st) == 0 else { return "it's already gone." }
        if (st.st_mode & S_IFMT) == S_IFLNK { return "it's a link." }
        if st.st_uid != getuid() { return "it isn't yours." }
        let scanner = DiskScanner(paths: paths, now: now)
        guard scanner.matchesShape(l.kind, p) else { return "it isn't one of the \(l.kind.title.lowercased())." }
        guard let used = scanner.lastUsed(l.kind, p) else { return "Slop Cleaner can't tell when it was last used." }
        if now.timeIntervalSince(used) < l.kind.minIdle { return "it was used \(Format.ago(now.timeIntervalSince(used)))." }
        return nil
    }

    /// Runs off the main thread. `worktreeContext` is for tests; normally it's read live.
    static func remove(_ items: [Leftover], paths: DiskPaths = DiskPaths(), now: Date = Date(),
                       worktreeContext: Worktrees.Context? = nil, prs: [String: Worktrees.PRs] = [:]) -> Outcome {
        var out = Outcome()
        var ctx = worktreeContext
        var prsByRepo = prs
        for l in items {
            if let why = refusal(l, paths: paths, now: now) {
                out.refused.append((l, why))
                continue
            }
            if l.kind == .finishedWorktrees {
                guard let repo = l.repo else { out.refused.append((l, "its repository is unknown.")); continue }
                if ctx == nil { ctx = Worktrees.liveContext(paths: paths, now: now) }
                if prsByRepo[repo] == nil { prsByRepo[repo] = Worktrees.prs(repo: repo) }
                guard let entry = Worktrees.list(repo: repo).first(where: { $0.path == l.path }) else {
                    out.refused.append((l, "git no longer lists it.")); continue
                }
                let verdict = Worktrees.check(entry, repo: repo, prs: prsByRepo[repo] ?? .init(), ctx: ctx!)
                guard case .remove = verdict else {
                    if case .keep(let why) = verdict { out.refused.append((l, why)) }
                    continue
                }
                let r = Shell.run(Worktrees.git, ["-C", repo, "worktree", "remove", l.path], timeout: 600)
                if r?.status == 0, !FileManager.default.fileExists(atPath: l.path) {
                    out.removed.append(l)
                    ActionRunner.log("DISK removed worktree \(l.path) [\(l.note)] \(Format.bytes(l.bytes)). "
                                     + "Re-create: git -C \(repo) worktree add \(l.path) \(l.head ?? "HEAD")")
                } else {
                    out.refused.append((l, "git didn't remove it: \(r?.output.trimmed ?? "no answer")"))
                }
                continue
            }
            do {
                try FileManager.default.removeItem(atPath: l.path)
                out.removed.append(l)
            } catch {
                out.refused.append((l, error.localizedDescription))
            }
        }
        for kind in LeftoverKind.allCases where kind != .finishedWorktrees {
            let done = out.removed.filter { $0.kind == kind }
            if !done.isEmpty {
                ActionRunner.log("DISK removed \(done.count) \(kind.title.lowercased()), \(Format.bytes(done.reduce(0) { $0 + $1.bytes }))")
            }
        }
        for (l, why) in out.refused.prefix(20) { ActionRunner.log("DISK left \(l.path): \(why)") }
        return out
    }

    /// Deletes Time Machine's local snapshots (only from a person's click). Backups on the backup drive are untouched.
    static func deleteLocalSnapshots() -> (ok: Bool, message: String) {
        let before = DiskScanner.timeMachine().snapshots
        guard before > 0 else { return (true, "There were no local snapshots.") }
        let r = Shell.run("/usr/bin/tmutil", ["deletelocalsnapshots", "/"], timeout: 600)
        let after = DiskScanner.timeMachine().snapshots
        let ok = after < before
        ActionRunner.log("\(ok ? "OK" : "FAILED") DISK deleted local snapshots: \(before) -> \(after)")
        return ok ? (true, "Deleted \(before - after) local snapshot\(before - after == 1 ? "" : "s"). macOS returns the space over the next few minutes.")
                  : (false, "tmutil didn't delete them: \(r?.output.trimmed ?? "no answer")")
    }
}
