import Foundation

/// `QuotaCore` 모듈의 영·한 다국어 문자열 조회.
enum CoreL10n {
    static let bundle: Bundle = .module
    /// 실행 환경(`QuotaMini.app`, CLI, `-AppleLanguages` 지정)의 선호 언어에 맞는 `.lproj` 번들.
    static let defaultBundle: Bundle = preferredBundle(from: .module)

    static func string(_ key: String, bundle: Bundle = defaultBundle) -> String {
        bundle.localizedString(forKey: key, value: nil, table: nil)
    }

    static func format(_ key: String, bundle: Bundle = defaultBundle, _ args: CVarArg...) -> String {
        String(format: string(key, bundle: bundle), arguments: args)
    }

    /// 지정 언어 코드(`en`, `ko`)의 `.lproj` 번들을 연다(시험·검증용).
    static func lprojBundle(for language: String) -> Bundle? {
        guard let path = bundle.path(forResource: language, ofType: "lproj") else { return nil }
        return Bundle(path: path)
    }

    /// 선호 언어 목록에 맞는 `.lproj` 번들을 고른다. CLI처럼 `Bundle.main`에 `Info.plist`가 없어도 정확히 전환된다.
    static func preferredBundle(
        from base: Bundle = .module,
        preferredLanguages: [String] = systemPreferredLanguages()
    ) -> Bundle {
        let supported = base.localizations.filter { $0 != "Base" }
        let matched = Bundle.preferredLocalizations(from: supported, forPreferences: preferredLanguages)
        for language in matched {
            if let path = base.path(forResource: language, ofType: "lproj"),
               let lproj = Bundle(path: path) {
                return lproj
            }
        }
        return base
    }

    private static func systemPreferredLanguages() -> [String] {
        if let configured = UserDefaults.standard.stringArray(forKey: "AppleLanguages"), !configured.isEmpty {
            return configured
        }
        return Locale.preferredLanguages
    }
}
