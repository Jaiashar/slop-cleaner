import AppKit
import Combine
import Foundation

/// What the UI shows. Lives on the main thread; the Engine does the work on its own queue.
final class AppState: ObservableObject {
    @Published private(set) var stats = SystemStats()
    @Published private(set) var suggestions: [Suggestion] = []
    @Published private(set) var things: [Thing] = []
    @Published private(set) var insights: [String: Insight] = [:]
    @Published private(set) var systemSeries: [Double] = []
    @Published private(set) var thingSeries: [String: [Double]] = [:]
    @Published private(set) var peak: (cpu: Double, at: Date)? = nil
    @Published private(set) var lastUpdate = Date.distantPast
    @Published private(set) var running: Set<String> = []
    @Published private(set) var backgroundSearches = 0
    /// Automate: thing id → when it will be closed.
    @Published private(set) var pendingAuto: [String: Date] = [:]
    @Published private(set) var autoLog: [(at: Date, text: String)] = []
    @Published var toast: String? = nil
    // Disk: what the last check found, free space (read every beat), and whether a check is running.
    @Published private(set) var disk = DiskReport()
    @Published private(set) var diskReading = (space: DiskSpace.quick(), at: Date())
    var diskSpace: DiskSpace { diskReading.space }
    @Published private(set) var diskScanning = false
    @Published private(set) var worktreeScanning = false
    @Published private(set) var gradleMaintenanceNote: String?
    /// Worktrees announced for removal: path → when. Kept in memory only, so a restart announces them again.
    @Published private(set) var worktreeDue: [String: Date] = [:]
    @Published private(set) var timeMachine = TimeMachineDiskStatus()
    @Published private(set) var lastTimeMachinePurge: TimeMachinePurge?
    private var wtBatches: [String: [String]] = [:]
    private let diskQueue = DispatchQueue(label: "slopcleaner.disk", qos: .utility)
    private let worktreeQueue = DispatchQueue(label: "slopcleaner.worktrees", qos: .background)
    private let timeMachineQueue = DispatchQueue(label: "slopcleaner.time-machine", qos: .utility)
    private var timeMachineChecking = false
    private var timeMachineCheckedAt: Date?
    private var nextTimeMachineCheck = Date.distantPast
    private var nextDiskScan = Date().addingTimeInterval(20)
    private var nextGradleMaintenanceCheck = Date.distantPast
    private var nextWorktreeScan = Date().addingTimeInterval(120)
    // Popover UI state (kept here so the debug snapshot can set it).
    @Published var tab: PopoverTab = .now
    @Published var uiQuery = ""
    @Published var uiExpanded: Set<String> = []

    let prefs = Preferences()
    let notifier = Notifier()
    var onOpenRequest: (() -> Void)?

    /// Full lists are only published while the popover is open, so a closed Watcher stays near 0% CPU.
    var popoverVisible = false {
        didSet {
            if popoverVisible {
                refreshDiskSpace()
                publishDetail()
            }
        }
    }

    private let engine = Engine()
    private var timer: Timer?
    private var latest: Engine.Tick?
    private var allSuggestions: [Suggestion] = []
    private var lastNotified: [String: Date] = [:]
    private var delivered: Set<String> = []
    private var bag: Set<AnyCancellable> = []
    private var ticking = false
    private var beat = 0
    /// Demo data on screen (README screenshots): live updates pause.
    fileprivate(set) var demo = false
    /// Apps asked to quit that are still open: thing id → (title, pid, start, asked at).
    private var didntQuit: [String: (title: String, pid: Int32, start: Date, at: Date)] = [:]

    func start() {
        notifier.onResponse = { [weak self] id, r in self?.handle(id: id, response: r) }
        notifier.setup()
        prefs.$sensitivity.dropFirst().sink { [weak self] _ in DispatchQueue.main.async { self?.refresh() } }.store(in: &bag)
        // Searching: fetch details for the matches right away instead of at the next tick.
        $uiQuery.dropFirst().debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }.store(in: &bag)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) {
            [engine] _ in engine.queue.sync { engine.searchPriority.restore(); engine.saveHistory() }
        }
        refresh()
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.beat += 1
            // Every 5 s while the popover is open or something is about to close; otherwise every 10 s.
            if self.popoverVisible || !self.pendingAuto.isEmpty || self.beat % 2 == 0 { self.refresh() }
            self.diskTick()
        }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refresh() {
        guard !ticking else { return }
        ticking = true
        let thresholds = Thresholds.make(prefs.sensitivity)
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let detail = popoverVisible
        let query = uiQuery
        let lowerSearchPriority = prefs.lowerSearchPriority && !demo
        engine.queue.async { [engine] in
            let tick = engine.tick(thresholds: thresholds, frontmostPID: front, detail: detail, query: query,
                                   lowerSearchPriority: lowerSearchPriority)
            DispatchQueue.main.async { self.apply(tick) }
        }
    }

    private func apply(_ tick: Engine.Tick) {
        ticking = false
        if demo { return }
        latest = tick
        stats = tick.stats
        backgroundSearches = tick.backgroundSearches
        systemSeries = tick.systemSeries
        peak = tick.peak
        lastUpdate = Date()
        tickSuggestions = tick.suggestions + didntQuitFlags(tick)
        updateSuggestions()
        if popoverVisible { publishDetail() }
        notifyIfNeeded(allSuggestions)
        runAutomation(tick)
    }

    /// Process suggestions from the last tick, plus the disk's (which change on their own schedule).
    private var tickSuggestions: [Suggestion] = []

    private func updateSuggestions() {
        let kept = Set(disk.items(.finishedWorktrees).map(\.path).filter { prefs.isKeptWorktree($0) })
        allSuggestions = tickSuggestions + Self.diskSuggestions(disk, space: diskSpace, timeMachine: timeMachine,
                                                                auto: prefs.diskAuto, kept: kept)
        let visible = allSuggestions.filter { !prefs.isHidden($0.id) }
        if visible != suggestions { suggestions = visible }
    }

    private func publishDetail() {
        guard !demo, let tick = latest else { return }
        things = tick.things
        insights = tick.insights
        thingSeries = tick.thingSeries
    }

    // MARK: - Notifications

    private func notifyIfNeeded(_ list: [Suggestion]) {
        let now = Date()
        let ids = Set(list.map(\.id))
        let gone = delivered.subtracting(ids)
        notifier.withdraw(Array(gone))
        delivered.subtract(gone)

        for s in list where !running.contains(s.id) {
            let ok = NotificationGate.shouldNotify(
                s, now: now, lastNotified: lastNotified[s.id], snoozedUntil: prefs.snoozes[s.id],
                ignored: prefs.ignored[s.id] != nil, enabled: prefs.notificationsOn, quiet: prefs.quietHours)
            guard ok else { continue }
            notifier.post(s)
            lastNotified[s.id] = now
            delivered.insert(s.id)
        }
    }

    private func handle(id: String, response: Notifier.Response) {
        if id.hasPrefix("auto:") || id.hasPrefix("autobatch:") {
            let ids = id.hasPrefix("auto:") ? [String(id.dropFirst(5))]
                                            : String(id.dropFirst(10)).components(separatedBy: "|")
            switch response {
            case .keep:
                ids.forEach { keepRunning($0, announce: ids.count == 1) }
                if ids.count > 1 { flash("Keeping all \(ids.count) running for the next 24 hours.") }
            case .act:
                for tid in ids { if let t = latest?.things.first(where: { $0.id == tid }) { autoClose(t, early: true) } }
            default:
                onOpenRequest?()
            }
            return
        }
        if id.hasPrefix("autodone:") { onOpenRequest?(); return }
        if id.hasPrefix("autowt:") {
            if response == .keep { keepBatch(id) } else { tab = .automate; onOpenRequest?() }
            return
        }
        switch response {
        case .open, .keep:
            onOpenRequest?()
        case .snooze:
            snooze(id, for: 3600)
        case .ignore:
            if let s = allSuggestions.first(where: { $0.id == id }) { ignore(s) }
        case .act:
            if let s = allSuggestions.first(where: { $0.id == id }) { perform(s) } else { flash("That's already sorted.") }
        }
    }

    // MARK: - Acting safely

    enum Gate { case suggestion, manual(confirmedCaution: Bool), automatic(idleLimit: TimeInterval) }

    /// Re-reads everything (including connections) right before acting, and refuses if it's no longer safe.
    private func act(on thingID: String, key: String, gate: Gate, label: String, quiet: Bool = false,
                     done: ((Bool) -> Void)? = nil) {
        guard !running.contains(key) else { return }
        running.insert(key)
        let thresholds = Thresholds.make(prefs.sensitivity)
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        engine.queue.async { [engine] in
            let tick = engine.tick(thresholds: thresholds, frontmostPID: front, freshConnections: true, focusID: thingID)
            DispatchQueue.main.async {
                self.apply(tick)
                guard let t = tick.things.first(where: { $0.id == thingID }), let i = tick.insights[thingID] else {
                    self.finish(key, quiet ? "" : "\(label) had already stopped.", ok: true, done: done)
                    return
                }
                if case .automatic(let limit) = gate {
                    guard !self.prefs.isKept(t.id), let cat = AutoCategory.of(t),
                          let setting = self.prefs.autoLimit(cat),
                          let freshLimit = Automation.limit(setting: setting, insight: i),
                          limit == 0 || i.usage.idleFor >= freshLimit else {
                        self.finish(key, "", ok: false, done: done)
                        return
                    }
                }
                if let reason = self.refusal(i, gate: gate) {
                    self.finish(key, quiet ? "" : "Didn't touch \(t.title): \(reason)", ok: false, done: done)
                    return
                }
                Task { @MainActor in
                    let outcome = await ActionRunner.run(i.safety.action, id: key, title: i.safety.actionTitle, label: t.title)
                    if outcome.stillOpen {
                        self.didntQuit[t.id] = (t.title, t.root.pid, t.root.startTime, Date())
                    }
                    if outcome.ok {
                        let engine = self.engine
                        engine.queue.async { engine.noteClosed(t) }
                        self.prefs.recordCleaned(bytes: t.memory, cpu: self.recentCPU(t))
                    }
                    self.notifier.withdraw([key])
                    self.finish(key, quiet ? "" : outcome.message, ok: outcome.ok, done: done)
                    if !quiet { self.refresh() }
                }
            }
        }
    }

    private func refusal(_ i: Insight, gate: Gate) -> String? {
        if i.safety.verdict == .blocked { return i.safety.reasons.first?.lowercasedFirst ?? "it isn't safe to stop." }
        if i.usage.inUseNow { return i.usage.text.lowercasedFirst + "." }
        guard i.safety.action.isDestructive else { return "there's nothing to stop." }
        switch gate {
        case .suggestion:
            if i.usage.inUseNow { return i.usage.text.lowercased() + "." }
            if i.safety.verdict == .caution, let r = i.safety.reasons.first { return r.lowercasedFirst }
        case .manual(let confirmed):
            if i.safety.verdict == .caution && !confirmed { return i.safety.reasons.first?.lowercasedFirst ?? "it's in use." }
        case .automatic(let limit):
            if !Automation.eligible(i, idleLimit: limit) {
                return i.safety.reasons.first?.lowercasedFirst ?? i.usage.text.lowercased() + "."
            }
        }
        return nil
    }

    private func finish(_ key: String, _ message: String, ok: Bool, done: ((Bool) -> Void)?) {
        running.remove(key)
        delivered.remove(key)
        flash(message)
        done?(ok)
    }

    private func recentCPU(_ t: Thing) -> Double {
        let series = latest?.thingSeries[t.id] ?? []
        return series.isEmpty ? t.cpu : series.suffix(24).reduce(0, +) / Double(min(24, series.count))
    }

    /// "Notes didn't quit": shown while the app is still open after being asked, for up to an hour.
    private func didntQuitFlags(_ tick: Engine.Tick) -> [Suggestion] {
        let now = Date()
        didntQuit = didntQuit.filter { id, v in
            now.timeIntervalSince(v.at) < 3600
                && tick.things.contains { $0.id == id && $0.root.pid == v.pid && $0.root.startTime == v.start }
        }
        return didntQuit.map { id, v in
            Suggestion(
                id: "didnt-quit:\(v.title)", thingID: id, severity: .suggest, symbol: "exclamationmark.bubble",
                title: "\(v.title) didn't quit",
                detail: "Slop Cleaner asked it to quit \(Format.ago(now.timeIntervalSince(v.at))). It's probably waiting on you (unsaved work, a dialog), or it may be stuck. Slop Cleaner never force-quits apps, so it's your call.",
                evidence: ["asked \(Format.ago(now.timeIntervalSince(v.at)))", "still open"],
                action: .showApp(pid: v.pid), actionTitle: "Show it", notify: true, ignoreLabel: "\(v.title) didn't quit")
        }
    }

    /// Async wrapper so sweeps can go one item at a time. Must stay on the main actor: without it, Swift runs an
    /// async method on a background thread, and `act` changing `running` there could freeze the app for good.
    @MainActor
    private func actAsync(on thingID: String, key: String, gate: Gate, label: String) async -> Bool {
        await withCheckedContinuation { cont in
            act(on: thingID, key: key, gate: gate, label: label, quiet: true) { cont.resume(returning: $0) }
        }
    }

    /// Several things, one at a time, each re-checked right before it's touched.
    private func sweep(_ ids: [String], key: String, what: String) {
        guard !running.contains(key) else { return }
        running.insert(key)
        let before = latest?.things ?? []
        Task { @MainActor in
            var done = 0, skipped = 0
            var freed: UInt64 = 0
            for id in ids {
                let label = before.first { $0.id == id }?.title ?? "it"
                if await actAsync(on: id, key: "sweep:\(id)", gate: .suggestion, label: label) {
                    done += 1
                    freed += before.first { $0.id == id }?.memory ?? 0
                } else {
                    skipped += 1
                }
            }
            running.remove(key)
            notifier.withdraw([key])
            var msg = done == 0 ? "Nothing needed cleaning after all." : "Swept \(done) \(what)\(done == 1 ? "" : "s"), freed \(Format.bytes(freed))."
            if skipped > 0 { msg += " Left \(skipped) alone because \(skipped == 1 ? "it was" : "they were") in use or already gone." }
            flash(msg)
            refresh()
        }
    }

    /// What Sweep cleans: idle devices, servers, sessions, stuck tools. Never apps: an app (Spotify, a browser…)
    /// only ever quits from its own card's button, one at a time, with a polite ⌘Q.
    static func sweepTargets(_ suggestions: [Suggestion]) -> [String] {
        var ids: [String] = []
        for s in suggestions where s.blockedNote == nil {
            switch s.action {
            case .sweep(let list): ids += list
            case .stopEmulator, .shutdownSimulator, .terminate, .stopSession:
                if let id = s.thingID { ids.append(id) }
            // Never in a sweep: apps (polite ⌘Q, one at a time), files (their own button and Automate rules),
            // and the duplicate-helper fix (only from its own button).
            case .quitApp, .copyCommand, .openClaude, .showApp, .cleanDisk, .deleteSnapshots, .stopDuplicate, .none:
                break
            }
        }
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// The broom: every safe cleanup on screen, in one go.
    func sweepAll() {
        let ids = Self.sweepTargets(suggestions)
        guard !ids.isEmpty else { flash("Nothing to sweep."); return }
        sweep(ids, key: "sweep-all", what: "thing")
    }

    var sweepableCount: Int { Self.sweepTargets(suggestions).count }

    /// From a suggestion card or its notification.
    func perform(_ s: Suggestion) {
        guard s.blockedNote == nil, s.action != .none, !running.contains(s.id) else { return }
        if case .sweep(let ids) = s.action {
            sweep(ids, key: s.id, what: "idle session")
            return
        }
        if case .cleanDisk(let raw) = s.action {
            cleanDisk(kinds: raw.compactMap(LeftoverKind.init(rawValue:)), key: s.id)
            return
        }
        if case .deleteSnapshots = s.action {
            deleteSnapshots(key: s.id)
            return
        }
        if s.action.isDestructive {
            // Anything that stops something must go through act(): fresh re-check, then the Guard.
            guard let thingID = s.thingID else { return }
            act(on: thingID, key: s.id, gate: .suggestion, label: s.ignoreLabel)
            return
        }
        running.insert(s.id)
        Task { @MainActor in
            let outcome = await ActionRunner.run(s.action, id: s.id, title: s.actionTitle, label: s.ignoreLabel)
            finish(s.id, outcome.message, ok: outcome.ok, done: nil)
        }
    }

    func performByID(_ id: String) {
        if id == "scan-disk" { scanDisk(worktrees: true); return }
        // "row:<title>" presses that row's Stop/Quit button (the same path as clicking it).
        if id.hasPrefix("row:") {
            let q = String(id.dropFirst(4))
            if let t = latest?.things.first(where: { $0.title == q }) { quit(t, confirmedCaution: false) }
            else { flash("Nothing called \(q) is running.") }
            return
        }
        if let s = allSuggestions.first(where: { $0.id == id }) { perform(s) } else { flash("No suggestion \(id) right now.") }
    }

    /// From the Quit button on a row.
    func quit(_ t: Thing, confirmedCaution: Bool) {
        guard latest?.insights[t.id] != nil else { return }
        act(on: t.id, key: "manual:\(t.id)", gate: .manual(confirmedCaution: confirmedCaution), label: t.title)
    }

    func isRunning(_ t: Thing) -> Bool { running.contains("manual:\(t.id)") }

    // MARK: - Automate

    private func runAutomation(_ tick: Engine.Tick) {
        let now = Date()
        var stillPending: [String: Date] = [:]
        var newly: [(thing: Thing, insight: Insight, limit: TimeInterval, setting: Double)] = []
        for t in tick.things {
            guard let cat = AutoCategory.of(t), let setting = prefs.autoLimit(cat), let i = tick.insights[t.id],
                  let limit = Automation.limit(setting: setting, insight: i) else { continue }
            let key = "auto:\(t.id)"
            if running.contains(key) { continue }                       // already being closed
            let eligible = Automation.eligible(i, idleLimit: limit) && !prefs.isKept(t.id)
            guard eligible else { continue }                            // used again: drop it quietly
            if let due = pendingAuto[t.id] {
                if due <= now { autoClose(t, early: false) } else { stillPending[t.id] = due }
            } else {
                stillPending[t.id] = now.addingTimeInterval(Automation.warning)
                newly.append((t, i, limit, setting))
            }
        }
        if stillPending != pendingAuto {
            // Withdraw heads-ups for anything no longer pending (used again, kept, or closed).
            let gone = Set(pendingAuto.keys).subtracting(stillPending.keys)
            notifier.withdraw(gone.map { "auto:\($0)" })
            pendingAuto = stillPending
        }
        postHeadsUp(newly)
    }

    /// One heads-up for one item; one grouped heads-up for many (never a flood).
    private func postHeadsUp(_ items: [(thing: Thing, insight: Insight, limit: TimeInterval, setting: Double)]) {
        guard let first = items.first else { return }
        if items.count == 1 {
            let (t, i, limit, setting) = first
            let why = setting < 0 ? (i.smart.map { " \($0.reason)." } ?? "") : ""
            notifier.postAuto(
                id: "auto:\(t.id)", title: "Closing \(t.title) in 5 minutes",
                body: "\(i.usage.text.capitalizedFirst), past the \(Format.duration(limit)) limit.\(why) Frees \(Format.bytes(t.memory)).",
                headsUp: true)
            return
        }
        let mem = items.reduce(UInt64(0)) { $0 + $1.thing.memory }
        let names = items.prefix(3).map { "“\($0.thing.title)”" }.joined(separator: ", ")
        let more = items.count > 3 ? " and \(items.count - 3) more" : ""
        let allSessions = items.allSatisfy { if case .claudeSession = $0.thing.kind { return true }; return false }
        let what = allSessions ? "idle Claude sessions" : "idle things"
        notifier.postAuto(
            id: "autobatch:" + items.map(\.thing.id).joined(separator: "|"),
            title: "Closing \(items.count) \(what) in 5 minutes",
            body: "\(names)\(more). Each went unused past its limit. Frees \(Format.bytes(mem)).",
            headsUp: true)
    }

    private var autoDone: [(title: String, bytes: UInt64)] = []
    private var autoDoneFlush: DispatchWorkItem?

    private func autoClose(_ t: Thing, early: Bool) {
        guard let cat = AutoCategory.of(t), let setting = prefs.autoLimit(cat), let i = latest?.insights[t.id],
              let limit = Automation.limit(setting: setting, insight: i) else { return }
        pendingAuto[t.id] = nil
        let key = "auto:\(t.id)"
        let bytes = t.memory
        act(on: t.id, key: key, gate: .automatic(idleLimit: early ? 0 : limit), label: t.title, quiet: true) { [weak self] ok in
            guard let self else { return }
            self.autoLog.insert((Date(), ok ? "Closed \(t.title) (\(Format.bytes(bytes)))" : "Left \(t.title) running"), at: 0)
            if self.autoLog.count > 12 { self.autoLog.removeLast() }
            if ok { self.autoDone.append((t.title, bytes)) }
            // One summary once the batch settles.
            self.autoDoneFlush?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.flushAutoDone() }
            self.autoDoneFlush = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
        }
    }

    private func flushAutoDone() {
        guard !autoDone.isEmpty else { return }
        let total = autoDone.reduce(UInt64(0)) { $0 + $1.bytes }
        let title = autoDone.count == 1 ? "Closed \(autoDone[0].title)" : "Closed \(autoDone.count) idle things"
        let body = (autoDone.count == 1 ? "It went unused past its limit." : autoDone.prefix(3).map { "“\($0.title)”" }.joined(separator: ", ") + (autoDone.count > 3 ? " and \(autoDone.count - 3) more." : "."))
            + " Freed \(Format.bytes(total))."
        notifier.postAuto(id: "autodone:\(Int(Date().timeIntervalSince1970))", title: title, body: body, headsUp: false)
        flash(title + ", freed \(Format.bytes(total)).")
        autoDone = []
    }

    func keepRunning(_ thingID: String, announce: Bool = true) {
        prefs.keepRunning(thingID)
        if let t = latest?.things.first(where: { $0.id == thingID }) { engine.queue.async { [engine] in engine.noteKept(t) } }
        pendingAuto[thingID] = nil
        notifier.withdraw(["auto:\(thingID)"])
        let title = latest?.things.first { $0.id == thingID }?.title ?? "It"
        if announce { flash("\(title) stays running for the next 24 hours.") }
    }

    // MARK: - Snooze, ignore, toast

    func snooze(_ id: String, for seconds: TimeInterval) {
        prefs.snooze(id, until: Date().addingTimeInterval(seconds))
        notifier.withdraw([id])
        suggestions.removeAll { $0.id == id }
    }

    func snoozeUntilTomorrow(_ id: String) {
        let cal = Calendar.current
        let tomorrow = cal.date(bySettingHour: 8, minute: 0, second: 0,
                                of: cal.date(byAdding: .day, value: 1, to: Date())!) ?? Date().addingTimeInterval(86400)
        snooze(id, for: tomorrow.timeIntervalSinceNow)
    }

    func ignore(_ s: Suggestion) {
        prefs.ignore(s.id, label: s.ignoreLabel)
        notifier.withdraw([s.id])
        suggestions.removeAll { $0.id == s.id }
    }

    func flash(_ message: String) {
        guard !message.isEmpty else { return }
        toast = message
        let m = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
            if self?.toast == m { self?.toast = nil }
        }
    }

    func forgetHabits() {
        engine.queue.async { [engine] in engine.forgetHabits() }
        flash("Slop Cleaner forgot what it learned. Smart times start fresh.")
    }

    /// Warm, or a quarter of the CPU busy: explain where the load comes from.
    var showsWhyBusy: Bool { stats.thermal != .nominal || stats.cpuFraction >= 0.25 }

    /// What following every suggestion would free.
    var potentialSavings: (cpu: Double, memory: UInt64) {
        guard let tick = latest else { return (0, 0) }
        var ids = Set<String>()
        for s in suggestions where s.action.isDestructive && s.blockedNote == nil {
            if case .sweep(let list) = s.action { ids.formUnion(list) } else if let id = s.thingID { ids.insert(id) }
        }
        let ts = tick.things.filter { ids.contains($0.id) }
        return (ts.reduce(0) { $0 + $1.cpu }, ts.reduce(0) { $0 + $1.memory })
    }
}

extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

// MARK: - Disk: leftover files, checked every 30 min (10 when space is low), worktrees every 6 h

extension AppState {
    static let diskEvery: TimeInterval = 30 * 60
    static let diskEveryWhenLow: TimeInterval = 10 * 60
    static let worktreesEvery: TimeInterval = 6 * 3600
    static let worktreesEveryWhenLow: TimeInterval = 3600
    static let worktreeScanCPULimit = 0.75

    /// Every beat: free space (a cheap statfs), and a check when one is due.
    fileprivate func diskTick(now: Date = Date()) {
        guard !demo else { return }
        refreshDiskSpace(now: now)
        // Avoid starting large filesystem walks or Gradle while the Mac is saturated.
        guard stats.cpuFraction < 0.90 else { return }
        refreshTimeMachine(now: now)
        runGradleMaintenanceIfDue(now: now)
        if now >= nextDiskScan { scanDisk(worktrees: false) }
        if now >= nextWorktreeScan, stats.cpuFraction < Self.worktreeScanCPULimit { scanWorktrees() }
    }

    private func runGradleMaintenanceIfDue(now: Date) {
        let key = GradleCacheMaintenance.jobID
        guard !running.contains(key), now >= nextGradleMaintenanceCheck,
              GradleCacheMaintenance.isDue(enabled: prefs.isDiskAuto(.gradleCache), space: diskSpace,
                                           lastRun: prefs.lastGradleMaintenance?.at, now: now) else { return }
        running.insert(key)
        nextGradleMaintenanceCheck = now.addingTimeInterval(Self.diskEveryWhenLow)
        diskQueue.async {
            let result = GradleCacheMaintenance.run {
                Preferences.defaultDiskAuto(saved: UserDefaults.standard.stringArray(forKey: "diskAuto"))
                    .contains(LeftoverKind.gradleCache.rawValue)
            }
            DispatchQueue.main.async {
                self.running.remove(key)
                switch result {
                case .completed(let run):
                    self.prefs.recordGradleMaintenance(run)
                    self.gradleMaintenanceNote = nil
                    let measurement = run.recovery.map { $0.result + "." } ?? "Free space could not be measured."
                    ActionRunner.log("DISK Gradle maintenance completed. " + measurement)
                    if let recovery = run.recovery, recovery.freeAfter > recovery.freeBefore {
                        self.autoLog = Array(([(run.at, "Gradle maintenance. " + measurement)] + self.autoLog).prefix(12))
                        self.nextTimeMachineCheck = .distantPast
                    }
                case .deferred(let note):
                    if self.gradleMaintenanceNote != note { ActionRunner.log("DISK " + note) }
                    self.gradleMaintenanceNote = note
                }
                self.refreshDiskSpace()
            }
        }
    }

    private func refreshDiskSpace(now: Date = Date()) {
        guard !demo else { return }
        let previous = diskSpace
        let space = DiskSpace.quick()
        let crossedBuildThreshold = space.total > 0 && space.free < AutoClean.buildCleanupBelow
            && (previous.total == 0 || previous.free >= AutoClean.buildCleanupBelow)
        if crossedBuildThreshold, !diskScanning, now.timeIntervalSince(disk.scannedAt) >= Self.diskEveryWhenLow {
            nextDiskScan = min(nextDiskScan, now)
        }
        if crossedBuildThreshold {
            nextWorktreeScan = min(nextWorktreeScan, now)
        }
        diskReading = (space, now)
        if space != previous { updateSuggestions() }
    }

    private func refreshTimeMachine(now: Date = Date()) {
        guard !timeMachineChecking, now >= nextTimeMachineCheck else { return }
        timeMachineChecking = true
        nextTimeMachineCheck = now.addingTimeInterval(90)
        let recentOnly = timeMachineCheckedAt.map { now.timeIntervalSince($0) < 9 * 60 } ?? false
        timeMachineQueue.async {
            let status = TimeMachineDiskStatus.read()
            let purge = TimeMachinePurge.read(recentOnly: recentOnly)
            DispatchQueue.main.async {
                self.timeMachineChecking = false
                self.timeMachineCheckedAt = now
                self.timeMachine = status
                if let purge, self.lastTimeMachinePurge.map({ purge.at > $0.at }) ?? true {
                    self.lastTimeMachinePurge = purge
                }
                self.updateSuggestions()
            }
        }
    }

    /// Looks for leftovers off the main thread; then clears the kinds you turned on in Automate.
    func scanDisk(worktrees: Bool) {
        if worktrees {
            refreshDiskSpace()
            scanWorktrees()
        }
        guard !diskScanning else { return }
        diskScanning = true
        let now = Date()
        let low = diskSpace.total > 0 && (diskSpace.level >= 1 || diskSpace.free < AutoClean.buildCleanupBelow)
        nextDiskScan = now.addingTimeInterval(low ? Self.diskEveryWhenLow : Self.diskEvery)
        let repos = prefs.worktreeRepos
        diskQueue.async {
            var r = DiskReport()
            r.space = DiskSpace.quick()
            let checkTemporaryBuilds = worktrees || r.space.free < AutoClean.buildCleanupBelow
            let kinds = LeftoverKind.allCases.filter { !$0.isHeavy && (checkTemporaryBuilds || $0 != .temporaryBuild) }
            r.items = DiskScanner(now: now).scan(kinds: kinds)
            if checkTemporaryBuilds {
                let ctx = Worktrees.liveContext(now: now)
                let discovered = Worktrees.discoverRepos(cwds: ctx.cwds, saved: repos)
                r.items += DiskScanner(now: now).androidBuilds(repos: discovered, context: ctx)
            }
            r.scannedAt = Date()
            DispatchQueue.main.async {
                self.diskScanning = false
                r.items += self.disk.items(.finishedWorktrees).filter { FileManager.default.fileExists(atPath: $0.path) }
                r.kept = self.disk.kept
                r.worktreesCheckedAt = self.disk.worktreesCheckedAt
                self.disk = r
                self.refreshDiskSpace()
                self.updateSuggestions()
                self.runDiskAutomation(r, now: Date())
            }
        }
    }

    private func scanWorktrees() {
        guard !worktreeScanning else { return }
        worktreeScanning = true
        let low = diskSpace.total > 0 && diskSpace.free < AutoClean.buildCleanupBelow
        let interval = low ? Self.worktreesEveryWhenLow : Self.worktreesEvery
        nextWorktreeScan = Date().addingTimeInterval(interval)
        let saved = prefs.worktreeRepos
        worktreeQueue.async {
            let context = Worktrees.liveContext()
            let repos = Worktrees.discoverRepos(cwds: context.cwds, saved: saved)
            let result = Worktrees.scan(repos: repos, ctx: context)
            DispatchQueue.main.async {
                let now = Date()
                self.worktreeScanning = false
                if repos != saved { self.prefs.worktreeRepos = repos }
                self.disk.items.removeAll { $0.kind == .finishedWorktrees }
                self.disk.items += result.items.filter { FileManager.default.fileExists(atPath: $0.path) }
                self.disk.kept = result.kept
                self.disk.worktreesCheckedAt = now
                self.refreshDiskSpace()
                self.runWorktreeAutomation(now: now)
                self.updateSuggestions()
            }
        }
    }

    /// Rebuildable kinds that are on: cleared now, oldest first, up to the per-check limit.
    /// Worktrees (if on): announced first, removed at a later check once their heads-up has passed.
    private func runDiskAutomation(_ r: DiskReport, now: Date) {
        let caches = r.items.filter { $0.kind != .finishedWorktrees && prefs.isDiskAuto($0.kind) }
        let other = AutoClean.capped(caches.filter { !$0.kind.isBuildCache })
        if !other.isEmpty { clean(other, key: "disk-auto", automatic: true) }
        if diskSpace.total > 0, diskSpace.free < AutoClean.buildCleanupBelow {
            let builds = caches.filter { $0.kind.isBuildCache }
            if !builds.isEmpty { clean(builds, key: "disk-auto-builds", automatic: true) }
        }

        runWorktreeAutomation(now: now)
    }

    private func runWorktreeAutomation(now: Date) {
        guard prefs.isDiskAuto(.finishedWorktrees), diskSpace.total > 0, diskSpace.free < AutoClean.buildCleanupBelow else {
            if !worktreeDue.isEmpty { worktreeDue = [:] }
            return
        }
        guard !worktreeScanning, stats.cpuFraction < Self.worktreeScanCPULimit else { return }
        let plan = AutoClean.planWorktrees(found: disk.items(.finishedWorktrees), due: worktreeDue,
                                           isKept: { self.prefs.isKeptWorktree($0, now: now) }, now: now)
        worktreeDue = plan.due
        if !plan.announced.isEmpty { postWorktreeHeadsUp(plan.announced) }
        if !plan.ready.isEmpty { clean(plan.ready, key: "disk-auto-worktrees", automatic: true) }
    }

    private func postWorktreeHeadsUp(_ items: [Leftover]) {
        let quiet = prefs.quietHours?.contains(Date()) ?? false
        guard prefs.notificationsOn, !quiet else { return }      // the Automate tab still shows them, with Keep
        let id = "autowt:\(Int(Date().timeIntervalSince1970))"
        wtBatches[id] = items.map(\.path)
        let names = items.prefix(3).map { "“\(($0.path as NSString).lastPathComponent)”" }.joined(separator: ", ")
            + (items.count > 3 ? " and \(items.count - 3) more" : "")
        let bytes = items.reduce(UInt64(0)) { $0 + $1.bytes }
        notifier.postWorktreeHeadsUp(
            id: id, title: "Removing \(items.count) finished worktree\(items.count == 1 ? "" : "s") in 30 minutes",
            body: "\(names). Their commits are pushed. The checkouts contain \(Format.bytes(bytes)) of files and can be brought back.")
    }

    /// From a heads-up notification's "Keep them".
    fileprivate func keepBatch(_ id: String) {
        let paths = wtBatches[id] ?? []
        paths.forEach { keepWorktree($0, announce: false) }
        if !paths.isEmpty { flash("Keeping \(paths.count) worktree\(paths.count == 1 ? "" : "s") for 30 days.") }
    }

    func keepWorktree(_ path: String, announce: Bool = true) {
        prefs.keepWorktree(path)
        worktreeDue[path] = nil
        if announce { flash("Keeping \((path as NSString).lastPathComponent) for 30 days.") }
        updateSuggestions()
    }

    func bringBack(_ r: RemovedWorktree) {
        let key = "bring-back:\(r.id)"
        guard !running.contains(key) else { return }
        running.insert(key)
        diskQueue.async {
            let out = Worktrees.restore(r)
            DispatchQueue.main.async {
                self.running.remove(key)
                if out.ok {
                    self.prefs.forgetRemoved(r)
                    self.prefs.keepWorktree(r.path)          // and don't take it away again
                }
                self.flash(out.message)
            }
        }
    }

    var nextDiskCheck: Date { nextDiskScan }

    func cleanFinishedWorktrees(_ reviewed: [Leftover]) {
        let items = disk.items(.finishedWorktrees).filter { item in
            !prefs.isKeptWorktree(item.path) && reviewed.contains {
                $0.path == item.path && $0.head == item.head && $0.branch == item.branch && $0.repo == item.repo
            }
        }
        clean(items, key: "disk-finished-worktrees", automatic: false)
    }

    func cleanDisk(kinds: [LeftoverKind], key: String) {
        // A generic cleanup button (including a stale notification) never
        // confirms a batch of checkouts. Review those separately in Automate.
        if kinds == [.finishedWorktrees] {
            tab = .automate
            onOpenRequest?()
            return
        }
        clean(disk.items.filter { $0.kind != .finishedWorktrees && kinds.contains($0.kind) }, key: key, automatic: false)
    }

    fileprivate func clean(_ items: [Leftover], key: String, automatic: Bool) {
        guard !running.contains(key) else { return }
        guard !items.isEmpty else {
            if !automatic { flash("Nothing to clean right now.") }
            return
        }
        running.insert(key)
        let onlyWorktrees = items.allSatisfy { $0.kind == .finishedWorktrees }
        let cleanupQueue = onlyWorktrees ? worktreeQueue : diskQueue
        cleanupQueue.async {
            let started = Date()
            let before = DiskSpace.quick()
            var selected = items
            if automatic, onlyWorktrees, (before.total == 0 || before.free >= AutoClean.buildCleanupBelow) {
                selected = []
            }
            if key == "disk-auto-builds" {
                let paths = DiskPaths()
                if before.total > 0, before.free < AutoClean.buildCleanupBelow,
                   let activity = BuildCleanup.activity(paths: paths, now: started) {
                    selected = AutoClean.buildPlan(items.filter { activity.permits($0, paths: paths) }, free: before.free)
                } else {
                    selected = []
                }
            }
            let out = DiskCleaner.remove(selected, stillAllowed: { item in
                // The batch can spend minutes waiting for Git or a build check.
                // Read the latest choices before each removal, off the UI thread.
                let defaults = UserDefaults.standard
                if item.kind == .finishedWorktrees {
                    let keep = defaults.dictionary(forKey: "worktreeKeep")?[item.path] as? Date
                    if let keep, keep > Date() { return false }
                }
                return !automatic || Preferences.defaultDiskAuto(saved: defaults.stringArray(forKey: "diskAuto"))
                    .contains(item.kind.rawValue)
            })
            let finished = Date()
            let after = DiskSpace.quick()
            let recovery = DiskRecovery(startedAt: started, finishedAt: finished, filesRemoved: out.bytes,
                                        before: before, after: after)
            DispatchQueue.main.async {
                self.running.remove(key)
                // Removed ones are gone; refused ones changed since the check, so they wait for the next one.
                let gone = Set(out.removed.map(\.id) + out.refused.map(\.item.id))
                self.disk.items.removeAll { gone.contains($0.id) }
                self.disk.kept += out.refused.filter { $0.item.kind == .finishedWorktrees }
                    .map { KeptWorktree(path: $0.item.path, reason: $0.why) }
                self.refreshDiskSpace()
                if out.bytes > 0 { self.prefs.recordDiskCleaned(bytes: out.bytes) }
                self.prefs.recordRemoved(out.removed)
                for l in out.removed { self.worktreeDue[l.path] = nil }
                let measurement = recovery.map { $0.result + "." } ?? "Physical free space could not be measured."
                if !out.removed.isEmpty {
                    if let recovery { self.prefs.recordDiskRecovery(recovery) }
                    ActionRunner.log("DISK outcome: removed \(out.bytes) bytes of files. \(measurement)")
                    self.nextTimeMachineCheck = .distantPast
                }
                let summary = Self.cleanSummary(out)
                if automatic {
                    guard !out.removed.isEmpty else { return }
                    self.autoLog.insert((finished, "Removed \(DiskSpace.formatted(out.bytes)) of files. " + measurement), at: 0)
                    if self.autoLog.count > 12 { self.autoLog.removeLast() }
                    let quiet = self.prefs.quietHours?.contains(Date()) ?? false
                    if out.bytes >= 1_073_741_824, self.prefs.notificationsOn, !quiet {
                        self.notifier.postAuto(id: "autodone:disk-\(Int(Date().timeIntervalSince1970))",
                                               title: "Removed \(DiskSpace.formatted(out.bytes)) of leftover files",
                                               body: measurement + " " + summary, headsUp: false)
                    }
                } else if out.removed.isEmpty {
                    self.flash("Nothing was removed: " + (out.refused.first.map { $0.why } ?? "it had already gone."))
                } else {
                    let left = out.refused.count
                    self.flash("Removed \(DiskSpace.formatted(out.bytes)) of files. " + measurement
                               + (left > 0 ? " Skipped \(left) item\(left == 1 ? "" : "s")." : ""))
                }
                self.updateSuggestions()
            }
        }
    }

    func deleteSnapshots(key: String) {
        guard !running.contains(key) else { return }
        running.insert(key)
        diskQueue.async {
            let started = Date()
            let before = DiskSpace.quick()
            let r = DiskCleaner.deleteLocalSnapshots()
            let after = DiskSpace.quick()
            let recovery = DiskRecovery(startedAt: started, finishedAt: Date(), filesRemoved: nil, before: before, after: after)
            DispatchQueue.main.async {
                self.running.remove(key)
                self.refreshDiskSpace()
                if r.removed > 0, let recovery {
                    self.prefs.recordDiskRecovery(recovery)
                    self.flash(r.message + " " + recovery.result + ".")
                } else {
                    self.flash(r.message)
                }
                self.nextTimeMachineCheck = .distantPast
                self.updateSuggestions()
            }
        }
    }

    /// "Test recordings inside simulators 34 GB, unused Gradle build cache 9 GB."
    static func cleanSummary(_ out: DiskCleaner.Outcome) -> String {
        let parts = LeftoverKind.allCases.compactMap { k -> String? in
            let done = out.removed.filter { $0.kind == k }
            guard !done.isEmpty else { return nil }
            let n = k == .finishedWorktrees ? " (\(done.count))" : ""
            return "\(k.title.lowercased())\(n) \(Format.bytes(done.reduce(0) { $0 + $1.bytes }))"
        }
        return parts.isEmpty ? "" : parts.joined(separator: ", ").capitalizedFirst + "."
    }

    /// The disk's cards: leftovers that can go, low space with nothing left to clear, and Time Machine snapshots
    /// holding space while the backup drive is away. Pure, so it can be tested.
    /// `auto`: kinds cleared automatically (left off the card while space is fine: they're handled at the next check).
    /// `kept`: worktrees you chose to keep (never on the card).
    static func diskSuggestions(_ report: DiskReport, space: DiskSpace, timeMachine: TimeMachineDiskStatus = .init(),
                                auto: Set<String> = [], kept: Set<String> = []) -> [Suggestion] {
        var r = report
        r.items = r.items.filter { !kept.contains($0.path) && (space.level >= 1 || !auto.contains($0.kind.rawValue)) }
        var out: [Suggestion] = []
        let total = r.totalBytes
        let gb = UInt64(1_073_741_824)
        let freeEvidence = space.total > 0 ? ["\(DiskSpace.formatted(space.free)) physically free"] : []
        if total >= 5 * gb || (space.level >= 1 && total >= gb / 2) {
            let kinds = r.kindsWithItems
            let worktreesOnly = kinds == [.finishedWorktrees]
            let detail = kinds.contains(.finishedWorktrees)
                ? "Review worktrees separately in Automate. File cleanup leaves all worktrees in place."
                : "Slop Cleaner checks each item again before removal and measures free space afterward."
            var s = Suggestion(
                id: "disk-leftovers", thingID: nil,
                severity: space.level >= 2 ? .urgent : (space.level == 1 || total >= 20 * gb) ? .suggest : .info,
                symbol: "internaldrive",
                title: "\(Format.bytes(total)) of leftover files can go",
                detail: detail,
                evidence: freeEvidence + ["\(r.items.count) item\(r.items.count == 1 ? "" : "s")"],
                action: .cleanDisk(kinds: kinds.map(\.rawValue)), actionTitle: worktreesOnly ? "Review worktrees" : "Clean up files",
                notify: space.level >= 1, ignoreLabel: "Leftover files")
            s.items = kinds.map { k in
                let n = r.items(k).count
                return "\(k.title)\(k == .finishedWorktrees ? " (\(n))" : "") · \(Format.bytes(r.bytes(k)))"
            }
            out.append(s)
        } else if space.level >= 1 {
            out.append(Suggestion(
                id: "disk-low", thingID: nil, severity: space.level >= 2 ? .urgent : .suggest, symbol: "internaldrive",
                title: space.level >= 2 ? "Your disk is almost full" : "Disk space is getting low",
                detail: "No eligible files were found on the last check. System Settings → General → Storage shows larger folders and apps.",
                evidence: freeEvidence,
                action: .none, actionTitle: "", notify: true, ignoreLabel: "Low disk warnings"))
        }
        if let snapshots = timeMachine.snapshotDates, !snapshots.isEmpty, timeMachine.backupDriveMissing,
           timeMachine.reclaimable >= 10 * gb, space.level >= 1 || timeMachine.reclaimable >= 50 * gb {
            out.append(Suggestion(
                id: "tm-snapshots", thingID: nil, severity: .info, symbol: "clock.arrow.circlepath",
                title: "Local Time Machine snapshots may retain deleted files",
                detail: "macOS estimates \(DiskSpace.formatted(timeMachine.reclaimable)) reclaimable across this volume. Deleting local snapshots removes those restore points. Check your backup before using this action.",
                evidence: [timeMachine.description, "Backup drive disconnected"],
                action: .deleteSnapshots, actionTitle: "Delete local snapshots", notify: false, ignoreLabel: "Time Machine snapshots"))
        }
        return out
    }
}

// MARK: - Demo data (only for README screenshots: `scripts/snapshot.sh out.png demo`)

extension AppState {
    func loadDemo(tab: PopoverTab) {
        demo = true
        let now = Date()
        func proc(_ pid: Int32, _ name: String, _ path: String, cpu: Double, mem: Double, hours: Double) -> ProcessSnapshot {
            ProcessSnapshot(pid: pid, ppid: 1, uid: getuid(), name: name, path: path, args: [], cwd: nil,
                            startTime: now.addingTimeInterval(-hours * 3600), cpu: cpu, memory: UInt64(mem * 1_073_741_824))
        }
        let browser = ["/Applications/Google Chrome.app", "/Applications/Safari.app"].first { FileManager.default.fileExists(atPath: $0) }
            ?? "/System/Applications/Safari.app"
        let emu = Thing(id: "demo-emu", kind: .androidEmulator(serial: "emulator-5554", avd: "Pixel_8_API_35"),
                        title: "Pixel 8 API 35 emulator", subtitle: "emulator-5554",
                        processes: [proc(4101, "qemu-system-aarch64", "/sdk/qemu", cpu: 1130, mem: 4.2, hours: 44)])
        let web = Thing(id: "demo-web", kind: .app(bundlePath: browser), title: (browser as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: ""),
                        subtitle: "38 processes", processes: [proc(4102, "browser", browser + "/Contents/MacOS/x", cpu: 85, mem: 9.6, hours: 30)])
        let vite = Thing(id: "demo-vite", kind: .devServer, title: "Vite dev server", subtitle: "in web/app",
                         processes: [proc(4103, "node", "/opt/homebrew/bin/node", cpu: 4, mem: 1.4, hours: 75)])
        let session = Thing(id: "demo-session", kind: .claudeSession, title: "Fix the login redirect", subtitle: "Claude Code · ~/projects",
                            processes: [proc(4104, "claude", "/x/claude", cpu: 0, mem: 0.85, hours: 52)])
        let sim = Thing(id: "demo-sim", kind: .iosSimulator(udid: "8F1C2D3E-4A5B-4C6D-8E7F-901234567890", name: "iPhone 17"),
                        title: "iPhone 17", subtitle: "Simulator · 8F1C2D3E",
                        processes: [proc(4105, "launchd_sim", "/x/launchd_sim", cpu: 22, mem: 5.1, hours: 6)])
        func insight(_ text: String, idle: TimeInterval, inUse: Bool = false, verdict: Safety.Verdict = .safe,
                     reasons: [String] = [], effect: String, smart: TimeInterval? = nil, why: String = "") -> Insight {
            var i = Insight(usage: Usage(text: text, idleFor: idle, inUseNow: inUse, exact: true),
                            safety: Safety(verdict: verdict, reasons: reasons, notes: [], effect: effect, action: .none, actionTitle: "Quit"))
            if let smart { i.smart = UsageMemory.Pick(seconds: smart, reason: why, learned: true) }
            return i
        }
        things = [emu, web, sim, vite, session]
        insights = [
            emu.id: insight("Last driven 44 h ago", idle: 44 * 3600, effect: "Saves a snapshot and shuts it down.",
                            smart: 3600, why: "Your breaks with it are usually under 50 min"),
            web.id: insight("In use now", idle: 0, inUse: true, verdict: .blocked, reasons: ["You're using it right now."], effect: ""),
            sim.id: insight("Being driven right now", idle: 0, inUse: true, verdict: .blocked, reasons: ["Something is driving it right now."],
                            effect: "", smart: 2 * 3600, why: "Your breaks with it are usually under 1 h 40 min"),
            vite.id: insight("Last client 2 days 3 h ago", idle: 51 * 3600, effect: "Stops the server.", smart: 3 * 3600,
                             why: "Still learning your habits"),
            session.id: insight("Last activity 2 days 4 h ago", idle: 52 * 3600, effect: "Stops its background process.", smart: 24 * 3600,
                                why: "Sessions get a full day"),
        ]
        thingSeries = [emu.id: (0..<60).map { _ in Double.random(in: 1080...1160) },
                       web.id: (0..<60).map { _ in Double.random(in: 40...120) },
                       sim.id: (0..<60).map { _ in Double.random(in: 10...35) }]
        var s = SystemStats()
        s.cpuFraction = 0.64; s.memoryUsed = UInt64(71 * 1_073_741_824.0); s.swapUsed = UInt64(1.2 * 1_073_741_824.0)
        s.thermal = .fair; s.processCount = 1_842
        stats = s
        systemSeries = (0..<120).map { i in 0.55 + 0.1 * sin(Double(i) / 9) + Double.random(in: -0.03...0.03) }
        lastUpdate = now
        var pile = Suggestion(id: "claude-pile", thingID: nil, severity: .suggest, symbol: "terminal",
                              title: "6 Claude Code sessions haven't been used in over 24 h",
                              detail: "Each keeps a background process holding memory. Stopping them frees 5.3 GB. The sessions stay in the Claude app with all their history, and start again when you open one.",
                              evidence: ["6 of 9 idle", "5.3 GB"], action: .sweep(ids: []), actionTitle: "Stop 6 idle sessions",
                              notify: true, ignoreLabel: "Idle Claude sessions")
        pile.items = ["“Fix the login redirect” · idle 2 days 4 h · 870 MB", "“Write release notes” · idle 2 days 1 h · 910 MB",
                      "“Profile the image cache” · idle 1 day 20 h · 880 MB", "and 3 more"]
        suggestions = [
            Suggestion(id: "idle-emulator:demo", thingID: emu.id, severity: .urgent, symbol: "smartphone",
                       title: "Pixel 8 API 35 emulator is using 11 cores",
                       detail: "Running 44 h. Last driven 44 h ago. Shutting down saves its snapshot.",
                       evidence: ["11.3 cores", "4.2 GB", "up 44 h", "nobody driving"],
                       action: .stopEmulator(serial: "emulator-5554"), actionTitle: "Shut down", notify: true, ignoreLabel: "demo"),
            pile,
            Suggestion(id: "didnt-quit:Preview", thingID: nil, severity: .suggest, symbol: "exclamationmark.bubble",
                       title: "Preview didn't quit",
                       detail: "Slop Cleaner asked it to quit 2 min ago. It's probably waiting on you (unsaved work, a dialog), or it may be stuck. Slop Cleaner never force-quits apps, so it's your call.",
                       evidence: ["asked 2 min ago", "still open"], action: .showApp(pid: 1), actionTitle: "Show it",
                       notify: false, ignoreLabel: "demo"),
            Suggestion(id: "stale:demo", thingID: vite.id, severity: .info, symbol: "server.rack",
                       title: "Vite dev server has been running 3 days 3 h",
                       detail: "Running for 3 days 3 h in web/app. Last client 2 days 3 h ago. Quitting frees 1.4 GB. Started from your terminal (Ghostty): npm run dev.",
                       evidence: ["0.0 cores", "1.4 GB", "up 3 days 3 h"], action: .terminate(pid: 1, start: now),
                       actionTitle: "Quit it", notify: false, ignoreLabel: "demo"),
        ]
        pendingAuto = [vite.id: now.addingTimeInterval(4 * 60)]
        autoLog = [(now.addingTimeInterval(-1800), "Closed 4 idle things (3.9 GB)"),
                   (now.addingTimeInterval(-7200), "Closed iPhone 16 simulator (5.0 GB)")]
        self.tab = tab
        uiQuery = ""
        uiExpanded = tab == .now ? [] : []
    }

    func exitDemo() {
        demo = false
        refresh()
    }
}
