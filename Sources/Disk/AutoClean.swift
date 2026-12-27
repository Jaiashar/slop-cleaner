import Foundation

/// How automatic cleanup paces itself, so it's never a surprise and never a flood.
/// Pure functions, so every limit is tested.
enum AutoClean {
    /// Worktrees are work folders: they're announced first, and anything you keep is skipped.
    static let worktreeHeadsUp: TimeInterval = 30 * 60
    /// At most this many worktrees per check; the rest wait for the next one.
    static let maxWorktreesPerRun = 10
    /// At most this much of the rebuildable kinds per check. Far more than that at once would be unusual,
    /// so it goes in steps (oldest first) instead of all at once.
    static let maxBytesPerRun: UInt64 = 200 * 1_073_741_824
    static let buildCleanupBelow: UInt64 = 80_000_000_000
    static let buildBytesPerRun: UInt64 = 10_000_000_000
    /// "Keep" on a worktree lasts this long.
    static let keepFor: TimeInterval = 30 * 86400

    struct WorktreePlan: Equatable {
        /// path → when it may be removed.
        var due: [String: Date]
        /// Seen for the first time now: these get the heads-up.
        var announced: [Leftover]
        /// Past their heads-up: removed now (each one is still checked again right before).
        var ready: [Leftover]
    }

    static func planWorktrees(found: [Leftover], due: [String: Date], isKept: (String) -> Bool, now: Date) -> WorktreePlan {
        let candidates = found.filter { $0.kind == .finishedWorktrees && !isKept($0.path) }
        var next: [String: Date] = [:]
        var announced: [Leftover] = []
        for l in candidates {
            if let d = due[l.path] {
                next[l.path] = d
            } else {
                next[l.path] = now.addingTimeInterval(worktreeHeadsUp)
                announced.append(l)
            }
        }
        let ready = candidates.filter { (next[$0.path] ?? .distantFuture) <= now }
            .sorted { $0.lastUsed < $1.lastUsed }
            .prefix(maxWorktreesPerRun)
        return WorktreePlan(due: next, announced: announced, ready: Array(ready))
    }

    /// Oldest first, up to the per-check limit (always at least one, so a single big item isn't stuck forever).
    static func capped(_ items: [Leftover], maxBytes: UInt64 = maxBytesPerRun) -> [Leftover] {
        var total: UInt64 = 0
        var out: [Leftover] = []
        for l in items.sorted(by: { $0.lastUsed < $1.lastUsed }) {
            if !out.isEmpty && total + l.bytes > maxBytes { break }
            total += l.bytes
            out.append(l)
        }
        return out
    }

    static func buildPlan(_ items: [Leftover], free: UInt64) -> [Leftover] {
        guard free < buildCleanupBelow else { return [] }
        var remaining = buildBytesPerRun
        return items.filter { $0.kind.isBuildCache }.sorted { $0.lastUsed < $1.lastUsed }.filter {
            guard $0.bytes <= remaining else { return false }
            remaining -= $0.bytes
            return true
        }
    }
}

/// A worktree Slop Cleaner removed, kept for a while so it can be brought back with one click.
struct RemovedWorktree: Codable, Hashable, Identifiable {
    var path: String
    var repo: String
    var branch: String?
    var head: String
    var at: Date
    var bytes: UInt64

    var id: String { path + "@" + String(at.timeIntervalSince1970) }
    var name: String { (path as NSString).lastPathComponent }

    init(_ l: Leftover, at: Date = Date()) {
        path = l.path; repo = l.repo ?? ""; branch = l.branch; head = l.head ?? ""; self.at = at; bytes = l.bytes
    }
}
