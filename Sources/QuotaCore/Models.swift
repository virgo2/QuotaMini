import Foundation

public enum Service: String, CaseIterable, Sendable {
    case codex, claude, antigravity

    public var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .antigravity: "Antigravity"
        }
    }
}

/// 한 서비스의 5시간 창 조회 결과.
public enum QuotaStatus: Equatable, Sendable {
    /// 남은 비율(0...100)과 초기화 시각(모를 수 있음).
    case ok(remainingPercent: Int, resetsAt: Date?)
    /// 로그인 정보 없음·만료·401 → 메뉴바에 `?`
    case needsLogin(String)
    /// 네트워크·형식 오류 등 → 메뉴바에 `-`
    case failed(String)

    /// 메뉴바에 쓰는 짧은 표기.
    public var shortLabel: String {
        switch self {
        case let .ok(p, _): "\(p)%"
        case .needsLogin: "?"
        case .failed: "-"
        }
    }
}

public struct QuotaReading: Sendable {
    public let service: Service
    public let status: QuotaStatus
    public let fetchedAt: Date
    /// 서버가 요청 제한(HTTP 429)을 반환했는지 여부(번역 문자열에 의존하지 않고 백오프 판단에 쓴다).
    public let isRateLimited: Bool

    public init(
        service: Service,
        status: QuotaStatus,
        fetchedAt: Date = Date(),
        isRateLimited: Bool = false
    ) {
        self.service = service
        self.status = status
        self.fetchedAt = fetchedAt
        self.isRateLimited = isRateLimited
    }
}

/// 사용한 비율(%)을 남은 비율(0...100 정수)로 바꾼다.
func remainingPercent(fromUsed used: Double) -> Int {
    let remaining = 100.0 - used
    return Int(min(100, max(0, remaining)).rounded())
}

/// 비밀값을 오류 문구에 섞지 않도록 응답 본문은 빼고 HTTP 코드만 남긴다.
func httpFailure(_ code: Int) -> String { "HTTP \(code)" }

/// JSONSerialization 결과에서 불리언(true/false)을 제외한 유한 숫자만 꺼낸다.
func jsonDouble(_ value: Any?) -> Double? {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    let d = n.doubleValue
    return d.isFinite ? d : nil
}

/// 쿠키·디스크 캐시를 저장하지 않는 조회 전용 세션.
let ephemeralURLSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.urlCache = nil
    return URLSession(configuration: config)
}()

enum ISO8601 {
    static func parse(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}
