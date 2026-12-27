import AppKit
import SwiftUI

/// Automate → Leftover files. Two switches: caches that rebuild themselves (cleared at each check, on by default),
/// and finished git worktrees (off until you turn it on; 30-minute heads-up, Keep, and Bring back).
struct DiskAutoSection: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                SectionTitle("Leftover files")
                if state.diskScanning {
                    ProgressView().controlSize(.mini)
                    Text("Checking caches…").font(.caption).foregroundStyle(.secondary)
                } else if state.worktreeScanning {
                    ProgressView().controlSize(.mini)
                    Text("Checking worktrees…").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("Check now") { state.scanDisk(worktrees: true) }
                        .buttonStyle(.borderless).font(.caption)
                        .help("Look for leftovers now, worktrees included. Nothing is removed without its rules.")
                }
            }
            DiskStatusLine()
            DiskRecoveryView()
            CachesCard()
            WorktreesCard()
            Text("Slop Cleaner rechecks activity and file safety before removal. Worktree cleanup also verifies that the commit is published.")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Scan timing and the size of files removed this week.
struct DiskStatusLine: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var prefs: Preferences

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var text: String {
        var parts: [String] = []
        if state.disk.scannedAt == .distantPast {
            parts.append("First check in a moment")
        } else {
            parts.append("Checked \(state.disk.scannedAt.formatted(date: .omitted, time: .shortened))")
            let next = state.nextDiskCheck.timeIntervalSinceNow
            parts.append(next <= 60 ? "next check in a minute" : "next in \(Format.duration(next))")
        }
        let week = prefs.diskCleanedThisWeek()
        if week >= 1_048_576 { parts.append("\(DiskSpace.formatted(week)) of files removed this week") }
        return parts.joined(separator: " · ")
    }
}

struct DiskRecoveryView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var prefs: Preferences

    var body: some View {
        let recovery = prefs.lastDiskRecovery
        let timeMachine = state.timeMachine
        let purge = state.lastTimeMachinePurge
        if recovery != nil || timeMachine.snapshotDates != nil || purge != nil {
            VStack(alignment: .leading, spacing: 6) {
                if let recovery {
                    let when = recovery.finishedAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
                    let title = recovery.filesRemoved == nil ? "Last manual snapshot cleanup" : "Last disk cleanup"
                    Text("\(title) · \(when)").font(.caption.weight(.semibold))
                    if let removed = recovery.filesRemoved {
                        Text("Removed \(DiskSpace.formatted(removed)) of files.")
                    }
                    Text("\(recovery.result) during cleanup.")
                        .help("Measured on the Data volume immediately before and after. Other apps can change the reading.")
                    let now = Date()
                    let latest = state.diskSpace.free
                    if state.diskSpace.total > 0, now.timeIntervalSince(recovery.finishedAt) < 30 * 60,
                       abs(Int64(latest) - Int64(recovery.freeAfter)) >= 250_000_000 {
                        Text("\(DiskRecovery.change(from: recovery.freeBefore, to: latest)) since cleanup started.")
                    }
                }
                Text(timeMachine.description)
                    .fontWeight(.medium)
                if let dates = timeMachine.snapshotDates, !dates.isEmpty {
                    if let recovery, recovery.filesRemoved != nil, timeMachine.predates(recovery.startedAt) {
                        Text("Snapshots taken before the cleanup may still hold deleted files.")
                    } else {
                        Text("Local snapshots can retain deleted files.")
                    }
                    if timeMachine.reclaimable >= 1_000_000_000 {
                        Text("macOS estimates \(DiskSpace.formatted(timeMachine.reclaimable)) reclaimable across this volume.")
                    }
                }
                if let purge {
                    let when = purge.at.formatted(.dateTime.month(.abbreviated).day().hour().minute())
                    Text("Last automatic Time Machine purge · \(when)").fontWeight(.medium)
                    Text("Free space went from \(DiskSpace.formatted(purge.freeBefore)) to \(DiskSpace.formatted(purge.freeAfter)) during that purge.")
                        .help("macOS reported these free-space readings. A purge can remove multiple snapshots.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.45)))
        }
    }
}

/// A rounded card with an icon, a title, a line of explanation and a switch, like the other Automate rules.
struct DiskCard<Content: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @Binding var isOn: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.07))
                    Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                }
                .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.callout.weight(.medium))
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 6)
                Toggle("", isOn: $isOn).toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            VStack(alignment: .leading, spacing: 5) { content }.padding(.leading, 36)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.45)))
    }
}

/// One switch for all cache kinds, a checkbox each, and what each holds right now.
struct CachesCard: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var prefs: Preferences

    var body: some View {
        let kinds = LeftoverKind.rebuildableKinds
        let anyOn = Binding(get: { kinds.contains(where: prefs.isDiskAuto) },
                            set: { on in kinds.forEach { prefs.setDiskAuto($0, on) } })
        DiskCard(symbol: "sparkles", title: "Clear caches and build leftovers",
                 detail: "Below \(DiskSpace.formatted(AutoClean.buildCleanupBelow)) free, Slop Cleaner removes up to \(DiskSpace.formatted(AutoClean.buildBytesPerRun)) of verified build files per check.",
                 isOn: anyOn) {
            ForEach(kinds) { k in
                HStack(spacing: 6) {
                    Toggle(isOn: Binding(get: { prefs.isDiskAuto(k) }, set: { prefs.setDiskAuto(k, $0) })) {
                        Text(k.title).font(.caption)
                    }
                    .toggleStyle(.checkbox).controlSize(.small)
                    .help(k.detail)
                    Spacer()
                    let b = state.disk.bytes(k)
                    Text(b > 0 ? Format.bytes(b) : "–").font(.caption).monospacedDigit()
                        .foregroundStyle(b > 0 ? .primary : .tertiary)
                        .help(b > 0 ? "Found on the last check" : "Nothing to clear right now")
                }
            }
            if prefs.isDiskAuto(.gradleCache) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Gradle also expires generated caches after \(GradleCacheMaintenance.createdResourceIdleDays) idle days. This runs at most every six hours and waits for active builds to finish.")
                    if state.running.contains(GradleCacheMaintenance.jobID) {
                        Text("Checking Gradle caches…")
                    } else if let note = state.gradleMaintenanceNote {
                        Text(note)
                    }
                    if let last = prefs.lastGradleMaintenance {
                        let when = last.at.formatted(.dateTime.month(.abbreviated).day().hour().minute())
                        Text("Last Gradle maintenance · \(when)")
                        if let recovery = last.recovery { Text(recovery.result + ".") }
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Finished worktrees: what's ready, what's about to go (with Keep), why the rest are kept, and Bring back.
struct WorktreesCard: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var prefs: Preferences
    @State private var showKept = false
    @State private var showAll = false
    @State private var confirmRemoval = false
    @State private var reviewed: [Leftover] = []

    var body: some View {
        let on = Binding(get: { prefs.isDiskAuto(.finishedWorktrees) }, set: { prefs.setDiskAuto(.finishedWorktrees, $0) })
        let all = state.disk.items(.finishedWorktrees)
        let ready = all.filter { !prefs.isKeptWorktree($0.path) }
        let keptByYou = all.filter { prefs.isKeptWorktree($0.path) }
        let recent = prefs.removedWorktrees.filter { $0.at > Date().addingTimeInterval(-7 * 86400) }

        DiskCard(symbol: "arrow.triangle.branch", title: "Remove finished git worktrees",
                 detail: "Automatic cleanup runs below \(DiskSpace.formatted(AutoClean.buildCleanupBelow)) free, with a 30-minute heads-up and up to \(AutoClean.maxWorktreesPerRun) removals per check. You can bring back the Git checkout.",
                 isOn: on) {
            if state.disk.worktreesCheckedAt == nil {
                Text(state.worktreeScanning ? "Checking worktrees…" : "Worktrees haven't been checked yet.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if ready.isEmpty {
                Text("Nothing finished right now.").font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    let bytes = ready.reduce(UInt64(0)) { $0 + $1.bytes }
                    Text("\(ready.count) finished · \(Format.bytes(bytes))").font(.caption.weight(.medium))
                    Spacer()
                    if on.wrappedValue, let first = state.worktreeDue.values.min() {
                        Text(first <= Date() ? "Removing at the next check" : "Removing at \(first.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                ForEach(showAll ? ready : Array(ready.prefix(6))) { l in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text((l.path as NSString).lastPathComponent).font(.caption)
                                .lineLimit(1).truncationMode(.middle)
                            Text("\(l.note) · \(Format.bytes(l.bytes))").font(.caption2).foregroundStyle(.tertiary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .help(l.path)
                        Spacer()
                        Button("Keep") { state.keepWorktree(l.path) }
                            .buttonStyle(.borderless).font(.caption)
                            .help("Never remove this one for the next 30 days")
                    }
                }
                if ready.count > 6 {
                    Button(showAll ? "Show fewer worktrees" : "Show all \(ready.count) worktrees") { showAll.toggle() }
                        .buttonStyle(.borderless).font(.caption)
                }
                if ready.count <= 6 || showAll {
                    Button("Remove \(ready.count) reviewed worktree\(ready.count == 1 ? "" : "s")") {
                        reviewed = ready
                        confirmRemoval = true
                    }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(state.worktreeScanning || state.running.contains("disk-finished-worktrees"))
                }
                if on.wrappedValue && ready.count > 1 {
                    Button("Keep all \(ready.count)") { ready.forEach { state.keepWorktree($0.path, announce: false) } }
                        .buttonStyle(.borderless).font(.caption)
                }
            }

            let keptCount = state.disk.kept.count + keptByYou.count
            if keptCount > 0 {
                DisclosureGroup(isExpanded: $showKept) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Self.reasons(state.disk.kept, keptByYou: keptByYou.count), id: \.reason) { r in
                            HStack(alignment: .firstTextBaseline) {
                                Text("\(r.count)").font(.caption2).monospacedDigit().frame(width: 26, alignment: .trailing)
                                Text(r.reason).font(.caption2).fixedSize(horizontal: false, vertical: true)
                            }
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 2)
                } label: {
                    Text("Keeping \(keptCount) other\(keptCount == 1 ? "" : "s") (why)").font(.caption).foregroundStyle(.secondary)
                }
            }

            if !recent.isEmpty {
                Text("Removed recently").font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.top, 2)
                ForEach(recent.prefix(5)) { r in
                    HStack(spacing: 6) {
                        Text("\(r.name) · \(Format.ago(Date().timeIntervalSince(r.at)))").font(.caption2)
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            .help(r.path)
                        Spacer()
                        if state.running.contains("bring-back:\(r.id)") {
                            ProgressView().controlSize(.mini)
                        } else {
                            Button("Bring back") { state.bringBack(r) }
                                .buttonStyle(.borderless).font(.caption)
                                .help("Re-create it at the same place, on its branch (node_modules and builds need redoing)")
                        }
                    }
                }
            }
        }
        .alert("Remove \(reviewed.count) finished worktrees?", isPresented: $confirmRemoval) {
            Button("Remove worktrees", role: .destructive) { state.cleanFinishedWorktrees(reviewed) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Slop Cleaner checks each reviewed worktree again before removing it. You can bring back the Git checkout. Generated files are rebuilt as needed.")
        }
    }

    /// Reasons, most common first: "60 · it has changes that aren't committed".
    static func reasons(_ kept: [KeptWorktree], keptByYou: Int) -> [(reason: String, count: Int)] {
        var counts = Dictionary(grouping: kept, by: { r -> String in
            r.reason.hasPrefix("it has ") && r.reason.hasSuffix("which isn't in git") ? "it has files that aren't in git" : r.reason
        }).mapValues(\.count)
        if keptByYou > 0 { counts["you chose to keep it", default: 0] += keptByYou }
        return counts.map { (reason: $0.key.trimmingCharacters(in: CharacterSet(charactersIn: ".")).capitalizedFirst, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.reason < $1.reason }
    }
}
