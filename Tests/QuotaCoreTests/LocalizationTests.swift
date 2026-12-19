import Foundation
import Testing
@testable import QuotaCore

@Suite struct CoreLocalizationTests {
    private static func loadStrings(language: String) throws -> [String: String] {
        let url = try #require(
            CoreL10n.bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: "\(language).lproj")
        )
        let dict = try #require(NSDictionary(contentsOf: url) as? [String: String])
        return dict
    }

    private static func formatSpecifiers(in text: String) -> [String] {
        let pattern = #"%(\d+\$)?[@diuoxXfFeEgGcCsSp]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    @Test func englishAndKoreanTablesHaveIdenticalKeysAndSpecifiers() throws {
        let en = try Self.loadStrings(language: "en")
        let ko = try Self.loadStrings(language: "ko")

        #expect(!en.isEmpty)
        #expect(Set(en.keys) == Set(ko.keys), "en/ko 번역 키가 100% 일치해야 함")

        for key in en.keys.sorted() {
            let enVal = try #require(en[key])
            let koVal = try #require(ko[key])
            #expect(!enVal.isEmpty, "en[\(key)] 비어 있음")
            #expect(!koVal.isEmpty, "ko[\(key)] 비어 있음")
            #expect(
                Self.formatSpecifiers(in: enVal) == Self.formatSpecifiers(in: koVal),
                "포맷 지정자 불일치: \(key) -> en=\(enVal), ko=\(koVal)"
            )
        }
    }

    @Test func resetTextFormatsInBothLanguages() throws {
        let enBundle = try #require(CoreL10n.lprojBundle(for: "en"))
        let koBundle = try #require(CoreL10n.lprojBundle(for: "ko"))
        let now = Date(timeIntervalSince1970: 0)

        #expect(QuotaFetcher.resetText(Date(timeIntervalSince1970: 8040), now: now, bundle: enBundle) == "Resets in 2h 14m")
        #expect(QuotaFetcher.resetText(Date(timeIntervalSince1970: 600), now: now, bundle: enBundle) == "Resets in 10m")
        #expect(QuotaFetcher.resetText(nil, now: now, bundle: enBundle) == "Reset time unknown")

        #expect(QuotaFetcher.resetText(Date(timeIntervalSince1970: 8040), now: now, bundle: koBundle) == "2h 14m 후 초기화")
        #expect(QuotaFetcher.resetText(Date(timeIntervalSince1970: 600), now: now, bundle: koBundle) == "10m 후 초기화")
        #expect(QuotaFetcher.resetText(nil, now: now, bundle: koBundle) == "초기화 시각 모름")
    }

    @Test func loginScriptFormatsInBothLanguages() throws {
        let enBundle = try #require(CoreL10n.lprojBundle(for: "en"))
        let koBundle = try #require(CoreL10n.lprojBundle(for: "ko"))

        let enScript = LoginCommand.script(for: .codex, executable: "/usr/local/bin/codex", bundle: enBundle)
        #expect(enScript.contains("QuotaMini: Starting Codex sign-in."))
        #expect(enScript.contains("Refresh Now"))

        let koScript = LoginCommand.script(for: .codex, executable: "/usr/local/bin/codex", bundle: koBundle)
        #expect(koScript.contains("QuotaMini: Codex 다시 로그인을 시작합니다."))
        #expect(koScript.contains("지금 새로고침"))
    }

    @Test func preferredBundleSelectsKoreanAndFallsBackToEnglish() {
        let ko = CoreL10n.preferredBundle(preferredLanguages: ["ko-KR", "en-US"])
        let en = CoreL10n.preferredBundle(preferredLanguages: ["en-US"])
        let fallback = CoreL10n.preferredBundle(preferredLanguages: ["ja-JP", "fr-FR"])
        let secondaryKo = CoreL10n.preferredBundle(preferredLanguages: ["ja-JP", "ko-KR"])

        #expect(CoreL10n.string("reset.unknown", bundle: ko) == "초기화 시각 모름")
        #expect(CoreL10n.string("reset.unknown", bundle: en) == "Reset time unknown")
        #expect(CoreL10n.string("reset.unknown", bundle: fallback) == "Reset time unknown")
        #expect(CoreL10n.string("reset.unknown", bundle: secondaryKo) == "초기화 시각 모름")
    }
}
