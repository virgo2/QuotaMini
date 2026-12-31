import AppKit
import Foundation
import Network
import QuotaCore

/// `AutoRefresher`가 `stop()` 없이 해제돼도 알림 관찰자·네트워크 감시·예약 Task를 안전하게 정리한다.
private final class CleanupBag: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var observers: [NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private var scheduled: (id: UInt64, task: Task<Void, Never>)?
    private var wake: (id: UInt64, task: Task<Void, Never>)?
    private var networkReconnect: (id: UInt64, task: Task<Void, Never>)?
    private var nextID: UInt64 = 0

    init(center: NotificationCenter) {
        self.center = center
    }

    var hasObservers: Bool {
        lock.withLock { !observers.isEmpty }
    }

    func setObservers(_ list: [NSObjectProtocol]) {
        lock.withLock { observers = list }
    }

    func removeAllObservers() {
        let removed = lock.withLock { () -> [NSObjectProtocol] in
            let current = observers
            observers.removeAll()
            return current
        }
        for observer in removed { center.removeObserver(observer) }
    }

    func makeID() -> UInt64 {
        lock.withLock {
            nextID &+= 1
            return nextID
        }
    }

    func setScheduled(id: UInt64, task: Task<Void, Never>) {
        let old = lock.withLock { () -> Task<Void, Never>? in
            let prev = scheduled?.task
            scheduled = (id, task)
            return prev
        }
        old?.cancel()
    }

    func cancelScheduled() {
        let old = lock.withLock { () -> Task<Void, Never>? in
            let prev = scheduled?.task
            scheduled = nil
            return prev
        }
        old?.cancel()
    }

    func clearScheduledIfCurrent(id: UInt64) {
        lock.withLock {
            if scheduled?.id == id { scheduled = nil }
        }
    }

    func setWake(id: UInt64, task: Task<Void, Never>) {
        let old = lock.withLock { () -> Task<Void, Never>? in
            let prev = wake?.task
            wake = (id, task)
            return prev
        }
        old?.cancel()
    }

    func cancelWake() {
        let old = lock.withLock { () -> Task<Void, Never>? in
            let prev = wake?.task
            wake = nil
            return prev
        }
        old?.cancel()
    }

    func clearWakeIfCurrent(id: UInt64) {
        lock.withLock {
            if wake?.id == id { wake = nil }
        }
    }

    func setPathMonitor(_ monitor: NWPathMonitor?) {
        let old = lock.withLock { () -> NWPathMonitor? in
            let prev = pathMonitor
            pathMonitor = monitor
            return prev
        }
        old?.cancel()
    }

    func cancelPathMonitor() {
        setPathMonitor(nil)
    }

    func setNetworkReconnect(id: UInt64, task: Task<Void, Never>) {
        let old = lock.withLock { () -> Task<Void, Never>? in
            let prev = networkReconnect?.task
            networkReconnect = (id, task)
            return prev
        }
        old?.cancel()
    }

    func cancelNetworkReconnect() {
        let old = lock.withLock { () -> Task<Void, Never>? in
            let prev = networkReconnect?.task
            networkReconnect = nil
            return prev
        }
        old?.cancel()
    }

    func clearNetworkReconnectIfCurrent(id: UInt64) {
        lock.withLock {
            if networkReconnect?.id == id { networkReconnect = nil }
        }
    }

    deinit {
        removeAllObservers()
        cancelPathMonitor()
        cancelScheduled()
        cancelWake()
        cancelNetworkReconnect()
    }
}

/// 자동 갱신 시각 관리: 정해진 시각에 `action`을 부르고, 잠자기 동안은 멈췄다가 깨어나면 잠시 뒤 `wakeAction`(미지정 시 `action`)을 부른다.
/// 또한 오프라인에서 온라인으로 복구되면(부팅 직후 Wi-Fi 연결 등) 잠시 뒤 `networkReconnectAction`을 불러 실패 상태가 오래 남지 않게 한다.
@MainActor final class AutoRefresher {
    private let center: NotificationCenter
    private let wakeDelay: TimeInterval
    private let networkReconnectDelay: TimeInterval
    private let monitorNetwork: Bool
    private let action: @MainActor () -> Void
    private let wakeAction: @MainActor () -> Void
    private let networkReconnectAction: (@MainActor () -> Void)?
    private let onNetworkReconnectScheduled: (@MainActor () -> Void)?
    private let onNetworkReconnectInvalidated: (@MainActor () -> Void)?
    private let cleanup: CleanupBag
    private var monitorGeneration: UInt64 = 0
    private(set) var isAsleep = false
    private(set) var isOffline = false
    private(set) var nextFireDate: Date?
    /// 예약 시각까지의 대기 시간을 재는 시계. 시험에서 호출하는 쪽의 가짜 시계와 맞춘다(어긋나면 0초 예약이 되풀이됨).
    var now: @MainActor () -> Date = Date.init

    init(
        center: NotificationCenter = NSWorkspace.shared.notificationCenter,
        wakeDelay: TimeInterval = RefreshPolicy.wakeDelay,
        networkReconnectDelay: TimeInterval = RefreshPolicy.networkReconnectDelay,
        monitorNetwork: Bool = true,
        action: @escaping @MainActor () -> Void,
        wakeAction: (@MainActor () -> Void)? = nil,
        networkReconnectAction: (@MainActor () -> Void)? = nil,
        onNetworkReconnectScheduled: (@MainActor () -> Void)? = nil,
        onNetworkReconnectInvalidated: (@MainActor () -> Void)? = nil
    ) {
        self.center = center
        self.wakeDelay = wakeDelay
        self.networkReconnectDelay = networkReconnectDelay
        self.monitorNetwork = monitorNetwork
        self.action = action
        self.wakeAction = wakeAction ?? action
        self.networkReconnectAction = networkReconnectAction
        self.onNetworkReconnectScheduled = onNetworkReconnectScheduled
        self.onNetworkReconnectInvalidated = onNetworkReconnectInvalidated
        self.cleanup = CleanupBag(center: center)
    }

    func start() {
        guard !cleanup.hasObservers else { return }
        let sleepObserver = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.handleSleep() }
        }
        let wakeObserver = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.handleWake() }
        }
        cleanup.setObservers([sleepObserver, wakeObserver])

        if monitorNetwork, networkReconnectAction != nil {
            monitorGeneration &+= 1
            let generation = monitorGeneration
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let satisfied = path.status == .satisfied
                Task { @MainActor [weak self] in
                    guard let self, self.monitorGeneration == generation else { return }
                    self.handleNetworkPathSatisfied(satisfied)
                }
            }
            cleanup.setPathMonitor(monitor)
            monitor.start(queue: DispatchQueue(label: "QuotaMini.AutoRefresher.network"))
        }
    }

    func stop() {
        monitorGeneration &+= 1
        cleanup.removeAllObservers()
        cleanup.cancelPathMonitor()
        isOffline = false
        cancel()
        onNetworkReconnectInvalidated?()
    }

    /// 다음 자동 갱신을 `date`에 예약한다(앞 예약만 취소, 잠자기 복귀·네트워크 복구 예약은 유지).
    /// 잠든 동안에는 예약하지 않는다(깨어나면 갱신).
    func schedule(at date: Date) {
        cancelScheduled()
        guard !isAsleep else { return }
        nextFireDate = date
        let delay = max(0, date.timeIntervalSince(now()))
        let id = cleanup.makeID()
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            cleanup.clearScheduledIfCurrent(id: id)
            nextFireDate = nil
            action()
        }
        cleanup.setScheduled(id: id, task: task)
    }

    /// 정기 예약만 취소하고, 잠자기 복귀 예약과 네트워크 복구 예약은 모두 유지한다.
    /// 일부 서비스의 네트워크 복구·정기·보충 조회가 다른 서비스의 잠자기 복귀나 복구 예약을 지우지 않게 분리한다.
    func cancelScheduled() {
        cleanup.cancelScheduled()
        nextFireDate = nil
    }

    /// 정기 예약과 잠자기 복귀 예약만 취소하고, 네트워크 복구 예약은 유지한다(수동 전체 새로고침용).
    func cancelRegularRefresh() {
        cancelScheduled()
        cleanup.cancelWake()
    }

    /// 진행 대기 중인 정기 예약·잠자기 복귀 예약·네트워크 복구 예약을 모두 취소한다.
    func cancel() {
        cancelRegularRefresh()
        cleanup.cancelNetworkReconnect()
    }

    /// 네트워크 경로 상태 변경 처리(단위 시험에서도 직접 호출한다).
    /// 오프라인(`false`) → 온라인(`true`) 전환 시에만 짧은 안정화 대기 뒤 `networkReconnectAction`을 실행한다.
    func handleNetworkPathSatisfied(_ isSatisfied: Bool) {
        if !isSatisfied {
            isOffline = true
            cleanup.cancelNetworkReconnect()
            onNetworkReconnectInvalidated?()
            return
        }
        guard isOffline else { return }
        isOffline = false
        guard !isAsleep, let reconnectAction = networkReconnectAction else { return }
        onNetworkReconnectScheduled?()
        let delay = networkReconnectDelay
        let id = cleanup.makeID()
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            cleanup.clearNetworkReconnectIfCurrent(id: id)
            reconnectAction()
        }
        cleanup.setNetworkReconnect(id: id, task: task)
    }

    private func handleSleep() {
        isAsleep = true
        cancel()
        onNetworkReconnectInvalidated?()
    }

    private func handleWake() {
        isAsleep = false
        let delay = wakeDelay
        let id = cleanup.makeID()
        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            cleanup.clearWakeIfCurrent(id: id)
            wakeAction()
        }
        cleanup.setWake(id: id, task: task)
    }
}
