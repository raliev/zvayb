import Foundation

/// Channel between the keyboard extension and the container app.
///
/// iOS forbids keyboards from using the microphone, so the app records and
/// processes speech while the keyboard only sends commands and inserts the
/// result. Both sides share small JSON files in the App Group container and
/// ping each other with Darwin notifications (which reach a backgrounded app
/// as long as it is running, i.e. while its audio session is active).
public enum VoiceBridge {
    public static let appGroup = "group.com.raufaliev.swipekeyboard"
    public static let appURL = URL(string: "swipekeyboard://voice")!

    /// Settings the keyboard reads (requires Full Access on the keyboard side).
    public static var sharedDefaults: UserDefaults? { UserDefaults(suiteName: appGroup) }
    /// Experimental context model on/off.
    public static let contextModelKey = "experimentalContextModel"
    /// Experimental neural swipe decoder on/off.
    public static let neuralDecoderKey = "experimentalNeuralDecoder"
    /// Learning from corrections on/off (default on).
    public static let personalSwipesKey = "learnFromCorrections"
    /// Also learn from retried swipes and fixed endings, and unlearn rejected ones (default on).
    public static let adaptiveLearningKey = "adaptiveSwipeLearning"
    /// Space before a letter tapped right after a swiped word on/off (default on).
    public static let spaceAfterSwipeKey = "spaceBeforeTapAfterSwipe"
    /// Decode a retried swipe together with the deleted attempts (default on).
    public static let retryFusionKey = "retrySwipeFusion"
    /// Slow swipes literal, fast swipes by the dictionary (default on).
    public static let tempoAdaptationKey = "swipeTempoAdaptation"

    /// Remembered corrected swipes per language, shared so the app can clear them.
    public static func personalSwipesURL(language: String) -> URL? {
        container?.appendingPathComponent("personal_\(language).json")
    }

    /// Handwriting profile per language (calibration game output), shared so
    /// the keyboard reads it on every swipe.
    public static func handwritingProfileURL(language: String) -> URL? {
        container?.appendingPathComponent("profile_\(language).json")
    }

    /// Every calibration attempt ever made, JSONL (cal.md, «Журнал попыток»).
    public static var calibrationAttemptsURL: URL? {
        container?.appendingPathComponent("calibration_attempts.jsonl")
    }

    /// Swipe journal on/off (default on) and how many swipes it keeps.
    public static let swipeLogKey = "swipeLogEnabled"
    public static let swipeLogLimitKey = "swipeLogLimit"
    public static let defaultSwipeLogLimit = 2000

    static let commandNotification = "com.raufaliev.swipekeyboard.command"
    static let statusNotification = "com.raufaliev.swipekeyboard.status"
    static let settingsNotification = "com.raufaliev.swipekeyboard.settings"

    public struct Request: Codable, Equatable, Sendable {
        public var id: UUID
        /// Language the result must be in ("ru", "en") — the keyboard's current one.
        public var language: String
        public var withScreenshot: Bool
        /// Text before the cursor, as context for the LLM.
        public var context: String

        public init(language: String, withScreenshot: Bool, context: String) {
            self.id = UUID()
            self.language = language
            self.withScreenshot = withScreenshot
            self.context = context
        }
    }

    /// `release` turns the armed microphone off right away.
    public enum Command: String, Codable, Sendable { case start, stop, cancel, release }

    public struct CommandMessage: Codable, Sendable {
        public var command: Command
        public var request: Request?
        public var sent: Date
        public init(_ command: Command, request: Request? = nil) {
            self.command = command
            self.request = request
            self.sent = Date()
        }
    }

    public enum Phase: String, Codable, Sendable { case idle, recording, processing, done, failed }

    public struct Status: Codable, Sendable {
        public var phase: Phase = .idle
        public var requestID: UUID?
        /// Live transcript while recording.
        public var partial = ""
        public var result: String?
        public var error: String?
        /// While the app keeps its microphone session alive, the keyboard can
        /// start recording without bouncing to the app.
        public var armedUntil: Date?
        /// Last heartbeat from the app.
        public var updated = Date()
        public init() {}

        public var isArmed: Bool {
            guard let until = armedUntil else { return false }
            return until > Date() && Date().timeIntervalSince(updated) < 3
        }
    }

    // MARK: Storage

    /// Library/Bridge inside the App Group container (Library is also what
    /// Xcode's device file access can read, which helps debugging).
    static var container: URL? {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else { return nil }
        let dir = root.appendingPathComponent("Library/Bridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Appends a line to Library/Bridge/bridge.log, shared by app and keyboard.
    public static func log(_ source: String, _ message: String) {
        guard let url = container?.appendingPathComponent("bridge.log") else { return }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        let line = "\(f.string(from: Date())) [\(source)] \(message)\n"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           (attrs[.size] as? Int ?? 0) > 200_000 {
            try? FileManager.default.removeItem(at: url)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    public enum Availability: Equatable {
        case ok
        /// containerURL returned nil: the App Group is missing from the signature.
        case noContainer
        /// Container exists but can't be written: typically no Full Access.
        case notWritable(String)
    }

    /// Checks the shared container by actually writing a probe file
    /// (isWritableFile is unreliable inside the extension sandbox).
    public static func checkAvailability() -> Availability {
        guard let dir = container else { return .noContainer }
        let probe = dir.appendingPathComponent(".probe")
        do {
            try Data("ok".utf8).write(to: probe, options: .atomic)
            return .ok
        } catch {
            return .notWritable((error as NSError).localizedDescription)
        }
    }

    public static var isAvailable: Bool { checkAvailability() == .ok }

    static func write<T: Encodable>(_ value: T, _ name: String) {
        guard let url = container?.appendingPathComponent(name),
              let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func read<T: Decodable>(_ type: T.Type, _ name: String) -> T? {
        guard let url = container?.appendingPathComponent(name),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    // Keyboard -> app
    public static func send(_ message: CommandMessage) {
        write(message, "command.json")
        post(commandNotification)
    }
    public static func readCommand() -> CommandMessage? { read(CommandMessage.self, "command.json") }

    // App -> keyboard
    public static func publish(_ status: Status, notify: Bool = true) {
        var s = status
        s.updated = Date()
        write(s, "status.json")
        if notify { post(statusNotification) }
    }
    public static func readStatus() -> Status { read(Status.self, "status.json") ?? Status() }

    // MARK: Darwin notifications

    static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(name as CFString), nil, nil, true)
    }

    /// Observes notifications while the returned object is alive.
    public static func observeCommands(_ handler: @escaping () -> Void) -> DarwinObserver {
        DarwinObserver(commandNotification, handler)
    }
    public static func observeStatus(_ handler: @escaping () -> Void) -> DarwinObserver {
        DarwinObserver(statusNotification, handler)
    }

    // App -> keyboard: shared settings changed, re-read them.
    public static func settingsChanged() { post(settingsNotification) }
    public static func observeSettings(_ handler: @escaping () -> Void) -> DarwinObserver {
        DarwinObserver(settingsNotification, handler)
    }
}

public final class DarwinObserver {
    private let name: String
    private let handler: () -> Void

    init(_ name: String, _ handler: @escaping () -> Void) {
        self.name = name
        self.handler = handler
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(center, observer, { _, observer, _, _, _ in
            guard let observer else { return }
            let me = Unmanaged<DarwinObserver>.fromOpaque(observer).takeUnretainedValue()
            DispatchQueue.main.async { me.handler() }
        }, name as CFString, nil, .deliverImmediately)
    }

    deinit {
        CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                           Unmanaged.passUnretained(self).toOpaque(),
                                           CFNotificationName(name as CFString), nil)
    }
}
