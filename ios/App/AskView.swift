import SwiftUI

struct AskView: View {
    @Environment(\.conversationSource) private var source
    @State private var exchange: AskExchange?
    @State private var draft = ""
    @State private var asking = false
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Ask")
            ScrollView {
                Group {
                    VStack(spacing: 16) {
                        if asking {
                            ProgressView("Searching your journal…").tint(.white).padding(.top, 8)
                        }
                        if let failure {
                            EmptyStateCard(title: "No answer", detail: failure)
                        }
                        if let exchange {
                            answer(exchange)
                        } else if !asking, failure == nil {
                            EmptyStateCard(
                                title: source.canAsk ? "Ask about your recordings" : "Questions aren’t available yet",
                                detail: source.canAsk
                                    ? "Answers come only from what has been transcribed, with the passages they rely on. Your question and the passages read are sent to Anthropic."
                                    : "This build has no access key for your server.")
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
    }

    private func answer(_ exchange: AskExchange) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(exchange.question)
                .textStyle(16, .regular, .white)
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .background(Theme.blue, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.leading, 40)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel("Your question: \(exchange.question)")

            Text(inlineMarkdown(exchange.answer))
                .textStyle(18)
                .lineSpacing(4.5)
                .padding(.top, 15)
                .padding(.bottom, 18)

            VStack(spacing: 16) {
                ForEach(exchange.sources) { quote in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(quote.when).textStyle(13, .regular, Theme.textMuted)
                        Text(quote.text).textStyle(15).lineSpacing(2.5)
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

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !source.canAsk {
                Text("Search and voice questions are not set up yet.")
                    .textStyle(13, .regular, Theme.textMuted)
                    .padding(.leading, 4)
            }
            HStack(spacing: 8) {
                TextField("", text: $draft,
                          prompt: Text("Ask a question…").foregroundStyle(Theme.placeholder))
                    .textStyle(16)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .disabled(!source.canAsk || asking)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 50)
                    .background(Theme.card, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.inputBorder, lineWidth: 1))
                    .accessibilityLabel("Question")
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
        .padding(.horizontal, Theme.margin)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private func send() {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !asking else { return }
        asking = true
        failure = nil
        exchange = nil
        Task {
            do {
                exchange = try await source.ask(question)
                draft = ""
            } catch {
                failure = error.localizedDescription
            }
            asking = false
        }
    }
}
