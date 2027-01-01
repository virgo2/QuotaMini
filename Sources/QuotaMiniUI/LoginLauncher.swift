import AppKit
import Darwin
import Foundation
import QuotaCore

/// `다시 로그인` 버튼: 터미널 창을 띄우지 않고 각 CLI의 공식 로그인 명령을 백그라운드에서 실행해
/// 기본 브라우저의 로그인 페이지가 바로 열리게 한다. 로그인 정보는 앱이 직접 만지지 않는다.
/// CLI가 브라우저를 못 열거나 빠르게 오류로 끝나면 자동으로 터미널 실행으로 폴백한다.
@MainActor final class LoginLauncher {
    static let terminalBundleID = "com.apple.Terminal"
    static let defaultTimeout: TimeInterval = 300
    static let defaultQuickFailureThreshold: TimeInterval = 10
    static let defaultKillGrace: TimeInterval = 2

    private final class Session: @unchecked Sendable {
        let id = UUID()
        let process: Process
        let stdinPipe: Pipe
        let startedAt: Date
        var timeoutTask: Task<Void, Never>?
        var cancelled = false

        init(process: Process, stdinPipe: Pipe, startedAt: Date) {
            self.process = process
            self.stdinPipe = stdinPipe
            self.startedAt = startedAt
        }
    }

    private final class CleanupBag: @unchecked Sendable {
        var sessions: [Service: Session] = [:]
        deinit {
            for session in sessions.values {
                session.cancelled = true
                session.timeoutTask?.cancel()
                session.process.terminationHandler = nil
                try? session.stdinPipe.fileHandleForWriting.close()
                if session.process.isRunning { session.process.terminate() }
            }
        }
    }

    private let bag = CleanupBag()
    private let locate: (Service) -> String?
    private let terminalFallback: (Service) -> Bool
    private let timeout: TimeInterval
    private let quickFailureThreshold: TimeInterval
    private let killGrace: TimeInterval
    private let now: () -> Date

    init(
        locate: @escaping (Service) -> String? = LoginCommand.locate,
        terminalFallback: @escaping (Service) -> Bool = { LoginLauncher.openInTerminal($0) },
        timeout: TimeInterval = LoginLauncher.defaultTimeout,
        quickFailureThreshold: TimeInterval = LoginLauncher.defaultQuickFailureThreshold,
        killGrace: TimeInterval = LoginLauncher.defaultKillGrace,
        now: @escaping () -> Date = Date.init
    ) {
        self.locate = locate
        self.terminalFallback = terminalFallback
        self.timeout = max(0.05, timeout)
        self.quickFailureThreshold = max(0, quickFailureThreshold)
        self.killGrace = max(0.05, killGrace)
        self.now = now
    }

    static func terminalApplicationURL() -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: terminalBundleID)
    }

    /// 백그라운드 CLI 로그인 시작 결과.
    enum StartResult: Equatable, Sendable {
        /// 백그라운드 프로세스 시작됨(종료 시 `onCompleted` 호출).
        case started
        /// 프로세스 실행 실패 직후 터미널 폴백 열기에 성공함.
        case fellBackToTerminal
        /// 해당 CLI 실행 파일을 찾지 못함.
        case cliNotFound
        /// 실행 파일은 있으나 백그라운드 실행과 터미널 폴백 모두 실패함.
        case launchFailed

        /// 브라우저나 터미널이 열리는 정상 진행일 때만 팝오버를 닫고, 즉시 실패 안내는 열린 채 보여 준다.
        var closesPopover: Bool {
            switch self {
            case .started, .fellBackToTerminal: true
            case .cliNotFound, .launchFailed: false
            }
        }
    }

    /// 터미널 폴백 전환 결과.
    enum TerminalOpenResult: Equatable, Sendable {
        case opened
        case cliNotFound
        case failed

        /// 터미널 열기에 성공했을 때만 팝오버를 닫는다.
        var closesPopover: Bool {
            switch self {
            case .opened: true
            case .cliNotFound, .failed: false
            }
        }
    }

    /// 백그라운드 CLI 로그인 종료 결과.
    enum Completion: Equatable, Sendable {
        case succeeded
        case fellBackToTerminal
        case failed
        case timedOut
    }

    /// 백그라운드에서 CLI 로그인을 시작한다. 브라우저 로그인을 끝내 CLI가 종료 코드 0으로 끝나면 `.succeeded`를 전달한다.
    /// 시작(`process.run`)에 실패하면 터미널 폴백을 시도한다. 실행 파일 자체를 못 찾으면 `.cliNotFound`를 돌려준다.
    @discardableResult
    func start(_ service: Service, onCompleted: @escaping @MainActor (Completion) -> Void = { _ in }) -> StartResult {
        cancel(service)
        guard let executable = locate(service) else { return .cliNotFound }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = LoginCommand.arguments(for: service)
        process.environment = LoginCommand.cleanEnvironment()
        // 일부 CLI(claude·agy)는 브라우저 콜백과 동시에 stdin 입력도 함께 연다.
        // /dev/null을 주면 즉시 EOF를 받아 로그인을 취소할 수 있으므로 쓰기 파이프를 열어 둔다.
        let stdinPipe = Pipe()
        process.standardInput = stdinPipe
        // 토큰·OAuth 주소 등 민감 정보가 메모리나 로그에 남지 않도록 출력은 모두 버린다.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let session = Session(process: process, stdinPipe: stdinPipe, startedAt: now())
        bag.sessions[service] = session

        let sessionID = session.id
        process.terminationHandler = { [weak self] terminated in
            let status = terminated.terminationStatus
            Task { @MainActor [weak self] in
                self?.handleTermination(service: service, sessionID: sessionID, exitCode: status, onCompleted: onCompleted)
            }
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            try? stdinPipe.fileHandleForWriting.close()
            bag.sessions.removeValue(forKey: service)
            return terminalFallback(service) ? .fellBackToTerminal : .launchFailed
        }

        let limit = timeout
        session.timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard !Task.isCancelled else { return }
            self?.handleTimeout(service: service, sessionID: sessionID, onCompleted: onCompleted)
        }
        return .started
    }

    /// 진행 중인 백그라운드 로그인을 취소하고 터미널 폴백으로 전환한다.
    @discardableResult
    func switchToTerminal(_ service: Service) -> TerminalOpenResult {
        cancel(service)
        guard locate(service) != nil else { return .cliNotFound }
        return terminalFallback(service) ? .opened : .failed
    }

    func cancel(_ service: Service) {
        guard let session = bag.sessions.removeValue(forKey: service) else { return }
        terminate(session)
    }

    func cancelAll() {
        let sessions = bag.sessions.values
        bag.sessions.removeAll()
        for session in sessions {
            terminate(session)
        }
    }

    private func handleTermination(
        service: Service,
        sessionID: UUID,
        exitCode: Int32,
        onCompleted: @escaping @MainActor (Completion) -> Void
    ) {
        guard let session = bag.sessions[service], session.id == sessionID else { return }
        bag.sessions.removeValue(forKey: service)
        session.timeoutTask?.cancel()
        session.timeoutTask = nil
        try? session.stdinPipe.fileHandleForWriting.close()

        guard !session.cancelled else { return }
        if exitCode == 0 {
            onCompleted(.succeeded)
            return
        }
        let elapsed = now().timeIntervalSince(session.startedAt)
        if elapsed >= 0 && elapsed <= quickFailureThreshold {
            let opened = terminalFallback(service)
            onCompleted(opened ? .fellBackToTerminal : .failed)
            return
        }
        onCompleted(.failed)
    }

    private func handleTimeout(
        service: Service,
        sessionID: UUID,
        onCompleted: @escaping @MainActor (Completion) -> Void
    ) {
        guard let session = bag.sessions[service], session.id == sessionID else { return }
        bag.sessions.removeValue(forKey: service)
        terminate(session)
        onCompleted(.timedOut)
    }

    private func terminate(_ session: Session) {
        session.cancelled = true
        session.timeoutTask?.cancel()
        session.timeoutTask = nil
        session.process.terminationHandler = nil
        try? session.stdinPipe.fileHandleForWriting.close()
        guard session.process.isRunning else { return }
        let pid = session.process.processIdentifier
        session.process.terminate()
        let grace = killGrace
        let proc = session.process
        Task.detached {
            try? await Task.sleep(for: .seconds(grace))
            if proc.isRunning && pid > 0 {
                Darwin.kill(pid, SIGKILL)
            }
        }
    }

    /// 폴백용: 그 서비스의 로그인 명령을 담은 `.command` 파일을 만들어 터미널로 연다.
    @discardableResult
    static func openInTerminal(_ service: Service, onFailure: @escaping @MainActor () -> Void = { NSSound.beep() }) -> Bool {
        guard let executable = LoginCommand.locate(service) else { return false }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("QuotaMini-login", isDirectory: true)
        let file = dir.appendingPathComponent("\(service.rawValue)-login.command")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let script = LoginCommand.script(for: service, executable: executable)
            try Data(script.utf8).write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        } catch {
            return false
        }
        // `.command` 기본 연결 앱이 텍스트 편집기 등으로 바뀌어 있어도 터미널에서 실행한다.
        if let terminalURL = terminalApplicationURL() {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([file], withApplicationAt: terminalURL, configuration: config) { app, error in
                if app == nil || error != nil {
                    Task { @MainActor in onFailure() }
                }
            }
            return true
        }
        return NSWorkspace.shared.open(file)
    }
}
