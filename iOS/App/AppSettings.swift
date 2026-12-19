import Foundation
import Security

/// Settings edited in the app. The API key lives in the Keychain and never
/// reaches the keyboard extension: only the app talks to Claude.
enum AppSettings {
    static let models = ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-4-5"]
    static let efforts = ["low", "medium", "high"]
    static let speechLocales = [("ru-RU", "Русский"), ("en-US", "English")]

    enum Key {
        static let model = "model"
        static let effort = "effort"
        static let speechLocale = "speechLocale"
        static let sessionMinutes = "sessionMinutes"
        static let screenshotMaxAge = "screenshotMaxAgeMinutes"
        static let extraInstructions = "extraInstructions"
    }

    static var defaults: UserDefaults { .standard }

    static var model: String { defaults.string(forKey: Key.model) ?? models[0] }
    static var effort: String { defaults.string(forKey: Key.effort) ?? "low" }
    static var speechLocale: String { defaults.string(forKey: Key.speechLocale) ?? "ru-RU" }
    /// How long the microphone session stays alive after a dictation, so the
    /// next one starts without switching to the app.
    static var sessionMinutes: Int { defaults.object(forKey: Key.sessionMinutes) as? Int ?? 5 }
    static var screenshotMaxAgeMinutes: Int { defaults.object(forKey: Key.screenshotMaxAge) as? Int ?? 10 }
    static var extraInstructions: String { defaults.string(forKey: Key.extraInstructions) ?? "" }

    // MARK: API key (Keychain)

    private static let keychainQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.raufaliev.swipekeyboard",
        kSecAttrAccount as String: "anthropic-api-key",
    ]

    static var apiKey: String {
        get {
            var q = keychainQuery
            q[kSecReturnData as String] = true
            var out: AnyObject?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        set {
            SecItemDelete(keychainQuery as CFDictionary)
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            var q = keychainQuery
            q[kSecValueData as String] = Data(trimmed.utf8)
            // Readable while the phone is locked after first unlock, for background requests.
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}
