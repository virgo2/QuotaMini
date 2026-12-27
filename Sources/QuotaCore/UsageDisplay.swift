import Foundation

/// 메뉴바·팝오버의 %가 뜻하는 것: 남은 양(기본) 또는 사용량. 조회 결과는 늘 남은 양으로 보관하고 표시할 때만 바꾼다.
public enum UsageDisplay: String, CaseIterable, Sendable {
    case remaining, used

    public static let defaultsKey = "usageDisplay"

    /// `UserDefaults` 저장값을 검증한다. 미설정·손상·모르는 값이면 기본값(남은 양).
    public static func sanitized(_ stored: Any?) -> UsageDisplay {
        (stored as? String).flatMap(UsageDisplay.init(rawValue:)) ?? .remaining
    }
}
