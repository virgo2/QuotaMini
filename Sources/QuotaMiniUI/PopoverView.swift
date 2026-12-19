import AppKit
import Observation
import QuotaCore
import SwiftUI

/// 팝오버와 메뉴바가 함께 보는 화면 상태.
@MainActor @Observable public final class QuotaModel {
    public var readings: [QuotaReading] = []
    /// 표시·조회할 활성 서비스 목록(항상 `Service.allCases` 순서, 최소 1개).
    public var enabledServices: [Service] = ServicePreferences.defaultServices
    public var lastUpdated: Date?
    public var isRefreshing = false
    /// 자동 갱신 간격(분). `RefreshPolicy.intervalChoices` 중 하나.
    public var intervalMinutes = RefreshPolicy.defaultMinutes
    /// `로그인 시 자동 실행` 줄의 표시(팝오버를 열 때마다 다시 읽음).
    var launchAtLogin = LaunchAtLoginPresentation.hidden
    public init() {}

    func reading(for service: Service) -> QuotaReading? {
        readings.first { $0.service == service }
    }
}

/// 클릭하면 뜨는 작은 창: 활성 서비스별 남은 양·초기화까지 남은 시간, 재승인, 표시 선택, 자동 갱신 간격, 로그인 자동 실행, 새로고침·종료.
struct PopoverView: View {
    let model: QuotaModel
    let onRefresh: () -> Void
    let onQuit: () -> Void
    var onSetInterval: (Int) -> Void = { _ in }
    var onLogin: (Service) -> Void = { _ in }
    var onSetServiceEnabled: (Service, Bool) -> Void = { _, _ in }
    var onSetLaunchAtLogin: (Bool) -> Void = { _ in }
    var onOpenLoginItemSettings: () -> Void = {}

    var body: some View {
        // 초기화까지 남은 시간 문구가 열려 있는 동안에도 맞도록 30초마다 다시 그린다.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            VStack(alignment: .leading, spacing: 10) {
                ForEach(model.enabledServices, id: \.self) { service in
                    row(service, now: context.date)
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text(UIL10n.string("popover.show_services"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        ForEach(Service.allCases, id: \.self) { service in
                            serviceChip(service)
                        }
                    }
                }
                Picker(UIL10n.string("popover.auto_refresh"), selection: Binding(get: { model.intervalMinutes }, set: { onSetInterval($0) })) {
                    ForEach(RefreshPolicy.intervalChoices, id: \.self) {
                        Text(UIL10n.format("popover.interval_minutes", $0)).tag($0)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("interval")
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
                HStack {
                    Button(
                        model.isRefreshing ? UIL10n.string("popover.refreshing") : UIL10n.string("popover.refresh_now"),
                        action: onRefresh
                    )
                    .disabled(model.isRefreshing)
                    .accessibilityIdentifier("refresh")
                    Spacer()
                    Button(UIL10n.string("popover.quit"), action: onQuit)
                        .accessibilityIdentifier("quit")
                }
            }
            .padding(14)
            .frame(width: 280)
        }
    }

    private func row(_ service: Service, now: Date) -> some View {
        let status = model.reading(for: service)?.status
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            icon(service)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(service.displayName)
                    Spacer()
                    Text(status?.shortLabel ?? StatusBarRenderer.pendingLabel)
                        .monospacedDigit()
                        .fontWeight(.semibold)
                }
                Text(detail(status, now: now))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if case .needsLogin = status {
                    // 로그인 정보는 앱이 만지지 않는다. 그 CLI의 로그인 명령을 터미널에서 연다.
                    Button(UIL10n.string("popover.sign_in_again")) { onLogin(service) }
                        .controlSize(.small)
                        .accessibilityIdentifier("login-\(service.rawValue)")
                }
            }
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
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 8)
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
        }
        .buttonStyle(.plain)
        .disabled(isLastEnabled)
        .help(isLastEnabled ? UIL10n.string("popover.keep_one_service") : "")
        .accessibilityIdentifier("toggle-\(service.rawValue)")
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }

    @ViewBuilder private func icon(_ service: Service) -> some View {
        if let image = ServiceIcons.image(for: service) {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .frame(width: 15, height: 15)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
        }
    }

    private func detail(_ status: QuotaStatus?, now: Date) -> String {
        switch status {
        case let .ok(_, reset): QuotaFetcher.resetText(reset, now: now)
        case let .needsLogin(why): UIL10n.format("popover.status.needs_login", why)
        case let .failed(why): UIL10n.format("popover.status.failed", why)
        case nil: UIL10n.string("popover.status.checking")
        }
    }

    private var lastUpdatedText: String {
        guard let date = model.lastUpdated else { return UIL10n.string("popover.last_updated.none") }
        return UIL10n.format("popover.last_updated.at", date.formatted(date: .omitted, time: .shortened))
    }
}
