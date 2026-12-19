import AppKit
import SwiftUI
import SwipeCore
import SwipeKeyboardUI
import SwipeLM

/// Stands in for the iOS text field (UITextDocumentProxy): the keyboard can
/// only insert, delete backwards and read the text before the cursor.
final class TextBuffer: ObservableObject, TextOutput {
    @Published var text = "" { didSet { cursor = min(cursor, text.count) } }
    /// Cursor position in characters.
    @Published var cursor = 0
    private var index: String.Index { text.index(text.startIndex, offsetBy: cursor) }
    var documentContextBeforeInput: String? { String(text[..<index]) }
    func insertText(_ s: String) { text.insert(contentsOf: s, at: index); cursor += s.count }
    func deleteBackward() {
        guard cursor > 0 else { return }
        text.remove(at: text.index(before: index)); cursor -= 1
    }
    func adjustTextPosition(byCharacterOffset offset: Int) { cursor = max(0, min(text.count, cursor + offset)) }
}

/// Appends each committed swipe to a JSONL file for `swipe-eval --log`.
final class SwipeLog {
    let url: URL
    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwipeKeyboard", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("swipes.jsonl")
    }
    func append(_ s: SwipeSample) {
        guard var data = try? SwipeSample.encoder.encode(s) else { return }
        data.append(0x0A)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}

final class AppState {
    let buffer = TextBuffer()
    let log = SwipeLog()
    let model: KeyboardModel
    let contextLM: ContextLM?

    init() {
        let packs: [LanguagePack]
        do { packs = try [LanguagePack.bundled(.russian), LanguagePack.bundled(.english)] }
        catch { fatalError("resources: \(error)") }
        model = KeyboardModel(output: buffer, packs: packs)
        // Context model exported by scripts/lm/export_coreml.py, if present.
        let lmDir = URL(fileURLWithPath: "iOS/LM")
        contextLM = FileManager.default.fileExists(atPath: lmDir.appendingPathComponent("ContextLM.mlmodelc").path)
            ? try? ContextLM(directory: lmDir) : nil
        model.contextScorer = contextLM
        model.personalSwipes = ["ru": PersonalSwipes(url: nil), "en": PersonalSwipes(url: nil)]   // in memory
        model.engine.onSwipeCommitted = { [log] in log.append($0) }
    }
}

@main
struct SwipeDemoApp: App {
    private let state = AppState()

    init() {
        // Running from `swift run` there is no app bundle; make it a regular
        // foreground app so the window gets focus.
        NSApplication.shared.setActivationPolicy(.regular)
        DispatchQueue.main.async { NSApplication.shared.activate(ignoringOtherApps: true) }
    }

    var body: some Scene {
        WindowGroup("Swibe") {
            DemoView(buffer: state.buffer, model: state.model, logPath: state.log.url.path, contextLM: state.contextLM)
        }
        .windowResizability(.contentSize)
    }
}

struct DemoView: View {
    @ObservedObject var buffer: TextBuffer
    @ObservedObject var model: KeyboardModel
    let logPath: String
    let contextLM: ContextLM?
    @State private var width: CGFloat = 560

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                ScrollView {
                    Text(buffer.text.isEmpty ? "Свайпайте мышью или трекпадом по клавиатуре…" : { var t = buffer.text; t.insert("▏", at: t.index(t.startIndex, offsetBy: buffer.cursor)); return t }())
                        .font(.system(size: 20))
                        .foregroundColor(buffer.text.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .textSelection(.enabled)
                        .padding(14)
                }
                .frame(height: 170)
                .background(Color(nsColor: .textBackgroundColor))
                HStack {
                    Button("Очистить") { buffer.text = ""; model.engine.commitPending(); model.refresh() }
                    Spacer()
                    Text("Ширина").foregroundColor(.secondary)
                    Slider(value: $width, in: 360...900).frame(width: 160)
                }
                .padding(8)
                KeyboardView(model: model)
                    .frame(width: width, height: KeyboardView.height(forWidth: width))
            }
            .frame(width: width)
            Divider()
            DebugPanel(model: model, logPath: logPath, contextLM: contextLM)
                .frame(width: 300)
        }
    }
}

struct DebugPanel: View {
    @ObservedObject var model: KeyboardModel
    let logPath: String
    let contextLM: ContextLM?
    @State private var useContext = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Кандидаты").font(.headline)
            Text(String(format: "декодирование: %.1f мс", model.lastDecodeMs))
                .font(.caption).foregroundColor(.secondary)
            if let contextLM {
                Toggle("Контекстная модель", isOn: $useContext)
                    .onChange(of: useContext) { model.contextScorer = $0 ? contextLM : nil }
                Text(String(format: "контекст: %.1f мс", model.lastContextMs))
                    .font(.caption).foregroundColor(.secondary)
            } else {
                Text("Контекстная модель не найдена (iOS/LM)").font(.caption).foregroundColor(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
                GridRow {
                    Text("слово"); Text("цена"); Text("")
                }
                .font(.caption.bold()).foregroundColor(.secondary)
                ForEach(Array(model.lastCandidates.enumerated()), id: \.offset) { _, c in
                    GridRow {
                        Text(c.word).lineLimit(1)
                        Text(String(format: "%.1f", c.distance)).monospacedDigit()
                        Text(c.isKnown ? "" : "собрано").foregroundColor(.orange)
                    }
                    .font(.system(size: 12))
                }
            }
            Spacer()
            Text("Лог свайпов (для swipe-eval --log):").font(.caption).foregroundColor(.secondary)
            Text(logPath).font(.system(size: 10)).textSelection(.enabled).foregroundColor(.secondary)
        }
        .padding(12)
    }
}
