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
    /// `maxHeight` caps it (landscape): the keys then get flatter, not narrower.
    public static func height(forWidth w: CGFloat, layout: KeyboardLayout = .russian,
                              maxHeight: CGFloat = .infinity) -> CGFloat {
        min(w / CGFloat(layout.width) * CGFloat(layout.height) + suggestionBarHeight, maxHeight)
    }

    public var body: some View {
        GeometryReader { geo in
            // Points per layout unit on each axis. Keys are never taller than
            // their proportions; a lower frame (landscape) only flattens them.
            let sx = geo.size.width / CGFloat(model.layout.width)
            let sy = min(sx, max(1, geo.size.height - Self.suggestionBarHeight) / CGFloat(model.layout.height))
            let scale = CGSize(width: sx, height: sy)
            VStack(spacing: 0) {
                SuggestionBar(model: model)
                    .frame(height: Self.suggestionBarHeight)
                ZStack(alignment: .topLeading) {
                    ForEach(model.layout.keys) { key in
                        KeyCap(key: key, shift: model.shift, scheme: scheme,
                               hint: model.alternates(for: key).first.map(String.init))
                            .opacity(model.cursorMode ? 0.35 : 1)   // space-bar trackpad, like iOS
                            .frame(width: CGFloat(key.frame.w) * sx, height: CGFloat(key.frame.h) * sy)
                            .offset(x: CGFloat(key.frame.x) * sx, y: CGFloat(key.frame.y) * sy)
                    }
                    Trail(points: model.trail, scale: scale)
                    if let lp = model.longPress, let key = model.layout.keys.first(where: { $0.id == lp.keyID }) {
                        // Long-press alternates above the key; sliding picks one.
                        let w = CGFloat(key.frame.w) * sx
                        let n = CGFloat(lp.options.count)
                        HStack(spacing: 0) {
                            ForEach(Array(lp.options.enumerated()), id: \.offset) { i, option in
                                Text(option)
                                    .font(.system(size: 26))
                                    .foregroundColor(i == lp.selected && lp.options.count > 1 ? .white : .primary)
                                    .frame(width: w, height: CGFloat(key.frame.h) * sy * 0.9)
                                    .background(RoundedRectangle(cornerRadius: 6)
                                        .fill(i == lp.selected && lp.options.count > 1 ? Color.accentColor : Color.clear))
                            }
                        }
                        .environment(\.layoutDirection, lp.leftward ? .rightToLeft : .leftToRight)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Palette.key(scheme)).shadow(radius: 2))
                        .offset(x: CGFloat(key.frame.x) * sx - (lp.leftward ? w * (n - 1) : 0),
                                y: CGFloat(key.frame.y - key.frame.h) * sy)
                        .allowsHitTesting(false)
                    }
                }
                .frame(width: geo.size.width, height: CGFloat(model.layout.height) * sy, alignment: .topLeading)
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
                PhraseToggle(isOn: $model.phraseMode)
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
                // Phrases get a smaller font and two lines.
                let phrase = word.contains(" ")
                Button { model.selectSuggestion(at: i) } label: {
                    Text(word)
                        .font(.system(size: phrase ? 13 : 17, weight: i == model.activeSuggestion ? .semibold : .regular))
                        .italic(model.isGuessed(word))
                        .lineLimit(phrase ? 2 : 1)
                        .minimumScaleFactor(phrase ? 0.7 : 1)
                        .multilineTextAlignment(.center)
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

/// Experimental phrase mode on/off.
struct PhraseToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Button { isOn.toggle() } label: {
            Text(verbatim: "PHRASE")
                .font(.system(size: 10, weight: .bold))
                .padding(.horizontal, 5).padding(.vertical, 4)
                .foregroundColor(isOn ? .white : .secondary)
                .background(RoundedRectangle(cornerRadius: 5).fill(isOn ? Color.accentColor : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(isOn ? Color.accentColor : Color.secondary, lineWidth: 1))
                .frame(height: 40)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
    /// First long-press alternate, shown faintly in the corner.
    var hint: String? = nil

    var body: some View {
        let special: Bool = {
            switch key.kind { case .letter, .symbol, .space: return false; default: return true }
        }()
        RoundedRectangle(cornerRadius: 5)
            .fill(special ? Palette.specialKey(scheme) : Palette.key(scheme))
            .shadow(color: .black.opacity(0.25), radius: 0, x: 0, y: 1)
            .overlay(Text(title).font(.system(size: fontSize)).foregroundColor(.primary))
            .overlay(alignment: .topTrailing) {
                if let hint {
                    Text(shift == .off ? hint : hint.uppercased())
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .padding(.top, 2).padding(.trailing, 4)
                }
            }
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

/// A short comet tail behind the finger that fades within a fraction of a
/// second, also while the finger rests, so the keys stay visible.
struct Trail: View {
    let points: [TrailPoint]
    let scale: CGSize

    var body: some View {
        if points.count >= 2 {
            TimelineView(.animation) { timeline in
                let now = timeline.date.timeIntervalSinceReferenceDate
                Canvas { ctx, _ in
                    for i in 1..<points.count {
                        let age = now - points[i].time
                        guard age < TrailPoint.lifetime else { continue }
                        let k = CGFloat(1 - age / TrailPoint.lifetime)
                        var seg = Path()
                        seg.move(to: CGPoint(x: CGFloat(points[i - 1].p.x) * scale.width, y: CGFloat(points[i - 1].p.y) * scale.height))
                        seg.addLine(to: CGPoint(x: CGFloat(points[i].p.x) * scale.width, y: CGFloat(points[i].p.y) * scale.height))
                        ctx.stroke(seg, with: .color(Color.accentColor.opacity(0.6 * k)),
                                   style: StrokeStyle(lineWidth: 2 + 4 * k, lineCap: .round))
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

enum Palette {
    static func background(_ s: ColorScheme) -> Color { s == .dark ? Color(white: 0.17) : Color(red: 0.82, green: 0.83, blue: 0.86) }
    static func key(_ s: ColorScheme) -> Color { s == .dark ? Color(white: 0.42) : .white }
    static func specialKey(_ s: ColorScheme) -> Color { s == .dark ? Color(white: 0.27) : Color(red: 0.67, green: 0.69, blue: 0.73) }
}
