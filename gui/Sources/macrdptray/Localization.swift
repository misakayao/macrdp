import AppKit
import Foundation
import SwiftUI

/// Display language for macrdp Controller. Stored in UserDefaults so switching
/// updates the tray menu, main menu, Settings window, and dialogs immediately
/// without restarting the server or the controller.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system = "system"
    case zhHans = "zh-Hans"
    case en = "en"

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .system: return L10n.shared.isChinese ? "跟随系统" : "Follow System"
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }
}

final class L10n: ObservableObject {
    static let shared = L10n()
    static let defaultsKey = "macrdp.controller.language"
    static let didChangeNotification = Notification.Name("macrdp.controller.languageDidChange")

    @Published var language: AppLanguage {
        didSet {
            guard oldValue != language else { return }
            UserDefaults.standard.set(language.rawValue, forKey: Self.defaultsKey)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }

    private init() {
        if let raw = UserDefaults.standard.string(forKey: Self.defaultsKey),
           let saved = AppLanguage(rawValue: raw) {
            self.language = saved
        } else {
            self.language = .system
        }
    }

    var isChinese: Bool {
        switch language {
        case .zhHans:
            return true
        case .en:
            return false
        case .system:
            let preferred = Locale.preferredLanguages.first ?? ""
            return preferred.lowercased().hasPrefix("zh")
        }
    }

    func t(_ en: String, _ zh: String) -> String {
        isChinese ? zh : en
    }

    static func t(_ en: String, _ zh: String) -> String {
        shared.t(en, zh)
    }
}
