import XCTest
@testable import SlopCleaner

/// Leftover files: each kind only matches its exact place and shape, only after its minimum time unused,
/// and the cleaner checks all of it again right before deleting. Runs in a fake home folder.
final class DiskTests: XCTestCase {
    var home: String!
    var paths: DiskPaths { DiskPaths(home: home, claudeScratch: home + "/claude-scratch/s") }
    let fm = FileManager.default
    let old = Date().addingTimeInterval(-10 * 86400)

    override func setUpWithError() throws {
        home = NSTemporaryDirectory() + "slop-disk-\(UUID().uuidString)"
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        let resolved = try XCTUnwrap(realpath(home, nil))
        home = String(cString: resolved)
        free(resolved)
    }

    override func tearDownWithError() throws { try? fm.removeItem(atPath: home) }

    @discardableResult
    func file(_ path: String, bytes: Int = 4096, modified: Date? = nil) -> String {
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: path, contents: Data(repeating: 7, count: bytes))
        if let modified {
            let date = timeval(tv_sec: Int(modified.timeIntervalSince1970), tv_usec: 0)
            var times = [date, date]
            _ = utimes(path, &times)
        }
        return path
    }

    func dir(_ path: String, modified: Date? = nil) {
        try? fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        if let modified { try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: path) }
    }

    func container(udid: String, id: String) -> String {
        let c = paths.simDevices + "/\(udid)/data/Containers/Data/InternalDaemon/\(UUID().uuidString)"
        dir(c)
        NSDictionary(dictionary: ["MCMMetadataIdentifier": id])
            .write(toFile: c + "/.com.apple.mobile_container_manager.metadata.plist", atomically: true)
        return c
    }

    // MARK: - Shapes

    func testTestAttachmentsOnlyInsideTestManagersContainer() {
        let udid = UUID().uuidString
        let tm = container(udid: udid, id: "com.apple.testmanagerd")
        let other = container(udid: udid, id: "com.apple.mobilesafari")
        let oldRun = tm + "/tmp/Attachments/" + UUID().uuidString
        file(oldRun + "/Screenshot.png"); dir(oldRun, modified: old)
        let newRun = tm + "/tmp/Attachments/" + UUID().uuidString
        file(newRun + "/Screenshot.png")
        let elsewhere = other + "/tmp/Attachments/" + UUID().uuidString
        file(elsewhere + "/x.png"); dir(elsewhere, modified: old)

        let found = DiskScanner(paths: paths).testAttachments()
        XCTAssertEqual(found.map(\.path), [oldRun], "only the old run, only in testmanagerd's container")
        XCTAssertGreaterThan(found[0].bytes, 0)
    }

    func testOtherKindsMatchTheirExactShape() {
        let s = DiskScanner(paths: paths)
        let udid = UUID().uuidString
        XCTAssertTrue(s.isSimulatorTemp(paths.simDevices + "/\(udid)/data/tmp/CoordinatedZipFileAb12Cd"))
        XCTAssertFalse(s.isSimulatorTemp(paths.simDevices + "/\(udid)/data/tmp/CoordinatedZipFile"))
        XCTAssertFalse(s.isSimulatorTemp(paths.simDevices + "/\(udid)/data/tmp/notes.txt"))
        XCTAssertFalse(s.isSimulatorTemp(paths.simDevices + "/not-a-udid/data/tmp/CoordinatedZipFileAb12Cd"))

        XCTAssertTrue(s.isGradleEntry(paths.gradleBuildCache + "/001f2878cea2494c7a9b8c9ccf0f958d"))
        XCTAssertFalse(s.isGradleEntry(paths.gradleBuildCache + "/build-cache-1.lock"))
        XCTAssertFalse(s.isGradleEntry(paths.gradleBuildCache + "/gc.properties"))
        XCTAssertFalse(s.isGradleEntry(paths.gradleBuildCache + "/sub/001f2878cea2494c7a9b8c9ccf0f958d"))

        XCTAssertTrue(s.isDerivedDataFolder(paths.derivedData + "/MyApp-hjwavggkrelxacguzhdvnczvnfbo"))
        XCTAssertFalse(s.isDerivedDataFolder(paths.derivedData + "/ModuleCache.noindex"))
        XCTAssertFalse(s.isDerivedDataFolder(paths.derivedData + "/SymbolCache.noindex"))
        XCTAssertFalse(s.isDerivedDataFolder(paths.derivedData + "/MyApp-short"))

        XCTAssertTrue(s.isUpdaterDownload(paths.caches + "/com.example.app.ShipIt"))
        XCTAssertFalse(s.isUpdaterDownload(paths.caches + "/com.example.app"))
        XCTAssertFalse(s.isUpdaterDownload(paths.caches + "/x/com.example.app.ShipIt"))
    }

    func testPathTricksNeverMatch() {
        let s = DiskScanner(paths: paths)
        XCTAssertFalse(s.isGradleEntry(paths.gradleBuildCache + "/../001f2878cea2494c7a9b8c9ccf0f958d"))
        XCTAssertFalse(s.isUpdaterDownload(paths.caches + "/./com.example.app.ShipIt"))
        XCTAssertFalse(s.isUpdaterDownload(paths.caches + "//com.example.app.ShipIt"))
        XCTAssertFalse(s.isUpdaterDownload(paths.caches + "/com.example.app.ShipIt/"))
        XCTAssertFalse(DiskScanner.isPlain("relative/path"))
    }

    func testGradleAndDerivedDataUseTheirOwnLastUse() {
        let oldEntry = file(paths.gradleBuildCache + "/001f2878cea2494c7a9b8c9ccf0f958d", modified: old)
        file(paths.gradleBuildCache + "/004435dfcc09400eb441cb8937f315f7")          // used today
        file(paths.gradleBuildCache + "/gc.properties", modified: old)
        XCTAssertEqual(DiskScanner(paths: paths).gradleCache().map(\.path), [oldEntry])

        let stale = paths.derivedData + "/Old-abcdefghijklmnopqrstuvwxyzab"
        let fresh = paths.derivedData + "/Fresh-bcdefghijklmnopqrstuvwxyzabc"
        for (d, last) in [(stale, old), (fresh, Date())] {
            let compiler = d + "/Build/Intermediates.noindex"
            file(compiler + "/Foo.o", modified: old)
            dir(compiler, modified: old)
            dir(d, modified: old)
            NSDictionary(dictionary: ["LastAccessedDate": last, "WorkspacePath": "/x/\((d as NSString).lastPathComponent).xcworkspace"])
                .write(toFile: d + "/info.plist", atomically: true)
            try? fm.setAttributes([.modificationDate: last], ofItemAtPath: d + "/info.plist")
        }
        let compiler = stale + "/Build/Intermediates.noindex"
        let product = file(stale + "/Build/Products/Release.ipa", modified: old)
        XCTAssertEqual(DiskScanner(paths: paths).derivedData().map(\.path), [compiler])
        let candidate = DiskScanner(paths: paths).derivedData()[0]
        let active = BuildCleanup.Activity(openFolders: [compiler])
        XCTAssertTrue(DiskCleaner.remove([candidate], paths: paths, buildActivity: active).removed.isEmpty)
        let archive = compiler + "/ArchiveIntermediates"
        dir(archive, modified: old)
        dir(compiler, modified: old)
        XCTAssertTrue(DiskCleaner.remove([candidate], paths: paths, buildActivity: .init()).removed.isEmpty)
        try? fm.removeItem(atPath: archive)
        dir(compiler, modified: old)
        XCTAssertEqual(DiskCleaner.remove([candidate], paths: paths, buildActivity: .init()).removed.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: product))
    }

    func testUpdaterDownloadsNeedToBeBigAndOld() {
        let big = paths.caches + "/com.example.big.ShipIt"
        file(big + "/update.zip", bytes: 60 * 1_048_576, modified: old); dir(big, modified: old)
        let small = paths.caches + "/com.example.small.ShipIt"
        file(small + "/update.zip", bytes: 1024, modified: old); dir(small, modified: old)
        let recent = paths.caches + "/com.example.recent.ShipIt"
        file(recent + "/update.zip", bytes: 60 * 1_048_576)
        let chrome = paths.caches + "/com.google.Chrome.ShipIt"
        file(chrome + "/update.zip", bytes: 60 * 1_048_576, modified: old); dir(chrome, modified: old)
        XCTAssertEqual(DiskScanner(paths: paths).updaterDownloads().map(\.path), [big])
    }

    // MARK: - The cleaner's own checks

    func testCleanerRefusesWhatChangedSinceTheScan() {
        let entry = file(paths.gradleBuildCache + "/001f2878cea2494c7a9b8c9ccf0f958d", modified: old)
        let l = DiskScanner(paths: paths).gradleCache()[0]
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: entry)      // a build used it again
        let out = DiskCleaner.remove([l], paths: paths, buildActivity: .init())
        XCTAssertTrue(out.removed.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: entry))
    }

    func testCleanerRefusesLinksOutsidersAndWrongShapes() {
        let outside = NSTemporaryDirectory() + "slop-outside-\(UUID().uuidString)"
        file(outside + "/precious.txt", modified: old)
        defer { try? fm.removeItem(atPath: outside) }
        // A link where a leftover would be, pointing at something precious.
        let link = paths.caches + "/com.evil.ShipIt"
        dir(paths.caches)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: outside)
        let fake = [
            Leftover(kind: .updaterDownloads, path: link, bytes: 1, lastUsed: old),
            Leftover(kind: .gradleCache, path: outside + "/precious.txt", bytes: 1, lastUsed: old),
            Leftover(kind: .gradleCache, path: paths.caches + "/../" + "Caches/com.evil.ShipIt", bytes: 1, lastUsed: old),
            Leftover(kind: .derivedData, path: home, bytes: 1, lastUsed: old),
        ]
        for l in fake { XCTAssertNotNil(DiskCleaner.refusal(l, paths: paths), l.path) }
        let out = DiskCleaner.remove(fake, paths: paths)
        XCTAssertTrue(out.removed.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: outside + "/precious.txt"))
    }

    func testCleanerRemovesRealLeftovers() {
        let udid = UUID().uuidString
        let tmp = paths.simDevices + "/\(udid)/data/tmp/CoordinatedZipFileX1y2Z3"
        file(tmp + "/payload", modified: old); dir(tmp, modified: old)
        let entry = file(paths.gradleBuildCache + "/001f2878cea2494c7a9b8c9ccf0f958d", modified: old)
        let lock = file(paths.gradleBuildCache + "/build-cache-1.lock")
        let found = DiskScanner(paths: paths).scan()
        XCTAssertEqual(Set(found.map(\.path)), [tmp, entry])
        let gradle = found.filter { $0.kind == .gradleCache }
        let active = BuildCleanup.Activity(worktrees: .init(commandLines: ["java org.gradle.wrapper.GradleWrapperMain"]))
        XCTAssertTrue(DiskCleaner.remove(gradle, paths: paths, buildActivity: active).removed.isEmpty)
        let out = DiskCleaner.remove(found, paths: paths, buildActivity: .init())
        XCTAssertEqual(out.removed.count, 2)
        XCTAssertFalse(fm.fileExists(atPath: tmp))
        XCTAssertFalse(fm.fileExists(atPath: entry))
        XCTAssertTrue(fm.fileExists(atPath: lock))
        XCTAssertTrue(fm.fileExists(atPath: paths.simDevices + "/\(udid)/data/tmp"), "only the leftover, never its folder")
    }

    func testAndroidOnlyRemovesIgnoredCompilerOutputInAnIdleLinkedWorktree() throws {
        let repo = home + "/repo"
        let checkout = home + "/checkout"
        let module = "android-native/app"
        XCTAssertEqual(Shell.run(Worktrees.git, ["init", "-q", repo])?.status, 0)
        dir(repo + "/" + module)
        try Data((module + "/build/\n").utf8).write(to: URL(fileURLWithPath: repo + "/.gitignore"))
        file(repo + "/" + module + "/build.gradle.kts")
        file(repo + "/" + module + "/important.kt")
        for args in [
            ["-C", repo, "add", "."],
            ["-C", repo, "-c", "user.name=Test", "-c", "user.email=test@example.org",
             "-c", "commit.gpgsign=false", "commit", "-qm", "Fixture"],
            ["-C", repo, "worktree", "add", "-q", "--detach", checkout],
        ] {
            XCTAssertEqual(Shell.run(Worktrees.git, args)?.status, 0)
        }
        let build = checkout + "/" + module + "/build"
        let generated = build + "/generated"
        file(generated + "/Model.class", modified: old)
        dir(generated, modified: old)
        let apk = file(build + "/outputs/apk/debug/app-debug.apk", modified: old)
        let release = build + "/intermediates/merged_res/release"
        file(release + "/values.xml", modified: old)
        dir(release, modified: old)
        dir(build + "/intermediates/merged_res", modified: old)
        let now = Date().addingTimeInterval(8 * 86400)
        let ctx = Worktrees.Context(now: now)
        let scanner = DiskScanner(paths: paths, now: now)
        let found = scanner.androidBuilds(repos: [repo], context: ctx)
        XCTAssertEqual(found.map(\.path), [generated])
        let active = BuildCleanup.Activity(worktrees: .init(now: now, cwds: [checkout + "/" + module]))
        XCTAssertTrue(DiskCleaner.remove(found, paths: paths, now: now, buildActivity: active).removed.isEmpty)
        XCTAssertEqual(DiskCleaner.remove(found, paths: paths, now: now, buildActivity: .init(worktrees: ctx)).removed.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: release))
        XCTAssertTrue(fm.fileExists(atPath: apk))
        XCTAssertTrue(fm.fileExists(atPath: checkout + "/" + module + "/important.kt"))
    }

    func testTemporaryBuildCleanupPreservesActiveSessionsAndUnverifiedFiles() throws {
        let scratch = paths.claudeScratch + "/917505301799/scratchpad"
        let build = scratch + "/xcode-output"
        let marker = build + "/obj/XCBuildData"
        let objects = build + "/obj/Pods.build/Debug-iphonesimulator"
        dir(marker, modified: old)
        file(objects + "/Thing.o", modified: old)
        dir(objects, modified: old)
        let products = build + "/Debug-iphonesimulator"
        let library = file(products + "/libRebuildable.a", modified: old)
        try Data("!<arch>\nfixture".utf8).write(to: URL(fileURLWithPath: library))
        let seconds = timeval(tv_sec: Int(old.timeIntervalSince1970), tv_usec: 0)
        var times = [seconds, seconds]
        XCTAssertEqual(utimes(library, &times), 0)
        let impostor = file(products + "/libNotes.a", modified: old)
        let recent = file(products + "/libRecentlyRead.a")
        var accessed = [timeval(tv_sec: Int(Date().timeIntervalSince1970), tv_usec: 0), seconds]
        XCTAssertEqual(utimes(recent, &accessed), 0)
        let release = file(build + "/Release-iphoneos/Important.ipa", modified: old)
        let source = file(scratch + "/original-file.swift", modified: old)
        try fm.createSymbolicLink(atPath: products + "/libLinked.a", withDestinationPath: source)
        dir(build, modified: old)
        dir(scratch, modified: old)

        let found = DiskScanner(paths: paths).scan(kinds: [.temporaryBuild])
        XCTAssertEqual(Set(found.map(\.path)), [objects, library, impostor])
        let active = BuildCleanup.Activity(openFolders: [scratch])
        XCTAssertTrue(DiskCleaner.remove(found, paths: paths, buildActivity: active).removed.isEmpty)
        let qa = BuildCleanup.Activity(qaInUse: true)
        XCTAssertTrue(DiskCleaner.remove(found, paths: paths, buildActivity: qa).removed.isEmpty)
        let outcome = DiskCleaner.remove(found, paths: paths, buildActivity: .init())
        XCTAssertEqual(Set(outcome.removed.map(\.path)), [objects, library])
        for item in [impostor, recent, release, source, products + "/libLinked.a"] {
            XCTAssertTrue(fm.fileExists(atPath: item))
        }
    }

    // MARK: - Cards

    func testDiskRecoveryReportsNetFreeSpaceInsteadOfFilesRemoved() throws {
        let before = DiskSpace(free: 17_000_000_000, total: 2_000_000_000_000)
        let after = DiskSpace(free: 15_000_000_000, total: before.total)
        let result = try XCTUnwrap(DiskRecovery(startedAt: old, finishedAt: Date(),
                                               filesRemoved: 96_000_000_000, before: before, after: after))
        XCTAssertEqual(result.filesRemoved, 96_000_000_000)
        XCTAssertEqual(result.result, "Physical free space fell by \(DiskSpace.formatted(2_000_000_000))")
        XCTAssertNil(DiskRecovery(startedAt: old, finishedAt: Date(), filesRemoved: 1,
                                  before: DiskSpace(), after: after))
        XCTAssertEqual(DiskRecovery.change(from: 50, to: 50), "Physical free space was unchanged")
    }

    func testTimeMachineSnapshotsDistinguishOldRestorePointsFromUnavailableStatus() throws {
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 19_800))
        let output = """
        Snapshots for disk /:
        com.apple.TimeMachine.2026-12-11-194728.local
        com.apple.os.update-456
        com.apple.TimeMachine.2026-12-11-204814.local
        """
        let dates = try XCTUnwrap(TimeMachineDiskStatus.snapshotDates(output, timeZone: zone))
        let midway = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-11T20:41:00+05:30"))
        XCTAssertEqual(dates.count, 2)
        XCTAssertTrue(TimeMachineDiskStatus(snapshotDates: dates).predates(midway))
        XCTAssertFalse(TimeMachineDiskStatus(snapshotDates: Array(dates.suffix(1))).predates(midway))
        XCTAssertNil(TimeMachineDiskStatus.snapshotDates("Failed to list snapshots", timeZone: zone))
        XCTAssertEqual(TimeMachineDiskStatus.snapshotDates("Snapshots for disk /:", timeZone: zone), [])
    }

    func testAutomaticPurgeUsesTheLatestDataVolumeReadingAndDoesNotSumIt() throws {
        func entry(time: String, path: String, before: String, after: String) throws -> String {
            let message = "Space-based purging deleted Time Machine local snapshot 'com.apple.TimeMachine.2026-12-11-194728.local' on disk '\(path) in 33.7 seconds' - current free space: 129.14 GB (\(after) bytes), target free space: 14.75 GB (14,745,699,123 bytes), initial free space: 11.64 GB (\(before) bytes)"
            let data = try JSONSerialization.data(withJSONObject: ["timestamp": time, "eventMessage": message])
            return String(decoding: data, as: UTF8.self)
        }
        let log = try [
            entry(time: "2026-12-11 20:53:57.245279+0530", path: "/System/Volumes/Data",
                  before: "11,638,964,224", after: "129,144,356,864"),
            entry(time: "2026-12-11 20:55:00.000000+0530", path: "/Volumes/Other",
                  before: "11,638,964,224", after: "14,745,699,123"),
            entry(time: "2026-12-11 20:53:23.000000+0530", path: "/System/Volumes/Data",
                  before: "11,638,964,224", after: "21,638,964,224"),
        ].joined(separator: "\n")
        let purge = try XCTUnwrap(TimeMachinePurge.mostRecent(in: log))
        XCTAssertEqual(purge.freeBefore, 11_638_964_224)
        XCTAssertEqual(purge.freeAfter - purge.freeBefore, 117_505_392_640)
    }

    func testCardsDependOnSizeAndFreeSpace() {
        let gb: UInt64 = 1_073_741_824
        var r = DiskReport()
        r.scannedAt = Date()
        r.items = [Leftover(kind: .testAttachments, path: "/a", bytes: 34 * gb, lastUsed: old),
                   Leftover(kind: .finishedWorktrees, path: "/b", bytes: 2 * gb, lastUsed: old)]
        let plenty = DiskSpace(free: 400 * gb, total: 2000 * gb)
        var s = AppState.diskSuggestions(r, space: plenty)
        XCTAssertEqual(s.map(\.id), ["disk-leftovers"])
        XCTAssertEqual(s[0].action, .cleanDisk(kinds: ["testAttachments", "finishedWorktrees"]))
        XCTAssertFalse(s[0].notify, "plenty of space: no notification")
        XCTAssertEqual(s[0].items, ["Test recordings inside simulators · 34 GB", "Finished git worktrees (1) · 2.0 GB"])

        let low = DiskSpace(free: 15 * gb, total: 2000 * gb)
        s = AppState.diskSuggestions(r, space: low)
        XCTAssertEqual(s[0].severity, .urgent)
        XCTAssertTrue(s[0].notify)
        XCTAssertEqual(s[0].evidence.first, "\(DiskSpace.formatted(low.free)) physically free")
        XCTAssertFalse(AppState.diskSuggestions(r, space: DiskSpace())[0].evidence.contains { $0.contains("physically free") })

        r.items = []
        s = AppState.diskSuggestions(r, space: low)
        XCTAssertEqual(s.map(\.id), ["disk-low"])
        XCTAssertEqual(s[0].action, .none)

        XCTAssertTrue(AppState.diskSuggestions(r, space: plenty).isEmpty)
        XCTAssertTrue(AppState.diskSuggestions(r, space: DiskSpace()).isEmpty)

        var tm = TimeMachineDiskStatus(snapshotDates: [old], reclaimable: 77 * gb, backupDriveMissing: true)
        let snapshotSuggestions = AppState.diskSuggestions(r, space: plenty, timeMachine: tm)
        XCTAssertEqual(snapshotSuggestions.map(\.id), ["tm-snapshots"])
        XCTAssertEqual(snapshotSuggestions.first?.action, .deleteSnapshots)
        XCTAssertTrue(snapshotSuggestions.first?.detail.contains("across this volume") == true)
        tm.backupDriveMissing = false
        XCTAssertTrue(AppState.diskSuggestions(r, space: plenty, timeMachine: tm).isEmpty)
    }

    func testDiskNeverJoinsASweep() {
        let s = Suggestion(id: "disk-leftovers", thingID: nil, severity: .urgent, symbol: "", title: "", detail: "",
                           evidence: [], action: .cleanDisk(kinds: ["gradleCache"]), actionTitle: "", notify: false, ignoreLabel: "")
        let t = Suggestion(id: "tm-snapshots", thingID: nil, severity: .info, symbol: "", title: "", detail: "",
                           evidence: [], action: .deleteSnapshots, actionTitle: "", notify: false, ignoreLabel: "")
        XCTAssertTrue(AppState.sweepTargets([s, t]).isEmpty)
    }
}

extension DiskTests {
    func testLinkedParentCannotRedirectSimulatorCleanup() throws {
        let device = paths.simDevices + "/" + UUID().uuidString + "/data"
        dir(device)
        let real = home + "/other"
        let name = "/CoordinatedZipFileX1y2Z3"
        let payload = file(real + name, modified: old)
        try fm.createSymbolicLink(atPath: device + "/tmp", withDestinationPath: real)
        let redirected = Leftover(kind: .simulatorTemp, path: device + "/tmp" + name, bytes: 1, lastUsed: old)
        XCTAssertTrue(DiskScanner(paths: paths).simulatorTemp().isEmpty)
        XCTAssertTrue(DiskCleaner.remove([redirected], paths: paths).removed.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: payload))
    }

    func testQueuedCleanupChecksForChangedSettingsBeforeEachItem() {
        let tmp = paths.simDevices + "/" + UUID().uuidString + "/data/tmp/"
        let files = ["a", "b"].map { file(tmp + "CoordinatedZipFile" + $0, modified: old) }
        let items = DiskScanner(paths: paths).simulatorTemp()
        XCTAssertEqual(items.count, 2)
        let result = DiskCleaner.remove(items, paths: paths, stillAllowed: { $0.path == files[0] })
        XCTAssertEqual(result.removed.map(\.path), [files[0]])
        XCTAssertTrue(fm.fileExists(atPath: files[1]))
    }

    func testWorktreeOnlyCardRoutesToReviewWithoutStartingCleanup() throws {
        let state = AppState()
        var report = DiskReport()
        report.items = [Leftover(kind: .finishedWorktrees, path: "/example", bytes: 8 << 30, lastUsed: old)]
        let suggestion = try XCTUnwrap(AppState.diskSuggestions(report, space: DiskSpace()).first)
        XCTAssertEqual(suggestion.actionTitle, "Review worktrees")
        state.perform(suggestion)
        XCTAssertEqual(state.tab, .automate)
        XCTAssertTrue(state.running.isEmpty)
    }
}
