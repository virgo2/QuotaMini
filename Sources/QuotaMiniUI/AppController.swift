import AppKit
import QuotaCore
import SwiftUI

/// 조회 실행·진행 중 요청 수 집계·서비스별 간격/표시 설정 저장·429 백오프·직전 값 유지·자동 갱신 예약을 조율한다.
/// 메뉴바(`NSStatusItem`)와 분리해 단위 시험에서 상태 전이를 직접 검증한다.
@MainActor final class RefreshCoordinator {
    let model: QuotaModel
    private let refresher: QuotaRefresher
    private let defaults: UserDefaults
    private let loginLauncher: LoginLauncher
    /// 테스트에서 결정적인 시각 제어를 위해 교체할 수 있는 시계.
    var now: () -> Date = Date.init
    /// 테스트에서 실제 시스템 경고음을 울리지 않고 호출 횟수만 확인하도록 교체할 수 있다.
    var onBeep: () -> Void = { NSSound.beep() }
    private let onModelChange: () -> Void
    /// 서비스별로 마지막 반영한 스냅샷 순번. 병합 스냅샷에서 이미 반영한 서비스 결과가 중복 적용되지 않게 한다.
    private var lastAppliedSequenceByService: [Service: UInt64] = [:]
    private(set) var autoRefresher: AutoRefresher!
    /// 진행 중인 `refresh()` 요청 수. 마지막 요청이 끝날 때만 '새로고침 중'을 풀고 다음 자동 갱신을 잡는다.
    private(set) var pendingRefreshes = 0
    /// 서비스별 진행 중 조회 수. 잠자기 복귀 시 이미 진행 중인 서비스를 중복 요청하지 않도록 추적한다.
    private var inFlightServiceCounts: [Service: Int] = [:]
    /// 온라인 복구 감지 후 재조회 완료 전까지 실제로 새로 시작한 서비스를 기록해 중복 호출을 막는다.
    private var reconnectGeneration: UInt64 = 0
    private var isTrackingReconnectWindow = false
    private var servicesAttemptedSinceReconnect: Set<Service> = []
    /// 다른 조회가 진행 중일 때 도착한 복구 요청을 보류해 두고, 진행 중인 조회가 끝난 뒤 대상을 다시 평가한다.
    private var pendingNetworkReconnect = false
    /// 해당 서비스가 이미 조회 중이거나 숨김 상태일 때 로그인 완료 알림이 오면 기록해 두었다가,
    /// 로그인 이후의 신규 조회가 실행될 때까지 재조회 필요 여부를 보존한다.
    private var pendingPostLoginRefreshes: Set<Service> = []
    /// 로그인 완료 시점의 세대 번호. 이 시점 이후에 실제로 새로 시작한 조회만 대기 상태를 해제한다.
    private var postLoginGeneration: UInt64 = 0
    private var postLoginGenerationByService: [Service: UInt64] = [:]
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
        networkReconnectDelay: TimeInterval = RefreshPolicy.networkReconnectDelay,
        monitorNetwork: Bool? = nil,
        loginLauncher: LoginLauncher = LoginLauncher(),
        onModelChange: @escaping () -> Void = {}
    ) {
        self.model = model
        self.refresher = refresher
        self.defaults = defaults
        self.loginLauncher = loginLauncher
        self.onModelChange = onModelChange
        // 단위 시험에서 별도 NotificationCenter를 주입할 때는 실제 기기 네트워크 감시를 끄고 결정적으로 시험한다.
        let shouldMonitorNetwork = monitorNetwork ?? (center === NSWorkspace.shared.notificationCenter)
        self.autoRefresher = AutoRefresher(
            center: center,
            wakeDelay: wakeDelay,
            networkReconnectDelay: networkReconnectDelay,
            monitorNetwork: shouldMonitorNetwork,
            action: { [weak self] in self?.refreshDueServices() },
            wakeAction: { [weak self] in self?.refreshAfterWake() },
            networkReconnectAction: { [weak self] in self?.refreshAfterNetworkReconnect() },
            onNetworkReconnectScheduled: { [weak self] in self?.handleNetworkReconnectScheduled() },
            onNetworkReconnectInvalidated: { [weak self] in self?.handleNetworkReconnectInvalidated() }
        )
        autoRefresher.now = { [weak self] in self?.now() ?? Date() }
        model.intervalMinutesByService = RefreshPolicy.sanitizedIntervals(
            stored: defaults.object(forKey: RefreshPolicy.serviceIntervalsDefaultsKey),
            legacyStored: defaults.object(forKey: RefreshPolicy.defaultsKey)
        )
        model.enabledServices = ServicePreferences.sanitizedEnabledServices(
            defaults.object(forKey: ServicePreferences.defaultsKey)
        )
        model.usageDisplay = UsageDisplay.sanitized(defaults.object(forKey: UsageDisplay.defaultsKey))
        model.menuBarStyle = MenuBarStyle.sanitized(defaults.object(forKey: MenuBarStyle.defaultsKey))
    }

    func start() {
        autoRefresher.start()
        onModelChange()
        refresh()
    }

    func stop() {
        autoRefresher.stop()
        loginLauncher.cancelAll()
    }

    func cancelAllLogins() {
        loginLauncher.cancelAll()
    }

    /// 백그라운드 브라우저 로그인을 시작하고 `QuotaModel.loginStates`를 전이한다.
    @discardableResult
    func startLogin(_ service: Service) -> LoginLauncher.StartResult {
        model.loginStates[service] = .signingIn
        let result = loginLauncher.start(service) { [weak self] completion in
            guard let self else { return }
            switch completion {
            case .succeeded:
                self.model.loginStates.removeValue(forKey: service)
                self.refreshService(service)
            case .fellBackToTerminal:
                self.model.loginStates.removeValue(forKey: service)
            case .failed, .timedOut:
                if case .ok = self.model.reading(for: service)?.status {
                    self.model.loginStates.removeValue(forKey: service)
                } else {
                    self.model.loginStates[service] = .failed
                }
            }
        }
        switch result {
        case .started:
            break
        case .fellBackToTerminal:
            model.loginStates.removeValue(forKey: service)
        case .cliNotFound:
            model.loginStates[service] = .cliNotFound
            onBeep()
        case .launchFailed:
            model.loginStates[service] = .failed
            onBeep()
        }
        return result
    }

    /// 진행 중인 로그인이나 오류 안내를 취소한다.
    func cancelLogin(_ service: Service) {
        loginLauncher.cancel(service)
        model.loginStates.removeValue(forKey: service)
    }

    /// 진행 중인 백그라운드 로그인을 취소하고 터미널 폴백으로 전환한다.
    /// 터미널 열기에 성공한 뒤에만 오류·진행 상태를 지우고, 실패하면 원인에 맞는 상태를 남긴다.
    @discardableResult
    func openLoginInTerminal(_ service: Service) -> LoginLauncher.TerminalOpenResult {
        let result = loginLauncher.switchToTerminal(service)
        switch result {
        case .opened:
            model.loginStates.removeValue(forKey: service)
        case .cliNotFound:
            model.loginStates[service] = .cliNotFound
            onBeep()
        case .failed:
            model.loginStates[service] = .failed
            onBeep()
        }
        return result
    }

    /// 수동 새로고침 및 최초 조회: 현재 활성화된 모든 서비스를 백오프와 무관하게 조회한다.
    func refresh() {
        refresh(services: model.enabledServices, updatesLastUpdated: true, cancelsWake: true)
    }

    /// 브라우저 로그인 완료 직후 해당 서비스만 즉시 다시 조회해 `?`를 최신 %로 갱신한다.
    /// - 숨김 상태이면 조회하지 않고 재조회 필요 여부만 보존해 두었다가, 다시 켠 뒤 로그인 이후 신규 조회로 반영한다.
    /// - 로그인 전부터 진행 중이던 조회가 있으면 거기에 합류하지 않고 끝난 뒤 새 조회를 1회 더 실행한다.
    /// - 직전 조회가 HTTP 429 백오프 중이면 만료 전 자동 재요청을 보내지 않고 만료 시 정기 조회로 갱신한다.
    func refreshService(_ service: Service) {
        postLoginGeneration &+= 1
        postLoginGenerationByService[service] = postLoginGeneration
        pendingPostLoginRefreshes.insert(service)

        guard model.enabledServices.contains(service) else { return }
        guard !isInFlight(service) else { return }
        let current = now()
        guard !isBackedOff(service, at: current) else {
            if pendingRefreshes == 0 { scheduleNextRefresh(at: current) }
            return
        }
        pendingPostLoginRefreshes.remove(service)
        refresh(services: [service], updatesLastUpdated: true)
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

    /// 잠자기 복귀 시 호출: 429 백오프 중이거나 1분 안에 조회했거나 현재 진행 중인 서비스는 건너뛰고 나머지 활성 서비스를 조회한다.
    func refreshAfterWake() {
        let current = now()
        if expireStaleReadings(at: current) { onModelChange() }
        let eligible = model.enabledServices.filter {
            !isBackedOff($0, at: current) && !wasAttemptedRecently($0, at: current) && !isInFlight($0)
        }
        guard !eligible.isEmpty else {
            if pendingRefreshes == 0 { scheduleNextRefresh(at: current) }
            return
        }
        refresh(services: eligible, updatesLastUpdated: true)
    }

    private func isInFlight(_ service: Service) -> Bool {
        inFlightServiceCounts[service, default: 0] > 0
    }

    /// 오프라인에서 온라인으로 복구됐을 때 호출(부팅 직후 Wi-Fi 연결 등):
    /// 아직 정상 값이 없거나(미조회·조회 실패) 직전 값 유지 중인 활성 서비스 중 429 백오프가 아닌 서비스만 즉시 재조회한다.
    /// 이미 정상 표시 중인 서비스나 `?`(재승인 필요) 상태는 건드리지 않는다.
    /// 다른 조회가 진행 중이면 합류시키지 않고 보류해 두었다가, 진행 중인 조회가 끝난 뒤 상태를 다시 평가한다.
    func refreshAfterNetworkReconnect() {
        if pendingRefreshes > 0 {
            pendingNetworkReconnect = true
            return
        }
        if !executeNetworkReconnectRefresh() {
            scheduleNextRefresh(at: now())
        }
    }

    private func handleNetworkReconnectScheduled() {
        reconnectGeneration &+= 1
        isTrackingReconnectWindow = true
        servicesAttemptedSinceReconnect.removeAll()
        pendingNetworkReconnect = false
    }

    private func handleNetworkReconnectInvalidated() {
        reconnectGeneration &+= 1
        isTrackingReconnectWindow = false
        servicesAttemptedSinceReconnect.removeAll()
        pendingNetworkReconnect = false
    }

    /// 복구 대상 서비스를 평가해 필요한 서비스만 한 번 조회한다. 조회를 시작했으면 참.
    @discardableResult
    private func executeNetworkReconnectRefresh() -> Bool {
        let attemptedSinceReconnect = isTrackingReconnectWindow ? servicesAttemptedSinceReconnect : []
        isTrackingReconnectWindow = false
        servicesAttemptedSinceReconnect.removeAll()

        let current = now()
        if expireStaleReadings(at: current) { onModelChange() }
        let targets = model.enabledServices.filter { service in
            guard !attemptedSinceReconnect.contains(service) else { return false }
            guard !isBackedOff(service, at: current) else { return false }
            if staleFallbacks[service] != nil { return true }
            switch model.reading(for: service)?.status {
            case nil, .failed: return true
            case .ok, .needsLogin: return false
            }
        }
        guard !targets.isEmpty else { return false }
        refresh(services: targets, updatesLastUpdated: true)
        return true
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
    /// `cancelsWake`는 모든 활성 서비스를 조회하는 수동 전체 새로고침일 때만 참으로 넘겨,
    /// 일부 서비스의 복구·정기·보충 조회가 다른 서비스의 잠자기 복귀 예약을 지우지 않게 한다.
    private func refresh(services: [Service], updatesLastUpdated: Bool, cancelsWake: Bool = false) {
        if cancelsWake {
            autoRefresher.cancelRegularRefresh()
        } else {
            autoRefresher.cancelScheduled()
        }
        let capturedReconnectGeneration = isTrackingReconnectWindow ? reconnectGeneration : nil
        let capturedPostLoginGeneration = postLoginGeneration
        for service in services {
            inFlightServiceCounts[service, default: 0] += 1
        }
        pendingRefreshes += 1
        model.isRefreshing = true
        Task { [weak self, refresher] in
            let snapshot = await refresher.refreshSnapshot(services: services) { [weak self] reading in
                await self?.showEarly(reading)
            }
            self?.finishRefresh(
                snapshot: snapshot,
                requestedServices: services,
                updatesLastUpdated: updatesLastUpdated,
                reconnectGeneration: capturedReconnectGeneration,
                postLoginGeneration: capturedPostLoginGeneration
            )
        }
    }

    private func finishRefresh(
        snapshot: QuotaRefresher.Snapshot,
        requestedServices: [Service],
        updatesLastUpdated: Bool,
        reconnectGeneration capturedGeneration: UInt64?,
        postLoginGeneration capturedPostLoginGeneration: UInt64
    ) {
        for service in requestedServices {
            let remaining = (inFlightServiceCounts[service] ?? 0) - 1
            if remaining > 0 {
                inFlightServiceCounts[service] = remaining
            } else {
                inFlightServiceCounts.removeValue(forKey: service)
            }
        }
        // 복구 감지 이후 실제로 새 조회를 시작한 서비스(`startedServices`)만 중복 방지 목록에 넣는다.
        // 복구 전 진행 중이던 조회에 합류만 한 서비스는 제외하지 않아 복구 시 다시 조회할 수 있게 한다.
        if let capturedGeneration, isTrackingReconnectWindow, capturedGeneration == reconnectGeneration {
            servicesAttemptedSinceReconnect.formUnion(snapshot.startedServices)
        }
        // 로그인 완료 이후에 실제로 새 조회를 시작한 서비스만 로그인 후 재조회 대기를 해제한다.
        for service in snapshot.startedServices {
            if let required = postLoginGenerationByService[service], capturedPostLoginGeneration >= required {
                pendingPostLoginRefreshes.remove(service)
            }
        }
        pendingRefreshes -= 1
        applyIfNewer(snapshot, updatesLastUpdated: updatesLastUpdated)
        if !pendingPostLoginRefreshes.isEmpty {
            let current = now()
            let ready = model.enabledServices.filter {
                pendingPostLoginRefreshes.contains($0) && !isInFlight($0) && !isBackedOff($0, at: current)
            }
            if !ready.isEmpty {
                pendingPostLoginRefreshes.subtract(ready)
                refresh(services: ready, updatesLastUpdated: true)
            }
        }
        guard pendingRefreshes == 0 else { return }
        if pendingNetworkReconnect {
            pendingNetworkReconnect = false
            if !autoRefresher.isAsleep && !autoRefresher.isOffline {
                if executeNetworkReconnectRefresh() { return }
            } else {
                isTrackingReconnectWindow = false
                servicesAttemptedSinceReconnect.removeAll()
            }
        }
        model.isRefreshing = false
        scheduleNextRefresh(at: now())
    }

    /// 먼저 끝난 서비스의 결과를 나머지를 기다리지 않고 화면에 채운다.
    /// 표시와 진행 중 로그인 취소만 먼저 반영한다. 조회 시각·429 횟수·직전 값 유지는 뒤이어 오는 전체 결과(`applyIfNewer`)에서 한 번만 처리한다.
    func showEarly(_ reading: QuotaReading) {
        let service = reading.service
        guard model.enabledServices.contains(service) else { return }
        switch reading.status {
        case .failed:
            // 보여 줄 값이 이미 있으면 유지할지 판단이 필요하므로 전체 결과에 맡긴다.
            guard model.reading(for: service) == nil else { return }
        case .ok:
            clearStale(service)
            model.loginStates.removeValue(forKey: service)
            loginLauncher.cancel(service)
        case .needsLogin:
            clearStale(service)
        }
        model.readings = model.enabledServices.compactMap { $0 == service ? reading : model.reading(for: $0) }
        onModelChange()
    }

    /// 같은 조회에 합류한 호출이나 뒤늦게 도착한 옛 결과는 화면을 다시 그리지 않는다.
    /// 서비스별 원천 순번을 대조해 병합 스냅샷에서도 이미 반영한 서비스 결과(예: HTTP 429)를 중복 적용하지 않는다.
    /// 결과에 든 서비스만 바꾸고 나머지 활성 서비스 값은 유지한다. 조회 도중 끈 서비스의 결과는 되살리지 않는다.
    /// 일시 실패(.failed) 시 최근 정상 값(.ok)이 유효 시간 이내면 메뉴바 값을 유지하고 팝오버에 지연 사유를 남긴다.
    func applyIfNewer(_ snapshot: QuotaRefresher.Snapshot, updatesLastUpdated: Bool = true) {
        let fresh = Dictionary(snapshot.readings.map { ($0.service, $0) }, uniquingKeysWith: { _, last in last })
        let referenceTime = snapshot.updatedAt

        var appliedAny = false
        var updatedReadings: [QuotaReading] = []
        for service in model.enabledServices {
            guard let incoming = fresh[service] else {
                if let existing = model.reading(for: service) { updatedReadings.append(existing) }
                continue
            }
            let incomingSeq = snapshot.sequence(for: service)
            guard incomingSeq > (lastAppliedSequenceByService[service] ?? 0) else {
                if let existing = model.reading(for: service) { updatedReadings.append(existing) }
                continue
            }
            lastAppliedSequenceByService[service] = incomingSeq
            appliedAny = true

            lastAttempted[service] = referenceTime
            updateBackoff(for: service, reading: incoming, at: referenceTime)

            switch incoming.status {
            case .ok:
                clearStale(service)
                model.loginStates.removeValue(forKey: service)
                loginLauncher.cancel(service)
                updatedReadings.append(incoming)
            case .needsLogin:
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
        guard appliedAny else { return }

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

    /// 메뉴바와 팝오버의 %를 남은 양·사용량 중 무엇으로 보일지 바꾼다. 표시만 바꾸므로 다시 조회하지 않는다.
    func setUsageDisplay(_ display: UsageDisplay) {
        guard display != model.usageDisplay else { return }
        model.usageDisplay = display
        defaults.set(display.rawValue, forKey: UsageDisplay.defaultsKey)
        onModelChange()
    }

    /// 메뉴바 아이콘 표시 방식(기본·초미니)을 바꾼다. 표시만 바꾸므로 다시 조회하지 않는다.
    func setMenuBarStyle(_ style: MenuBarStyle) {
        guard style != model.menuBarStyle else { return }
        model.menuBarStyle = style
        defaults.set(style.rawValue, forKey: MenuBarStyle.defaultsKey)
        onModelChange()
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
    private nonisolated(unsafe) var willTerminateObserver: NSObjectProtocol?
    /// 팝오버가 열린 동안 바깥 클릭·Esc·앱 비활성화·Space 전환을 감지해 닫는다.
    /// 메뉴바 앱은 팝오버를 열어도 활성 앱이 되지 못할 때가 있고, 반대로 팝오버 안을 눌러 활성 앱이 된 뒤
    /// 메뉴바 항목을 다시 누르면 `.transient`가 비활성화 시점에 먼저 닫아 `togglePopover`가 다시 여는 문제가 있어
    /// `.applicationDefined`로 두고 닫힘 조건을 직접 관리한다.
    private var outsideClickMonitor: Any?
    private var escapeKeyMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var spaceChangeObserver: NSObjectProtocol?
    private var statusWindowMoveObserver: NSObjectProtocol?
    private var statusWindowResizeObserver: NSObjectProtocol?
    /// 전역 감시가 우리 메뉴바 항목의 일반 좌클릭을 건너뛴 시각(초).
    /// 버튼 동작 전에 마우스를 떼거나 커서를 옮겨도 같은 클릭으로 창이 닫혔다가 다시 열리지 않게 한다.
    private var lastStatusItemMouseDownUptime: TimeInterval?

    struct ScreenMetrics: Sendable, Equatable {
        let frame: CGRect
        let visibleFrame: CGRect
    }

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
            // 누르는 즉시 열리고 닫히게 해 누른 채 끌고 나가기·길게 누르기·활성 상태 닫힘 경합을 없앤다.
            button.sendAction(on: [.leftMouseDown])
        }
        popover.behavior = .applicationDefined
        popover.delegate = self
        let hosting = NSHostingController(rootView: PopoverView(
            model: coordinator.model,
            onRefresh: { [weak self] in self?.refresh() },
            onQuit: { NSApp.terminate(nil) },
            onSetInterval: { [weak self] in self?.coordinator.setInterval(for: $0, minutes: $1) },
            onLogin: { [weak self] in self?.login($0) },
            onCancelLogin: { [weak self] in self?.cancelLogin($0) },
            onOpenLoginInTerminal: { [weak self] in self?.openLoginInTerminal($0) },
            onSetUsageDisplay: { [weak self] in self?.coordinator.setUsageDisplay($0) },
            onSetMenuBarStyle: { [weak self] in self?.coordinator.setMenuBarStyle($0) },
            onSetServiceEnabled: { [weak self] in self?.coordinator.setService($0, enabled: $1) },
            onSetLaunchAtLogin: { [weak self] in self?.setLaunchAtLogin($0) },
            onOpenLoginItemSettings: { [weak self] in self?.openLoginItemSettings() },
            versionText: AppVersion.label(from: Bundle.main.infoDictionary)
        ))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting

        coordinator.start()
        willTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.coordinator.cancelAllLogins() }
        }
    }

    deinit {
        if let willTerminateObserver { NotificationCenter.default.removeObserver(willTerminateObserver) }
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
        if coordinator.startLogin(service).closesPopover {
            popover.performClose(nil)
        }
    }

    private func cancelLogin(_ service: Service) {
        coordinator.cancelLogin(service)
    }

    private func openLoginInTerminal(_ service: Service) {
        if coordinator.openLoginInTerminal(service).closesPopover {
            popover.performClose(nil)
        }
    }

    private func updateStatusImage() {
        guard let button = statusItem.button else { return }
        let items = StatusBarRenderer.items(
            from: coordinator.model.readings,
            enabledServices: coordinator.model.enabledServices,
            display: coordinator.model.usageDisplay
        )
        let toolTip = StatusBarRenderer.toolTip(for: coordinator.model.usageDisplay)
        button.toolTip = toolTip
        button.image = StatusBarRenderer.image(
            for: items,
            style: coordinator.model.menuBarStyle,
            height: NSStatusBar.system.thickness
        )
        button.setAccessibilityLabel("\(toolTip): \(StatusBarRenderer.accessibilityText(for: items))")
        if popover.isShown {
            // 기본↔초미니 전환이나 에이전트 증감으로 버튼 폭이 바뀌면 레이아웃 반영 뒤 팝오버 화살표를 새 중앙에 다시 맞춘다.
            DispatchQueue.main.async { [weak self] in
                self?.repositionPopoverIfShown()
            }
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        lastStatusItemMouseDownUptime = nil
        if popover.isShown {
            popover.performClose(sender)
        } else if let button = statusItem.button {
            // 시스템 설정에서 바뀌었을 수 있어 열 때마다 다시 읽는다.
            coordinator.model.launchAtLogin = launchAtLogin.presentation()
            popover.show(relativeTo: popoverAnchorRect(for: button), of: button, preferredEdge: .minY)
            NSApp.activate()
            // 앱 활성화·첫 SwiftUI 레이아웃으로 메뉴바 창 위치가 미세하게 이동한 경우 다음 런루프에서 정중앙으로 다시 맞춘다.
            DispatchQueue.main.async { [weak self] in
                self?.repositionPopoverIfShown()
            }
        }
    }

    private func popoverAnchorRect(for button: NSStatusBarButton) -> CGRect {
        let imageRect = button.cell?.imageRect(forBounds: button.bounds)
        return Self.popoverAnchorRect(buttonBounds: button.bounds, imageRect: imageRect)
    }

    private func repositionPopoverIfShown() {
        guard popover.isShown, let button = statusItem.button else { return }
        popover.positioningRect = popoverAnchorRect(for: button)
    }

    /// 팝오버 꼭짓점이 메뉴바 버튼 안 실제 아이콘(특히 좁은 초미니 영역)의 가로 정중앙을 가리키도록 기준 사각형을 계산한다.
    nonisolated static func popoverAnchorRect(buttonBounds: CGRect, imageRect: CGRect?) -> CGRect {
        guard let imageRect, !imageRect.isEmpty, buttonBounds.contains(imageRect) else {
            return buttonBounds
        }
        return CGRect(
            x: imageRect.minX,
            y: buttonBounds.minY,
            width: imageRect.width,
            height: buttonBounds.height
        )
    }

    private func startPopoverMonitors() {
        if outsideClickMonitor == nil {
            // 전역 감시는 다른 앱으로 가는 마우스 클릭만 받는다(팝오버 안 클릭은 오지 않음). 손쉬운 사용 권한이 필요 없다.
            // 단, 우리 메뉴바 항목 클릭은 macOS에 따라 여기로도 온다. `togglePopover`가 처리할 일반 좌클릭일 때만
            // 건너뛰고, 우클릭·가운데 클릭·⌘/⌃ 클릭·다른 화면의 항목 클릭은 여기서 닫는다.
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                let type = event.type
                let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                // 전역 마우스 이벤트는 event.window == nil 이므로 locationInWindow가 클릭 시점의 화면 좌표다.
                let location = event.locationInWindow
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if Self.isStatusItemToggleClick(
                        type: type,
                        modifiers: modifiers,
                        location: location,
                        hitRect: self.currentStatusItemHitRect
                    ) {
                        self.lastStatusItemMouseDownUptime = ProcessInfo.processInfo.systemUptime
                        return
                    }
                    self.closePopoverIfShown()
                }
            }
        }
        if escapeKeyMonitor == nil {
            escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let keyCode = event.keyCode
                let blockingModifiers = event.modifierFlags.intersection([.command, .option, .control])
                guard keyCode == 53, blockingModifiers.isEmpty else { return event }
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard let self, self.popover.isShown else { return false }
                    self.closePopoverIfShown()
                    return true
                }
                return handled ? nil : event
            }
        }
        if resignActiveObserver == nil {
            resignActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.popover.isShown else { return }
                    let recentClick = self.lastStatusItemMouseDownUptime.map {
                        let elapsed = ProcessInfo.processInfo.systemUptime - $0
                        return elapsed >= 0 && elapsed < 0.15
                    } ?? false
                    let shouldClose = Self.shouldCloseOnResignActive(
                        leftMousePressed: (NSEvent.pressedMouseButtons & 1) != 0,
                        recentStatusItemMouseDown: recentClick,
                        modifiers: NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask),
                        mouseLocation: NSEvent.mouseLocation,
                        hitRect: self.currentStatusItemHitRect
                    )
                    if shouldClose { self.closePopoverIfShown() }
                }
            }
        }
        if spaceChangeObserver == nil {
            spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.closePopoverIfShown() }
            }
        }
        if let statusWindow = statusItem.button?.window {
            if statusWindowMoveObserver == nil {
                statusWindowMoveObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didMoveNotification, object: statusWindow, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.repositionPopoverIfShown() }
                }
            }
            if statusWindowResizeObserver == nil {
                statusWindowResizeObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResizeNotification, object: statusWindow, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.repositionPopoverIfShown() }
                }
            }
        }
    }

    private func stopPopoverMonitors() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        if let escapeKeyMonitor { NSEvent.removeMonitor(escapeKeyMonitor) }
        escapeKeyMonitor = nil
        if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
        resignActiveObserver = nil
        if let spaceChangeObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceChangeObserver) }
        spaceChangeObserver = nil
        if let statusWindowMoveObserver { NotificationCenter.default.removeObserver(statusWindowMoveObserver) }
        statusWindowMoveObserver = nil
        if let statusWindowResizeObserver { NotificationCenter.default.removeObserver(statusWindowResizeObserver) }
        statusWindowResizeObserver = nil
        lastStatusItemMouseDownUptime = nil
    }

    private var currentStatusItemHitRect: CGRect? {
        guard let window = statusItem.button?.window else { return nil }
        let screens = NSScreen.screens.map { ScreenMetrics(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        let preferred = window.screen.map { ScreenMetrics(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        return Self.statusItemHitRect(windowFrame: window.frame, screens: screens, preferredScreen: preferred)
    }

    /// 메뉴바 항목의 클릭 판정 영역(AppKit 전역 화면 좌표).
    /// 아래쪽 화면에서 위로 숨은 창은 위쪽 화면의 바탕에 걸칠 수 있다.
    /// 각 화면에서 메뉴바와 겹치는 부분만 인정하고, 해당 화면을 못 찾으면 `nil`을 돌려준다.
    nonisolated static func statusItemHitRect(
        windowFrame: CGRect,
        screens: [ScreenMetrics],
        preferredScreen: ScreenMetrics? = nil
    ) -> CGRect? {
        guard !windowFrame.isEmpty else { return nil }
        func hitRect(on screen: ScreenMetrics) -> CGRect? {
            let frame = screen.frame
            let inset = frame.maxY - screen.visibleFrame.maxY
            // 고정 메뉴바는 하단 경계선 1pt를 뺀다. 자동 숨김으로 높이를 모르면 창 높이만큼만 살핀다.
            let height = inset > 1 && inset <= 64 ? inset - 1 : min(windowFrame.height, frame.height)
            let bar = CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
            let visible = windowFrame.intersection(bar)
            guard !visible.isNull, !visible.isEmpty else { return nil }

            // 노치 화면에서 창 높이가 작게 보고된 경우에만 보정한다. 일부가 숨은 창을 다시 펼치지 않는다.
            if windowFrame.minY >= bar.minY, windowFrame.maxY <= bar.maxY, windowFrame.height < height - 1 {
                return CGRect(x: visible.minX, y: bar.minY, width: visible.width, height: height)
            }
            return visible
        }

        if let preferredScreen, let hit = hitRect(on: preferredScreen) { return hit }
        for screen in screens where screen != preferredScreen {
            if let hit = hitRect(on: screen) { return hit }
        }
        return nil
    }

    /// `togglePopover`가 실제로 처리할 일반 좌클릭인지 판별한다(우클릭·가운데 클릭·⌘/⌃ 클릭은 제외).
    nonisolated static func isStatusItemToggleClick(
        type: NSEvent.EventType,
        modifiers: NSEvent.ModifierFlags,
        location: CGPoint,
        hitRect: CGRect?
    ) -> Bool {
        guard type == .leftMouseDown,
              !modifiers.contains(.command),
              !modifiers.contains(.control),
              let hitRect
        else { return false }
        // AppKit 화면 좌표는 왼쪽 아래가 원점이다. 마우스 판정은 위쪽 변을 포함하고 아래쪽 변을 뺀다.
        return NSMouseInRect(location, hitRect, false)
    }

    /// 앱이 비활성화될 때 팝오버를 닫을지 결정한다.
    /// 우리 메뉴바 항목을 일반 좌클릭한 직후의 비활성화라면 `togglePopover`가 닫도록 여기서 건너뛴다.
    nonisolated static func shouldCloseOnResignActive(
        leftMousePressed: Bool,
        recentStatusItemMouseDown: Bool,
        modifiers: NSEvent.ModifierFlags,
        mouseLocation: CGPoint,
        hitRect: CGRect?
    ) -> Bool {
        // 전역 감시에서 누른 위치를 이미 확인했다면 이후의 커서 이동과 무관하게 버튼 동작에 맡긴다.
        // 단, 그 사이에 ⌘Tab 등으로 전환하면 즉시 닫는다.
        if recentStatusItemMouseDown {
            return modifiers.contains(.command) || modifiers.contains(.control)
        }
        // 비활성화 알림이 전역 감시보다 먼저 온 경우에만 누르고 있는 현재 위치를 확인한다.
        return !leftMousePressed || !isStatusItemToggleClick(
            type: .leftMouseDown, modifiers: modifiers, location: mouseLocation, hitRect: hitRect
        )
    }

    private func closePopoverIfShown() {
        if popover.isShown { popover.performClose(nil) }
    }
}

extension AppController: NSPopoverDelegate {
    public func popoverDidShow(_ notification: Notification) {
        startPopoverMonitors()
        repositionPopoverIfShown()
    }

    public func popoverDidClose(_ notification: Notification) {
        stopPopoverMonitors()
    }
}
