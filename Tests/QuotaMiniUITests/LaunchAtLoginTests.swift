import Foundation
import ServiceManagement
import Testing
@testable import QuotaMiniUI

/// 실제 로그인 항목은 건드리지 않고 가짜 창구로 상태 전이를 확인한다.
@MainActor @Suite struct LaunchAtLoginTests {
    final class FakeBackend: LoginItemBackend {
        var state: LoginItemState
        var registerError: Error?
        var unregisterError: Error?
        var registerCalls = 0
        var unregisterCalls = 0
        /// 등록하면 바뀔 상태(승인이 필요한 Mac 흉내)
        var stateAfterRegister: LoginItemState = .enabled

        init(_ state: LoginItemState) { self.state = state }

        func register() throws {
            registerCalls += 1
            if let registerError { throw registerError }
            state = stateAfterRegister
        }

        func unregister() throws {
            unregisterCalls += 1
            if let unregisterError { throw unregisterError }
            state = .notRegistered
        }
    }

    @Test func mapsSystemStatus() {
        #expect(LoginItemState(SMAppService.Status.enabled) == .enabled)
        #expect(LoginItemState(SMAppService.Status.requiresApproval) == .requiresApproval)
        #expect(LoginItemState(SMAppService.Status.notRegistered) == .notRegistered)
        #expect(LoginItemState(SMAppService.Status.notFound) == .notFound)
    }

    @Test func presentationPerState() {
        func p(_ s: LoginItemState) -> LaunchAtLoginPresentation {
            LaunchAtLogin(backend: FakeBackend(s), isInsideAppBundle: true).presentation()
        }
        #expect(p(.enabled) == .init(isOn: true, isAvailable: true, note: nil, showsSettingsButton: false))
        #expect(p(.requiresApproval) == .init(isOn: true, isAvailable: true, note: LaunchAtLogin.approvalNote,
                                               showsSettingsButton: true))
        #expect(p(.notRegistered) == .init(isOn: false, isAvailable: true, note: nil, showsSettingsButton: false))
        #expect(p(.notFound) == .init(isOn: false, isAvailable: true, note: nil, showsSettingsButton: false))
    }

    /// `.build/debug`처럼 `.app` 밖이면 등록을 시도하지 않고 이유를 보여 준다.
    @Test func outsideAppBundleNeverRegisters() {
        let fake = FakeBackend(.notRegistered)
        let launch = LaunchAtLogin(backend: fake, isInsideAppBundle: false)
        let p = launch.setEnabled(true)
        #expect(fake.registerCalls == 0)
        #expect(p == .init(isOn: false, isAvailable: false, note: LaunchAtLogin.outsideBundleNote,
                           showsSettingsButton: false))
    }

    @Test func turnOnAndOff() {
        let fake = FakeBackend(.notRegistered)
        let launch = LaunchAtLogin(backend: fake, isInsideAppBundle: true)
        #expect(launch.setEnabled(true).isOn)
        #expect(fake.registerCalls == 1)
        #expect(launch.setEnabled(true).isOn)
        #expect(fake.registerCalls == 1, "이미 켜져 있으면 다시 등록하지 않음")
        #expect(!launch.setEnabled(false).isOn)
        #expect(fake.unregisterCalls == 1)
        #expect(!launch.setEnabled(false).isOn)
        #expect(fake.unregisterCalls == 1, "이미 꺼져 있으면 다시 해제하지 않음")
    }

    @Test func requiresApprovalAfterRegisterShowsSettingsButton() {
        let fake = FakeBackend(.notRegistered)
        fake.stateAfterRegister = .requiresApproval
        let p = LaunchAtLogin(backend: fake, isInsideAppBundle: true).setEnabled(true)
        #expect(p.isOn && p.showsSettingsButton)
        #expect(p.note == LaunchAtLogin.approvalNote)
    }

    @Test func failuresShowShortReasonAndClearOnSuccess() {
        let fake = FakeBackend(.notRegistered)
        fake.registerError = NSError(domain: "SMAppServiceErrorDomain", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "secret-looking detail /Users/x",
        ])
        let launch = LaunchAtLogin(backend: fake, isInsideAppBundle: true)
        let failed = launch.setEnabled(true)
        #expect(!failed.isOn)
        #expect(failed.note == UIL10n.format("login_item.register_failed", 1))
        #expect(failed.note?.contains("secret") == false, "오류 원문은 넣지 않음")

        fake.registerError = nil
        let ok = launch.setEnabled(true)
        #expect(ok.isOn)
        #expect(ok.note == nil)

        fake.unregisterError = NSError(domain: "SMAppServiceErrorDomain", code: 22)
        let stillOn = launch.setEnabled(false)
        #expect(stillOn.isOn)
        #expect(stillOn.note == UIL10n.format("login_item.unregister_failed", 22))
    }

    @Test func reopeningShowsCurrentStateAfterLoginItemFailure() {
        let fake = FakeBackend(.notRegistered)
        let launch = LaunchAtLogin(backend: fake, isInsideAppBundle: true)
        fake.registerError = NSError(domain: "SMAppServiceErrorDomain", code: 1)
        #expect(launch.setEnabled(true).note == UIL10n.format("login_item.register_failed", 1))

        fake.state = .enabled  // 사용자가 시스템 설정에서 직접 허용
        let reopened = launch.presentation()
        #expect(reopened.isOn)
        #expect(reopened.note == nil)

        fake.state = .requiresApproval
        fake.unregisterError = NSError(domain: "SMAppServiceErrorDomain", code: 22)
        #expect(launch.setEnabled(false).note == UIL10n.format("login_item.unregister_failed", 22))
        let awaitingApproval = launch.presentation()
        #expect(awaitingApproval.showsSettingsButton)
        #expect(awaitingApproval.note == LaunchAtLogin.approvalNote)
    }

    @Test(arguments: ["app", "APP", "App"])
    func bundleDetection(pathExtension: String) throws {
        // 묶음 밖 실행 파일이 든 폴더(`.build/debug` 흉내)는 `.app`이 아니다.
        let plainDir = try #require(Bundle(url: FileManager.default.temporaryDirectory))
        #expect(!LaunchAtLogin.runningFromAppBundle(plainDir))
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-bundle-test-\(UUID().uuidString)/Fake.\(pathExtension)/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent().deletingLastPathComponent()) }
        let plist = ["CFBundleIdentifier": "com.example.fake", "CFBundlePackageType": "APPL"]
        try (plist as NSDictionary).write(to: dir.appendingPathComponent("Info.plist"))
        let bundle = try #require(Bundle(url: dir.deletingLastPathComponent()))
        #expect(LaunchAtLogin.runningFromAppBundle(bundle))
    }
}
