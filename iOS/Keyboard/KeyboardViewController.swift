import SwiftUI
import UIKit
import SwipeCore
import SwipeKeyboardUI
import VoiceBridge

/// iOS keyboard extension entry point. Everything else lives in the shared
/// SwipeCore / SwipeKeyboardUI packages; this file only adapts the text proxy
/// and hosts the SwiftUI view.
final class KeyboardViewController: UIInputViewController {
    /// iOS often reuses the extension process between appearances; keep the
    /// language packs across controller instances instead of re-loading them.
    private static var packs: [LanguagePack]?

    private var model: KeyboardModel?
    private var voice: VoiceClient?
    private var heightConstraint: NSLayoutConstraint?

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
    }

    private func install(_ packs: [LanguagePack]) {
        let model = KeyboardModel(output: ProxyOutput(self), packs: packs)
        self.model = model
        voice = VoiceClient(controller: self, model: model)

        let host = UIHostingController(rootView: KeyboardView(model: model))
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        view.setNeedsLayout()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let width = view.bounds.width > 0 ? view.bounds.width : UIScreen.main.bounds.width
        let h = KeyboardView.height(forWidth: width)
        if let c = heightConstraint { c.constant = h } else {
            let c = view.heightAnchor.constraint(equalToConstant: h)
            c.priority = .defaultHigh
            c.isActive = true
            heightConstraint = c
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
}
