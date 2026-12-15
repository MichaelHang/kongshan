import Foundation

/// Which language the UI renders in. Raw values match `AppSettings.appLanguage`.
public enum AppLanguage: String, CaseIterable, Sendable {
    case system
    case zh
    case en

    /// The `.lproj` this choice resolves to. `system` follows the user's macOS
    /// language list, so a Chinese system gets Chinese and anything else English.
    public var lprojName: String {
        switch self {
        case .zh: return "zh-Hans"
        case .en: return "en"
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.hasPrefix("zh") ? "zh-Hans" : "en"
        }
    }

    /// Whether this choice renders Chinese. `system` is resolved against the
    /// user's macOS language list.
    public var rendersChinese: Bool { lprojName == "zh-Hans" }
}

/// Runtime-switchable lookup table. `L()` reads `bundle`, so switching language
/// takes effect on the next body evaluation — no relaunch needed.
///
/// Chinese literals are the keys. A bundle without a `Localizable.strings`
/// (zh-Hans, and unit tests, which have no app bundle) falls through to the key
/// itself, so untranslated strings still read as Chinese.
public enum Localization {
    private static let lock = NSLock()
    private static var _bundle: Bundle?
    private static var _language: AppLanguage = .system

    /// The bundle `L()` currently reads. `nil` means "return the key verbatim".
    public static var bundle: Bundle? {
        lock.lock(); defer { lock.unlock() }
        return _bundle
    }

    public static var language: AppLanguage {
        lock.lock(); defer { lock.unlock() }
        return _language
    }

    /// Point `L()` at another language's table. Safe to call repeatedly; a
    /// missing `.lproj` falls back to the Chinese keys rather than to English.
    public static func apply(_ language: AppLanguage) {
        let resolved = Self.bundle(for: language)
        lock.lock()
        _language = language
        _bundle = resolved
        lock.unlock()
    }

    private static func bundle(for language: AppLanguage) -> Bundle? {
        guard let url = Bundle.main.url(forResource: language.lprojName, withExtension: "lproj") else {
            return nil
        }
        return Bundle(url: url)
    }
}

/// Looks `key` up in the currently selected localization table.
public func L(_ key: String) -> String {
    guard let bundle = Localization.bundle else { return key }
    return bundle.localizedString(forKey: key, value: key, table: nil)
}

/// Localizes a format string and fills its placeholders.
public func Lf(_ key: String, _ args: CVarArg...) -> String {
    String(format: L(key), arguments: args)
}
