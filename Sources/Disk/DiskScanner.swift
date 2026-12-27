import Foundation

/// Finds leftovers. Read-only: it never deletes (DiskCleaner does, after its own checks).
/// `lastUsed(_:_:)` is the single definition of "when was this last used", shared with DiskCleaner,
/// so the check right before deleting is exactly the one that found it.
struct DiskScanner {
    var paths = DiskPaths()
    var now = Date()

    private var fm: FileManager { .default }

    func scan(kinds: [LeftoverKind] = LeftoverKind.allCases.filter { !$0.isHeavy }) -> [Leftover] {
        var out: [Leftover] = []
        for k in kinds {
            switch k {
            case .testAttachments: out += testAttachments()
            case .simulatorTemp: out += simulatorTemp()
            case .gradleCache: out += gradleCache()
            case .androidBuild: break           // Android builds need the registered worktrees
            case .derivedData: out += derivedData()
            case .temporaryBuild:
                let temporary = TemporaryBuilds(paths: paths, now: now)
                out += temporary.candidates().compactMap { make(.temporaryBuild, $0) }
            case .updaterDownloads: out += updaterDownloads()
            case .finishedWorktrees: break      // Worktrees.scan, on its own slower schedule
            }
        }
        return out
    }

    // MARK: - Where each kind lives, and its exact shape

    /// <Devices>/<UDID>/data/Containers/Data/InternalDaemon/<id>/tmp/Attachments/<entry>, in a container that
    /// belongs to Apple's test manager (testmanagerd).
    func isTestAttachment(_ path: String) -> Bool {
        let c = components(path, under: paths.simDevices)
        guard c.count == 9, isUUID(c[0]), c[1] == "data", c[2] == "Containers", c[3] == "Data", c[4] == "InternalDaemon",
              c[6] == "tmp", c[7] == "Attachments", !c[8].hasPrefix(".") else { return false }
        return Self.containerID(paths.simDevices + "/" + c[0...5].joined(separator: "/")) == "com.apple.testmanagerd"
    }

    /// <Devices>/<UDID>/data/tmp/CoordinatedZipFile<random>
    func isSimulatorTemp(_ path: String) -> Bool {
        let c = components(path, under: paths.simDevices)
        return c.count == 4 && isUUID(c[0]) && c[1] == "data" && c[2] == "tmp" && c[3].hasPrefix("CoordinatedZipFile")
            && c[3].count > "CoordinatedZipFile".count
    }

    /// <build-cache-1>/<32 hex characters> (never its lock or gc.properties files).
    func isGradleEntry(_ path: String) -> Bool {
        let c = components(path, under: paths.gradleBuildCache)
        return c.count == 1 && c[0].count == 32 && c[0].allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// <DerivedData>/<Project>-<28 lowercase letters> (Xcode's own naming; never ModuleCache and friends).
    func isDerivedDataFolder(_ path: String) -> Bool {
        let c = components(path, under: paths.derivedData)
        guard c.count == 1, let dash = c[0].lastIndex(of: "-"), dash > c[0].startIndex else { return false }
        let hash = c[0][c[0].index(after: dash)...]
        return hash.count == 28 && hash.allSatisfy { $0.isLetter && $0.isLowercase && $0.isASCII }
    }

    /// <Caches>/<bundle id>.ShipIt
    func isUpdaterDownload(_ path: String) -> Bool {
        let c = components(path, under: paths.caches)
        guard c.count == 1 else { return false }
        let name = c[0].lowercased()
        return !name.hasPrefix("com.google.chrome") && !name.hasPrefix("org.chromium")
            && c[0].hasSuffix(".ShipIt") && name.count > ".shipit".count
    }

    func derivedDataProject(_ path: String) -> String? {
        let c = components(path, under: paths.derivedData)
        guard c.count >= 2, BuildCleanup.xcodeFolders.contains(c.dropFirst().joined(separator: "/")) else { return nil }
        let project = paths.derivedData + "/" + c[0]
        return isDerivedDataFolder(project) ? project : nil
    }

    func matchesShape(_ kind: LeftoverKind, _ path: String) -> Bool {
        switch kind {
        case .testAttachments: return isTestAttachment(path)
        case .simulatorTemp: return isSimulatorTemp(path)
        case .gradleCache: return isGradleEntry(path)
        case .androidBuild: return BuildCleanup.worktreeRoot(path) != nil
        case .derivedData: return derivedDataProject(path) != nil
        case .temporaryBuild: return TemporaryBuilds(paths: paths, now: now).location(path) != nil
        case .updaterDownloads: return isUpdaterDownload(path)
        case .finishedWorktrees: return Worktrees.isLinkedWorktree(path)
        }
    }

    /// When it was last used, by the most reliable signal each kind has. nil = can't tell (then it's never removed).
    func lastUsed(_ kind: LeftoverKind, _ path: String) -> Date? {
        switch kind {
        case .testAttachments, .simulatorTemp:
            return mtime(path)
        case .gradleCache:
            var st = stat()
            guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else { return nil }
            return max(BuildCleanup.date(st.st_mtimespec), BuildCleanup.date(st.st_atimespec))
        case .androidBuild, .derivedData, .temporaryBuild:
            return buildInfo(kind, path)?.lastUsed
        case .updaterDownloads:
            return newest(path)
        case .finishedWorktrees:
            return Worktrees.lastTouched(path)
        }
    }

    // MARK: - Scans

    func testAttachments() -> [Leftover] {
        var out: [Leftover] = []
        for udid in list(paths.simDevices) where isUUID(udid) {
            let daemons = paths.simDevices + "/" + udid + "/data/Containers/Data/InternalDaemon"
            for c in list(daemons) where Self.containerID(daemons + "/" + c) == "com.apple.testmanagerd" {
                let dir = daemons + "/" + c + "/tmp/Attachments"
                for e in list(dir) {
                    if let l = make(.testAttachments, dir + "/" + e) { out.append(l) }
                }
            }
        }
        return out
    }

    func simulatorTemp() -> [Leftover] {
        var out: [Leftover] = []
        for udid in list(paths.simDevices) where isUUID(udid) {
            let dir = paths.simDevices + "/" + udid + "/data/tmp"
            for e in list(dir) where e.hasPrefix("CoordinatedZipFile") {
                if let l = make(.simulatorTemp, dir + "/" + e) { out.append(l) }
            }
        }
        return out
    }

    func gradleCache() -> [Leftover] {
        list(paths.gradleBuildCache).compactMap { make(.gradleCache, paths.gradleBuildCache + "/" + $0) }
    }

    func derivedData() -> [Leftover] {
        list(paths.derivedData).flatMap { name in
            BuildCleanup.xcodeFolders.compactMap { sub in
                make(.derivedData, paths.derivedData + "/" + name + "/" + sub)
            }
        }
    }

    func androidBuilds(repos: [String], context: Worktrees.Context) -> [Leftover] {
        var out: [Leftover] = []
        for repo in repos {
            for entry in Worktrees.list(repo: repo) {
                guard !Worktrees.managedByApps.contains(where: { entry.path.contains($0.marker) }) else { continue }
                let project = entry.path + "/android-native"
                guard BuildCleanup.unredirected(project),
                      BuildCleanup.eligible(entry, repo: repo, paths: paths, context: context) else { continue }
                for name in list(project) where !name.hasPrefix(".") {
                    let module = project + "/" + name
                    guard ["/build.gradle.kts", "/build.gradle"].contains(where: { fm.fileExists(atPath: module + $0) }) else { continue }
                    let build = module + "/build/"
                    let folders = BuildCleanup.androidFolders + BuildCleanup.androidStages.map { "intermediates/" + $0 }
                    for folder in folders {
                        if var item = make(.androidBuild, build + folder), BuildCleanup.ignored(item.path, in: entry.path) {
                            item.repo = repo
                            out.append(item)
                        }
                    }
                }
            }
        }
        return out
    }

    private func buildInfo(_ kind: LeftoverKind, _ path: String) -> (lastUsed: Date, bytes: UInt64)? {
        if kind == .temporaryBuild { return TemporaryBuilds(paths: paths, now: now).info(path) }
        let cutoff = now.addingTimeInterval(-kind.minIdle)
        if kind == .derivedData {
            guard let project = derivedDataProject(path) else { return nil }
            let plist = project + "/info.plist"
            guard BuildCleanup.unredirected(plist),
                  let m = mtime(plist), let info = NSDictionary(contentsOfFile: plist),
                  let accessed = info["LastAccessedDate"] as? Date, max(m, accessed) <= cutoff,
                  let tree = BuildCleanup.oldTree(path, since: cutoff) else { return nil }
            return (max(m, accessed, tree.lastUsed), tree.bytes)
        }
        return BuildCleanup.oldTree(path, since: cutoff)
    }

    func updaterDownloads() -> [Leftover] {
        list(paths.caches).compactMap { name -> Leftover? in
            guard let l = make(.updaterDownloads, paths.caches + "/" + name), l.bytes >= 50 * 1_048_576 else { return nil }
            return l
        }
    }

    /// A leftover, if the path has the kind's exact shape, isn't a link, is yours, and has gone unused long enough.
    private func make(_ kind: LeftoverKind, _ path: String) -> Leftover? {
        guard matchesShape(kind, path) else { return nil }
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK, st.st_uid == getuid() else { return nil }
        do {
            var home = stat()
            guard BuildCleanup.unredirected(path), stat(paths.home, &home) == 0, home.st_dev == st.st_dev else { return nil }
        }
        if kind == .androidBuild || kind == .derivedData || kind == .temporaryBuild {
            guard let info = buildInfo(kind, path), info.bytes > 0 else { return nil }
            return Leftover(kind: kind, path: path, bytes: info.bytes, lastUsed: info.lastUsed)
        }
        guard let used = lastUsed(kind, path), now.timeIntervalSince(used) >= kind.minIdle else { return nil }
        return Leftover(kind: kind, path: path, bytes: DiskSize.of(path), lastUsed: used)
    }

    // MARK: - Helpers

    private func list(_ dir: String) -> [String] { (try? fm.contentsOfDirectory(atPath: dir)) ?? [] }

    func mtime(_ path: String) -> Date? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
    }

    /// The newest of the folder and what's directly inside it.
    private func newest(_ path: String) -> Date? {
        guard var best = mtime(path) else { return nil }
        for e in list(path) { if let m = mtime(path + "/" + e), m > best { best = m } }
        return best
    }

    /// Path components below `root`, or [] if it isn't strictly inside it (or isn't a plain path).
    func components(_ path: String, under root: String) -> [String] {
        guard Self.isPlain(path), path.hasPrefix(root + "/") else { return [] }
        return path.dropFirst(root.count + 1).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    }

    /// Absolute, no "..", ".", empty parts or trailing slash.
    static func isPlain(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.hasSuffix("/") else { return false }
        return !path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    private func isUUID(_ s: String) -> Bool { UUID(uuidString: s) != nil }

    /// The app or daemon a simulator data container belongs to.
    static func containerID(_ container: String) -> String? {
        let plist = container + "/.com.apple.mobile_container_manager.metadata.plist"
        return NSDictionary(contentsOfFile: plist)?["MCMMetadataIdentifier"] as? String
    }
}
