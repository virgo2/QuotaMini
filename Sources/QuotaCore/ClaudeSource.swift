import Foundation

/// Claude: Claude Code가 키체인에 저장한 OAuth 토큰으로 사용량 조회 주소를 부른다.
/// 토큰 갱신(refresh)은 하지 않는다. 갱신 토큰을 앱이 쓰면 CLI 로그인이 풀릴 수 있어서다.
public enum ClaudeSource {
    static let keychainService = "Claude Code-credentials"
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    struct Credential: Equatable {
        let accessToken: String
        let expiresAt: Date?
    }

    enum CredentialLoad: Equatable {
        case found(Credential)
        case missing
        case error(String)
    }

    /// 키체인 항목(JSON)에서 토큰을 꺼낸다. MCP 토큰만 있는 경우 등은 nil.
    static func parseCredential(_ data: Data) -> Credential? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty
        else { return nil }
        let expires = jsonDouble(oauth["expiresAt"]).map { Date(timeIntervalSince1970: $0 / 1000) }
        return Credential(accessToken: token, expiresAt: expires)
    }

    /// 응답의 five_hour.utilization(사용 %)과 resets_at을 읽는다.
    static func parseUsage(_ data: Data) -> QuotaStatus {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let window = root["five_hour"] as? [String: Any],
              let used = jsonDouble(window["utilization"])
        else { return .failed(CoreL10n.string("error.unexpected_response")) }
        let reset = (window["resets_at"] as? String).flatMap(ISO8601.parse)
        return .ok(remainingPercent: remainingPercent(fromUsed: used), resetsAt: reset)
    }

    /// 키체인 실행 결과와 대체 파일 내용을 바탕으로 로그인 정보 유무와 일시 오류를 구분한다.
    static func resolveCredential(
        keychainResult: Swift.Result<Shell.Result, Error>,
        fileData: Data?
    ) -> CredentialLoad {
        let fallback = fileData.flatMap(parseCredential)
        switch keychainResult {
        case let .success(r):
            if r.exitCode == 0, let c = parseCredential(r.stdout) { return .found(c) }
            if let fallback { return .found(fallback) }
            if r.exitCode == 0 || r.exitCode == 44 { return .missing }
            return .error(CoreL10n.format("claude.keychain_failed", Int(r.exitCode)))
        case let .failure(error):
            if let fallback { return .found(fallback) }
            if case Shell.Failure.timedOut = error { return .error(CoreL10n.string("claude.keychain_timeout")) }
            return .error(CoreL10n.string("claude.keychain_launch_failed"))
        }
    }

    static func loadCredential() async -> CredentialLoad {
        // `security` 명령은 Claude Code가 항목을 만들 때 쓰는 도구라 허용 창 없이 읽힌다(이 Mac에서 확인).
        let keychainResult: Swift.Result<Shell.Result, Error>
        do {
            let r = try await Shell.run(
                "/usr/bin/security",
                ["find-generic-password", "-s", keychainService, "-w"],
                timeout: 10
            )
            keychainResult = .success(r)
        } catch {
            keychainResult = .failure(error)
        }
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/.credentials.json")
        let fileData = try? Data(contentsOf: file)
        return resolveCredential(keychainResult: keychainResult, fileData: fileData)
    }

    public static func fetch(session: URLSession? = nil, now: Date = Date()) async -> QuotaReading {
        func reading(_ s: QuotaStatus, rateLimited: Bool = false) -> QuotaReading {
            QuotaReading(service: .claude, status: s, isRateLimited: rateLimited)
        }
        let cred: Credential
        switch await loadCredential() {
        case let .found(c): cred = c
        case .missing: return reading(.needsLogin(CoreL10n.string("claude.no_login")))
        case let .error(why): return reading(.failed(why))
        }
        if let exp = cred.expiresAt, exp <= now { return reading(.needsLogin(CoreL10n.string("error.token_expired"))) }

        let activeSession = session ?? ephemeralURLSession
        var req = URLRequest(url: usageURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("QuotaMini/0.1", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await activeSession.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200: return reading(parseUsage(data))
            case 401: return reading(.needsLogin(CoreL10n.format("error.auth_rejected", 401)))
            case 429: return reading(.failed(CoreL10n.string("error.rate_limited")), rateLimited: true)
            default: return reading(.failed(httpFailure(code)))
            }
        } catch {
            return reading(.failed(CoreL10n.string("error.network")))
        }
    }
}
