import Foundation

/// Kinds of files that pile up on a developer's Mac and come back by themselves when they're needed.
/// Each kind is narrow on purpose: one exact place, one exact shape, and a minimum time unused.
/// Anything that doesn't match all three is left alone.
enum LeftoverKind: String, CaseIterable, Identifiable {
    case testAttachments, simulatorTemp, gradleCache, androidBuild, derivedData, temporaryBuild, updaterDownloads, finishedWorktrees

    var id: String { rawValue }

    var title: String {
        switch self {
        case .testAttachments: return "Test recordings inside simulators"
        case .simulatorTemp: return "Simulator clipboard temp files"
        case .gradleCache: return "Unused Gradle build cache"
        case .androidBuild: return "Old Android build intermediates"
        case .derivedData: return "Old Xcode build data"
        case .temporaryBuild: return "Temporary simulator build output"
        case .updaterDownloads: return "Leftover app-update downloads"
        case .finishedWorktrees: return "Finished git worktrees"
        }
    }

    /// What it is, and how it comes back.
    var detail: String {
        switch self {
        case .testAttachments:
            return "Screenshots and recordings that UI test runs (XCTest, Maestro) leave inside simulators, after 6 hours. Nothing reads them once the run is over."
        case .simulatorTemp:
            return "Temp files a simulator's clipboard sync leaves behind, after an hour."
        case .gradleCache:
            return "Build cache entries unused for a day. Gradle makes them again when needed."
        case .androidBuild:
            return "Ignored compiler output in idle Android worktrees after three days. APKs, app bundles and release artifacts are kept."
        case .derivedData:
            return "Compiler intermediates and caches for Xcode projects unused for three days. Build products and archives are kept."
        case .temporaryBuild:
            return "Idle Xcode compiler caches, static libraries and verified debug simulator builds in Claude scratch folders after two days."
        case .updaterDownloads:
            return "Update files apps downloaded into Caches (folders ending in .ShipIt), untouched for 2 days."
        case .finishedWorktrees:
            return "Worktrees whose work is merged or pushed, untouched for a day, with nothing in them that git or a rebuild can't bring back. Each removal is logged with its commit."
        }
    }

    var symbol: String {
        switch self {
        case .testAttachments: return "film.stack"
        case .simulatorTemp: return "doc.on.clipboard"
        case .gradleCache: return "shippingbox"
        case .androidBuild: return "hammer"
        case .derivedData: return "hammer"
        case .temporaryBuild: return "hammer"
        case .updaterDownloads: return "arrow.down.circle"
        case .finishedWorktrees: return "arrow.triangle.branch"
        }
    }

    /// Minimum time unused before it counts as a leftover. Checked again right before deleting.
    var minIdle: TimeInterval {
        switch self {
        case .testAttachments: return 6 * 3600
        case .simulatorTemp: return 3600
        case .gradleCache: return 86400
        case .androidBuild, .derivedData: return 3 * 86400
        case .temporaryBuild: return 2 * 86400
        case .updaterDownloads: return 2 * 86400
        case .finishedWorktrees: return 24 * 3600
        }
    }

    /// Worktrees take a full git check each; everything else is a quick look at a few folders.
    var isHeavy: Bool { self == .finishedWorktrees }

    var isBuildCache: Bool { Self.buildCaches.contains(self) }
    static let buildCaches: [LeftoverKind] = [.gradleCache, .androidBuild, .derivedData, .temporaryBuild]
    static let rebuildableKinds: [LeftoverKind] = buildCaches + [.testAttachments, .simulatorTemp, .updaterDownloads]
}

/// One file or folder that can go.
struct Leftover: Hashable, Identifiable {
    let kind: LeftoverKind
    let path: String
    let bytes: UInt64
    let lastUsed: Date
    var note: String = ""
    // Git worktrees and Android intermediates carry their registered repository.
    var repo: String? = nil
    var branch: String? = nil
    var head: String? = nil

    var id: String { kind.rawValue + ":" + path }
}

struct KeptWorktree: Hashable {
    let path: String
    let reason: String
}

/// Where each kind lives. Injectable so tests can build a fake home folder.
struct DiskPaths {
    var home: String = NSHomeDirectory()
    var claudeScratch: String = "/private/tmp/claude-\(getuid())/s"

    var simDevices: String { home + "/Library/Developer/CoreSimulator/Devices" }
    var gradleBuildCache: String { home + "/.gradle/caches/build-cache-1" }
    var derivedData: String { home + "/Library/Developer/Xcode/DerivedData" }
    var caches: String { home + "/Library/Caches" }
    var claudeSessions: String { home + "/Library/Application Support/Claude/claude-code-sessions" }
}

struct DiskSpace: Equatable {
    private static let dataVolume = "/System/Volumes/Data"
    /// Blocks currently available on the startup disk, as reported by `df`.
    var free: UInt64 = 0
    var total: UInt64 = 0
    /// Space macOS can free by itself (Time Machine snapshots, purgeable caches). Only read during scans.
    var purgeable: UInt64 = 0

    var freeFraction: Double { total == 0 ? 1 : Double(free) / Double(total) }

    /// 0 fine, 1 getting low, 2 almost full.
    var level: Int {
        guard total > 0 else { return 0 }
        let gb = Double(free) / 1_073_741_824
        if gb < 20 || freeFraction < 0.03 { return 2 }
        if gb < 50 || freeFraction < 0.08 { return 1 }
        return 0
    }

    /// Cheap (statfs): fine to call every tick.
    static func quick(_ path: String = dataVolume) -> DiskSpace {
        var s = statfs()
        let target = FileManager.default.fileExists(atPath: path) ? path : "/"
        guard statfs(target, &s) == 0 else { return DiskSpace() }
        let block = UInt64(s.f_bsize)
        return DiskSpace(free: UInt64(s.f_bavail) * block, total: UInt64(s.f_blocks) * block)
    }

    /// Also asks macOS how much it could purge. Slower (it consults the purge service), so only during scans.
    static func full() -> DiskSpace {
        var d = quick()
        let url = URL(fileURLWithPath: FileManager.default.fileExists(atPath: dataVolume) ? dataVolume : "/")
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = v.volumeAvailableCapacityForImportantUsage, important > 0 {
            let imp = UInt64(important)
            d.purgeable = imp > d.free ? imp - d.free : 0
        }
        return d
    }

    static func formatted(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .decimal)
    }
}

/// Everything one disk scan found.
struct DiskReport {
    var space = DiskSpace()
    var items: [Leftover] = []
    var kept: [KeptWorktree] = []
    var worktreesCheckedAt: Date? = nil
    var scannedAt = Date.distantPast

    func items(_ k: LeftoverKind) -> [Leftover] { items.filter { $0.kind == k } }
    func bytes(_ k: LeftoverKind) -> UInt64 { items(k).reduce(0) { $0 + $1.bytes } }
    func bytes(_ kinds: [LeftoverKind]) -> UInt64 { kinds.reduce(0) { $0 + bytes($1) } }
    var totalBytes: UInt64 { items.reduce(0) { $0 + $1.bytes } }
    var kindsWithItems: [LeftoverKind] { LeftoverKind.allCases.filter { k in items.contains { $0.kind == k } } }
}

enum DiskSize {
    /// Space a file or folder takes on disk. Never follows links.
    static func of(_ path: String) -> UInt64 {
        let fm = FileManager.default
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        if (st.st_mode & S_IFMT) != S_IFDIR { return UInt64(st.st_blocks) * 512 }
        var total: UInt64 = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let e = fm.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: keys, options: [],
                                    errorHandler: { _, _ in true }) else { return 0 }
        for case let url as URL in e {
            if let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true {
                total += UInt64(v.totalFileAllocatedSize ?? 0)
            }
        }
        return total
    }
}
