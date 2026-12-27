import Darwin
import Foundation

/// Runs on Engine.queue. Only lower the scheduling priority of individual search
/// commands. Never change the parent shell, session, build, or simulator.
final class SearchPriority {
    struct Target: Hashable {
        let pid: Int32
        let start: Date
        let path: String

        init(_ p: ProcessSnapshot) {
            pid = p.pid
            start = p.startTime
            path = p.path
        }
    }

    private var busySince: Date?
    private var previous: Date?
    private(set) var lowered = Set<Target>()
    private let apply: (Target, Bool) -> Bool

    init(apply: @escaping (Target, Bool) -> Bool = SearchPriority.setBackground) {
        self.apply = apply
    }

    func update(enabled: Bool, cpu: Double, procs: [ProcessSnapshot], now: Date) {
        let before = lowered.count
        defer {
            previous = now
            if lowered.count != before {
                ActionRunner.log("CPU: \(lowered.count) agent searches at background priority")
            }
        }
        // A search may finish before pressure subsides. Never restore a reused PID.
        if !lowered.isEmpty, !procs.isEmpty {
            let tracked = Set(lowered.map(\.pid))
            lowered.formIntersection(procs.lazy.filter { tracked.contains($0.pid) }.map(Target.init))
        }
        // Two regular 10-second intervals above 90%. Keep the lower priority
        // until load falls below 75% so the same jobs don't bounce back and forth.
        if !enabled || cpu < 0.75 || previous.map({ now.timeIntervalSince($0) > 30 || now < $0 }) == true {
            restore()
            return
        }
        if cpu < 0.90 { busySince = nil }
        else if busySince == nil { busySince = previous ?? now }
        let busy = busySince.map { now.timeIntervalSince($0) >= 20 } ?? false
        guard busy || !lowered.isEmpty else { return }

        let byPID = Dictionary(procs.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        for target in lowered {
            guard let p = byPID[target.pid] else { continue }
            if !Self.isSearch(p, byPID: byPID), apply(target, false) { lowered.remove(target) }
        }
        guard busy else { return }
        for p in procs where p.cpu >= 25 && Self.isSearch(p, byPID: byPID) {
            let target = Target(p)
            if !lowered.contains(target), apply(target, true) { lowered.insert(target) }
        }
    }

    func restore() {
        busySince = nil
        for target in lowered where apply(target, false) { lowered.remove(target) }
    }

    static func isSearch(_ p: ProcessSnapshot, byPID: [Int32: ProcessSnapshot]) -> Bool {
        guard p.pid > 1, p.uid == getuid(), p.path.hasSuffix("/" + p.name) else { return false }
        // The desktop app ships its own ripgrep. Allow that one executable
        // only under its matching Codex parent, never other app helpers.
        let bundled = p.path.contains(".app/")
        let codexRoots = ["/Applications/ChatGPT.app/Contents/Resources/codex-cli/",
                          "/Applications/Codex.app/Contents/Resources/codex-cli/"]
        switch p.name {
        case "grep", "rg": break
        case "git":
            guard let command = p.args.dropFirst().first, ["grep", "log"].contains(command) else { return false }
        default: return false
        }
        // Match direct commands or shell pipelines only. Skip tools inside
        // builds, tests and timeout wrappers.
        var parent = p.ppid
        for _ in 0..<8 {
            guard let q = byPID[parent], q.uid == p.uid else { return false }
            if q.name == "codex" {
                return codexRoots.contains { root in
                    q.path == root + "CodexCLI.app/Contents/MacOS/codex"
                        && (!bundled || p.path == root + "codex-path/rg")
                }
            }
            if q.name == "claude", !bundled {
                return (q.path.contains("/Claude/claude-code-fixed/") || q.path.contains("/Claude/claude-code/"))
                    && q.path.hasSuffix("/claude.app/Contents/MacOS/claude")
            }
            guard Classifier.shells.contains(q.name) || q.name == "xargs" else { return false }
            parent = q.ppid
        }
        return false
    }

    /// Darwin background policy is reversible without elevated privileges.
    /// Only start from normal priority. Never undo a pre-existing background policy.
    static func setBackground(_ target: Target, _ on: Bool) -> Bool {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(target.pid, PROC_PIDTASKINFO, 0, &info, size) == size,
              on ? info.pti_priority == 31 : info.pti_priority == 4 else { return false }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(target.pid, &path, 4096) > 0, String(cString: path) == target.path,
              ProcessSampler.startTime(of: target.pid) == target.start else { return false }
        return setpriority(PRIO_DARWIN_PROCESS, UInt32(target.pid), on ? PRIO_DARWIN_BG : 0) == 0
    }
}
