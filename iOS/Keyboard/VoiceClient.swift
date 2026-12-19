import UIKit
import SwipeKeyboardUI
import VoiceBridge

/// Keyboard side of voice input: sends commands to the container app, follows
/// its status and inserts the finished text. The keyboard itself never touches
/// the microphone or the network (iOS doesn't allow the former).
final class VoiceClient {
    private weak var controller: UIInputViewController?
    private let model: KeyboardModel
    private var pendingID: UUID?
    private var startedAt = Date()
    private var observer: DarwinObserver?
    private var timer: Timer?
    private var armedTimer: Timer?

    init(controller: UIInputViewController, model: KeyboardModel) {
        self.controller = controller
        self.model = model
        model.onVoiceStart = { [weak self] in self?.start(withScreenshot: $0) }
        model.onVoiceStop = { [weak self] in self?.stop() }
        model.onVoiceCancel = { [weak self] in self?.cancel() }
        model.onVoiceRelease = { [weak self] in self?.release() }
    }

    func release() {
        VoiceBridge.send(.init(.release))
        model.micArmed = false
        armedTimer?.invalidate()
        armedTimer = nil
    }

    /// Shows the "mic is still on" state while the app keeps the session armed.
    private func watchArmed() {
        guard VoiceBridge.isAvailable else { return }
        model.micArmed = VoiceBridge.readStatus().isArmed
        armedTimer?.invalidate()
        armedTimer = nil
        guard model.micArmed else { return }
        armedTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            guard let self else { return t.invalidate() }
            self.model.micArmed = VoiceBridge.readStatus().isArmed
            if !self.model.micArmed { t.invalidate(); self.armedTimer = nil }
        }
    }

    func start(withScreenshot: Bool) {
        // The shared container is what matters; hasFullAccess can be stale
        // until iOS restarts the extension, so it only refines the message.
        switch VoiceBridge.checkAvailability() {
        case .ok:
            break
        case .noContainer:
            model.voiceState = .error(String(localized: "No shared App Group folder — reinstall the app"))
            return
        case .notWritable(let reason):
            let fullAccess = controller?.hasFullAccess == true
            model.voiceState = .error(fullAccess
                ? String(localized: "Full Access is on, but the shared folder is unavailable: \(reason)")
                : String(localized: "Turn on “Allow Full Access” for Swibe and switch keyboards with 🌐"))
            return
        }
        let context = String((controller?.textDocumentProxy.documentContextBeforeInput ?? "").suffix(600))
        let request = VoiceBridge.Request(language: model.language.id, withScreenshot: withScreenshot, context: context)
        pendingID = request.id
        startedAt = Date()
        model.voiceState = .starting(hint: nil)

        let status = VoiceBridge.readStatus()
        let armed = status.isArmed
        VoiceBridge.log("kbd", "start screenshot=\(withScreenshot) armed=\(armed) phase=\(status.phase) heartbeatAge=\(Int(Date().timeIntervalSince(status.updated)))s")
        VoiceBridge.send(.init(.start, request: request))
        if !armed { openApp() }
        follow()
    }

    func stop() {
        VoiceBridge.log("kbd", "stop")
        VoiceBridge.send(.init(.stop))
        model.voiceState = .processing
    }

    func cancel() {
        VoiceBridge.log("kbd", "cancel")
        VoiceBridge.send(.init(.cancel))
        finish(.idle)
    }

    /// Called when the keyboard reappears (e.g. after returning from the app).
    func resume() {
        if pendingID != nil { follow(); poll() } else { watchArmed() }
    }

    private func follow() {
        if observer == nil { observer = VoiceBridge.observeStatus { [weak self] in self?.poll() } }
        if timer == nil {
            // Darwin notifications can be missed while the keyboard is hidden; poll as a backup.
            timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in self?.poll() }
        }
    }

    private func poll() {
        guard let id = pendingID else { return }
        let status = VoiceBridge.readStatus()
        guard status.requestID == id else {
            let waited = Date().timeIntervalSince(startedAt)
            if waited > 30 {
                VoiceBridge.log("kbd", "timeout: app never picked up the request")
                finish(.error(String(localized: "Swibe didn’t respond. Open it and try again")))
            } else if waited > 4, case .starting(nil) = model.voiceState {
                VoiceBridge.log("kbd", "no response after 4s")
                // The app still picks the command up if opened within a minute.
                model.voiceState = .starting(hint: String(localized: "The app isn’t responding — open Swibe manually and come back"))
            }
            return
        }
        switch status.phase {
        case .recording:
            model.voiceState = .recording(partial: status.partial)
        case .processing:
            model.voiceState = .processing
        case .done:
            VoiceBridge.log("kbd", "done, inserting \(status.result?.count ?? 0) chars")
            if let text = status.result { model.engine.insertPhrase(text) }
            finish(.idle)
        case .failed:
            VoiceBridge.log("kbd", "failed: \(status.error ?? "?")")
            finish(.error(status.error ?? String(localized: "Error")))
        case .idle:
            break
        }
    }

    private func finish(_ state: VoiceUIState) {
        pendingID = nil
        timer?.invalidate()
        timer = nil
        model.voiceState = state
        watchArmed()
    }

    /// Keyboards can't call UIApplication.open; walking the responder chain to
    /// the extension's application object and invoking the selector works.
    private func openApp() {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = controller
        while let r = responder {
            if r.responds(to: selector), r is UIApplication {
                typealias Open = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                let open = unsafeBitCast(r.method(for: selector), to: Open.self)
                open(r, selector, VoiceBridge.appURL as NSURL, NSDictionary(), nil)
                VoiceBridge.log("kbd", "openURL sent via \(type(of: r))")
                return
            }
            responder = r.next
        }
        VoiceBridge.log("kbd", "openURL: no UIApplication in responder chain")
        model.voiceState = .error(String(localized: "Open the Swibe app manually and come back here"))
    }
}
