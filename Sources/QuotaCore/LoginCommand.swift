import Foundation

/// 재승인(다시 로그인) 명령. 앱은 로그인 정보를 만지지 않고, 각 CLI의 로그인 명령을 터미널에서 실행하게만 한다.
public enum LoginCommand {
    static func toolName(for service: Service) -> String {
        switch service {
        case .codex: "codex"
        case .claude: "claude"
        case .antigravity: "agy"
        }
    }

    /// 각 CLI 도움말로 확인한 로그인 명령(2026-12-19: codex 0.179.0, claude 2.1.353, agy 1.6.1).
    public static func arguments(for service: Service) -> [String] {
        switch service {
        case .codex: ["login"]
        case .claude: ["auth", "login"]
        case .antigravity: ["login"]
        }
    }

    /// CLI의 절대 경로. 메뉴바 앱은 터미널 PATH를 물려받지 않아 `Shell.locate`로 찾는다.
    public static func locate(_ service: Service) -> String? {
        Shell.locate(toolName(for: service))
    }

    /// CLI를 원격 SSH·헤드리스·파일저장 모드로 오인하게 만드는 환경 변수를 제거하고 표준 PATH를 보강한다.
    public static func cleanEnvironment(
        from base: [String: String] = ProcessInfo.processInfo.environment,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [String: String] {
        var env = base
        for key in ["SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "BROWSER"] {
            env.removeValue(forKey: key)
        }
        let required = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let existing = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var merged: [String] = []
        for dir in existing + required where !dir.isEmpty && !merged.contains(dir) {
            merged.append(dir)
        }
        env["PATH"] = merged.joined(separator: ":")
        return env
    }

    /// 터미널 폴백에서 실행할 스크립트(`.command`). 경로·인자는 작은따옴표로 감싼다.
    public static func script(for service: Service, executable: String) -> String {
        script(for: service, executable: executable, bundle: CoreL10n.defaultBundle)
    }

    static func script(for service: Service, executable: String, bundle: Bundle) -> String {
        let command = ([executable] + arguments(for: service)).map(shellQuote).joined(separator: " ")
        let name = service.displayName
        let comment = CoreL10n.format("login.script.comment", bundle: bundle, name)
        let start = CoreL10n.format("login.script.start", bundle: bundle, name)
        let done = CoreL10n.string("login.script.done", bundle: bundle)
        return """
        #!/bin/zsh
        # \(comment)
        unset SSH_CONNECTION SSH_CLIENT SSH_TTY AGY_CLI_FORCE_FILE_TOKEN_STORAGE BROWSER
        echo \(shellQuote(start))
        \(command)
        echo
        echo \(shellQuote(done))

        """
    }

    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
