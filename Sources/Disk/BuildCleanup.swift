import Foundation

/// Only generated files under tool-owned build directories are candidates.
enum BuildCleanup {
    static let xcodeFolders = ["Build/Intermediates.noindex", "ModuleCache.noindex", "SDKExplicitPrecompiledModules"]
    static let androidFolders = ["generated", "kotlin", "kspCaches", "tmp/kotlin-classes/debug"]
    static let androidStages = [
        "cxx", "dex", "dex_archive", "javac", "merged_java_res", "merged_res", "packaged_res",
        "project_dex_archive", "runtime_library_classes_dir", "runtime_library_classes_jar",
        "sub_project_dex_archive", "transforms",
    ]

    struct Activity {
        var worktrees = Worktrees.Context()
        var openFolders: Set<String> = []
        var qaInUse = false
        var gradleDaemons: Set<Int32> = []
        var xcodeBuildRunning = false

        func inUse(_ path: String) -> Bool {
            let alias = path.hasPrefix("/private/tmp/") ? String(path.dropFirst("/private".count)) : path
            return openFolders.contains(path)
                || (worktrees.cwds + worktrees.sessionFolders).contains { $0 == path || $0.hasPrefix(path + "/") }
                || worktrees.commandLines.contains { $0.contains(alias) || $0.contains(path) }
        }

        func busy(_ kind: LeftoverKind) -> Bool {
            if qaInUse { return true }
            if kind == .temporaryBuild {
                return xcodeBuildRunning || worktrees.commandLines.contains {
                    $0.contains("/xcodebuild") || $0.contains("/swift-frontend")
                }
            }
            if kind == .derivedData {
                return worktrees.commandLines.contains {
                    $0.contains("/Xcode.app/Contents/MacOS/Xcode") || $0.contains("/xcodebuild")
                        || $0.contains("/swift-frontend") || $0.contains("/XCBBuildService")
                }
            }
            return worktrees.commandLines.contains {
                $0.contains("GradleWrapperMain") || $0.contains("GradleMain")
                    || $0.contains("/gradlew") || $0.contains("/Android Studio.app/Contents/MacOS/")
            }
        }

        func permits(_ item: Leftover, paths: DiskPaths) -> Bool {
            guard !busy(item.kind), !inUse(item.path) else { return false }
            switch item.kind {
            case .androidBuild:
                return BuildCleanup.worktreeRoot(item.path).map { !inUse($0) } ?? false
            case .derivedData:
                return DiskScanner(paths: paths).derivedDataProject(item.path).map { !inUse($0) } ?? false
            case .temporaryBuild:
                return TemporaryBuilds(paths: paths, now: worktrees.now).location(item.path).map { !inUse($0.scratch) } ?? false
            default: return true
            }
        }
    }

    static func activity(paths: DiskPaths, now: Date, ignoreGitWatchDirectories: Bool = false) -> Activity? {
        let processes = ProcessSampler().sample(now: now).filter { $0.uid == getuid() }
        let gitWatchers = ignoreGitWatchDirectories ? Set(processes.filter {
            $0.name == "git" && $0.args.suffix(2).elementsEqual(["fsmonitor--daemon", "run"])
        }.map(\.pid)) : []
        // lsof observes open build files even when the process was launched outside the checkout.
        guard let files = Shell.run("/usr/sbin/lsof", ["-nP", "-a", "-u", String(getuid()), "-F0pftn"], timeout: 10),
              files.status == 0 else { return nil }
        var state = Activity(worktrees: Worktrees.liveContext(paths: paths, now: now, processes: processes))
        state.gradleDaemons = Set(processes.filter {
            $0.args.contains("org.gradle.launcher.daemon.bootstrap.GradleDaemon")
        }.map(\.pid))
        state.xcodeBuildRunning = processes.contains { $0.name == "xcodebuild" || $0.name == "swift-frontend" }
        let roots = [paths.home, paths.claudeScratch]
        var watching = false
        var fileType: Substring = ""
        for raw in files.output.split(separator: "\0") {
            let field = raw.drop(while: { $0 == "\n" })
            if field.first == "p" { watching = Int32(field.dropFirst()).map { gitWatchers.contains($0) } ?? false }
            if field.first == "f" { fileType = "" }
            if field.first == "t" { fileType = field.dropFirst() }
            // A Git FSMonitor directory watch is passive. Its regular files still count as open.
            guard field.hasPrefix("n/"), !(watching && fileType == "DIR") else { continue }
            var path = String(field.dropFirst())
            if path.hasPrefix("/tmp/") { path = "/private" + path }
            guard let root = roots.first(where: { path.hasPrefix($0 + "/") }) else { continue }
            while path.hasPrefix(root + "/"), state.openFolders.insert(path).inserted {
                path = (path as NSString).deletingLastPathComponent
            }
        }
        let locks = QALocks()
        let keys = (try? FileManager.default.contentsOfDirectory(atPath: locks.root)) ?? []
        state.qaInUse = locks.lock(for: keys.filter { key in
            let folder = locks.root + "/" + key
            return (try? FileManager.default.attributesOfItem(atPath: folder)[.modificationDate] as? Date)
                .map { now.timeIntervalSince($0) <= locks.staleAfter } ?? false
        }, now: now) != nil
        return state
    }

    static func worktreeRoot(_ path: String) -> String? {
        let chunks = path.components(separatedBy: "/android-native/")
        guard chunks.count == 2 else { return nil }
        let parts = chunks[1].split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[1] == "build" else { return nil }
        let isGenerated = androidFolders.contains(parts.dropFirst(2).joined(separator: "/"))
        let isIntermediate = parts.count == 4 && parts[2] == "intermediates" && androidStages.contains(parts[3])
        return isGenerated || isIntermediate ? chunks[0] : nil
    }

    static func eligible(_ entry: Worktrees.Entry, repo: String, paths: DiskPaths, context: Worktrees.Context) -> Bool {
        let path = entry.path
        guard path != repo, DiskScanner.isPlain(path), path.hasPrefix(paths.home + "/"),
              !entry.locked, !entry.bare, !entry.prunable, Worktrees.isLinkedWorktree(path),
              !path.contains("/.codex-worktrees/"), !Worktrees.managedByApps.contains(where: { path.contains($0.marker) }),
              let touched = Worktrees.lastTouched(path), context.now.timeIntervalSince(touched) >= LeftoverKind.androidBuild.minIdle
        else { return false }
        let name = (path as NSString).lastPathComponent.lowercased()
        return !context.lockWords.contains { name.contains($0) || (entry.branch ?? "").lowercased().contains($0) }
            && !Activity(worktrees: context).inUse(path)
    }

    static func ignored(_ path: String, in root: String) -> Bool {
        guard worktreeRoot(path) == root else { return false }
        let relative = String(path.dropFirst(root.count + 1))
        let module = root + "/android-native/" + relative.split(separator: "/")[1]
        guard ["/build.gradle.kts", "/build.gradle"].contains(where: {
            let file = module + $0
            return unredirected(file) && FileManager.default.fileExists(atPath: file)
        }) else { return false }
        guard Shell.run(Worktrees.git, ["-C", root, "check-ignore", "-q", "--", relative + "/"], timeout: 10)?.status == 0,
              let files = Shell.run(Worktrees.git, ["-C", root, "ls-files", "--cached", "--others", "--exclude-standard",
                                                  "-z", "--", relative + "/"], timeout: 10) else { return false }
        return files.status == 0 && files.output.isEmpty
    }

    static func unredirected(_ path: String) -> Bool {
        guard DiskScanner.isPlain(path), let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        return String(cString: resolved) == path
    }

    /// Include descendants in the age check, and refuse archives, signing material, links and other mounts.
    static func oldTree(_ path: String, since cutoff: Date, simulatorApp: Bool = false,
                        checkFileAccess: Bool = false) -> (lastUsed: Date, bytes: UInt64)? {
        guard unredirected(path) else { return nil }
        var root = stat()
        guard lstat(path, &root) == 0, root.st_mode & S_IFMT == S_IFDIR else { return nil }
        var lastUsed = Date.distantPast
        var bytes: UInt64 = 0
        func inspect(_ st: stat, name: String, allowRootApp: Bool = false) -> Bool {
            let type = st.st_mode & S_IFMT
            let modified = date(st.st_mtimespec)
            let used = checkFileAccess && type == S_IFREG ? max(modified, date(st.st_atimespec)) : modified
            guard st.st_uid == getuid(), st.st_dev == root.st_dev, used <= cutoff,
                  type == S_IFDIR || (type == S_IFREG && st.st_nlink == 1),
                  allowRootApp || !protected(name) else { return false }
            lastUsed = max(lastUsed, used)
            if type == S_IFREG { bytes += UInt64(st.st_blocks) * 512 }
            return true
        }
        guard inspect(root, name: (path as NSString).lastPathComponent, allowRootApp: simulatorApp) else { return nil }
        var complete = true
        guard let entries = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [],
                options: [], errorHandler: { _, _ in complete = false; return false }) else { return nil }
        for case let url as URL in entries {
            var st = stat()
            guard lstat(url.path, &st) == 0, inspect(st, name: url.lastPathComponent) else { return nil }
        }
        return complete ? (lastUsed, bytes) : nil
    }

    private static let protectedExtensions: Set<String> = [
        "aab", "apk", "ipa", "app", "xcarchive", "dsym", "xcresult", "jks", "keystore", "p12", "pem",
        "key", "mobileprovision", "provisionprofile", "db", "sqlite", "sqlite3", "mov", "mp4", "zip", "tar", "xip",
    ]

    private static func protected(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasPrefix(".env") || lower == ".git" || lower == "mapping.txt"
            || lower.contains("release") || lower.contains("archiveintermediates") || lower.contains("signing")
            || protectedExtensions.contains((lower as NSString).pathExtension)
    }

    static func date(_ t: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(t.tv_sec) + TimeInterval(t.tv_nsec) / 1_000_000_000)
    }

    /// Gradle's Java FileChannel uses POSIX record locks. Do not create or replace its lock file.
    static func lockGradleCache(_ directory: String) -> Int32? {
        let path = directory + "/build-cache-1.lock"
        guard unredirected(path) else { return nil }
        let fd = open(path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var st = stat()
        var lock = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              fcntl(fd, F_SETLK, &lock) == 0 else { close(fd); return nil }
        return fd
    }
}
