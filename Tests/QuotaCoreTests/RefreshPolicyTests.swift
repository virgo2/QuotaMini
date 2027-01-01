import Foundation
import Testing
@testable import QuotaCore

@Suite struct RefreshPolicyTests {
    @Test func defaultIsTwoMinutes() {
        #expect(RefreshPolicy.defaultMinutes == 2)
        #expect(RefreshPolicy.intervalChoices == [1, 2, 5])
        #expect(RefreshPolicy.defaultMinutes(for: .codex) == 2)
        #expect(RefreshPolicy.defaultMinutes(for: .claude) == 5)
        #expect(RefreshPolicy.defaultMinutes(for: .antigravity) == 2)
    }

    @Test func sanitizesPerServiceIntervalsAndMigratesLegacy() {
        // 미설정 시 서비스별 기본값
        #expect(RefreshPolicy.sanitizedIntervals(stored: nil, legacyStored: nil)
            == [.codex: 2, .claude: 5, .antigravity: 2])

        // 새 키가 있으면 서비스별 검증(손상된 항목만 해당 서비스 기본값으로 복구)
        let stored: [String: Any] = ["codex": 1, "claude": 99, "antigravity": "bad"]
        #expect(RefreshPolicy.sanitizedIntervals(stored: stored, legacyStored: 5)
            == [.codex: 1, .claude: 5, .antigravity: 2])

        // 옛 단일 키(2분) 마이그레이션: Codex·Antigravity는 2분, Claude는 429 완화를 위해 최소 5분
        #expect(RefreshPolicy.sanitizedIntervals(stored: nil, legacyStored: NSNumber(value: 2))
            == [.codex: 2, .claude: 5, .antigravity: 2])
        #expect(RefreshPolicy.sanitizedIntervals(stored: nil, legacyStored: NSNumber(value: 1))
            == [.codex: 1, .claude: 5, .antigravity: 1])
        #expect(RefreshPolicy.sanitizedIntervals(stored: nil, legacyStored: NSNumber(value: 5))
            == [.codex: 5, .claude: 5, .antigravity: 5])

        // 인코딩은 항상 세 서비스 모두 포함하며 잘못된 값은 기본값으로 보정
        let encoded = RefreshPolicy.encodedIntervals([.codex: 1, .claude: 99])
        #expect(encoded == ["codex": 1, "claude": 5, "antigravity": 2])
    }

    @Test func rateLimitBackoffStepsAndStaleFallbackLimit() {
        #expect(RefreshPolicy.rateLimitBackoff(consecutiveCount: 0) == 0)
        #expect(RefreshPolicy.rateLimitBackoff(consecutiveCount: 1) == 5 * 60)
        #expect(RefreshPolicy.rateLimitBackoff(consecutiveCount: 2) == 10 * 60)
        #expect(RefreshPolicy.rateLimitBackoff(consecutiveCount: 3) == 15 * 60)
        #expect(RefreshPolicy.rateLimitBackoff(consecutiveCount: 9) == 15 * 60)

        let t0 = Date(timeIntervalSince1970: 2_000_000)
        #expect(RefreshPolicy.canKeepStaleReading(fetchedAt: t0, now: t0))
        #expect(RefreshPolicy.canKeepStaleReading(fetchedAt: t0, now: t0.addingTimeInterval(20 * 60)))
        #expect(!RefreshPolicy.canKeepStaleReading(fetchedAt: t0, now: t0.addingTimeInterval(20 * 60 + 1)))
        // 시계가 뒤로 간 경우(fetchedAt이 미래)는 유지하지 않음
        #expect(!RefreshPolicy.canKeepStaleReading(fetchedAt: t0.addingTimeInterval(60), now: t0))
    }

    @Test func staleReadingIsNotKeptPastWindowReset() {
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        let reset = t0.addingTimeInterval(60)
        // 창 초기화 전에는 유지, 초기화 시각이 지나면 옛 %는 틀린 값이므로 유지하지 않음
        #expect(RefreshPolicy.canKeepStaleReading(fetchedAt: t0, resetsAt: reset, now: t0.addingTimeInterval(30)))
        #expect(!RefreshPolicy.canKeepStaleReading(fetchedAt: t0, resetsAt: reset, now: reset))
        #expect(!RefreshPolicy.canKeepStaleReading(fetchedAt: t0, resetsAt: reset, now: t0.addingTimeInterval(5 * 60)))
        // 유지 기한: 20분과 초기화 시각 중 이른 쪽
        #expect(RefreshPolicy.staleExpiry(fetchedAt: t0, resetsAt: nil) == t0.addingTimeInterval(20 * 60))
        #expect(RefreshPolicy.staleExpiry(fetchedAt: t0, resetsAt: reset) == reset)
        #expect(RefreshPolicy.staleExpiry(fetchedAt: t0, resetsAt: t0.addingTimeInterval(3600))
            == t0.addingTimeInterval(20 * 60))
    }

    @Test func nextServiceRefreshRespectsBackoffAndClampsClockRollback() {
        let now = Date(timeIntervalSince1970: 3_000_000)
        let last = now.addingTimeInterval(-60)
        // 일반 주기는 1분 뒤지만 백오프가 4분 뒤면 4분 뒤를 택함
        #expect(
            RefreshPolicy.nextServiceRefresh(
                lastUpdated: last,
                minutes: 2,
                backoffUntil: now.addingTimeInterval(240),
                now: now
            ) == now.addingTimeInterval(240)
        )
        // 시계가 뒤로 가 백오프 시각이 비정상적으로 멀어도 최대 백오프(15분)를 넘지 않음
        #expect(
            RefreshPolicy.nextServiceRefresh(
                lastUpdated: last,
                minutes: 2,
                backoffUntil: now.addingTimeInterval(7200),
                now: now
            ) == now.addingTimeInterval(15 * 60)
        )
    }

    @Test func sanitizesStoredValue() {
        #expect(RefreshPolicy.sanitizedMinutes(nil) == 2)
        #expect(RefreshPolicy.sanitizedMinutes(NSNumber(value: 1)) == 1)
        #expect(RefreshPolicy.sanitizedMinutes(NSNumber(value: 5)) == 5)
        #expect(RefreshPolicy.sanitizedMinutes(NSNumber(value: 3)) == 2)    // 고를 수 없는 값
        #expect(RefreshPolicy.sanitizedMinutes(NSNumber(value: 0)) == 2)
        #expect(RefreshPolicy.sanitizedMinutes(NSNumber(value: -5)) == 2)
        #expect(RefreshPolicy.sanitizedMinutes(NSNumber(value: 1.5)) == 2)  // 소수
        #expect(RefreshPolicy.sanitizedMinutes(NSNumber(value: true)) == 2) // 불리언
        #expect(RefreshPolicy.sanitizedMinutes("5") == 2)                   // 문자열
    }

    @Test func nextRefreshIsLastPlusInterval() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(RefreshPolicy.nextRefresh(lastUpdated: now.addingTimeInterval(-30), minutes: 2, now: now)
            == now.addingTimeInterval(90))
        // 이미 지났으면 지금
        #expect(RefreshPolicy.nextRefresh(lastUpdated: now.addingTimeInterval(-600), minutes: 2, now: now) == now)
        // 기록 없음 → 지금 + 간격
        #expect(RefreshPolicy.nextRefresh(lastUpdated: nil, minutes: 5, now: now) == now.addingTimeInterval(300))
        // 시계가 뒤로 감(마지막 갱신이 미래) → 지금 + 간격보다 늦지 않음
        #expect(RefreshPolicy.nextRefresh(lastUpdated: now.addingTimeInterval(3600), minutes: 1, now: now)
            == now.addingTimeInterval(60))
    }
}

@Suite struct LoginCommandTests {
    @Test func commandsMatchCLIHelp() {
        #expect(LoginCommand.toolName(for: .codex) == "codex")
        #expect(LoginCommand.arguments(for: .codex) == ["login"])
        #expect(LoginCommand.toolName(for: .claude) == "claude")
        #expect(LoginCommand.arguments(for: .claude) == ["auth", "login"])
        #expect(LoginCommand.toolName(for: .antigravity) == "agy")
        #expect(LoginCommand.arguments(for: .antigravity) == ["login"])
    }

    @Test func shellQuoteEscapesSingleQuote() {
        #expect(LoginCommand.shellQuote("a b") == "'a b'")
        #expect(LoginCommand.shellQuote("it's") == "'it'\\''s'")
    }

    @Test func cleanEnvironmentStripsRemoteVarsAndEnsuresStandardPath() {
        let dirty: [String: String] = [
            "SSH_CONNECTION": "1.2.3.4 5555 5.6.7.8 22",
            "SSH_CLIENT": "1.2.3.4 5555 22",
            "SSH_TTY": "/dev/ttys001",
            "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "true",
            "AGY_ACP_FORCE_FILE_STORAGE": "true",
            "CLAUDE_CONFIG_DIR": "/tmp/custom-claude",
            "CODEX_HOME": "/tmp/custom-codex",
            "BROWSER": "/fake/browser",
            "HOME": "/tmp/example-home",
            "PATH": "/custom/bin",
        ]
        let clean = LoginCommand.cleanEnvironment(from: dirty, home: "/tmp/example-home")
        #expect(clean["SSH_CONNECTION"] == nil)
        #expect(clean["SSH_CLIENT"] == nil)
        #expect(clean["SSH_TTY"] == nil)
        #expect(clean["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == nil)
        #expect(clean["AGY_ACP_FORCE_FILE_STORAGE"] == nil)
        #expect(clean["CLAUDE_CONFIG_DIR"] == nil, "ClaudeSource 기본 저장소와 일치해야 함")
        #expect(clean["CODEX_HOME"] == "/tmp/custom-codex", "CodexSource와 동일 저장소 유지")
        #expect(clean["BROWSER"] == nil)
        #expect(clean["HOME"] == "/tmp/example-home")
        let pathParts = (clean["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(pathParts.first == "/custom/bin")
        #expect(pathParts.contains("/usr/bin"))
        #expect(pathParts.contains("/opt/homebrew/bin"))
        #expect(pathParts.contains("/tmp/example-home/.local/bin"))
    }

    /// 공백·작은따옴표·$가 든 경로의 가짜 CLI로 스크립트를 실제로 돌려, 그대로 한 번 실행되는지 본다.
    @Test func scriptRunsExecutableWithArguments() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-login-test-\(UUID().uuidString)/it's a $dir", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let fake = dir.appendingPathComponent("fake cli")
        try Data("#!/bin/sh\necho \"ARGS:$*\"\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)

        for service in Service.allCases {
            let script = dir.appendingPathComponent("\(service.rawValue).command")
            try Data(LoginCommand.script(for: service, executable: fake.path).utf8).write(to: script)
            let r = try await Shell.run("/bin/zsh", [script.path], timeout: 10)
            let out = String(decoding: r.stdout, as: UTF8.self)
            #expect(r.exitCode == 0)
            #expect(out.contains("ARGS:\(LoginCommand.arguments(for: service).joined(separator: " "))\n"))
            #expect(out.components(separatedBy: "ARGS:").count == 2, "명령은 한 번만 실행")
            #expect(out.contains(CoreL10n.format("login.script.start", service.displayName)))
        }
    }

    /// F4 회귀: 터미널 셸 환경에 다른 `CODEX_HOME`·`CLAUDE_CONFIG_DIR`이 있어도
    /// 스크립트가 앱 환경의 `CODEX_HOME`으로 고정(미설정이면 unset)하고 `CLAUDE_CONFIG_DIR`은 지운다.
    @Test func scriptPinsCodexHomeToAppEnvironment() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-codexhome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fake = dir.appendingPathComponent("fake-cli")
        try Data("#!/bin/sh\nprintf 'CODEX_HOME=%s|CLAUDE_CONFIG_DIR=%s\\n' \"${CODEX_HOME-unset}\" \"${CLAUDE_CONFIG_DIR-unset}\"\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)

        let terminalEnv = [
            "CODEX_HOME": "/tmp/terminal-only-codex",
            "CLAUDE_CONFIG_DIR": "/tmp/terminal-only-claude",
        ]

        // 1) 앱에 CODEX_HOME이 없으면 터미널의 CODEX_HOME을 unset한다.
        let unsetScript = dir.appendingPathComponent("unset.command")
        try Data(LoginCommand.script(for: .codex, executable: fake.path, codexHome: nil).utf8).write(to: unsetScript)
        let r1 = try await Shell.run("/bin/zsh", ["-f", unsetScript.path], environment: terminalEnv, timeout: 10)
        let out1 = String(decoding: r1.stdout, as: UTF8.self)
        #expect(r1.exitCode == 0)
        #expect(out1.contains("CODEX_HOME=unset|CLAUDE_CONFIG_DIR=unset"))

        // 2) 앱에 CODEX_HOME이 있으면 공백·작은따옴표가 들어 있어도 그대로 export한다.
        let customHome = "/tmp/app's codex home"
        let exportScript = dir.appendingPathComponent("export.command")
        try Data(LoginCommand.script(for: .codex, executable: fake.path, codexHome: customHome).utf8).write(to: exportScript)
        let r2 = try await Shell.run("/bin/zsh", ["-f", exportScript.path], environment: terminalEnv, timeout: 10)
        let out2 = String(decoding: r2.stdout, as: UTF8.self)
        #expect(r2.exitCode == 0)
        #expect(out2.contains("CODEX_HOME=\(customHome)|CLAUDE_CONFIG_DIR=unset"))
    }
}
