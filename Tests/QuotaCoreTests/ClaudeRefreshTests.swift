import Foundation
import Testing
@testable import QuotaCore

// 모든 입력은 합성 데이터다(실제 토큰·키체인·CLI·네트워크를 건드리지 않는다).

@Suite struct ClaudeRefreshTests {
    private static let okBody = Data(#"{"five_hour":{"utilization":20.0,"resets_at":"2026-12-23T00:00:00Z"}}"#.utf8)

    private static func okResponse() -> HTTPURLResponse {
        HTTPURLResponse(url: ClaudeSource.usageURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }

    private actor Box<T: Sendable> {
        var value: T
        init(_ value: T) { self.value = value }
        func get() -> T { value }
        func set(_ newValue: T) { value = newValue }
        func modify<R: Sendable>(_ body: (inout T) -> R) -> R { body(&value) }
    }

    @Test func validAccessTokenNeverCallsCLI() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cliCalls = Box(0)
        let seenAuth = Box<String?>(nil)

        let cred = ClaudeSource.Credential(
            accessToken: "valid-tok",
            expiresAt: now.addingTimeInterval(3600),
            hasRefreshToken: true,
            refreshTokenExpiresAt: now.addingTimeInterval(86_400)
        )

        let reading = await ClaudeSource.fetch(
            now: now,
            loadCredential: { .found(cred) },
            refreshCLI: {
                await cliCalls.modify { $0 += 1 }
                return .completed
            },
            request: { req in
                await seenAuth.set(req.value(forHTTPHeaderField: "Authorization"))
                return (Self.okBody, Self.okResponse())
            }
        )

        #expect(await cliCalls.get() == 0)
        #expect(await seenAuth.get() == "Bearer valid-tok")
        guard case .ok(80, _) = reading.status else { Issue.record("expected ok(80), got \(reading.status)"); return }
    }

    @Test func expiredAccessWithValidRefreshDelegatesToCLIAndUsesNewToken() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = ClaudeSource.Credential(
            accessToken: "old-tok",
            expiresAt: now.addingTimeInterval(-600),
            hasRefreshToken: true,
            refreshTokenExpiresAt: now.addingTimeInterval(86_400 * 20)
        )
        let refreshed = ClaudeSource.Credential(
            accessToken: "new-tok",
            expiresAt: now.addingTimeInterval(8 * 3600),
            hasRefreshToken: true,
            refreshTokenExpiresAt: now.addingTimeInterval(86_400 * 28)
        )

        let currentCred = Box<ClaudeSource.CredentialLoad>(.found(expired))
        let cliCalls = Box(0)
        let seenAuth = Box<String?>(nil)

        let reading = await ClaudeSource.fetch(
            now: now,
            loadCredential: { await currentCred.get() },
            refreshCLI: {
                await cliCalls.modify { $0 += 1 }
                await currentCred.set(.found(refreshed))
                return .completed
            },
            request: { req in
                await seenAuth.set(req.value(forHTTPHeaderField: "Authorization"))
                return (Self.okBody, Self.okResponse())
            }
        )

        #expect(await cliCalls.get() == 1)
        #expect(await seenAuth.get() == "Bearer new-tok")
        guard case .ok(80, _) = reading.status else { Issue.record("expected ok(80), got \(reading.status)"); return }
    }

    @Test func expiredAccessWithLegacyRefreshWithoutExpiryStillDelegatesToCLI() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = ClaudeSource.Credential(
            accessToken: "old-tok",
            expiresAt: now.addingTimeInterval(-10),
            hasRefreshToken: true,
            refreshTokenExpiresAt: nil
        )
        let refreshed = ClaudeSource.Credential(
            accessToken: "new-tok",
            expiresAt: now.addingTimeInterval(3600),
            hasRefreshToken: true,
            refreshTokenExpiresAt: nil
        )

        let currentCred = Box<ClaudeSource.CredentialLoad>(.found(expired))
        let cliCalls = Box(0)

        let reading = await ClaudeSource.fetch(
            now: now,
            loadCredential: { await currentCred.get() },
            refreshCLI: {
                await cliCalls.modify { $0 += 1 }
                await currentCred.set(.found(refreshed))
                return .completed
            },
            request: { _ in (Self.okBody, Self.okResponse()) }
        )

        #expect(await cliCalls.get() == 1)
        guard case .ok(80, _) = reading.status else { Issue.record("expected ok(80), got \(reading.status)"); return }
    }

    @Test func expiredAccessWithExpiredOrMissingRefreshSkipsCLI() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cases = [
            ClaudeSource.Credential(
                accessToken: "old",
                expiresAt: now.addingTimeInterval(-60),
                hasRefreshToken: true,
                refreshTokenExpiresAt: now.addingTimeInterval(-1)
            ),
            ClaudeSource.Credential(
                accessToken: "old",
                expiresAt: now.addingTimeInterval(-60),
                hasRefreshToken: false,
                refreshTokenExpiresAt: nil
            ),
        ]

        for cred in cases {
            let cliCalls = Box(0)
            let requestCalls = Box(0)
            let reading = await ClaudeSource.fetch(
                now: now,
                loadCredential: { .found(cred) },
                refreshCLI: {
                    await cliCalls.modify { $0 += 1 }
                    return .completed
                },
                request: { _ in
                    await requestCalls.modify { $0 += 1 }
                    return (Self.okBody, Self.okResponse())
                }
            )
            #expect(await cliCalls.get() == 0)
            #expect(await requestCalls.get() == 0)
            #expect(reading.status == .needsLogin(CoreL10n.string("error.token_expired")))
        }
    }

    private static func expiredCredential(at now: Date) -> ClaudeSource.Credential {
        ClaudeSource.Credential(
            accessToken: "old",
            expiresAt: now.addingTimeInterval(-120),
            hasRefreshToken: true,
            refreshTokenExpiresAt: now.addingTimeInterval(86_400)
        )
    }

    /// CLI가 정상 종료했는데 만료 그대로면(갱신 실패도 종료 코드 0) 일시 오류로 두고, 3번째부터 다시 로그인을 안내한다.
    @Test func unrefreshedExpiryIsTransientUntilThirdAttemptAndRespectsCooldown() async {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = Self.expiredCredential(at: t0)
        let gate = ClaudeSource.CLIRefreshGate(cooldown: 60)
        let cliCalls = Box(0)
        let pending = QuotaStatus.failed(CoreL10n.string("claude.refresh_pending"))
        let needsLogin = QuotaStatus.needsLogin(CoreL10n.string("error.token_expired"))

        // (경과 초, 기대 상태, 누적 실행 횟수). 30초·130초는 쿨다운 중이라 실행하지 않고 직전 판단을 유지한다.
        let steps: [(TimeInterval, QuotaStatus, Int)] = [
            (0, pending, 1), (30, pending, 1), (60, pending, 2), (120, needsLogin, 3), (130, needsLogin, 3),
        ]
        for (offset, status, calls) in steps {
            let reading = await ClaudeSource.fetch(
                now: t0.addingTimeInterval(offset),
                loadCredential: { .found(expired) },
                refreshCLI: { await cliCalls.modify { $0 += 1 }; return .completed },
                refreshGate: gate,
                request: { _ in (Self.okBody, Self.okResponse()) }
            )
            #expect(reading.status == status, "+\(offset)초")
            #expect(await cliCalls.get() == calls, "+\(offset)초")
        }

        // 다른 만료 토큰이면 횟수를 새로 센다.
        let other = Self.expiredCredential(at: t0.addingTimeInterval(200))
        let reading = await ClaudeSource.fetch(
            now: t0.addingTimeInterval(200),
            loadCredential: { .found(other) },
            refreshCLI: { .completed },
            refreshGate: gate,
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        #expect(reading.status == pending)
    }

    /// 연결이 없으면 `?`가 아니라 `-`로 두고, 횟수·쿨다운에 넣지 않아 연결되면 곧바로 갱신한다.
    @Test func offlineIsTransientAndRetriesImmediatelyOnceConnected() async {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = Self.expiredCredential(at: t0)
        let gate = ClaudeSource.CLIRefreshGate(cooldown: 60)
        for i in 0..<5 {
            let reading = await ClaudeSource.fetch(
                now: t0.addingTimeInterval(Double(i)),
                loadCredential: { .found(expired) },
                refreshCLI: { .offline },
                refreshGate: gate,
                request: { _ in (Self.okBody, Self.okResponse()) }
            )
            #expect(reading.status == .failed(CoreL10n.string("error.network")))
        }

        let current = Box<ClaudeSource.CredentialLoad>(.found(expired))
        let recovered = await ClaudeSource.fetch(
            now: t0.addingTimeInterval(6),
            loadCredential: { await current.get() },
            refreshCLI: {
                await current.set(.found(.init(accessToken: "new", expiresAt: t0.addingTimeInterval(3600))))
                return .completed
            },
            refreshGate: gate,
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        guard case .ok(80, _) = recovered.status else { Issue.record("got \(recovered.status)"); return }
    }

    @Test func outdatedCLIAsksForUpdateAndKeychainErrorAfterRefreshIsTransient() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = Self.expiredCredential(at: now)
        let outdated = await ClaudeSource.fetch(
            now: now, loadCredential: { .found(expired) }, refreshCLI: { .outdated },
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        #expect(outdated.status == .needsLogin(CoreL10n.string("claude.cli_outdated")))

        let current = Box<ClaudeSource.CredentialLoad>(.found(expired))
        let keychainError = await ClaudeSource.fetch(
            now: now,
            loadCredential: { await current.get() },
            refreshCLI: { await current.set(.error("keychain")); return .completed },
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        #expect(keychainError.status == .failed("keychain"))
    }

    @Test func cliVersionParsing() {
        func parse(_ s: String) -> [Int]? { ClaudeSource.parseCLIVersion(Data(s.utf8)) }
        #expect(parse("2.1.355 (Claude Code)\n") == [2, 1, 355])
        #expect(parse("2.1.317-beta.1 (Claude Code)") == [2, 1, 317])
        #expect(parse("") == nil)
        #expect(parse("Claude Code 2.1.355") == nil)
        #expect(parse("2.1") == nil)
    }

    /// 가짜 CLI를 임시 폴더에 만들어 `runCLIRefresh`를 실제로 실행한다. 호출 인자·환경·작업 폴더를 calls에 남긴다.
    private static func runFakeCLI(
        version: String,
        versionExit: Int = 0,
        pluginExit: Int = 0,
        pluginSleepSeconds: Int = 0,
        commandTimeout: TimeInterval = 20,
        reachable: Bool = true
    ) async throws -> (result: ClaudeSource.CLIRefreshResult, calls: [String], leftovers: [String]) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("QuotaMiniTest-\(UUID().uuidString)", isDirectory: true)
        let work = root.appendingPathComponent("work", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let cli = root.appendingPathComponent("claude")
        let log = root.appendingPathComponent("calls")
        let sleepLine = pluginSleepSeconds > 0 ? "exec /bin/sleep \(pluginSleepSeconds)" : "echo '[]'; exit \(pluginExit)"
        let script = """
        #!/bin/sh
        echo "$*|$BROWSER|$(basename "$PWD")" >> '\(log.path)'
        if [ "$1" = "--version" ]; then echo '\(version)'; exit \(versionExit); fi
        if [ "$1" = "plugin" ]; then \(sleepLine); fi
        echo '{"email":"fake@example.invalid"}'
        """
        try Data(script.utf8).write(to: cli)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let result = await ClaudeSource.runCLIRefresh(
            executable: cli.path, temporaryRoot: work, commandTimeout: commandTimeout, isReachable: { reachable }
        )
        let calls = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        return (result, calls, try fm.contentsOfDirectory(atPath: work.path))
    }

    @Test func runCLIRefreshRunsPluginListInTemporaryFolderAndCleansUp() async throws {
        let run = try await Self.runFakeCLI(version: "2.1.358 (Claude Code)")
        #expect(run.result == .completed)
        try #require(run.calls.count == 2)
        #expect(run.calls[0].hasPrefix("--version|/usr/bin/false|QuotaMini-claude-"))
        #expect(run.calls[1].hasPrefix("plugin list|/usr/bin/false|QuotaMini-claude-"))
        #expect(run.leftovers.isEmpty)
    }

    /// 구버전·향후 CLI에서 `plugin list`가 실패하면 `auth status --json`으로 한 번 폴백한다.
    @Test func runCLIRefreshFallsBackToAuthStatusWhenPluginListFails() async throws {
        let run = try await Self.runFakeCLI(version: "2.1.317 (Claude Code)", pluginExit: 1)
        #expect(run.result == .completed)
        try #require(run.calls.count == 3)
        #expect(run.calls[0].hasPrefix("--version|/usr/bin/false|QuotaMini-claude-"))
        #expect(run.calls[1].hasPrefix("plugin list|/usr/bin/false|QuotaMini-claude-"))
        #expect(run.calls[2].hasPrefix("auth status --json|/usr/bin/false|QuotaMini-claude-"))
        #expect(run.leftovers.isEmpty)
    }

    @Test func runCLIRefreshSkipsStatusWhenUnsafe() async throws {
        let outdated = try await Self.runFakeCLI(version: "2.1.316 (Claude Code)")
        #expect(outdated.result == .outdated)
        #expect(outdated.calls.count == 1, "버전만 확인하고 갱신 명령은 실행하지 않음")
        #expect(outdated.leftovers.isEmpty)

        let minimum = try await Self.runFakeCLI(version: "2.1.317 (Claude Code)")
        #expect(minimum.result == .completed)
        #expect(minimum.calls.count == 2)
        #expect(minimum.calls[1].hasPrefix("plugin list|/usr/bin/false|QuotaMini-claude-"))
        #expect(minimum.leftovers.isEmpty)

        let unknown = try await Self.runFakeCLI(version: "unrecognized")
        #expect(unknown.result == .failed)
        #expect(unknown.calls.count == 1, "버전을 판독할 수 없으면 갱신 명령을 실행하지 않음")
        #expect(unknown.leftovers.isEmpty)

        let broken = try await Self.runFakeCLI(version: "", versionExit: 1)
        #expect(broken.result == .failed)
        #expect(broken.calls.count == 1)

        let offline = try await Self.runFakeCLI(version: "2.1.355 (Claude Code)", reachable: false)
        #expect(offline.result == .offline)
        #expect(offline.calls.isEmpty, "연결이 없으면 CLI를 아예 실행하지 않음")

        let missing = await ClaudeSource.runCLIRefresh(executable: nil, isReachable: { true })
        #expect(missing == .notInstalled)

        // `plugin list`가 시간 초과되면 `auth status --json`으로 폴백하지 않고 임시 폴더를 정리한다.
        let timedOut = try await Self.runFakeCLI(
            version: "2.1.358 (Claude Code)", pluginSleepSeconds: 5, commandTimeout: 0.3
        )
        #expect(timedOut.result == .timedOut)
        #expect(timedOut.calls.count == 2, "시간 초과 시 폴백 명령을 추가 실행하지 않음")
        #expect(timedOut.calls[1].hasPrefix("plugin list|"))
        #expect(timedOut.leftovers.isEmpty)
    }

    /// 버전 확인 실패(.failed)는 실제 로그인 만료(?)와 구분되며, 반복돼도 3회 재로그인 판정으로 넘어가지 않는다.
    @Test func unknownVersionFailureStaysTransientAndDoesNotTriggerNeedsLogin() async {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = Self.expiredCredential(at: t0)
        let gate = ClaudeSource.CLIRefreshGate(cooldown: 60)
        for i in 0..<4 {
            let reading = await ClaudeSource.fetch(
                now: t0.addingTimeInterval(Double(i * 65)),
                loadCredential: { .found(expired) },
                refreshCLI: { .failed },
                refreshGate: gate,
                request: { _ in (Self.okBody, Self.okResponse()) }
            )
            #expect(reading.status == .failed(CoreL10n.string("claude.refresh_failed")))
        }
    }

    @Test func cooldownAllowsClockRollbackAndDifferentExpiredToken() async {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let expired1 = ClaudeSource.Credential(
            accessToken: "old1",
            expiresAt: t0.addingTimeInterval(-120),
            hasRefreshToken: true,
            refreshTokenExpiresAt: t0.addingTimeInterval(86_400)
        )
        let expired2 = ClaudeSource.Credential(
            accessToken: "old2",
            expiresAt: t0.addingTimeInterval(-60),
            hasRefreshToken: true,
            refreshTokenExpiresAt: t0.addingTimeInterval(86_400)
        )
        let gate = ClaudeSource.CLIRefreshGate(cooldown: 60)
        let cliCalls = Box(0)

        _ = await ClaudeSource.fetch(
            now: t0,
            loadCredential: { .found(expired1) },
            refreshCLI: { await cliCalls.modify { $0 += 1 }; return .completed },
            refreshGate: gate,
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        #expect(await cliCalls.get() == 1)

        // 시계가 뒤로 갔으면 쿨다운에 갇히지 않는다.
        _ = await ClaudeSource.fetch(
            now: t0.addingTimeInterval(-10),
            loadCredential: { .found(expired1) },
            refreshCLI: { await cliCalls.modify { $0 += 1 }; return .completed },
            refreshGate: gate,
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        #expect(await cliCalls.get() == 2)

        // 다른 만료 시각의 토큰이면 쿨다운 없이 즉시 시도한다.
        _ = await ClaudeSource.fetch(
            now: t0.addingTimeInterval(5),
            loadCredential: { .found(expired2) },
            refreshCLI: { await cliCalls.modify { $0 += 1 }; return .completed },
            refreshGate: gate,
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        #expect(await cliCalls.get() == 3)
    }

    @Test func cliFailureModesAndCooldownConsistency() async {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = ClaudeSource.Credential(
            accessToken: "old",
            expiresAt: t0.addingTimeInterval(-60),
            hasRefreshToken: true,
            refreshTokenExpiresAt: t0.addingTimeInterval(86_400)
        )

        // 타임아웃 → .failed, 쿨다운 중에도 .failed 유지
        let timeoutGate = ClaudeSource.CLIRefreshGate(cooldown: 60)
        let timeoutCalls = Box(0)
        let r1 = await ClaudeSource.fetch(
            now: t0,
            loadCredential: { .found(expired) },
            refreshCLI: { await timeoutCalls.modify { $0 += 1 }; return .timedOut },
            refreshGate: timeoutGate,
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        let r2 = await ClaudeSource.fetch(
            now: t0.addingTimeInterval(15),
            loadCredential: { .found(expired) },
            refreshCLI: { await timeoutCalls.modify { $0 += 1 }; return .timedOut },
            refreshGate: timeoutGate,
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        #expect(r1.status == .failed(CoreL10n.string("claude.refresh_timeout")))
        #expect(r2.status == .failed(CoreL10n.string("claude.refresh_timeout")))
        #expect(await timeoutCalls.get() == 1)

        // 실행 실패 → .failed
        let failedReading = await ClaudeSource.fetch(
            now: t0,
            loadCredential: { .found(expired) },
            refreshCLI: { .failed },
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        #expect(failedReading.status == .failed(CoreL10n.string("claude.refresh_failed")))

        // CLI 미설치 → .needsLogin(토큰 만료)
        let notInstalledReading = await ClaudeSource.fetch(
            now: t0,
            loadCredential: { .found(expired) },
            refreshCLI: { .notInstalled },
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        #expect(notInstalledReading.status == .needsLogin(CoreL10n.string("error.token_expired")))

        // CLI 완료 후 키체인에서 자격 증명이 사라짐 → .needsLogin(로그인 정보 없음)
        let credState = Box<ClaudeSource.CredentialLoad>(.found(expired))
        let removedReading = await ClaudeSource.fetch(
            now: t0,
            loadCredential: { await credState.get() },
            refreshCLI: {
                await credState.set(.missing)
                return .completed
            },
            request: { _ in (Self.okBody, Self.okResponse()) }
        )
        #expect(removedReading.status == .needsLogin(CoreL10n.string("claude.no_login")))
    }

    @Test func concurrentExpiredFetchesShareSingleCLIRefresh() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = ClaudeSource.Credential(
            accessToken: "old",
            expiresAt: now.addingTimeInterval(-60),
            hasRefreshToken: true,
            refreshTokenExpiresAt: now.addingTimeInterval(86_400)
        )
        let refreshed = ClaudeSource.Credential(
            accessToken: "fresh",
            expiresAt: now.addingTimeInterval(3600),
            hasRefreshToken: true,
            refreshTokenExpiresAt: now.addingTimeInterval(86_400)
        )

        let gate = ClaudeSource.CLIRefreshGate(cooldown: 60)
        let currentCred = Box<ClaudeSource.CredentialLoad>(.found(expired))
        let cliCalls = Box(0)

        let results = await withTaskGroup(of: QuotaReading.self, returning: [QuotaReading].self) { group in
            for _ in 0..<4 {
                group.addTask {
                    await ClaudeSource.fetch(
                        now: now,
                        loadCredential: { await currentCred.get() },
                        refreshCLI: {
                            await cliCalls.modify { $0 += 1 }
                            try? await Task.sleep(for: .milliseconds(80))
                            await currentCred.set(.found(refreshed))
                            return .completed
                        },
                        refreshGate: gate,
                        request: { _ in (Self.okBody, Self.okResponse()) }
                    )
                }
            }
            var collected: [QuotaReading] = []
            for await r in group { collected.append(r) }
            return collected
        }

        #expect(await cliCalls.get() == 1)
        #expect(results.count == 4)
        for r in results {
            guard case .ok(80, _) = r.status else {
                Issue.record("expected ok(80), got \(r.status)")
                return
            }
        }
    }
}
