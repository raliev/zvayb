import Combine
import SwiftUI
import SwipeCore
import SwipeKeyboardUI
import VoiceBridge

/// Localized format string with explicit keys (Localizable.strings).
private func tr(_ key: String, _ args: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), arguments: args)
}

// MARK: - Hub

/// The calibration hub (cal.md): language, start, how full the profile data
/// is, and applying the profile to the keyboard. The game itself runs full
/// screen with the real keyboard at the bottom (`CalibrationPlayView`).
struct CalibrationGameView: View {
    @StateObject private var game = CalibrationGame()
    @State private var playing = false

    var body: some View {
        Form {
            Section {
                Picker("Language", selection: $game.language) {
                    Text("Russian").tag("ru")
                    Text("English").tag("en")
                }
                .pickerStyle(.segmented)
                Button {
                    game.startSession()
                    playing = true
                } label: {
                    if game.packReady {
                        Label("Start session", systemImage: "play.fill")
                    } else {
                        Label("Loading the keyboard…", systemImage: "hourglass")
                    }
                }
                .disabled(!game.packReady)
            } header: {
                Text("Session")
            } footer: {
                Text(verbatim: tr("About 4 minutes, two rounds of %d words. Round 1: just swipe as you usually do. Round 2: the same words, and after each swipe you see where it went off the ideal path. You can stop at any time — the swipes still count.",
                                  CalibrationWords.words(language: game.language).count))
            }

            Section {
                ProgressPanel(game: game)
            } header: {
                Text("Profile data")
            } footer: {
                Text("A group is full when its estimate is precise enough. Yellow: the swipes disagree with each other (another hand, walking) — play one more round.")
            }

            ApplySection(game: game)
        }
        .navigationTitle("Handwriting calibration")
        .onAppear { game.refresh() }
        .fullScreenCover(isPresented: $playing, onDismiss: { game.endSession() }) {
            CalibrationPlayView(game: game) { playing = false }
        }
    }
}

/// Five segments as in cal.md («Прицел», «Развороты», «Начало и конец»,
/// «Скорость», «Края») and an estimate of how many words are left.
private struct ProgressPanel: View {
    @ObservedObject var game: CalibrationGame

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                ForEach(game.groups) { g in
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.2))
                            Capsule().fill(g.color).frame(width: geo.size.width * CGFloat(g.progress))
                        }
                    }
                    .frame(height: 8)
                }
            }
            ForEach(game.groups) { g in
                HStack {
                    Text(verbatim: g.title)
                    Spacer()
                    if g.done {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    } else if g.mixed {
                        Image(systemName: "exclamationmark.circle.fill").foregroundColor(.yellow)
                    } else {
                        Text(verbatim: "\(Int((g.progress * 100).rounded()))%")
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                }
                .font(.callout)
            }
            Text(verbatim: game.remainingText)
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
    }
}

private struct ApplySection: View {
    @ObservedObject var game: CalibrationGame

    var body: some View {
        Section {
            Button {
                game.applyProfile()
            } label: {
                if game.applying {
                    HStack { ProgressView(); Text("Checking on your swipes…") }
                } else {
                    Label("Check and apply", systemImage: "checkmark.seal")
                }
            }
            .disabled(!game.readyToApply || game.applying)
            if let report = game.replayReport {
                Text(verbatim: report).font(.callout)
            }
            if let date = game.installedDate {
                HStack {
                    Text(verbatim: tr("Applied: %@", date)).foregroundColor(.secondary)
                    Spacer()
                    Button("Reset", role: .destructive) { game.deleteProfile() }
                }
                .font(.callout)
            }
        } header: {
            Text("Keyboard")
        } footer: {
            game.readyToApply
                ? Text("Before applying, your last 30 game swipes are decoded again with and without the profile. It is applied if it recognizes as many words or loses at most one in twenty: a gap that small is noise.")
                : Text("Becomes available when the first four groups are full.")
        }
    }
}

// MARK: - Play screen

/// The game screen: the word on top, the very keyboard of the extension at
/// the bottom (same view, same model, same size and place), so the aim offset
/// is measured on the geometry the person actually types on.
struct CalibrationPlayView: View {
    @ObservedObject var game: CalibrationGame
    let close: () -> Void

    /// Height of the system strip under a custom keyboard (🌐 and dictation)
    /// on Face ID iPhones; the extension's view sits right above it.
    static let systemBarHeight: CGFloat = 75

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            VStack(spacing: 0) {
                header
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 16)
                if game.showsKeyboard, let model = game.keyboard {
                    keyboard(model, width: width, bottom: geo.safeAreaInsets.bottom > 0 ? Self.systemBarHeight : 0)
                }
            }
            .frame(width: width, height: geo.size.height + (game.showsKeyboard ? geo.safeAreaInsets.bottom : 0),
                   alignment: .top)
        }
        .ignoresSafeArea(.keyboard)
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(Color.secondary.opacity(0.15)))
                }
                .accessibilityLabel(Text("Close"))
                Spacer()
                Text(verbatim: game.headerTitle)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("Skip") { game.skip() }
                    .disabled(game.phase != .playing)
                    .opacity(game.showsKeyboard ? 1 : 0)
                    .frame(minWidth: 36)
            }
            if game.showsKeyboard {
                ProgressView(value: Double(game.pos), total: Double(max(1, game.roundWords.count)))
            }
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch game.phase {
        case .playing:
            VStack(spacing: 12) {
                Spacer()
                WordTitle(word: game.currentWord ?? "")
                if game.processing {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Recognizing…")
                    }
                    .foregroundColor(.secondary)
                } else if game.retryNote {
                    Label("Not counted — swipe the word again", systemImage: "arrow.counterclockwise")
                        .foregroundColor(.orange)
                } else {
                    (game.roundFeedback ? Text("Swipe it, then look at the review") : Text("Swipe as you usually do"))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
        case .flash:
            VStack(spacing: 12) {
                Spacer()
                WordTitle(word: game.last?.word ?? "")
                if let last = game.last { ScoreLine(attempt: last) }
                Spacer()
            }
        case .review:
            if let last = game.last { ReviewPanel(game: game, attempt: last) }
        case .interim:
            RoundSummaryPanel(game: game, final: false, close: close)
        case .summary:
            RoundSummaryPanel(game: game, final: true, close: close)
        }
    }

    // MARK: Keyboard

    private func keyboard(_ model: KeyboardModel, width: CGFloat, bottom: CGFloat) -> some View {
        let layout = model.layout
        let scale = width / CGFloat(layout.width)
        return VStack(spacing: 0) {
            KeyboardView(model: model)
                .frame(width: width, height: KeyboardView.height(forWidth: width, layout: layout))
                .overlay(alignment: .topLeading) {
                    if game.phase == .review, let last = game.last {
                        ReviewOverlay(attempt: last, ghost: game.ghost(for: last), scale: scale)
                            .frame(width: width, height: CGFloat(layout.height) * scale)
                            .offset(y: KeyboardView.suggestionBarHeight)
                            .allowsHitTesting(false)
                    }
                }
            KeyboardStrip()
                .frame(width: width, height: bottom)
        }
    }
}

/// The system strip under the keyboard, in the keyboard's background colour.
private struct KeyboardStrip: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        (scheme == .dark ? Color(white: 0.17) : Color(red: 0.82, green: 0.83, blue: 0.86))
    }
}

private struct WordTitle: View {
    let word: String
    var body: some View {
        Text(verbatim: word)
            .font(.system(size: 48, weight: .semibold, design: .rounded))
            .minimumScaleFactor(0.5)
            .lineLimit(1)
    }
}

/// Points and whether the keyboard got the word.
private struct ScoreLine: View {
    let attempt: GameAttempt

    var body: some View {
        let s = attempt.analysis.score
        HStack(spacing: 14) {
            Text(verbatim: tr("%.0f points", s.total))
                .font(.title2.bold())
                .foregroundColor(s.total >= 60 ? .green : .orange)
                .monospacedDigit()
            if s.recognized {
                Label("recognized", systemImage: "checkmark.circle.fill").foregroundColor(.green)
            } else {
                Label {
                    Text(verbatim: tr("got “%@”", attempt.candidates.first ?? "—"))
                } icon: {
                    Image(systemName: "xmark.circle.fill")
                }
                .foregroundColor(.red)
            }
        }
    }
}

/// Round 2: the score, at most three costliest problems, one tip, and the
/// tap to go on (cal.md, «Разбор попытки»). The curves are on the keyboard.
private struct ReviewPanel: View {
    @ObservedObject var game: CalibrationGame
    let attempt: GameAttempt

    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            WordTitle(word: attempt.word)
            ScoreLine(attempt: attempt)
            let issues = attempt.topIssues
            if issues.isEmpty {
                Text("Clean swipe.").foregroundColor(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                        HStack(alignment: .firstTextBaseline) {
                            Circle().fill(issue.kind.color).frame(width: 10, height: 10)
                            Text(verbatim: attempt.describe(issue, layout: game.layout))
                            Spacer()
                            if issue.penalty > 0 {
                                Text(verbatim: String(format: "−%.0f", issue.penalty))
                                    .foregroundColor(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        .font(.callout)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.1)))
                if let tip = issues.first.map({ $0.kind.tip }) {
                    Text(verbatim: tip)
                        .font(.callout.weight(.medium))
                        .multilineTextAlignment(.center)
                }
            }
            Spacer(minLength: 0)
            Button {
                game.next()
            } label: {
                Text("Next").bold().frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.bottom, 8)
        }
    }
}

/// After round 1 (with the main tip) and after the session (round
/// comparison and applying).
private struct RoundSummaryPanel: View {
    @ObservedObject var game: CalibrationGame
    let final: Bool
    let close: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                (final ? Text("Session complete") : Text("Round 1 done"))
                    .font(.largeTitle.bold())
                    .padding(.top, 12)

                let r1 = game.stats(round: 1)
                let r2 = game.stats(round: 2)
                HStack(spacing: 12) {
                    StatTile(title: "Points", r1: r1.map { String(format: "%.0f", $0.score) },
                             r2: final ? r2.map { String(format: "%.0f", $0.score) } : nil)
                    StatTile(title: "Recognized", r1: r1.map { String(format: "%.0f%%", $0.recognized * 100) },
                             r2: final ? r2.map { String(format: "%.0f%%", $0.recognized * 100) } : nil)
                    StatTile(title: "Speed", r1: r1.flatMap { $0.speed }.map { String(format: "%.1f", $0) },
                             r2: final ? r2.flatMap { $0.speed }.map { String(format: "%.1f", $0) } : nil)
                }
                if final {
                    Text("Round 1 → round 2. Speed in key widths per second.")
                        .font(.footnote).foregroundColor(.secondary)
                } else {
                    Text("Speed in key widths per second.")
                        .font(.footnote).foregroundColor(.secondary)
                }

                if let tip = game.mainTip(round: final ? 2 : 1) {
                    Label {
                        Text(verbatim: tip)
                    } icon: {
                        Image(systemName: "lightbulb.fill").foregroundColor(.yellow)
                    }
                    .font(.callout.weight(.medium))
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Profile data").font(.headline)
                    ProgressPanel(game: game)
                }

                if final {
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            game.applyProfile()
                        } label: {
                            HStack {
                                if game.applying { ProgressView() }
                                Text("Check and apply to the keyboard").bold()
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!game.readyToApply || game.applying)
                        if let report = game.replayReport {
                            Text(verbatim: report).font(.callout)
                        } else if !game.readyToApply {
                            Text("Not enough data yet: play one more session.")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    }
                    Button("Done", action: close)
                        .frame(maxWidth: .infinity)
                        .controlSize(.large)
                } else {
                    Button {
                        game.startRound2()
                    } label: {
                        Text("Round 2: with review").bold().frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    Button("Finish for now", action: close)
                        .frame(maxWidth: .infinity)
                        .controlSize(.large)
                }
            }
            .padding(.bottom, 24)
        }
    }
}

private struct StatTile: View {
    let title: LocalizedStringKey
    let r1: String?
    let r2: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundColor(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let r2 {
                    Text(verbatim: r1 ?? "—").font(.callout).foregroundColor(.secondary)
                    Image(systemName: "arrow.right").font(.caption2).foregroundColor(.secondary)
                    Text(verbatim: r2).font(.title3.bold())
                } else {
                    Text(verbatim: r1 ?? "—").font(.title3.bold())
                }
            }
            .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.1)))
    }
}

// MARK: - Review overlay

/// Drawn over the keys in round 2: the ideal path (thin dashes through the
/// key centres, numbered), the real one (thick, green → red by the local
/// deviation), the round-1 swipe of the same word as a ghost, and arrows from
/// the trajectory to the keys of the marked problems.
private struct ReviewOverlay: View {
    let attempt: GameAttempt
    let ghost: [Pt]?
    let scale: CGFloat

    var body: some View {
        Canvas { ctx, _ in
            func cg(_ p: Pt) -> CGPoint { CGPoint(x: CGFloat(p.x) * scale, y: CGFloat(p.y) * scale) }
            func polyline(_ pts: [Pt]) -> Path {
                var path = Path()
                guard let first = pts.first else { return path }
                path.move(to: cg(first))
                for p in pts.dropFirst() { path.addLine(to: cg(p)) }
                return path
            }

            if let ghost, ghost.count > 1 {
                ctx.stroke(polyline(ghost), with: .color(.gray.opacity(0.35)),
                           style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            }

            let centers = attempt.analysis.letters.map(\.center)
            ctx.stroke(polyline(centers), with: .color(.primary.opacity(0.55)),
                       style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))

            let real = attempt.analysis.resampled
            if real.count > 1 {
                for i in 1..<real.count {
                    var seg = Path()
                    seg.move(to: cg(real[i - 1]))
                    seg.addLine(to: cg(real[i]))
                    let dev = Double(min(1, Self.distance(real[i], toPolyline: centers)))
                    let color = Color(hue: 0.33 * (1 - dev), saturation: 0.85, brightness: 0.85)
                    ctx.stroke(seg, with: .color(color.opacity(0.9)),
                               style: StrokeStyle(lineWidth: 5, lineCap: .round))
                }
                let start = cg(real[0])
                ctx.fill(Path(ellipseIn: CGRect(x: start.x - 6, y: start.y - 6, width: 12, height: 12)),
                         with: .color(.accentColor))
                let end = cg(real[real.count - 1])
                ctx.stroke(Path(ellipseIn: CGRect(x: end.x - 7, y: end.y - 7, width: 14, height: 14)),
                           with: .color(.accentColor), lineWidth: 2.5)
            }

            for (i, c) in centers.enumerated() {
                let p = cg(c)
                let r: CGFloat = 8
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r - 14, width: 2 * r, height: 2 * r)),
                         with: .color(.primary.opacity(0.75)))
                ctx.draw(Text(verbatim: "\(i + 1)").font(.system(size: 10, weight: .bold))
                            .foregroundColor(Color(.systemBackground)),
                         at: CGPoint(x: p.x, y: p.y - 14))
            }

            for issue in attempt.topIssues {
                let from = cg(issue.point)
                let color = issue.kind.color
                guard let target = issue.target else {
                    ctx.stroke(Path(ellipseIn: CGRect(x: from.x - 9, y: from.y - 9, width: 18, height: 18)),
                               with: .color(color), lineWidth: 3)
                    continue
                }
                let to = cg(target)
                var arrow = Path()
                arrow.move(to: from)
                arrow.addLine(to: to)
                let angle = atan2(to.y - from.y, to.x - from.x)
                for d in [CGFloat.pi * 0.8, -CGFloat.pi * 0.8] {
                    arrow.move(to: to)
                    arrow.addLine(to: CGPoint(x: to.x + 9 * cos(angle + d), y: to.y + 9 * sin(angle + d)))
                }
                ctx.stroke(arrow, with: .color(color), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                if issue.kind == .skippedLetter {
                    let w = scale * 0.9, h = scale * 1.2
                    ctx.stroke(Path(roundedRect: CGRect(x: to.x - w / 2, y: to.y - h / 2, width: w, height: h),
                                    cornerRadius: 6),
                               with: .color(color), lineWidth: 2.5)
                }
            }
        }
    }

    static func distance(_ p: Pt, toPolyline pts: [Pt]) -> Float {
        guard let first = pts.first else { return 0 }
        guard pts.count > 1 else { return p.dist(first) }
        var best = Float.greatestFiniteMagnitude
        for i in 1..<pts.count {
            let a = pts[i - 1], b = pts[i]
            let abx = b.x - a.x, aby = b.y - a.y
            let len2 = abx * abx + aby * aby
            let t = len2 > 0 ? max(0, min(1, ((p.x - a.x) * abx + (p.y - a.y) * aby) / len2)) : 0
            best = min(best, p.dist(Pt(a.x + t * abx, a.y + t * aby)))
        }
        return best
    }
}

// MARK: - Issue presentation

extension Issue.Kind {
    var color: Color {
        switch self {
        case .skippedLetter: return .red
        case .turnCut: return .orange
        case .overshoot: return .yellow
        case .badStart, .badEnd: return .blue
        case .extraTurn: return .purple
        case .loop: return .pink
        }
    }

    /// One sentence about the costliest place (cal.md, «Строка совета»).
    var tip: String {
        switch self {
        case .skippedLetter: return tr("Pass closer to every letter: a missed letter costs the most.")
        case .turnCut: return tr("Bring your finger all the way to the letter before turning back.")
        case .overshoot: return tr("You overshoot turns. That is harmless up to 0.8 of a key.")
        case .badStart: return tr("Put your finger down right on the first letter.")
        case .badEnd: return tr("Lift your finger on the last letter.")
        case .extraTurn: return tr("Avoid sharp bends between letters: the keyboard reads them as letters.")
        case .loop: return tr("Avoid loops on turns.")
        }
    }
}

// MARK: - Game model

/// One finished swipe of the game.
struct GameAttempt: Identifiable {
    let id = UUID()
    let word: String
    let round: Int
    let position: Int
    let candidates: [String]
    let analysis: TraceAnalysis

    /// The three costliest problems (cal.md: three are a lesson, all are noise).
    var topIssues: [Issue] {
        Array(analysis.issues.sorted { $0.penalty > $1.penalty }.prefix(3))
    }

    func describe(_ issue: Issue, layout: KeyboardLayout) -> String {
        let letter = issue.target.flatMap { layout.key(at: $0)?.label } ?? "?"
        let d = issue.target.map { issue.point.dist($0) } ?? 0
        switch issue.kind {
        case .skippedLetter: return tr("«%@»: missed by %.1f keys", letter, d)
        case .turnCut: return tr("«%@»: turn cut short by %.1f keys", letter, d)
        case .overshoot: return tr("«%@»: overshot by %.1f keys", letter, d)
        case .badStart: return tr("Start %.1f keys away from «%@»", d, letter)
        case .badEnd: return tr("End %.1f keys away from «%@»", d, letter)
        case .extraTurn: return tr("Extra bend between letters")
        case .loop: return tr("Loop")
        }
    }
}

/// The text field the game's keyboard types into: nothing. The context is a
/// fixed mid-sentence one, so the keys stay lowercase and no space is added.
private final class GameOutput: TextOutput {
    var documentContextBeforeInput: String? { "ок " }
    func insertText(_ text: String) {}
    func deleteBackward() {}
    func adjustTextPosition(byCharacterOffset offset: Int) {}
}

struct ProgressGroup: Identifiable {
    let id: String
    let title: String
    let progress: Float
    let done: Bool
    let mixed: Bool

    var color: Color { done ? .green : (mixed ? .yellow : .accentColor) }
}

struct RoundStats {
    var score: Float
    var recognized: Float
    var speed: Float?
}

/// The game's state. The keyboard model is the extension's own
/// (`SwipeKeyboardUI`): the game listens to its decoded swipes, scores them
/// with `TraceAnalyzer` and re-estimates the profile after every attempt.
final class CalibrationGame: ObservableObject {
    enum Phase { case playing, flash, review, interim, summary }

    @Published var language = "ru" {
        didSet {
            guard language != oldValue else { return }
            session = nil
            replayReport = nil
            refresh()
        }
    }
    @Published private(set) var phase: Phase = .playing
    @Published private(set) var session: CalibrationSession?
    @Published private(set) var roundIdx = 0
    @Published private(set) var pos = 0
    @Published private(set) var last: GameAttempt?
    @Published private(set) var retryNote = false
    /// A swipe is being decoded and scored, for longer than a blink.
    @Published private(set) var processing = false
    @Published private(set) var sessionAttempts: [GameAttempt] = []
    /// Live estimate from every valid attempt of this language.
    @Published private(set) var profile = HandwritingProfile(language: "ru")
    @Published private(set) var installedDate: String?
    @Published private(set) var validAttempts = 0
    @Published private(set) var keyboard: KeyboardModel?
    @Published private(set) var replayReport: String?
    @Published private(set) var applying = false

    var packReady: Bool { keyboard != nil }

    private var installed: HandwritingProfile?
    /// Every valid attempt of `tracedLanguage`, analysed once.
    private var traced: [TracedAttempt] = []
    private var tracedLanguage: String?
    private var busy = false
    private var languageWatch: AnyCancellable?
    private let queue = DispatchQueue(label: "calibration.game", qos: .userInitiated)

    // MARK: Derived

    var layout: KeyboardLayout {
        keyboard?.packs.first { $0.language.id == language }?.layout ?? (language == "en" ? .english : .russian)
    }
    var roundWords: [String] {
        guard let s = session, roundIdx < s.rounds.count else { return [] }
        return s.rounds[roundIdx].words
    }
    var currentWord: String? { pos < roundWords.count ? roundWords[pos] : nil }
    var roundFeedback: Bool {
        session.map { roundIdx < $0.rounds.count && $0.rounds[roundIdx].feedback } ?? false
    }
    var showsKeyboard: Bool { phase == .playing || phase == .flash || phase == .review }
    var headerTitle: String {
        switch phase {
        case .interim, .summary: return ""
        default:
            return tr("Round %d of %d · %d/%d", roundIdx + 1, session?.rounds.count ?? 2,
                      min(pos + 1, max(1, roundWords.count)), roundWords.count)
        }
    }

    /// The round-1 swipe of the same word, shown pale under the review.
    func ghost(for attempt: GameAttempt) -> [Pt]? {
        guard attempt.round == 2 else { return nil }
        return sessionAttempts.last { $0.round == 1 && $0.word == attempt.word }?.analysis.resampled
    }

    // MARK: Progress

    private static let groupKeys: [(title: String, keys: [String])] = [
        ("Aim", ["aim.row.0", "aim.row.1", "aim.row.2", "spread", "skip"]),
        ("Turns", ["cut.0", "cut.1", "cut.2", "cut.3"]),
        ("Start and end", ["start", "end"]),
        ("Speed", ["speed"]),
        ("Edges", ["aim.edge.left", "aim.edge.right"]),
    ]

    var groups: [ProgressGroup] {
        let all = Dictionary(uniqueKeysWithValues: CalibrationProgress.progress(profile: profile).map { ($0.key, $0) })
        return Self.groupKeys.map { g in
            let members = g.keys.compactMap { all[$0] }
            let p = members.isEmpty ? 0 : members.reduce(0) { $0 + $1.progress } / Float(members.count)
            return ProgressGroup(id: g.title, title: NSLocalizedString(g.title, comment: ""), progress: p,
                                 done: !members.isEmpty && members.allSatisfy { $0.progress >= 0.999 },
                                 mixed: members.contains { $0.homogeneous == false })
        }
    }

    /// cal.md: «Применить» becomes active when the first four groups are full.
    var readyToApply: Bool { groups.prefix(4).allSatisfy(\.done) }

    var remainingText: String {
        let required = groups.prefix(4)
        guard validAttempts > 0, let slowest = required.map(\.progress).min() else {
            return tr("No swipes yet: one session is usually enough.")
        }
        if required.allSatisfy(\.done) { return tr("Enough data for the keyboard.") }
        guard slowest > 0.02 else { return tr("%d swipes so far.", validAttempts) }
        let more = Int((Float(validAttempts) * (1 - slowest) / slowest).rounded(.up))
        return tr("About %d more words.", max(1, more))
    }

    func stats(round: Int) -> RoundStats? {
        let a = sessionAttempts.filter { $0.round == round }
        guard !a.isEmpty else { return nil }
        let n = Float(a.count)
        let speeds = a.compactMap(\.analysis.speed)
        return RoundStats(score: a.reduce(0) { $0 + $1.analysis.score.total } / n,
                          recognized: Float(a.filter(\.analysis.score.recognized).count) / n,
                          speed: speeds.isEmpty ? nil : Robust.median(speeds))
    }

    /// The costliest kind of problem in the round, or the aim offset when it
    /// is large (cal.md, «Промежуточный итог»: one main tip).
    func mainTip(round: Int) -> String? {
        var cost: [Issue.Kind: Float] = [:]
        for a in sessionAttempts where a.round == round {
            for i in a.analysis.issues { cost[i.kind, default: 0] += max(i.penalty, 1) }
        }
        let rows = profile.aim.filter { $0.n > 0 }
        let dy = rows.isEmpty ? 0 : rows.reduce(0) { $0 + $1.dy } / Float(rows.count)
        if abs(dy) >= 0.2 {
            return dy > 0 ? tr("You aim below the letters.") : tr("You aim above the letters.")
        }
        guard let worst = cost.max(by: { $0.value < $1.value }) else {
            return tr("Clean swipes — keep it up.")
        }
        return worst.key.tip
    }

    // MARK: Lifecycle

    func refresh() {
        loadKeyboardIfNeeded()
        loadProfiles()
    }

    private func loadKeyboardIfNeeded() {
        guard keyboard == nil else { return }
        queue.async { [weak self] in
            guard let packs = try? [LanguagePack.bundled(.russian), LanguagePack.bundled(.english)] else { return }
            DispatchQueue.main.async {
                guard let self, self.keyboard == nil else { return }
                let model = KeyboardModel(output: GameOutput(), packs: packs)
                model.onSwipeEnded = { [weak self] in self?.swipeEnded() }
                model.onSwipeDecoded = { [weak self] points, times, candidates in
                    self?.swipeDecoded(points: points, times: times, candidates: candidates.map(\.word))
                }
                // The 🌐 key would change the layout under the word; keep the game's language.
                self.languageWatch = model.$languageIndex.dropFirst().sink { [weak self] _ in
                    DispatchQueue.main.async { self?.matchKeyboardLanguage() }
                }
                self.keyboard = model
                self.applyKeyboardSettings()
            }
        }
    }

    /// The same settings the extension reads (KeyboardViewController), so
    /// the game decodes like the keyboard. The context model and the neural
    /// decoder live only in the extension.
    private func applyKeyboardSettings() {
        guard let model = keyboard else { return }
        let d = VoiceBridge.sharedDefaults
        model.tuning = DecoderTuning.load(from: d)
        model.tempoAdaptation = d?.object(forKey: VoiceBridge.tempoAdaptationKey) as? Bool ?? true
        model.retryFusion = false
        model.phraseMode = false
        model.profiles = installed.map { [language: $0] } ?? [:]
        matchKeyboardLanguage()
    }

    private func matchKeyboardLanguage() {
        guard let model = keyboard, model.language.id != language,
              model.packs.contains(where: { $0.language.id == language }) else { return }
        while model.language.id != language { model.switchLanguage() }
    }

    /// The installed profile, and the live estimate from the attempt log.
    private func loadProfiles() {
        let lang = language
        let layout = self.layout
        queue.async { [weak self] in
            guard let self else { return }
            let installed = VoiceBridge.handwritingProfileURL(language: lang).flatMap { HandwritingProfile.load(url: $0) }
            if self.tracedLanguage != lang {
                self.traced = Self.readAttempts(language: lang, layout: layout)
                self.tracedLanguage = lang
            }
            let estimated = ProfileEstimator.estimate(attempts: self.traced, language: lang)
            let count = self.traced.count
            DispatchQueue.main.async {
                guard self.language == lang else { return }
                self.installed = installed
                self.installedDate = installed.map { Self.format($0.updatedAt) }
                self.profile = estimated
                self.validAttempts = count
                self.applyKeyboardSettings()
            }
        }
    }

    private static func readAttempts(language: String, layout: KeyboardLayout) -> [TracedAttempt] {
        guard let url = VoiceBridge.calibrationAttemptsURL else { return [] }
        return CalibrationAttempt.read(url: url)
            .filter { $0.language == language && abs($0.keyboardWidth - layout.width) < 0.01 }
            .map { TracedAttempt(analysis: $0.analyze(layout: layout), weight: 1, session: $0.session) }
            .filter { $0.analysis.score.valid && !$0.analysis.letters.isEmpty }
    }

    private static func format(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f.string(from: date)
    }

    func startSession() {
        guard keyboard != nil else { return }
        applyKeyboardSettings()
        session = CalibrationSession.make(language: language, seed: UInt64(Date().timeIntervalSince1970))
        roundIdx = 0
        pos = 0
        last = nil
        retryNote = false
        sessionAttempts = []
        replayReport = nil
        phase = .playing
    }

    func endSession() {
        session = nil
        last = nil
        phase = .playing
    }

    func startRound2() {
        guard let session, session.rounds.count > 1 else { return }
        roundIdx = 1
        pos = 0
        retryNote = false
        phase = .playing
    }

    func skip() {
        guard phase == .playing else { return }
        advance()
    }

    func next() {
        guard phase == .review else { return }
        advance()
    }

    private func advance() {
        guard let session, roundIdx < session.rounds.count else { return }
        retryNote = false
        pos += 1
        if pos < session.rounds[roundIdx].words.count {
            phase = .playing
        } else {
            phase = roundIdx + 1 < session.rounds.count ? .interim : .summary
        }
    }

    // MARK: Swipes

    private var swipeToken = 0

    /// Shows the spinner only when the result takes longer than a blink, so
    /// fast swipes don't flicker.
    private func swipeEnded() {
        guard phase == .playing, !busy else { return }
        swipeToken += 1
        let token = swipeToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.swipeToken == token, self.phase == .playing else { return }
            self.processing = true
        }
    }

    private func swipeDecoded(points: [Pt], times: [TimeInterval], candidates: [String]) {
        // Decoding is done; scoring takes milliseconds.
        swipeToken += 1
        processing = false
        guard phase == .playing, !busy, let word = currentWord, let session, let model = keyboard,
              model.language.id == language, model.page == .letters else { return }
        busy = true
        let t0 = times.first ?? 0
        let rel = times.map { $0 - t0 }
        let round = roundIdx + 1, position = pos, feedback = roundFeedback
        let sessionID = String(session.seed)
        let layout = model.layout
        let lang = language
        let typical = (installed ?? profile).typicalSpeed
        queue.async { [weak self] in
            guard let self else { return }
            let analysis = TraceAnalyzer.analyze(points: points, times: rel, word: word, layout: layout,
                                                 topCandidate: candidates.first, typicalSpeed: typical)
            if let url = VoiceBridge.calibrationAttemptsURL {
                let record = CalibrationAttempt(
                    word: word, language: lang, session: sessionID, round: round, position: position,
                    feedback: feedback,
                    points: zip(points, rel).map { CalibrationAttempt.TimedPoint(x: $0.0.x, y: $0.0.y, t: $0.1 * 1000) },
                    candidates: candidates, score: analysis.score,
                    build: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
                    keyboardWidth: layout.width)
                try? CalibrationAttempt.append(record, to: url)
            }
            var estimated: HandwritingProfile?
            if analysis.score.valid, !analysis.letters.isEmpty, self.tracedLanguage == lang {
                self.traced.append(TracedAttempt(analysis: analysis, weight: 1, session: sessionID))
                estimated = ProfileEstimator.estimate(attempts: self.traced, language: lang)
            }
            let count = self.traced.count
            DispatchQueue.main.async {
                self.busy = false
                guard self.session?.seed == session.seed, self.currentWord == word else { return }
                // cal.md: a swipe that is too short or far from the word is not
                // scored; the game asks for the word again.
                guard analysis.score.valid else { self.retryNote = true; return }
                if let estimated { self.profile = estimated }
                self.validAttempts = count
                let attempt = GameAttempt(word: word, round: round, position: position,
                                          candidates: candidates, analysis: analysis)
                self.last = attempt
                self.sessionAttempts.append(attempt)
                self.retryNote = false
                if feedback {
                    self.phase = .review
                } else {
                    self.phase = .flash
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                        guard let self, self.phase == .flash, self.last?.id == attempt.id else { return }
                        self.advance()
                    }
                }
            }
        }
    }

    // MARK: Apply

    /// Replay check (cal.md, «Применение»): decode the recent attempts again
    /// with and without the profile; apply only when it does not make the
    /// keyboard worse. The profile itself is estimated from every attempt.
    func applyProfile() {
        guard let model = keyboard, !applying,
              let pack = model.packs.first(where: { $0.language.id == language }),
              let url = VoiceBridge.calibrationAttemptsURL else { return }
        applying = true
        replayReport = nil
        let layout = pack.layout
        let lang = language
        let tuning = model.tuning
        queue.async { [weak self] in
            guard let self else { return }
            let recent = Array(CalibrationAttempt.read(url: url)
                .filter { $0.language == lang && abs($0.keyboardWidth - layout.width) < 0.01 }
                .suffix(30))
            var prof = ProfileEstimator.estimate(attempts: self.traced, language: lang)
            var plainOK = 0, profileOK = 0
            for a in recent {
                let points = a.points.map(\.pt)
                let want = TraceAnalyzer.normalize(a.word)
                tuning.apply(to: pack.decoder)
                if let top = pack.decoder.decode(points, limit: 16).first?.word,
                   TraceAnalyzer.normalize(top) == want { plainOK += 1 }
                prof.applyTolerances(to: pack.decoder)
                let cands = prof.rescore(pack.decoder.decode(prof.shifted(points), limit: 16), points: points, layout: layout)
                if let top = cands.first?.word, TraceAnalyzer.normalize(top) == want { profileOK += 1 }
            }
            tuning.apply(to: pack.decoder)

            // Losing up to 1 swipe in 20 counts as noise: on 30 swipes one word is 3 points.
            let ok = !recent.isEmpty && Float(profileOK) >= Float(plainOK) - 0.05 * Float(recent.count)
            let profileURL = VoiceBridge.handwritingProfileURL(language: lang)
            prof.updatedAt = Date()
            prof.keyboardWidth = layout.width
            prof.applied = ["shift": true, "tolerances": true, "tempo": true]
            let report: String
            if ok {
                if let profileURL { try? prof.save(to: profileURL) }
                report = profileOK >= plainOK
                    ? tr("Applied. Of your last %d game swipes, %d are recognized with the profile and %d without.",
                         recent.count, profileOK, plainOK)
                    : tr("Applied. Of your last %d game swipes, %d are recognized with the profile and %d without: a gap this small is noise.",
                         recent.count, profileOK, plainOK)
            } else {
                if let profileURL { try? FileManager.default.removeItem(at: profileURL) }
                report = tr("Not applied: of your last %d game swipes, the keyboard would recognize %d with the profile instead of %d. Play one more session.",
                            recent.count, profileOK, plainOK)
            }
            DispatchQueue.main.async {
                self.applying = false
                self.replayReport = report
                self.installed = ok ? prof : nil
                self.installedDate = ok ? Self.format(prof.updatedAt) : nil
                self.applyKeyboardSettings()
                VoiceBridge.settingsChanged()
            }
        }
    }

    func deleteProfile() {
        let lang = language
        queue.async { [weak self] in
            if let url = VoiceBridge.handwritingProfileURL(language: lang) {
                try? FileManager.default.removeItem(at: url)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.installed = nil
                self.installedDate = nil
                self.replayReport = nil
                self.applyKeyboardSettings()
                VoiceBridge.settingsChanged()
            }
        }
    }
}
