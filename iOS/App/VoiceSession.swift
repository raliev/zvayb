import AVFoundation
import Speech
import UIKit
import VoiceBridge

/// Records dictation for the keyboard, transcribes it on device and rewrites
/// it with Claude.
///
/// The keyboard opens the app for the first dictation; the app starts the
/// microphone and keeps running in the background (audio background mode)
/// while the user goes back to their chat. For `sessionMinutes` afterwards the
/// microphone stays armed, so later dictations start straight from the keyboard.
@MainActor
final class VoiceSession: ObservableObject {
    static let shared = VoiceSession()

    @Published private(set) var status = VoiceBridge.Status()
    @Published private(set) var lastTranscript = ""

    private let engine = AVAudioEngine()
    private let sink = BufferSink()
    private var engineRunning = false
    private var recognitionTask: SFSpeechRecognitionTask?
    private var transcript = ""
    private var finalWaiter: CheckedContinuation<Void, Never>?
    private var current: VoiceBridge.Request?
    private var processing: Task<Void, Never>?
    private var commandObserver: DarwinObserver?
    private var heartbeat: Timer?
    private var lastCommand = Date.distantPast
    private var lastPartialPublish = Date.distantPast

    func activate() {
        guard commandObserver == nil else { return }
        commandObserver = VoiceBridge.observeCommands { [weak self] in self?.handleCommand() }
        handleCommand()
    }

    /// Reads the keyboard's latest command; called on Darwin notifications and
    /// when the app is opened from the keyboard.
    func handleCommand() {
        guard let msg = VoiceBridge.readCommand() else { return }
        guard msg.sent > lastCommand else { return }
        let age = Date().timeIntervalSince(msg.sent)
        guard age < 60 else {
            VoiceBridge.log("app", "ignored stale \(msg.command) (\(Int(age))s old)")
            lastCommand = msg.sent
            return
        }
        lastCommand = msg.sent
        VoiceBridge.log("app", "command \(msg.command) age=\(String(format: "%.1f", age))s appState=\(UIApplication.shared.applicationState.rawValue) engine=\(engineRunning)")
        switch msg.command {
        case .start: if let r = msg.request { start(r) }
        case .stop: stop()
        case .cancel: cancel()
        case .release: release()
        }
    }

    var isRecording: Bool { status.phase == .recording }

    // MARK: Commands

    func start(_ request: VoiceBridge.Request) {
        cancelWork()
        current = request
        status = VoiceBridge.Status()
        status.requestID = request.id

        guard !AppSettings.apiKey.isEmpty else { return fail(String(localized: "Enter your Claude API key in the Zvayb app")) }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized, Self.micAuthorized else {
            return fail(String(localized: "Open Zvayb and allow the microphone and speech recognition"))
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: AppSettings.speechLocale)),
              recognizer.isAvailable else { return fail(String(localized: "Speech recognition is unavailable right now")) }

        do { try startEngine() } catch {
            VoiceBridge.log("app", "startEngine failed: \(error)")
            return fail(String(localized: "Couldn’t turn on the microphone. Open Zvayb and try again"))
        }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        transcript = ""
        recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? (error != nil)
            if let error { VoiceBridge.log("app", "recognition error: \(error.localizedDescription)") }
            Task { @MainActor in self?.recognized(text, isFinal: isFinal) }
        }
        sink.request = req

        status.phase = .recording
        publish()
        VoiceBridge.log("app", "recording, onDevice=\(req.requiresOnDeviceRecognition)")
    }

    func stop() {
        guard status.phase == .recording, let request = current else { return }
        sink.request?.endAudio()
        sink.request = nil
        status.phase = .processing
        publish()

        let background = UIApplication.shared.beginBackgroundTask(withName: "dictation")
        processing = Task { [weak self] in
            guard let self else { return }
            await self.waitForFinalTranscript(timeout: 3)
            await self.process(request)
            self.recognitionTask = nil
            self.armOrShutDown()
            UIApplication.shared.endBackgroundTask(background)
        }
    }

    func cancel() {
        cancelWork()
        status.phase = .idle
        status.partial = ""
        publish()
        armOrShutDown()
    }

    /// Turns the microphone off now instead of waiting for the session to expire.
    func release() {
        guard status.phase != .recording && status.phase != .processing else { return }
        stopEngine()
        status.phase = .idle
        publish()
    }

    private func cancelWork() {
        sink.request = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        processing?.cancel()
        processing = nil
        finalWaiter?.resume()
        finalWaiter = nil
    }

    // MARK: Recognition and processing

    private func recognized(_ text: String?, isFinal: Bool) {
        if let text { transcript = text }
        if status.phase == .recording, Date().timeIntervalSince(lastPartialPublish) > 0.3 {
            lastPartialPublish = Date()
            status.partial = transcript
            publish()
        }
        if isFinal { finalWaiter?.resume(); finalWaiter = nil }
    }

    private func waitForFinalTranscript(timeout: Double) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            finalWaiter = cont
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finalWaiter?.resume()
                self?.finalWaiter = nil
            }
        }
    }

    private func process(_ request: VoiceBridge.Request) async {
        let dictation = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        lastTranscript = dictation
        VoiceBridge.log("app", "transcript \(dictation.count) chars")
        guard !dictation.isEmpty else { return fail(String(localized: "Couldn’t recognize any speech")) }

        var screenshot: Data?
        if request.withScreenshot {
            screenshot = await ScreenshotProvider.latest(maxAge: TimeInterval(AppSettings.screenshotMaxAgeMinutes * 60))
            VoiceBridge.log("app", "screenshot: \(screenshot.map { "\($0.count / 1024) KB" } ?? "none") photosAuthorized=\(ScreenshotProvider.isAuthorized)")
            if screenshot == nil {
                if !ScreenshotProvider.isAuthorized {
                    return fail(String(localized: "Allow Zvayb to access Photos to send screenshots"))
                }
                if ScreenshotProvider.isLimited {
                    return fail(String(localized: "Zvayb can see only selected photos — give it full Photos access in Settings"))
                }
                return fail(String(localized: "No recent screenshot. Take one (side button + volume up) and tap 📷 again"))
            }
        }

        let client = ClaudeClient(apiKey: AppSettings.apiKey, model: AppSettings.model, effort: AppSettings.effort)
        let language = request.language == "en" ? "English" : "Russian"
        do {
            let text = try await client.rewrite(dictation: dictation, language: language, context: request.context,
                                                screenshotJPEG: screenshot, extra: AppSettings.extraInstructions)
            guard !Task.isCancelled else { return }
            status.phase = .done
            status.result = text
            status.partial = ""
            publish()
        } catch {
            guard !Task.isCancelled else { return }
            fail(error.localizedDescription)
        }
    }

    private func fail(_ message: String) {
        VoiceBridge.log("app", "fail: \(message)")
        status.phase = .failed
        status.error = message
        publish()
        armOrShutDown()
    }

    // MARK: Microphone session

    static var micAuthorized: Bool {
        if #available(iOS 17, *) { return AVAudioApplication.shared.recordPermission == .granted }
        return AVAudioSession.sharedInstance().recordPermission == .granted
    }

    private func startEngine() throws {
        guard !engineRunning else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let sink = self.sink
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
            sink.append(buffer)
        }
        engine.prepare()
        try engine.start()
        engineRunning = true
        startHeartbeat()
    }

    private func stopEngine() {
        guard engineRunning else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        engineRunning = false
        heartbeat?.invalidate()
        heartbeat = nil
        status.armedUntil = nil
        publish(notify: false)
    }

    /// After a dictation keep the microphone armed for a while, or release it.
    private func armOrShutDown() {
        let minutes = AppSettings.sessionMinutes
        if minutes > 0 && engineRunning {
            status.armedUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
            publish(notify: false)
        } else {
            stopEngine()
        }
    }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        let busy = status.phase == .recording || status.phase == .processing
        if !busy, let until = status.armedUntil, until < Date() {
            stopEngine()
        } else {
            if status.armedUntil == nil || busy {
                status.armedUntil = Date().addingTimeInterval(TimeInterval(max(AppSettings.sessionMinutes, 1) * 60))
            }
            publish(notify: false)   // heartbeat: tells the keyboard the app is alive
        }
    }

    private func publish(notify: Bool = true) {
        VoiceBridge.publish(status, notify: notify)
        objectWillChange.send()
    }
}

/// Hands audio buffers from the realtime tap thread to the active recognition request.
private final class BufferSink: @unchecked Sendable {
    private let lock = NSLock()
    private var _request: SFSpeechAudioBufferRecognitionRequest?

    var request: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.lock(); defer { lock.unlock() }; return _request }
        set { lock.lock(); _request = newValue; lock.unlock() }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); let r = _request; lock.unlock()
        r?.append(buffer)
    }
}
