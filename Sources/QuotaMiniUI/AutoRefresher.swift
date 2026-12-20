import AppKit
import Foundation
import QuotaCore

/// `AutoRefresher`가 `stop()` 없이 해제돼도 알림 관찰자와 예약 Task를 안전하게 정리한다.
private final class CleanupBag: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var observers: [NSObjectProtocol] = []
    private var scheduled: (id: UInt64, task: Task<Void, Never>)?
    private var wake: (id: UInt64, task: Task<Void, Never>)?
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

    deinit {
        removeAllObservers()
        cancelScheduled()
        cancelWake()
    }
}

/// 자동 갱신 시각 관리: 정해진 시각에 `action`을 부르고, 잠자기 동안은 멈췄다가 깨어나면 잠시 뒤 `wakeAction`(미지정 시 `action`)을 부른다.
/// (잠든 사이 지난 예약이 깨자마자 네트워크 없이 조회해 `-`가 남는 것을 막는다.)
@MainActor final class AutoRefresher {
    private let center: NotificationCenter
    private let wakeDelay: TimeInterval
    private let action: @MainActor () -> Void
    private let wakeAction: @MainActor () -> Void
    private let cleanup: CleanupBag
    private(set) var isAsleep = false
    private(set) var nextFireDate: Date?
    /// 예약 시각까지의 대기 시간을 재는 시계. 시험에서 호출하는 쪽의 가짜 시계와 맞춘다(어긋나면 0초 예약이 되풀이됨).
    var now: @MainActor () -> Date = Date.init

    init(
        center: NotificationCenter = NSWorkspace.shared.notificationCenter,
        wakeDelay: TimeInterval = RefreshPolicy.wakeDelay,
        action: @escaping @MainActor () -> Void,
        wakeAction: (@MainActor () -> Void)? = nil
    ) {
        self.center = center
        self.wakeDelay = wakeDelay
        self.action = action
        self.wakeAction = wakeAction ?? action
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
    }

    func stop() {
        cleanup.removeAllObservers()
        cancel()
    }

    /// 다음 자동 갱신을 `date`에 예약한다(앞 예약만 취소, 잠자기 복귀 예약은 유지).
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

    /// 진행 대기 중인 정기 예약과 잠자기 복귀 예약을 모두 취소한다.
    func cancel() {
        cancelScheduled()
        cleanup.cancelWake()
    }

    private func cancelScheduled() {
        cleanup.cancelScheduled()
        nextFireDate = nil
    }

    private func handleSleep() {
        isAsleep = true
        cancel()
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
