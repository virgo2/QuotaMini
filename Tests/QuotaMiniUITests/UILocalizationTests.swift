import Foundation
import Testing
@testable import QuotaMiniUI

@Suite struct UILocalizationTests {
    private static func loadStrings(language: String) throws -> [String: String] {
        let url = try #require(
            UIL10n.bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: "\(language).lproj")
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
        #expect(Set(en.keys) == Set(ko.keys), "UI en/ko 번역 키가 100% 일치해야 함")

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

    @Test func resolvesBothEnglishAndKoreanStrings() throws {
        let en = try #require(UIL10n.lprojBundle(for: "en"))
        let ko = try #require(UIL10n.lprojBundle(for: "ko"))

        #expect(UIL10n.string("popover.auto_refresh_minutes", bundle: en) == "Auto Refresh (min)")
        #expect(UIL10n.string("popover.auto_refresh_minutes", bundle: ko) == "자동 갱신 (분)")
        #expect(UIL10n.string("popover.menubar_style", bundle: en) == "Menu Bar")
        #expect(UIL10n.string("popover.menubar_style", bundle: ko) == "메뉴바 표시")
        #expect(UIL10n.string("popover.menubar_style.standard", bundle: en) == "Standard")
        #expect(UIL10n.string("popover.menubar_style.standard", bundle: ko) == "기본")
        #expect(UIL10n.string("popover.menubar_style.compact", bundle: en) == "Mini")
        #expect(UIL10n.string("popover.menubar_style.compact", bundle: ko) == "초미니")
        #expect(UIL10n.string("popover.signing_in_browser", bundle: en) == "Waiting for browser sign-in…")
        #expect(UIL10n.string("popover.signing_in_browser", bundle: ko) == "브라우저에서 로그인 중…")
        #expect(UIL10n.string("popover.login_failed_note", bundle: en) == "Browser sign-in did not finish")
        #expect(UIL10n.string("popover.login_failed_note", bundle: ko) == "브라우저 로그인을 완료하지 못했습니다")
        #expect(UIL10n.string("popover.login_cli_not_found", bundle: en) == "CLI not found")
        #expect(UIL10n.string("popover.login_cli_not_found", bundle: ko) == "CLI를 찾지 못했습니다")
        #expect(UIL10n.string("popover.open_in_terminal", bundle: en) == "Open in Terminal")
        #expect(UIL10n.string("popover.open_in_terminal", bundle: ko) == "터미널에서 열기")
        #expect(UIL10n.string("popover.cancel", bundle: en) == "Cancel")
        #expect(UIL10n.string("popover.cancel", bundle: ko) == "취소")
        #expect(UIL10n.format("popover.interval_minutes", bundle: en, 2) == "2m")
        #expect(StatusBarRenderer.toolTip(for: .remaining, bundle: en) == "5-hour limit left")
        #expect(StatusBarRenderer.toolTip(for: .used, bundle: ko) == "5시간 한도 사용량")
        #expect(UIL10n.format("popover.interval_minutes", bundle: ko, 2) == "2분")
        #expect(UIL10n.format("popover.status.stale_recent", bundle: en, "Rate limited (429)") == "Rate limited (429) · last reading")
        #expect(UIL10n.format("popover.status.stale_recent", bundle: ko, "요청 제한(429)") == "요청 제한(429) · 직전 값")
        #expect(UIL10n.format("popover.status.stale_minutes", bundle: en, "Rate limited (429)", 5) == "Rate limited (429) · 5m ago")
        #expect(UIL10n.format("popover.status.stale_minutes", bundle: ko, "요청 제한(429)", 5) == "요청 제한(429) · 5분 전 값")
        #expect(UIL10n.format("login_item.register_failed", bundle: en, 1) == "Could not enable (code 1)")
        #expect(UIL10n.format("login_item.register_failed", bundle: ko, 1) == "등록하지 못했습니다 (코드 1)")
    }

    @Test func preferredBundleSelectsKoreanAndFallsBackToEnglish() {
        let ko = UIL10n.preferredBundle(preferredLanguages: ["ko-KR"])
        let en = UIL10n.preferredBundle(preferredLanguages: ["en-US"])
        let fallback = UIL10n.preferredBundle(preferredLanguages: ["de-DE"])

        #expect(UIL10n.string("popover.quit", bundle: ko) == "종료")
        #expect(UIL10n.string("popover.quit", bundle: en) == "Quit")
        #expect(UIL10n.string("popover.quit", bundle: fallback) == "Quit")
    }
}
