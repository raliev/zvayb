import SwiftUI
import SwipeCore

/// The keyboard itself: suggestion bar, keys, swipe trail. Pure SwiftUI, so
/// the same view runs in the macOS demo and in the iOS keyboard extension.
public struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel
    @Environment(\.colorScheme) private var scheme

    public static let suggestionBarHeight: CGFloat = 40

    public init(model: KeyboardModel) { self.model = model }

    /// Height for a given width; the extension uses it to size its input view.
    /// All layouts share the same proportions, so pages and languages don't jump.
    public static func height(forWidth w: CGFloat, layout: KeyboardLayout = .russian) -> CGFloat {
        w / CGFloat(layout.width) * CGFloat(layout.height) + suggestionBarHeight
    }

    public var body: some View {
        GeometryReader { geo in
            let scale = geo.size.width / CGFloat(model.layout.width)
            VStack(spacing: 0) {
                SuggestionBar(model: model)
                    .frame(height: Self.suggestionBarHeight)
                ZStack(alignment: .topLeading) {
                    ForEach(model.layout.keys) { key in
                        KeyCap(key: key, shift: model.shift, scheme: scheme)
                            .opacity(model.cursorMode ? 0.35 : 1)   // space-bar trackpad, like iOS
                            .frame(width: CGFloat(key.frame.w) * scale, height: CGFloat(key.frame.h) * scale)
                            .offset(x: CGFloat(key.frame.x) * scale, y: CGFloat(key.frame.y) * scale)
                    }
                    Trail(points: model.trail, scale: scale)
                    if let lp = model.longPress, let key = model.layout.keys.first(where: { $0.id == lp.keyID }) {
                        // Long-press alternate, shown above the key.
                        Text(lp.text)
                            .font(.system(size: 26))
                            .frame(width: max(CGFloat(key.frame.w) * scale, 44), height: CGFloat(key.frame.h) * scale * 0.9)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Palette.key(scheme)).shadow(radius: 2))
                            .offset(x: CGFloat(key.frame.x) * scale, y: CGFloat(key.frame.y - key.frame.h) * scale)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: geo.size.width, height: CGFloat(model.layout.height) * scale, alignment: .topLeading)
                .overlay(TouchSurface(model: model, scale: scale))
            }
        }
        .background(Palette.background(scheme))
    }
}

struct SuggestionBar: View {
    @ObservedObject var model: KeyboardModel

    var body: some View {
        if model.voiceState != .idle {
            VoiceBar(model: model)
        } else {
            HStack(spacing: 0) {
                if model.voiceEnabled {
                    ToolButton(symbol: "mic.fill", tint: model.micArmed ? .orange : .secondary) {
                        model.onVoiceStart?(false)
                    }
                    if model.micArmed {
                        ToolButton(symbol: "mic.slash") { model.onVoiceRelease?() }
                    }
                }
                suggestionsRow
                if model.voiceEnabled {
                    ToolButton(symbol: "camera.viewfinder") { model.onVoiceStart?(true) }
                }
            }
        }
    }

    private var suggestionsRow: some View {
        HStack(spacing: 0) {
            ForEach(Array(model.suggestions.prefix(3).enumerated()), id: \.offset) { i, word in
                if i > 0 { Divider().padding(.vertical, 8) }
                Button { model.selectSuggestion(at: i) } label: {
                    Text(word)
                        .font(.system(size: 17, weight: i == model.activeSuggestion ? .semibold : .regular))
                        .italic(model.isGuessed(word))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
    }
}

struct ToolButton: View {
    let symbol: String
    var tint: Color = .secondary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17))
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundColor(tint)
    }
}

/// Replaces the suggestions while dictation is recorded and processed.
struct VoiceBar: View {
    @ObservedObject var model: KeyboardModel

    var body: some View {
        HStack(spacing: 8) {
            switch model.voiceState {
            case .starting(let hint):
                ProgressView().scaleEffect(0.7)
                Group { if let hint { Text(hint) } else { Text("Starting recording…", bundle: .module) } }
                    .font(.system(size: hint == nil ? 15 : 13))
                    .lineLimit(2).foregroundColor(.secondary)
                Spacer()
                cancel
            case .recording(let partial):
                Circle().fill(Color.red).frame(width: 10, height: 10)
                Group { if partial.isEmpty { Text("Speak…", bundle: .module) } else { Text(partial) } }
                    .lineLimit(1).truncationMode(.head)
                    .foregroundColor(partial.isEmpty ? .secondary : .primary)
                Spacer(minLength: 4)
                cancel
                Button { model.onVoiceStop?() } label: {
                    Text("Done", bundle: .module).bold()
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Capsule().fill(Color.accentColor))
                        .foregroundColor(.white)
                }
                .buttonStyle(.plain)
            case .processing:
                ProgressView().scaleEffect(0.7)
                Text("Processing…", bundle: .module).foregroundColor(.secondary)
                Spacer()
                cancel
            case .error(let message):
                Image(systemName: "exclamationmark.triangle").foregroundColor(.orange)
                Text(message).font(.system(size: 13)).lineLimit(2)
                Spacer()
                Button { model.voiceState = .idle } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
            case .idle:
                EmptyView()
            }
        }
        .font(.system(size: 15))
        .padding(.horizontal, 10)
    }

    private var cancel: some View {
        Button { model.onVoiceCancel?() } label: {
            Image(systemName: "xmark.circle.fill").font(.system(size: 20)).foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
    }
}

struct KeyCap: View {
    let key: Key
    let shift: InputEngine.Shift
    let scheme: ColorScheme

    var body: some View {
        let special: Bool = {
            switch key.kind { case .letter, .symbol, .space: return false; default: return true }
        }()
        RoundedRectangle(cornerRadius: 5)
            .fill(special ? Palette.specialKey(scheme) : Palette.key(scheme))
            .shadow(color: .black.opacity(0.25), radius: 0, x: 0, y: 1)
            .overlay(Text(title).font(.system(size: fontSize)).foregroundColor(.primary))
            .padding(.horizontal, 3)
            .padding(.vertical, 5)
            .allowsHitTesting(false)
    }

    private var title: String {
        switch key.kind {
        case .letter(let c): return shift == .off ? String(c) : String(c).uppercased()
        case .shift: return shift == .locked ? "⇪" : (shift == .once ? "⬆︎" : "⇧")
        default: return key.label
        }
    }

    private var fontSize: CGFloat {
        switch key.kind {
        case .letter, .symbol: return 22
        case .space, .page, .nextLanguage: return 15
        default: return 19
        }
    }
}

struct Trail: View {
    let points: [Pt]
    let scale: CGFloat

    var body: some View {
        Path { path in
            guard let first = points.first else { return }
            path.move(to: CGPoint(x: CGFloat(first.x) * scale, y: CGFloat(first.y) * scale))
            for p in points.dropFirst() { path.addLine(to: CGPoint(x: CGFloat(p.x) * scale, y: CGFloat(p.y) * scale)) }
        }
        .stroke(Color.accentColor.opacity(0.7), style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
        .allowsHitTesting(false)
    }
}

enum Palette {
    static func background(_ s: ColorScheme) -> Color { s == .dark ? Color(white: 0.17) : Color(red: 0.82, green: 0.83, blue: 0.86) }
    static func key(_ s: ColorScheme) -> Color { s == .dark ? Color(white: 0.42) : .white }
    static func specialKey(_ s: ColorScheme) -> Color { s == .dark ? Color(white: 0.27) : Color(red: 0.67, green: 0.69, blue: 0.73) }
}
