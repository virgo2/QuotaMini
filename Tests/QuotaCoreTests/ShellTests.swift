import Darwin
import Foundation
import Testing
@testable import QuotaCore

@Suite struct ShellTests {
    /// 자식은 끝났는데 손자 프로세스가 stdout을 쥐고 있으면, 짧은 유예 뒤 받은 출력으로 끝나야 한다.
    /// (제한 시간을 다 채우거나 출력을 버리면 안 된다.) 손자는 3초 뒤 스스로 끝나 시험 뒤에 오래 남지 않는다.
    @Test func grandchildHoldingStdoutKeepsOutputAfterGrace() async {
        let start = Date()
        do {
            let r = try await Shell.run("/bin/sh", ["-c", "echo hi; sleep 3 &"], timeout: 5)
            #expect(r.exitCode == 0)
            #expect(String(decoding: r.stdout, as: UTF8.self) == "hi\n")
        } catch {
            Issue.record("출력을 받은 정상 종료여야 함: \(error)")
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 2.5, "자식 종료 뒤 유예(1초)만 기다려야 하는데 \(elapsed)초 걸림")
    }

    /// 손자 프로세스가 stdout에 끝없이 써도 유예 뒤 끝나야 한다(읽기를 닫으면 손자는 SIGPIPE로 끝남).
    @Test func grandchildWritingForeverStillFinishes() async {
        let start = Date()
        do {
            let r = try await Shell.run("/bin/sh", ["-c", "echo hi; /usr/bin/yes &"], timeout: 5, maxOutput: 4096)
            #expect(String(decoding: r.stdout, as: UTF8.self).hasPrefix("hi\n"))
            #expect(r.stdout.count <= 4096)
        } catch {
            Issue.record("출력을 받은 정상 종료여야 함: \(error)")
        }
        #expect(Date().timeIntervalSince(start) < 2.5)
    }

    /// 제한 시간이 유예보다 짧아도, 자식이 이미 끝났다면 시간 초과가 아니라 받은 출력으로 끝나야 한다.
    @Test func timeoutAfterChildExitKeepsOutput() async {
        do {
            let r = try await Shell.run("/bin/sh", ["-c", "echo hi; sleep 3 &"], timeout: 0.5)
            #expect(String(decoding: r.stdout, as: UTF8.self) == "hi\n")
        } catch {
            Issue.record("출력을 받은 정상 종료여야 함: \(error)")
        }
    }

    @Test func longRunningProcessTimesOutPromptly() async {
        let start = Date()
        do {
            _ = try await Shell.run("/bin/sh", ["-c", "sleep 30"], timeout: 1)
            Issue.record("시간 초과가 나야 함")
        } catch Shell.Failure.timedOut {
            // 정상
        } catch {
            Issue.record("예상치 못한 오류: \(error)")
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 3.0, "1초 제한인데 \(elapsed)초 걸림")
    }

    @Test func echoRepeated200TimesPreservesOutput() async throws {
        for i in 0..<200 {
            let expected = "msg-\(i)\n"
            let r = try await Shell.run("/bin/echo", ["msg-\(i)"], timeout: 5)
            #expect(r.exitCode == 0)
            #expect(String(decoding: r.stdout, as: UTF8.self) == expected)
        }
    }

    @Test func largeOutputTruncatesWithoutHanging() async throws {
        let limit = 64 * 1024
        let start = Date()
        let r = try await Shell.run(
            "/bin/sh", ["-c", "/usr/bin/yes | /usr/bin/head -c 2000000"],
            timeout: 5, maxOutput: limit
        )
        let elapsed = Date().timeIntervalSince(start)
        #expect(r.stdout.count == limit)
        #expect(elapsed < 5.0)
    }

    @Test func directoryIsNotExecutable() async {
        do {
            _ = try await Shell.run("/tmp", [], timeout: 2)
            Issue.record("디렉토리는 실행 파일이 아니어야 함")
        } catch Shell.Failure.notFound {
            // 정상
        } catch {
            Issue.record("예상치 못한 오류: \(error)")
        }
    }

    @Test func sigtermIgnoringProcessGetsSigkilled() async throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-sigkill-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }

        do {
            _ = try await Shell.run(
                "/bin/sh",
                ["-c", "trap '' TERM; echo $$ > \"$1\"; exec /bin/sleep 30", "_", pidFile.path],
                timeout: 0.4
            )
            Issue.record("시간 초과가 나야 함")
        } catch Shell.Failure.timedOut {
            // 정상
        }

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(pid_t(pidText))
        // SIGTERM은 무시하므로 2초 뒤 SIGKILL로 종료돼야 한다(여유 포함 최대 3초 대기).
        var killed = false
        for _ in 0..<30 {
            if Darwin.kill(pid, 0) == -1 && errno == ESRCH {
                killed = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(killed, "SIGTERM 무시 프로세스(\(pid))가 SIGKILL로 종료되지 않음")
    }

    @Test func stderrIsDiscardedByDefault() async throws {
        let r = try await Shell.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], timeout: 5)
        #expect(r.exitCode == 3)
        #expect(String(decoding: r.stdout, as: UTF8.self) == "out\n")
        #expect(r.stderr.isEmpty)
    }

    @Test func stderrIsCapturedWhenRequested() async throws {
        let r = try await Shell.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], timeout: 5, maxStderr: 4096)
        #expect(r.exitCode == 3)
        #expect(String(decoding: r.stdout, as: UTF8.self) == "out\n")
        #expect(String(decoding: r.stderr, as: UTF8.self) == "err\n")
    }

    /// 표준오류가 파이프 버퍼(64KB)보다 많아도 자식이 멈추지 않고, 앞부분만 담긴다.
    @Test func largeStderrIsTruncatedWithoutHanging() async throws {
        let start = Date()
        let r = try await Shell.run(
            "/bin/sh", ["-c", "/usr/bin/yes e | /usr/bin/head -c 300000 >&2; echo done"],
            timeout: 5, maxStderr: 100
        )
        #expect(String(decoding: r.stdout, as: UTF8.self) == "done\n")
        #expect(r.stderr.count == 100)
        #expect(Date().timeIntervalSince(start) < 3.0)
    }

    /// 손자 프로세스가 표준오류만 쥐고 있어도 끝을 기다리지 않는다(끝 판단은 표준출력 기준).
    @Test func grandchildHoldingOnlyStderrDoesNotDelay() async throws {
        let start = Date()
        let r = try await Shell.run("/bin/sh", ["-c", "echo hi; echo early >&2; sleep 3 >/dev/null &"],
                                    timeout: 5, maxStderr: 4096)
        #expect(String(decoding: r.stdout, as: UTF8.self) == "hi\n")
        #expect(String(decoding: r.stderr, as: UTF8.self) == "early\n")
        #expect(Date().timeIntervalSince(start) < 0.9, "유예(1초)까지 기다리면 안 됨")
    }

    @Test func unsetEnvironmentRemovesInheritedVariables() async throws {
        // 현재 프로세스에 존재하는 환경 변수(예: PATH)를 제거하면 자식 프로세스에서 비어 있어야 한다.
        let r = try await Shell.run(
            "/bin/sh", ["-c", "printf '%s|%s' \"${HOME-unset}\" \"${QUOTAMINI_KEEP-unset}\""],
            environment: ["QUOTAMINI_KEEP": "yes"],
            unsetEnvironment: ["HOME"],
            timeout: 5
        )
        #expect(r.exitCode == 0)
        #expect(String(decoding: r.stdout, as: UTF8.self) == "unset|yes")
    }

    /// agy 조회 시 에이전트·IDE 셸의 파일 토큰 강제 변수가 자식 프로세스에 전달되지 않아야 한다.
    @Test func antigravityRunUsageStripsFileTokenStorageVariables() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-agy-env-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fakeAgy = dir.appendingPathComponent("fake-agy")
        let script = """
        #!/bin/sh
        if [ -n "${AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-}" ] || [ -n "${AGY_ACP_FORCE_FILE_STORAGE:-}" ]; then
          echo "Please sign in" >&2
          exit 1
        fi
        printf '{"status":"SUCCESS","groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":0.78}]}]}'
        """
        try Data(script.utf8).write(to: fakeAgy)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeAgy.path)

        let status = await AntigravitySource.runUsage(executable: fakeAgy.path)
        #expect(status == .ok(remainingPercent: 78, resetsAt: nil))
    }
}
