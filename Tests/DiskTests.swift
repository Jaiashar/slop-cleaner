import XCTest
@testable import SlopCleaner

/// Leftover files: each kind only matches its exact place and shape, only after its minimum time unused,
/// and the cleaner checks all of it again right before deleting. Runs in a fake home folder.
final class DiskTests: XCTestCase {
    var home: String!
    var paths: DiskPaths { DiskPaths(home: home) }
    let fm = FileManager.default
    let old = Date().addingTimeInterval(-10 * 86400)

    override func setUpWithError() throws {
        home = NSTemporaryDirectory() + "slop-disk-\(UUID().uuidString)"
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        home = (home as NSString).resolvingSymlinksInPath
    }

    override func tearDownWithError() throws { try? fm.removeItem(atPath: home) }

    @discardableResult
    func file(_ path: String, bytes: Int = 4096, modified: Date? = nil) -> String {
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: path, contents: Data(repeating: 7, count: bytes))
        if let modified { try? fm.setAttributes([.modificationDate: modified], ofItemAtPath: path) }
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
            dir(d, modified: old)
            NSDictionary(dictionary: ["LastAccessedDate": last, "WorkspacePath": "/x/\((d as NSString).lastPathComponent).xcworkspace"])
                .write(toFile: d + "/info.plist", atomically: true)
            try? fm.setAttributes([.modificationDate: last], ofItemAtPath: d + "/info.plist")
        }
        XCTAssertEqual(DiskScanner(paths: paths).derivedData().map(\.path), [stale], "Xcode's own LastAccessedDate decides")
    }

    func testUpdaterDownloadsNeedToBeBigAndOld() {
        let big = paths.caches + "/com.example.big.ShipIt"
        file(big + "/update.zip", bytes: 60 * 1_048_576, modified: old); dir(big, modified: old)
        let small = paths.caches + "/com.example.small.ShipIt"
        file(small + "/update.zip", bytes: 1024, modified: old); dir(small, modified: old)
        let recent = paths.caches + "/com.example.recent.ShipIt"
        file(recent + "/update.zip", bytes: 60 * 1_048_576)
        XCTAssertEqual(DiskScanner(paths: paths).updaterDownloads().map(\.path), [big])
    }

    // MARK: - The cleaner's own checks

    func testCleanerRefusesWhatChangedSinceTheScan() {
        let entry = file(paths.gradleBuildCache + "/001f2878cea2494c7a9b8c9ccf0f958d", modified: old)
        let l = DiskScanner(paths: paths).gradleCache()[0]
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: entry)      // a build used it again
        let out = DiskCleaner.remove([l], paths: paths)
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
        let found = DiskScanner(paths: paths).scan()
        XCTAssertEqual(Set(found.map(\.path)), [tmp, entry])
        let out = DiskCleaner.remove(found, paths: paths)
        XCTAssertEqual(out.removed.count, 2)
        XCTAssertFalse(fm.fileExists(atPath: tmp))
        XCTAssertFalse(fm.fileExists(atPath: entry))
        XCTAssertTrue(fm.fileExists(atPath: paths.simDevices + "/\(udid)/data/tmp"), "only the leftover, never its folder")
    }

    // MARK: - Cards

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

        r.items = []
        s = AppState.diskSuggestions(r, space: low)
        XCTAssertEqual(s.map(\.id), ["disk-low"])
        XCTAssertEqual(s[0].action, .none)

        XCTAssertTrue(AppState.diskSuggestions(r, space: plenty).isEmpty)

        r.snapshots = 9; r.backupDriveMissing = true; r.space.purgeable = 77 * gb
        XCTAssertEqual(AppState.diskSuggestions(r, space: plenty).map(\.id), ["tm-snapshots"])
        r.backupDriveMissing = false
        XCTAssertTrue(AppState.diskSuggestions(r, space: plenty).isEmpty, "drive connected: Time Machine handles it")
    }

    func testDiskNeverJoinsASweep() {
        let s = Suggestion(id: "disk-leftovers", thingID: nil, severity: .urgent, symbol: "", title: "", detail: "",
                           evidence: [], action: .cleanDisk(kinds: ["gradleCache"]), actionTitle: "", notify: false, ignoreLabel: "")
        let t = Suggestion(id: "tm-snapshots", thingID: nil, severity: .info, symbol: "", title: "", detail: "",
                           evidence: [], action: .deleteSnapshots, actionTitle: "", notify: false, ignoreLabel: "")
        XCTAssertTrue(AppState.sweepTargets([s, t]).isEmpty)
    }
}
