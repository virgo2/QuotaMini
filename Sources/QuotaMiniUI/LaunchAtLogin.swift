import AppKit
import Foundation
import ServiceManagement

/// 로그인 항목 상태(`SMAppService.Status`를 시험하기 쉽게 옮김).
enum LoginItemState: Equatable, Sendable {
    case enabled, requiresApproval, notRegistered, notFound

    init(_ status: SMAppService.Status) {
        switch status {
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notRegistered: self = .notRegistered
        case .notFound: self = .notFound
        @unknown default: self = .notFound
        }
    }
}

/// 로그인 항목 등록 창구. 실제는 `SMAppService.mainApp`, 시험은 가짜.
@MainActor protocol LoginItemBackend {
    var state: LoginItemState { get }
    func register() throws
    func unregister() throws
}

@MainActor struct SystemLoginItem: LoginItemBackend {
    var state: LoginItemState { LoginItemState(SMAppService.mainApp.status) }
    func register() throws { try SMAppService.mainApp.register() }
    func unregister() throws { try SMAppService.mainApp.unregister() }
}

/// 팝오버의 `로그인 시 자동 실행` 줄에 보일 내용.
struct LaunchAtLoginPresentation: Equatable, Sendable {
    var isOn: Bool
    var isAvailable: Bool
    var note: String?
    var showsSettingsButton: Bool

    static let hidden = LaunchAtLoginPresentation(isOn: false, isAvailable: false, note: nil, showsSettingsButton: false)
}

/// `로그인 시 자동 실행` 토글의 동작. `.app` 묶음 밖(`.build/debug`)에서는 등록하지 않고 이유를 보여 준다.
@MainActor final class LaunchAtLogin {
    static var outsideBundleNote: String { UIL10n.string("login_item.outside_bundle") }
    static var approvalNote: String { UIL10n.string("login_item.approval_needed") }

    private let backend: LoginItemBackend
    private let isInsideAppBundle: Bool

    init(backend: LoginItemBackend = SystemLoginItem(), isInsideAppBundle: Bool = LaunchAtLogin.runningFromAppBundle()) {
        self.backend = backend
        self.isInsideAppBundle = isInsideAppBundle
    }

    static func runningFromAppBundle(_ bundle: Bundle = .main) -> Bool {
        bundle.bundleURL.pathExtension.lowercased() == "app" && bundle.bundleIdentifier != nil
    }

    /// 지금 상태를 다시 읽는다(사용자가 시스템 설정에서 바꿨을 수 있음).
    func presentation() -> LaunchAtLoginPresentation {
        guard isInsideAppBundle else {
            return LaunchAtLoginPresentation(isOn: false, isAvailable: false, note: Self.outsideBundleNote,
                                             showsSettingsButton: false)
        }
        switch backend.state {
        case .enabled:
            return LaunchAtLoginPresentation(isOn: true, isAvailable: true, note: nil, showsSettingsButton: false)
        case .requiresApproval:
            return LaunchAtLoginPresentation(isOn: true, isAvailable: true, note: Self.approvalNote,
                                             showsSettingsButton: true)
        case .notRegistered, .notFound:
            return LaunchAtLoginPresentation(isOn: false, isAvailable: true, note: nil, showsSettingsButton: false)
        }
    }

    /// 켜거나 끈 뒤의 상태를 돌려준다. 실패해도 앱은 계속 돌고, 짧은 이유만 보여 준다(오류 원문은 넣지 않음).
    @discardableResult
    func setEnabled(_ on: Bool) -> LaunchAtLoginPresentation {
        guard isInsideAppBundle else { return presentation() }
        do {
            if on {
                if backend.state != .enabled { try backend.register() }
            } else {
                if backend.state != .notRegistered { try backend.unregister() }
            }
        } catch {
            var failed = presentation()
            let key = on ? "login_item.register_failed" : "login_item.unregister_failed"
            failed.note = UIL10n.format(key, (error as NSError).code)
            return failed
        }
        return presentation()
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
