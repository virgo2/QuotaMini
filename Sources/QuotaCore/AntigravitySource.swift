import Foundation

/// Antigravity: 공식 명령 `agy usage --json`(agy v1.5.22+)의 결과에서
/// "Gemini Models" 묶음의 5시간 창 남은 비율을 쓴다.
public enum AntigravitySource {
    static let preferredGroup = "Gemini"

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

    public static func fetch() async -> QuotaReading {
        func reading(_ s: QuotaStatus) -> QuotaReading { QuotaReading(service: .antigravity, status: s) }
        guard let agy = Shell.locate("agy") else { return reading(.failed(CoreL10n.string("agy.not_installed"))) }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-agy-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        } catch {
            return reading(.failed(CoreL10n.string("agy.temp_dir_failed")))
        }
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            let r = try await Shell.run(
                agy, ["usage", "--json"],
                // 자동 업데이트를 막고, 로그아웃 상태에서 브라우저가 멋대로 열리지 않게 한다.
                environment: ["AGY_CLI_DISABLE_AUTO_UPDATE": "true", "BROWSER": "/usr/bin/false"],
                currentDirectory: tmp, timeout: 90, maxStderr: 4096)
            return reading(interpret(exitCode: r.exitCode, stdout: r.stdout, stderr: r.stderr))
        } catch Shell.Failure.timedOut {
            return reading(.failed(CoreL10n.string("agy.timeout")))
        } catch {
            return reading(.failed(CoreL10n.string("agy.launch_failed")))
        }
    }
}
