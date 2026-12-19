import Foundation

/// 서비스별 표시 켜기/끄기 설정. 순서는 항상 `Service.allCases`로 고정하고 최소 1개 활성 불변식을 지킨다.
public enum ServicePreferences {
    public static let defaultsKey = "enabledServices"
    public static let defaultServices: [Service] = Service.allCases

    /// `UserDefaults` 저장값을 검증해 활성 서비스 목록을 돌려준다.
    /// 미설정·손상·잘못된 타입·빈 결과이면 기본값(3개 전부)으로 복구한다.
    public static func sanitizedEnabledServices(_ stored: Any?) -> [Service] {
        guard let rawArray = stored as? [Any] else { return defaultServices }
        let valid = Set(rawArray.compactMap { ($0 as? String).flatMap(Service.init(rawValue:)) })
        let ordered = Service.allCases.filter { valid.contains($0) }
        return ordered.isEmpty ? defaultServices : ordered
    }

    /// 저장용 `[String]`으로 정규화한다(중복 제거, 고정 순서, 비어 있으면 기본값).
    public static func encoded(_ services: [Service]) -> [String] {
        let valid = Set(services)
        let ordered = Service.allCases.filter { valid.contains($0) }
        let nonEmpty = ordered.isEmpty ? defaultServices : ordered
        return nonEmpty.map(\.rawValue)
    }

    /// 한 서비스를 켜거나 끈 결과를 돌려준다. 마지막 남은 1개 서비스는 끌 수 없다.
    public static func toggling(_ service: Service, enabled: Bool, in current: [Service]) -> [Service] {
        var set = Set(current)
        if set.isEmpty { set = Set(defaultServices) }
        if enabled {
            set.insert(service)
        } else if set.count > 1 || !set.contains(service) {
            set.remove(service)
        }
        let ordered = Service.allCases.filter { set.contains($0) }
        return ordered.isEmpty ? defaultServices : ordered
    }
}
