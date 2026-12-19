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
                Section("Как включить") {
                    Text("1. Настройки → Основные → Клавиатура → Клавиатуры → Новые клавиатуры → «Zvayb».")
                    Text("2. Там же нажмите «Zvayb» и включите «Разрешить полный доступ» — без него не работает голосовой ввод.")
                    Text("3. В любом поле ввода переключитесь на неё кнопкой 🌐.")
                    Button("Открыть Настройки") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
                Section {
                    NavigationLink("Свайп-набор и журнал") { TuningView() }
                    NavigationLink("Голосовой ввод и Claude") { SettingsView() }
                } footer: {
                    Text("🎤 на клавиатуре — надиктовать текст; 📷 — то же, плюс последний скриншот как контекст. Claude перескажет или переведёт на язык клавиатуры.")
                }
                Section("Попробовать") {
                    TextEditor(text: $text).frame(minHeight: 140)
                }
                if !session.lastTranscript.isEmpty {
                    Section("Последняя расшифровка") { Text(session.lastTranscript).foregroundColor(.secondary) }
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
                Label("Идёт запись", systemImage: "mic.fill").foregroundColor(.red)
                Text("Вернитесь в предыдущее приложение (◀ в левом верхнем углу) — запись продолжится, а «Готово» на клавиатуре вставит текст.")
                    .font(.callout)
                if !session.status.partial.isEmpty { Text(session.status.partial).foregroundColor(.secondary) }
                HStack {
                    Button("Отмена", role: .cancel) { session.cancel() }
                    Spacer()
                    Button("Готово") { session.stop() }.bold()
                }
                .buttonStyle(.borderless)
            } else {
                Label("Обрабатываю…", systemImage: "hourglass")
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
                Button("Проверить ключ") { Task { await checkKey() } }
                    .disabled(apiKey.isEmpty)
                if let check { Text(check).font(.callout).foregroundColor(.secondary) }
            } header: {
                Text("API-ключ Claude")
            } footer: {
                Text("Хранится в связке ключей iPhone и используется только приложением. Ключ создаётся на platform.claude.com.")
            }

            Section("Модель") {
                Picker("Модель", selection: $model) {
                    ForEach(AppSettings.models, id: \.self) { Text($0) }
                }
                Picker("Усилие (effort)", selection: $effort) {
                    ForEach(AppSettings.efforts, id: \.self) { Text($0) }
                }
                .disabled(model.hasPrefix("claude-haiku"))
            }

            Section {
                Picker("Язык речи", selection: $speechLocale) {
                    ForEach(AppSettings.speechLocales, id: \.0) { Text($0.1).tag($0.0) }
                }
                Picker("Держать микрофон", selection: $sessionMinutes) {
                    Text("Не держать").tag(0)
                    Text("1 мин").tag(1)
                    Text("5 мин").tag(5)
                    Text("15 мин").tag(15)
                }
                Picker("Скриншот не старше", selection: $screenshotMaxAge) {
                    Text("2 мин").tag(2)
                    Text("10 мин").tag(10)
                    Text("60 мин").tag(60)
                }
            } header: {
                Text("Диктовка")
            } footer: {
                Text("Пока микрофон «держится», следующая диктовка начинается прямо с клавиатуры, без перехода в приложение; в это время горит оранжевый индикатор микрофона. Скриншот — последний сделанный вами (боковая кнопка + громкость вверх).")
            }

            Section {
                TextEditor(text: $extra).frame(minHeight: 80)
            } header: {
                Text("Дополнительные указания")
            } footer: {
                Text("Например: «пиши на ты», «без эмодзи», «подписывайся Рауф».")
            }

            ExperimentalSection()

            Section("Разрешения") {
                PermissionRow(title: "Микрофон", granted: VoiceSession.micAuthorized) {
                    if #available(iOS 17, *) { _ = await AVAudioApplication.requestRecordPermission() }
                    else { await withCheckedContinuation { c in AVAudioSession.sharedInstance().requestRecordPermission { _ in c.resume() } } }
                    permissionsTick += 1
                }
                PermissionRow(title: "Распознавание речи", granted: SFSpeechRecognizer.authorizationStatus() == .authorized) {
                    await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { _ in c.resume() } }
                    permissionsTick += 1
                }
                PermissionRow(title: "Фото (для скриншотов)", granted: ScreenshotProvider.isAuthorized) {
                    _ = await ScreenshotProvider.requestAccess()
                    permissionsTick += 1
                }
            }
            .id(permissionsTick)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                permissionsTick += 1
            }
        }
        .navigationTitle("Голосовой ввод")
    }

    private func checkKey() async {
        check = "Проверяю…"
        do {
            let reply = try await ClaudeClient(apiKey: AppSettings.apiKey, model: model, effort: effort).ping()
            check = "Работает: \(model) ответил «\(reply)»"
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

    private func installed(_ path: String) -> Bool {
        guard let plugins = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(atPath: plugins.appendingPathComponent("SwipeKeyboardExt.appex/\(path)").path)
    }
    private var modelInstalled: Bool { installed("LM/ContextLM.mlmodelc") }
    private var encoderInstalled: Bool { installed("NN/SwipeEncoder.mlmodelc") }

    private var missing: String {
        let names = [modelInstalled ? nil : "контекстная модель", encoderInstalled ? nil : "нейросетевой декодер"].compactMap { $0 }
        return names.isEmpty ? "" : "\n\nНе установлено в этой сборке: " + names.joined(separator: ", ") + "."
    }

    var body: some View {
        Section {
            Toggle("Контекстная модель", isOn: $contextModel)
                .disabled(!modelInstalled)
                .onChange(of: contextModel) {
                    VoiceBridge.sharedDefaults?.set($0, forKey: VoiceBridge.contextModelKey)
                    VoiceBridge.settingsChanged()
                }
            Toggle("Учиться на исправлениях", isOn: $learn)
                .onChange(of: learn) {
                    VoiceBridge.sharedDefaults?.set($0, forKey: VoiceBridge.personalSwipesKey)
                    VoiceBridge.settingsChanged()
                }
            Button("Забыть выученные свайпы", role: .destructive) {
                for id in ["ru", "en"] {
                    if let url = VoiceBridge.personalSwipesURL(language: id) { try? FileManager.default.removeItem(at: url) }
                }
                VoiceBridge.settingsChanged()
            }
            Toggle("Нейросетевой декодер (RU)", isOn: $neuralDecoder)
                .disabled(!encoderInstalled)
                .onChange(of: neuralDecoder) {
                    VoiceBridge.sharedDefaults?.set($0, forKey: VoiceBridge.neuralDecoderKey)
                    VoiceBridge.settingsChanged()
                }
        } header: {
            Text("Экспериментально")
        } footer: {
            Text("«Учиться на исправлениях»: если вы удалили свайпнутое слово и набрали нужное буквами (или выбрали его в подсказках), клавиатура запомнит, как вы свайпаете это слово. Контекстная модель выбирает слово с учётом предыдущих слов; нейросетевой декодер лучше понимает неаккуратные свайпы. Если клавиатура начнёт тормозить или пропадать — выключите. При нехватке памяти или медленной работе они отключаются сами до перезапуска клавиатуры." + missing)
        }
    }
}

struct PermissionRow: View {
    let title: String
    let granted: Bool
    let request: () async -> Void

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            if granted {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            } else {
                Button("Разрешить") { Task { await request() } }
            }
        }
    }
}
