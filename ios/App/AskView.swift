import BraceletCore
import SwiftUI

struct AskView: View {
    @Environment(\.conversationSource) private var source
    @State private var exchange: AskExchange?
    @State private var draft = ""
    @State private var asking = false
    @State private var failure: String?
    /// Case cochée sous la saisie : une seule à la fois.
    private enum Option { case web, muse }
    @State private var option: Option?
    private var forWeb: Bool { option == .web }
    // Case « M » : envoi du texte à l'agent externe au lieu d'une question.
    @Environment(\.museSender) private var museSender
    private var forMuse: Bool { option == .muse }
    @State private var sendingToMuse = false
    @State private var museFailure: String?
    /// Change à chaque envoi reçu ; « Sent ✓ » s'efface de lui-même.
    @State private var museSent: UUID?

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Ask")
            ScrollView {
                Group {
                    VStack(spacing: 16) {
                        if asking {
                            ProgressView(forWeb ? "Searching your journal and the web…" : "Searching your journal…")
                                .multilineTextAlignment(.center)
                                .tint(.white).padding(.top, 8)
                        }
                        if let failure {
                            EmptyStateCard(title: "No answer", detail: failure)
                        }
                        if let exchange {
                            answer(exchange)
                        }
                    }
                }
                .padding(.horizontal, Theme.margin)
                .padding(.top, 14)
                .padding(.bottom, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            inputBar
        }
        .background(Theme.background)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { if exchange == nil { exchange = source.latestExchange } }
        .onChange(of: draft) {
            museFailure = nil
            if museRequest.isEmpty { option = nil }
        }
        .task(id: museSent) {
            guard museSent != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { museSent = nil }
        }
        #if DEBUG
        .task { await applyDebugOptions() }
        #endif
    }

    private func answer(_ exchange: AskExchange) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(exchange.question)
                .textStyle(15, .regular, .white)
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .background(Theme.blue, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.leading, 40)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel("Your question: \(exchange.question)")

            answerText(exchange.answer)
                .padding(.top, 15)
                .padding(.bottom, 18)

            VStack(spacing: 16) {
                ForEach(exchange.sources) { quote in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            if quote.web {
                                Image(systemName: "globe").font(.system(size: 13)).foregroundStyle(Theme.accent)
                                    .accessibilityLabel("Web source")
                            }
                            Text(quote.when).textStyle(12, .regular, Theme.textMuted)
                        }
                        // `String` : affiché tel quel, aucune adresse ne devient un lien.
                        Text(quote.text).textStyle(14).lineSpacing(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 15)
                    .card(radius: 16)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    /// La réponse en blocs : titres, paragraphes et listes séparés, sans liens.
    private func answerText(_ text: String) -> some View {
        let blocks = textBlocks(text)
        return VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .heading(let title):
                    Text(inlineMarkdown(title))
                        .textStyle(15, .bold)
                        .padding(.top, index == 0 ? 0 : 8)
                        .accessibilityAddTraits(.isHeader)
                case .paragraph(let body):
                    Text(inlineMarkdownLines(body)).textStyle(15).lineSpacing(3.5)
                case .item(let marker, let body):
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text(verbatim: marker).textStyle(15, .bold, Theme.accent)
                        Text(inlineMarkdown(body)).textStyle(15).lineSpacing(3.5)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !source.canAsk {
                Text("Search and voice questions are not set up yet.")
                    .textStyle(13, .regular, Theme.textMuted)
                    .padding(.leading, 4)
            }
            museStatus
            // Les cases ont leur propre rangée : à côté du champ, il resterait trop peu de place.
            if source.canAsk && !museRequest.isEmpty {
                HStack(spacing: 8) {
                    checkbox(.web, accessibilityLabel: "Also search the web") {
                        Image(systemName: "globe").font(.system(size: 15))
                        Text("Web").font(.system(size: 15, weight: .bold))
                    }
                    checkbox(.muse, accessibilityLabel: "Send to Muse") {
                        Text("M").font(.system(size: 15, weight: .bold))
                    }
                }
            }
            HStack(spacing: 8) {
                TextField("", text: $draft,
                          prompt: Text("Ask a question…").foregroundStyle(Theme.placeholder))
                    .textStyle(16)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .disabled(!source.canAsk || asking || sendingToMuse)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 50)
                    .background(Theme.card, in: Capsule())
                    .overlay(Capsule().strokeBorder(forMuse ? Theme.accent : Theme.inputBorder,
                                                    lineWidth: forMuse ? 2 : 1))
                    .accessibilityLabel("Question")
                // Pendant la saisie, le champ prend aussi la place du micro.
                if !source.canAsk || museRequest.isEmpty {
                    // Voice input has no implementation (and the app has no microphone permission).
                    Button {} label: {
                        Image(systemName: "mic")
                            .font(.system(size: 19, weight: .regular))
                            .foregroundStyle(Theme.placeholder)
                            .frame(width: 50, height: 50)
                            .background(Theme.card, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(true)
                    .accessibilityLabel("Ask by voice, not available yet")
                }
            }
            if forMuse {
                Button(action: send) {
                    HStack(spacing: 8) {
                        if sendingToMuse { ProgressView().tint(.white) }
                        Text(sendingToMuse ? "Sending…" : "Send to Muse")
                        if !sendingToMuse { Image(systemName: "arrow.up").accessibilityHidden(true) }
                    }
                }
                .buttonStyle(CapsuleButtonStyle(fill: Theme.blue, height: 48))
                .disabled(sendingToMuse || asking || !MusePendingSend.isSendable(museRequest))
            }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var museRequest: String { MusePendingSend.request(from: draft) }

    private func checkbox<Label: View>(_ value: Option, accessibilityLabel: String,
                                       @ViewBuilder label: () -> Label) -> some View {
        let checked = option == value
        return Button { option = checked ? nil : value } label: {
            HStack(spacing: 5) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 16))
                label()
            }
            .foregroundStyle(checked ? Theme.accent : Theme.textSoft)
            .padding(.horizontal, 12)
            .frame(minHeight: 36)
            .background(Theme.card, in: Capsule())
            .overlay(Capsule().strokeBorder(checked ? Theme.accent : Theme.inputBorder, lineWidth: 1))
            // Zone tactile de 44 pt.
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -4)
        .disabled(sendingToMuse || asking)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(checked ? "checked" : "unchecked")
        .accessibilityAddTraits(.isToggle)
    }

    @ViewBuilder private var museStatus: some View {
        if forMuse && museRequest.unicodeScalars.count > MusePendingSend.maximumLength {
            Text("Too long for Muse: \(museRequest.unicodeScalars.count) / \(MusePendingSend.maximumLength) characters.")
                .textStyle(13, .regular, Theme.redBright)
                .padding(.leading, 4)
        } else if let museFailure {
            Text(museFailure + " Text kept.")
                .textStyle(13, .regular, Theme.redBright)
                .padding(.leading, 4)
        } else if museSent != nil {
            Text("Sent ✓")
                .textStyle(14, .bold, Theme.green)
                .padding(.leading, 4)
        }
    }

    private func sendToMuse() {
        let request = museRequest
        guard !sendingToMuse, !asking, MusePendingSend.isSendable(request) else { return }
        // Les données d'exemple ne touchent pas à l'envoi réel en attente.
        var key = "musePendingSend"
        #if DEBUG
        if DebugOptions.sampleData { key += "Sample" }
        #endif
        let pending = MusePendingSend(key: key)
        let clientID = pending.clientID(for: request)
        sendingToMuse = true
        museFailure = nil
        museSent = nil
        Task {
            do {
                try await museSender.send(clientID: clientID, request: request)
                pending.confirm(clientID)
                draft = ""
                option = nil
                museSent = UUID()
                UIAccessibility.post(notification: .announcement, argument: "Sent")
            } catch {
                museFailure = error.localizedDescription
                UIAccessibility.post(notification: .announcement, argument: error.localizedDescription)
            }
            sendingToMuse = false
        }
    }

    #if DEBUG
    private func applyDebugOptions() async {
        guard DebugOptions.sampleData, draft.isEmpty,
              let text = DebugOptions.value(after: "-museDraft") ?? DebugOptions.value(after: "-askDraft") else { return }
        draft = text
        // Après le `onChange` du brouillon.
        try? await Task.sleep(for: .milliseconds(300))
        if DebugOptions.has("-museChecked") { option = .muse }
        // Après « M » : avec les deux, seule « Web » doit rester cochée.
        if DebugOptions.has("-webChecked") { option = .web }
        if DebugOptions.has("-museSend") || DebugOptions.has("-askSend") { send() }
    }
    #endif

    private func send() {
        if forMuse { return sendToMuse() }
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !asking, !sendingToMuse else { return }
        let web = forWeb
        asking = true
        failure = nil
        exchange = nil
        Task {
            do {
                exchange = try await source.ask(question, web: web)
                draft = ""
                option = nil
            } catch {
                failure = error.localizedDescription
            }
            asking = false
        }
    }
}
