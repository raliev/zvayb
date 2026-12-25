import SwiftUI
import SwipeCore
import VoiceBridge

/// The calibration game (cal.md): swipe the calibration words, see how each
/// swipe was scored and what was wrong with it, and let the app build your
/// personal handwriting profile. The profile is estimated live from every
/// attempt (`calibration_attempts.jsonl` in the App Group) and applied to the
/// keyboard after a replay check.
struct CalibrationGameView: View {
    @StateObject private var game = CalibrationGame()

    var body: some View {
        Form {
            if game.session == nil {
                sessionSetup
            } else {
                sessionPlay
                if game.roundFeedback { feedbackSection }
            }
            progressSection
            profileSection
        }
        .navigationTitle("Handwriting calibration")
        .onAppear { game.refresh() }
    }

    // MARK: Setup

    private var sessionSetup: some View {
        Section {
            Picker("Language", selection: $game.language) {
                Text("Russian").tag("ru")
                Text("English").tag("en")
            }
            .pickerStyle(.segmented)
            Button(game.packReady ? "Start session" : "Loading keyboard models…") {
                game.startSession()
            }
            .disabled(!game.packReady)
            if game.finished {
                Text("Session complete — \(game.attemptsTotal) attempts in the log for this language.")
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("Session")
        } footer: {
            Text("Two rounds of \(CalibrationWords.words(language: game.language).count) words each. Round 1 is blind: just swipe as you normally do. Round 2 shows the score and the problems of every swipe, so you can fix them. The session can be left at any time; the attempts stay in the log and count towards the profile.")
        }
    }

    // MARK: Play

    private var sessionPlay: some View {
        Section {
            VStack(spacing: 6) {
                Text(game.currentWord ?? "")
                    .font(.system(size: 40, weight: .semibold, design: .rounded))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                Text("round \(game.roundIdx + 1) of \(game.session?.rounds.count ?? 2) · swipe \(game.pos + 1) of \(game.roundWords.count)")
                    .font(.callout)
                    .foregroundColor(.secondary)
                ProgressView(value: Double(game.pos), total: Double(max(1, game.roundWords.count)))
            }
            .padding(.vertical, 4)

            SwipeSurface(layout: game.layout,
                         overlay: game.reviewOverlay,
                         onEnded: game.finishSwipe)

            HStack {
                Button("Skip") { game.skip() }
                Spacer()
                Button("End session", role: .destructive) { game.endSession() }
            }
        } header: {
            Text(game.roundFeedback ? "Swipe — feedback is on" : "Swipe the word")
        }
    }

    private var feedbackSection: some View {
        Section("Last swipe") {
            if let last = game.last {
                HStack {
                    Text(String(format: "%.0f points", last.analysis.score.total))
                        .font(.title2.bold())
                        .foregroundColor(last.analysis.score.total >= 60 ? .green : .orange)
                    if last.analysis.score.recognized {
                        Label("recognized", systemImage: "checkmark.circle.fill").foregroundColor(.green)
                    } else {
                        Label("got “\(last.candidates.first ?? "—")”", systemImage: "xmark.circle.fill").foregroundColor(.red)
                    }
                    Spacer()
                }
                if let speed = last.analysis.speed {
                    Text(String(format: "%.1f key widths/s", speed)).font(.callout).foregroundColor(.secondary)
                }
                ForEach(Array(last.analysis.issues.enumerated()), id: \.offset) { _, issue in
                    Label {
                        Text(issueText(issue))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    }
                }
                if last.analysis.issues.isEmpty {
                    Text("Clean swipe.").font(.callout).foregroundColor(.secondary)
                }
            } else {
                Text("Swipe to begin.").foregroundColor(.secondary)
            }
        }
    }

    private func issueText(_ issue: Issue) -> String {
        // The analyzer writes the detail in Russian (the data the person sees
        // while typing); prefix the kind so the English UI stays readable.
        let kind: String
        switch issue.kind {
        case .skippedLetter: kind = "Missed letter"
        case .turnCut: kind = "Cut the turn"
        case .overshoot: kind = "Overshot the turn"
        case .badStart: kind = "Start missed"
        case .badEnd: kind = "End missed"
        case .extraTurn: kind = "Extra turn"
        case .loop: kind = "Loop"
        }
        return "\(kind): \(issue.detail)"
    }

    // MARK: Progress and profile

    private var progressSection: some View {
        Section {
            HStack {
                Text("Overall")
                Spacer()
                Text(String(format: "%.0f%%", game.overall * 100)).bold()
            }
            ProgressView(value: Double(game.overall))
            ForEach(game.progress, id: \.key) { g in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(groupLabel(g.key))
                        Spacer()
                        Text("\(g.n)/\(g.goalN)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if g.done {
                            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                        } else if g.homogeneous == false {
                            Image(systemName: "arrow.triangle.2.circlepath").foregroundColor(.orange)
                        }
                    }
                    ProgressView(value: Double(g.progress))
                }
            }
        } header: {
            Text("Profile progress")
        } footer: {
            Text("Each group fills up with attempts: n observations and a standard error under its goal. The orange circle means the estimates disagree — the hand changed during the session. A group is done when the bar is full, its spread is under the goal and the attempts agree.")
        }
    }

    private func groupLabel(_ key: String) -> String {
        switch key {
        case "aim.row.0": return "Aim, top row"
        case "aim.row.1": return "Aim, middle row"
        case "aim.row.2": return "Aim, bottom row"
        case "aim.edge.left": return "Aim, left edge"
        case "aim.edge.right": return "Aim, right edge"
        case "spread": return "Aim spread"
        case "cut.0": return "Turn cut 0–45°"
        case "cut.1": return "Turn cut 45–90°"
        case "cut.2": return "Turn cut 90–135°"
        case "cut.3": return "Turn cut 135–180°"
        case "start": return "Start offset"
        case "end": return "End offset"
        case "speed": return "Speed"
        case "skip": return "Letter skips"
        case "double": return "Doubled letters"
        case "path": return "Path wiggle"
        default: return key
        }
    }

    private var profileSection: some View {
        Section {
            if let report = game.replayReport {
                Text(report).font(.callout)
            }
            HStack {
                Button("Check and apply") { game.applyProfile() }
                    .disabled(!game.hasProfileData)
                Button("Delete profile", role: .destructive) { game.deleteProfile() }
                    .disabled(game.profileInstalled == nil)
            }
            if let name = game.profileInstalled {
                Text("Installed: \(name)").font(.callout).foregroundColor(.secondary)
            }
        } header: {
            Text("Apply to the keyboard")
        } footer: {
            Text("Applying re-decodes the last swipes with the new profile first: if the keyboard would recognize fewer words, the check says so and nothing is applied. The keyboard picks the profile up on the next swipe.")
        }
    }
}

// MARK: - Game model

/// One finished swipe of the game, kept for the review overlay and the
/// feedback list.
struct GameAttempt: Identifiable {
    let id = UUID()
    let word: String
    let round: Int
    let position: Int
    let points: [CalibrationAttempt.TimedPoint]
    let candidates: [String]
    let analysis: TraceAnalysis
}

/// The calibration game's state and work. All decoding and estimation runs on
/// a background queue; the view only observes published values.
final class CalibrationGame: ObservableObject {
    @Published var language = "ru" {
        didSet {
            guard language != oldValue else { return }
            // The session belongs to one language; switching ends it.
            session = nil
            last = nil
            finished = false
            refresh()
        }
    }
    @Published var session: CalibrationSession?
    @Published var roundIdx = 0
    @Published var pos = 0
    @Published var last: GameAttempt?
    @Published var profile = HandwritingProfile(language: "ru")
    @Published var attemptsTotal = 0
    @Published var packReady = false
    @Published var finished = false
    @Published var replayReport: String?
    /// The installed profile's date, or nil when none is installed.
    @Published var profileInstalled: String?

    private var pack: LanguagePack?
    /// The language `pack` was loaded for; a switch reloads it.
    private var packLanguage: String?
    private let queue = DispatchQueue(label: "calibration.game", qos: .userInitiated)

    var layout: KeyboardLayout { language == "en" ? .english : .russian }
    var roundWords: [String] {
        guard let s = session, roundIdx < s.rounds.count else { return [] }
        return s.rounds[roundIdx].words
    }
    var currentWord: String? {
        guard pos < roundWords.count else { return nil }
        return roundWords[pos]
    }
    var roundFeedback: Bool {
        session.map { roundIdx < $0.rounds.count && $0.rounds[roundIdx].feedback } ?? false
    }
    /// The review overlay only makes sense with feedback on (round 2).
    var reviewOverlay: SwipeOverlay? {
        guard let last, roundFeedback else { return nil }
        return SwipeOverlay(points: last.analysis.resampled,
                            issues: last.analysis.issues.map { ($0.point, $0.target) })
    }
    var progress: [GroupProgress] { CalibrationProgress.progress(profile: profile) }
    var overall: Float { CalibrationProgress.overall(profile: profile) }
    var hasProfileData: Bool { attemptsTotal > 0 }

    // MARK: Lifecycle

    func refresh() {
        loadPackIfNeeded()
        loadProfile()
    }

    private func loadPackIfNeeded() {
        guard packLanguage != language else { return }
        let lang: Language = language == "en" ? .english : .russian
        let want = language
        queue.async { [weak self] in
            let loaded = try? LanguagePack.bundled(lang)
            DispatchQueue.main.async {
                self?.pack = loaded
                self?.packReady = loaded != nil
                // Only remember a successful load, so a failure retries.
                if loaded != nil { self?.packLanguage = want }
            }
        }
    }

    /// Loads the installed profile (if any) so scoring uses the person's real
    /// speed, and re-estimates from the whole attempt log for the progress bar.
    func loadProfile() {
        replayReport = nil
        queue.async { [weak self] in
            guard let self else { return }
            let url = VoiceBridge.handwritingProfileURL(language: self.language)
            let installed = url.flatMap { HandwritingProfile.load(url: $0) }
            let traced = self.readAttempts()
            let estimated = ProfileEstimator.estimate(attempts: traced, language: self.language)
            let name: String?
            if let installed {
                let f = DateFormatter()
                f.dateStyle = .medium
                f.timeStyle = .short
                name = f.string(from: installed.updatedAt)
            } else {
                name = nil
            }
            DispatchQueue.main.async {
                self.profile = installed ?? estimated
                self.profileInstalled = name
                self.attemptsTotal = traced.count
            }
        }
    }

    private func readAttempts() -> [TracedAttempt] {
        guard let url = VoiceBridge.calibrationAttemptsURL else { return [] }
        let layout = self.layout
        let lang = self.language
        return CalibrationAttempt.read(url: url)
            .filter { $0.language == lang && abs($0.keyboardWidth - layout.width) < 0.01 }
            .map { TracedAttempt(analysis: $0.analyze(layout: layout), weight: 1, session: $0.session) }
            .filter { $0.analysis.score.valid && !$0.analysis.letters.isEmpty }
    }

    func startSession() {
        loadPackIfNeeded()
        guard pack != nil else { return }
        session = CalibrationSession.make(language: language, seed: UInt64(Date().timeIntervalSince1970))
        roundIdx = 0
        pos = 0
        last = nil
        finished = false
    }

    func endSession() {
        session = nil
        last = nil
    }

    func skip() { advance() }

    // MARK: Swipes

    func finishSwipe(points: [Pt], times: [TimeInterval]) {
        guard let pack, let word = currentWord, let session,
              roundIdx < session.rounds.count, pos < session.rounds[roundIdx].words.count else { return }
        let timed = zip(points, times).map {
            CalibrationAttempt.TimedPoint(x: $0.0.x, y: $0.0.y, t: $0.1 * 1000)
        }
        let (round, position, feedback) = (roundIdx + 1, pos, session.rounds[roundIdx].feedback)
        let sessionID = String(session.seed)
        let layout = self.layout
        let lang = self.language
        let typical = profile.typicalSpeed
        queue.async { [weak self] in
            guard let self else { return }
            let cands = pack.decoder.decode(points, limit: 8).map(\.word)
            let analysis = TraceAnalyzer.analyze(points: points, times: times, word: word,
                                                 layout: layout, topCandidate: cands.first,
                                                 typicalSpeed: typical)
            if let url = VoiceBridge.calibrationAttemptsURL {
                let record = CalibrationAttempt(word: word, language: lang, session: sessionID,
                                                round: round, position: position, feedback: feedback,
                                                points: timed, candidates: cands, score: analysis.score,
                                                build: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
                                                keyboardWidth: layout.width)
                try? CalibrationAttempt.append(record, to: url)
            }
            let traced = self.readAttempts()
            let estimated = ProfileEstimator.estimate(attempts: traced, language: lang)
            DispatchQueue.main.async {
                self.last = GameAttempt(word: word, round: round, position: position,
                                        points: timed, candidates: cands, analysis: analysis)
                self.profile = estimated
                self.attemptsTotal = traced.count
                self.advance()
            }
        }
    }

    private func advance() {
        guard let session, roundIdx < session.rounds.count else { return }
        pos += 1
        if pos >= session.rounds[roundIdx].words.count {
            if roundIdx + 1 < session.rounds.count {
                roundIdx += 1
                pos = 0
            } else {
                // Session complete: the attempts stay in the log; a new session
                // starts from the setup screen.
                self.session = nil
                self.finished = true
            }
        }
    }

    // MARK: Apply

    /// Replay check (cal.md, «Применение»): re-decode the recent attempts with
    /// the profile applied and compare the recognition rate with the plain
    /// decoder. Apply only when the profile does not make things worse.
    func applyProfile() {
        queue.async { [weak self] in
            guard let self, let pack = self.pack else { return }
            let layout = self.layout
            let lang = self.language
            guard let url = VoiceBridge.calibrationAttemptsURL else { return }
            let recent = Array(CalibrationAttempt.read(url: url)
                .filter { $0.language == lang && abs($0.keyboardWidth - layout.width) < 0.01 }
                .suffix(30))
            guard !recent.isEmpty else { return }

            var plainOK = 0, profileOK = 0
            let prof = ProfileEstimator.estimate(attempts: recent.map {
                TracedAttempt(analysis: $0.analyze(layout: layout), weight: 1, session: $0.session)
            }, language: lang)
            for a in recent {
                let points = a.points.map(\.pt)
                let word = a.word
                let plainTop = pack.decoder.decode(points, limit: 16).first?.word
                let shifted = prof.shifted(points)
                var cands = pack.decoder.decode(shifted, limit: 16)
                cands = prof.rescore(cands, points: points, layout: layout)
                let profileTop = cands.first?.word
                if TraceAnalyzer.normalize(plainTop ?? "") == TraceAnalyzer.normalize(word) { plainOK += 1 }
                if TraceAnalyzer.normalize(profileTop ?? "") == TraceAnalyzer.normalize(word) { profileOK += 1 }
            }
            let n = Float(recent.count)
            let plainPct = Float(plainOK) / n * 100
            let profilePct = Float(profileOK) / n * 100

            // Save with every part enabled; the keyboard applies what is here.
            var saved = prof
            saved.updatedAt = Date()
            saved.keyboardWidth = layout.width
            saved.applied = ["shift": true, "tolerances": true, "tempo": true]
            let profileURL = VoiceBridge.handwritingProfileURL(language: lang)
            let report: String
            if profilePct < plainPct - 5 {
                report = String(format: "Replay check: the keyboard would recognize %.0f%% of the last %d swipes with the profile, %.0f%% without. Not applied — try a fuller session.",
                                profilePct, recent.count, plainPct)
                if let profileURL { try? FileManager.default.removeItem(at: profileURL) }
            } else {
                report = String(format: "Replay check passed: %.0f%% recognized (was %.0f%%). Applied.", profilePct, plainPct)
                if let profileURL { try? saved.save(to: profileURL) }
            }
            DispatchQueue.main.async {
                self.replayReport = report
                if profilePct >= plainPct - 5 {
                    self.profile = saved
                    let f = DateFormatter()
                    f.dateStyle = .medium
                    f.timeStyle = .short
                    self.profileInstalled = f.string(from: saved.updatedAt)
                    VoiceBridge.settingsChanged()
                } else {
                    self.profileInstalled = nil
                }
            }
        }
    }

    func deleteProfile() {
        queue.async { [weak self] in
            guard let self else { return }
            if let url = VoiceBridge.handwritingProfileURL(language: self.language) {
                try? FileManager.default.removeItem(at: url)
            }
            DispatchQueue.main.async {
                self.profileInstalled = nil
                self.replayReport = nil
                VoiceBridge.settingsChanged()
            }
        }
    }
}

// MARK: - Swipe surface

/// What the review overlay draws: the last swipe's trajectory and the marked
/// problems, in layout coordinates.
struct SwipeOverlay {
    var points: [Pt]
    var issues: [(point: Pt, target: Pt?)]
}

/// The game's swipe surface: the letter keys of the layout, the live trail and
/// the review overlay. Touch coordinates come back in layout units (key
/// widths), the same units the decoder and the journal use.
struct SwipeSurface: View {
    let layout: KeyboardLayout
    var overlay: SwipeOverlay?
    let onEnded: ([Pt], [TimeInterval]) -> Void

    @State private var stroke: [(location: CGPoint, time: Double)] = []
    @State private var scale: Double = 1   // view points per layout unit

    var body: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(.secondarySystemBackground))
                ForEach(layout.letterKeys) { key in
                    keyView(key)
                }
                trail
                if let overlay {
                    overlayView(overlay)
                }
            }
            .onAppear { scale = Double(geo.size.width) / Double(layout.width) }
            .onChange(of: geo.size.width) { scale = Double($0) / Double(layout.width) }
        }
        .aspectRatio(CGFloat(layout.width) / CGFloat(layout.height), contentMode: .fit)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    stroke.append((v.location, ProcessInfo.processInfo.systemUptime))
                }
                .onEnded { _ in endStroke() }
        )
    }

    private func keyView(_ key: Key) -> some View {
        let f = key.frame
        let s = CGFloat(scale)
        return RoundedRectangle(cornerRadius: 5)
            .fill(Color(.systemBackground))
            .overlay(Text(key.label).font(.system(size: max(10, s * 0.42))))
            .frame(width: CGFloat(f.w) * s - 2, height: CGFloat(f.h) * s - 4)
            .offset(x: (CGFloat(f.x) + CGFloat(f.w) / 2) * s, y: (CGFloat(f.y) + CGFloat(f.h) / 2) * s)
    }

    private var trail: some View {
        Path { p in
            guard let first = stroke.first else { return }
            p.move(to: first.location)
            for pt in stroke.dropFirst() { p.addLine(to: pt.location) }
        }
        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        .allowsHitTesting(false)
    }

    private func overlayView(_ overlay: SwipeOverlay) -> some View {
        let s = CGFloat(scale)
        return ZStack {
            Path { p in
                guard let first = overlay.points.first else { return }
                p.move(to: CGPoint(x: CGFloat(first.x) * s, y: CGFloat(first.y) * s))
                for pt in overlay.points.dropFirst() {
                    p.addLine(to: CGPoint(x: CGFloat(pt.x) * s, y: CGFloat(pt.y) * s))
                }
            }
            .stroke(Color.gray.opacity(0.7), style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
            ForEach(overlay.issues.indices, id: \.self) { i in
                let issue = overlay.issues[i]
                Circle()
                    .stroke(Color.orange, lineWidth: 2)
                    .frame(width: 18, height: 18)
                    .position(x: CGFloat(issue.point.x) * s, y: CGFloat(issue.point.y) * s)
                if let target = issue.target {
                    Circle()
                        .stroke(Color.red.opacity(0.8), lineWidth: 1.5)
                        .frame(width: 10, height: 10)
                        .position(x: CGFloat(target.x) * s, y: CGFloat(target.y) * s)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func endStroke() {
        defer { stroke = [] }
        guard stroke.count >= 3, scale > 0,
              let t0 = stroke.first?.time, let tl = stroke.last?.time, tl - t0 >= 0.05 else { return }
        // View points to layout units; times in seconds from the swipe start.
        let pts = stroke.map { Pt(Float($0.location.x) / Float(scale), Float($0.location.y) / Float(scale)) }
        let times = stroke.map { $0.time - t0 }
        onEnded(pts, times)
    }
}
