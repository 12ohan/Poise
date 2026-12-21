import Foundation
import SwiftUI

/// App UI language. Default is English; Turkish is user-selectable at runtime.
enum AppLanguage: String, CaseIterable {
    case en
    case tr

    var label: String {
        switch self {
        case .en: return "English"
        case .tr: return "Türkçe"
        }
    }
}

/// Runtime localization. Deliberately inline (`t(en, tr)`) rather than a key table:
/// every call site supplies both languages, so there are no missing-key bugs and no
/// separate `.strings` bundling. The current language is persisted and published, so
/// SwiftUI views that observe `Loc.shared` re-render immediately on a language switch.
@MainActor
final class Loc: ObservableObject {
    static let shared = Loc()

    private static let defaultsKey = "Poise.language"

    @Published private(set) var lang: AppLanguage

    private init() {
        if let raw = UserDefaults.standard.string(forKey: Self.defaultsKey),
           let l = AppLanguage(rawValue: raw) {
            lang = l
        } else {
            lang = .en   // default English
        }
    }

    func setLanguage(_ l: AppLanguage) {
        guard l != lang else { return }
        lang = l
        UserDefaults.standard.set(l.rawValue, forKey: Self.defaultsKey)
    }

    /// Pick the string for the current language.
    func t(_ en: String, _ tr: String) -> String {
        switch lang {
        case .en: return en
        case .tr: return tr
        }
    }
}

/// Non-view / non-@MainActor-isolated convenience. Reads the current language directly
/// from UserDefaults so it works from anywhere (e.g. building HTML off the main actor).
enum L {
    static var lang: AppLanguage {
        if let raw = UserDefaults.standard.string(forKey: "Poise.language"),
           let l = AppLanguage(rawValue: raw) { return l }
        return .en
    }
    static func t(_ en: String, _ tr: String) -> String {
        lang == .tr ? tr : en
    }
}
