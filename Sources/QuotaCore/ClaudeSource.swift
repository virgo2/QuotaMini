import Foundation

/// Claude: Claude Code가 키체인에 저장한 OAuth 토큰으로 사용량 조회 주소를 부른다.
/// 앱이 키체인을 직접 수정하거나 리프레시 토큰을 쓰지 않는다(CLI 로그인이 풀릴 수 있어서다).
/// 단기 액세스 토큰만 만료되고 리프레시 토큰이 유효할 때는 `claude plugin list`(실패 시 `claude auth status --json`)를
/// 1회 실행해 CLI 자체가 키체인을 갱신하도록 위임한 뒤 다시 읽는다.
public enum ClaudeSource {
    static let keychainService = "Claude Code-credentials"
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// 갱신을 맡기기 전 연결 확인용 주소(토큰 없이 HEAD만 보낸다).
    static let reachabilityURL = URL(string: "https://api.anthropic.com/")!
    /// 이보다 낮은 판의 `claude auth status`는 느린 토큰 갱신을 저장하기 전에 끝나 로그인이 풀릴 수 있다
    /// (anthropics/claude-code#105645, 2.1.317에서 수정).
    static let minimumCLIVersion = [2, 1, 317]
    /// 같은 만료 토큰으로 CLI 갱신을 이만큼 마쳤는데도 그대로면 다시 로그인을 안내한다.
    static let maxUnrefreshedAttempts = 3

    struct Credential: Equatable, Sendable {
        let accessToken: String
        let expiresAt: Date?
        let hasRefreshToken: Bool
        let refreshTokenExpiresAt: Date?

        init(
            accessToken: String,
            expiresAt: Date?,
            hasRefreshToken: Bool = false,
            refreshTokenExpiresAt: Date? = nil
        ) {
            self.accessToken = accessToken
            self.expiresAt = expiresAt
            self.hasRefreshToken = hasRefreshToken
            self.refreshTokenExpiresAt = refreshTokenExpiresAt
        }

        func isExpired(at now: Date) -> Bool {
            guard let expiresAt else { return false }
            return expiresAt <= now
        }

        /// 리프레시 토큰이 존재하고, 만료 시각이 기록돼 있다면 아직 만료되지 않았을 때 참.
        func canRefreshViaCLI(at now: Date) -> Bool {
            guard hasRefreshToken else { return false }
            if let refreshTokenExpiresAt, refreshTokenExpiresAt <= now {
                return false
            }
            return true
        }
    }

    enum CredentialLoad: Equatable, Sendable {
        case found(Credential)
        case missing
        case error(String)
    }

    enum CLIRefreshResult: Equatable, Sendable {
        /// CLI가 끝까지 실행됨. 갱신에 실패해도 종료 코드가 0이라 성공 여부는 키체인을 다시 읽어 판단한다.
        case completed
        case notInstalled
        /// 갱신을 맡기기에 안전하지 않은 옛 판이라 실행하지 않음.
        case outdated
        /// 서버에 연결되지 않아 실행하지 않음.
        case offline
        case timedOut
        case failed
    }

    /// Claude CLI 호출을 직렬화하고, 같은 만료 토큰에 대한 쿨다운으로 반복·경합 호출을 막는다.
    actor CLIRefreshGate {
        static let defaultCooldown: TimeInterval = 60

        struct Decision: Equatable, Sendable {
            let executed: Bool
            let outcome: CLIRefreshResult
            /// 같은 만료 토큰에 대해 CLI가 끝까지 실행된 누적 횟수.
            let completedAttempts: Int
        }

        private let cooldown: TimeInterval
        private var inFlight: Task<CLIRefreshResult, Never>?
        private var lastAttemptAt: Date?
        private var lastAttemptedExpiry: Date?
        private var lastOutcome: CLIRefreshResult = .completed
        private var completedAttempts = 0

        init(cooldown: TimeInterval = CLIRefreshGate.defaultCooldown) {
            self.cooldown = cooldown
        }

        /// 쿨다운 중이면 `executed == false`와 직전 결과를, 실행했거나 진행 중인 호출에 합류했으면 `executed == true`와 결과를 반환한다.
        /// 연결이 없어 실행하지 않은 경우(`.offline`)는 시도로 치지 않아, 연결되면 곧바로 다시 시도한다.
        func runIfAllowed(
            expiredAt: Date?,
            now: Date,
            operation: @escaping @Sendable () async -> CLIRefreshResult
        ) async -> Decision {
            if let task = inFlight {
                let outcome = await task.value
                return Decision(executed: true, outcome: outcome, completedAttempts: completedAttempts)
            }
            if let last = lastAttemptAt, lastAttemptedExpiry == expiredAt {
                let elapsed = now.timeIntervalSince(last)
                if elapsed >= 0, elapsed < cooldown {
                    return Decision(executed: false, outcome: lastOutcome, completedAttempts: completedAttempts)
                }
            }
            // 결과 기록까지 작업 안에서 끝내, 합류한 호출이 먼저 재개돼도 같은 횟수를 본다.
            let task = Task {
                let result = await operation()
                record(result, expiredAt: expiredAt, now: now)
                return result
            }
            inFlight = task
            let result = await task.value
            return Decision(executed: true, outcome: result, completedAttempts: completedAttempts)
        }

        private func record(_ result: CLIRefreshResult, expiredAt: Date?, now: Date) {
            inFlight = nil
            guard result != .offline else { return }
            if lastAttemptedExpiry != expiredAt { completedAttempts = 0 }
            if result == .completed { completedAttempts += 1 }
            lastAttemptAt = now
            lastAttemptedExpiry = expiredAt
            lastOutcome = result
        }
    }

    private static let sharedRefreshGate = CLIRefreshGate()

    /// 키체인 항목(JSON)에서 토큰을 꺼낸다. MCP 토큰만 있는 경우 등은 nil.
    /// 리프레시 토큰 원문은 보관하지 않고 존재 여부와 만료 시각만 읽는다.
    static func parseCredential(_ data: Data) -> Credential? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty
        else { return nil }
        let expires = jsonDouble(oauth["expiresAt"]).map { Date(timeIntervalSince1970: $0 / 1000) }
        let refreshToken = oauth["refreshToken"] as? String
        let hasRefreshToken = refreshToken.map { !$0.isEmpty } ?? false
        let refreshExpires = jsonDouble(oauth["refreshTokenExpiresAt"]).map { Date(timeIntervalSince1970: $0 / 1000) }
        return Credential(
            accessToken: token,
            expiresAt: expires,
            hasRefreshToken: hasRefreshToken,
            refreshTokenExpiresAt: refreshExpires
        )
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

    /// `claude --version` 출력("2.1.355 (Claude Code)")의 앞 세 숫자. 형식이 다르면 nil.
    static func parseCLIVersion(_ output: Data) -> [Int]? {
        guard let first = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isWhitespace).first else {
            return nil
        }
        let core = first.prefix { $0 != "-" && $0 != "+" }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap(\.self)
    }

    static func runCLIRefresh() async -> CLIRefreshResult {
        await runCLIRefresh(executable: Shell.locate("claude"), isReachable: { await isServerReachable(reachabilityURL) })
    }

    static func runCLIRefresh(
        executable: String?,
        temporaryRoot: URL = FileManager.default.temporaryDirectory,
        commandTimeout: TimeInterval = 20,
        isReachable: @Sendable () async -> Bool
    ) async -> CLIRefreshResult {
        guard let claude = executable else { return .notInstalled }
        guard await isReachable() else { return .offline }
        let tmp = temporaryRoot
            .appendingPathComponent("QuotaMini-claude-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        } catch {
            return .failed
        }
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            // Claude Code 2.1.358부터 `claude auth status --json`은 네트워크 호출 없이 로컬 상태만 반환해
            // 만료된 단기 액세스 토큰을 갱신하지 않는다. `claude plugin list`는 2.1.355·2.1.358 모두에서
            // CLI 자체 OAuth 갱신을 실행해 키체인에 저장하며, MCP 서버를 띄우지 않고 가볍다.
            // `plugin list`가 0이 아닌 종료 코드로 끝나면 `claude auth status --json`으로 한 번 폴백한다
            // (시간 초과·실행 오류·0 종료 후 미갱신에는 추가 명령을 실행하지 않는다).
            // 출력(이메일·조직명·플러그인 목록 등)은 보관하지 않고 파이프만 비워 버린다(maxOutput: 0, maxStderr: 0).
            // 2.1.355·2.1.358 모두 토큰 서버가 느리면 약 8.5초 뒤 저장하지 않고 스스로 끝난다(가짜 서버로 확인).
            // 20초 제한은 그보다 길게 두어 앱이 먼저 끊지 않게 할 뿐, CLI가 스스로 끝나는 것은 막지 못한다.
            let environment = ["BROWSER": "/usr/bin/false"]
            let unsetEnv: Set<String> = ["CLAUDE_CONFIG_DIR"]
            let version = try await Shell.run(
                claude, ["--version"],
                environment: environment, unsetEnvironment: unsetEnv,
                currentDirectory: tmp, timeout: 10, maxOutput: 256
            )
            // 2.1.317 이상임이 확인될 때만 갱신 명령을 실행한다. 종료 코드가 0이 아니거나 버전을 판독할 수 없으면
            // 갱신을 실행하지 않고 일시 실패(.failed)로 돌려 실제 로그인 만료(?)와 구분한다.
            guard version.exitCode == 0, let found = parseCLIVersion(version.stdout) else { return .failed }
            if found.lexicographicallyPrecedes(minimumCLIVersion) {
                return .outdated
            }
            let pluginList = try await Shell.run(
                claude, ["plugin", "list"],
                environment: environment,
                unsetEnvironment: unsetEnv,
                currentDirectory: tmp,
                timeout: commandTimeout,
                maxOutput: 0,
                maxStderr: 0
            )
            if pluginList.exitCode != 0 {
                _ = try await Shell.run(
                    claude, ["auth", "status", "--json"],
                    environment: environment,
                    unsetEnvironment: unsetEnv,
                    currentDirectory: tmp,
                    timeout: commandTimeout,
                    maxOutput: 0,
                    maxStderr: 0
                )
            }
            return .completed
        } catch Shell.Failure.notFound {
            return .notInstalled
        } catch Shell.Failure.timedOut {
            return .timedOut
        } catch {
            return .failed
        }
    }

    public static func fetch(session: URLSession? = nil, now: Date = Date()) async -> QuotaReading {
        let activeSession = session ?? ephemeralURLSession
        return await fetch(
            now: now,
            loadCredential: loadCredential,
            refreshCLI: runCLIRefresh,
            refreshGate: sharedRefreshGate,
            request: { req in try await activeSession.data(for: req) }
        )
    }

    static func fetch(
        now: Date = Date(),
        loadCredential: @escaping @Sendable () async -> CredentialLoad,
        refreshCLI: @escaping @Sendable () async -> CLIRefreshResult,
        refreshGate: CLIRefreshGate = CLIRefreshGate(),
        request: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
    ) async -> QuotaReading {
        func reading(_ s: QuotaStatus, rateLimited: Bool = false) -> QuotaReading {
            QuotaReading(service: .claude, status: s, isRateLimited: rateLimited)
        }
        /// CLI를 실행했는데도 만료 그대로일 때: 처음 몇 번은 일시 오류(`-`), 되풀이되면 다시 로그인(`?`).
        func unrefreshed(_ attempts: Int) -> QuotaReading {
            attempts >= maxUnrefreshedAttempts
                ? reading(.needsLogin(CoreL10n.string("error.token_expired")))
                : reading(.failed(CoreL10n.string("claude.refresh_pending")))
        }
        var cred: Credential
        switch await loadCredential() {
        case let .found(c): cred = c
        case .missing: return reading(.needsLogin(CoreL10n.string("claude.no_login")))
        case let .error(why): return reading(.failed(why))
        }

        if cred.isExpired(at: now) {
            guard cred.canRefreshViaCLI(at: now) else {
                return reading(.needsLogin(CoreL10n.string("error.token_expired")))
            }
            let decision = await refreshGate.runIfAllowed(
                expiredAt: cred.expiresAt, now: now, operation: refreshCLI
            )
            switch decision.outcome {
            case .notInstalled:
                return reading(.needsLogin(CoreL10n.string("error.token_expired")))
            case .outdated:
                return reading(.needsLogin(CoreL10n.string("claude.cli_outdated")))
            case .offline:
                return reading(.failed(CoreL10n.string("error.network")))
            case .timedOut:
                return reading(.failed(CoreL10n.string("claude.refresh_timeout")))
            case .failed:
                return reading(.failed(CoreL10n.string("claude.refresh_failed")))
            case .completed:
                guard decision.executed else { return unrefreshed(decision.completedAttempts) }
                switch await loadCredential() {
                case let .found(refreshed):
                    if refreshed.isExpired(at: now) { return unrefreshed(decision.completedAttempts) }
                    cred = refreshed
                case .missing:
                    return reading(.needsLogin(CoreL10n.string("claude.no_login")))
                case let .error(why):
                    return reading(.failed(why))
                }
            }
        }

        var req = URLRequest(url: usageURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("QuotaMini/0.1", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await request(req)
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
