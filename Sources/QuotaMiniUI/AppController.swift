import AppKit
import QuotaCore
import SwiftUI

/// 조회 실행·진행 중 요청 수 집계·서비스별 간격/표시 설정 저장·429 백오프·직전 값 유지·자동 갱신 예약을 조율한다.
/// 메뉴바(`NSStatusItem`)와 분리해 단위 시험에서 상태 전이를 직접 검증한다.
@MainActor final class RefreshCoordinator {
    let model: QuotaModel
    private let refresher: QuotaRefresher
    private let defaults: UserDefaults
    /// 테스트에서 결정적인 시각 제어를 위해 교체할 수 있는 시계.
    var now: () -> Date = Date.init
    private let onModelChange: () -> Void
    private var lastAppliedSequence: UInt64 = 0
    private(set) var autoRefresher: AutoRefresher!
    /// 진행 중인 `refresh()` 요청 수. 마지막 요청이 끝날 때만 '새로고침 중'을 풀고 다음 자동 갱신을 잡는다.
    private(set) var pendingRefreshes = 0
    /// 서비스별 마지막 조회 완료 시각(개별 주기 계산 기준).
    private(set) var lastAttempted: [Service: Date] = [:]
    /// 서비스별 연속 HTTP 429 횟수.
    private(set) var consecutiveRateLimits: [Service: Int] = [:]
    /// 서비스별 HTTP 429 백오프 만료 시각.
    private(set) var backoffUntil: [Service: Date] = [:]
    /// 직전 정상 값을 유지 중인 서비스의 실제 실패 결과. 유지 기한이 지나면 이 값(`-`)으로 바꾼다.
    private var staleFallbacks: [Service: QuotaReading] = [:]
    /// 끈 서비스의 마지막 표시 상태. 429 백오프 중에 다시 켜면 조회하지 않고 이 상태를 되살린다.
    private var hiddenStates: [Service: HiddenState] = [:]
    private struct HiddenState {
        let reading: QuotaReading
        let staleFallback: QuotaReading?
        let staleReason: String?
    }
    /// 타이머가 예약 시각보다 조금 일찍 깨어나도 만기로 보는 허용 오차(초).
    private static let timerTolerance: TimeInterval = 1.0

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
        self.autoRefresher = AutoRefresher(
            center: center,
            wakeDelay: wakeDelay,
            action: { [weak self] in self?.refreshDueServices() },
            wakeAction: { [weak self] in self?.refreshAfterWake() }
        )
        autoRefresher.now = { [weak self] in self?.now() ?? Date() }
        model.intervalMinutesByService = RefreshPolicy.sanitizedIntervals(
            stored: defaults.object(forKey: RefreshPolicy.serviceIntervalsDefaultsKey),
            legacyStored: defaults.object(forKey: RefreshPolicy.defaultsKey)
        )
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

    /// 수동 새로고침 및 최초 조회: 현재 활성화된 모든 서비스를 백오프와 무관하게 조회한다.
    func refresh() {
        refresh(services: model.enabledServices, updatesLastUpdated: true)
    }

    /// 정기 자동 갱신 시 호출: 기한이 지난 직전 값을 `-`로 바꾸고, 주기가 도달했고 429 백오프가 지난 활성 서비스만 조회한다.
    func refreshDueServices() {
        let current = now()
        if expireStaleReadings(at: current) { onModelChange() }
        let due = dueServices(at: current)
        guard !due.isEmpty else {
            if pendingRefreshes == 0 { scheduleNextRefresh(at: current) }
            return
        }
        refresh(services: due, updatesLastUpdated: true)
    }

    /// 잠자기 복귀 시 호출: 429 백오프 중이거나 1분 안에 조회한 서비스는 건너뛰고 나머지 활성 서비스를 조회한다.
    func refreshAfterWake() {
        let current = now()
        if expireStaleReadings(at: current) { onModelChange() }
        let eligible = model.enabledServices.filter {
            !isBackedOff($0, at: current) && !wasAttemptedRecently($0, at: current)
        }
        guard !eligible.isEmpty else {
            if pendingRefreshes == 0 { scheduleNextRefresh(at: current) }
            return
        }
        refresh(services: eligible, updatesLastUpdated: true)
    }

    /// 지정 시점에 자동 갱신 대상(주기 도래 + 백오프 만료)인 활성 서비스 목록.
    func dueServices(at current: Date) -> [Service] {
        model.enabledServices.filter { service in
            nextRefreshDate(for: service, at: current) <= current.addingTimeInterval(Self.timerTolerance)
        }
    }

    /// 잠자기 복귀 때 다시 부르지 않을 만큼 최근에 조회했는지(시계가 뒤로 갔으면 최근으로 보지 않는다).
    func wasAttemptedRecently(_ service: Service, at current: Date) -> Bool {
        guard let last = lastAttempted[service] else { return false }
        let age = current.timeIntervalSince(last)
        return age >= 0 && age < RefreshPolicy.wakeMinimumAge
    }

    /// 직전 정상 값을 유지 중인 서비스의 유지 기한(유지 중이 아니면 nil).
    func staleExpiryDate(for service: Service) -> Date? {
        guard staleFallbacks[service] != nil,
              let kept = model.reading(for: service),
              case let .ok(_, resetsAt) = kept.status
        else { return nil }
        return RefreshPolicy.staleExpiry(fetchedAt: kept.fetchedAt, resetsAt: resetsAt)
    }

    func isBackedOff(_ service: Service, at current: Date) -> Bool {
        guard let until = backoffUntil[service] else { return false }
        let maxBackoff = current.addingTimeInterval(RefreshPolicy.rateLimitBackoffSteps.last ?? 15 * 60)
        return min(until, maxBackoff) > current
    }

    func nextRefreshDate(for service: Service, at current: Date) -> Date {
        RefreshPolicy.nextServiceRefresh(
            lastUpdated: lastAttempted[service],
            minutes: model.intervalMinutes(for: service),
            backoffUntil: backoffUntil[service],
            now: current
        )
    }

    /// `updatesLastUpdated`가 거짓이면(새로 켠 서비스만 보충 조회) 결과를 기존 값에 합치고 `마지막 갱신`은 그대로 둔다.
    private func refresh(services: [Service], updatesLastUpdated: Bool) {
        autoRefresher.cancel()  // 새 조회가 시작됐으므로 정기·깨어남 예약을 모두 취소하고 끝나면 다시 잡는다
        pendingRefreshes += 1
        model.isRefreshing = true
        Task { [weak self, refresher] in
            let snapshot = await refresher.refreshSnapshot(services: services) { [weak self] reading in
                await self?.showEarly(reading)
            }
            self?.finishRefresh(snapshot: snapshot, updatesLastUpdated: updatesLastUpdated)
        }
    }

    private func finishRefresh(snapshot: QuotaRefresher.Snapshot, updatesLastUpdated: Bool) {
        pendingRefreshes -= 1
        applyIfNewer(snapshot, updatesLastUpdated: updatesLastUpdated)
        guard pendingRefreshes == 0 else { return }
        model.isRefreshing = false
        scheduleNextRefresh(at: now())
    }

    /// 먼저 끝난 서비스의 결과를 나머지를 기다리지 않고 화면에 채운다.
    /// 표시만 바꾼다. 조회 시각·429 횟수·직전 값 유지는 뒤이어 오는 전체 결과(`applyIfNewer`)에서 한 번만 처리한다.
    func showEarly(_ reading: QuotaReading) {
        let service = reading.service
        guard model.enabledServices.contains(service) else { return }
        if case .failed = reading.status {
            // 보여 줄 값이 이미 있으면 유지할지 판단이 필요하므로 전체 결과에 맡긴다.
            guard model.reading(for: service) == nil else { return }
        } else {
            clearStale(service)
        }
        model.readings = model.enabledServices.compactMap { $0 == service ? reading : model.reading(for: $0) }
        onModelChange()
    }

    /// 같은 조회에 합류한 호출이나 뒤늦게 도착한 옛 결과는 화면을 다시 그리지 않는다.
    /// 결과에 든 서비스만 바꾸고 나머지 활성 서비스 값은 유지한다. 조회 도중 끈 서비스의 결과는 되살리지 않는다.
    /// 일시 실패(.failed) 시 최근 정상 값(.ok)이 유효 시간 이내면 메뉴바 값을 유지하고 팝오버에 지연 사유를 남긴다.
    func applyIfNewer(_ snapshot: QuotaRefresher.Snapshot, updatesLastUpdated: Bool = true) {
        guard snapshot.sequence > lastAppliedSequence else { return }
        lastAppliedSequence = snapshot.sequence
        let fresh = Dictionary(snapshot.readings.map { ($0.service, $0) }, uniquingKeysWith: { _, last in last })
        let referenceTime = snapshot.updatedAt

        var updatedReadings: [QuotaReading] = []
        for service in model.enabledServices {
            guard let incoming = fresh[service] else {
                if let existing = model.reading(for: service) { updatedReadings.append(existing) }
                continue
            }

            lastAttempted[service] = referenceTime
            updateBackoff(for: service, reading: incoming, at: referenceTime)

            switch incoming.status {
            case .ok, .needsLogin:
                clearStale(service)
                updatedReadings.append(incoming)
            case let .failed(reason):
                if let existing = model.reading(for: service),
                   case let .ok(_, resetsAt) = existing.status,
                   RefreshPolicy.canKeepStaleReading(
                       fetchedAt: existing.fetchedAt, resetsAt: resetsAt, now: referenceTime)
                {
                    keepStale(service, failure: incoming, reason: reason)
                    updatedReadings.append(existing)
                } else {
                    clearStale(service)
                    updatedReadings.append(incoming)
                }
            }
        }

        model.readings = updatedReadings
        // 이번 결과에 없는 서비스도 유지 기한이 지났으면 함께 `-`로 바꾼다.
        expireStaleReadings(at: referenceTime)
        if updatesLastUpdated || model.lastUpdated == nil { model.lastUpdated = snapshot.updatedAt }
        onModelChange()
    }

    private func keepStale(_ service: Service, failure: QuotaReading, reason: String) {
        staleFallbacks[service] = failure
        model.staleFailures[service] = reason
    }

    private func clearStale(_ service: Service) {
        staleFallbacks.removeValue(forKey: service)
        model.staleFailures.removeValue(forKey: service)
    }

    /// 유지 기한(20분 또는 창 초기화 시각)이 지났거나 시계가 뒤로 간 직전 값을 실제 실패 결과(`-`)로 바꾼다.
    /// 화면 갱신(`onModelChange`)은 부른 쪽이 한다. 바뀐 것이 있으면 참.
    @discardableResult
    private func expireStaleReadings(at current: Date) -> Bool {
        var changed = false
        for service in model.enabledServices {
            guard let failure = staleFallbacks[service] else { continue }
            guard let expiry = staleExpiryDate(for: service),
                  let kept = model.reading(for: service),
                  let index = model.readings.firstIndex(where: { $0.service == service })
            else {
                clearStale(service)
                continue
            }
            let isClockRolledBack = current < kept.fetchedAt
            guard isClockRolledBack || expiry <= current.addingTimeInterval(Self.timerTolerance) else { continue }
            model.readings[index] = failure
            clearStale(service)
            changed = true
        }
        return changed
    }

    private func updateBackoff(for service: Service, reading: QuotaReading, at referenceTime: Date) {
        if reading.isRateLimited {
            let nextCount = (consecutiveRateLimits[service] ?? 0) + 1
            consecutiveRateLimits[service] = nextCount
            let delay = RefreshPolicy.rateLimitBackoff(consecutiveCount: nextCount)
            backoffUntil[service] = referenceTime.addingTimeInterval(delay)
        } else if case .ok = reading.status {
            consecutiveRateLimits[service] = 0
            backoffUntil.removeValue(forKey: service)
        } else if case .needsLogin = reading.status {
            consecutiveRateLimits[service] = 0
            backoffUntil.removeValue(forKey: service)
        }
    }

    /// 다음 조회 시각과 직전 값 유지 기한 중 가장 이른 시각에 타이머를 건다.
    private func scheduleNextRefresh(at current: Date) {
        let refreshDates = model.enabledServices.map { nextRefreshDate(for: $0, at: current) }
        let expiryDates = model.enabledServices.compactMap { staleExpiryDate(for: $0) }
        guard let earliest = (refreshDates + expiryDates).min() else { return }
        autoRefresher.schedule(at: earliest)
    }

    /// 지정한 서비스의 자동 갱신 간격(분)을 바꾼다.
    func setInterval(for service: Service, minutes: Int) {
        guard RefreshPolicy.intervalChoices.contains(minutes) else { return }
        model.intervalMinutesByService[service] = minutes
        defaults.set(
            RefreshPolicy.encodedIntervals(model.intervalMinutesByService),
            forKey: RefreshPolicy.serviceIntervalsDefaultsKey
        )
        // 조회 중이면 끝날 때 새 간격으로 잡힌다.
        if pendingRefreshes == 0 { scheduleNextRefresh(at: now()) }
    }

    /// 서비스 표시를 켜거나 끈다(최소 1개 유지). 끈 서비스는 즉시 숨기고, 새로 켠 서비스는 즉시 `…`로 표시한 뒤 조회한다.
    /// 단, 429 백오프 중인 서비스를 다시 켜면 조회하지 않고(요청 제한 연장 방지) 끄기 전 표시를 되살린다.
    func setService(_ service: Service, enabled: Bool) {
        let next = ServicePreferences.toggling(service, enabled: enabled, in: model.enabledServices)
        guard next != model.enabledServices else { return }
        let current = now()
        let added = Set(next).subtracting(model.enabledServices)
        let removed = Set(model.enabledServices).subtracting(next)
        for s in removed {
            if let reading = model.reading(for: s) {
                hiddenStates[s] = HiddenState(
                    reading: reading, staleFallback: staleFallbacks[s], staleReason: model.staleFailures[s])
            }
            clearStale(s)
        }
        model.enabledServices = next
        defaults.set(ServicePreferences.encoded(next), forKey: ServicePreferences.defaultsKey)

        var restored: [Service: QuotaReading] = [:]
        var toFetch: [Service] = []
        for s in Service.allCases where added.contains(s) {
            if isBackedOff(s, at: current), let hidden = hiddenStates[s] {
                restored[s] = hidden.reading
                if let failure = hidden.staleFallback, let reason = hidden.staleReason {
                    keepStale(s, failure: failure, reason: reason)
                }
            } else {
                toFetch.append(s)
            }
            hiddenStates.removeValue(forKey: s)
        }
        model.readings = next.compactMap { restored[$0] ?? model.reading(for: $0) }
        expireStaleReadings(at: current)
        onModelChange()
        if !toFetch.isEmpty {
            // 이미 켜져 있던 서비스는 다시 조회하지 않는다(요청 제한 방지).
            refresh(services: toFetch, updatesLastUpdated: false)
        } else if pendingRefreshes == 0 {
            scheduleNextRefresh(at: current)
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
            onSetInterval: { [weak self] in self?.coordinator.setInterval(for: $0, minutes: $1) },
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
