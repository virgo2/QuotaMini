import Foundation

/// Antigravity: 공식 명령 `agy usage --json`(agy v1.5.22+)의 결과에서
/// "Gemini Models" 묶음의 5시간 창 남은 비율을 쓴다.
public enum AntigravitySource {
    static let preferredGroup = "Gemini"
    /// 재승인 판정을 믿기 전 연결 확인용 주소(토큰 없이 HEAD만 보낸다). agy가 토큰을 갱신할 때 쓰는 서버다.
    static let reachabilityURL = URL(string: "https://oauth2.googleapis.com/")!

    /// 실패 상태 문구. 응답 내용을 오류 문구에 넣지 않도록, 상태 값은 `RESOURCE_EXHAUSTED` 같은
    /// 짧은 상태 코드(영문 대문자·숫자·밑줄, 40자 이하)일 때만 보여 준다(HTTP 코드와 같은 취급).
    static func statusFailure(_ status: String) -> QuotaStatus {
        let isCode = (1...40).contains(status.count)
            && status.first.map { $0.isASCII && $0.isUppercase } == true
            && status.allSatisfy { ($0.isASCII && ($0.isUppercase || $0.isNumber)) || $0 == "_" }
        return .failed(isCode ? CoreL10n.format("agy.status", status) : CoreL10n.string("agy.status_unknown"))
    }

    static func parseUsage(_ data: Data) -> QuotaStatus {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .failed(CoreL10n.string("agy.not_json")) }
        if let status = root["status"] as? String, status != "SUCCESS" {
            return looksLikeAuthProblem(root)
                ? .needsLogin(CoreL10n.string("agy.login_required"))
                : statusFailure(status)
        }
        let groups = ((root["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]]
            ?? root["groups"] as? [[String: Any]]
        guard let groups, !groups.isEmpty else {
            return looksLikeAuthProblem(root)
                ? .needsLogin(CoreL10n.string("agy.login_required"))
                : .failed(CoreL10n.string("agy.no_usage_groups"))
        }

        func fiveHourBucket(_ g: [String: Any]) -> [String: Any]? {
            (g["buckets"] as? [[String: Any]])?.first { ($0["window"] as? String) == "5h" }
        }
        let geminiGroups = groups.filter {
            ($0["name"] as? String)?.range(of: preferredGroup, options: .caseInsensitive) != nil
        }
        guard let bucket = geminiGroups.lazy.compactMap(fiveHourBucket).first else {
            return .failed(CoreL10n.string("error.no_five_hour_window"))
        }

        let fraction = jsonDouble(bucket["remaining_fraction"]) ?? jsonDouble(bucket["remainingFraction"])
        guard let fraction else { return .failed(CoreL10n.string("agy.no_remaining_fraction")) }
        let resetText = (bucket["reset_time"] ?? bucket["resetTime"]) as? String
        let reset = resetText.flatMap { $0.isEmpty ? nil : ISO8601.parse($0) }
        let clamped = min(1.0, max(0.0, fraction))
        let percent = Int((clamped * 100 + 1e-9).rounded(.down))  // 내림 + 부동소수점 오차 보정
        return .ok(remainingPercent: percent, resetsAt: reset)
    }

    static func looksLikeAuthProblem(_ root: [String: Any]) -> Bool {
        mentionsLogin(((root["response"] as? String) ?? "") + ((root["error"] as? String) ?? ""))
    }

    static func mentionsLogin(_ text: String) -> Bool {
        let lowered = text.lowercased()
        let phrases = [
            "sign in", "signed out",
            "log in", "not logged in", "logged out",
            "login required", "please login", "must login", "need to login",
            "unauthenticated", "not authenticated", "please authenticate", "must authenticate",
        ]
        return phrases.contains { lowered.contains($0) }
    }

    /// agy 실행 결과 전체를 판정한다. 로그아웃 상태의 agy(1.6.1에서 확인)는 stdout을 비우고
    /// stderr에 "Please sign in …"을 쓴 뒤 종료 코드 1로 끝난다. stderr는 판정에만 쓰고 문구에 넣지 않는다.
    static func interpret(exitCode: Int32, stdout: Data, stderr: Data) -> QuotaStatus {
        var parsed: QuotaStatus?
        if !stdout.isEmpty {
            let status = parseUsage(stdout)
            if case .failed = status {
                parsed = status
            } else {
                return status
            }
        }
        if exitCode != 0, mentionsLogin(String(decoding: stderr, as: UTF8.self)) {
            return .needsLogin(CoreL10n.string("agy.login_required"))
        }
        return parsed ?? .failed(CoreL10n.format("agy.no_output", Int(exitCode)))
    }

    /// agy는 토큰이 만료된 채 인터넷이 끊겨 있어도(부팅·잠자기 해제 직후) 로그아웃과 똑같이 로그인을 요구한다.
    /// 그래서 로그인 요구는 연결을 확인하고 한 번 더 조회해도 같을 때만 믿는다.
    /// 연결 확인만으로는 부족하다: 첫 조회가 실패한 직후에 연결되면 로그인이 멀쩡한데도 `?`가 뜬다.
    static func confirmingLogin(
        runUsage: () async -> QuotaStatus,
        isReachable: () async -> Bool
    ) async -> QuotaStatus {
        let first = await runUsage()
        guard case .needsLogin = first else { return first }
        guard await isReachable() else { return .failed(CoreL10n.string("error.network")) }
        return await runUsage()
    }

    public static func fetch() async -> QuotaReading {
        let status: QuotaStatus
        if let agy = Shell.locate("agy") {
            status = await confirmingLogin(
                runUsage: { await runUsage(executable: agy) },
                isReachable: { await isServerReachable(reachabilityURL) }
            )
        } else {
            status = .failed(CoreL10n.string("agy.not_installed"))
        }
        return QuotaReading(service: .antigravity, status: status)
    }

    /// IDE·에이전트 셸에서 물려받아 agy가 키체인 대신 빈 파일 저장소를 보게 만드는 환경 변수 목록.
    static let unwantedEnvironmentVariables: Set<String> = [
        "AGY_CLI_FORCE_FILE_TOKEN_STORAGE",
        "AGY_ACP_FORCE_FILE_STORAGE",
    ]

    /// `agy usage --json`을 한 번 실행해 판정한다.
    static func runUsage(executable agy: String) async -> QuotaStatus {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-agy-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        } catch {
            return .failed(CoreL10n.string("agy.temp_dir_failed"))
        }
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            let r = try await Shell.run(
                agy, ["usage", "--json"],
                // 자동 업데이트를 막고, 로그아웃 상태에서 브라우저가 멋대로 열리지 않게 한다.
                // 또한 에이전트/IDE 셸에서 물려받은 파일 토큰 저장 강제 변수를 지워 키체인 로그인을 항상 정상 인식한다.
                environment: ["AGY_CLI_DISABLE_AUTO_UPDATE": "true", "BROWSER": "/usr/bin/false"],
                unsetEnvironment: unwantedEnvironmentVariables,
                currentDirectory: tmp, timeout: 90, maxStderr: 4096)
            return interpret(exitCode: r.exitCode, stdout: r.stdout, stderr: r.stderr)
        } catch Shell.Failure.timedOut {
            return .failed(CoreL10n.string("agy.timeout"))
        } catch {
            return .failed(CoreL10n.string("agy.launch_failed"))
        }
    }
}
