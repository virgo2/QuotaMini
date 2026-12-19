import AppKit
import QuotaCore

/// `다시 로그인` 버튼: 그 서비스의 로그인 명령을 담은 `.command` 파일을 만들어 터미널로 연다.
/// 파일은 사용자 임시 폴더의 고정 위치에 덮어써서 쌓이지 않는다. 로그인 정보 자체는 만지지 않는다.
@MainActor enum LoginLauncher {
    static let terminalBundleID = "com.apple.Terminal"

    static func terminalApplicationURL() -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: terminalBundleID)
    }

    static func open(_ service: Service, onFailure: @escaping @MainActor () -> Void = { NSSound.beep() }) -> Bool {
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
