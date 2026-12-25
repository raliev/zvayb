import AVFoundation
import Speech
import SwiftUI
import VoiceBridge

/// Container app: iOS only installs keyboards that ship inside an app. It also
/// does the voice work the keyboard is not allowed to do (microphone, Claude).
@main
struct SwipeKeyboardApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var session = VoiceSession.shared

    var body: some Scene {
        WindowGroup {
            ContentView(session: session)
                .onOpenURL { _ in session.handleCommand() }
                .onAppear { session.activate() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { session.handleCommand() }
        }
    }
}

struct ContentView: View {
    @ObservedObject var session: VoiceSession
    @State private var text = ""

    var body: some View {
        NavigationStack {
            Form {
                if session.status.phase == .recording || session.status.phase == .processing {
                    RecordingSection(session: session)
                }
                Section("How to enable") {
                    Text("1. Settings → General → Keyboard → Keyboards → Add New Keyboard → “Zvayb”.")
                    Text("2. Tap “Zvayb” there and turn on “Allow Full Access” — voice input needs it.")
                    Text("3. In any text field, switch to it with the 🌐 key.")
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
                Section {
                    NavigationLink("Swipe typing and log") { TuningView() }
                    NavigationLink("Handwriting calibration") { CalibrationGameView() }
                    NavigationLink("Voice input and Claude") { SettingsView() }
                } footer: {
                    Text("🎤 on the keyboard dictates text; 📷 does the same and adds your latest screenshot as context. Claude rewrites or translates it into the keyboard’s language.")
                }
                Section("Try it") {
                    TextEditor(text: $text).frame(minHeight: 140)
                }
                if !session.lastTranscript.isEmpty {
                    Section("Last transcript") { Text(session.lastTranscript).foregroundColor(.secondary) }
                }
            }
            .navigationTitle("Zvayb")
        }
    }
}

struct RecordingSection: View {
    @ObservedObject var session: VoiceSession

    var body: some View {
        Section {
            if session.status.phase == .recording {
                Label("Recording", systemImage: "mic.fill").foregroundColor(.red)
                Text("Go back to the previous app (◀ in the top-left corner) — recording continues, and “Done” on the keyboard inserts the text.")
                    .font(.callout)
                if !session.status.partial.isEmpty { Text(session.status.partial).foregroundColor(.secondary) }
                HStack {
                    Button("Cancel", role: .cancel) { session.cancel() }
                    Spacer()
                    Button("Done") { session.stop() }.bold()
                }
                .buttonStyle(.borderless)
            } else {
                Label("Processing…", systemImage: "hourglass")
            }
        }
    }
}

struct SettingsView: View {
    @AppStorage(AppSettings.Key.model) private var model = AppSettings.models[0]
    @AppStorage(AppSettings.Key.effort) private var effort = "low"
    @AppStorage(AppSettings.Key.speechLocale) private var speechLocale = "ru-RU"
    @AppStorage(AppSettings.Key.sessionMinutes) private var sessionMinutes = 5
    @AppStorage(AppSettings.Key.screenshotMaxAge) private var screenshotMaxAge = 10
    @AppStorage(AppSettings.Key.extraInstructions) private var extra = ""
    @State private var apiKey = AppSettings.apiKey
    @State private var check: String?
    @State private var permissionsTick = 0

    var body: some View {
        Form {
            Section {
                SecureField("sk-ant-…", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: apiKey) { AppSettings.apiKey = $0 }
                Button("Check key") { Task { await checkKey() } }
                    .disabled(apiKey.isEmpty)
                if let check { Text(check).font(.callout).foregroundColor(.secondary) }
            } header: {
                Text("Claude API key")
            } footer: {
                Text("Stored in the iPhone keychain and used only by the app. Create a key at platform.claude.com.")
            }

            Section("Model") {
                Picker("Model", selection: $model) {
                    ForEach(AppSettings.models, id: \.self) { Text($0) }
                }
                Picker("Effort", selection: $effort) {
                    ForEach(AppSettings.efforts, id: \.self) { Text($0) }
                }
                .disabled(model.hasPrefix("claude-haiku"))
            }

            Section {
                Picker("Speech language", selection: $speechLocale) {
                    ForEach(AppSettings.speechLocales, id: \.0) { Text($0.1).tag($0.0) }
                }
                Picker("Keep microphone on", selection: $sessionMinutes) {
                    Text("Off").tag(0)
                    Text("1 min").tag(1)
                    Text("5 min").tag(5)
                    Text("15 min").tag(15)
                }
                Picker("Screenshot max age", selection: $screenshotMaxAge) {
                    Text("2 min").tag(2)
                    Text("10 min").tag(10)
                    Text("60 min").tag(60)
                }
            } header: {
                Text("Dictation")
            } footer: {
                Text("While the microphone stays on, the next dictation starts right from the keyboard without switching to the app; the orange microphone indicator is lit meanwhile. The screenshot is the latest one you took (side button + volume up).")
            }

            Section {
                TextEditor(text: $extra).frame(minHeight: 80)
            } header: {
                Text("Additional instructions")
            } footer: {
                Text("For example: “informal tone”, “no emoji”, “sign as Rauf”.")
            }

            ExperimentalSection()

            Section("Permissions") {
                PermissionRow(title: "Microphone", granted: VoiceSession.micAuthorized) {
                    if #available(iOS 17, *) { _ = await AVAudioApplication.requestRecordPermission() }
                    else { await withCheckedContinuation { c in AVAudioSession.sharedInstance().requestRecordPermission { _ in c.resume() } } }
                    permissionsTick += 1
                }
                PermissionRow(title: "Speech recognition", granted: SFSpeechRecognizer.authorizationStatus() == .authorized) {
                    await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { _ in c.resume() } }
                    permissionsTick += 1
                }
                PermissionRow(title: "Photos (for screenshots)", granted: ScreenshotProvider.isAuthorized) {
                    _ = await ScreenshotProvider.requestAccess()
                    permissionsTick += 1
                }
            }
            .id(permissionsTick)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                permissionsTick += 1
            }
        }
        .navigationTitle("Voice input")
    }

    private func checkKey() async {
        check = String(localized: "Checking…")
        do {
            let reply = try await ClaudeClient(apiKey: AppSettings.apiKey, model: model, effort: effort).ping()
            check = String(localized: "It works: \(model) replied “\(reply)”")
        } catch {
            check = error.localizedDescription
        }
    }
}

/// Experimental features the keyboard reads from the shared App Group settings.
struct ExperimentalSection: View {
    @State private var contextModel = VoiceBridge.sharedDefaults?.bool(forKey: VoiceBridge.contextModelKey) ?? false
    @State private var neuralDecoder = VoiceBridge.sharedDefaults?.bool(forKey: VoiceBridge.neuralDecoderKey) ?? false
    @State private var learn = VoiceBridge.sharedDefaults?.object(forKey: VoiceBridge.personalSwipesKey) as? Bool ?? true
    @State private var adaptive = VoiceBridge.sharedDefaults?.object(forKey: VoiceBridge.adaptiveLearningKey) as? Bool ?? true

    private func installed(_ path: String) -> Bool {
        guard let plugins = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(atPath: plugins.appendingPathComponent("SwipeKeyboardExt.appex/\(path)").path)
    }
    private var modelInstalled: Bool { installed("LM/ContextLM.mlmodelc") }
    private var encoderInstalled: Bool { installed("NN/SwipeEncoder.mlmodelc") }

    private var missing: String {
        let names = [modelInstalled ? nil : String(localized: "context model"),
                     encoderInstalled ? nil : String(localized: "neural decoder")].compactMap { $0 }
        let missingNames = names.joined(separator: ", ")
        return names.isEmpty ? "" : "\n\n" + String(localized: "Not installed in this build: \(missingNames).")
    }

    var body: some View {
        Section {
            Toggle("Context model", isOn: $contextModel)
                .disabled(!modelInstalled)
                .onChange(of: contextModel) {
                    VoiceBridge.sharedDefaults?.set($0, forKey: VoiceBridge.contextModelKey)
                    VoiceBridge.settingsChanged()
                }
            Toggle("Learn from corrections", isOn: $learn)
                .onChange(of: learn) {
                    VoiceBridge.sharedDefaults?.set($0, forKey: VoiceBridge.personalSwipesKey)
                    VoiceBridge.settingsChanged()
                }
            Toggle("Learn from retries and fixes", isOn: $adaptive)
                .disabled(!learn)
                .onChange(of: adaptive) {
                    VoiceBridge.sharedDefaults?.set($0, forKey: VoiceBridge.adaptiveLearningKey)
                    VoiceBridge.settingsChanged()
                }
            Button("Forget learned swipes", role: .destructive) {
                for id in ["ru", "en"] {
                    if let url = VoiceBridge.personalSwipesURL(language: id) { try? FileManager.default.removeItem(at: url) }
                }
                VoiceBridge.settingsChanged()
            }
            Toggle("Neural decoder (RU)", isOn: $neuralDecoder)
                .disabled(!encoderInstalled)
                .onChange(of: neuralDecoder) {
                    VoiceBridge.sharedDefaults?.set($0, forKey: VoiceBridge.neuralDecoderKey)
                    VoiceBridge.settingsChanged()
                }
        } header: {
            Text("Experimental")
        } footer: {
            Text("“Learn from corrections”: when you delete a swiped word and type the right one (or pick it from the suggestions), the keyboard remembers how you swipe that word. “Learn from retries and fixes”: also when you delete a swipe and swipe the word again until it comes out right, or fix the ending of a swiped word; a remembered swipe loses weight when you choose another word for it. The context model picks words using the previous words; the neural decoder understands sloppy swipes better. If the keyboard becomes slow or disappears, turn them off. They also switch themselves off until the keyboard restarts when memory is low or they are too slow." + missing)
        }
    }
}

struct PermissionRow: View {
    let title: LocalizedStringKey
    let granted: Bool
    let request: () async -> Void

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            } else {
                Button("Allow") { Task { await request() } }
            }
        }
    }
}
