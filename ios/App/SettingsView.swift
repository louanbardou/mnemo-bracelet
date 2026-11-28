import BraceletCore
import SwiftUI

enum SettingsRoute: String, Hashable {
    case bracelet, recordings, diagnostics, preferences, level, usage
}

struct SettingsView: View {
    @EnvironmentObject private var bracelet: BraceletManager
    @EnvironmentObject private var uploader: Uploader
    @State private var route: SettingsRoute? = SettingsView.initialRoute

    private static var initialRoute: SettingsRoute? {
        #if DEBUG
        if let name = DebugOptions.value(after: "-openScreen") { return SettingsRoute(rawValue: name) }
        #endif
        return nil
    }

    private var status: BraceletStatus { .current(bracelet, uploader) }

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Settings")
            ScrollView {
                VStack(spacing: 0) {
                    if let message = bracelet.message, !status.isSample {
                        notice(EnglishText.translate(message), action: "Dismiss") { bracelet.message = nil }
                            .padding(.bottom, 16)
                    }
                    SoundSummaryCard { route = .level }
                        .padding(.bottom, 16)
                    BatteryCard(status: status)
                    mainButton.padding(.top, 16)
                    statusRows.padding(.top, 16)
                    Text("While charging, recording turns off automatically.")
                        .textStyle(13, .regular, Theme.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                        .padding(.top, 17)
                    below
                }
                .padding(.horizontal, Theme.margin)
                .padding(.top, 14)
                .padding(.bottom, 24)
            }
        }
        .background(Theme.background)
        .showsLiveSound(as: "settings")
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(item: $route) { route in
            switch route {
            case .bracelet: BraceletView()
            case .recordings: RecordingsView()
            case .diagnostics: DiagnosticsView()
            case .preferences: PreferencesView()
            case .level: SoundLevelView()
            case .usage: UsageHistoryView()
            }
        }
    }

    // MARK: Main button

    /// Sample data is for looking only: its buttons never reach the manager.
    private func act(_ action: () -> Void) {
        if !status.isSample { action() }
    }

    @ViewBuilder private var mainButton: some View {
        switch status.intent {
        case .recording:
            Button("Stop recording") { act { bracelet.stopRecording() } }
                .buttonStyle(CapsuleButtonStyle(fill: Theme.red))
        case .paused:
            Button("Resume recording") { act { bracelet.resumeRecording() } }
                .buttonStyle(CapsuleButtonStyle(fill: Theme.blue))
                .disabled(status.charging)
        case .stopped:
            if !status.paired {
                Button("Connect a bracelet") { route = .bracelet }
                    .buttonStyle(CapsuleButtonStyle(fill: Theme.blue))
            } else {
                Button("Start recording") { act { bracelet.startRecording() } }
                    .buttonStyle(CapsuleButtonStyle(fill: Theme.red))
                    .disabled(!status.ready || status.charging || !status.canRecord)
            }
        }
    }

    // MARK: Rows

    private var statusRows: some View {
        VStack(spacing: 0) {
            InfoRow(label: "Status", value: status.statusText)
            rowDivider
            InfoRow(label: "Last sync", value: lastSync)
            rowDivider
            InfoRow(label: "Waiting to upload", value: "\(status.pending) chunk\(status.pending == 1 ? "" : "s")")
            rowDivider
            InfoRow(label: "Server", value: ServerConfig.host)
        }
        .card()
    }

    private var rowDivider: some View {
        Theme.rowDivider.frame(height: 1).padding(.horizontal, 16)
    }

    /// The uploader only knows about confirmations received since the app was launched.
    private var lastSync: String {
        guard let date = status.lastSync else { return "None since launch" }
        let time = Formats.time.string(from: date)
        if status.isSample || Calendar.current.isDateInToday(date) { return time }
        return "\(Formats.day.string(from: date)) · \(time)"
    }

    // MARK: Everything the mockup does not show

    private var below: some View {
        VStack(spacing: 12) {
            if status.intent == .recording {
                Button("Pause recording") { act { bracelet.pauseRecording() } }
                    .buttonStyle(CapsuleButtonStyle(fill: Theme.card, height: 48))
            }
            if status.intent == .paused {
                Button("Stop recording") { act { bracelet.stopRecording() } }
                    .buttonStyle(CapsuleButtonStyle(fill: Theme.red, height: 48))
            }
            if let problem = status.connectionProblem {
                notice(problem)
            }
            if status.intent != .recording && status.paired && !status.ready {
                footnote("Out of range, Pause and Stop reach the bracelet only when it reconnects. Anything it captured after you tapped is discarded.")
            }
            if !status.isSample {
                // About five seconds of audio or more still waiting on the bracelet.
                if bracelet.boardBacklog > 250 {
                    notice("Still on the bracelet: \(formatDuration(Double(bracelet.boardBacklog) * BraceletProtocol.frameDurationSeconds)) of audio.",
                           color: Theme.textSoft, icon: "arrow.down.circle")
                }
                if bracelet.boardFull {
                    notice("The bracelet’s memory is full.")
                }
                if let error = uploader.lastError {
                    notice(EnglishText.translate(error), icon: "exclamationmark.icloud", action: "Retry upload") {
                        uploader.sweep()
                    }
                }
                if bracelet.notificationsDenied {
                    notice("Notifications are off: no reminder will appear while the app is in the background.",
                           icon: "bell.slash", action: "Open iOS Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            }
            footnote("Tell the people around you and get their consent before recording. Audio is uploaded to your server through Cloudflare.")
            links
        }
        .padding(.top, 20)
    }

    private var links: some View {
        VStack(spacing: 0) {
            link("Sound level", .level)
            link("Usage over time", .usage)
            link("Bracelet", .bracelet)
            rowDivider
            link("Recordings on this iPhone", .recordings)
            rowDivider
            link("Diagnostics", .diagnostics)
            rowDivider
            link("Preferences & privacy", .preferences)
        }
        .card()
        .padding(.top, 4)
    }

    private func link(_ title: String, _ destination: SettingsRoute) -> some View {
        Button { route = destination } label: {
            HStack {
                Text(title).textStyle(16)
                Spacer()
                Text("›").textStyle(19, .regular, Theme.textMuted).accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .textStyle(13, .regular, Theme.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }

    private func notice(_ text: String, color: Color = Theme.orange, icon: String = "exclamationmark.triangle",
                        action: String? = nil, perform: @escaping () -> Void = {}) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).padding(.top, 2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(text).textStyle(14, .regular, Theme.textSoft)
                if let action {
                    Button(action, action: perform).textStyle(14, .bold, Theme.accent)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .card(radius: 16)
    }
}

private struct BatteryCard: View {
    let status: BraceletStatus
    @ScaledMetric(relativeTo: .largeTitle) private var valueSize: CGFloat = 48

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(status.connectionTitle).textStyle(15.5, .regular, Theme.textSoft)
            Text(status.batteryValue)
                .font(.system(size: valueSize, weight: .bold))
                .monospacedDigit()
                .tracking(-0.5)
                .foregroundStyle(Theme.text)
                .padding(.top, 10)
                .padding(.bottom, 9)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.track)
                    if let percent = status.batteryPercent, percent > 0 {
                        Capsule().fill(status.batteryColor)
                            .frame(width: max(10, geometry.size.width * CGFloat(min(percent, 100)) / 100))
                    }
                }
            }
            .frame(height: 10)
            Text(status.batteryDescription)
                .textStyle(13, .regular, Theme.textMuted)
                .padding(.top, 13)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 20)
        .card()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.connectionTitle)
        .accessibilityValue(status.batteryPercent.map { "Battery \($0) percent. \(status.batteryDescription)" }
                            ?? status.batteryDescription)
    }
}

private struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 12) {
            Text(label).textStyle(16).layoutPriority(1)
            Spacer(minLength: 0)
            Text(value)
                .textStyle(16, .regular, Theme.textMuted)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 51.5)
        .accessibilityElement(children: .combine)
    }
}
