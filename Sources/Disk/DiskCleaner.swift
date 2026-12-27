import Foundation

/// The only place Slop Cleaner deletes files. Every removal is checked again right before, on facts read at
/// that moment: a plain path in its allowed location, owned by you and free of symbolic links,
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
        let inScratch = l.kind == .temporaryBuild && p.hasPrefix(paths.claudeScratch + "/")
        guard inScratch || p.hasPrefix(paths.home + "/") else { return "it's outside its allowed location." }
        var st = stat()
        guard lstat(p, &st) == 0 else { return "it's already gone." }
        if (st.st_mode & S_IFMT) == S_IFLNK { return "it's a link." }
        do {
            var home = stat()
            guard BuildCleanup.unredirected(p), stat(paths.home, &home) == 0, home.st_dev == st.st_dev else {
                return "its path is linked or on a different volume."
            }
        }
        if st.st_uid != getuid() { return "it isn't yours." }
        let scanner = DiskScanner(paths: paths, now: now)
        guard scanner.matchesShape(l.kind, p) else { return "it isn't one of the \(l.kind.title.lowercased())." }
        guard let used = scanner.lastUsed(l.kind, p) else { return "Slop Cleaner can't tell when it was last used." }
        if now.timeIntervalSince(used) < l.kind.minIdle { return "it was used \(Format.ago(now.timeIntervalSince(used)))." }
        return nil
    }

    /// Runs off the main thread. `worktreeContext` is for tests; normally it's read live.
    static func remove(_ items: [Leftover], paths: DiskPaths = DiskPaths(), now: Date = Date(),
                       worktreeContext: Worktrees.Context? = nil, prs: [String: Worktrees.PRs] = [:],
                       buildActivity: BuildCleanup.Activity? = nil,
                       stillAllowed: (Leftover) -> Bool = { _ in true }) -> Outcome {
        var out = Outcome()
        var prsByRepo = prs
        var headsByRepo: [String: [String: String]] = [:]
        var activity = buildActivity
        var sampledAt = Date.distantPast
        var entriesByRepo: [String: [Worktrees.Entry]] = [:]
        for l in items {
            if let why = refusal(l, paths: paths, now: now) {
                out.refused.append((l, why))
                continue
            }
            if l.kind == .finishedWorktrees {
                guard let repo = l.repo else { out.refused.append((l, "its repository is unknown.")); continue }
                if prsByRepo[repo] == nil { prsByRepo[repo] = Worktrees.prs(repo: repo) }
                let pullRequests = prsByRepo[repo] ?? .init()
                if worktreeContext == nil, headsByRepo[repo] == nil { headsByRepo[repo] = Worktrees.originHeads(repo) }
                guard let entry = Worktrees.list(repo: repo).first(where: { $0.path == l.path }) else {
                    out.refused.append((l, "git no longer lists it.")); continue
                }
                guard entry.head == l.head, entry.branch == l.branch else {
                    out.refused.append((l, "its checkout changed since the scan.")); continue
                }
                guard worktreeContext != nil || Worktrees.published(entry, repo: repo, heads: headsByRepo[repo] ?? [:], prs: pullRequests) else {
                    out.refused.append((l, "its exact commit couldn't be verified on the remote.")); continue
                }
                let context = worktreeContext ?? Worktrees.liveContext(paths: paths, now: Date())
                switch Worktrees.check(entry, repo: repo, prs: pullRequests, ctx: context, measuredBytes: l.bytes) {
                case .remove: break
                case .keep(let why): out.refused.append((l, why)); continue
                case .skip: out.refused.append((l, "it's no longer an eligible checkout.")); continue
                }
                if worktreeContext == nil || buildActivity != nil {
                    let current = buildActivity ?? BuildCleanup.activity(paths: paths, now: Date(), ignoreGitWatchDirectories: true)
                    guard let current, !current.inUse(l.path) else {
                        out.refused.append((l, "the checkout is active or file use couldn't be checked.")); continue
                    }
                }
                guard Worktrees.list(repo: repo).first(where: { $0.path == l.path }) == entry else {
                    out.refused.append((l, "its checkout changed during the check."))
                    continue
                }
                guard stillAllowed(l) else { continue }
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
            var gradleLock: Int32? = nil
            defer { if let gradleLock { close(gradleLock) } }
            if l.kind.isBuildCache {
                if buildActivity == nil, Date().timeIntervalSince(sampledAt) > 2 {
                    sampledAt = Date()
                    activity = BuildCleanup.activity(paths: paths, now: sampledAt)
                    entriesByRepo.removeAll()
                }
                guard let activity, activity.permits(l, paths: paths) else {
                    out.refused.append((l, "a build or test is active, or file use couldn't be checked."))
                    continue
                }
                if l.kind == .androidBuild {
                    guard let root = BuildCleanup.worktreeRoot(l.path), let repo = l.repo, !activity.inUse(root) else {
                        out.refused.append((l, "its checkout is active or unknown."))
                        continue
                    }
                    if entriesByRepo[repo] == nil { entriesByRepo[repo] = Worktrees.list(repo: repo) }
                    guard let entry = entriesByRepo[repo]?.first(where: { $0.path == root }),
                          BuildCleanup.eligible(entry, repo: repo, paths: paths, context: activity.worktrees),
                          BuildCleanup.ignored(l.path, in: root) else {
                        out.refused.append((l, "Git couldn't verify that it was ignored output in an idle worktree."))
                        continue
                    }
                }
                if l.kind == .derivedData {
                    let scanner = DiskScanner(paths: paths, now: now)
                    guard let project = scanner.derivedDataProject(l.path), !activity.inUse(project),
                          let workspace = NSDictionary(contentsOfFile: project + "/info.plist")?["WorkspacePath"] as? String,
                          workspace.hasPrefix("/"), !activity.inUse(workspace),
                          !activity.inUse((workspace as NSString).deletingLastPathComponent) else {
                        out.refused.append((l, "its Xcode workspace is active or unknown."))
                        continue
                    }
                }
                if l.kind == .temporaryBuild {
                    let temporary = TemporaryBuilds(paths: paths, now: now)
                    guard let location = temporary.location(l.path),
                          temporary.isGeneratedArtifact(l.path, at: location) else {
                        out.refused.append((l, "its scratch session is active or the output couldn't be verified."))
                        continue
                    }
                }
                if l.kind == .gradleCache {
                    gradleLock = BuildCleanup.lockGradleCache(paths.gradleBuildCache)
                    guard gradleLock != nil, refusal(l, paths: paths, now: now) == nil else {
                        out.refused.append((l, "Gradle's cache is busy or the entry changed."))
                        continue
                    }
                }
            }
            guard stillAllowed(l) else { continue }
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
    static func deleteLocalSnapshots() -> (removed: Int, message: String) {
        guard let before = TimeMachineDiskStatus.readSnapshots()?.count else {
            return (0, "Could not check which local snapshots are present.")
        }
        guard before > 0 else { return (0, "There were no local snapshots.") }
        let r = Shell.run("/usr/bin/tmutil", ["deletelocalsnapshots", "/"], timeout: 600)
        guard let after = TimeMachineDiskStatus.readSnapshots()?.count else {
            return (0, "Snapshot deletion finished without a verified result.")
        }
        let removed = max(0, before - after)
        ActionRunner.log("\(removed > 0 ? "OK" : "FAILED") DISK deleted local snapshots: \(before) -> \(after)")
        return removed > 0 ? (removed, "Removed \(removed) local snapshot\(removed == 1 ? "" : "s").")
                           : (0, "tmutil didn't delete them: \(r?.output.trimmed ?? "no answer")")
    }
}
