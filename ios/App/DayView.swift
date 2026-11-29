import BraceletCore
import Charts
import SwiftUI

struct DayView: View {
    @Environment(\.conversationSource) private var source
    #if DEBUG
    @State private var daysBack = Int(DebugOptions.value(after: "-daysBack") ?? "") ?? 0
    #else
    @State private var daysBack = 0
    #endif
    @State private var report: DayReport?
    /// Jour auquel `report` correspond : au retour d'un détail, il reste affiché pendant le rechargement.
    @State private var reportDay: Int?
    private var conversations: [Conversation] { report?.conversations ?? [] }
    @State private var opened: Conversation?
    /// Jour passé résumé : la liste complète des conversations est repliée.
    @State private var showAll = false
    @State private var openBlocks: Set<Date> = []
    @State private var deletions = DeletionTracker()
    @State private var deleteErrors: [String: String] = [:]
    /// Change après une suppression confirmée : la journée est redemandée aussitôt.
    @State private var reloads = 0
    private var overview: [OverviewBlock] { daysBack > 0 ? report?.overview ?? [] : [] }
    #if DEBUG
    @State private var autoOpened = false
    @State private var autoExpanded = false
    @State private var autoDeleted = false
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
                    if overview.isEmpty, let report, !report.hours.isEmpty {
                        HourChart(report: report, currentHour: daysBack == 0 ? Calendar.current.component(.hour, from: Date()) : nil)
                            .padding(.bottom, 15)
                    }
                    if let failure = report?.failure {
                        EmptyStateCard(title: "Couldn’t load this day", detail: failure)
                    } else if report == nil {
                        ProgressView().tint(.white).frame(maxWidth: .infinity)
                    } else if conversations.isEmpty && overview.isEmpty {
                        EmptyStateCard(
                            title: source.hasSummaries ? "No conversations this day" : "No summaries yet",
                            detail: source.hasSummaries
                                ? "Nothing to show for this date."
                                : "Conversations aren’t transcribed or summarised in this app yet. Your recordings are listed in Settings.")
                    } else if overview.isEmpty {
                        allConversations
                    } else {
                        overviewList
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
        .task(id: Load(daysBack: daysBack, reloads: reloads)) {
            if reportDay != daysBack {
                deleteErrors = [:]
                showAll = false
                openBlocks = []
                report = nil
                reportDay = daysBack
            }
            // Tant que l'écran est affiché, il se complète au fil des nouveaux textes.
            while !Task.isCancelled {
                let ticket = deletions.ticket()
                let fresh = await source.report(on: day)
                // Un échec ne remplace jamais une journée déjà affichée. Une réponse croisée avec une
                // suppression est ignorée : elle ne doit ni faire réapparaître une carte, ni la retirer
                // avant la confirmation.
                if !Task.isCancelled, report == nil || (deletions.accepts(ticket)
                    && (fresh.failure == nil || report?.failure != nil)) { report = fresh }
                #if DEBUG
                if !autoExpanded, let value = DebugOptions.value(after: "-openBlock"), let index = Int(value),
                   overview.indices.contains(index) {
                    autoExpanded = true
                    openBlocks = [Array(overview.reversed())[index].id]
                }
                if DebugOptions.has("-openConversation"), !autoOpened {
                    autoOpened = true
                    opened = conversations.first { $0.canOpen }
                }
                applyDeleteOptions()
                #endif
                try? await Task.sleep(for: .seconds(report?.failure == nil ? 15 : 3))
            }
        }
    }

    private var allConversations: some View {
        VStack(spacing: 15) {
            // La plus récente en haut.
            ForEach(conversations.sorted { $0.start > $1.start }, id: \.rowKey) { conversation in
                if let target = conversation.deletionTarget {
                    swipeable(target) { row(conversation) }
                } else {
                    row(conversation)
                }
            }
        }
    }

    private func swipeable<Content: View>(_ target: DeletionTarget, @ViewBuilder content: () -> Content) -> some View {
        let key = target.key
        return SwipeToDelete(isDeleting: deletions.isPending(key), error: deleteErrors[key],
                             requestDelete: { delete(target) },  // sans confirmation (récupérable sur le serveur)
                             content: content)
    }

    /// La carte ne disparaît qu'après la réponse du serveur.
    private func delete(_ target: DeletionTarget) {
        let key = target.key
        guard deletions.begin(key) else { return }
        deleteErrors[key] = nil
        Task { @MainActor in
            do {
                _ = try await source.delete(target)
                if let report {
                    withAnimation { self.report = report.removing(report.removal(of: target)) }
                }
                deletions.finish(key)
                reloads += 1
                UIAccessibility.post(notification: .announcement, argument: "Deleted")
            } catch {
                deletions.finish(key)
                deleteErrors[key] = error.localizedDescription
                UIAccessibility.post(notification: .announcement, argument: error.localizedDescription)
            }
        }
    }

    #if DEBUG
    private func applyDeleteOptions() {
        guard DebugOptions.sampleData, !autoDeleted, let value = DebugOptions.value(after: "-deleteNow"),
              let index = Int(value) else { return }
        let targets = overview.isEmpty
            ? conversations.sorted { $0.start > $1.start }.compactMap(\.deletionTarget)
            : overview.reversed().map(\.deletionTarget)
        guard targets.indices.contains(index) else { return }
        autoDeleted = true
        delete(targets[index])
    }
    #endif

    /// Les blocs de la nuit en cartes courtes, le plus récent en haut : au moins trois tiennent à l'écran.
    private var overviewList: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(overview.reversed())) { block in
                swipeable(block.deletionTarget) { blockCard(block) }
            }
            if !conversations.isEmpty {
                Button { showAll.toggle() } label: {
                    Text(showAll ? "Hide all conversations" : "All conversations (\(conversations.count)) ›")
                        .textStyle(15, .bold, Theme.accent)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showAll { allConversations }
            }
        }
    }

    private func blockCard(_ block: OverviewBlock) -> some View {
        let isOpen = openBlocks.contains(block.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button { openBlocks.formSymmetricDifference([block.id]) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("\(block.period) · \(Formats.time.string(from: block.start)) – \(Formats.time.string(from: block.end))")
                            .textStyle(12.5, .regular, Theme.textMuted)
                        Spacer(minLength: 6)
                        if !block.tasks.isEmpty {
                            Text("\(block.tasks.count) to do").textStyle(12.5, .bold, Theme.orange)
                        }
                    }
                    Text(verbatim: block.title).textStyle(16, .bold).lineLimit(isOpen ? nil : 1)
                    if !isOpen {
                        Text(verbatim: block.recap).textStyle(14, .regular, Theme.textSoft).lineLimit(2)
                    }
                    HStack(spacing: 8) {
                        Text(isOpen ? "Show less" : "Show more ›").textStyle(13, .bold, Theme.accent)
                            .layoutPriority(1)
                        Spacer(minLength: 0)
                        // Sur la même ligne : la carte ne grandit pas.
                        if !block.people.isEmpty {
                            (Text(Image(systemName: "phone.fill")) + Text(verbatim: "  " + peopleSummary(block.people)))
                                .textStyle(12.5, .regular, Theme.textSoft)
                                .lineLimit(1)
                                .accessibilityLabel("Calls with \(block.people.joined(separator: ", "))")
                        }
                    }
                    .padding(.top, 1)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isOpen {
                if block.points.isEmpty {
                    details(block).padding(.top, 10)
                } else {
                    CondensedBlockView(block: block) { opened = $0 }.padding(.top, 11)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .card(radius: 16)
    }

    /// Ancien serveur, sans « points » : tout est affiché d'un coup.
    private func details(_ block: OverviewBlock) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SubjectsView(block: block)
            if !block.context.isEmpty {
                BlockContextView(links: block.context)
            }
            if !block.tasks.isEmpty {
                Text("To do").textStyle(14, .bold, Theme.orange).padding(.top, 4)
                ForEach(block.tasks.indices, id: \.self) { index in
                    BulletRow(mark: "☐", text: block.tasks[index])
                }
            }
            if !block.conversations.isEmpty {
                Text("Conversations").textStyle(14, .bold).padding(.top, 4)
                BlockConversationList(conversations: block.conversations) { opened = $0 }
            }
        }
    }

    private func peopleSummary(_ people: [String]) -> String {
        let shown = people.prefix(2).joined(separator: ", ")
        return people.count > 2 ? "\(shown) +\(people.count - 2)" : shown
    }

    private var subtitle: String {
        guard source.hasSummaries else { return "Summaries not available yet" }
        if !overview.isEmpty { return "Overview · \(overview.count) block\(overview.count == 1 ? "" : "s")" }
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

/// Ce qui relance le chargement de la journée.
private struct Load: Equatable {
    let daysBack: Int
    let reloads: Int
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
            guard conversation.detail == nil, loaded == nil, conversation.hasRemoteDetail,
                  let id = conversation.remoteID else { return }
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
