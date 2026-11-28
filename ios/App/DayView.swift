import Charts
import SwiftUI

struct DayView: View {
    @Environment(\.conversationSource) private var source
    @State private var daysBack = 0
    @State private var report: DayReport?
    /// Jour auquel `report` correspond : au retour d'un détail, il reste affiché pendant le rechargement.
    @State private var reportDay: Int?
    private var conversations: [Conversation] { report?.conversations ?? [] }
    @State private var opened: Conversation?
    #if DEBUG
    @State private var autoOpened = false
    #endif

    private var day: Date {
        Calendar.current.date(byAdding: .day, value: -daysBack, to: source.today) ?? source.today
    }

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Day")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    dateBar
                    Text(subtitle)
                        .textStyle(13, .regular, Theme.textMuted)
                        .padding(.top, 14)
                        .padding(.bottom, 13)
                    if let report, !report.hours.isEmpty {
                        HourChart(report: report, currentHour: daysBack == 0 ? Calendar.current.component(.hour, from: Date()) : nil)
                            .padding(.bottom, 15)
                    }
                    if let failure = report?.failure {
                        EmptyStateCard(title: "Couldn’t load this day", detail: failure)
                    } else if report == nil {
                        ProgressView().tint(.white).frame(maxWidth: .infinity)
                    } else if conversations.isEmpty {
                        EmptyStateCard(
                            title: source.hasSummaries ? "No conversations this day" : "No summaries yet",
                            detail: source.hasSummaries
                                ? "Nothing to show for this date."
                                : "Conversations aren’t transcribed or summarised in this app yet. Your recordings are listed in Settings.")
                    } else {
                        VStack(spacing: 15) {
                            // La plus récente en haut.
                            ForEach(conversations.sorted { $0.start > $1.start }, content: row)
                        }
                    }
                }
                .padding(.horizontal, Theme.margin)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
        }
        .background(Theme.background)
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(item: $opened) { ConversationDetailView(conversation: $0) }
        .task(id: daysBack) {
            if reportDay != daysBack {
                report = nil
                reportDay = daysBack
            }
            // Tant que l'écran est affiché, il se complète au fil des nouveaux textes.
            while !Task.isCancelled {
                let fresh = await source.report(on: day)
                // Un échec ne remplace jamais une journée déjà affichée.
                if !Task.isCancelled, fresh.failure == nil || report == nil || report?.failure != nil { report = fresh }
                #if DEBUG
                if DebugOptions.has("-openConversation"), !autoOpened {
                    autoOpened = true
                    opened = conversations.first { $0.canOpen }
                }
                #endif
                try? await Task.sleep(for: .seconds(report?.failure == nil ? 15 : 3))
            }
        }
    }

    private var subtitle: String {
        guard source.hasSummaries else { return "Summaries not available yet" }
        let count = "\(conversations.count) conversation\(conversations.count == 1 ? "" : "s")"
        return source.note.map { "\(count) · \($0)" } ?? count
    }

    private var dateBar: some View {
        HStack {
            ArrowButton(symbol: "‹", label: "Previous day") { daysBack += 1 }
            Spacer()
            Text(Formats.dayTitle(day, today: source.today))
                .textStyle(16, .bold)
                .multilineTextAlignment(.center)
            Spacer()
            ArrowButton(symbol: "›", label: "Next day") { daysBack -= 1 }
                // The mockup keeps both circles identical; today simply has no next day.
                .disabled(daysBack == 0)
        }
    }

    @ViewBuilder private func row(_ conversation: Conversation) -> some View {
        let canOpen = conversation.canOpen
        Button { opened = conversation } label: {
            HStack(alignment: .top, spacing: 8) {
                Text(Formats.time.string(from: conversation.start))
                    .textStyle(13, .regular, Theme.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: 48, alignment: .leading)
                    .padding(.top, 14)
                VStack(alignment: .leading, spacing: 0) {
                    Text(conversation.title).textStyle(16, .bold)
                    Text(conversation.summary)
                        .textStyle(14, .regular, Theme.textSoft)
                        .lineSpacing(2.5)
                        .padding(.top, 8)
                    Text(meta(conversation, canOpen: canOpen))
                        .textStyle(12.5, .regular, Theme.textMuted)
                        .padding(.top, 8)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
                .card()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(canOpen)
        .accessibilityRemoveTraits(canOpen ? [] : .isButton)
    }

    private func meta(_ conversation: Conversation, canOpen: Bool) -> String {
        let base = "\(conversation.minutes) min · \(conversation.languages.joined(separator: ", "))"
        return canOpen ? "\(base) · Open ›" : base
    }
}

/// Minutes de parole par heure : transcrites, et reçues mais pas encore transcrites.
private struct HourChart: View {
    let report: DayReport
    let currentHour: Int?

    private var status: String {
        var parts: [String] = []
        if let until = report.transcribedUntil { parts.append("Transcribed up to \(Formats.time.string(from: until))") }
        parts.append(report.waitingSeconds >= 1 ? "\(formatDuration(report.waitingSeconds)) waiting" : "nothing waiting")
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Chart {
                if let currentHour {
                    RectangleMark(xStart: .value("Now", Double(currentHour) - 0.5), xEnd: .value("Now", Double(currentHour) + 0.5))
                        .foregroundStyle(Color.white.opacity(0.08))
                }
                ForEach(report.hours) { h in
                    BarMark(x: .value("Hour", h.hour), y: .value("Minutes", h.transcribedSeconds / 60), width: 8)
                        .foregroundStyle(by: .value("State", "Transcribed"))
                    BarMark(x: .value("Hour", h.hour), y: .value("Minutes", h.waitingSeconds / 60), width: 8)
                        .foregroundStyle(by: .value("State", "Waiting"))
                }
            }
            .chartForegroundStyleScale(["Transcribed": Theme.accent, "Waiting": Theme.orange])
            .chartXScale(domain: -0.5...23.5)
            .chartXAxis {
                AxisMarks(values: [0, 6, 12, 18, 23]) { value in
                    AxisGridLine().foregroundStyle(Theme.line)
                    AxisValueLabel { if let h = value.as(Int.self) { Text("\(h)h") } }
                }
            }
            .chartYAxisLabel("min of speech")
            .frame(height: 140)
            Text(status).textStyle(12.5, .regular, Theme.textMuted)
        }
        .padding(14)
        .card()
    }
}

private struct ArrowButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(symbol)
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(Theme.text)
                .frame(width: 44, height: 44)
                .background(Theme.card, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct ConversationDetailView: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var uploader: Uploader
    @Environment(\.dismiss) private var dismiss
    let conversation: Conversation
    @State private var done: Set<Int> = []
    @Environment(\.conversationSource) private var source
    @State private var loaded: ConversationDetail?
    @State private var loadError: String?
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { dismiss() } label: {
                    Text("‹ Day")
                        .textStyle(16, .regular, Theme.accent)
                        .frame(minWidth: 60, minHeight: 40, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Back to Day")
                Spacer()
                // The mockup has no dot here; it only appears while a recording session exists.
                if BraceletStatus.current(bracelet, uploader).intent != .stopped {
                    RecordingIndicator()
                }
            }
            .padding(.leading, 24)
            .padding(.trailing, Theme.margin)
            .padding(.top, 0)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(conversation.title)
                        .textStyle(28, .bold)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(Formats.time.string(from: conversation.start)) · \(conversation.minutes) min")
                        .textStyle(13, .regular, Theme.textMuted)
                        .padding(.top, 2)
                    if let detail = conversation.detail ?? loaded {
                        content(detail)
                    } else if let loadError {
                        Text("Couldn’t load this conversation. \(loadError)").textStyle(15, .regular, Theme.textSoft).padding(.top, 20)
                        Button("Try again") { attempt += 1 }
                            .textStyle(16, .bold, Theme.accent)
                            .frame(minHeight: 44)
                    } else {
                        ProgressView().tint(.white).padding(.top, 24)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 19)
                .padding(.bottom, 16)
            }
        }
        .background(Theme.background)
        .toolbar(.hidden, for: .navigationBar)
        .task(id: attempt) {
            guard conversation.detail == nil, loaded == nil, let id = conversation.remoteID else { return }
            loadError = nil
            for tryNumber in 1...3 {
                do {
                    loaded = try await source.detail(id: id)
                    return
                } catch {
                    NSLog("mnemo detail error (try %d): %@", tryNumber, String(describing: error))
                    if Task.isCancelled { return } // l'écran se ferme ou se recrée : ce n'est pas un échec
                    if tryNumber == 3 { loadError = error.localizedDescription }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        // The system back button is hidden, so restore the swipe from the left edge.
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
            if value.startLocation.x < 30, value.translation.width > 80 { dismiss() }
        })
    }

    private func content(_ detail: ConversationDetail) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(inlineMarkdown(detail.summary))
                .textStyle(19)
                .lineSpacing(4)
                .padding(.top, 25)
                .padding(.bottom, 17)
            ForEach(detail.tasks.indices, id: \.self) { index in
                Button {
                    done.formSymmetricDifference([index])
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: done.contains(index) ? "checkmark.square" : "square")
                            .font(.system(size: 12, weight: .medium))
                        Text(detail.tasks[index]).textStyle(16)
                    }
                    .foregroundStyle(Theme.text)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(done.contains(index) ? .isSelected : [])
            }
            Theme.line.frame(height: 1)
                .padding(.top, 11)
                .padding(.bottom, 20)
            VStack(alignment: .leading, spacing: 16) {
                ForEach(detail.excerpts, id: \.self) { excerpt in
                    Text(excerpt).textStyle(15, .regular, Theme.textSoft).lineSpacing(3)
                }
            }
        }
    }
}
