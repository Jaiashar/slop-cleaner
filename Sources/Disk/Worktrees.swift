import Foundation

/// Decides which git worktrees are finished and safe to remove. Read-only: DiskCleaner removes them through
/// git (`git worktree remove`, never with --force), after running this same check again.
///
/// A worktree is removed only when all of these hold:
/// - it's a linked worktree (never a repository's main folder), not locked, not managed by another app;
/// - nothing is running in it, and no Claude session used in the last 3 days works in it;
/// - it hasn't been checked out, committed to or switched in the last 24 hours;
/// - it has no changes and no new files, and every ignored file is either rebuildable (node_modules, build
///   output, caches) or an exact copy of the same file in the main folder (like a copied .env);
/// - it holds no packaged build or release archive;
/// - its commit is on the remote, and the work is finished: its pull request was merged or closed, it's merged
///   into the default branch, or (with GitHub's CLI available) it's pushed and untouched for 7 days.
enum Worktrees {
    static let git = "/usr/bin/git"

    /// Folders tools rebuild (dependency installs, build outputs, caches). Losing them costs a rebuild, nothing more.
    static let rebuildable: Set<String> = [
        "node_modules", "build", "dist", ".gradle", ".cxx", ".externalNativeBuild", ".expo", ".expo-shared", "Pods",
        "DerivedData", ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", ".cache", "__pycache__", ".venv", "venv",
        ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox", "coverage", ".nyc_output", ".build", "target", ".dart_tool",
        ".kotlin", ".swiftpm", "xcuserdata", ".DS_Store", ".eslintcache", "tsconfig.tsbuildinfo",
    ]
    /// Release builds are kept even inside build folders: they may be the exact binary that shipped.
    static let releaseExtensions: Set<String> = ["apk", "aab", "ipa", "xcarchive", "dmg", "pkg"]
    /// Inside build folders, these are huge and never hold a release build, so the search skips them.
    static let skipWhenSearching: Set<String> = ["node_modules", ".gradle", "Pods", ".cxx", "intermediates", "generated",
                                                 "tmp", ".venv", "venv", "__pycache__", ".cache", "kotlin"]
    /// Worktrees another app creates and tracks itself.
    static let managedByApps: [(marker: String, app: String)] = [
        ("/.codex/", "Codex"), ("/.codex-worktrees/", "Codex"), ("/Documents/Codex/", "Codex"),
    ]

    struct Entry: Equatable {
        var path: String
        var head: String = ""
        var branch: String? = nil
        var locked = false
        var prunable = false
        var bare = false
    }

    /// Pull request states from GitHub's CLI (`gh`), when it's installed and signed in.
    struct PRs {
        var available = false
        var open: Set<String> = []
        var finishedBranches: Set<String> = []
        var finishedHeads: Set<String> = []
    }

    struct Context {
        var now = Date()
        /// Working folders and command lines of everything running.
        var cwds: [String] = []
        var commandLines: [String] = []
        /// First words of shared-device lock holders (e.g. "checkout" for "checkout-flow: testing"):
        /// a worktree named like a holder is kept, since that work may still need it.
        var lockWords: Set<String> = []
        /// Folders of Claude sessions used in the last 3 days.
        var sessionFolders: [String] = []
        /// Temp folders (agents' scratch space) are never touched.
        var skipPrefixes = ["/private/", "/tmp/", "/var/"]
    }

    enum Verdict: Equatable {
        case remove(Leftover)
        case keep(String)
        case skip           // not a candidate at all (main folder, bare, missing, temp folder)
    }

    // MARK: - Scan

    static func scan(repos: [String], ctx: Context) -> (items: [Leftover], kept: [KeptWorktree]) {
        var items: [Leftover] = [], kept: [KeptWorktree] = []
        for repo in repos {
            let entries = list(repo: repo)
            guard entries.count > 1 else { continue }
            let prs = prs(repo: repo)
            for e in entries {
                switch check(e, repo: repo, prs: prs, ctx: ctx) {
                case .remove(let l): items.append(l)
                case .keep(let why): kept.append(KeptWorktree(path: e.path, reason: why))
                case .skip: break
                }
            }
        }
        return (items, kept)
    }

    static func check(_ e: Entry, repo: String, prs: PRs, ctx: Context, measuredBytes: UInt64? = nil) -> Verdict {
        let path = e.path
        let fm = FileManager.default
        if e.bare || path == repo || e.prunable || ctx.skipPrefixes.contains(where: { path.hasPrefix($0) }) { return .skip }
        // Don't even open .git in a managed checkout. Documents may require
        // interactive permission, which would stall the entire scheduled scan.
        if let m = managedByApps.first(where: { path.contains($0.marker) }) { return .keep("\(m.app) manages it") }
        if e.locked { return .keep("it's locked in git") }
        guard fm.fileExists(atPath: path), isLinkedWorktree(path) else { return .skip }

        let name = (path as NSString).lastPathComponent.lowercased()
        let branch = e.branch ?? ""
        if let w = ctx.lockWords.first(where: { name.contains($0) || branch.lowercased().contains($0) }) {
            return .keep("a shared-device lock holder (\(w)) may still need it")
        }
        let inside = path + "/"
        if ctx.cwds.contains(where: { $0 == path || $0.hasPrefix(inside) }) { return .keep("something is running in it") }
        if ctx.commandLines.contains(where: { $0.contains(path) }) { return .keep("a running command uses it") }
        if ctx.sessionFolders.contains(where: { $0 == path || $0.hasPrefix(inside) }) {
            return .keep("a Claude session used in the last 3 days works in it")
        }
        guard let touched = lastTouched(path) else { return .keep("can't tell when it was last used") }
        if ctx.now.timeIntervalSince(touched) < LeftoverKind.finishedWorktrees.minIdle { return .keep("used in the last day") }

        // Nothing in it that git or a rebuild can't bring back.
        guard let status = Shell.run(git, ["--no-optional-locks", "-C", path, "status", "--porcelain=v1", "-z", "--ignored=traditional",
                                           "--untracked-files=normal"], timeout: 120), status.status == 0 else {
            return .keep("git couldn't read it")
        }
        var rebuildDirs: [String] = []
        for entry in status.output.split(separator: "\0").map(String.init) where entry.count > 3 {
            let code = entry.prefix(2), file = String(entry.dropFirst(3))
            if code == "??" { return .keep("it has new files that aren't in git") }
            if code != "!!" { return .keep("it has changes that aren't committed") }
            let parts = file.split(separator: "/").map(String.init)
            if let last = parts.last, releaseExtensions.contains((last as NSString).pathExtension.lowercased()) {
                return .keep("it holds a release build (\(last))")
            }
            if parts.contains(where: rebuildable.contains) {
                if file.hasSuffix("/") { rebuildDirs.append(path + "/" + file.dropLast()) }
                continue
            }
            if !sameAsMainCopy(file, worktree: path, repo: repo) {
                return .keep("it has \(file.hasSuffix("/") ? String(file.dropLast()) : file), which isn't in git")
            }
        }
        if let release = releaseBuild(in: rebuildDirs) { return .keep("it holds a release build (\(release))") }

        // The work is safe elsewhere.
        let localRefs = Shell.run(git, ["-C", repo, "for-each-ref", "--contains", e.head,
                                        "--format=%(refname)", "refs/remotes/origin"], timeout: 60)
        let onRemote = localRefs.map { $0.status == 0 && !$0.output.trimmed.isEmpty } ?? false
        let pushed = onRemote || prs.finishedHeads.contains(e.head)
        if !pushed { return .keep("it has commits that aren't pushed") }
        if prs.available, !branch.isEmpty, prs.open.contains(branch) { return .keep("its pull request is still open") }

        var finished: String? = nil
        if prs.available, (!branch.isEmpty && prs.finishedBranches.contains(branch)) || prs.finishedHeads.contains(e.head) {
            finished = "pull request merged or closed"
        } else if let ref = defaultBranch(repo), Shell.run(git, ["-C", path, "merge-base", "--is-ancestor", "HEAD", ref])?.status == 0 {
            finished = "merged into \(ref.replacingOccurrences(of: "refs/remotes/", with: ""))"
        } else if prs.available, ctx.now.timeIntervalSince(touched) >= 7 * 86400 {
            finished = "pushed, untouched for \(Int(ctx.now.timeIntervalSince(touched) / 86400)) days"
        }
        guard let finished else { return .keep("its work isn't merged yet") }

        var l = Leftover(kind: .finishedWorktrees, path: path, bytes: measuredBytes ?? DiskSize.of(path), lastUsed: touched,
                         note: "\(branch.isEmpty ? "detached" : branch) · \(finished)")
        l.repo = repo; l.branch = e.branch; l.head = e.head
        return .remove(l)
    }

    /// Tracking refs can outlive an upstream deletion or force-push. Use the currently advertised tips at removal.
    static func originHeads(_ repo: String) -> [String: String] {
        guard let result = Shell.run(git, ["-C", repo, "ls-remote", "--heads", "origin"], timeout: 25),
              result.status == 0 else { return [:] }
        var heads: [String: String] = [:]
        for line in result.output.split(separator: "\n") {
            let fields = line.split(separator: "\t")
            if fields.count == 2, fields[1].hasPrefix("refs/heads/") {
                heads[String(fields[1].dropFirst("refs/heads/".count))] = String(fields[0])
            }
        }
        return heads
    }

    static func published(_ e: Entry, repo: String, heads: [String: String], prs: PRs) -> Bool {
        if prs.finishedHeads.contains(e.head) || heads.values.contains(e.head) { return true }
        guard !heads.isEmpty,
              let refs = Shell.run(git, ["-C", repo, "for-each-ref", "--contains", e.head,
                                         "--format=%(refname) %(objectname)", "refs/remotes/origin"], timeout: 30),
              refs.status == 0 else { return false }
        for row in refs.output.split(separator: "\n") {
            let fields = row.split(separator: " ")
            guard fields.count == 2, let live = heads[String(fields[0].dropFirst("refs/remotes/origin/".count))] else { continue }
            if fields[1] == live || Shell.run(git, ["-C", repo, "merge-base", "--is-ancestor", e.head, live])?.status == 0 {
                return true
            }
        }
        return false
    }

    // MARK: - Bringing one back

    /// Re-creates a removed worktree at its old path: on its branch if that branch still exists and isn't checked
    /// out elsewhere, otherwise at its exact commit. Ignored files (node_modules, build output) aren't restored.
    static func restore(_ r: RemovedWorktree) -> (ok: Bool, message: String) {
        guard !FileManager.default.fileExists(atPath: r.path) else {
            return (false, "Something is already at \(r.path), so it was left as it is.")
        }
        guard FileManager.default.fileExists(atPath: r.repo + "/.git") else {
            return (false, "Its repository isn't at \(r.repo) any more.")
        }
        var args = ["-C", r.repo, "worktree", "add"]
        if let b = r.branch, !b.isEmpty,
           Shell.run(git, ["-C", r.repo, "show-ref", "--verify", "-q", "refs/heads/\(b)"])?.status == 0,
           !list(repo: r.repo).contains(where: { $0.branch == b }) {
            args += [r.path, b]
        } else {
            args += ["--detach", r.path, r.head]
        }
        let out = Shell.run(git, args, timeout: 600)
        let ok = out?.status == 0 && FileManager.default.fileExists(atPath: r.path)
        ActionRunner.log("\(ok ? "OK" : "FAILED") DISK brought back worktree \(r.path) (\(r.branch ?? r.head))")
        return ok ? (true, "Brought back \(r.name). Its files are back; dependencies like node_modules need installing again.")
                  : (false, "git couldn't bring \(r.name) back: \(out?.output.trimmed ?? "no answer")")
    }

    // MARK: - Git facts

    static func list(repo: String) -> [Entry] {
        guard let result = Shell.run(git, ["-C", repo, "worktree", "list", "--porcelain", "-z"], timeout: 60),
              result.status == 0 else { return [] }
        var entries: [Entry] = [], cur: Entry? = nil
        for line in result.output.components(separatedBy: "\0") {
            if line.hasPrefix("worktree ") {
                if let c = cur { entries.append(c) }
                cur = Entry(path: String(line.dropFirst(9)))
            } else if line.hasPrefix("HEAD ") { cur?.head = String(line.dropFirst(5)) }
            else if line.hasPrefix("branch ") { cur?.branch = String(line.dropFirst(7)).replacingOccurrences(of: "refs/heads/", with: "") }
            else if line == "bare" { cur?.bare = true }
            else if line.hasPrefix("locked") { cur?.locked = true }
            else if line.hasPrefix("prunable") { cur?.prunable = true }
        }
        if let c = cur { entries.append(c) }
        return entries
    }

    static var ghPath: String? {
        ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func prs(repo: String) -> PRs {
        guard let gh = ghPath else { return PRs() }
        func list(_ state: String, _ fields: String, limit: Int) -> [[String: Any]]? {
            guard let r = Shell.run(gh, ["pr", "list", "--state", state, "--limit", "\(limit)", "--json", fields],
                                    timeout: 120, cwd: repo), r.status == 0,
                  let json = try? JSONSerialization.jsonObject(with: Data(r.output.utf8)) as? [[String: Any]] else { return nil }
            return json
        }
        guard let open = list("open", "headRefName", limit: 1000), open.count < 1000,
              let merged = list("merged", "headRefName,headRefOid", limit: 5000),
              let closed = list("closed", "headRefName,headRefOid", limit: 5000) else { return PRs() }
        var p = PRs(available: true)
        p.open = Set(open.compactMap { $0["headRefName"] as? String })
        for pr in merged + closed {
            if let b = pr["headRefName"] as? String { p.finishedBranches.insert(b) }
            if let h = pr["headRefOid"] as? String { p.finishedHeads.insert(h) }
        }
        // A branch with a new open PR isn't finished, even if an older PR from it was.
        p.finishedBranches.subtract(p.open)
        return p
    }

    static func defaultBranch(_ repo: String) -> String? {
        if let r = Shell.run(git, ["-C", repo, "symbolic-ref", "-q", "refs/remotes/origin/HEAD"]), r.status == 0, !r.output.trimmed.isEmpty {
            return r.output.trimmed
        }
        for ref in ["refs/remotes/origin/main", "refs/remotes/origin/master"] {
            if Shell.run(git, ["-C", repo, "show-ref", "--verify", "-q", ref])?.status == 0 { return ref }
        }
        return nil
    }

    // MARK: - Files

    /// `<worktree>/.git` is a file pointing at `<repo>/.git/worktrees/<name>`.
    static func adminDir(_ worktree: String) -> String? {
        var st = stat()
        guard lstat(worktree + "/.git", &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              let s = try? String(contentsOfFile: worktree + "/.git", encoding: .utf8), s.hasPrefix("gitdir: ") else { return nil }
        let p = s.dropFirst(8).trimmingCharacters(in: .whitespacesAndNewlines)
        // Git writes it absolute. (standardizingPath would also drop a leading /private, so only for relative ones.)
        return p.hasPrefix("/") ? p : ((worktree as NSString).appendingPathComponent(p) as NSString).standardizingPath
    }

    static func isLinkedWorktree(_ path: String) -> Bool {
        guard DiskScanner.isPlain(path), path != NSHomeDirectory(), path.count > 1,
              let admin = adminDir(path) else { return false }
        return admin.contains("/.git/worktrees/")
    }

    /// The last checkout, commit or branch switch in this worktree, by git's own records. (Not the index file:
    /// `git status` rewrites it, so any scan would look like use.)
    static func lastTouched(_ worktree: String) -> Date? {
        guard let admin = adminDir(worktree) else { return nil }
        let fm = FileManager.default
        var dates: [Date] = []
        for f in ["HEAD", "logs/HEAD", "ORIG_HEAD"] {
            if let d = (try? fm.attributesOfItem(atPath: admin + "/" + f))?[.modificationDate] as? Date { dates.append(d) }
        }
        if let d = (try? fm.attributesOfItem(atPath: admin))?[.creationDate] as? Date { dates.append(d) }
        if let ct = Shell.run(git, ["-C", worktree, "log", "-1", "--format=%ct", "HEAD"])?.output.trimmed, let t = Double(ct) {
            dates.append(Date(timeIntervalSince1970: t))
        }
        return dates.max()
    }

    /// An ignored file (or folder) that's an exact copy of the same path in the main folder, like a copied .env.
    static func sameAsMainCopy(_ relative: String, worktree: String, repo: String) -> Bool {
        let rel = relative.hasSuffix("/") ? String(relative.dropLast()) : relative
        let mine = worktree + "/" + rel, main = repo + "/" + rel
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: mine, isDirectory: &isDir), BuildCleanup.unredirected(mine) else { return false }
        if !isDir.boolValue { return sameFile(mine, main) }
        var complete = true
        guard let e = fm.enumerator(at: URL(fileURLWithPath: mine), includingPropertiesForKeys: [],
                                    errorHandler: { _, _ in complete = false; return false }) else { return false }
        var n = 0
        for case let url as URL in e {
            var st = stat()
            guard lstat(url.path, &st) == 0 else { return false }
            if st.st_mode & S_IFMT == S_IFDIR { continue }
            guard st.st_mode & S_IFMT == S_IFREG else { return false }
            n += 1
            if n > 200 || !sameFile(url.path, main + url.path.dropFirst(mine.count)) { return false }
        }
        return complete
    }

    private static func sameFile(_ a: String, _ b: String) -> Bool {
        let fm = FileManager.default
        guard BuildCleanup.unredirected(b),
              let sa = (try? fm.attributesOfItem(atPath: a))?[.size] as? UInt64,
              let sb = (try? fm.attributesOfItem(atPath: b))?[.size] as? UInt64, sa == sb, sa <= 1_048_576 else { return false }
        return fm.contentsEqual(atPath: a, andPath: b)
    }

    /// The first packaged build or release archive inside these build folders, if any.
    static func releaseBuild(in dirs: [String]) -> String? {
        let fm = FileManager.default
        for dir in dirs {
            let name = (dir as NSString).lastPathComponent
            if skipWhenSearching.contains(name) { continue }
            guard let e = fm.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: [.isDirectoryKey],
                                        options: [], errorHandler: { _, _ in true }) else { continue }
            for case let url as URL in e {
                if releaseExtensions.contains(url.pathExtension.lowercased()) { return url.lastPathComponent }
                if skipWhenSearching.contains(url.lastPathComponent),
                   (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { e.skipDescendants() }
            }
        }
        return nil
    }

    // MARK: - Context

    /// Repositories with linked worktrees: the ones remembered before, plus any that something running works in.
    static func discoverRepos(cwds: [String], saved: [String], home: String = NSHomeDirectory()) -> [String] {
        let fm = FileManager.default
        var repos = Set(saved.filter { fm.fileExists(atPath: $0 + "/.git/worktrees") })
        for cwd in Set(cwds) where cwd.hasPrefix(home + "/") {
            var dir = cwd
            for _ in 0..<12 {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: dir + "/.git", isDirectory: &isDir) {
                    if isDir.boolValue {
                        if fm.fileExists(atPath: dir + "/.git/worktrees") { repos.insert(dir) }
                    } else if let admin = adminDir(dir), let r = admin.range(of: "/.git/worktrees/") {
                        repos.insert(String(admin[..<r.lowerBound]))
                    }
                    break
                }
                let parent = (dir as NSString).deletingLastPathComponent
                if parent == dir || parent == home || parent.count <= 1 { break }
                dir = parent
            }
        }
        return repos.sorted()
    }

    static func liveContext(paths: DiskPaths = DiskPaths(), now: Date = Date(), processes: [ProcessSnapshot]? = nil) -> Context {
        var ctx = Context(now: now)
        let procs = (processes ?? ProcessSampler().sample(now: now)).filter { $0.uid == getuid() }
        ctx.cwds = procs.compactMap(\.cwd)
        ctx.commandLines = procs.map { $0.args.joined(separator: " ") }
        ctx.lockWords = lockWords(QALocks().root)
        ctx.sessionFolders = recentSessionFolders(paths.claudeSessions, now: now)
        return ctx
    }

    /// First words of lock holders' names, long and specific enough to tie a worktree to the work.
    static func lockWords(_ root: String) -> Set<String> {
        let generic: Set<String> = ["codex", "claude", "agent", "session", "shared", "manual", "test", "tests", "debug"]
        var words = Set<String>()
        for dev in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
            guard let owner = try? String(contentsOfFile: root + "/" + dev + "/owner", encoding: .utf8) else { continue }
            let holder = owner.components(separatedBy: ":").first ?? owner
            let first = holder.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first.map(String.init) ?? ""
            if first.count >= 4 && !generic.contains(first) { words.insert(first) }
        }
        return words
    }

    /// Working folders of Claude sessions (in the Claude app) used in the last 3 days. Read-only.
    static func recentSessionFolders(_ root: String, now: Date) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        let cutoff = now.addingTimeInterval(-3 * 86400)
        for a in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
            for b in (try? fm.contentsOfDirectory(atPath: root + "/" + a)) ?? [] {
                let dir = root + "/" + a + "/" + b
                for f in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where f.hasPrefix("local_") && f.hasSuffix(".json") {
                    let p = dir + "/" + f
                    // A session used recently rewrote its record recently, so older files can be skipped unread.
                    guard let m = (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date, m >= cutoff,
                          let data = fm.contents(atPath: p),
                          let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          d["isArchived"] as? Bool != true else { continue }
                    let last = [d["lastActivityAt"], d["lastFocusedAt"]].compactMap { $0 as? Double }.max() ?? 0
                    guard Date(timeIntervalSince1970: last / 1000) >= cutoff else { continue }
                    for k in ["cwd", "originCwd"] { if let c = d[k] as? String, !c.isEmpty { out.append(c) } }
                }
            }
        }
        return out
    }
}
