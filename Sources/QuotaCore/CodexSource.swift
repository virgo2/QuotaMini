import Foundation

/// Codex: `~/.codex/auth.json`의 ChatGPT 토큰으로 사용량 조회 주소를 부른다. 파일은 읽기만 한다.
public enum CodexSource {
    static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    static let fiveHours = 5 * 60 * 60

    struct Credential: Equatable {
        let accessToken: String
        let accountId: String?
        let expiresAt: Date?
    }

    static func authFileURL() -> URL {
        if let home = ProcessInfo.processInfo.environment["CODEX_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home).appendingPathComponent("auth.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
    }

    static func parseCredential(_ data: Data) -> Credential? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String, !token.isEmpty
        else { return nil }
        return Credential(accessToken: token,
                          accountId: tokens["account_id"] as? String,
                          expiresAt: jwtExpiry(token))
    }

    /// JWT 가운데 조각의 `exp`(초)를 읽는다. 서명 검증은 하지 않는다(표시용).
    static func jwtExpiry(_ jwt: String) -> Date? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = jsonDouble(obj["exp"])
        else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// rate_limit의 primary/secondary 창 중 길이가 5시간(18000초)인 창을 고른다.
    /// limit_window_seconds 키가 아예 없을 때만 primary_window를 대신 쓴다.
    static func parseUsage(_ data: Data) -> QuotaStatus {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rate = root["rate_limit"] as? [String: Any]
        else { return .failed(CoreL10n.string("error.unexpected_response")) }
        let primary = rate["primary_window"] as? [String: Any]
        let secondary = rate["secondary_window"] as? [String: Any]
        let windows = [primary, secondary].compactMap { $0 }

        let selected: [String: Any]?
        if let fiveHour = windows.first(where: { jsonDouble($0["limit_window_seconds"]) == Double(fiveHours) }) {
            selected = fiveHour
        } else if let primary, primary["limit_window_seconds"] == nil {
            selected = primary
        } else {
            selected = nil
        }

        guard let window = selected else { return .failed(CoreL10n.string("error.no_five_hour_window")) }
        guard let used = jsonDouble(window["used_percent"]) else { return .failed(CoreL10n.string("error.missing_five_hour_usage")) }
        let reset = jsonDouble(window["reset_at"]).map { Date(timeIntervalSince1970: $0) }
        return .ok(remainingPercent: remainingPercent(fromUsed: used), resetsAt: reset)
    }

    public static func fetch(session: URLSession? = nil, now: Date = Date()) async -> QuotaReading {
        func reading(_ s: QuotaStatus, rateLimited: Bool = false) -> QuotaReading {
            QuotaReading(service: .codex, status: s, isRateLimited: rateLimited)
        }
        guard let data = try? Data(contentsOf: authFileURL()), let cred = parseCredential(data)
        else { return reading(.needsLogin(CoreL10n.string("codex.no_login"))) }
        if let exp = cred.expiresAt, exp <= now { return reading(.needsLogin(CoreL10n.string("error.token_expired"))) }

        let activeSession = session ?? ephemeralURLSession
        var req = URLRequest(url: usageURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("QuotaMini/0.1", forHTTPHeaderField: "User-Agent")
        if let id = cred.accountId, !id.isEmpty { req.setValue(id, forHTTPHeaderField: "ChatGPT-Account-Id") }
        do {
            let (body, resp) = try await activeSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200: return reading(parseUsage(body))
            case 401, 403: return reading(.needsLogin(CoreL10n.format("error.auth_rejected", code)))
            case 429: return reading(.failed(CoreL10n.string("error.rate_limited")), rateLimited: true)
            default: return reading(.failed(httpFailure(code)))
            }
        } catch {
            return reading(.failed(CoreL10n.string("error.network")))
        }
    }
}
