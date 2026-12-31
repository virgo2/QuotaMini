import Foundation

/// 자동 갱신·백오프·직전 값 유지 규칙. 화면 코드와 떼어 시험한다.
public enum RefreshPolicy {
    /// 고를 수 있는 갱신 간격(분).
    public static let intervalChoices = [1, 2, 5]
    /// 공통 기본값(하위 호환용). 서비스별 기본값은 `defaultMinutes(for:)`를 쓴다.
    public static let defaultMinutes = 2
    /// 잠자기에서 깨어난 뒤 네트워크가 붙을 때까지 기다리는 시간(초).
    public static let wakeDelay: TimeInterval = 5
    /// 오프라인에서 온라인으로 바뀐 뒤 DNS·라우팅이 안정될 때까지 기다리는 시간(초).
    public static let networkReconnectDelay: TimeInterval = 3
    /// 이전 판(v1.2.0 이하)의 단일 간격 UserDefaults 키.
    public static let defaultsKey = "refreshIntervalMinutes"
    /// 서비스별 간격을 저장하는 UserDefaults 키(`[String: Int]`).
    public static let serviceIntervalsDefaultsKey = "refreshIntervalMinutesByService"
    /// HTTP 429 연속 횟수별 백오프 대기 시간(초): 5분 → 10분 → 최대 15분.
    public static let rateLimitBackoffSteps: [TimeInterval] = [5 * 60, 10 * 60, 15 * 60]
    /// 일시 오류(429·네트워크 오류) 시 직전 정상 값을 메뉴바에 유지하는 최대 시간(초): 20분.
    public static let staleFallbackLimit: TimeInterval = 20 * 60
    /// 잠자기 복귀 때 이보다 최근(초)에 조회한 서비스는 다시 조회하지 않는다.
    /// (짧은 잠자기 뒤 곧바로 다시 불러 Claude가 429를 내는 것을 막는다. 약 1분 간격이면 200으로 돌아옴을 관찰.)
    public static let wakeMinimumAge: TimeInterval = 60

    /// 서비스별 기본 자동 갱신 간격(분): Codex 2분 · Claude 5분(429 완화) · Antigravity 2분.
    public static func defaultMinutes(for service: Service) -> Int {
        switch service {
        case .codex: 2
        case .claude: 5
        case .antigravity: 2
        }
    }

    public static var defaultIntervals: [Service: Int] {
        Dictionary(uniqueKeysWithValues: Service.allCases.map { ($0, defaultMinutes(for: $0)) })
    }

    /// 저장된 값이 고를 수 있는 간격이 아니면(없음·손상·옛 값) `fallback`을 돌려준다.
    public static func sanitizedMinutes(_ stored: Any?, fallback: Int = defaultMinutes) -> Int {
        guard let number = stored as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return fallback
        }
        let minutes = number.intValue
        return intervalChoices.contains(minutes) && Double(minutes) == number.doubleValue ? minutes : fallback
    }

    /// 서비스별 간격 저장값을 검증한다. 새 키가 없고 옛 단일 키(`legacyStored`)가 있으면 승계한다.
    /// (단, Claude는 옛 단일 값이 5분 미만이어도 429 완화를 위해 기본 5분으로 보정한다.)
    public static func sanitizedIntervals(stored: Any?, legacyStored: Any? = nil) -> [Service: Int] {
        if let dict = stored as? [String: Any] {
            return Dictionary(uniqueKeysWithValues: Service.allCases.map { service in
                let fallback = defaultMinutes(for: service)
                return (service, sanitizedMinutes(dict[service.rawValue], fallback: fallback))
            })
        }
        if let legacy = validMinutes(legacyStored) {
            return Dictionary(uniqueKeysWithValues: Service.allCases.map { service in
                let fallback = defaultMinutes(for: service)
                let migrated = service == .claude ? max(legacy, fallback) : legacy
                return (service, migrated)
            })
        }
        return defaultIntervals
    }

    /// 저장용 `[String: Int]`로 정규화한다.
    public static func encodedIntervals(_ intervals: [Service: Int]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: Service.allCases.map { service in
            let fallback = defaultMinutes(for: service)
            let value = intervals[service].flatMap { intervalChoices.contains($0) ? $0 : nil } ?? fallback
            return (service.rawValue, value)
        })
    }

    /// HTTP 429 연속 발생 횟수(1부터 시작)에 따른 백오프 대기 시간(초).
    public static func rateLimitBackoff(consecutiveCount: Int) -> TimeInterval {
        guard consecutiveCount > 0, !rateLimitBackoffSteps.isEmpty else { return 0 }
        let index = min(consecutiveCount - 1, rateLimitBackoffSteps.count - 1)
        return rateLimitBackoffSteps[index]
    }

    /// 일시 오류 시 직전 정상 값을 유지할 수 있는지 판단한다.
    /// 시계가 뒤로 갔거나, 20분이 지났거나, 그 사이 5시간 창 초기화 시각이 지났으면 유지하지 않는다.
    public static func canKeepStaleReading(fetchedAt: Date, resetsAt: Date? = nil, now: Date) -> Bool {
        let age = now.timeIntervalSince(fetchedAt)
        guard age >= 0, age <= staleFallbackLimit else { return false }
        if let resetsAt, resetsAt <= now { return false }
        return true
    }

    /// 직전 정상 값을 유지할 수 있는 마지막 시각: 마지막 정상 조회 + 20분. 그 전에 창이 초기화되면 초기화 시각.
    /// 이 시각이 되면 다음 조회를 기다리지 않고 `-`로 바꾼다.
    public static func staleExpiry(fetchedAt: Date, resetsAt: Date?) -> Date {
        let limit = fetchedAt.addingTimeInterval(staleFallbackLimit)
        guard let resetsAt else { return limit }
        return min(limit, resetsAt)
    }

    /// 다음 자동 갱신 시각: 마지막 갱신 + 간격. 이미 지났으면 지금.
    /// 갱신 기록이 없거나 시계가 뒤로 가서 마지막 갱신이 미래여도 "지금 + 간격"보다 늦지 않다.
    public static func nextRefresh(lastUpdated: Date?, minutes: Int, now: Date) -> Date {
        let interval = TimeInterval(max(1, minutes) * 60)
        let latest = now.addingTimeInterval(interval)
        guard let lastUpdated else { return latest }
        return min(latest, max(now, lastUpdated.addingTimeInterval(interval)))
    }

    /// 한 서비스의 다음 자동 갱신 시각: 일반 주기와 429 백오프 만료 시각 중 더 늦은 시각.
    public static func nextServiceRefresh(
        lastUpdated: Date?,
        minutes: Int,
        backoffUntil: Date?,
        now: Date
    ) -> Date {
        let scheduled = nextRefresh(lastUpdated: lastUpdated, minutes: minutes, now: now)
        guard let backoffUntil else { return scheduled }
        let maxBackoff = now.addingTimeInterval(rateLimitBackoffSteps.last ?? 15 * 60)
        return max(scheduled, min(backoffUntil, maxBackoff))
    }

    private static func validMinutes(_ stored: Any?) -> Int? {
        guard let number = stored as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let minutes = number.intValue
        return intervalChoices.contains(minutes) && Double(minutes) == number.doubleValue ? minutes : nil
    }
}
