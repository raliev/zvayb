import SwiftUI
import UIKit
import SwipeCore
import SwipeKeyboardUI
import SwipeLM
import VoiceBridge

/// iOS keyboard extension entry point. Everything else lives in the shared
/// SwipeCore / SwipeKeyboardUI packages; this file only adapts the text proxy
/// and hosts the SwiftUI view.
final class KeyboardViewController: UIInputViewController {
    /// iOS often reuses the extension process between appearances; keep the
    /// language packs across controller instances instead of re-loading them.
    private static var packs: [LanguagePack]?
    private static var contextLM: ContextLM?
    private static var encoder: SwipeEncoderModel?
    /// Set after a memory warning: stay on the plain decoder until the extension restarts.
    private static var contextModelBlocked = false

    private var model: KeyboardModel?
    private var voice: VoiceClient?
    private var heightConstraint: NSLayoutConstraint?
    /// Profiles from the App Group; used only in portrait, where they were measured.
    private var loadedProfiles: [String: HandwritingProfile] = [:]
    private var landscape = false
    private var settingsObserver: DarwinObserver?
    private var journalEnabled = true
    private var journalLimit = VoiceBridge.defaultSwipeLogLimit

    override func viewDidLoad() {
        super.viewDidLoad()
        if let packs = Self.packs {
            install(packs)
        } else {
            // Word lists for tap completions take ~100 ms to parse; do it off
            // the main thread so the keyboard frame appears immediately. The
            // decoder models are memory-mapped and open instantly.
            DispatchQueue.global(qos: .userInitiated).async {
                guard let packs = try? [LanguagePack.bundled(.russian), LanguagePack.bundled(.english)] else { return }
                DispatchQueue.main.async {
                    Self.packs = packs
                    self.install(packs)
                }
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        voice?.resume()
        applySettings()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Settle the last swipe so it reaches the journal.
        model?.engine.commitPending()
    }

    /// Re-reads everything the app lets the user change.
    private func applySettings() {
        guard let model else { return }
        let d = VoiceBridge.sharedDefaults
        model.tuning = DecoderTuning.load(from: d)
        model.engine.spaceBeforeTapAfterSwipe = d?.object(forKey: VoiceBridge.spaceAfterSwipeKey) as? Bool ?? true
        model.engine.adaptiveLearning = d?.object(forKey: VoiceBridge.adaptiveLearningKey) as? Bool ?? true
        model.retryFusion = d?.object(forKey: VoiceBridge.retryFusionKey) as? Bool ?? true
        model.tempoAdaptation = d?.object(forKey: VoiceBridge.tempoAdaptationKey) as? Bool ?? true
        journalEnabled = d?.object(forKey: VoiceBridge.swipeLogKey) as? Bool ?? true
        journalLimit = d?.object(forKey: VoiceBridge.swipeLogLimitKey) as? Int ?? VoiceBridge.defaultSwipeLogLimit
        updateProfiles(model)
        updateContextModel()
    }

    /// Loads the handwriting profiles (calibration game output) from the App
    /// Group. A profile from another keyboard width is ignored: the model is
    /// tied to the keyboard it was measured on (cal.md).
    private func updateProfiles(_ model: KeyboardModel) {
        var profiles: [String: HandwritingProfile] = [:]
        for lang in ["ru", "en"] {
            guard let url = VoiceBridge.handwritingProfileURL(language: lang),
                  let p = HandwritingProfile.load(url: url),
                  abs(p.keyboardWidth - (model.packs.first?.layout.width ?? 11)) < 0.01 else { continue }
            profiles[lang] = p
        }
        loadedProfiles = profiles
        model.profiles = landscape ? [:] : profiles
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        if Self.contextLM != nil || Self.encoder != nil {
            VoiceBridge.log("kbd", "memory warning: unloading experimental models")
            model?.contextScorer = nil
            model?.decoderOverrides = [:]
            Self.contextLM = nil
            Self.encoder = nil
            Self.contextModelBlocked = true
        }
    }

    /// Loads or drops the experimental context model and neural decoder per the app's settings.
    private func updateContextModel() {
        guard let model else { return }
        updateNeuralDecoder(model)
        updatePersonalSwipes(model)
        let enabled = VoiceBridge.sharedDefaults?.bool(forKey: VoiceBridge.contextModelKey) == true
            && !Self.contextModelBlocked
        guard enabled else {
            model.contextScorer = nil
            Self.contextLM = nil
            return
        }
        if let lm = Self.contextLM { model.contextScorer = lm; return }
        guard let dir = ContextLM.locate(in: Bundle(for: Self.self)) else {
            VoiceBridge.log("kbd", "context model enabled but not installed")
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let t = Date()
            let lm = try? ContextLM(directory: dir)
            let ms = Int(Date().timeIntervalSince(t) * 1000)
            DispatchQueue.main.async {
                VoiceBridge.log("kbd", lm == nil ? "context model failed to load" : "context model loaded in \(ms) ms")
                Self.contextLM = lm
                model.contextScorer = lm
            }
        }
    }

    private func install(_ packs: [LanguagePack]) {
        let model = KeyboardModel(output: ProxyOutput(self), packs: packs)
        self.model = model
        voice = VoiceClient(controller: self, model: model)
        model.onDiagnostics = { VoiceBridge.log("kbd", $0) }
        model.engine.onSwipeCommitted = { [weak self] sample in
            guard let self, self.journalEnabled, let line = try? SwipeSample.encoder.encode(sample) else { return }
            SwipeJournal.append(line, keep: self.journalLimit)
        }
        // Sliders in the app take effect while its own test field is in use.
        settingsObserver = VoiceBridge.observeSettings { [weak self] in self?.applySettings() }

        let host = UIHostingController(rootView: KeyboardView(model: model))
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            // Landscape on Face ID iPhones: keep keys clear of the rounded corners.
            host.view.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        view.setNeedsLayout()
        applySettings()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let screen = UIScreen.main.bounds.size
        let width = view.safeAreaLayoutGuide.layoutFrame.width > 0 ? view.safeAreaLayoutGuide.layoutFrame.width
            : (view.bounds.width > 0 ? view.bounds.width : screen.width)
        // Landscape: proportional keys would cover the whole screen. Cap the
        // keyboard to about half the screen height, like the system one; the
        // keys get flatter but keep the full width.
        let landscape = screen.width > screen.height
        if landscape != self.landscape {
            // The handwriting profile was measured on portrait-shaped keys (cal.md).
            self.landscape = landscape
            model?.profiles = landscape ? [:] : loadedProfiles
        }
        let h = KeyboardView.height(forWidth: width, maxHeight: landscape ? (screen.height * 0.48).rounded() : .infinity)
        if let c = heightConstraint { c.constant = h } else {
            let c = view.heightAnchor.constraint(equalToConstant: h)
            c.priority = .defaultHigh
            c.isActive = true
            heightConstraint = c
        }
    }

    private func updatePersonalSwipes(_ model: KeyboardModel) {
        let enabled = VoiceBridge.sharedDefaults?.object(forKey: VoiceBridge.personalSwipesKey) as? Bool ?? true
        guard enabled else { model.personalSwipes = [:]; return }
        // Reload from disk each time: the app may have cleared the memory.
        var stores: [String: PersonalSwipes] = [:]
        for pack in model.packs {
            stores[pack.language.id] = PersonalSwipes(url: VoiceBridge.personalSwipesURL(language: pack.language.id))
        }
        model.personalSwipes = stores
    }

    private func updateNeuralDecoder(_ model: KeyboardModel) {
        let enabled = VoiceBridge.sharedDefaults?.bool(forKey: VoiceBridge.neuralDecoderKey) == true
            && !Self.contextModelBlocked
        guard enabled, let ru = model.packs.first(where: { $0.language == .russian }) else {
            model.decoderOverrides = [:]
            Self.encoder = nil
            return
        }
        let install = { (encoder: SwipeEncoderModel) in
            let beam = (ru.decoder as? HybridDecoder)?.beam ?? (ru.decoder as? BeamDecoder)
            guard let beam else { return }
            model.decoderOverrides = ["ru": NeuralDecoder(base: ru.decoder, beamDecoder: beam, encoder: encoder)]
        }
        if let e = Self.encoder { install(e); return }
        guard let dir = SwipeEncoderModel.locate(in: Bundle(for: Self.self)) else {
            VoiceBridge.log("kbd", "neural decoder enabled but not installed")
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let t = Date()
            let e = try? SwipeEncoderModel(directory: dir)
            let ms = Int(Date().timeIntervalSince(t) * 1000)
            DispatchQueue.main.async {
                VoiceBridge.log("kbd", e == nil ? "neural decoder failed to load" : "neural decoder loaded in \(ms) ms")
                Self.encoder = e
                if let e { install(e) }
            }
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        model?.refresh()
    }
}

/// UITextDocumentProxy already has exactly the methods TextOutput needs.
private final class ProxyOutput: TextOutput {
    weak var controller: UIInputViewController?
    init(_ c: UIInputViewController) { controller = c }
    private var proxy: UITextDocumentProxy? { controller?.textDocumentProxy }
    var documentContextBeforeInput: String? { proxy?.documentContextBeforeInput }
    func insertText(_ text: String) { proxy?.insertText(text) }
    func deleteBackward() { proxy?.deleteBackward() }
    func adjustTextPosition(byCharacterOffset offset: Int) { proxy?.adjustTextPosition(byCharacterOffset: offset) }
}
