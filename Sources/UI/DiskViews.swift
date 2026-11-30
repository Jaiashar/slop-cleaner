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
                    Text("Checking…").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("Check now") { state.scanDisk(worktrees: true) }
                        .buttonStyle(.borderless).font(.caption)
                        .help("Look for leftovers now, worktrees included. Nothing is removed without its rules.")
                }
            }
            DiskStatusLine()
            CachesCard()
            WorktreesCard()
            Text("Never touched: anything outside these exact folders, anything in use or used in the last day, and worktrees with work that isn't committed, pushed and merged. Every removal is checked again right before and logged.")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "Checked 3:42 PM · next check in 24 min · 12 GB cleared this week"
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
        if week >= 1_048_576 { parts.append("\(Format.bytes(week)) cleared this week") }
        return parts.joined(separator: " · ")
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

/// The five rebuildable kinds: one switch for all, a checkbox each, and what each holds right now.
struct CachesCard: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var prefs: Preferences

    var body: some View {
        let kinds = LeftoverKind.rebuildableKinds
        let anyOn = Binding(get: { kinds.contains(where: prefs.isDiskAuto) },
                            set: { on in kinds.forEach { prefs.setDiskAuto($0, on) } })
        DiskCard(symbol: "sparkles", title: "Clear caches and build leftovers",
                 detail: "Test recordings, build caches, temp files and update downloads that rebuild themselves when needed. Cleared at each check without asking.",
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
                        .help(b > 0 ? "Ready to clear now" : "Nothing to clear right now")
                }
            }
        }
    }
}

/// Finished worktrees: what's ready, what's about to go (with Keep), why the rest are kept, and Bring back.
struct WorktreesCard: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var prefs: Preferences
    @State private var showKept = false

    var body: some View {
        let on = Binding(get: { prefs.isDiskAuto(.finishedWorktrees) }, set: { prefs.setDiskAuto(.finishedWorktrees, $0) })
        let all = state.disk.items(.finishedWorktrees)
        let ready = all.filter { !prefs.isKeptWorktree($0.path) }
        let keptByYou = all.filter { prefs.isKeptWorktree($0.path) }
        let recent = prefs.removedWorktrees.filter { $0.at > Date().addingTimeInterval(-7 * 86400) }

        DiskCard(symbol: "arrow.triangle.branch", title: "Remove finished git worktrees",
                 detail: "Only when the work is committed, pushed and merged, and everything else in it rebuilds itself. A 30-minute heads-up first, at most \(AutoClean.maxWorktreesPerRun) per check, and you can bring any back.",
                 isOn: on) {
            if state.disk.worktreesCheckedAt == nil {
                Text(state.diskScanning ? "Checking worktrees…" : "Worktrees haven't been checked yet.")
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
                ForEach(ready.prefix(6)) { l in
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
                    Text("and \(ready.count - 6) more").font(.caption2).foregroundStyle(.tertiary)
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
