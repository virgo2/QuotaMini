import AppKit
import Observation
import QuotaCore
import SwiftUI

/// 팝오버와 메뉴바가 함께 보는 화면 상태.
@MainActor @Observable public final class QuotaModel {
    public var readings: [QuotaReading] = []
    /// 표시·조회할 활성 서비스 목록(항상 `Service.allCases` 순서, 최소 1개).
    public var enabledServices: [Service] = ServicePreferences.defaultServices
    /// 메뉴바·팝오버의 %를 남은 양과 사용량 중 무엇으로 보일지.
    public var usageDisplay = UsageDisplay.remaining
    /// 메뉴바 아이콘 표시 방식(기본 가로 1줄 또는 초미니 스택).
    public var menuBarStyle = MenuBarStyle.standard
    public var lastUpdated: Date?
    public var isRefreshing = false
    /// 서비스별 자동 갱신 간격(분). 기본: Codex 2 · Claude 5 · Antigravity 2.
    public var intervalMinutesByService: [Service: Int] = RefreshPolicy.defaultIntervals
    /// 일시 오류로 직전 정상 값을 유지 중인 서비스의 오류 사유.
    public var staleFailures: [Service: String] = [:]
    /// 서비스별 브라우저 로그인 진행·오류 상태(평상시에는 딕셔너리에 넣지 않는다).
    public enum LoginState: Equatable, Sendable {
        case signingIn
        case failed
        case cliNotFound
    }
    /// 서비스별 브라우저 로그인 진행·실패·CLI 미설치 상태.
    public var loginStates: [Service: LoginState] = [:]
    /// `로그인 시 자동 실행` 줄의 표시(팝오버를 열 때마다 다시 읽음).
    var launchAtLogin = LaunchAtLoginPresentation.hidden
    public init() {}

    func reading(for service: Service) -> QuotaReading? {
        readings.first { $0.service == service }
    }

    public func intervalMinutes(for service: Service) -> Int {
        intervalMinutesByService[service] ?? RefreshPolicy.defaultMinutes(for: service)
    }
}

/// 클릭하면 뜨는 작은 창: 활성 서비스별 남은 양·초기화까지 남은 시간, 재승인, 남은 양·사용량 전환, 표시 선택, 메뉴바 표시 방식, 서비스별 자동 갱신 간격, 로그인 자동 실행, 새로고침·종료, 앱 버전.
struct PopoverView: View {
    @Environment(\.colorScheme) private var colorScheme
    let model: QuotaModel
    let onRefresh: () -> Void
    let onQuit: () -> Void
    var onSetInterval: (Service, Int) -> Void = { _, _ in }
    var onLogin: (Service) -> Void = { _ in }
    var onCancelLogin: (Service) -> Void = { _ in }
    var onOpenLoginInTerminal: (Service) -> Void = { _ in }
    var onSetUsageDisplay: (UsageDisplay) -> Void = { _ in }
    var onSetMenuBarStyle: (MenuBarStyle) -> Void = { _ in }
    var onSetServiceEnabled: (Service, Bool) -> Void = { _, _ in }
    var onSetLaunchAtLogin: (Bool) -> Void = { _ in }
    var onOpenLoginItemSettings: () -> Void = {}
    /// 맨 아래에 작게 보여 줄 앱 버전(`v1.2.3`). `.app` 밖에서 실행해 버전을 모르면 nil이고 표시하지 않는다.
    var versionText: String?

    var body: some View {
        // 초기화까지 남은 시간 및 직전 값 경과 문구가 열려 있는 동안에도 맞도록 30초마다 다시 그린다.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 10) {
                ForEach(model.enabledServices, id: \.self) { service in
                    row(service, now: context.date)
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(UIL10n.string("popover.usage_display"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    usageDisplayControl
                    Text(UIL10n.string("popover.show_services"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    HStack(spacing: 6) {
                        ForEach(Service.allCases, id: \.self) { service in
                            serviceChip(service)
                        }
                    }
                    Text(UIL10n.string("popover.menubar_style"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    menuBarStyleControl
                    Text(UIL10n.string("popover.auto_refresh_minutes"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    HStack(spacing: 6) {
                        ForEach(Service.allCases, id: \.self) { service in
                            intervalControl(service)
                        }
                    }
                }
                Toggle(UIL10n.string("popover.launch_at_login"), isOn: Binding(
                    get: { model.launchAtLogin.isOn }, set: { onSetLaunchAtLogin($0) }))
                    .disabled(!model.launchAtLogin.isAvailable)
                    .accessibilityIdentifier("launchAtLogin")
                if let note = model.launchAtLogin.note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("launchAtLoginNote")
                }
                if model.launchAtLogin.showsSettingsButton {
                    Button(UIL10n.string("popover.open_login_items"), action: onOpenLoginItemSettings)
                        .controlSize(.small)
                        .accessibilityIdentifier("openLoginItemSettings")
                }
                Text(lastUpdatedText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("lastUpdated")
                HStack(alignment: .bottom, spacing: 8) {
                    Button(
                        model.isRefreshing ? UIL10n.string("popover.refreshing") : UIL10n.string("popover.refresh_now"),
                        action: onRefresh
                    )
                    .disabled(model.isRefreshing)
                    .accessibilityIdentifier("refresh")
                    Spacer()
                    if let versionText {
                        Text(versionText)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("version")
                    }
                    Button(UIL10n.string("popover.quit"), action: onQuit)
                        .accessibilityIdentifier("quit")
                }
            }
            .padding(14)
            .frame(width: 300)
        }
    }

    static func showsLoginControls(status: QuotaStatus?, loginState: QuotaModel.LoginState?) -> Bool {
        switch status {
        case .ok: false
        case .needsLogin: true
        case .failed, nil: loginState != nil
        }
    }

    private func row(_ service: Service, now: Date) -> some View {
        let reading = model.reading(for: service)
        let status = reading?.status
        let loginState = model.loginStates[service]
        let showsLoginControls = Self.showsLoginControls(status: status, loginState: loginState)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            icon(service)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(service.displayName)
                    Spacer()
                    Text(status?.label(as: model.usageDisplay) ?? StatusBarRenderer.pendingLabel)
                        .monospacedDigit()
                        .fontWeight(.semibold)
                }
                Text(detail(for: service, reading: reading, now: now))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if showsLoginControls {
                    // 로그인 정보는 앱이 만지지 않는다. 브라우저 직접 로그인을 기본으로 쓰고,
                    // 진행 중·실패·CLI 미설치 상태는 일시 조회 실패(-)로 바뀌어도 취소·복구 수단을 유지한다.
                    loginControls(for: service, state: loginState)
                }
            }
        }
    }

    @ViewBuilder private func loginControls(for service: Service, state: QuotaModel.LoginState?) -> some View {
        switch state {
        case .signingIn:
            VStack(alignment: .leading, spacing: 4) {
                Text(UIL10n.string("popover.signing_in_browser"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Button(UIL10n.string("popover.open_in_terminal")) { onOpenLoginInTerminal(service) }
                        .controlSize(.small)
                        .accessibilityIdentifier("login-terminal-\(service.rawValue)")
                    Button(UIL10n.string("popover.cancel")) { onCancelLogin(service) }
                        .controlSize(.small)
                        .accessibilityIdentifier("login-cancel-\(service.rawValue)")
                }
            }
        case .failed:
            VStack(alignment: .leading, spacing: 4) {
                Text(UIL10n.string("popover.login_failed_note"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Button(UIL10n.string("popover.sign_in_again")) { onLogin(service) }
                        .controlSize(.small)
                        .accessibilityIdentifier("login-\(service.rawValue)")
                    Button(UIL10n.string("popover.open_in_terminal")) { onOpenLoginInTerminal(service) }
                        .controlSize(.small)
                        .accessibilityIdentifier("login-terminal-\(service.rawValue)")
                }
            }
        case .cliNotFound:
            VStack(alignment: .leading, spacing: 4) {
                Text(UIL10n.string("popover.login_cli_not_found"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(UIL10n.string("popover.sign_in_again")) { onLogin(service) }
                    .controlSize(.small)
                    .accessibilityIdentifier("login-\(service.rawValue)")
            }
        case nil:
            Button(UIL10n.string("popover.sign_in_again")) { onLogin(service) }
                .controlSize(.small)
                .accessibilityIdentifier("login-\(service.rawValue)")
        }
    }

    private func serviceChip(_ service: Service) -> some View {
        let isOn = model.enabledServices.contains(service)
        let isLastEnabled = isOn && model.enabledServices.count <= 1
        let activeTint = Color(nsColor: .controlAccentColor)
        return Button {
            onSetServiceEnabled(service, !isOn)
        } label: {
            HStack(spacing: 3) {
                if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                }
                Text(service.displayName)
                    .font(.caption)
                    .fontWeight(isOn ? .medium : .regular)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .foregroundStyle(isOn ? Color.primary : Color.secondary)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isOn ? activeTint.opacity(isLastEnabled ? 0.14 : 0.18) : Color.secondary.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isOn ? activeTint.opacity(isLastEnabled ? 0.40 : 0.55) : Color.secondary.opacity(0.22), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isLastEnabled)
        .help(isLastEnabled ? UIL10n.string("popover.keep_one_service") : "")
        .accessibilityIdentifier("toggle-\(service.rawValue)")
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }

    /// 남은 양 ↔ 사용량 전환. 메뉴바 숫자도 함께 바뀐다.
    private var usageDisplayControl: some View {
        segments {
            ForEach(UsageDisplay.allCases, id: \.self) { display in
                let title = switch display {
                case .remaining: UIL10n.string("popover.usage_display.remaining")
                case .used: UIL10n.string("popover.usage_display.used")
                }
                segment(title, font: .caption, isSelected: model.usageDisplay == display) {
                    onSetUsageDisplay(display)
                }
                .accessibilityIdentifier("usageDisplay-\(display.rawValue)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usageDisplay")
    }

    /// 메뉴바 표시 방식(기본 가로 1줄 ↔ 초미니 3색 도트 스택) 전환. 도식 아이콘으로 모양을 바로 보여 준다.
    private var menuBarStyleControl: some View {
        segments {
            ForEach(MenuBarStyle.allCases, id: \.self) { style in
                menuBarStyleSegment(style)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("menuBarStyle")
    }

    private func menuBarStyleSegment(_ style: MenuBarStyle) -> some View {
        let isSelected = model.menuBarStyle == style
        let activeTint = Color(nsColor: .controlAccentColor)
        let title = switch style {
        case .standard: UIL10n.string("popover.menubar_style.standard")
        case .compact: UIL10n.string("popover.menubar_style.compact")
        }
        let isDark = colorScheme == .dark
        return Button {
            onSetMenuBarStyle(style)
        } label: {
            HStack(spacing: 5) {
                switch style {
                case .standard:
                    HStack(spacing: 2) {
                        ForEach(0..<3, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 1, style: .continuous)
                                .fill(Color.secondary.opacity(isSelected ? 0.85 : 0.6))
                                .frame(width: 5, height: 3)
                        }
                    }
                    .accessibilityHidden(true)
                case .compact:
                    VStack(spacing: 1.5) {
                        ForEach(Service.allCases, id: \.self) { service in
                            Circle()
                                .fill(Color(nsColor: StatusBarRenderer.compactBrandColor(for: service, isDark: isDark)))
                                .frame(width: 3.5, height: 3.5)
                        }
                    }
                    .accessibilityHidden(true)
                }
                Text(title)
                    .font(.caption)
                    .fontWeight(isSelected ? .semibold : .regular)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(isSelected ? activeTint.opacity(0.22) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(isSelected ? activeTint.opacity(0.45) : Color.clear, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("menuBarStyle-\(style.rawValue)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func intervalControl(_ service: Service) -> some View {
        let isOn = model.enabledServices.contains(service)
        let selected = model.intervalMinutes(for: service)
        return segments {
            ForEach(RefreshPolicy.intervalChoices, id: \.self) { minutes in
                segment("\(minutes)", font: .caption2.monospacedDigit(), isSelected: selected == minutes) {
                    onSetInterval(service, minutes)
                }
                .accessibilityIdentifier("interval-\(service.rawValue)-\(minutes)")
                .accessibilityLabel("\(service.displayName) \(UIL10n.format("popover.interval_minutes", minutes))")
            }
        }
        .disabled(!isOn)
        .opacity(isOn ? 1 : 0.4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("interval-\(service.rawValue)")
    }

    /// 여러 칸 중 하나를 고르는 버튼 묶음의 틀.
    private func segments(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 1, content: content)
            .padding(1.5)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.secondary.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
            )
    }

    /// 버튼 묶음의 한 칸. 글자뿐 아니라 칸 전체가 눌린다.
    private func segment(
        _ title: String, font: Font, isSelected: Bool, action: @escaping () -> Void
    ) -> some View {
        let activeTint = Color(nsColor: .controlAccentColor)
        return Button(action: action) {
            Text(title)
                .font(font)
                .fontWeight(isSelected ? .semibold : .regular)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isSelected ? activeTint.opacity(0.22) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(isSelected ? activeTint.opacity(0.45) : Color.clear, lineWidth: 0.75)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    @ViewBuilder private func icon(_ service: Service) -> some View {
        if let image = ServiceIcons.image(for: service) {
            let scaled = 15 * ServiceIcons.opticalScale(for: service)
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .frame(width: scaled, height: scaled)
                .frame(width: 15, height: 15)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
        }
    }

    private func detail(for service: Service, reading: QuotaReading?, now: Date) -> String {
        guard let reading else { return UIL10n.string("popover.status.checking") }
        switch reading.status {
        case let .ok(_, reset):
            if let staleReason = model.staleFailures[service] {
                let elapsedMinutes = max(0, Int(now.timeIntervalSince(reading.fetchedAt) / 60))
                return elapsedMinutes < 1
                    ? UIL10n.format("popover.status.stale_recent", staleReason)
                    : UIL10n.format("popover.status.stale_minutes", staleReason, elapsedMinutes)
            }
            return QuotaFetcher.resetText(reset, now: now)
        case let .needsLogin(why): return UIL10n.format("popover.status.needs_login", why)
        case let .failed(why): return UIL10n.format("popover.status.failed", why)
        }
    }

    private var lastUpdatedText: String {
        guard let date = model.lastUpdated else { return UIL10n.string("popover.last_updated.none") }
        return UIL10n.format("popover.last_updated.at", date.formatted(date: .omitted, time: .shortened))
    }
}
