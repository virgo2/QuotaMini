import Foundation

/// 자동 갱신 규칙(3단계). 화면 코드와 떼어 시험한다.
public enum RefreshPolicy {
    /// 고를 수 있는 갱신 간격(분). 기본은 2분(요청 제한 방지, AGENTS.md).
    public static let intervalChoices = [1, 2, 5]
    public static let defaultMinutes = 2
    /// 잠자기에서 깨어난 뒤 네트워크가 붙을 때까지 기다리는 시간(초).
    public static let wakeDelay: TimeInterval = 5
    /// 사용자가 고른 간격을 저장하는 UserDefaults 키.
    public static let defaultsKey = "refreshIntervalMinutes"

    /// 저장된 값이 고를 수 있는 간격이 아니면(없음·손상·옛 값) 기본 2분.
    public static func sanitizedMinutes(_ stored: Any?) -> Int {
        guard let number = stored as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return defaultMinutes
        }
        let minutes = number.intValue
        return intervalChoices.contains(minutes) && Double(minutes) == number.doubleValue ? minutes : defaultMinutes
    }

    /// 다음 자동 갱신 시각: 마지막 갱신 + 간격. 이미 지났으면 지금.
    /// 갱신 기록이 없거나 시계가 뒤로 가서 마지막 갱신이 미래여도 "지금 + 간격"보다 늦지 않다.
    public static func nextRefresh(lastUpdated: Date?, minutes: Int, now: Date) -> Date {
        let interval = TimeInterval(max(1, minutes) * 60)
        let latest = now.addingTimeInterval(interval)
        guard let lastUpdated else { return latest }
        return min(latest, max(now, lastUpdated.addingTimeInterval(interval)))
    }
}
