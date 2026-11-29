import BraceletCore
import SwiftUI

/// Bandeau discret au-dessus des onglets, présent seulement quand quelque chose ne va pas.
struct HealthBanner: View {
    let problems: [HealthReport.Problem]
    let open: () -> Void

    var body: some View {
        if let first = problems.first {
            Button(action: open) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(Theme.redBright)
                        .accessibilityHidden(true)
                    Text(first.message)
                        .textStyle(13, .regular, Theme.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    if problems.count > 1 {
                        Text("+\(problems.count - 1)").textStyle(13, .bold, Theme.redBright)
                    }
                    Text("›").textStyle(17, .regular, Theme.textMuted).accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(Theme.red.opacity(0.22), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, Theme.margin)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Synchronisation details")
        }
    }
}

/// Settings > Synchronisation : les problèmes en cours et les dernières réussites.
struct HealthView: View {
    @ObservedObject private var health = HealthMonitor.shared

    var body: some View {
        List {
            if !health.problems.isEmpty {
                Section("Problems") {
                    ForEach(health.problems) { problem in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(problem.message).foregroundStyle(Theme.redBright)
                            if let since = problem.since {
                                Text("Since \(when(since))").font(.footnote).foregroundStyle(Theme.textMuted)
                            }
                        }
                    }
                }
                .listRowBackground(Theme.card)
            }
            Section("Last successes") {
                row("Mac export", health.state.report?.lastExport)
                row("Audio received", health.state.report?.lastSegment)
                row("Transcription", health.state.report?.lastTranscription)
                row("Summaries started", health.state.report?.lastOverview)
            }
            .listRowBackground(Theme.card)
            if let sources = health.state.report?.sources, !sources.isEmpty {
                Section {
                    ForEach(sources.keys.sorted(), id: \.self) { name in
                        row(name.replacingOccurrences(of: "_", with: " "), sources[name])
                    }
                } header: {
                    Text("Latest data seen by the Mac")
                } footer: {
                    Text("For information: a source with nothing new is not an error.")
                }
                .listRowBackground(Theme.card)
            }
            Section {
                row("Last server check", health.state.report?.checkedAt)
            } footer: {
                Text("While the app is closed, no alert is guaranteed: the server sends no notifications, and iOS alone decides when the app may check in the background.")
            }
            .listRowBackground(Theme.card)
        }
        .darkList(title: "Synchronisation")
        .refreshable { await health.refresh() }
        .task { await health.refresh() }
    }

    private func row(_ label: String, _ date: Date?) -> some View {
        LabeledContent(label, value: date.map(when) ?? "—")
    }

    private func when(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? Formats.time.string(from: date)
            : "\(Formats.day.string(from: date)) · \(Formats.time.string(from: date))"
    }
}
