import SwiftUI

enum AppTab: String, CaseIterable {
    case ask, day, settings

    var title: String {
        switch self {
        case .ask: return "Ask"
        case .day: return "Day"
        case .settings: return "Settings"
        }
    }
}

struct RootView: View {
    @State private var tab = RootView.initialTab
    private let source = RootView.makeSource()

    var body: some View {
        VStack(spacing: 0) {
            // A TabView keeps each tab's state; its own bar is replaced by the one in the mockups.
            TabView(selection: $tab) {
                page(.ask) { AskView() }
                page(.day) { DayView() }
                page(.settings) { SettingsView() }
            }
            TabBar(selection: $tab)
        }
        .background(Theme.background.ignoresSafeArea())
        .environment(\.conversationSource, source)
        .environment(\.openSettingsTab) { tab = .settings }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private func page<Content: View>(_ value: AppTab, @ViewBuilder content: () -> Content) -> some View {
        NavigationStack {
            content()
                .toolbar(.hidden, for: .tabBar)
        }
        .toolbar(.hidden, for: .tabBar)
        .tag(value)
    }

    private static var initialTab: AppTab {
        #if DEBUG
        if let name = DebugOptions.value(after: "-tab"), let tab = AppTab(rawValue: name) { return tab }
        #endif
        // Settings holds the battery, the recording control and the connection; Ask and Day have no data yet.
        return .settings
    }

    private static func makeSource() -> any ConversationDataSource {
        #if DEBUG
        if DebugOptions.sampleData { return SampleConversationSource() }
        #endif
        return RemoteConversationSource()
    }
}

private struct TabBar: View {
    @Binding var selection: AppTab

    var body: some View {
        HStack(spacing: 0) {
            ForEach(AppTab.allCases, id: \.self) { tab in
                Button { selection = tab } label: {
                    Text(tab.title)
                        .font(.system(size: 13, weight: selection == tab ? .bold : .regular))
                        .foregroundStyle(selection == tab ? Theme.accent : Theme.textMuted)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
        }
        .padding(.top, 1)
        .overlay(alignment: .top) { Theme.line.frame(height: 1) }
        .background(Theme.background.ignoresSafeArea(edges: .bottom))
    }
}
