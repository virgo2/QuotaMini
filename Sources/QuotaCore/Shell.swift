import Darwin
import Foundation

/// 외부 명령을 시간 제한을 두고 실행한다. 표준입력은 닫고, 출력 크기를 제한한다.
enum Shell {
    struct Result: Sendable {
        let exitCode: Int32
        let stdout: Data
        /// 표준오류의 앞부분(`maxStderr`까지). 상태 판정에만 쓰고 화면·로그·오류 문구에 넣지 않는다.
        let stderr: Data

        init(exitCode: Int32, stdout: Data, stderr: Data = Data()) {
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    enum Failure: Error, Equatable { case notFound, timedOut, launchFailed }

    /// - Parameter maxStderr: 0이면 표준오류를 버린다. 0보다 크면 그만큼만 담고 나머지는 읽어서 버린다.
    ///   끝을 판단할 때는 표준출력만 본다(표준오류는 자식이 끝난 뒤 남은 것만 마저 읽는다).
    static func run(
        _ executable: String,
        _ arguments: [String],
        environment: [String: String] = [:],
        unsetEnvironment: Set<String> = [],
        currentDirectory: URL? = nil,
        timeout: TimeInterval = 30,
        maxOutput: Int = 1 << 20,
        maxStderr: Int = 0
    ) async throws -> Result {
        guard isExecutableRegularFile(atPath: executable) else { throw Failure.notFound }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        for key in unsetEnvironment { env.removeValue(forKey: key) }
        for (k, v) in environment { env[k] = v }
        process.environment = env
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        process.standardInput = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        let err: Pipe? = maxStderr > 0 ? Pipe() : nil
        if let err {
            process.standardError = err
        } else {
            process.standardError = FileHandle.nullDevice
        }

        return try await withCheckedThrowingContinuation { cont in
            let runner = ProcessRunner(
                process: process,
                readHandle: out.fileHandleForReading,
                errHandle: err?.fileHandleForReading,
                continuation: cont,
                timeout: max(0, timeout),
                maxOutput: max(0, maxOutput),
                maxStderr: max(0, maxStderr)
            )
            runner.start(writeHandles: [out.fileHandleForWriting] + (err.map { [$0.fileHandleForWriting] } ?? []))
        }
    }

    /// 단일 직렬 큐에서 파이프 출력 읽기·종료·시간 제한을 순서대로 처리한다.
    private final class ProcessRunner: @unchecked Sendable {
        private let queue = DispatchQueue(label: "QuotaMini.Shell.runner")
        private let process: Process
        private let readHandle: FileHandle
        private let errHandle: FileHandle?
        private let continuation: CheckedContinuation<Result, Error>
        private let timeout: TimeInterval
        private let maxOutput: Int
        private let maxStderr: Int

        private var buffer = Data()
        private var errBuffer = Data()
        private var readSource: DispatchSourceRead?
        private var errSource: DispatchSourceRead?
        private var errFD: Int32 = -1
        private var timeoutItem: DispatchWorkItem?
        private var killItem: DispatchWorkItem?
        private var graceItem: DispatchWorkItem?
        /// 자식이 끝난 뒤 EOF를 기다리는 시간. 손자 프로세스가 stdout을 쥐고 있어도 이만큼만 기다린다.
        private static let eofGrace: TimeInterval = 1.0
        private var eof = false
        private var terminated = false
        private var exitCode: Int32 = 0
        private var done = false

        init(
            process: Process,
            readHandle: FileHandle,
            errHandle: FileHandle?,
            continuation: CheckedContinuation<Result, Error>,
            timeout: TimeInterval,
            maxOutput: Int,
            maxStderr: Int
        ) {
            self.process = process
            self.readHandle = readHandle
            self.errHandle = errHandle
            self.continuation = continuation
            self.timeout = timeout
            self.maxOutput = maxOutput
            self.maxStderr = maxStderr
        }

        private static func setNonBlocking(_ fd: Int32) {
            let flags = fcntl(fd, F_GETFL)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
        }

        func start(writeHandles: [FileHandle]) {
            let readFD = readHandle.fileDescriptor
            Self.setNonBlocking(readFD)

            let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: queue)
            source.setEventHandler { [self] in
                readChunk(fd: readFD)
            }
            let handleToClose = readHandle
            source.setCancelHandler {
                try? handleToClose.close()
            }
            readSource = source

            if let errHandle {
                let fd = errHandle.fileDescriptor
                Self.setNonBlocking(fd)
                errFD = fd
                let errSrc = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                errSrc.setEventHandler { [self] in
                    readStderr(fd: fd)
                }
                errSrc.setCancelHandler {
                    try? errHandle.close()
                }
                errSource = errSrc
            }

            process.terminationHandler = { [self] p in
                let code = p.terminationStatus
                queue.async { [self] in
                    process.terminationHandler = nil
                    terminated = true
                    exitCode = code
                    killItem?.cancel()
                    killItem = nil
                    tryComplete()
                    if !done { scheduleGrace() }
                }
            }

            source.resume()
            errSource?.resume()

            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                for handle in writeHandles { try? handle.close() }
                queue.async { [self] in
                    finish(.failure(Failure.launchFailed))
                }
                return
            }

            queue.async { [self] in
                guard !done else { return }
                let timer = DispatchWorkItem { [self] in
                    onTimeout()
                }
                timeoutItem = timer
                queue.asyncAfter(deadline: .now() + timeout, execute: timer)
            }
        }

        /// 한 번 읽어 버퍼에 붙인다(`limit`을 넘는 부분은 버림). `read`의 반환값을 그대로 돌려준다.
        private static func readOnce(fd: Int32, into buffer: inout Data, limit: Int) -> Int {
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                let remaining = limit - buffer.count
                if remaining > 0 {
                    buffer.append(contentsOf: buf[0..<min(n, remaining)])
                }
            }
            return n
        }

        private func readOnce(fd: Int32) -> Int {
            Self.readOnce(fd: fd, into: &buffer, limit: maxOutput)
        }

        /// 표준오류는 계속 비워 둔다(자식이 파이프가 차서 멈추지 않게). 끝 판단에는 쓰지 않는다.
        private func readStderr(fd: Int32) {
            guard !done else { return }
            let n = Self.readOnce(fd: fd, into: &errBuffer, limit: maxStderr)
            if n > 0 { return }
            if n < 0 {
                let e = errno
                if e == EAGAIN || e == EINTR { return }
            }
            cancelErrSource()
        }

        /// 자식이 끝난 뒤 파이프에 남은 표준오류를 막힘 없이 마저 읽는다.
        private func drainStderr() {
            guard errSource != nil, errFD >= 0 else { return }
            for _ in 0..<64 {
                if Self.readOnce(fd: errFD, into: &errBuffer, limit: maxStderr) <= 0 { break }
            }
        }

        private func readChunk(fd: Int32) {
            guard !done, !eof else { return }
            let n = readOnce(fd: fd)
            if n > 0 {
                return
            } else if n == 0 {
                eof = true
                cancelReadSource()
                tryComplete()
            } else {
                let err = errno
                if err == EAGAIN || err == EINTR { return }
                eof = true
                cancelReadSource()
                tryComplete()
            }
        }

        private func tryComplete() {
            guard !done, eof, terminated else { return }
            succeed()
        }

        /// 정상 결과로 끝낸다. 자식은 이미 끝났으므로 표준오류는 지금 남은 것만 읽는다.
        private func succeed() {
            drainStderr()
            finish(.success(Result(exitCode: exitCode, stdout: buffer, stderr: errBuffer)))
        }

        /// 자식은 끝났지만 EOF가 오지 않을 때(손자 프로세스가 파이프를 쥠) 유예 뒤 받은 출력으로 끝낸다.
        private func scheduleGrace() {
            guard graceItem == nil else { return }
            let item = DispatchWorkItem { [self] in
                graceItem = nil
                finishWithAvailableOutput()
            }
            graceItem = item
            queue.asyncAfter(deadline: .now() + Self.eofGrace, execute: item)
        }

        /// 파이프에 지금 남아 있는 출력을 막힘 없이 마저 읽고 정상 결과로 끝낸다.
        private func finishWithAvailableOutput() {
            guard !done, terminated else { return }
            if readSource != nil, !eof {
                let fd = readHandle.fileDescriptor
                // 손자가 계속 쓰는 경우에도 끝나도록 읽는 횟수를 제한한다.
                for _ in 0..<64 {
                    if readOnce(fd: fd) <= 0 { break }
                }
            }
            succeed()
        }

        private func onTimeout() {
            guard !done else { return }
            // 자식은 이미 끝났고 EOF만 기다리던 중이면 시간 초과가 아니라 받은 출력으로 끝낸다.
            if terminated {
                finishWithAvailableOutput()
                return
            }
            if process.isRunning {
                let pid = process.processIdentifier
                process.terminate()
                let killWork = DispatchWorkItem { [self] in
                    if !terminated && process.isRunning && pid > 0 {
                        Darwin.kill(pid, SIGKILL)
                    }
                    killItem = nil
                }
                killItem = killWork
                queue.asyncAfter(deadline: .now() + 2, execute: killWork)
            }
            finish(.failure(Failure.timedOut))
        }

        private func cancelReadSource() {
            guard let source = readSource else { return }
            readSource = nil
            source.setEventHandler(handler: nil)
            source.cancel()
        }

        private func cancelErrSource() {
            guard let source = errSource else { return }
            errSource = nil
            source.setEventHandler(handler: nil)
            source.cancel()
        }

        private func finish(_ result: Swift.Result<Result, Error>) {
            guard !done else { return }
            done = true
            timeoutItem?.cancel()
            timeoutItem = nil
            graceItem?.cancel()
            graceItem = nil
            cancelReadSource()
            cancelErrSource()
            buffer.removeAll(keepingCapacity: false)
            errBuffer.removeAll(keepingCapacity: false)
            continuation.resume(with: result)
        }
    }

    /// 폴더를 제외한 실행 가능 파일인지 확인한다(심볼릭 링크는 대상 기준).
    static func isExecutableRegularFile(atPath path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    /// `~/.local/bin`, Homebrew, PATH 순으로 CLI를 찾는다. 메뉴바 앱은 터미널 PATH를 물려받지 않기 때문.
    static func locate(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        dirs += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return dirs.map { "\($0)/\(name)" }.first { isExecutableRegularFile(atPath: $0) }
    }
}
