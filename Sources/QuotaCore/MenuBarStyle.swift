import Foundation

/// 메뉴바 아이콘 표시 방식: 기본(가로 1줄 로고+%) 또는 초미니(고대비 링 도트 · 1~3줄 스택).
public enum MenuBarStyle: String, CaseIterable, Sendable {
    case standard, compact

    public static let defaultsKey = "menuBarStyle"

    /// `UserDefaults` 저장값을 검증한다. 미설정·손상·모르는 값이면 기본값(`standard`).
    public static func sanitized(_ stored: Any?) -> MenuBarStyle {
        (stored as? String).flatMap(MenuBarStyle.init(rawValue:)) ?? .standard
    }
}
