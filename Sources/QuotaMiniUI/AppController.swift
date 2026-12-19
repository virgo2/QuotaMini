import AppKit
import QuotaCore
import SwiftUI

/// 조회 실행·진행 중 요청 수 집계·간격/서비스 설정 저장·자동 갱신 예약을 조율한다.
/// 메뉴바(`NSStatusItem`)와 분리해 단위 시험에서 상태 전이를 직접 검증한다.
@MainActor final class RefreshCoordinator {
    let model: QuotaModel
    private let refresher: QuotaRefresher
    private let defaults: UserDefaults
    private let onModelChange: () -> Void
    private var lastAppliedSequence: UInt64 = 0
    private(set) var autoRefresher: AutoRefresher!
    /// 진행 중인 `refresh()` 요청 수. 마지막 요청이 끝날 때만 '새로고침 중'을 풀고 다음 자동 갱신을 잡는다.
    private(set) var pendingRefreshes = 0

    init(
        model: QuotaModel = QuotaModel(),
        refresher: QuotaRefresher = QuotaRefresher(),
        defaults: UserDefaults = .standard,
        center: NotificationCenter = NSWorkspace.shared.notificationCenter,
        wakeDelay: TimeInterval = RefreshPolicy.wakeDelay,
        onModelChange: @escaping () -> Void = {}
    ) {
        self.model = model
        self.refresher = refresher
        self.defaults = defaults
        self.onModelChange = onModelChange
        self.autoRefresher = AutoRefresher(center: center, wakeDelay: wakeDelay) { [weak self] in
            self?.refresh()
        }
        model.intervalMinutes = RefreshPolicy.sanitizedMinutes(defaults.object(forKey: RefreshPolicy.defaultsKey))
        model.enabledServices = ServicePreferences.sanitizedEnabledServices(
            defaults.object(forKey: ServicePreferences.defaultsKey)
        )
    }

    func start() {
        autoRefresher.start()
        onModelChange()
        refresh()
    }

    func stop() {
        autoRefresher.stop()
    }

    /// 현재 활성화된 서비스만 조회한다. 조회 중에 같은 집합으로 또 불러도 조회는 한 번만 일어난다(`QuotaRefresher`).
    func refresh() {
        refresh(services: model.enabledServices, isFull: true)
    }

    /// `isFull`이 거짓이면(새로 켠 서비스만 조회) 결과를 기존 값에 합치고 `마지막 갱신`과 다음 예약 기준 시각은 그대로 둔다.
    private func refresh(services: [Service], isFull: Bool) {
        autoRefresher.cancel()  // 새 조회가 시작됐으므로 정기·깨어남 예약을 모두 취소하고 끝나면 다시 잡는다
        pendingRefreshes += 1
        model.isRefreshing = true
        Task { [weak self, refresher] in
            let snapshot = await refresher.refreshSnapshot(services: services)
            self?.finishRefresh(snapshot: snapshot, isFull: isFull)
        }
    }

    private func finishRefresh(snapshot: QuotaRefresher.Snapshot, isFull: Bool) {
        pendingRefreshes -= 1
        applyIfNewer(snapshot, isFull: isFull)
        guard pendingRefreshes == 0 else { return }
        model.isRefreshing = false
        scheduleNextRefresh()
    }

    /// 같은 조회에 합류한 호출이나 뒤늦게 도착한 옛 결과는 화면을 다시 그리지 않는다.
    /// 결과에 든 서비스만 바꾸고 나머지 활성 서비스 값은 유지한다. 조회 도중 끈 서비스의 결과는 되살리지 않는다.
    func applyIfNewer(_ snapshot: QuotaRefresher.Snapshot, isFull: Bool = true) {
        guard snapshot.sequence > lastAppliedSequence else { return }
        lastAppliedSequence = snapshot.sequence
        let fresh = Dictionary(snapshot.readings.map { ($0.service, $0) }, uniquingKeysWith: { _, last in last })
        model.readings = model.enabledServices.compactMap { fresh[$0] ?? model.reading(for: $0) }
        if isFull || model.lastUpdated == nil { model.lastUpdated = snapshot.updatedAt }
        onModelChange()
    }

    private func scheduleNextRefresh() {
        autoRefresher.schedule(at: RefreshPolicy.nextRefresh(
            lastUpdated: model.lastUpdated, minutes: model.intervalMinutes, now: Date()))
    }

    func setInterval(minutes: Int) {
        guard RefreshPolicy.intervalChoices.contains(minutes) else { return }
        model.intervalMinutes = minutes
        defaults.set(minutes, forKey: RefreshPolicy.defaultsKey)
        // 조회 중이면 끝날 때 새 간격으로 잡힌다.
        if pendingRefreshes == 0 { scheduleNextRefresh() }
    }

    /// 서비스 표시를 켜거나 끈다(최소 1개 유지). 끈 서비스는 즉시 숨기고, 새로 켠 서비스는 즉시 `…`로 표시한 뒤 조회한다.
    func setService(_ service: Service, enabled: Bool) {
        let next = ServicePreferences.toggling(service, enabled: enabled, in: model.enabledServices)
        guard next != model.enabledServices else { return }
        let added = Set(next).subtracting(model.enabledServices)
        model.enabledServices = next
        defaults.set(ServicePreferences.encoded(next), forKey: ServicePreferences.defaultsKey)
        model.readings.removeAll { !next.contains($0.service) }
        onModelChange()
        if !added.isEmpty {
            // 이미 켜져 있던 서비스는 다시 조회하지 않는다(요청 제한 방지).
            refresh(services: Service.allCases.filter { added.contains($0) }, isFull: false)
        }
    }
}

/// 메뉴바 항목 1개와 팝오버를 관리한다.
@MainActor public final class AppController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var coordinator: RefreshCoordinator!
    private let launchAtLogin = LaunchAtLogin()
    /// 팝오버가 열린 동안 다른 앱·바탕화면 클릭을 감지해 닫는다.
    /// 메뉴바 앱은 팝오버를 열어도 활성 앱이 되지 못할 때가 있어 `.transient`만으로는 닫히지 않는다.
    private var outsideClickMonitor: Any?

    public init(refresher: QuotaRefresher = QuotaRefresher(), defaults: UserDefaults = .standard) {
        super.init()
        coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults) { [weak self] in
            self?.updateStatusImage()
        }
        coordinator.model.launchAtLogin = launchAtLogin.presentation()

        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        popover.behavior = .transient
        popover.delegate = self
        let hosting = NSHostingController(rootView: PopoverView(
            model: coordinator.model,
            onRefresh: { [weak self] in self?.refresh() },
            onQuit: { NSApp.terminate(nil) },
            onSetInterval: { [weak self] in self?.coordinator.setInterval(minutes: $0) },
            onLogin: { [weak self] in self?.login($0) },
            onSetServiceEnabled: { [weak self] in self?.coordinator.setService($0, enabled: $1) },
            onSetLaunchAtLogin: { [weak self] in self?.setLaunchAtLogin($0) },
            onOpenLoginItemSettings: { [weak self] in self?.openLoginItemSettings() }
        ))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting

        coordinator.start()
    }

    /// 현재 활성화된 서비스를 다시 조회한다. 조회 중에 또 불러도 조회는 한 번만 일어난다(`QuotaRefresher`).
    public func refresh() {
        coordinator.refresh()
    }

    private func setLaunchAtLogin(_ on: Bool) {
        coordinator.model.launchAtLogin = launchAtLogin.setEnabled(on)
    }

    private func openLoginItemSettings() {
        popover.performClose(nil)
        launchAtLogin.openSystemSettings()
    }

    private func login(_ service: Service) {
        popover.performClose(nil)
        if !LoginLauncher.open(service) { NSSound.beep() }
    }

    private func updateStatusImage() {
        guard let button = statusItem.button else { return }
        let items = StatusBarRenderer.items(
            from: coordinator.model.readings,
            enabledServices: coordinator.model.enabledServices
        )
        button.image = StatusBarRenderer.image(for: items, height: NSStatusBar.system.thickness)
        button.setAccessibilityLabel(StatusBarRenderer.accessibilityText(for: items))
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else if let button = statusItem.button {
            // 시스템 설정에서 바뀌었을 수 있어 열 때마다 다시 읽는다.
            coordinator.model.launchAtLogin = launchAtLogin.presentation()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate()
        }
    }

    private func startOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        // 전역 감시는 다른 앱으로 가는 마우스 클릭만 받는다(우리 메뉴바 항목·팝오버 클릭은 오지 않음). 손쉬운 사용 권한이 필요 없다.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.closePopoverIfShown() }
        }
    }

    private func stopOutsideClickMonitor() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
    }

    private func closePopoverIfShown() {
        if popover.isShown { popover.performClose(nil) }
    }
}

extension AppController: NSPopoverDelegate {
    public func popoverDidShow(_ notification: Notification) {
        startOutsideClickMonitor()
    }

    public func popoverDidClose(_ notification: Notification) {
        stopOutsideClickMonitor()
    }
}
