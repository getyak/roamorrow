import Foundation
import Observation

/// In-app language switcher.
///
/// iOS apps normally inherit the system language. We override that by writing
/// to the `AppleLanguages` UserDefaults key — the value is read by `Bundle`
/// on next launch to pick the matching `.lproj`. A relaunch is required for
/// the change to take effect (a hard iOS constraint without bundle swizzling).
@MainActor
@Observable
public final class LanguageService {
    /// The languages a traveler can pick from in settings, plus the option to follow the device.
    public enum Option: String, CaseIterable, Identifiable, Sendable {
        case system
        case english = "en"
        case simplifiedChinese = "zh-Hans"

        public var id: String { rawValue }

        /// `nil` for `.system` — fall back to `Locale.current`.
        public var locale: Locale? {
            switch self {
            case .system:            return nil
            case .english:           return Locale(identifier: "en")
            case .simplifiedChinese: return Locale(identifier: "zh-Hans")
            }
        }
    }

    public static let shared = LanguageService()

    /// UserDefaults key honoured by `Bundle` to pick the active `.lproj`.
    static let appleLanguagesKey = "AppleLanguages"
    /// Our own override marker so we can distinguish "user picked system"
    /// from "AppleLanguages happens to match the system language".
    static let overrideKey = "SoloCompass.LanguageOverride"

    public private(set) var current: Option

    private let defaults: UserDefaults
    private let systemLocaleOverride: Locale?

    public init(defaults: UserDefaults = .standard, systemLocale: Locale? = nil) {
        self.defaults = defaults
        self.systemLocaleOverride = systemLocale
        if let raw = defaults.string(forKey: Self.overrideKey),
           let option = Option(rawValue: raw) {
            self.current = option
        } else {
            self.current = .system
            // First launch (no override yet): if the system language is
            // Chinese, persist .simplifiedChinese so the bundle picks up
            // zh-Hans strings even when Bundle's preferred-localization
            // resolution picks .en due to a stale AppleLanguages value
            // left by another app. This makes the "iPhone in 中文 → app
            // opens in Chinese" expectation actually hold on first launch.
            let sysCode = (systemLocale ?? .current).language.languageCode?.identifier ?? ""
            if sysCode.lowercased().hasPrefix("zh") {
                self.current = .simplifiedChinese
                defaults.set(Option.simplifiedChinese.rawValue, forKey: Self.overrideKey)
                defaults.set([Option.simplifiedChinese.rawValue], forKey: Self.appleLanguagesKey)
            }
        }
    }

    /// Effective locale to pass to AI / formatters. Falls back to system
    /// when the user picked `.system`.
    public var effectiveLocale: Locale {
        current.locale ?? systemLocaleOverride ?? .current
    }

    /// Language of the text Roamorrow renders inside its own replies — nearby
    /// and route cards, the daily brief report. The model answers in the
    /// language of the traveler's message, so app-rendered reply text follows
    /// that same signal instead of the interface language, which can differ.
    public private(set) var replyLanguage: Option?

    /// Record the language of the message the traveler just sent.
    public func noteUserMessage(_ text: String) {
        guard let detected = Self.detectReplyLanguage(text), detected != replyLanguage else { return }
        replyLanguage = detected
    }

    /// Interface language as a concrete option, resolving `.system`.
    public var interfaceLanguage: Option {
        switch current {
        case .english, .simplifiedChinese:
            return current
        case .system:
            let code = (systemLocaleOverride ?? .current).language.languageCode?.identifier ?? ""
            return code.lowercased().hasPrefix("zh") ? .simplifiedChinese : .english
        }
    }

    /// Reply language, falling back to the interface language while the latest
    /// message carries no usable signal.
    public var resolvedReplyLanguage: Option { replyLanguage ?? interfaceLanguage }

    /// Locale for durations, distances and dates inside a reply.
    public var replyLocale: Locale { resolvedReplyLanguage.locale ?? effectiveLocale }

    /// Reply text in the resolved reply language, independent of the interface language.
    public func replyText(_ key: String, _ fallback: String) -> String {
        guard let bundle = Self.replyBundle(for: resolvedReplyLanguage) else {
            return NSLocalizedString(key, value: fallback, comment: "Reply text")
        }
        return bundle.localizedString(forKey: key, value: fallback, table: nil)
    }

    /// Han ideographs mark a Chinese message, Latin letters an English one.
    /// Digits, punctuation and emoji alone carry no signal.
    static func detectReplyLanguage(_ text: String) -> Option? {
        var hasHan = false
        var hasLatin = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF: hasHan = true
            case 0x41...0x5A, 0x61...0x7A: hasLatin = true
            default: break
            }
        }
        if hasHan { return .simplifiedChinese }
        return hasLatin ? .english : nil
    }

    static func replyBundle(for option: Option) -> Bundle? {
        let code: String
        switch option {
        case .english: code = "en"
        case .simplifiedChinese: code = "zh-Hans"
        case .system: return nil
        }
        for candidate in [Bundle.main, Bundle(for: LanguageService.self)] {
            guard let path = candidate.path(forResource: code, ofType: "lproj") else { continue }
            if let bundle = Bundle(path: path) { return bundle }
        }
        return nil
    }

    /// Persist the user's choice. Returns `true` when a relaunch is needed
    /// for UI strings to actually swap (always true except for no-op writes).
    @discardableResult
    public func setLanguage(_ option: Option) -> Bool {
        guard option != current else { return false }
        current = option

        switch option {
        case .system:
            defaults.removeObject(forKey: Self.overrideKey)
            defaults.removeObject(forKey: Self.appleLanguagesKey)
        case .english, .simplifiedChinese:
            defaults.set(option.rawValue, forKey: Self.overrideKey)
            defaults.set([option.rawValue], forKey: Self.appleLanguagesKey)
        }
        return true
    }
}
