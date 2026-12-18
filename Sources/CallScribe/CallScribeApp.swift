import SwiftUI
import Combine

@main
struct CallScribeApp: App {
    @StateObject private var state: AppState
    @StateObject private var updater: Updater

    init() {
        if SelfTest.isRequested { SelfTest.run() }
        if Retranscribe.isRequested { Retranscribe.run() }
        if Maintenance.isRequested { Maintenance.run() }
        Diagnostics.start()
        let state = AppState()
        _state = StateObject(wrappedValue: state)
        _updater = StateObject(wrappedValue: Updater(state: state))
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(state: state, updater: updater)
                .frame(width: 320)
        } label: {
            Image(systemName: state.symbolName)
        }
        .menuBarExtraStyle(.window)
    }
}

extension AppState {
    var symbolName: String {
        switch status {
        case .idle where screen.isRecording: return "rectangle.dashed.badge.record"
        case .idle: return needsModel ? "mic.badge.xmark" : "mic"
        case .recording: return "record.circle.fill"
        case .transcribing: return "waveform"
        case .failed: return "exclamationmark.triangle"
        }
    }
}

// MARK: - Panel

struct PanelView: View {
    @ObservedObject var state: AppState
    @ObservedObject var updater: Updater
    @State private var launchAtLogin = LaunchAtLogin.isEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if updater.waitingForIdle {
                Note(symbol: "arrow.down.circle", text: "The update installs once this recording is transcribed.")
            } else if let version = updater.available {
                Button {
                    updater.checkNow()
                } label: {
                    Label("Update to CallScribe \(version)", systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(FilledButtonStyle(tint: .accentColor))
            }

            switch state.models.state {
            case .ready:
                if state.modelJustInstalled, state.status == .idle {
                    Note(symbol: "checkmark.circle.fill", text: "Speech model installed. CallScribe is ready.", tint: .green)
                }
                main
                ModelUpgradeView(store: state.models)
            default:
                ModelSetupView(store: state.models)
            }

            VideoSection(recorder: state.screen, call: state.currentCall) { target in
                if state.currentCall != nil {
                    state.addVideo(target)
                } else {
                    state.screen.pick(target)
                }
            }

            if !state.recent.isEmpty, !state.isRecording {
                recentList
            }

            bottomBar
        }
        .padding(14)
        .onAppear {
            state.refreshTitleAvailability()
            launchAtLogin = LaunchAtLogin.isEnabled
        }
        .onChange(of: launchAtLogin) { _, value in LaunchAtLogin.setEnabled(value) }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 9) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 26, height: 26)
            Text("CallScribe")
                .font(.system(size: 15, weight: .semibold))
            Spacer()
            statusPill
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        switch state.status {
        case .idle:
            if state.needsModel {
                StatusPill(text: "Setup", tint: .orange)
            } else if state.screen.isRecording {
                StatusPill(text: "Video", tint: .red, live: true)
            } else {
                StatusPill(text: "Ready", tint: .green)
            }
        case .recording(let mode, _):
            StatusPill(text: mode == .call ? "Call" : "Room", tint: .red, live: true)
        case .transcribing:
            StatusPill(text: "Transcribing", tint: .blue)
        case .failed:
            StatusPill(text: "Problem", tint: .orange)
        }
    }

    // MARK: Main area

    @ViewBuilder
    private var main: some View {
        switch state.status {
        case .idle:
            HStack(spacing: 10) {
                Tile(symbol: "phone.fill", tint: .green, title: "Call", subtitle: "Both sides") {
                    Task { await state.start(mode: .call) }
                }
                .help("Zoom, Teams, Meet, FaceTime: the far end and you, as two labelled tracks.")
                Tile(symbol: "person.3.fill", tint: .blue, title: "Room", subtitle: "Microphone only") {
                    Task { await state.start(mode: .meeting) }
                }
                .help("Everyone in the room: microphone only, no speaker labels.")
            }

        case .recording(let mode, let since):
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "record.circle.fill")
                        .foregroundStyle(.red)
                        .symbolEffect(.pulse)
                    Text(mode == .call ? "Recording both sides" : "Recording the room")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                TimelineView(.periodic(from: since, by: 1)) { context in
                    Text(Transcriber.clock(context.date.timeIntervalSince(since)))
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
                Button {
                    state.stop()
                } label: {
                    Label("Stop & Transcribe", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(FilledButtonStyle(tint: .red))
            }
            .padding(12)
            .background(Card(tint: .red))

        case .transcribing(let session):
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Transcribing…").font(.callout.weight(.medium))
                    Text(SessionFolder.displayName(of: URL(fileURLWithPath: session)) + " · on this Mac")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(Card(tint: .blue))

        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Dismiss") { state.dismissError() }
                    .buttonStyle(.link)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Card(tint: .orange))
        }
    }

    // MARK: Recent

    private var recentList: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionLabel(title: "Recent")
            VStack(spacing: 0) {
                ForEach(state.recent.prefix(3), id: \.self) { url in
                    let folder = url.deletingLastPathComponent()
                    Button {
                        state.open(url)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "text.alignleft")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 16)
                            Text(SessionFolder.title(of: folder) ?? "Recording")
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 6)
                            Text(Self.when(folder))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        .font(.callout)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 6)
                    }
                    .buttonStyle(RowButtonStyle())
                    .help(SessionFolder.displayName(of: folder))
                }
            }
            .padding(.horizontal, -6)
        }
    }

    /// "14:02" today, "Yesterday", "Thu" this week, "3 Dec" before.
    private static func when(_ folder: URL) -> String {
        guard let date = Timestamps.date(fromSessionName: folder.lastPathComponent) else { return "" }
        let calendar = Calendar.current
        let formatter = DateFormatter()
        if calendar.isDateInToday(date) {
            formatter.dateFormat = "HH:mm"
        } else if calendar.isDateInYesterday(date) {
            return "Yesterday"
        } else if let days = calendar.dateComponents([.day], from: date, to: Date()).day, days < 6 {
            formatter.setLocalizedDateFormatFromTemplate("EEE")
        } else {
            formatter.setLocalizedDateFormatFromTemplate("d MMM")
        }
        return formatter.string(from: date)
    }

    // MARK: Bottom bar

    private var bottomBar: some View {
        VStack(spacing: 8) {
            Divider()
            HStack(spacing: 4) {
                Button {
                    state.openRecordingsFolder()
                } label: {
                    Label("Recordings", systemImage: "folder")
                }
                .buttonStyle(BarButtonStyle())

                Spacer()

                settingsMenu

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power")
                }
                .buttonStyle(BarButtonStyle())
                .help("Quit CallScribe")
            }
        }
    }

    private var settingsMenu: some View {
        Menu {
            Toggle("Start at Login", isOn: $launchAtLogin)
            Toggle("Ask to Record When a Call Starts", isOn: $state.detectCalls)
            if state.titlesAvailable {
                Toggle("Name Recordings with Apple Intelligence", isOn: $state.nameRecordings)
            }
            Menu("Speech Model: " + speechModelName) {
                ForEach(ModelStore.offered) { model in
                    let active = state.models.activeModel == model
                    let onDisk = ModelStore.downloaded(model) != nil
                    Button {
                        state.models.use(model)
                    } label: {
                        if active {
                            Label(model.name, systemImage: "checkmark")
                        } else {
                            Text(onDisk ? model.name : "\(model.name) — download \(model.size)")
                        }
                    }
                    .disabled(active || state.models.isInstalling)
                }
            }
            Menu("Languages: " + languagesSummary) {
                ForEach(SpokenLanguage.offered, id: \.self) { code in
                    Toggle(SpokenLanguage.name(code), isOn: Binding(
                        get: { state.languages.contains(code) },
                        set: { on in
                            if on { state.languages.append(code) } else { state.languages.removeAll { $0 == code } }
                        }))
                }
                Divider()
                Button("Any Language") { state.languages = [] }
            }
            Divider()
            Toggle("Send Anonymous Error Reports", isOn: $state.sendErrorReports)
            Button("Show Log File") { Diagnostics.revealLog() }
            Divider()
            Button("Check for Updates…") { updater.checkNow() }
                .disabled(!updater.canCheck)
            Text("CallScribe \(updater.currentVersion)")
        } label: {
            Image(systemName: "gearshape")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.horizontal, 6)
        .help("Settings")
    }

    /// The active model, or for a file set by hand, its engine.
    private var speechModelName: String {
        if let model = state.models.activeModel { return model.name }
        guard let url = state.models.activeURL else { return "None" }
        return SpeechEngine.of(model: url.path) == .whisper ? "Whisper (own file)" : "Own file"
    }

    private var languagesSummary: String {
        state.languages.isEmpty ? "Any" : state.languages.map(SpokenLanguage.name).joined(separator: ", ")
    }
}

// MARK: - Speech model upgrades

/// A model downloading in the background, and the offer to move from Whisper
/// to Cohere Transcribe.
struct ModelUpgradeView: View {
    @ObservedObject var store: ModelStore
    @AppStorage("dismissedCohereOffer") private var dismissedOffer = false

    private static let recommended = ModelStore.available[0]

    var body: some View {
        if let pending = store.pending {
            VStack(alignment: .leading, spacing: 8) {
                if let failure = pending.failure {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(pending.model.name) wasn't installed")
                                .font(.callout.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(failure)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack(spacing: 12) {
                        Button("Try Again") { store.dismissFailure(); store.download(pending.model) }
                        Button("Dismiss") { store.dismissFailure() }
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text(pending.model.name)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if !pending.checking {
                            Button("Cancel") { store.cancel() }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                    }
                    if pending.checking {
                        ProgressView().progressViewStyle(.linear)
                    } else {
                        ProgressView(value: pending.progress)
                    }
                    Text(pending.checking
                         ? "Checking the download…"
                         : "Downloading, \(Int(pending.progress * 100)) % of \(pending.model.size). Keep recording meanwhile; it takes over once it's in.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Card(tint: pending.failure == nil ? .blue : .orange))
        } else if let active = store.activeURL, SpeechEngine.of(model: active.path) == .whisper,
                  ModelStore.downloaded(Self.recommended) == nil, !dismissedOffer {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Better transcripts with \(Self.recommended.name)")
                            .font(.callout.weight(.semibold))
                        Text("Fewer misheard words and about three times faster than Whisper. Still runs only on this Mac. One-time download, \(Self.recommended.size).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Button {
                        dismissedOffer = true
                    } label: {
                        Image(systemName: "xmark").font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Not now — it stays under ⚙︎ › Speech Model")
                }
                Button {
                    store.download(Self.recommended)
                } label: {
                    Label("Download \(Self.recommended.name)", systemImage: "arrow.down.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(FilledButtonStyle(tint: .blue, compact: true))
            }
            .padding(12)
            .background(Card(tint: .blue))
        }
    }
}

// MARK: - Video

struct VideoSection: View {
    @ObservedObject var recorder: ScreenRecorder
    /// The call being recorded, if any: a video then belongs to it.
    let call: ScreenRecorder.CallLink?
    let pick: (ScreenRecorder.Target) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionLabel(title: call == nil ? "Video" : "Add video to this call")
                Spacer()
                if !recorder.isActive { options }
            }
            content
            if let fraction = recorder.shrinking {
                HStack(spacing: 8) {
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .frame(width: 70)
                    Text("Making the video smaller · \(Int(fraction * 100)) %")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch recorder.state {
        case .idle:
            HStack(spacing: 8) {
                Button { pick(.screen) } label: {
                    Label("Screen", systemImage: "display").frame(maxWidth: .infinity)
                }
                .help(call == nil ? "Record a whole display, with sound." : "From now on, a whole display goes into this call's folder.")
                Button { pick(.window) } label: {
                    Label("Window", systemImage: "macwindow").frame(maxWidth: .infinity)
                }
                .help(call == nil ? "Record one window or app, with sound." : "From now on, one window goes into this call's folder.")
            }
            .font(.callout)
            .buttonStyle(SurfaceButtonStyle(cornerRadius: 9, padding: EdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10)))

        case .picking:
            HStack(spacing: 8) {
                Image(systemName: "cursorarrow.click.2").foregroundStyle(.purple)
                Text("Click the screen or window to record")
                    .font(.callout)
                Spacer(minLength: 4)
                Button("Cancel") { recorder.cancelPicking() }
                    .buttonStyle(.link)
                    .font(.callout)
            }
            .padding(10)
            .background(Card(tint: .purple))

        case .starting, .saving:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(recorder.state == .starting ? "Starting the video…" : "Saving the video…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

        case .recording(let since):
            HStack(spacing: 8) {
                Image(systemName: "record.circle.fill")
                    .foregroundStyle(.red)
                    .symbolEffect(.pulse)
                Text(call == nil ? "Screen" : "Video")
                    .font(.callout)
                    .lineLimit(1)
                TimelineView(.periodic(from: since, by: 1)) { context in
                    Text(Transcriber.clock(context.date.timeIntervalSince(since)))
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                }
                Spacer(minLength: 4)
                Button {
                    recorder.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(FilledButtonStyle(tint: .red, compact: true))
            }
            .padding(10)
            .background(Card(tint: .red))

        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Dismiss") { recorder.dismissError() }
                    .buttonStyle(.link)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Card(tint: .orange))
        }
    }

    /// Sound and size, in one small menu next to the section title.
    private var options: some View {
        Menu {
            Section("Sound in the video") {
                Toggle("Mac Sound (call, apps, videos)", isOn: $recorder.recordsSystemAudio)
                Toggle("Microphone (your voice)", isOn: $recorder.recordsMicrophone)
            }
            Section("Size") {
                Picker("Size", selection: $recorder.quality) {
                    ForEach(VideoQuality.allCases) { quality in
                        Text("\(quality.title) — \(quality.detail)").tag(quality)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: soundSymbol)
                Text(recorder.quality.shortName)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .controlSize(.small)
        .fixedSize()
        .help("Sound and size of the video")
    }

    private var soundSymbol: String {
        switch (recorder.recordsSystemAudio, recorder.recordsMicrophone) {
        case (true, true): return "speaker.wave.2.fill"
        case (true, false): return "speaker.wave.2"
        case (false, true): return "mic.fill"
        case (false, false): return "speaker.slash"
        }
    }
}

extension VideoQuality {
    var shortName: String {
        switch self {
        case .small: return "720p"
        case .standard: return "1080p"
        case .full: return "4K"
        }
    }
}

// MARK: - Building blocks

/// Small caps section heading.
struct SectionLabel: View {
    let title: String

    var body: some View {
        Text(title.uppercased())
            .font(.system(size: 10.5, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(.secondary)
    }
}

/// "● Ready", "● Call" (pulsing while recording).
struct StatusPill: View {
    let text: String
    let tint: Color
    var live = false

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tint)
                .frame(width: 7, height: 7)
                .opacity(live ? 1 : 0.9)
                .symbolEffect(.pulse, isActive: live)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(live ? tint : .secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(tint.opacity(0.13)))
    }
}

/// A line of reassurance or warning.
struct Note: View {
    let symbol: String
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.callout)
            .foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A rounded, faintly tinted surface.
struct Card: View {
    var tint: Color = .primary

    var body: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(tint.opacity(0.08))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(tint.opacity(0.16), lineWidth: 0.5))
    }
}

/// The big Call and Room buttons.
struct Tile: View {
    let symbol: String
    let tint: Color
    let title: String
    let subtitle: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(tint.gradient))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .buttonStyle(SurfaceButtonStyle(cornerRadius: 12))
    }
}

/// A light surface that brightens on hover and darkens when pressed.
struct SurfaceButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 9
    var padding = EdgeInsets()

    func makeBody(configuration: Configuration) -> some View {
        Styled(configuration: configuration, cornerRadius: cornerRadius, padding: padding)
    }

    private struct Styled: View {
        let configuration: Configuration
        let cornerRadius: CGFloat
        let padding: EdgeInsets
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            configuration.label
                .padding(padding)
                .contentShape(shape)
                .background(shape.fill(Color.primary.opacity(configuration.isPressed ? 0.14 : hovering ? 0.09 : 0.05)))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
                .opacity(isEnabled ? 1 : 0.45)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}

/// A solid, coloured button (Stop & Transcribe, Stop, Update).
struct FilledButtonStyle: ButtonStyle {
    let tint: Color
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(compact ? .callout.weight(.medium) : .system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.vertical, compact ? 4 : 8)
            .padding(.horizontal, compact ? 10 : 12)
            .background(
                RoundedRectangle(cornerRadius: compact ? 7 : 9, style: .continuous)
                    .fill(tint.gradient)
                    .brightness(configuration.isPressed ? -0.08 : 0))
            .contentShape(Rectangle())
    }
}

/// Rows in the recent list.
struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Styled(configuration: configuration)
    }

    private struct Styled: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : hovering ? 0.07 : 0)))
                .onHover { hovering = $0 }
        }
    }
}

/// Icon buttons in the bottom bar.
struct BarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Styled(configuration: configuration)
    }

    private struct Styled: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.callout)
                .foregroundStyle(hovering ? .primary : .secondary)
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : hovering ? 0.07 : 0)))
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - Model setup

struct ModelSetupView: View {
    @ObservedObject var store: ModelStore

    var body: some View {
        switch store.state {
        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 6) {
                Text("Downloading speech model…").font(.callout)
                ProgressView(value: progress)
                HStack {
                    Text("\(Int(progress * 100))%").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { store.cancel() }.buttonStyle(.link).font(.caption)
                }
            }

        case .checking:
            VStack(alignment: .leading, spacing: 6) {
                Text("Checking the download…").font(.callout)
                ProgressView().controlSize(.small)
            }

        case .missing, .failed, .ready:
            VStack(alignment: .leading, spacing: 8) {
                Text("One-time setup").font(.callout).bold()
                Text("CallScribe transcribes on your Mac, so it needs to download a speech model once. Nothing is ever sent to a server.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if case .failed(let message) = store.state {
                    Text(message).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                ForEach(ModelStore.offered) { model in
                    Button {
                        store.download(model)
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(model.name) · \(model.size)")
                            Text(model.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }
}
