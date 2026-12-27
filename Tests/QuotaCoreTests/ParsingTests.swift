import Foundation
import Testing
@testable import QuotaCore

// 모든 입력은 합성 데이터다(실제 토큰·계정 정보 없음).

@Suite struct ClaudeParsingTests {
    @Test func usageFiveHour() {
        let json = #"{"five_hour":{"utilization":37.0,"resets_at":"2026-12-19T11:00:00.123456+00:00"},"seven_day":{"utilization":10}}"#
        guard case let .ok(p, reset) = ClaudeSource.parseUsage(Data(json.utf8)) else { Issue.record("not ok"); return }
        #expect(p == 63)
        #expect(reset != nil)
    }

    @Test func usageMissingWindowFails() {
        let json = #"{"seven_day":{"utilization":10}}"#
        #expect(ClaudeSource.parseUsage(Data(json.utf8)) == .failed(CoreL10n.string("error.unexpected_response")))
    }

    @Test func overLimitClampsToZero() {
        let json = #"{"five_hour":{"utilization":104.2,"resets_at":null}}"#
        #expect(ClaudeSource.parseUsage(Data(json.utf8)) == .ok(remainingPercent: 0, resetsAt: nil))
    }

    @Test func credentialFromKeychainJSON() {
        let json = #"{"claudeAiOauth":{"accessToken":"tok","refreshToken":"r","expiresAt":1800000000000,"refreshTokenExpiresAt":1900000000000}}"#
        let c = ClaudeSource.parseCredential(Data(json.utf8))
        #expect(c?.accessToken == "tok")
        #expect(c?.expiresAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(c?.hasRefreshToken == true)
        #expect(c?.refreshTokenExpiresAt == Date(timeIntervalSince1970: 1_900_000_000))
    }

    @Test func refreshTokenParsingEdgeCases() {
        let emptyRefresh = #"{"claudeAiOauth":{"accessToken":"tok","refreshToken":"","refreshTokenExpiresAt":false}}"#
        let c1 = ClaudeSource.parseCredential(Data(emptyRefresh.utf8))
        #expect(c1?.hasRefreshToken == false)
        #expect(c1?.refreshTokenExpiresAt == nil)

        let legacyRefresh = #"{"claudeAiOauth":{"accessToken":"tok","refreshToken":"r"}}"#
        let c2 = ClaudeSource.parseCredential(Data(legacyRefresh.utf8))
        #expect(c2?.hasRefreshToken == true)
        #expect(c2?.refreshTokenExpiresAt == nil)
        #expect(c2?.canRefreshViaCLI(at: Date(timeIntervalSince1970: 1_800_000_000)) == true)
    }

    @Test func mcpOnlyKeychainIsNoCredential() {
        let json = #"{"mcpOAuth":{"x":{"accessToken":"t"}}}"#
        #expect(ClaudeSource.parseCredential(Data(json.utf8)) == nil)
    }

    @Test func booleanUtilizationFails() {
        let json = #"{"five_hour":{"utilization":false}}"#
        #expect(ClaudeSource.parseUsage(Data(json.utf8)) == .failed(CoreL10n.string("error.unexpected_response")))
    }

    @Test func booleanExpiresAtIsIgnored() {
        let json = #"{"claudeAiOauth":{"accessToken":"tok","expiresAt":false}}"#
        let c = ClaudeSource.parseCredential(Data(json.utf8))
        #expect(c?.accessToken == "tok")
        #expect(c?.expiresAt == nil)
    }

    @Test func resolveCredentialDistinguishesMissingFromTransientErrors() {
        let validFile = Data(#"{"claudeAiOauth":{"accessToken":"file-tok"}}"#.utf8)
        let mcpOnly = Data(#"{"mcpOAuth":{"x":{"accessToken":"t"}}}"#.utf8)

        #expect(
            ClaudeSource.resolveCredential(
                keychainResult: .success(Shell.Result(exitCode: 44, stdout: Data())),
                fileData: nil
            ) == .missing
        )
        #expect(
            ClaudeSource.resolveCredential(
                keychainResult: .success(Shell.Result(exitCode: 36, stdout: Data())),
                fileData: nil
            ) == .error(CoreL10n.format("claude.keychain_failed", 36))
        )
        #expect(
            ClaudeSource.resolveCredential(
                keychainResult: .failure(Shell.Failure.timedOut),
                fileData: nil
            ) == .error(CoreL10n.string("claude.keychain_timeout"))
        )
        #expect(
            ClaudeSource.resolveCredential(
                keychainResult: .failure(Shell.Failure.launchFailed),
                fileData: nil
            ) == .error(CoreL10n.string("claude.keychain_launch_failed"))
        )
        #expect(
            ClaudeSource.resolveCredential(
                keychainResult: .success(Shell.Result(exitCode: 44, stdout: Data())),
                fileData: validFile
            ) == .found(ClaudeSource.Credential(accessToken: "file-tok", expiresAt: nil))
        )
        #expect(
            ClaudeSource.resolveCredential(
                keychainResult: .success(Shell.Result(exitCode: 0, stdout: mcpOnly)),
                fileData: nil
            ) == .missing
        )
    }
}

@Suite struct CodexParsingTests {
    @Test func picksFiveHourWindow() {
        let json = #"""
        {"rate_limit":{
          "primary_window":{"used_percent":98,"reset_at":1800000000,"limit_window_seconds":18000},
          "secondary_window":{"used_percent":40,"reset_at":1800500000,"limit_window_seconds":604800}}}
        """#
        #expect(CodexSource.parseUsage(Data(json.utf8))
            == .ok(remainingPercent: 2, resetsAt: Date(timeIntervalSince1970: 1_800_000_000)))
    }

    @Test func fiveHourWindowInSecondarySlot() {
        let json = #"""
        {"rate_limit":{
          "primary_window":{"used_percent":40,"reset_at":1,"limit_window_seconds":604800},
          "secondary_window":{"used_percent":10,"reset_at":2,"limit_window_seconds":18000}}}
        """#
        #expect(CodexSource.parseUsage(Data(json.utf8)) == .ok(remainingPercent: 90, resetsAt: Date(timeIntervalSince1970: 2)))
    }

    @Test func noRateLimitFails() {
        #expect(CodexSource.parseUsage(Data(#"{"plan_type":"plus"}"#.utf8)) == .failed(CoreL10n.string("error.unexpected_response")))
    }

    @Test func credentialAndJWTExpiry() {
        // payload {"exp":1800000000}
        let payload = Data(#"{"exp":1800000000}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        let json = #"{"tokens":{"access_token":"h.\#(payload).s","account_id":"acc"}}"#
        let c = CodexSource.parseCredential(Data(json.utf8))
        #expect(c?.accountId == "acc")
        #expect(c?.expiresAt == Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func weeklyOnlyWindowFails() {
        let json = #"{"rate_limit":{"primary_window":{"used_percent":40,"reset_at":1,"limit_window_seconds":604800}}}"#
        #expect(CodexSource.parseUsage(Data(json.utf8)) == .failed(CoreL10n.string("error.no_five_hour_window")))
    }

    @Test func missingWindowLengthFallsBackToPrimary() {
        let json = #"{"rate_limit":{"primary_window":{"used_percent":25,"reset_at":1800000000}}}"#
        #expect(CodexSource.parseUsage(Data(json.utf8))
            == .ok(remainingPercent: 75, resetsAt: Date(timeIntervalSince1970: 1_800_000_000)))
    }

    @Test func booleanFieldsAreRejected() {
        let boolUsed = #"{"rate_limit":{"primary_window":{"used_percent":false,"limit_window_seconds":18000}}}"#
        #expect(CodexSource.parseUsage(Data(boolUsed.utf8)) == .failed(CoreL10n.string("error.missing_five_hour_usage")))

        let boolWindow = #"{"rate_limit":{"primary_window":{"used_percent":10,"limit_window_seconds":true}}}"#
        #expect(CodexSource.parseUsage(Data(boolWindow.utf8)) == .failed(CoreL10n.string("error.no_five_hour_window")))

        let boolReset = #"{"rate_limit":{"primary_window":{"used_percent":10,"reset_at":false,"limit_window_seconds":18000}}}"#
        #expect(CodexSource.parseUsage(Data(boolReset.utf8)) == .ok(remainingPercent: 90, resetsAt: nil))
    }
}

@Suite struct AntigravityParsingTests {
    static let sample = #"""
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
      {"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":1}]},
      {"name":"Gemini Models","buckets":[
        {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.21,"reset_time":"2026-12-22T07:13:14Z"},
        {"id":"gemini-5h","window":"5h","remaining_fraction":0.4796,"reset_time":"2026-12-19T13:10:17Z"}]}]}}}
    """#

    @Test func prefersGeminiFiveHour() {
        guard case let .ok(p, reset) = AntigravitySource.parseUsage(Data(Self.sample.utf8)) else {
            Issue.record("not ok"); return
        }
        #expect(p == 47)  // 내림
        #expect(reset == ISO8601.parse("2026-12-19T13:10:17Z"))
    }

    @Test func emptyResetTimeIsNil() {
        let json = #"{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remainingFraction":1,"resetTime":""}]}]}"#
        #expect(AntigravitySource.parseUsage(Data(json.utf8)) == .ok(remainingPercent: 100, resetsAt: nil))
    }

    @Test func signedOutIsNeedsLogin() {
        let json = #"{"status":"ERROR","response":"Please sign in to continue"}"#
        #expect(AntigravitySource.parseUsage(Data(json.utf8)) == .needsLogin(CoreL10n.string("agy.login_required")))
    }

    @Test func garbageFails() {
        #expect(AntigravitySource.parseUsage(Data("not json".utf8)) == .failed(CoreL10n.string("agy.not_json")))
    }

    @Test func doesNotFallbackToNonGeminiGroup() {
        let noGemini = #"{"groups":[{"name":"Claude and GPT models","buckets":[{"window":"5h","remaining_fraction":1}]}]}"#
        #expect(AntigravitySource.parseUsage(Data(noGemini.utf8)) == .failed(CoreL10n.string("error.no_five_hour_window")))

        let geminiWithout5h = #"""
        {"groups":[
          {"name":"Claude and GPT models","buckets":[{"window":"5h","remaining_fraction":1}]},
          {"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.5}]}]}
        """#
        #expect(AntigravitySource.parseUsage(Data(geminiWithout5h.utf8)) == .failed(CoreL10n.string("error.no_five_hour_window")))
    }

    @Test func matchesGeminiCaseInsensitively() {
        let json = #"{"groups":[{"name":"gemini pro","buckets":[{"window":"5h","remaining_fraction":0.5}]}]}"#
        #expect(AntigravitySource.parseUsage(Data(json.utf8)) == .ok(remainingPercent: 50, resetsAt: nil))
    }

    @Test func showsOnlyShortStatusCodes() {
        let code = #"{"status":"RESOURCE_EXHAUSTED"}"#
        #expect(AntigravitySource.parseUsage(Data(code.utf8)) == .failed(CoreL10n.format("agy.status", "RESOURCE_EXHAUSTED")))

        // 긴 값·문장·소문자·기호가 섞인 값은 응답 내용일 수 있어 문구에 넣지 않는다.
        let generic = CoreL10n.string("agy.status_unknown")
        for status in [String(repeating: "A", count: 41), "Quota exceeded for user x", "error", "ERR-42", "1ABC", "ÀB", ""] {
            let json = #"{"status":"\#(status)"}"#
            #expect(AntigravitySource.parseUsage(Data(json.utf8)) == .failed(generic), "\(status)")
        }
        #expect(AntigravitySource.parseUsage(Data(#"{"status":"A1_B"}"#.utf8)) == .failed(CoreL10n.format("agy.status", "A1_B")))
    }

    @Test func booleanFractionFails() {
        let json = #"{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":false}]}]}"#
        #expect(AntigravitySource.parseUsage(Data(json.utf8)) == .failed(CoreL10n.string("agy.no_remaining_fraction")))
    }

    @Test func floorPrecisionCases() {
        let cases: [(Double, Int)] = [(0.29, 29), (0.57, 57), (0.4796, 47), (1.0, 100), (0.0, 0)]
        for (fraction, expected) in cases {
            let json = #"{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":\#(fraction)}]}]}"#
            #expect(AntigravitySource.parseUsage(Data(json.utf8)) == .ok(remainingPercent: expected, resetsAt: nil))
        }
    }

    // agy 1.6.1 로그아웃 상태: stdout 0바이트, stderr 안내, 종료 코드 1 (2단계 검수에서 확인한 실제 모양을 합성)
    static let signedOutStderr = Data("Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.\n".utf8)

    @Test func signedOutStderrIsNeedsLogin() {
        #expect(AntigravitySource.interpret(exitCode: 1, stdout: Data(), stderr: Self.signedOutStderr)
            == .needsLogin(CoreL10n.string("agy.login_required")))
        // stdout이 JSON이 아니어도 종료 코드·stderr가 로그인 문제면 재승인
        #expect(AntigravitySource.interpret(exitCode: 1, stdout: Data("oops".utf8), stderr: Self.signedOutStderr)
            == .needsLogin(CoreL10n.string("agy.login_required")))
    }

    @Test func emptyOutputWithOtherErrorFails() {
        #expect(AntigravitySource.interpret(exitCode: 1, stdout: Data(), stderr: Data("Error: network unreachable".utf8))
            == .failed(CoreL10n.format("agy.no_output", 1)))
        #expect(AntigravitySource.interpret(exitCode: 2, stdout: Data(), stderr: Data())
            == .failed(CoreL10n.format("agy.no_output", 2)))
        // 종료 코드 0이면 stderr 문구만으로 재승인이라 단정하지 않는다
        #expect(AntigravitySource.interpret(exitCode: 0, stdout: Data(), stderr: Self.signedOutStderr)
            == .failed(CoreL10n.format("agy.no_output", 0)))
    }

    @Test func validUsageWinsOverStderr() {
        let status = AntigravitySource.interpret(exitCode: 0, stdout: Data(Self.sample.utf8), stderr: Self.signedOutStderr)
        guard case .ok(47, _) = status else { Issue.record("ok 47이어야 함: \(status)"); return }
    }

    @Test func nonAuthStderrWithLoginKeywordStaysFailed() {
        let cases = [
            "Error: dial tcp: lookup login.googleapis.com: no such host",
            "Error: HTTP 407 Proxy Authentication Required (authenticate)",
            "Error: cannot read /tmp/login_config.json: permission denied",
        ]
        for msg in cases {
            #expect(
                AntigravitySource.interpret(exitCode: 1, stdout: Data(), stderr: Data(msg.utf8))
                    == .failed(CoreL10n.format("agy.no_output", 1)),
                "로그인 외 오류가 재승인으로 오판되면 안 됨: \(msg)"
            )
        }
        for authMsg in ["Error: User is not logged in", "Error: login required", "Error: UNAUTHENTICATED"] {
            #expect(
                AntigravitySource.interpret(exitCode: 1, stdout: Data(), stderr: Data(authMsg.utf8))
                    == .needsLogin(CoreL10n.string("agy.login_required"))
            )
        }
    }
}

/// agy가 "로그인하세요"라고 할 때 그대로 믿지 않고 연결을 확인한 뒤 한 번 더 조회하는지.
@Suite struct AntigravityLoginConfirmationTests {
    static let needsLogin = QuotaStatus.needsLogin(CoreL10n.string("agy.login_required"))
    static let ok = QuotaStatus.ok(remainingPercent: 48, resetsAt: nil)

    /// 준비한 답을 차례로 돌려주고 호출 횟수를 센다.
    actor Script {
        private var answers: [QuotaStatus]
        private(set) var usageCalls = 0
        private(set) var reachabilityCalls = 0
        init(_ answers: [QuotaStatus]) { self.answers = answers }
        func usage() -> QuotaStatus {
            usageCalls += 1
            return answers.removeFirst()
        }
        func reachable(_ value: Bool) -> Bool {
            reachabilityCalls += 1
            return value
        }
    }

    private func run(_ script: Script, reachable: Bool) async -> QuotaStatus {
        await AntigravitySource.confirmingLogin(
            runUsage: { await script.usage() }, isReachable: { await script.reachable(reachable) })
    }

    /// 2026-12-23 재부팅 직후: 인터넷이 없어 토큰을 갱신하지 못한 것을 로그아웃으로 보면 안 된다.
    @Test func offlineLoginDemandIsNetworkError() async {
        let script = Script([Self.needsLogin])
        #expect(await run(script, reachable: false) == .failed(CoreL10n.string("error.network")))
        #expect(await script.usageCalls == 1)
    }

    /// 첫 조회가 실패한 직후에 연결되면 두 번째 조회 결과를 쓴다.
    @Test func connectionArrivingAfterFirstRunUsesSecondResult() async {
        let script = Script([Self.needsLogin, Self.ok])
        #expect(await run(script, reachable: true) == Self.ok)
        #expect(await script.usageCalls == 2)
    }

    @Test func repeatedLoginDemandWhileOnlineIsNeedsLogin() async {
        let script = Script([Self.needsLogin, Self.needsLogin])
        #expect(await run(script, reachable: true) == Self.needsLogin)
        #expect(await script.usageCalls == 2)
    }

    @Test func otherResultsAreNotRetried() async {
        for status in [Self.ok, .failed("x")] {
            let script = Script([status])
            #expect(await run(script, reachable: true) == status)
            #expect(await script.usageCalls == 1)
            #expect(await script.reachabilityCalls == 0)
        }
    }
}

@Suite struct UsageDisplayTests {
    @Test func usedIsComplementOfRemaining() {
        for (remaining, used) in [(100, "0%"), (64, "36%"), (0, "100%")] {
            let status = QuotaStatus.ok(remainingPercent: remaining, resetsAt: nil)
            #expect(status.label(as: .used) == used)
            #expect(status.label(as: .remaining) == "\(remaining)%")
        }
    }

    @Test func nonPercentLabelsAreSameInBothModes() {
        for display in UsageDisplay.allCases {
            #expect(QuotaStatus.needsLogin("x").label(as: display) == "?")
            #expect(QuotaStatus.failed("x").label(as: display) == "-")
        }
    }

    @Test func storedValueIsSanitized() {
        #expect(UsageDisplay.sanitized(nil) == .remaining)
        #expect(UsageDisplay.sanitized("garbage") == .remaining)
        #expect(UsageDisplay.sanitized(1) == .remaining)
        #expect(UsageDisplay.sanitized("used") == .used)
        #expect(UsageDisplay.sanitized("remaining") == .remaining)
    }
}

@Suite struct LabelTests {
    @Test func shortLabels() {
        #expect(QuotaStatus.ok(remainingPercent: 48, resetsAt: nil).shortLabel == "48%")
        #expect(QuotaStatus.needsLogin("x").shortLabel == "?")
        #expect(QuotaStatus.failed("x").shortLabel == "-")
    }

    @Test func resetText() {
        let now = Date(timeIntervalSince1970: 0)
        #expect(QuotaFetcher.resetText(Date(timeIntervalSince1970: 8040), now: now) == CoreL10n.format("reset.hours_minutes", 2, 14))
        #expect(QuotaFetcher.resetText(Date(timeIntervalSince1970: 600), now: now) == CoreL10n.format("reset.minutes", 10))
        #expect(QuotaFetcher.resetText(nil, now: now) == CoreL10n.string("reset.unknown"))
    }

    @Test func resetTextExtremeDatesDoNotOverflow() {
        let now = Date(timeIntervalSince1970: 0)
        let farFuture = QuotaFetcher.resetText(Date(timeIntervalSince1970: 1e20), now: now)
        #expect(farFuture == CoreL10n.format("reset.hours_minutes", 365 * 24, 0))
        let farPast = QuotaFetcher.resetText(Date(timeIntervalSince1970: -1e20), now: now)
        #expect(farPast == CoreL10n.format("reset.minutes", 0))
    }

    @Test func ephemeralSessionHasNoCookiesOrCache() {
        let config = ephemeralURLSession.configuration
        #expect(config.httpShouldSetCookies == false)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.urlCache == nil)
    }
}
