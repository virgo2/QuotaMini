import Foundation
import Testing
@testable import QuotaCore

@Suite struct RefreshPolicyTests {
    @Test func defaultIsTwoMinutes() {
        #expect(RefreshPolicy.defaultMinutes == 2)
        #expect(RefreshPolicy.intervalChoices == [1, 2, 5])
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
}
