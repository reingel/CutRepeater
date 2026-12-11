import Foundation

/// The UI speaks Korean when the system (or the app's own setting in System Settings ▸ Language)
/// prefers Korean, and English otherwise.
enum AppLanguage {
    static let isKorean: Bool = {
        // In the .app bundle (en/ko declared) the bundle's choice honours a per-app language;
        // a bare SwiftPM executable has no localizations, so use the system list.
        let declared = Bundle.main.localizations.filter { $0 != "Base" }
        let lang = declared.count > 1 ? Bundle.main.preferredLocalizations.first : Locale.preferredLanguages.first
        return lang?.hasPrefix("ko") ?? false
    }()
}

/// Korean or English text for the UI. Both are written side by side so none can be missing.
func tr(_ ko: String, _ en: String) -> String {
    AppLanguage.isKorean ? ko : en
}
