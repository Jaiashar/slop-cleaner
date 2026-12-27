import Foundation
import ServiceManagement

/// User settings, saved in UserDefaults.
final class Preferences: ObservableObject {
    private let d = UserDefaults.standard

    @Published var sensitivity: Sensitivity { didSet { d.set(sensitivity.rawValue, forKey: "sensitivity") } }
    @Published var notificationsOn: Bool { didSet { d.set(notificationsOn, forKey: "notificationsOn") } }
    @Published var quietHoursOn: Bool { didSet { d.set(quietHoursOn, forKey: "quietHoursOn") } }
    @Published var quietStart: Int { didSet { d.set(quietStart, forKey: "quietStart") } }
    @Published var quietEnd: Int { didSet { d.set(quietEnd, forKey: "quietEnd") } }
    /// Suggestion id → what it was about, for the settings list.
    @Published var ignored: [String: String] { didSet { d.set(ignored, forKey: "ignored") } }
    @Published var snoozes: [String: Date] { didSet { d.set(snoozes, forKey: "snoozes") } }
    @Published var lowerSearchPriority: Bool { didSet { d.set(lowerSearchPriority, forKey: "lowerSearchPriority") } }
    /// Automate: category → hours unused before closing. Missing = off.
    @Published var autoHours: [String: Double] { didSet { d.set(autoHours, forKey: "autoHours") } }
    /// Things you said to keep running: thing id → until.
    @Published var autoKeep: [String: Date] { didSet { d.set(autoKeep, forKey: "autoKeep") } }
    /// Leftover file kinds cleared automatically on each disk check (LeftoverKind raw values).
    /// Until you change it, only build caches are on.
    @Published var diskAuto: Set<String> { didSet { d.set(Array(diskAuto).sorted(), forKey: "diskAuto") } }
    /// Repositories seen with worktrees, so they're still checked when nothing is running in them.
    @Published var worktreeRepos: [String] { didSet { d.set(worktreeRepos, forKey: "worktreeRepos") } }
    /// Worktrees you said to keep: path → until.
    @Published var worktreeKeep: [String: Date] { didSet { d.set(worktreeKeep, forKey: "worktreeKeep") } }
    /// Worktrees removed in the last 30 days, newest first, so any can be brought back.
    @Published var removedWorktrees: [RemovedWorktree] {
        didSet { d.set(try? JSONEncoder().encode(removedWorktrees), forKey: "removedWorktrees") }
    }

    static func defaultDiskAuto(saved: [String]?) -> Set<String> {
        Set(saved ?? LeftoverKind.buildCaches.map(\.rawValue))
    }

    init() {
        sensitivity = Sensitivity(rawValue: d.string(forKey: "sensitivity") ?? "") ?? .normal
        notificationsOn = d.object(forKey: "notificationsOn") as? Bool ?? true
        quietHoursOn = d.object(forKey: "quietHoursOn") as? Bool ?? false
        quietStart = d.object(forKey: "quietStart") as? Int ?? 23
        quietEnd = d.object(forKey: "quietEnd") as? Int ?? 8
        ignored = d.dictionary(forKey: "ignored") as? [String: String] ?? [:]
        let saved = d.dictionary(forKey: "snoozes") as? [String: Date] ?? [:]
        snoozes = saved.filter { $0.value > Date() }
        lowerSearchPriority = d.bool(forKey: "lowerSearchPriority")
        var hours = d.dictionary(forKey: "autoHours") as? [String: Double] ?? [:]
        // One time: 2 hours was the old built-in default, not a choice. Move those rules to Smart.
        if !d.bool(forKey: "migratedToSmart") {
            hours = hours.mapValues { $0 == 2 ? AutoCategory.smart : $0 }
            d.set(hours, forKey: "autoHours")
            d.set(true, forKey: "migratedToSmart")
        }
        autoHours = hours
        let keep = d.dictionary(forKey: "autoKeep") as? [String: Date] ?? [:]
        autoKeep = keep.filter { $0.value > Date() }
        diskAuto = Self.defaultDiskAuto(saved: d.stringArray(forKey: "diskAuto"))
        worktreeRepos = d.stringArray(forKey: "worktreeRepos") ?? []
        worktreeKeep = (d.dictionary(forKey: "worktreeKeep") as? [String: Date] ?? [:]).filter { $0.value > Date() }
        let removed = d.data(forKey: "removedWorktrees").flatMap { try? JSONDecoder().decode([RemovedWorktree].self, from: $0) } ?? []
        removedWorktrees = removed.filter { $0.at > Date().addingTimeInterval(-30 * 86400) }
    }

    func isDiskAuto(_ k: LeftoverKind) -> Bool { diskAuto.contains(k.rawValue) }
    func setDiskAuto(_ k: LeftoverKind, _ on: Bool) { if on { diskAuto.insert(k.rawValue) } else { diskAuto.remove(k.rawValue) } }

    func isKeptWorktree(_ path: String, now: Date = Date()) -> Bool { worktreeKeep[path].map { $0 > now } ?? false }
    func keepWorktree(_ path: String, now: Date = Date()) { worktreeKeep[path] = now.addingTimeInterval(AutoClean.keepFor) }

    func recordRemoved(_ items: [Leftover], now: Date = Date()) {
        let new = items.filter { $0.kind == .finishedWorktrees && $0.repo != nil }.map { RemovedWorktree($0, at: now) }
        guard !new.isEmpty else { return }
        removedWorktrees = Array((new + removedWorktrees).filter { $0.at > now.addingTimeInterval(-30 * 86400) }.prefix(50))
    }

    func forgetRemoved(_ r: RemovedWorktree) { removedWorktrees.removeAll { $0 == r } }

    // MARK: Disk cleanup history
    @Published private(set) var lastDiskRecovery: DiskRecovery? = UserDefaults.standard.data(forKey: "lastDiskRecovery")
        .flatMap { try? JSONDecoder().decode(DiskRecovery.self, from: $0) }

    func recordDiskRecovery(_ recovery: DiskRecovery) {
        lastDiskRecovery = recovery
        d.set(try? JSONEncoder().encode(recovery), forKey: "lastDiskRecovery")
    }

    @Published private(set) var lastGradleMaintenance = UserDefaults.standard.data(forKey: "lastGradleMaintenance")
        .flatMap { try? JSONDecoder().decode(GradleCacheMaintenance.Run.self, from: $0) }

    func recordGradleMaintenance(_ run: GradleCacheMaintenance.Run) {
        lastGradleMaintenance = run
        d.set(try? JSONEncoder().encode(run), forKey: "lastGradleMaintenance")
    }

    /// Size of files removed per day, including blocks retained by snapshots or clones.
    @Published private(set) var diskCleaned: [String: Double] = UserDefaults.standard.dictionary(forKey: "diskCleaned") as? [String: Double] ?? [:]

    func recordDiskCleaned(bytes: UInt64, now: Date = Date()) {
        let k = Self.dayKey.string(from: now)
        diskCleaned[k, default: 0] += Double(bytes)
        diskCleaned = diskCleaned.filter { $0.key >= Self.dayKey.string(from: now.addingTimeInterval(-30 * 86400)) }
        d.set(diskCleaned, forKey: "diskCleaned")
    }

    func diskCleanedThisWeek(_ now: Date = Date()) -> UInt64 {
        (0..<7).reduce(UInt64(0)) { acc, i in
            acc + UInt64(diskCleaned[Self.dayKey.string(from: now.addingTimeInterval(-Double(i) * 86400))] ?? 0)
        }
    }

    // MARK: Cleaned today (count, bytes, CPU), kept per day.
    @Published private(set) var cleaned: [String: [Double]] = UserDefaults.standard.dictionary(forKey: "cleaned") as? [String: [Double]] ?? [:]

    private static let dayKey: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f }()

    func recordCleaned(bytes: UInt64, cpu: Double, now: Date = Date()) {
        let k = Self.dayKey.string(from: now)
        var v = cleaned[k] ?? [0, 0, 0]
        v[0] += 1; v[1] += Double(bytes); v[2] += cpu
        cleaned[k] = v
        cleaned = cleaned.filter { $0.key >= Self.dayKey.string(from: now.addingTimeInterval(-30 * 86400)) }
        d.set(cleaned, forKey: "cleaned")
    }

    func cleanedOn(_ date: Date = Date()) -> (count: Int, bytes: UInt64, cpu: Double) {
        let v = cleaned[Self.dayKey.string(from: date)] ?? [0, 0, 0]
        return (Int(v[0]), UInt64(v[1]), v[2])
    }

    func cleanedThisWeek(_ now: Date = Date()) -> (count: Int, bytes: UInt64) {
        (0..<7).reduce((0, UInt64(0))) { acc, i in
            let c = cleanedOn(now.addingTimeInterval(-Double(i) * 86400))
            return (acc.0 + c.count, acc.1 + c.bytes)
        }
    }

    func autoLimit(_ c: AutoCategory) -> Double? { autoHours[c.rawValue] }
    func setAuto(_ c: AutoCategory, hours: Double?) { autoHours[c.rawValue] = hours }
    func keepRunning(_ id: String, for seconds: TimeInterval = 24 * 3600) { autoKeep[id] = Date().addingTimeInterval(seconds) }
    func isKept(_ id: String, now: Date = Date()) -> Bool { autoKeep[id].map { $0 > now } ?? false }

    var quietHours: QuietHours? { quietHoursOn ? QuietHours(startHour: quietStart, endHour: quietEnd) : nil }

    func snooze(_ id: String, until: Date) { snoozes[id] = until }
    func ignore(_ id: String, label: String) { ignored[id] = label }
    func unignore(_ id: String) { ignored[id] = nil }
    func isHidden(_ id: String, now: Date = Date()) -> Bool {
        ignored[id] != nil || (snoozes[id].map { $0 > now } ?? false)
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Slop Cleaner: launch at login change failed: \(error.localizedDescription)")
            }
        }
    }
}
