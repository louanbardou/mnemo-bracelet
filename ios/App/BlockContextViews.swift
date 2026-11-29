import BraceletCore
import SwiftUI

// Les recoupements d'un bloc de la vue d'ensemble. Tous les textes sont non fiables : `Text(verbatim:)`
// ou `String` seulement, jamais de Markdown ni de lien.

/// La carte ouverte, tenant à peu près sur un écran : les points, 3 tâches, puis le reste replié.
struct CondensedBlockView: View {
    let block: OverviewBlock
    let openConversation: (Conversation) -> Void
    private static let shownTasks = 3
    @State private var openPoints: Set<Int>
    @State private var allTasks = false
    @State private var showDetail: Bool
    @State private var showConversations = false

    init(block: OverviewBlock, openConversation: @escaping (Conversation) -> Void) {
        self.block = block
        self.openConversation = openConversation
        var points: Set<Int> = []
        var detail = false
        #if DEBUG
        if DebugOptions.has("-openPoint"), let first = block.points.firstIndex(where: { !$0.links.isEmpty }) {
            points = [first]
        }
        detail = DebugOptions.has("-openDetail") || DebugOptions.has("-openLinks")
        #endif
        _openPoints = State(initialValue: points)
        _showDetail = State(initialValue: detail)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(block.points.indices, id: \.self) { index in
                    row(index, block.points[index])
                }
            }
            if !block.tasks.isEmpty { tasks }
            Theme.line.frame(height: 1).padding(.top, 8)
            DisclosureButton(title: "All details (\(block.subjects.count))", isOpen: $showDetail)
            if showDetail { SubjectsView(block: block).padding(.bottom, 6) }
            if !block.context.isEmpty { BlockContextView(links: block.context) }
            if !block.conversations.isEmpty {
                DisclosureButton(title: "Conversations (\(block.conversations.count))", isOpen: $showConversations)
                if showConversations {
                    BlockConversationList(conversations: block.conversations, open: openConversation)
                }
            }
        }
    }

    private var tasks: some View {
        let count = block.tasks.count
        return VStack(alignment: .leading, spacing: 5) {
            Text("To do").textStyle(13, .bold, Theme.orange)
            ForEach(0..<(allTasks ? count : min(count, Self.shownTasks)), id: \.self) { index in
                BulletRow(mark: "☐", text: block.tasks[index], size: 14)
            }
            if count > Self.shownTasks {
                DisclosureButton(title: allTasks ? "Show fewer tasks" : "Show all \(count) tasks", isOpen: $allTasks,
                                 minHeight: 32)
            }
        }
        .padding(.top, 10)
    }

    private func row(_ index: Int, _ point: BlockPoint) -> some View {
        let isOpen = openPoints.contains(index)
        return VStack(alignment: .leading, spacing: 6) {
            Button { openPoints.formSymmetricDifference([index]) } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        TimeLabel(time: point.time)
                        // Une ligne qui regroupe le dit : le reste est dans « All details ».
                        if point.elementIndexes.count > 1 {
                            Text(verbatim: "· \(point.elementIndexes.count) topics").textStyle(12.5, .regular, Theme.textMuted)
                        }
                        Spacer(minLength: 4)
                        if !point.links.isEmpty { indicator(point.links, isOpen: isOpen) }
                    }
                    Text(verbatim: point.text).textStyle(15, .regular, Theme.text)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!point.links.isEmpty)
            .accessibilityRemoveTraits(point.links.isEmpty ? .isButton : [])
            // L'ordre est celui du serveur : appels, concordants, puis même moment.
            if isOpen, !point.links.isEmpty { LinkList(links: point.links) }
        }
    }

    private func indicator(_ links: [ContextLink], isOpen: Bool) -> some View {
        let call = links.contains { $0.kind == .call }
        let count = "\(links.count) link\(links.count == 1 ? "" : "s")"
        return HStack(spacing: 5) {
            if call {
                Image(systemName: "phone.fill").font(.system(size: 11)).foregroundStyle(Theme.green)
                    .accessibilityLabel("During a call")
            }
            Text(verbatim: count + (isOpen ? " ⌄" : " ›")).textStyle(12.5, .bold, Theme.accent).lineLimit(1)
        }
    }
}

/// Tous les sujets du bloc, sans regroupement.
struct SubjectsView: View {
    let block: OverviewBlock

    var body: some View {
        if block.elements.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(block.subjects.indices, id: \.self) { index in
                    BulletRow(mark: "•", text: block.subjects[index])
                }
            }
        } else {
            BlockElementsView(elements: block.elements)
        }
    }
}

struct BlockConversationList: View {
    let conversations: [Conversation]
    let open: (Conversation) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(conversations.sorted { $0.start > $1.start }) { conversation in
                Button { open(conversation) } label: {
                    BulletRow(mark: Formats.time.string(from: conversation.start), text: conversation.title + " ›")
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct BulletRow: View {
    let mark: String
    let text: String
    var size: CGFloat = 15

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: mark).textStyle(14, .regular, Theme.textMuted)
            Text(verbatim: text).textStyle(size, .regular, Theme.textSoft).lineSpacing(2)
                .multilineTextAlignment(.leading)
        }
    }
}

private struct DisclosureButton: View {
    let title: String
    @Binding var isOpen: Bool
    var minHeight: CGFloat = 38

    var body: some View {
        Button { isOpen.toggle() } label: {
            Text(verbatim: title + (isOpen ? " ⌄" : " ›"))
                .textStyle(14, .bold, Theme.accent)
                .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Chaque sujet avec son heure ; ceux qui ont des recoupements se déplient.
struct BlockElementsView: View {
    let elements: [BlockElement]
    @State private var open: Set<Int>

    init(elements: [BlockElement]) {
        self.elements = elements
        var initial: Set<Int> = []
        #if DEBUG
        if DebugOptions.has("-openLinks"), let first = elements.firstIndex(where: { !$0.links.isEmpty }) {
            initial = [first]
        }
        #endif
        _open = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(elements.indices, id: \.self) { index in
                row(index, elements[index])
            }
        }
    }

    private func row(_ index: Int, _ element: BlockElement) -> some View {
        let isOpen = open.contains(index)
        return VStack(alignment: .leading, spacing: 8) {
            Button { open.formSymmetricDifference([index]) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    TimeLabel(time: element.time)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: element.text).textStyle(15, .regular, Theme.textSoft).lineSpacing(2)
                        if !element.links.isEmpty { indicator(element.links, isOpen: isOpen) }
                    }
                    .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!element.links.isEmpty)
            .accessibilityRemoveTraits(element.links.isEmpty ? .isButton : [])
            if isOpen, !element.links.isEmpty {
                LinkList(links: element.links.sorted(by: LinkList.order), opensFirstDetail: true)
            }
        }
    }

    private func indicator(_ links: [ContextLink], isOpen: Bool) -> some View {
        let call = links.first { $0.kind == .call }
        var count = "\(links.count) link\(links.count == 1 ? "" : "s")"
        // Annoncé avant même d'ouvrir : rien n'établit ces liens.
        if links.allSatisfy({ $0.kind == .sameMoment }) { count += " · same time" }
        return VStack(alignment: .leading, spacing: 3) {
            if let call {
                // `Text` + `Text(verbatim:)` : le libellé n'est jamais interprété.
                (Text(Image(systemName: "phone.fill")) + Text(verbatim: "  During a call · " + call.label))
                    .textStyle(13, .regular, Theme.green)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: count + (isOpen ? " ⌄" : " ›"))
                .textStyle(13, .bold, Theme.accent)
        }
    }
}

/// Section repliée : ce qui s'est passé d'autre pendant le bloc, rangé par catégorie.
struct BlockContextView: View {
    let links: [ContextLink]
    @State private var isOpen: Bool

    init(links: [ContextLink]) {
        self.links = links
        var initial = false
        #if DEBUG
        initial = DebugOptions.has("-openContext")
        #endif
        _isOpen = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isOpen ? 8 : 0) {
            DisclosureButton(title: "Context at the time (\(links.count))", isOpen: $isOpen)
            if isOpen {
                ForEach(ContextLink.Category.allCases, id: \.self) { category in
                    let group = links.filter { $0.category == category }.sorted { ($0.time ?? .distantPast) < ($1.time ?? .distantPast) }
                    if !group.isEmpty {
                        Text(category.title).textStyle(12.5, .bold, Theme.textMuted).padding(.top, 2)
                        LinkList(links: group, showsNote: false)
                    }
                }
                if links.contains(where: { $0.kind == .sameMoment }) { SameMomentNote() }
            }
        }
    }
}

private struct TimeLabel: View {
    let time: Date?

    var body: some View {
        Text(verbatim: time.map { Formats.time.string(from: $0) } ?? "--:--")
            .textStyle(12.5, .regular, Theme.textMuted)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
    }
}

private struct LinkList: View {
    let links: [ContextLink]
    let showsNote: Bool
    @State private var openDetails: Set<Int>

    init(links: [ContextLink], showsNote: Bool = true, opensFirstDetail: Bool = false) {
        self.links = links
        self.showsNote = showsNote
        var initial: Set<Int> = []
        #if DEBUG
        // Le deuxième lien de l'exemple contient du faux Markdown, à vérifier à l'écran.
        if opensFirstDetail, DebugOptions.has("-openLinks") { initial = [min(1, links.count - 1)] }
        #endif
        _openDetails = State(initialValue: initial)
    }

    /// Le plus solide d'abord, puis dans l'ordre du temps.
    static func order(_ a: ContextLink, _ b: ContextLink) -> Bool {
        func rank(_ kind: ContextLink.Kind) -> Int {
            switch kind {
            case .call: return 0
            case .concordant: return 1
            case .sameMoment: return 2
            }
        }
        return (rank(a.kind), a.time ?? .distantPast) < (rank(b.kind), b.time ?? .distantPast)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(links.indices, id: \.self) { index in
                row(index, links[index])
            }
            if showsNote, links.contains(where: { $0.kind == .sameMoment }) { SameMomentNote() }
        }
    }

    private func row(_ index: Int, _ link: ContextLink) -> some View {
        let isOpen = openDetails.contains(index)
        let hasDetail = !link.detail.isEmpty
        return Button { openDetails.formSymmetricDifference([index]) } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    KindBadge(kind: link.kind)
                    Text(verbatim: link.sourceName).textStyle(12.5, .regular, Theme.textMuted).lineLimit(1)
                    Spacer(minLength: 4)
                    TimeLabel(time: link.time)
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: link.label)
                        .textStyle(14, .regular, link.kind == .sameMoment ? Theme.textMuted : Theme.text)
                        .lineLimit(isOpen ? nil : 2)
                    Spacer(minLength: 0)
                    if hasDetail { Text(verbatim: isOpen ? "⌄" : "›").textStyle(14, .bold, Theme.accent) }
                }
                if isOpen, hasDetail {
                    Text(verbatim: link.detail).textStyle(13.5, .regular, Theme.textSoft).lineSpacing(2)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Theme.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct SameMomentNote: View {
    var body: some View {
        Text("“Same time”: simultaneous, no link established.")
            .textStyle(11.5, .regular, Theme.textMuted)
    }
}

/// Plein pour un appel, teinté pour « Matching », en pointillés et gris pour « Same time ».
private struct KindBadge: View {
    let kind: ContextLink.Kind

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 9, weight: .bold))
            Text(name)
        }
        .textStyle(11.5, kind == .sameMoment ? .regular : .bold, foreground)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(fill, in: Capsule())
        .overlay {
            switch kind {
            case .call: EmptyView()
            case .concordant: Capsule().strokeBorder(Theme.accent, lineWidth: 1)
            case .sameMoment: Capsule().strokeBorder(Theme.placeholder, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }
        }
    }

    private var name: String {
        switch kind {
        case .call: return "Call"
        case .concordant: return "Matching"
        case .sameMoment: return "Same time"
        }
    }

    private var symbol: String {
        switch kind {
        case .call: return "phone.fill"
        case .concordant: return "link"
        case .sameMoment: return "clock"
        }
    }

    private var foreground: Color {
        switch kind {
        case .call: return Theme.background
        case .concordant: return Theme.accent
        case .sameMoment: return Theme.textMuted
        }
    }

    private var fill: Color {
        switch kind {
        case .call: return Theme.green
        case .concordant: return Theme.accent.opacity(0.15)
        case .sameMoment: return .clear
        }
    }
}
