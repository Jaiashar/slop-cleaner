import Foundation

/// Runs Gradle's cache maintenance in an empty project. Gradle uses its own cache locks and usage journal.
enum GradleCacheMaintenance {
    static let jobID = "disk-auto-gradle-maintenance"
    static let interval: TimeInterval = 6 * 3600
    static let createdResourceIdleDays = 3

    struct Run: Codable {
        let at: Date
        let recovery: DiskRecovery?
    }

    enum Outcome {
        case completed(Run)
        case deferred(String)
    }

    static func isDue(enabled: Bool, space: DiskSpace, lastRun: Date?, now: Date) -> Bool {
        enabled && space.total > 0 && space.free < AutoClean.buildCleanupBelow
            && (lastRun.map { now.timeIntervalSince($0) >= interval } ?? true)
    }

    static func allDaemonsIdle(_ output: String, livePIDs: Set<Int32>) -> Bool {
        var idle: Set<Int32> = []
        var recognized = false
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            if String(line).trimmed == "No Gradle daemons are running." || fields.starts(with: ["PID", "STATUS"]) {
                recognized = true
            }
            guard fields.count >= 2, let pid = Int32(fields[0]) else { continue }
            if fields[1] == "IDLE" { idle.insert(pid) }
            else if fields[1] != "STOPPED" { return false }
        }
        // `--status` only reports its own Gradle version. An unmatched live daemon might be building.
        return recognized && livePIDs.isSubset(of: idle)
    }

    static func run(paths: DiskPaths = DiskPaths(), enabled: () -> Bool) -> Outcome {
        let fm = FileManager.default
        let home = paths.home + "/.gradle"
        guard isDue(enabled: enabled(), space: DiskSpace.quick(), lastRun: nil, now: Date()) else {
            return .deferred("Gradle maintenance paused because storage or settings changed.")
        }
        guard let installation = installedGradle(home: home), let java = javaHome() else {
            return .deferred("Gradle maintenance needs a cached Gradle installation and a compatible JDK.")
        }
        guard !hasInitScripts(home), !hasInitScripts(installation.directory) else {
            return .deferred("Gradle maintenance paused because this installation has custom startup scripts.")
        }
        guard let activity = BuildCleanup.activity(paths: paths, now: Date()),
              !activity.busy(.gradleCache), !activity.busy(.temporaryBuild), !activity.inUse(installation.transforms) else {
            return .deferred("Gradle maintenance is waiting for builds and tests to finish.")
        }

        let temp = fm.temporaryDirectory.appendingPathComponent("slop-gradle-\(UUID().uuidString)")
        do { try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { return .deferred("Could not prepare the Gradle maintenance directory.") }
        defer { try? fm.removeItem(at: temp) }

        let script = temp.appendingPathComponent("cache-cleanup.init.gradle")
        do {
            try "rootProject.name = 'slop-cache-maintenance'\n".write(to: temp.appendingPathComponent("settings.gradle"),
                                                                    atomically: true, encoding: .utf8)
            try """
            import org.gradle.api.cache.Cleanup
            beforeSettings { settings ->
                settings.caches {
                    cleanup = Cleanup.ALWAYS
                    createdResources.removeUnusedEntriesAfterDays = \(createdResourceIdleDays)
                }
            }
            """.write(to: script, atomically: true, encoding: .utf8)
        } catch { return .deferred("Could not prepare the Gradle maintenance script.") }

        let environment = ["HOME": paths.home, "JAVA_HOME": java, "GRADLE_USER_HOME": home,
                           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        let common = ["--offline", "--console=plain"]
        let executable = installation.directory + "/bin/gradle"
        guard let status = Shell.run(executable, common + ["--status"], timeout: 12, cwd: temp.path, environment: environment),
              status.status == 0, allDaemonsIdle(status.output, livePIDs: activity.gradleDaemons) else {
            return .deferred("Gradle maintenance is waiting for an idle Gradle daemon.")
        }
        let started = Date()
        let before = DiskSpace.quick()
        guard isDue(enabled: enabled(), space: before, lastRun: nil, now: started) else {
            return .deferred("Gradle maintenance paused because storage or settings changed.")
        }
        // A build that starts after the check still uses the same Gradle cache locks.
        let arguments = common + ["--no-daemon", "--no-watch-fs", "--max-workers=1", "--quiet", "-I", script.path, "help"]
        guard Shell.run(executable, arguments, timeout: 60, cwd: temp.path, environment: environment)?.status == 0 else {
            return .deferred("Gradle maintenance could not complete. It will retry on a later check.")
        }
        let finished = Date()
        let recovery = DiskRecovery(startedAt: started, finishedAt: finished, filesRemoved: nil,
                                    before: before, after: DiskSpace.quick())
        return .completed(Run(at: finished, recovery: recovery))
    }

    private static func installedGradle(home: String) -> (directory: String, transforms: String)? {
        let fm = FileManager.default
        let dists = home + "/wrapper/dists"
        guard BuildCleanup.unredirected(dists) else { return nil }
        let versions = (try? fm.contentsOfDirectory(atPath: dists)) ?? []
        for name in versions.sorted(by: { $0.compare($1, options: .numeric) == .orderedDescending }) {
            let parts = name.split(separator: "-")
            guard parts.count == 3, parts[0] == "gradle", ["bin", "all"].contains(parts[2]),
                  parts[1].split(separator: ".").allSatisfy({ Int($0) != nil }),
                  let major = parts[1].split(separator: ".").first.flatMap({ Int($0) }), major >= 8 else { continue }
            let version = parts[1]
            let transforms = home + "/caches/\(version)/transforms"
            guard fm.fileExists(atPath: transforms), BuildCleanup.unredirected(transforms) else { continue }
            let distribution = dists + "/" + name
            for bucket in (try? fm.contentsOfDirectory(atPath: distribution)) ?? [] {
                let root = distribution + "/" + bucket
                let directory = root + "/gradle-\(version)"
                let gradle = directory + "/bin/gradle"
                guard fm.fileExists(atPath: root + "/" + name + ".zip.ok"), BuildCleanup.unredirected(gradle),
                      fm.isExecutableFile(atPath: gradle) else { continue }
                return (directory, transforms)
            }
        }
        return nil
    }

    private static func javaHome() -> String? {
        let jdk = Shell.run("/usr/libexec/java_home", ["-F", "-v", "17"], timeout: 5)
        let registered = jdk.flatMap { $0.status == 0 ? $0.output.trimmed : nil }
        let brew = "/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"
        return [registered, "/opt/homebrew" + brew, "/usr/local" + brew,
                ProcessInfo.processInfo.environment["JAVA_HOME"]].compactMap { $0 }.first {
            DiskScanner.isPlain($0) && FileManager.default.isExecutableFile(atPath: $0 + "/bin/java")
        }
    }

    private static func hasInitScripts(_ home: String) -> Bool {
        let fm = FileManager.default
        if ["init.gradle", "init.gradle.kts"].contains(where: { fm.fileExists(atPath: home + "/" + $0) }) { return true }
        let files = (try? fm.contentsOfDirectory(atPath: home + "/init.d")) ?? []
        return files.contains { $0.hasSuffix(".gradle") || $0.hasSuffix(".gradle.kts") }
    }
}
