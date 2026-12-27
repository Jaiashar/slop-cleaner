import Foundation

/// A net change on the volume. Other apps can write to it while a cleanup runs.
struct DiskRecovery: Codable, Equatable {
    let startedAt: Date
    let finishedAt: Date
    let filesRemoved: UInt64?
    let freeBefore: UInt64
    let freeAfter: UInt64

    init?(startedAt: Date, finishedAt: Date, filesRemoved: UInt64?, before: DiskSpace, after: DiskSpace) {
        guard before.total > 0, after.total == before.total else { return nil }
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.filesRemoved = filesRemoved
        freeBefore = before.free
        freeAfter = after.free
    }

    static func change(from before: UInt64, to after: UInt64) -> String {
        if after == before { return "Physical free space was unchanged" }
        let difference = after > before ? after - before : before - after
        return "Physical free space \(after > before ? "rose" : "fell") by \(DiskSpace.formatted(difference))"
    }

    var result: String { Self.change(from: freeBefore, to: freeAfter) }
}

struct TimeMachineDiskStatus: Equatable {
    var snapshotDates: [Date]?
    var reclaimable: UInt64 = 0
    var backupDriveMissing = false

    var description: String {
        guard let snapshotDates else { return "Local Time Machine snapshots could not be checked." }
        let count = snapshotDates.count
        if count == 0 { return "No local Time Machine snapshots." }
        return "\(count) local Time Machine snapshot\(count == 1 ? "" : "s")."
    }

    func predates(_ time: Date) -> Bool {
        snapshotDates?.contains(where: { $0 <= time }) ?? false
    }

    static func snapshotDates(_ output: String, timeZone: TimeZone = .current) -> [Date]? {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = timeZone
        format.dateFormat = "yyyy-MM-dd-HHmmss"
        let prefix = "com.apple.TimeMachine."
        let suffix = ".local"
        var dates: [Date] = []
        let lines = output.components(separatedBy: .newlines).map(\.trimmed)
        guard lines.contains(where: { $0.hasPrefix("Snapshots for ") }) else { return nil }
        for line in lines where line.hasPrefix(prefix) && line.hasSuffix(suffix) {
            let stamp = String(line.dropFirst(prefix.count).dropLast(suffix.count))
            guard let date = format.date(from: stamp) else { return nil }
            dates.append(date)
        }
        return dates.sorted()
    }

    static func readSnapshots() -> [Date]? {
        guard let result = Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"], timeout: 10),
              result.status == 0 else { return nil }
        return snapshotDates(result.output)
    }

    static func read() -> Self {
        let snapshots = readSnapshots()
        let dest = Shell.run("/usr/bin/tmutil", ["destinationinfo"], timeout: 10)
        let missing = dest?.status == 0 && (dest?.output.contains("ID ") ?? false)
            && !(dest?.output.contains("Mount Point") ?? false)
        return Self(snapshotDates: snapshots, reclaimable: DiskSpace.full().purgeable, backupDriveMissing: missing)
    }
}

/// A before/after reading reported by Time Machine itself, which can cover several snapshots.
struct TimeMachinePurge: Equatable {
    let at: Date
    let freeBefore: UInt64
    let freeAfter: UInt64

    static func mostRecent(in output: String) -> Self? {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSSZ"
        let pattern = #"current free space: [^,]*? \(([0-9,]+) bytes\), target free space: .*?, initial free space: .*? \(([0-9,]+) bytes\)"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        var latest: Self?
        for line in output.split(separator: "\n") {
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let message = entry["eventMessage"] as? String,
                  message.hasPrefix("Space-based purging deleted Time Machine local snapshot 'com.apple.TimeMachine."),
                  message.contains("on disk '/System/Volumes/Data "),
                  let stamp = entry["timestamp"] as? String, let at = format.date(from: stamp),
                  let match = expression.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
                  let afterRange = Range(match.range(at: 1), in: message),
                  let beforeRange = Range(match.range(at: 2), in: message),
                  let after = UInt64(message[afterRange].replacingOccurrences(of: ",", with: "")),
                  let before = UInt64(message[beforeRange].replacingOccurrences(of: ",", with: "")) else { continue }
            if latest.map({ at > $0.at }) ?? true {
                latest = Self(at: at, freeBefore: before, freeAfter: after)
            }
        }
        return latest
    }

    static func read(recentOnly: Bool) -> Self? {
        let predicate = #"subsystem == "com.apple.TimeMachine" AND category == "LocalThinning" AND eventMessage BEGINSWITH "Space-based purging deleted Time Machine local snapshot""#
        guard let result = Shell.run("/usr/bin/log", ["show", "--last", recentOnly ? "10m" : "24h",
                                                       "--info", "--style", "ndjson", "--predicate", predicate],
                                     timeout: 15), result.status == 0 else { return nil }
        return mostRecent(in: result.output)
    }
}
