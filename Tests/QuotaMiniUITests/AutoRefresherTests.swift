import AppKit
import Foundation
import QuotaCore
import SwiftUI
import Testing
@testable import QuotaMiniUI

/// 잠자기·깨어남 알림은 시험 전용 NotificationCenter로 흉내 낸다(실제 Mac을 재우지 않음).
@MainActor @Suite struct AutoRefresherTests {
    final class Counter { var count = 0 }

    private func make(wakeDelay: TimeInterval = 0.05) -> (AutoRefresher, NotificationCenter, Counter) {
        let center = NotificationCenter()
        let counter = Counter()
        let refresher = AutoRefresher(center: center, wakeDelay: wakeDelay) { counter.count += 1 }
        refresher.start()
        return (refresher, center, counter)
    }

    private func settle(_ seconds: Double = 0.3) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// 조건이 맞을 때까지 기다린다(최대 2초). 전체 시험을 TSan으로 함께 돌리면 느려지므로 고정 대기 대신 쓴다.
    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func scheduledRefreshFires() async {
        let (r, _, counter) = make()
        defer { r.stop() }
        r.schedule(at: Date().addingTimeInterval(0.05))
        #expect(r.nextFireDate != nil)
        await waitUntil { counter.count >= 1 }
        await settle(0.1)
        #expect(counter.count == 1)
        #expect(r.nextFireDate == nil)
    }

    @Test func rescheduleReplacesEarlierOne() async {
        let (r, _, counter) = make()
        defer { r.stop() }
        r.schedule(at: Date().addingTimeInterval(0.05))
        r.schedule(at: Date().addingTimeInterval(0.1))
        await waitUntil { counter.count >= 1 }
        await settle(0.2)
        #expect(counter.count == 1, "앞 예약은 취소돼 한 번만 불려야 함(count=\(counter.count))")
    }

    @Test func cancelStopsScheduledRefresh() async {
        let (r, _, counter) = make()
        defer { r.stop() }
        r.schedule(at: Date().addingTimeInterval(0.05))
        r.cancel()
        await settle()
        #expect(counter.count == 0)
    }

    /// 잠들면 예약을 버리고(깨자마자 네트워크 없이 조회하지 않게), 깨어나면 잠시 뒤 한 번 갱신한다.
    @Test func sleepCancelsAndWakeRefreshesOnceAfterDelay() async {
        let (r, center, counter) = make(wakeDelay: 0.35)
        defer { r.stop() }
        r.schedule(at: Date().addingTimeInterval(0.05))
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(r.isAsleep)
        #expect(r.nextFireDate == nil)
        r.schedule(at: Date())  // 잠든 사이 조회가 끝나 예약하려 해도 무시
        await settle(0.2)
        #expect(counter.count == 0)

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(!r.isAsleep)
        await settle(0.05)
        #expect(counter.count == 0, "깨어난 직후에는 아직 조회하지 않음")
        await waitUntil { counter.count >= 1 }
        await settle(0.1)
        #expect(counter.count == 1)
    }

    @Test func sleepRightAfterWakeCancelsWakeRefresh() async {
        let (r, center, counter) = make(wakeDelay: 0.1)
        defer { r.stop() }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        await settle()
        #expect(counter.count == 0)
    }

    /// 깨어남 대기 중에 cancel()이 불리면(수동 새로고침 시작 등) 깨어남 예약도 함께 취소돼야 한다.
    @Test func cancelStopsWakeRefresh() async {
        let (r, center, counter) = make(wakeDelay: 0.1)
        defer { r.stop() }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        r.cancel()
        r.schedule(at: Date().addingTimeInterval(120))
        await settle(0.25)
        #expect(counter.count == 0)
    }

    /// 깨어남 대기 중에 앞 조회가 끝나 schedule()을 잡아도 깨어남 예약은 유지돼 한 번 갱신한다.
    @Test func scheduleDuringWakeDelayKeepsWakeRefresh() async {
        let (r, center, counter) = make(wakeDelay: 0.1)
        defer { r.stop() }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        r.schedule(at: Date().addingTimeInterval(120))
        await waitUntil { counter.count >= 1 }
        await settle(0.1)
        #expect(counter.count == 1)
    }

    @Test func stopRemovesObservers() async {
        let (r, center, counter) = make()
        r.stop()
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await settle()
        #expect(counter.count == 0)
    }

    /// stop()을 부르지 않고 해제돼도 알림 관찰자와 예약 Task가 정리돼야 한다.
    @Test func deinitRemovesObserversAndCancelsTasks() async {
        let center = NotificationCenter()
        let counter = Counter()
        do {
            let r = AutoRefresher(center: center, wakeDelay: 0.05) { counter.count += 1 }
            r.start()
            r.schedule(at: Date().addingTimeInterval(0.05))
        }
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await settle(0.2)
        #expect(counter.count == 0)
    }

    /// 예약 대기 시간은 주입한 시계로 잰다. 실제 시계로 재면 과거 가짜 시각의 예약이 0초로 되풀이된다.
    @Test func scheduleMeasuresDelayWithInjectedClock() async {
        let (r, _, counter) = make()
        defer { r.stop() }
        let fake = Date(timeIntervalSince1970: 1_000_000)
        r.now = { fake }
        r.schedule(at: fake.addingTimeInterval(60))
        await settle(0.2)
        #expect(counter.count == 0, "가짜 시계 기준 60초 뒤이므로 아직 울리지 않음")
        #expect(r.nextFireDate == fake.addingTimeInterval(60))

        r.schedule(at: fake.addingTimeInterval(0.05))
        await waitUntil { counter.count >= 1 }
        #expect(counter.count == 1)
    }

    /// 오프라인 → 온라인 전환 시에만 짧은 대기 뒤 재조회하고, 초기 온라인·재끊김·잠자기·취소 시에는 실행하지 않는다.
    @Test func networkReconnectFiresOnlyAfterOfflineTransition() async {
        let center = NotificationCenter()
        let reconnects = Counter()
        let r = AutoRefresher(
            center: center,
            wakeDelay: 0.1,
            networkReconnectDelay: 0.08,
            monitorNetwork: false,
            action: {},
            networkReconnectAction: { reconnects.count += 1 }
        )
        r.start()
        defer { r.stop() }

        // 처음부터 온라인이면 아무것도 하지 않는다.
        r.handleNetworkPathSatisfied(true)
        await settle(0.15)
        #expect(reconnects.count == 0)

        // 오프라인 → 온라인 → 대기 중 다시 오프라인이면 취소된다.
        r.handleNetworkPathSatisfied(false)
        r.handleNetworkPathSatisfied(true)
        r.handleNetworkPathSatisfied(false)
        await settle(0.15)
        #expect(reconnects.count == 0)

        // 오프라인 → 온라인으로 안정화되면 1회 실행된다.
        r.handleNetworkPathSatisfied(true)
        await waitUntil { reconnects.count >= 1 }
        await settle(0.12)
        #expect(reconnects.count == 1)

        // 잠자기 중 온라인 전환은 무시된다.
        r.handleNetworkPathSatisfied(false)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        r.handleNetworkPathSatisfied(true)
        await settle(0.15)
        #expect(reconnects.count == 1)
    }
}

@MainActor @Suite struct RefreshCoordinatorTests {
    private actor FetchCounter {
        var count = 0
        var batches: [[Service]] = []
        func hit(_ services: [Service] = []) {
            count += 1
            batches.append(services)
        }
    }

    final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var current: Date {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private actor RateLimitSwitch {
        var claudeLimited = false
        func set(_ limited: Bool) { claudeLimited = limited }
    }

    /// Claude만 스위치에 따라 429를 내고 나머지는 정상(75%)인 가짜 조회기.
    private func makeRateLimitedRefresher(
        clock: TestClock, counter: FetchCounter, limiter: RateLimitSwitch
    ) -> QuotaRefresher {
        QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            let limited = await limiter.claudeLimited
            return services.map { service in
                if service == .claude, limited {
                    return QuotaReading(
                        service: .claude, status: .failed("HTTP 429"), fetchedAt: clock.current, isRateLimited: true)
                }
                return QuotaReading(
                    service: service, status: .ok(remainingPercent: 75, resetsAt: nil), fetchedAt: clock.current)
            }
        }
    }

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "QuotaMiniTest-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitUntilAsync(_ condition: () async -> Bool) async {
        for _ in 0..<100 where await !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func overlappingRefreshesKeepIsRefreshingUntilAllFinish() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let counter = FetchCounter()
        let quotaRefresher = QuotaRefresher { services in
            await counter.hit(services)
            try? await Task.sleep(for: .milliseconds(120))
            return [QuotaReading(service: .codex, status: .ok(remainingPercent: 77, resetsAt: nil))]
        }
        let coordinator = RefreshCoordinator(
            refresher: quotaRefresher, defaults: defaults, center: NotificationCenter(), wakeDelay: 0.1
        )
        defer { coordinator.stop() }

        coordinator.refresh()
        coordinator.refresh()
        #expect(coordinator.pendingRefreshes == 2)
        #expect(coordinator.model.isRefreshing)

        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.pendingRefreshes == 0)
        #expect(await counter.count == 1)
        #expect(coordinator.model.lastUpdated != nil)
        #expect(coordinator.autoRefresher.nextFireDate != nil)
    }

    /// 느린 서비스가 끝나기 전에 먼저 끝난 서비스부터 보여 주고, 429 횟수는 전체 결과에서 한 번만 센다.
    @Test func fastServicesAppearBeforeSlowOneFinishes() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher(progressiveFetch: { services, onReading in
            let codex = QuotaReading(service: .codex, status: .ok(remainingPercent: 70, resetsAt: nil))
            let agy = QuotaReading(service: .antigravity, status: .failed("HTTP 429"), isRateLimited: true)
            await onReading(codex)
            await onReading(agy)
            for await _ in gate { break }
            let claude = QuotaReading(service: .claude, status: .ok(remainingPercent: 60, resetsAt: nil))
            await onReading(claude)
            return [codex, claude, agy]
        })
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        coordinator.refresh()
        await waitUntil { coordinator.model.readings.count == 2 }
        #expect(coordinator.model.readings.map(\.service) == [.codex, .antigravity])
        #expect(coordinator.model.isRefreshing)
        #expect(coordinator.model.lastUpdated == nil, "전체가 끝나야 마지막 갱신을 바꿈")
        #expect(coordinator.consecutiveRateLimits[.antigravity] == nil)

        release.yield()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.model.readings.map(\.service) == [.codex, .claude, .antigravity])
        #expect(coordinator.consecutiveRateLimits[.antigravity] == 1)
    }

    /// 먼저 온 결과가 직전 정상 값을 지우거나, 끈 서비스를 되살리지 않는다.
    @Test func earlyReadingKeepsLastGoodValueAndIgnoresHiddenService() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex"], forKey: ServicePreferences.defaultsKey)
        let coordinator = RefreshCoordinator(defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        coordinator.showEarly(QuotaReading(service: .codex, status: .ok(remainingPercent: 70, resetsAt: nil)))
        coordinator.showEarly(QuotaReading(service: .codex, status: .failed("x")))
        coordinator.showEarly(QuotaReading(service: .claude, status: .ok(remainingPercent: 60, resetsAt: nil)))
        #expect(coordinator.model.readings.map(\.service) == [.codex])
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 70, resetsAt: nil))
    }

    @Test func refreshAfterClockMovesBackwardUpdatesReadingsAndSchedule() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let refresher = QuotaRefresher { _ in
            [QuotaReading(service: .codex, status: .ok(remainingPercent: 88, resetsAt: nil))]
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        // 직전 조회 뒤 시스템 시계가 10분 뒤로 이동한 상황.
        let previousTime = Date().addingTimeInterval(600)
        coordinator.model.lastUpdated = previousTime
        coordinator.model.readings = [QuotaReading(service: .codex, status: .ok(remainingPercent: 12, resetsAt: nil))]
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }

        #expect(coordinator.pendingRefreshes == 0)
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 88, resetsAt: nil))
        let updated = try #require(coordinator.model.lastUpdated)
        #expect(updated < previousTime)
        #expect(updated == (await refresher.lastUpdated))
        let next = try #require(coordinator.autoRefresher.nextFireDate)
        #expect(abs(next.timeIntervalSince(updated) - TimeInterval(coordinator.model.intervalMinutes(for: .codex) * 60)) < 1.0)
    }

    @Test func lateResultWithLaterClockTimeDoesNotReplaceNewerReading() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var changes = 0
        let coordinator = RefreshCoordinator(defaults: defaults, center: NotificationCenter()) {
            changes += 1
        }
        defer { coordinator.stop() }
        let now = Date()
        let older = QuotaRefresher.Snapshot(
            readings: [QuotaReading(service: .codex, status: .ok(remainingPercent: 12, resetsAt: nil))],
            updatedAt: now.addingTimeInterval(600), sequence: 1
        )
        let newer = QuotaRefresher.Snapshot(
            readings: [QuotaReading(service: .codex, status: .ok(remainingPercent: 88, resetsAt: nil))],
            updatedAt: now, sequence: 2
        )

        coordinator.applyIfNewer(older)
        coordinator.applyIfNewer(newer)
        coordinator.applyIfNewer(newer)
        coordinator.applyIfNewer(older)

        #expect(changes == 2)
        #expect(coordinator.model.lastUpdated == now)
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 88, resetsAt: nil))
    }

    @Test func intervalChangeDuringRefreshAppliesAfterCompletion() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["claude"], forKey: ServicePreferences.defaultsKey)
        let quotaRefresher = QuotaRefresher { _ in
            try? await Task.sleep(for: .milliseconds(80))
            return [QuotaReading(service: .claude, status: .ok(remainingPercent: 55, resetsAt: nil))]
        }
        let coordinator = RefreshCoordinator(
            refresher: quotaRefresher, defaults: defaults, center: NotificationCenter(), wakeDelay: 0.1
        )
        defer { coordinator.stop() }

        coordinator.refresh()
        coordinator.setInterval(for: .claude, minutes: 1)
        #expect(coordinator.model.intervalMinutes(for: .claude) == 1)
        let saved = try #require(defaults.dictionary(forKey: RefreshPolicy.serviceIntervalsDefaultsKey) as? [String: Int])
        #expect(saved["claude"] == 1)
        #expect(coordinator.autoRefresher.nextFireDate == nil, "조회 중에는 아직 다음 예약을 잡지 않음")

        await waitUntil { !coordinator.model.isRefreshing }
        let updated = try #require(coordinator.model.lastUpdated)
        let next = try #require(coordinator.autoRefresher.nextFireDate)
        #expect(abs(next.timeIntervalSince(updated) - 1 * 60) < 1.0)
    }

    @Test func serviceSpecificDefaultIntervalsAndDueSelection() async {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            init(_ value: Date) { self.value = value }
            var current: Date {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }

        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = Clock(Date(timeIntervalSince1970: 10_000_000))
        let counter = FetchCounter()
        let refresher = QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            return services.map {
                QuotaReading(service: $0, status: .ok(remainingPercent: 80, resetsAt: nil), fetchedAt: clock.current)
            }
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        coordinator.now = { clock.current }
        defer { coordinator.stop() }

        #expect(coordinator.model.intervalMinutes(for: .codex) == 2)
        #expect(coordinator.model.intervalMinutes(for: .claude) == 5)
        #expect(coordinator.model.intervalMinutes(for: .antigravity) == 2)

        // t=0: 최초 전체 조회
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches == [[.codex, .claude, .antigravity]])

        // t=+2분: Codex·Antigravity만 만기(Claude는 5분 주기라 스킵)
        clock.current = clock.current.addingTimeInterval(2 * 60)
        coordinator.refreshDueServices()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.last == [.codex, .antigravity])

        // t=+4분: Codex·Antigravity만 다시 만기(Claude는 아직 1분 남음)
        clock.current = clock.current.addingTimeInterval(2 * 60)
        coordinator.refreshDueServices()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.last == [.codex, .antigravity])

        // t=+5분(초기 기준): Claude만 만기(Codex·Antigravity는 t=+4에 갱신돼 아직 1분 남음)
        clock.current = clock.current.addingTimeInterval(1 * 60)
        coordinator.refreshDueServices()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.last == [.claude])
    }

    @Test func rateLimitBackoffSkipsServiceAndResetsOnSuccess() async {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            init(_ value: Date) { self.value = value }
            var current: Date {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        actor Mode {
            var claudeRateLimited = true
            func set(_ limited: Bool) { claudeRateLimited = limited }
        }

        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = Clock(Date(timeIntervalSince1970: 20_000_000))
        let mode = Mode()
        let counter = FetchCounter()
        let refresher = QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            let limited = await mode.claudeRateLimited
            return services.map { service in
                if service == .claude, limited {
                    return QuotaReading(
                        service: .claude,
                        status: .failed("HTTP 429"),
                        fetchedAt: clock.current,
                        isRateLimited: true
                    )
                }
                return QuotaReading(service: service, status: .ok(remainingPercent: 75, resetsAt: nil), fetchedAt: clock.current)
            }
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        coordinator.now = { clock.current }
        coordinator.setInterval(for: .claude, minutes: 2)
        defer { coordinator.stop() }

        // t=0: Claude 429 → 1차 백오프 5분
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.consecutiveRateLimits[.claude] == 1)
        #expect(coordinator.backoffUntil[.claude] == clock.current.addingTimeInterval(5 * 60))

        // t=+2분: Claude 간격은 2분이지만 5분 백오프 중이라 스킵, Codex·Antigravity만 조회
        clock.current = clock.current.addingTimeInterval(2 * 60)
        coordinator.refreshDueServices()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.last == [.codex, .antigravity])

        // t=+3분(잠자기 복귀): 백오프 중인 Claude는 여전히 스킵
        clock.current = clock.current.addingTimeInterval(60)
        coordinator.refreshAfterWake()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.last == [.codex, .antigravity])

        // t=+5분(초기 기준): 백오프 만료 → Claude 재시도 후 또 429 → 2차 백오프 10분
        clock.current = clock.current.addingTimeInterval(2 * 60)
        coordinator.refreshDueServices()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.last == [.codex, .claude, .antigravity])
        #expect(coordinator.consecutiveRateLimits[.claude] == 2)
        #expect(coordinator.backoffUntil[.claude] == clock.current.addingTimeInterval(10 * 60))

        // 수동 '지금 새로고침'은 백오프와 무관하게 허용되며 성공 시 백오프 초기화
        await mode.set(false)
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.consecutiveRateLimits[.claude] == 0)
        #expect(coordinator.backoffUntil[.claude] == nil)
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 75, resetsAt: nil))
    }

    @Test func transientFailureKeepsRecentOkThenExpiresAndNeedsLoginOverridesImmediately() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = RefreshCoordinator(defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        let t0 = Date(timeIntervalSince1970: 30_000_000)
        // 1) 정상 조회(82%)
        coordinator.applyIfNewer(.init(
            readings: [QuotaReading(service: .claude, status: .ok(remainingPercent: 82, resetsAt: nil), fetchedAt: t0)],
            updatedAt: t0, sequence: 1
        ))
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 82, resetsAt: nil))
        #expect(coordinator.model.staleFailures[.claude] == nil)

        // 2) 5분 뒤 429 발생 → 20분 이내이므로 메뉴바 82% 유지 + staleFailures 기록
        let t5 = t0.addingTimeInterval(5 * 60)
        let rateLimitText = "HTTP 429"
        coordinator.applyIfNewer(.init(
            readings: [QuotaReading(service: .claude, status: .failed(rateLimitText), fetchedAt: t5, isRateLimited: true)],
            updatedAt: t5, sequence: 2
        ))
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 82, resetsAt: nil))
        #expect(coordinator.model.reading(for: .claude)?.fetchedAt == t0)
        #expect(coordinator.model.staleFailures[.claude] == rateLimitText)

        // 3) 21분 뒤에도 계속 실패 → 유효 시간(20분) 초과로 '-' 전환 및 staleFailures 해제
        let t21 = t0.addingTimeInterval(21 * 60)
        coordinator.applyIfNewer(.init(
            readings: [QuotaReading(service: .claude, status: .failed(rateLimitText), fetchedAt: t21, isRateLimited: true)],
            updatedAt: t21, sequence: 3
        ))
        #expect(coordinator.model.reading(for: .claude)?.status == .failed(rateLimitText))
        #expect(coordinator.model.staleFailures[.claude] == nil)

        // 4) 다시 정상 조회 후 1분 뒤 .needsLogin → 직전 값이 최신이어도 즉시 '?'로 덮어씀
        let t22 = t0.addingTimeInterval(22 * 60)
        coordinator.applyIfNewer(.init(
            readings: [QuotaReading(service: .claude, status: .ok(remainingPercent: 90, resetsAt: nil), fetchedAt: t22)],
            updatedAt: t22, sequence: 4
        ))
        let t23 = t0.addingTimeInterval(23 * 60)
        coordinator.applyIfNewer(.init(
            readings: [QuotaReading(service: .claude, status: .needsLogin("HTTP 401"), fetchedAt: t23)],
            updatedAt: t23, sequence: 5
        ))
        #expect(coordinator.model.reading(for: .claude)?.status == .needsLogin("HTTP 401"))
        #expect(coordinator.model.staleFailures[.claude] == nil)
    }

    @Test func sleepDuringRefreshSkipsScheduleAndWakeRefreshes() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = NotificationCenter()
        let counter = FetchCounter()
        let clock = TestClock(Date())
        let quotaRefresher = QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            try? await Task.sleep(for: .milliseconds(80))
            return services.map {
                QuotaReading(service: $0, status: .ok(remainingPercent: 80, resetsAt: nil), fetchedAt: clock.current)
            }
        }
        let coordinator = RefreshCoordinator(
            refresher: quotaRefresher, defaults: defaults, center: center, wakeDelay: 0.1
        )
        coordinator.now = { clock.current }
        coordinator.autoRefresher.start()
        defer { coordinator.stop() }

        coordinator.refresh()
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.autoRefresher.nextFireDate == nil, "잠든 동안에는 예약하지 않음")
        #expect(await counter.count == 1)

        clock.current = clock.current.addingTimeInterval(2 * 60)  // 2분 잠들었다 깨어남
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await waitUntil { !coordinator.model.isRefreshing && coordinator.autoRefresher.nextFireDate != nil }
        #expect(await counter.count == 2)
    }

    @Test func manualRefreshDuringWakeDelayDoesNotDuplicateFetch() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = NotificationCenter()
        let counter = FetchCounter()
        let quotaRefresher = QuotaRefresher { services in
            await counter.hit(services)
            try? await Task.sleep(for: .milliseconds(30))
            return [QuotaReading(service: .codex, status: .ok(remainingPercent: 90, resetsAt: nil))]
        }
        let coordinator = RefreshCoordinator(
            refresher: quotaRefresher, defaults: defaults, center: center, wakeDelay: 0.12
        )
        coordinator.autoRefresher.start()
        defer { coordinator.stop() }

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(250))
        #expect(await counter.count == 1, "깨어남 예약이 취소돼 중복 조회가 없어야 함")
    }

    @Test func togglingServiceOffHidesImmediatelyWithoutFetchingAndKeepsLastOne() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let counter = FetchCounter()
        var modelChanges = 0
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 50, resetsAt: nil)) }
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter()) {
            modelChanges += 1
        }
        defer { coordinator.stop() }

        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.count == 1)
        let changesAfterInitial = modelChanges

        coordinator.setService(.antigravity, enabled: false)
        #expect(coordinator.model.enabledServices == [.codex, .claude])
        #expect(coordinator.model.reading(for: .antigravity) == nil)
        #expect(defaults.stringArray(forKey: ServicePreferences.defaultsKey) == ["codex", "claude"])
        #expect(modelChanges == changesAfterInitial + 1)
        #expect(await counter.count == 1, "서비스를 끌 때는 새로 조회하지 않음")

        coordinator.setService(.claude, enabled: false)
        #expect(coordinator.model.enabledServices == [.codex])

        // 마지막 1개 서비스는 끌 수 없다.
        let changesAtOne = modelChanges
        coordinator.setService(.codex, enabled: false)
        #expect(coordinator.model.enabledServices == [.codex])
        #expect(modelChanges == changesAtOne)
    }

    /// 남은 양 ↔ 사용량 전환은 메뉴바를 바로 다시 그리고 저장하되, 새로 조회하지 않는다.
    @Test func usageDisplayRedrawsAndPersistsWithoutFetching() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let counter = FetchCounter()
        var modelChanges = 0
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 70, resetsAt: nil)) }
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter()) {
            modelChanges += 1
        }
        defer { coordinator.stop() }
        #expect(coordinator.model.usageDisplay == .remaining, "기본은 남은 양")

        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        let changesAfterInitial = modelChanges

        coordinator.setUsageDisplay(.used)
        #expect(coordinator.model.usageDisplay == .used)
        #expect(modelChanges == changesAfterInitial + 1)
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 70, resetsAt: nil))
        #expect(await counter.count == 1)

        coordinator.setUsageDisplay(.used)
        #expect(modelChanges == changesAfterInitial + 1, "같은 값을 다시 고르면 다시 그리지 않음")

        let relaunched = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { relaunched.stop() }
        #expect(relaunched.model.usageDisplay == .used, "앱을 다시 켜도 유지")
    }

    /// 메뉴바 표시 방식(기본 ↔ 초미니) 전환은 메뉴바를 바로 다시 그리고 저장하되, 새로 조회하지 않는다.
    @Test func menuBarStyleRedrawsAndPersistsWithoutFetching() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let counter = FetchCounter()
        var modelChanges = 0
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 84, resetsAt: nil)) }
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter()) {
            modelChanges += 1
        }
        defer { coordinator.stop() }
        #expect(coordinator.model.menuBarStyle == .standard, "기본은 가로 1줄")

        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        let changesAfterInitial = modelChanges

        coordinator.setMenuBarStyle(.compact)
        #expect(coordinator.model.menuBarStyle == .compact)
        #expect(modelChanges == changesAfterInitial + 1)
        #expect(await counter.count == 1, "표시 방식 변경은 네트워크 조회를 일으키지 않음")

        coordinator.setMenuBarStyle(.compact)
        #expect(modelChanges == changesAfterInitial + 1, "같은 값을 다시 고르면 다시 그리지 않음")

        let relaunched = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { relaunched.stop() }
        #expect(relaunched.model.menuBarStyle == .compact, "앱을 다시 켜도 유지")
    }

    @Test func enablingServiceMidFlightShowsPendingImmediatelyThenFetchesMissing() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex"], forKey: ServicePreferences.defaultsKey)

        let counter = FetchCounter()
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            try? await Task.sleep(for: .milliseconds(80))
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 70, resetsAt: nil)) }
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        #expect(coordinator.model.enabledServices == [.codex])
        coordinator.refresh()
        try? await Task.sleep(for: .milliseconds(20))

        // 조회 도중 Claude 켜기 → 즉시 목록에 추가되고 결과 전까지 nil(…), 끝나면 두 서비스 모두 채워진다.
        coordinator.setService(.claude, enabled: true)
        #expect(coordinator.model.enabledServices == [.codex, .claude])
        #expect(coordinator.model.reading(for: .claude) == nil)

        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 70, resetsAt: nil))
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 70, resetsAt: nil))
        #expect(await counter.batches == [[.codex], [.claude]])
    }

    @Test func disablingServiceMidFlightDoesNotResurrectItsReading() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex", "claude"], forKey: ServicePreferences.defaultsKey)

        let refresher = QuotaRefresher { services in
            try? await Task.sleep(for: .milliseconds(80))
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 60, resetsAt: nil)) }
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        coordinator.refresh()
        try? await Task.sleep(for: .milliseconds(20))
        coordinator.setService(.claude, enabled: false)

        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.model.enabledServices == [.codex])
        #expect(coordinator.model.readings.map(\.service) == [.codex])
    }

    /// 조회가 없을 때 서비스를 켜면 그 서비스만 조회하고, 다른 서비스 값과 `마지막 갱신`은 그대로 둔다.
    @Test func enablingServiceFetchesOnlyThatServiceAndKeepsOthers() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex", "claude"], forKey: ServicePreferences.defaultsKey)

        let counter = FetchCounter()
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            try? await Task.sleep(for: .milliseconds(20))
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 40, resetsAt: nil)) }
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        let fullUpdate = try #require(coordinator.model.lastUpdated)
        let fullNext = coordinator.autoRefresher.nextFireDate

        for on in [true, false, true] {
            coordinator.setService(.antigravity, enabled: on)
            await waitUntil { !coordinator.model.isRefreshing }
        }

        #expect(await counter.batches == [[.codex, .claude], [.antigravity], [.antigravity]])
        #expect(coordinator.model.readings.map(\.service) == [.codex, .claude, .antigravity])
        #expect(coordinator.model.lastUpdated == fullUpdate, "일부만 조회했으므로 마지막 갱신 시각은 그대로")
        #expect(coordinator.autoRefresher.nextFireDate == fullNext, "다음 자동 갱신은 전체 조회 기준 그대로")
    }

    /// 직전 값 유지 기한(마지막 정상 조회 + 20분)이 되면 다음 조회를 기다리지 않고 `-`로 바꾼다.
    @Test func staleReadingTurnsToFailureAtLimitWithoutFetching() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["claude"], forKey: ServicePreferences.defaultsKey)
        let clock = TestClock(Date(timeIntervalSince1970: 40_000_000))
        let counter = FetchCounter()
        let limiter = RateLimitSwitch()
        let refresher = makeRateLimitedRefresher(clock: clock, counter: counter, limiter: limiter)
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        coordinator.now = { clock.current }
        defer { coordinator.stop() }
        let t0 = clock.current

        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }

        // +18분 수동 새로고침에서 429 → 75% 유지. 다음 조회(+23분)보다 유지 기한(+20분)이 먼저 예약된다.
        await limiter.set(true)
        clock.current = t0.addingTimeInterval(18 * 60)
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 75, resetsAt: nil))
        #expect(coordinator.model.staleFailures[.claude] == "HTTP 429")
        #expect(coordinator.autoRefresher.nextFireDate == t0.addingTimeInterval(20 * 60))

        // +20분 타이머: 조회 없이 '-'로 바꾸고 다음 예약은 백오프가 끝나는 +23분
        clock.current = t0.addingTimeInterval(20 * 60)
        let fetchesBefore = await counter.batches.count
        coordinator.refreshDueServices()
        #expect(await counter.batches.count == fetchesBefore)
        #expect(coordinator.model.reading(for: .claude)?.status == .failed("HTTP 429"))
        #expect(coordinator.model.staleFailures[.claude] == nil)
        #expect(coordinator.autoRefresher.nextFireDate == t0.addingTimeInterval(23 * 60))
    }

    /// 5시간 창 초기화 시각이 지나면 옛 %는 틀린 값이므로 유지하지 않는다(다른 서비스 결과가 올 때도 확인).
    @Test func staleReadingIsDroppedOnceWindowResets() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = RefreshCoordinator(defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }
        let t0 = Date(timeIntervalSince1970: 30_000_000)
        func failed(_ at: Date) -> QuotaReading {
            QuotaReading(service: .claude, status: .failed("HTTP 429"), fetchedAt: at, isRateLimited: true)
        }

        // 초기화(+1분)가 이미 지난 뒤 429 → 유지하지 않고 바로 '-'
        coordinator.applyIfNewer(.init(
            readings: [QuotaReading(service: .claude, status: .ok(remainingPercent: 3, resetsAt: t0.addingTimeInterval(60)), fetchedAt: t0)],
            updatedAt: t0, sequence: 1))
        coordinator.applyIfNewer(.init(readings: [failed(t0.addingTimeInterval(300))], updatedAt: t0.addingTimeInterval(300), sequence: 2))
        #expect(coordinator.model.reading(for: .claude)?.status == .failed("HTTP 429"))
        #expect(coordinator.model.staleFailures[.claude] == nil)

        // 초기화(+20분 전인 +15분) 전 429 → 유지, 초기화 뒤 다른 서비스 결과가 오면 Claude도 '-'
        let t1 = t0.addingTimeInterval(3600)
        coordinator.applyIfNewer(.init(
            readings: [QuotaReading(service: .claude, status: .ok(remainingPercent: 3, resetsAt: t1.addingTimeInterval(15 * 60)), fetchedAt: t1)],
            updatedAt: t1, sequence: 3))
        coordinator.applyIfNewer(.init(readings: [failed(t1.addingTimeInterval(300))], updatedAt: t1.addingTimeInterval(300), sequence: 4))
        #expect(coordinator.model.staleFailures[.claude] == "HTTP 429")
        let t16 = t1.addingTimeInterval(16 * 60)
        coordinator.applyIfNewer(.init(
            readings: [QuotaReading(service: .codex, status: .ok(remainingPercent: 50, resetsAt: nil), fetchedAt: t16)],
            updatedAt: t16, sequence: 5))
        #expect(coordinator.model.reading(for: .claude)?.status == .failed("HTTP 429"))
        #expect(coordinator.model.staleFailures[.claude] == nil)
    }

    /// 429 백오프 중인 서비스를 껐다 켜면 다시 조회하지 않고(백오프 연장 방지) 끄기 전 표시를 되살린다.
    @Test func reenablingBackedOffServiceRestoresWithoutFetching() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock(Date())
        let counter = FetchCounter()
        let limiter = RateLimitSwitch()
        let refresher = makeRateLimitedRefresher(clock: clock, counter: counter, limiter: limiter)
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        coordinator.now = { clock.current }
        defer { coordinator.stop() }

        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        await limiter.set(true)
        clock.current = clock.current.addingTimeInterval(60)
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.consecutiveRateLimits[.claude] == 1)
        #expect(coordinator.model.staleFailures[.claude] == "HTTP 429")

        coordinator.setService(.claude, enabled: false)
        #expect(coordinator.model.reading(for: .claude) == nil)
        #expect(coordinator.model.staleFailures[.claude] == nil)
        coordinator.setService(.claude, enabled: true)
        await waitUntil { !coordinator.model.isRefreshing }

        #expect(await counter.batches.count == 2, "백오프 중에는 다시 켜도 조회하지 않음")
        #expect(coordinator.consecutiveRateLimits[.claude] == 1)
        #expect(coordinator.model.readings.map(\.service) == [.codex, .claude, .antigravity])
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 75, resetsAt: nil))
        #expect(coordinator.model.staleFailures[.claude] == "HTTP 429")
        #expect(coordinator.autoRefresher.nextFireDate != nil)
    }

    /// 잠자기 복귀 때 1분 안에 조회한 서비스는 건너뛴다(짧은 잠자기 뒤 연속 호출로 429가 나는 것을 막음).
    @Test func wakeSkipsServicesAttemptedWithinAMinute() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock(Date(timeIntervalSince1970: 50_000_000))
        let counter = FetchCounter()
        let refresher = makeRateLimitedRefresher(clock: clock, counter: counter, limiter: RateLimitSwitch())
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        coordinator.now = { clock.current }
        defer { coordinator.stop() }
        let t0 = clock.current

        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }

        clock.current = t0.addingTimeInterval(30)
        coordinator.refreshAfterWake()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.count == 1, "30초 전에 조회했으므로 다시 부르지 않음")
        #expect(coordinator.autoRefresher.nextFireDate == t0.addingTimeInterval(2 * 60))

        clock.current = t0.addingTimeInterval(90)
        coordinator.refreshAfterWake()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.last == [.codex, .claude, .antigravity])
    }

    /// 가짜 시계가 과거여도 자동 갱신 타이머가 0초로 되풀이되지 않는다(시험이 부르지 않은 조회가 생기지 않음).
    @Test func fakeClockDoesNotTriggerUnrequestedRefreshes() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock(Date(timeIntervalSince1970: 20_000_000))
        let counter = FetchCounter()
        let refresher = makeRateLimitedRefresher(clock: clock, counter: counter, limiter: RateLimitSwitch())
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        coordinator.now = { clock.current }
        defer { coordinator.stop() }

        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        clock.current = clock.current.addingTimeInterval(2 * 60)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await counter.batches.count == 1)
    }

    /// 네트워크 복구 시 실패(`.failed`)·비429 직전값 유지 서비스만 재조회하고, 정상(`.ok`)·재승인(`?`)·429 백오프 서비스는 건너뛴다.
    @Test func networkReconnectRetriesOnlyRecoverableNonBackedOffServices() async {
        actor Phase {
            var step = 0
            func set(_ v: Int) { step = v }
        }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock(Date(timeIntervalSince1970: 60_000_000))
        let counter = FetchCounter()
        let phase = Phase()
        let refresher = QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            let currentStep = await phase.step
            return services.map { service in
                switch (currentStep, service) {
                case (0, .codex):
                    return QuotaReading(service: .codex, status: .ok(remainingPercent: 70, resetsAt: nil), fetchedAt: clock.current)
                case (0, .claude):
                    return QuotaReading(service: .claude, status: .failed("네트워크 오류"), fetchedAt: clock.current)
                case (0, .antigravity):
                    return QuotaReading(service: .antigravity, status: .needsLogin("agy 로그인 필요"), fetchedAt: clock.current)
                case (2, .claude):
                    return QuotaReading(service: .claude, status: .failed("HTTP 429"), fetchedAt: clock.current, isRateLimited: true)
                case (2, .codex):
                    return QuotaReading(service: .codex, status: .failed("네트워크 오류"), fetchedAt: clock.current)
                default:
                    return QuotaReading(service: service, status: .ok(remainingPercent: 88, resetsAt: nil), fetchedAt: clock.current)
                }
            }
        }
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: NotificationCenter(),
            networkReconnectDelay: 0.05, monitorNetwork: false
        )
        coordinator.now = { clock.current }
        defer { coordinator.stop() }

        // 1) 초기 조회: Codex = 정상(70%), Claude = 네트워크 실패(-), Antigravity = 재승인 필요(?)
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }

        // 2) 네트워크 복구 → 실패한 Claude만 재조회해 정상(88%)으로 회복
        await phase.set(1)
        coordinator.refreshAfterNetworkReconnect()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.last == [.claude])
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 88, resetsAt: nil))

        // 3) Claude 429 백오프(직전값 유지) + Codex 네트워크 실패(직전값 유지) 상태에서 네트워크 복구
        //    → 429 백오프 중인 Claude는 건너뛰고 비429 직전값 유지 중인 Codex만 재조회
        clock.current = clock.current.addingTimeInterval(30)
        await phase.set(2)
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.isBackedOff(.claude, at: clock.current))
        #expect(coordinator.model.staleFailures[.codex] == "네트워크 오류")

        await phase.set(3)
        coordinator.refreshAfterNetworkReconnect()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.last == [.codex])
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 88, resetsAt: nil))
        #expect(coordinator.model.staleFailures[.codex] == nil)
    }

    /// 부팅 직후 오프라인으로 실패한 뒤 인터넷이 연결되면 5분 주기를 기다리지 않고 즉시 회복한다.
    @Test func bootOfflineThenReconnectRecoversImmediately() async {
        actor OnlineFlag {
            var online = false
            func set(_ v: Bool) { online = v }
        }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let flag = OnlineFlag()
        let counter = FetchCounter()
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            let isOnline = await flag.online
            return services.map { service in
                isOnline
                    ? QuotaReading(service: service, status: .ok(remainingPercent: 91, resetsAt: nil))
                    : QuotaReading(service: service, status: .failed("네트워크 오류"))
            }
        }
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: NotificationCenter(),
            networkReconnectDelay: 0.05, monitorNetwork: false
        )
        coordinator.start()
        defer { coordinator.stop() }

        coordinator.autoRefresher.handleNetworkPathSatisfied(false)
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.model.reading(for: .claude)?.status == .failed("네트워크 오류"))

        await flag.set(true)
        coordinator.autoRefresher.handleNetworkPathSatisfied(true)
        await waitUntil { coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 91, resetsAt: nil) }
        #expect(await counter.batches.count == 2)
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 91, resetsAt: nil))
        #expect(coordinator.model.reading(for: .antigravity)?.status == .ok(remainingPercent: 91, resetsAt: nil))
    }

    /// 최초 전체 조회 도중 Claude가 먼저 실패하고 다른 서비스가 늦게 끝나는 사이 네트워크가 복구돼도,
    /// 첫 묶음 종료 후 실패한 Claude만 새로 한 번 조회해 정상값으로 회복한다.
    @Test func networkReconnectDuringSlowInitialFetchRetriesFailedServiceAfterCompletion() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let counter = FetchCounter()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher(progressiveFetch: { services, onReading in
            await counter.hit(services)
            let isFirst = await counter.count == 1
            if isFirst {
                let claudeFailed = QuotaReading(service: .claude, status: .failed("네트워크 오류"))
                await onReading(claudeFailed)
                for await _ in gate { break }
                return [
                    QuotaReading(service: .codex, status: .ok(remainingPercent: 80, resetsAt: nil)),
                    claudeFailed,
                    QuotaReading(service: .antigravity, status: .ok(remainingPercent: 80, resetsAt: nil)),
                ]
            }
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 85, resetsAt: nil)) }
        })
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: NotificationCenter(),
            networkReconnectDelay: 0.05, monitorNetwork: false
        )
        coordinator.start()
        defer { coordinator.stop() }

        coordinator.autoRefresher.handleNetworkPathSatisfied(false)
        await waitUntil { coordinator.model.reading(for: .claude) != nil }
        #expect(coordinator.model.reading(for: .claude)?.status == .failed("네트워크 오류"))

        // 첫 조회가 아직 끝나기 전에 온라인 전환 후 복구 대기 시간이 지난다.
        coordinator.autoRefresher.handleNetworkPathSatisfied(true)
        try? await Task.sleep(for: .milliseconds(120))

        // 첫 묶음 완료를 풀어 주면 실패한 Claude만 새로 한 번 조회해 회복해야 한다.
        release.yield()
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(await counter.batches == [[.codex, .claude, .antigravity], [.claude]])
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 85, resetsAt: nil))
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 80, resetsAt: nil))
        #expect(coordinator.model.reading(for: .antigravity)?.status == .ok(remainingPercent: 80, resetsAt: nil))
    }

    /// 복구 대기 중 다른 서비스의 정기 조회가 시작돼도 실패한 서비스의 복구 예약은 취소되지 않는다.
    @Test func unrelatedPeriodicRefreshDoesNotCancelNetworkReconnect() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock(Date(timeIntervalSince1970: 70_000_000))
        let counter = FetchCounter()
        let refresher = QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            let isFirst = await counter.count == 1
            return services.map { service in
                if isFirst, service == .claude {
                    return QuotaReading(service: .claude, status: .failed("네트워크 오류"), fetchedAt: clock.current)
                }
                return QuotaReading(service: service, status: .ok(remainingPercent: 82, resetsAt: nil), fetchedAt: clock.current)
            }
        }
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: NotificationCenter(),
            networkReconnectDelay: 0.08, monitorNetwork: false
        )
        coordinator.now = { clock.current }
        coordinator.start()
        defer { coordinator.stop() }
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.model.reading(for: .claude)?.status == .failed("네트워크 오류"))

        // 복구 대기 중 시계를 120초로 옮겨 Codex·Antigravity 정기 조회를 시작한다.
        coordinator.autoRefresher.handleNetworkPathSatisfied(false)
        coordinator.autoRefresher.handleNetworkPathSatisfied(true)
        clock.current = clock.current.addingTimeInterval(2 * 60)
        coordinator.refreshDueServices()

        await waitUntil { coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 82, resetsAt: nil) }
        await waitUntil { !coordinator.model.isRefreshing }

        #expect(await counter.batches == [
            [.codex, .claude, .antigravity],
            [.codex, .antigravity],
            [.claude],
        ])
    }

    /// 복구 대기 중 새로 켠 서비스의 보충 조회도 다른 서비스의 복구 예약을 지우지 않는다.
    @Test func enablingServiceDoesNotCancelNetworkReconnectForOtherService() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex", "claude"], forKey: ServicePreferences.defaultsKey)
        let counter = FetchCounter()
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            let isFirst = await counter.count == 1
            return services.map { service in
                if isFirst, service == .claude {
                    return QuotaReading(service: .claude, status: .failed("네트워크 오류"))
                }
                return QuotaReading(service: service, status: .ok(remainingPercent: 79, resetsAt: nil))
            }
        }
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: NotificationCenter(),
            networkReconnectDelay: 0.08, monitorNetwork: false
        )
        coordinator.start()
        defer { coordinator.stop() }
        await waitUntil { !coordinator.model.isRefreshing }

        coordinator.autoRefresher.handleNetworkPathSatisfied(false)
        coordinator.autoRefresher.handleNetworkPathSatisfied(true)
        coordinator.setService(.antigravity, enabled: true)

        await waitUntil { coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 79, resetsAt: nil) }
        await waitUntil { !coordinator.model.isRefreshing }

        #expect(await counter.batches == [[.codex, .claude], [.antigravity], [.claude]])
        #expect(coordinator.model.reading(for: .antigravity)?.status == .ok(remainingPercent: 79, resetsAt: nil))
    }

    /// 정기 조회 진행 중 복구 요청이 겹칠 때 Codex의 실제 HTTP 429 한 건은 1회(5분)만 집계되고,
    /// 백오프 중 추가 호출은 0회이며 만료 후 실제 두 번째 연속 429는 2회(10분)가 된다.
    @Test func rateLimitDuringOverlappingPeriodicAndReconnectCountsOnce() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock(Date(timeIntervalSince1970: 80_000_000))
        let counter = FetchCounter()
        let (periodicGate, releasePeriodic) = AsyncStream<Void>.makeStream()
        let (claudeGate, releaseClaude) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            let batch = await counter.count
            if batch == 2 {
                for await _ in periodicGate { break }
            } else if batch == 3 {
                for await _ in claudeGate { break }
            }
            return services.map { service in
                if batch == 1, service != .antigravity {
                    return QuotaReading(service: service, status: .failed("네트워크 오류"), fetchedAt: clock.current)
                }
                if (batch == 2 || batch == 5), service == .codex {
                    return QuotaReading(
                        service: .codex, status: .failed("HTTP 429"), fetchedAt: clock.current, isRateLimited: true
                    )
                }
                return QuotaReading(service: service, status: .ok(remainingPercent: 80, resetsAt: nil), fetchedAt: clock.current)
            }
        }
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: NotificationCenter(),
            networkReconnectDelay: 0.05, monitorNetwork: false
        )
        coordinator.now = { clock.current }
        coordinator.start()
        defer { coordinator.stop() }
        await waitUntil { !coordinator.model.isRefreshing }

        // t=+120초: Codex·Antigravity 정기 조회 시작(진행 중) + 복구 요청 발생
        let t120 = clock.current.addingTimeInterval(2 * 60)
        clock.current = t120
        coordinator.refreshDueServices()
        await waitUntilAsync { await counter.count == 2 }

        coordinator.autoRefresher.handleNetworkPathSatisfied(false)
        coordinator.autoRefresher.handleNetworkPathSatisfied(true)
        try? await Task.sleep(for: .milliseconds(100))

        // Codex 429를 담은 정기 조회가 먼저 끝나고, 이어서 Claude 조회가 끝난다.
        releasePeriodic.yield()
        await waitUntilAsync { await counter.count == 3 }
        releaseClaude.yield()
        await waitUntil { !coordinator.model.isRefreshing }

        #expect(await counter.batches == [
            [.codex, .claude, .antigravity],
            [.codex, .antigravity],
            [.claude],
        ])
        #expect(coordinator.consecutiveRateLimits[.codex] == 1)
        #expect(coordinator.backoffUntil[.codex] == t120.addingTimeInterval(5 * 60))
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 80, resetsAt: nil))

        // 첫 백오프 중(t=+240초) 정기 조회·복구 요청 모두 Codex를 추가 호출하지 않는다.
        clock.current = t120.addingTimeInterval(2 * 60)
        coordinator.refreshDueServices()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.last == [.antigravity])
        coordinator.refreshAfterNetworkReconnect()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.count == 4, "백오프 중인 Codex는 복구 시에도 건너뜀")

        // 첫 백오프 만료(t=+420초) 후 실제 두 번째 연속 429는 횟수 2, 대기 10분이 된다.
        let t420 = t120.addingTimeInterval(5 * 60)
        clock.current = t420
        coordinator.refreshDueServices()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.batches.count == 5)
        #expect((await counter.batches.last)?.contains(.codex) == true)
        #expect(coordinator.consecutiveRateLimits[.codex] == 2)
        #expect(coordinator.backoffUntil[.codex] == t420.addingTimeInterval(10 * 60))
    }

    /// 진행 중 부분 조회에 수동 전체 새로고침이 겹쳐 `QuotaRefresher`가 결과를 합칠 때도
    /// 이미 반영한 Codex HTTP 429는 원천 순번으로 걸러져 1회(5분)만 집계된다.
    @Test func overlappingManualRefreshDoesNotDoubleCountRateLimit() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock(Date(timeIntervalSince1970: 85_000_000))
        let counter = FetchCounter()
        let (periodicGate, releasePeriodic) = AsyncStream<Void>.makeStream()
        let (claudeGate, releaseClaude) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            let batch = await counter.count
            if batch == 2 {
                for await _ in periodicGate { break }
            } else if batch == 3 {
                for await _ in claudeGate { break }
            }
            return services.map { service in
                if batch == 2, service == .codex {
                    return QuotaReading(
                        service: .codex, status: .failed("HTTP 429"), fetchedAt: clock.current, isRateLimited: true
                    )
                }
                return QuotaReading(service: service, status: .ok(remainingPercent: 80, resetsAt: nil), fetchedAt: clock.current)
            }
        }
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: NotificationCenter(), monitorNetwork: false
        )
        coordinator.now = { clock.current }
        coordinator.start()
        defer { coordinator.stop() }
        await waitUntil { !coordinator.model.isRefreshing }

        let t120 = clock.current.addingTimeInterval(2 * 60)
        clock.current = t120
        coordinator.refreshDueServices()
        await waitUntilAsync { await counter.count == 2 }

        // 정기 조회([codex, antigravity]) 진행 중 수동 전체 새로고침 → claude만 새로 조회하고 결과를 병합한다.
        coordinator.refresh()
        await waitUntilAsync { await counter.count == 3 }

        releasePeriodic.yield()
        try? await Task.sleep(for: .milliseconds(50))
        releaseClaude.yield()
        await waitUntil { !coordinator.model.isRefreshing }

        #expect(await counter.batches == [
            [.codex, .claude, .antigravity],
            [.codex, .antigravity],
            [.claude],
        ])
        #expect(coordinator.consecutiveRateLimits[.codex] == 1)
        #expect(coordinator.backoffUntil[.codex] == t120.addingTimeInterval(5 * 60))
    }

    /// 재단절·잠자기·정지 시 보류된 복구 예약이 무효화되고, 복구 후 이미 새로 조회한 서비스는 중복 호출하지 않는다.
    @Test func networkReconnectInvalidationAndDeduplicationAfterReconnect() async {
        // 1) 진행 중 조회 도중 보류된 복구 요청은 조회가 끝나기 전에 재단절되면 실행되지 않는다.
        do {
            let (defaults, suite) = makeDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let counter = FetchCounter()
            let (gate, release) = AsyncStream<Void>.makeStream()
            let refresher = QuotaRefresher { services in
                await counter.hit(services)
                for await _ in gate { break }
                return services.map { QuotaReading(service: $0, status: .failed("네트워크 오류")) }
            }
            let coordinator = RefreshCoordinator(
                refresher: refresher, defaults: defaults, center: NotificationCenter(),
                networkReconnectDelay: 0.04, monitorNetwork: false
            )
            coordinator.start()
            defer { coordinator.stop() }
            await waitUntilAsync { await counter.count == 1 }

            coordinator.autoRefresher.handleNetworkPathSatisfied(false)
            coordinator.autoRefresher.handleNetworkPathSatisfied(true)
            try? await Task.sleep(for: .milliseconds(100))
            // 조회가 끝나기 전에 다시 오프라인으로 전환 → 보류된 복구 무효화
            coordinator.autoRefresher.handleNetworkPathSatisfied(false)
            release.yield()
            await waitUntil { !coordinator.model.isRefreshing }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(await counter.count == 1, "재단절 후에는 보류된 복구 재조회가 실행되지 않아야 함")
        }

        // 2) 진행 중 조회 도중 보류된 복구 요청은 잠자기(willSleep) 또는 정지(stop) 시 실행되지 않는다.
        do {
            let (defaults, suite) = makeDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let center = NotificationCenter()
            let counter = FetchCounter()
            let (gate, release) = AsyncStream<Void>.makeStream()
            let refresher = QuotaRefresher { services in
                await counter.hit(services)
                for await _ in gate { break }
                return services.map { QuotaReading(service: $0, status: .failed("네트워크 오류")) }
            }
            let coordinator = RefreshCoordinator(
                refresher: refresher, defaults: defaults, center: center,
                networkReconnectDelay: 0.04, monitorNetwork: false
            )
            coordinator.start()
            defer { coordinator.stop() }
            await waitUntilAsync { await counter.count == 1 }

            coordinator.autoRefresher.handleNetworkPathSatisfied(false)
            coordinator.autoRefresher.handleNetworkPathSatisfied(true)
            try? await Task.sleep(for: .milliseconds(100))
            center.post(name: NSWorkspace.willSleepNotification, object: nil)
            release.yield()
            await waitUntil { !coordinator.model.isRefreshing }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(await counter.count == 1, "잠자기 진입 후에는 보류된 복구 재조회가 실행되지 않아야 함")
        }

        // 2-b) 진행 중 조회 도중 보류된 복구 요청은 stop() 시 실행되지 않는다.
        do {
            let (defaults, suite) = makeDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let counter = FetchCounter()
            let (gate, release) = AsyncStream<Void>.makeStream()
            let refresher = QuotaRefresher { services in
                await counter.hit(services)
                for await _ in gate { break }
                return services.map { QuotaReading(service: $0, status: .failed("네트워크 오류")) }
            }
            let coordinator = RefreshCoordinator(
                refresher: refresher, defaults: defaults, center: NotificationCenter(),
                networkReconnectDelay: 0.04, monitorNetwork: false
            )
            coordinator.start()
            await waitUntilAsync { await counter.count == 1 }

            coordinator.autoRefresher.handleNetworkPathSatisfied(false)
            coordinator.autoRefresher.handleNetworkPathSatisfied(true)
            try? await Task.sleep(for: .milliseconds(100))
            coordinator.stop()
            release.yield()
            await waitUntil { !coordinator.model.isRefreshing }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(await counter.count == 1, "stop() 후에는 보류된 복구 재조회가 실행되지 않아야 함")
        }

        // 3) 온라인 복구 이후 이미 새로 조회한 서비스는 여전히 실패해도 복구 타이머 만료 시 중복 호출하지 않는다.
        do {
            let (defaults, suite) = makeDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            let clock = TestClock(Date(timeIntervalSince1970: 90_000_000))
            let counter = FetchCounter()
            let refresher = QuotaRefresher(now: { clock.current }) { services in
                await counter.hit(services)
                let batch = await counter.count
                return services.map { service in
                    if batch == 1, service != .antigravity {
                        return QuotaReading(service: service, status: .failed("네트워크 오류"), fetchedAt: clock.current)
                    }
                    if batch == 2, service == .codex {
                        return QuotaReading(service: .codex, status: .failed("HTTP 500"), fetchedAt: clock.current)
                    }
                    return QuotaReading(service: service, status: .ok(remainingPercent: 80, resetsAt: nil), fetchedAt: clock.current)
                }
            }
            let coordinator = RefreshCoordinator(
                refresher: refresher, defaults: defaults, center: NotificationCenter(),
                networkReconnectDelay: 0.1, monitorNetwork: false
            )
            coordinator.now = { clock.current }
            coordinator.start()
            defer { coordinator.stop() }
            await waitUntil { !coordinator.model.isRefreshing }

            // 오프라인 → 온라인 전환 후, 복구 대기 중 Codex·Antigravity 정기 조회 실행(Codex는 500 실패)
            coordinator.autoRefresher.handleNetworkPathSatisfied(false)
            coordinator.autoRefresher.handleNetworkPathSatisfied(true)
            clock.current = clock.current.addingTimeInterval(2 * 60)
            coordinator.refreshDueServices()

            await waitUntil { coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 80, resetsAt: nil) }
            await waitUntil { !coordinator.model.isRefreshing }
            try? await Task.sleep(for: .milliseconds(120))

            // Codex는 복구 이후 이미 새로 조회했으므로 제외되고, 아직 조회되지 않은 Claude만 1회 재조회한다.
            #expect(await counter.batches == [
                [.codex, .claude, .antigravity],
                [.codex, .antigravity],
                [.claude],
            ])
        }
    }

    /// 복구 직후 최초 조회가 아직 끝나지 않은 상태에서 Claude를 껐다 켜면 보충 요청이 최초 조회에 합류할 뿐이므로,
    /// 최초 묶음 완료 후 실패한 Claude만 정확히 한 번 새로 조회해 정상값을 표시한다.
    @Test func togglingInFlightServiceRightAfterReconnectStillRetriesFailedService() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let counter = FetchCounter()
        let (initialGate, releaseInitial) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher(progressiveFetch: { services, onReading in
            await counter.hit(services)
            let isFirst = await counter.count == 1
            if isFirst {
                let claudeFailed = QuotaReading(service: .claude, status: .failed("네트워크 오류"))
                await onReading(claudeFailed)
                for await _ in initialGate { break }
                return [
                    QuotaReading(service: .codex, status: .ok(remainingPercent: 80, resetsAt: nil)),
                    claudeFailed,
                    QuotaReading(service: .antigravity, status: .ok(remainingPercent: 80, resetsAt: nil)),
                ]
            }
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 86, resetsAt: nil)) }
        })
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: NotificationCenter(),
            networkReconnectDelay: 0.05, monitorNetwork: false
        )
        coordinator.start()
        defer { coordinator.stop() }

        coordinator.autoRefresher.handleNetworkPathSatisfied(false)
        await waitUntil { coordinator.model.reading(for: .claude) != nil }
        #expect(coordinator.model.reading(for: .claude)?.status == .failed("네트워크 오류"))

        // 오프라인→온라인 전환 직후 조회 중인 Claude를 껐다 켠다(보충 요청은 최초 조회에 합류).
        coordinator.autoRefresher.handleNetworkPathSatisfied(true)
        coordinator.setService(.claude, enabled: false)
        coordinator.setService(.claude, enabled: true)
        try? await Task.sleep(for: .milliseconds(100))

        // 최초 묶음이 끝나면 Claude만 정확히 한 번 새로 조회해 정상값으로 회복해야 한다.
        releaseInitial.yield()
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(await counter.batches == [
            [.codex, .claude, .antigravity],
            [.claude],
        ])
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 86, resetsAt: nil))
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 80, resetsAt: nil))
        #expect(coordinator.model.reading(for: .antigravity)?.status == .ok(remainingPercent: 80, resetsAt: nil))
    }

    /// 복구 직후 단일 요청 안에 기존 진행 중 조회 합류 서비스와 새로 시작한 서비스가 섞여도,
    /// 실제로 새로 시작한 서비스만 중복 방지 대상에 넣고 합류한 실패 서비스만 복구 재조회한다.
    /// 계속 꺼 둔 서비스는 복구 시에도 호출하지 않는다.
    @Test func mixedJoinedAndFreshlyStartedAfterReconnectOnlyRetriesJoinedFailure() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock(Date(timeIntervalSince1970: 97_000_000))
        let counter = FetchCounter()
        let (periodicGate, releasePeriodic) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            let batch = await counter.count
            if batch == 1 {
                return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 80, resetsAt: nil), fetchedAt: clock.current) }
            }
            if batch == 2 {
                // t=+120초 정기 조회([codex, antigravity]) 진행 중 오프라인 실패로 끝날 예정.
                for await _ in periodicGate { break }
                return [
                    QuotaReading(service: .codex, status: .failed("네트워크 오류"), fetchedAt: clock.current),
                    QuotaReading(service: .antigravity, status: .ok(remainingPercent: 80, resetsAt: nil), fetchedAt: clock.current),
                ]
            }
            if batch == 3 {
                // 복구 후 단일 refresh() 요청으로 새로 시작한 Claude 조회는 서버 500 실패(복구 후 이미 시도됨).
                return services.map { QuotaReading(service: $0, status: .failed("HTTP 500"), fetchedAt: clock.current) }
            }
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 87, resetsAt: nil), fetchedAt: clock.current) }
        }
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: NotificationCenter(),
            networkReconnectDelay: 0.05, monitorNetwork: false
        )
        coordinator.now = { clock.current }
        coordinator.start()
        defer { coordinator.stop() }
        await waitUntil { !coordinator.model.isRefreshing }

        // t=+120초: Codex·Antigravity 정기 조회(batch 2) 시작, 진행 중 오프라인→온라인 전환.
        clock.current = clock.current.addingTimeInterval(2 * 60)
        coordinator.refreshDueServices()
        await waitUntilAsync { await counter.count == 2 }
        coordinator.autoRefresher.handleNetworkPathSatisfied(false)
        coordinator.autoRefresher.handleNetworkPathSatisfied(true)

        // 단일 refresh()로 [codex, claude, antigravity] 혼합 요청:
        // codex·antigravity는 복구 전 batch 2에 합류하고, claude만 복구 후 batch 3으로 새로 시작한다.
        coordinator.refresh()
        await waitUntilAsync { await counter.count == 3 }
        try? await Task.sleep(for: .milliseconds(80))

        releasePeriodic.yield()
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(100))

        // Claude는 복구 후 이미 새 조회(batch 3)를 시도했으므로 제외되고,
        // 복구 전 조회(batch 2)에서 실패(직전값 유지)한 Codex만 정확히 한 번 새로 조회(batch 4)해 회복한다.
        #expect(await counter.batches == [
            [.codex, .claude, .antigravity],
            [.codex, .antigravity],
            [.claude],
            [.codex],
        ])
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 87, resetsAt: nil))
        #expect(coordinator.model.staleFailures[.codex] == nil)
        #expect(coordinator.model.staleFailures[.claude] == "HTTP 500")

        // 계속 꺼 둔 서비스는 복구 시 호출되지 않는다.
        coordinator.setService(.claude, enabled: false)
        coordinator.autoRefresher.handleNetworkPathSatisfied(false)
        coordinator.autoRefresher.handleNetworkPathSatisfied(true)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(await counter.batches.count == 4, "계속 꺼 둔 서비스는 복구 시 호출하지 않음")
    }

    /// 잠자기에서 깨어난 직후 오프라인→온라인 복구가 먼저 실행돼 Codex만 재조회해도,
    /// 뒤이어 도착하는 잠자기 복귀 예약이 취소되지 않아 1분 이상 지난 Claude·Antigravity를 각 1회 조회한다.
    @Test func networkReconnectDoesNotCancelWakeRefreshForOtherServices() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock(Date(timeIntervalSince1970: 95_000_000))
        let center = NotificationCenter()
        let counter = FetchCounter()
        let refresher = QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            let batch = await counter.count
            return services.map { service in
                if batch == 1, service == .codex {
                    return QuotaReading(service: .codex, status: .failed("네트워크 오류"), fetchedAt: clock.current)
                }
                let pct = batch == 1 ? 80 : 88
                return QuotaReading(service: service, status: .ok(remainingPercent: pct, resetsAt: nil), fetchedAt: clock.current)
            }
        }
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: center,
            wakeDelay: 0.25, networkReconnectDelay: 0.05, monitorNetwork: false
        )
        coordinator.now = { clock.current }
        coordinator.start()
        defer { coordinator.stop() }
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.model.reading(for: .codex)?.status == .failed("네트워크 오류"))

        // 잠자기 → 75초 경과 후 깨어남 → 직후 오프라인→온라인 전환(복구 50ms < 깨어남 250ms).
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        clock.current = clock.current.addingTimeInterval(75)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        coordinator.autoRefresher.handleNetworkPathSatisfied(false)
        coordinator.autoRefresher.handleNetworkPathSatisfied(true)

        await waitUntilAsync { await counter.count == 3 }
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(await counter.batches == [
            [.codex, .claude, .antigravity],
            [.codex],
            [.claude, .antigravity],
        ])
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 88, resetsAt: nil))
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 88, resetsAt: nil))
        #expect(coordinator.model.reading(for: .antigravity)?.status == .ok(remainingPercent: 88, resetsAt: nil))
    }

    /// Codex 복구 조회가 잠자기 복귀 시점까지 끝나지 않고 진행 중이어도,
    /// 깨어남 조회는 진행 중인 Codex를 중복 호출하지 않고 Claude·Antigravity만 정확히 한 번 조회한다.
    @Test func wakeRefreshDuringInFlightReconnectSkipsInFlightServiceWithoutDroppingOthers() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = TestClock(Date(timeIntervalSince1970: 96_000_000))
        let center = NotificationCenter()
        let counter = FetchCounter()
        let (codexGate, releaseCodex) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher(now: { clock.current }) { services in
            await counter.hit(services)
            let batch = await counter.count
            if batch == 2 {
                for await _ in codexGate { break }
            }
            return services.map { service in
                if batch == 1, service == .codex {
                    return QuotaReading(service: .codex, status: .failed("네트워크 오류"), fetchedAt: clock.current)
                }
                let pct = batch == 1 ? 80 : 90
                return QuotaReading(service: service, status: .ok(remainingPercent: pct, resetsAt: nil), fetchedAt: clock.current)
            }
        }
        let coordinator = RefreshCoordinator(
            refresher: refresher, defaults: defaults, center: center,
            wakeDelay: 0.2, networkReconnectDelay: 0.04, monitorNetwork: false
        )
        coordinator.now = { clock.current }
        coordinator.start()
        defer { coordinator.stop() }
        await waitUntil { !coordinator.model.isRefreshing }

        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        clock.current = clock.current.addingTimeInterval(75)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        coordinator.autoRefresher.handleNetworkPathSatisfied(false)
        coordinator.autoRefresher.handleNetworkPathSatisfied(true)

        // Codex 복구 조회(batch 2)가 시작돼 아직 진행 중일 때 깨어남 타이머가 만료된다.
        await waitUntilAsync { await counter.count == 2 }
        await waitUntilAsync { await counter.count == 3 }
        releaseCodex.yield()
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(100))

        #expect(await counter.batches == [
            [.codex, .claude, .antigravity],
            [.codex],
            [.claude, .antigravity],
        ])
        #expect(coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 90, resetsAt: nil))
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 90, resetsAt: nil))
        #expect(coordinator.model.reading(for: .antigravity)?.status == .ok(remainingPercent: 90, resetsAt: nil))
    }

    /// 로그인 전 조회가 진행 중일 때 브라우저 로그인 완료(`refreshService`)가 도착하면,
    /// 로그인 전 조회에 합류해 `?`로 굳어지지 않고 종료 직후 새 조회를 1회 더 실행해 최신 %로 회복한다.
    @Test func postLoginRefreshDuringInFlightPreLoginFetchRetriesAfterCompletion() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["antigravity"], forKey: ServicePreferences.defaultsKey)

        let counter = FetchCounter()
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            let call = await counter.count
            if call == 1 {
                try? await Task.sleep(for: .milliseconds(120))
                return [QuotaReading(service: .antigravity, status: .needsLogin("agy login required"))]
            }
            return [QuotaReading(service: .antigravity, status: .ok(remainingPercent: 78, resetsAt: nil))]
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        coordinator.refresh()
        try? await Task.sleep(for: .milliseconds(30))
        // 로그인 전 조회가 아직 진행 중인 상태에서 로그인 완료 알림이 도착.
        coordinator.refreshService(.antigravity)

        await waitUntil {
            if case .ok(remainingPercent: 78, resetsAt: nil) = coordinator.model.reading(for: .antigravity)?.status {
                return !coordinator.model.isRefreshing
            }
            return false
        }
        #expect(await counter.batches == [[.antigravity], [.antigravity]])
        #expect(coordinator.model.reading(for: .antigravity)?.status == .ok(remainingPercent: 78, resetsAt: nil))
    }

    /// M1 회귀: 느린 최초 묶음 중 로그인 완료 → 서비스 끄기 → 다시 켜기 순서로 진행해도
    /// 기존 묶음에 합류해 `?`로 굳어지지 않고 종료 후 로그인 이후 새 조회를 1회 실행한다.
    /// 계속 숨겨 둔 경우에는 추가 조회를 하지 않는다.
    @Test func postLoginRefreshSurvivesToggleOffAndOnDuringSlowBatchAndSkipsWhileHidden() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex", "claude"], forKey: ServicePreferences.defaultsKey)

        let counter = FetchCounter()
        let (initialGate, releaseInitial) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher(progressiveFetch: { services, onReading in
            await counter.hit(services)
            let isFirst = await counter.count == 1
            if isFirst {
                let claudeNeedsLogin = QuotaReading(service: .claude, status: .needsLogin("HTTP 401"))
                await onReading(claudeNeedsLogin)
                for await _ in initialGate { break }
                return [
                    QuotaReading(service: .codex, status: .ok(remainingPercent: 100, resetsAt: nil)),
                    claudeNeedsLogin,
                ]
            }
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 82, resetsAt: nil)) }
        })
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        coordinator.refresh()
        await waitUntil { coordinator.model.reading(for: .claude)?.status == .needsLogin("HTTP 401") }
        // 최초 묶음(Codex)이 아직 진행 중인 상태에서 Claude 로그인 완료 → 끄기 → 다시 켜기(보충 요청은 최초 묶음에 합류)
        coordinator.refreshService(.claude)
        coordinator.setService(.claude, enabled: false)
        coordinator.setService(.claude, enabled: true)
        releaseInitial.finish()

        await waitUntil {
            coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 82, resetsAt: nil)
                && !coordinator.model.isRefreshing
        }
        #expect(await counter.batches == [[.codex, .claude], [.claude]])
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 82, resetsAt: nil))

        // 숨겨 둔 상태의 서비스는 로그인 완료가 와도 추가 조회하지 않는다.
        let callsBeforeHidden = await counter.count
        coordinator.setService(.claude, enabled: false)
        coordinator.refreshService(.claude)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await counter.count == callsBeforeHidden)
    }

    /// L1 회귀: 직전 조회가 HTTP 429로 백오프에 들어갔을 때 로그인 완료 자동 재조회가 만료 전 중복 호출하지 않고 만료 후 1회만 조회한다.
    @Test func postLoginRefreshRespectsRateLimitBackoffUntilExpiry() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["claude"], forKey: ServicePreferences.defaultsKey)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(5 * 60 + 5)
        let clock = TestClock(t0)
        let counter = FetchCounter()
        let refresher = QuotaRefresher(
            now: { clock.current },
            fetch: { services in
                await counter.hit(services)
                let n = await counter.count
                if n == 1 {
                    return [QuotaReading(service: .claude, status: .failed("HTTP 429"), fetchedAt: t0, isRateLimited: true)]
                }
                return [QuotaReading(service: .claude, status: .ok(remainingPercent: 85, resetsAt: nil), fetchedAt: t1)]
            }
        )
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        coordinator.now = { clock.current }
        defer { coordinator.stop() }

        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.isBackedOff(.claude, at: clock.current))

        // 백오프 중 로그인 완료가 도착해도 만료 전 자동 호출 0회
        coordinator.refreshService(.claude)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(await counter.count == 1)

        // 5분 백오프 만료 후 정기 조회에서 1회 정상 회복
        clock.current = t1
        coordinator.refreshDueServices()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(await counter.count == 2)
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 85, resetsAt: nil))
    }

    /// F5(L1 종료 경로) 회귀: 진행 중이던 조회가 HTTP 429로 끝날 때 로그인 완료 대기가 있었어도
    /// 즉시 재요청하지 않고, 만료 전 다른 서비스(Codex) 정기 조회가 끼어도 호출하지 않으며, 백오프 만료 후 1회 회복한다.
    @Test func postLoginRefreshDuringInFlight429WaitsUntilBackoffExpiry() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex", "claude"], forKey: ServicePreferences.defaultsKey)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(t0)
        let counter = FetchCounter()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher(
            now: { clock.current },
            fetch: { services in
                await counter.hit(services)
                let n = await counter.count
                if n == 1 {
                    for await _ in gate { break }
                    return services.map {
                        $0 == .claude
                            ? QuotaReading(service: .claude, status: .failed("HTTP 429"), fetchedAt: clock.current, isRateLimited: true)
                            : QuotaReading(service: $0, status: .ok(remainingPercent: 50, resetsAt: nil), fetchedAt: clock.current)
                    }
                }
                return services.map {
                    QuotaReading(service: $0, status: .ok(remainingPercent: 82, resetsAt: nil), fetchedAt: clock.current)
                }
            }
        )
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        coordinator.now = { clock.current }
        defer { coordinator.stop() }

        coordinator.refresh()
        try? await Task.sleep(for: .milliseconds(40))
        coordinator.refreshService(.claude)
        open.finish()
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await counter.batches == [[.codex, .claude]], "429 직후 자동 재요청 0회")
        #expect(coordinator.consecutiveRateLimits[.claude] == 1)

        // 만료 전 다른 서비스(Codex 2분 주기)만 조회돼도 Claude 대기분이 풀리지 않아야 한다.
        clock.current = t0.addingTimeInterval(130)
        coordinator.refreshDueServices()
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(await counter.batches == [[.codex, .claude], [.codex]])

        // 5분 백오프 만료 후 정기 조회 시 Claude가 1회 정상 회복한다.
        clock.current = t0.addingTimeInterval(305)
        coordinator.refreshDueServices()
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await counter.batches.flatMap { $0 }.filter { $0 == .claude }.count == 2)
        #expect(coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 82, resetsAt: nil))
    }

    /// M1 순열 회귀: 묶음 진행 중 로그인 완료 → 숨김 → 묶음 끝(추가 0회) → 나중에 켬(1회).
    @Test func postLoginRefreshHiddenWhileBatchFinishesThenShownOnce() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex", "claude"], forKey: ServicePreferences.defaultsKey)

        let counter = FetchCounter()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            if await counter.count == 1 {
                for await _ in gate { break }
                return [
                    QuotaReading(service: .codex, status: .ok(remainingPercent: 50, resetsAt: nil)),
                    QuotaReading(service: .claude, status: .needsLogin("401")),
                ]
            }
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 82, resetsAt: nil)) }
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        coordinator.refresh()
        try? await Task.sleep(for: .milliseconds(40))
        coordinator.refreshService(.claude)
        coordinator.setService(.claude, enabled: false)
        open.finish()
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await counter.batches == [[.codex, .claude]])

        coordinator.setService(.claude, enabled: true)
        await waitUntil {
            coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 82, resetsAt: nil)
                && !coordinator.model.isRefreshing
        }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await counter.batches == [[.codex, .claude], [.claude]])
    }

    /// M1 순열 회귀: 이미 숨긴 뒤 로그인 완료 → 묶음 중 다시 켬(합류) → 묶음 끝난 뒤 1회.
    @Test func postLoginRefreshCompletionArrivesAfterHideThenShownDuringBatch() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex", "claude"], forKey: ServicePreferences.defaultsKey)

        let counter = FetchCounter()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            if await counter.count == 1 {
                for await _ in gate { break }
                return services.map { QuotaReading(service: $0, status: .needsLogin("401")) }
            }
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 82, resetsAt: nil)) }
        }
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        defer { coordinator.stop() }

        coordinator.refresh()
        try? await Task.sleep(for: .milliseconds(40))
        coordinator.setService(.claude, enabled: false)
        coordinator.refreshService(.claude)
        coordinator.setService(.claude, enabled: true)
        try? await Task.sleep(for: .milliseconds(40))
        open.finish()
        await waitUntil {
            coordinator.model.reading(for: .claude)?.status == .ok(remainingPercent: 82, resetsAt: nil)
                && !coordinator.model.isRefreshing
        }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await counter.batches == [[.codex, .claude], [.claude]])
    }

    /// 백오프 중 로그인 완료 뒤 사용자가 수동 새로고침을 누르면 대기분이 중복 조회되지 않고 1회만 늘어난다.
    @Test func postLoginRefreshManualRefreshConsumesPending() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["claude"], forKey: ServicePreferences.defaultsKey)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(t0)
        let counter = FetchCounter()
        let refresher = QuotaRefresher(
            now: { clock.current },
            fetch: { services in
                await counter.hit(services)
                let n = await counter.count
                return services.map {
                    n == 1
                        ? QuotaReading(service: $0, status: .failed("HTTP 429"), fetchedAt: clock.current, isRateLimited: true)
                        : QuotaReading(service: $0, status: .ok(remainingPercent: 82, resetsAt: nil), fetchedAt: clock.current)
                }
            }
        )
        let coordinator = RefreshCoordinator(refresher: refresher, defaults: defaults, center: NotificationCenter())
        coordinator.now = { clock.current }
        defer { coordinator.stop() }

        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        coordinator.refreshService(.claude)
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await counter.batches.count == 2)
    }

    /// F3·F5 회귀: `RefreshCoordinator`의 로그인 상태 전이(미설치·실행 실패·진행 중·성공·시간 초과·취소·터미널 전환 성패·정상 조회 해제).
    @Test func loginStateTransitionsInCoordinator() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex"], forKey: ServicePreferences.defaultsKey)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-coord-login-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func makeExec(_ name: String, body: String, mode: Int = 0o700) throws -> String {
            let url = dir.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            return url.path
        }

        let okScript = try makeExec("ok", body: "exit 0")
        let slowScript = try makeExec("slow", body: "exec sleep 30")
        let nonExec = try makeExec("noexec", body: "exit 0", mode: 0o600)

        var locatedPath: String? = nil
        var terminalShouldOpen = false
        var terminalOpens = 0
        var beeps = 0

        let counter = FetchCounter()
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 91, resetsAt: nil)) }
        }
        let launcher = LoginLauncher(
            locate: { _ in locatedPath },
            terminalFallback: { _ in terminalOpens += 1; return terminalShouldOpen },
            timeout: 0.25,
            quickFailureThreshold: 0.05,
            killGrace: 0.1
        )
        let coordinator = RefreshCoordinator(
            refresher: refresher,
            defaults: defaults,
            center: NotificationCenter(),
            loginLauncher: launcher
        )
        coordinator.onBeep = { beeps += 1 }
        defer { coordinator.stop() }
        coordinator.model.readings = [QuotaReading(service: .codex, status: .needsLogin("HTTP 401"))]

        // 1) CLI 미설치: `.cliNotFound` 상태 + 경고음, 터미널 폴백 안 부름
        #expect(coordinator.startLogin(.codex) == .cliNotFound)
        #expect(coordinator.model.loginStates[.codex] == .cliNotFound)
        #expect(beeps == 1)
        #expect(terminalOpens == 0)

        // 2) 실행 실패 + 터미널 열기 실패: `.failed` 상태 + 경고음
        locatedPath = nonExec
        terminalShouldOpen = false
        #expect(coordinator.startLogin(.codex) == .launchFailed)
        #expect(coordinator.model.loginStates[.codex] == .failed)
        #expect(beeps == 2)
        #expect(terminalOpens == 1)

        // 3) 터미널 열기 실패 시 `.failed` 상태가 지워지지 않고 유지돼야 함(F3)
        #expect(coordinator.openLoginInTerminal(.codex) == .failed)
        #expect(coordinator.model.loginStates[.codex] == .failed)
        #expect(beeps == 3)

        // 4) 터미널 열기 성공 시에만 상태 해제
        terminalShouldOpen = true
        #expect(coordinator.openLoginInTerminal(.codex) == .opened)
        #expect(coordinator.model.loginStates[.codex] == nil)
        #expect(beeps == 3)

        // 5) 실행 실패 + 터미널 자동 폴백 성공: 즉시 상태 해제, 경고음 없음
        #expect(coordinator.startLogin(.codex) == .fellBackToTerminal)
        #expect(coordinator.model.loginStates[.codex] == nil)
        #expect(beeps == 3)

        // 6) 시간 초과: `.signingIn` → `.failed`
        locatedPath = slowScript
        #expect(coordinator.startLogin(.codex) == .started)
        #expect(coordinator.model.loginStates[.codex] == .signingIn)
        await waitUntil { coordinator.model.loginStates[.codex] == .failed }
        #expect(coordinator.model.loginStates[.codex] == .failed)

        // 7) 취소: 진행 중 상태를 즉시 비움
        #expect(coordinator.startLogin(.codex) == .started)
        #expect(coordinator.model.loginStates[.codex] == .signingIn)
        coordinator.cancelLogin(.codex)
        #expect(coordinator.model.loginStates[.codex] == nil)

        // 8) 성공: `.signingIn` → 해제 후 자동 재조회로 `.ok`
        locatedPath = okScript
        #expect(coordinator.startLogin(.codex) == .started)
        await waitUntil {
            coordinator.model.loginStates[.codex] == nil
                && coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 91, resetsAt: nil)
                && !coordinator.model.isRefreshing
        }
        #expect(await counter.batches == [[.codex]])

        // 9) 터미널 전환 시 CLI가 사라져 있으면 `.cliNotFound` + 경고음
        locatedPath = nil
        #expect(coordinator.openLoginInTerminal(.codex) == .cliNotFound)
        #expect(coordinator.model.loginStates[.codex] == .cliNotFound)
        #expect(beeps == 4)

        // 10) 정상(`.ok`) 결과가 반영되면 남아 있던 로그인 상태가 지워짐
        coordinator.refresh()
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.model.loginStates[.codex] == nil)

        // N4: 팝오버 닫힘 조건(성공 진행만 닫고, 즉시 오류 안내는 열린 채 유지)
        #expect(LoginLauncher.StartResult.started.closesPopover)
        #expect(LoginLauncher.StartResult.fellBackToTerminal.closesPopover)
        #expect(!LoginLauncher.StartResult.cliNotFound.closesPopover)
        #expect(!LoginLauncher.StartResult.launchFailed.closesPopover)
        #expect(LoginLauncher.TerminalOpenResult.opened.closesPopover)
        #expect(!LoginLauncher.TerminalOpenResult.cliNotFound.closesPopover)
        #expect(!LoginLauncher.TerminalOpenResult.failed.closesPopover)
    }

    /// N2 회귀: 로그인 대기 중 정기 조회가 정상(`%`)으로 회복되면 화면 상태뿐 아니라
    /// 백그라운드 로그인 프로세스도 즉시 종료하고, 이후 터미널 폴백이 열리지 않아야 한다.
    @Test func okReadingCancelsActiveBackgroundLoginWithoutTerminalFallback() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex"], forKey: ServicePreferences.defaultsKey)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-n2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pidFile = dir.appendingPathComponent("cli.pid")
        let script = dir.appendingPathComponent("slow-fail-cli")
        try Data("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec sleep 30\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        var terminalOpens = 0
        let launcher = LoginLauncher(
            locate: { _ in script.path },
            terminalFallback: { _ in terminalOpens += 1; return true },
            timeout: 10,
            quickFailureThreshold: 10,
            killGrace: 0.15
        )
        let refresher = QuotaRefresher { services in
            services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 77, resetsAt: nil)) }
        }
        let coordinator = RefreshCoordinator(
            refresher: refresher,
            defaults: defaults,
            center: NotificationCenter(),
            loginLauncher: launcher
        )
        defer { coordinator.stop() }
        coordinator.model.readings = [QuotaReading(service: .codex, status: .needsLogin("HTTP 401"))]

        #expect(coordinator.startLogin(.codex) == .started)
        #expect(coordinator.model.loginStates[.codex] == .signingIn)

        var childPID: pid_t?
        let pidDeadline = Date().addingTimeInterval(2)
        while childPID == nil && Date() < pidDeadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let parsed = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 0 {
                childPID = parsed
            } else {
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        let pid = try #require(childPID)

        coordinator.refresh()
        await waitUntil {
            coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 77, resetsAt: nil)
                && !coordinator.model.isRefreshing
        }
        #expect(coordinator.model.loginStates[.codex] == nil)

        var exited = false
        let exitDeadline = Date().addingTimeInterval(2)
        while Date() < exitDeadline {
            if Darwin.kill(pid, 0) != 0 { exited = true; break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(exited, "정상 조회 회복 시 백그라운드 로그인 프로세스도 즉시 종료돼야 함")
        try? await Task.sleep(for: .milliseconds(120))
        #expect(terminalOpens == 0, "정상 표시 중 터미널 폴백이 열리지 않아야 함")
    }

    /// N5 회귀: 여러 서비스를 함께 조회할 때 한 서비스가 `showEarly`로 먼저 정상(`%`)이 되면
    /// 나머지 서비스 조회가 끝나기 전에도 백그라운드 로그인을 즉시 취소해 터미널 폴백이 열리지 않아야 한다.
    @Test func earlyOkReadingCancelsActiveBackgroundLoginWhileOtherServiceInFlight() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["codex", "claude"], forKey: ServicePreferences.defaultsKey)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-n5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pidFile = dir.appendingPathComponent("cli.pid")
        let script = dir.appendingPathComponent("slow-cli")
        try Data("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec sleep 30\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        var terminalOpens = 0
        let launcher = LoginLauncher(
            locate: { _ in script.path },
            terminalFallback: { _ in terminalOpens += 1; return true },
            timeout: 10,
            quickFailureThreshold: 10,
            killGrace: 0.15
        )
        let (gate, releaseClaude) = AsyncStream<Void>.makeStream()
        let refresher = QuotaRefresher(progressiveFetch: { _, onReading in
            let codexOk = QuotaReading(service: .codex, status: .ok(remainingPercent: 77, resetsAt: nil))
            await onReading(codexOk)
            for await _ in gate { break }
            return [codexOk, QuotaReading(service: .claude, status: .ok(remainingPercent: 85, resetsAt: nil))]
        })
        let coordinator = RefreshCoordinator(
            refresher: refresher,
            defaults: defaults,
            center: NotificationCenter(),
            loginLauncher: launcher
        )
        defer {
            releaseClaude.finish()
            coordinator.stop()
        }
        coordinator.model.readings = [
            QuotaReading(service: .codex, status: .needsLogin("HTTP 401")),
            QuotaReading(service: .claude, status: .ok(remainingPercent: 85, resetsAt: nil)),
        ]

        #expect(coordinator.startLogin(.codex) == .started)
        #expect(coordinator.model.loginStates[.codex] == .signingIn)

        var childPID: pid_t?
        let pidDeadline = Date().addingTimeInterval(2)
        while childPID == nil && Date() < pidDeadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let parsed = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 0 {
                childPID = parsed
            } else {
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        let pid = try #require(childPID)

        coordinator.refresh()
        await waitUntil { coordinator.model.reading(for: .codex)?.status == .ok(remainingPercent: 77, resetsAt: nil) }
        #expect(coordinator.model.isRefreshing, "Claude 조회가 아직 진행 중이어야 함")
        #expect(coordinator.model.loginStates[.codex] == nil)

        var exited = false
        let exitDeadline = Date().addingTimeInterval(2)
        while Date() < exitDeadline {
            if Darwin.kill(pid, 0) != 0 { exited = true; break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(exited, "먼저 도착한 정상 결과(showEarly) 시점에 백그라운드 로그인도 즉시 종료돼야 함")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(terminalOpens == 0, "조기 정상 표시 뒤 터미널 폴백이 열리지 않아야 함")

        releaseClaude.finish()
        await waitUntil { !coordinator.model.isRefreshing }
    }

    /// F2·N4·N6 회귀: 로그인 진행 중·실패·미설치 상태에서 정기 조회가 일시 실패(`-`)나 조회 전(`…`)이어도
    /// 취소·터미널 복구 버튼이 화면에 그대로 유지되고, 정상(`.ok`)이 되면 숨겨진다.
    /// 단독 실행 시 첫 렌더 픽셀 차이에 영향을 받지 않도록 표시 조건 함수와 렌더링 이미지 높이를 함께 검증한다.
    @Test func loginControlsStayVisibleDuringTransientFailureAndHideOnOk() throws {
        // 1) 표시 조건 분기 직접 검증
        #expect(!PopoverView.showsLoginControls(status: .failed("network"), loginState: nil))
        #expect(!PopoverView.showsLoginControls(status: nil, loginState: nil))
        #expect(PopoverView.showsLoginControls(status: .needsLogin("401"), loginState: nil))
        for state in [QuotaModel.LoginState.signingIn, .failed, .cliNotFound] {
            #expect(PopoverView.showsLoginControls(status: .failed("network"), loginState: state))
            #expect(PopoverView.showsLoginControls(status: nil, loginState: state))
            #expect(PopoverView.showsLoginControls(status: .needsLogin("401"), loginState: state))
            #expect(!PopoverView.showsLoginControls(status: .ok(remainingPercent: 80, resetsAt: nil), loginState: state))
        }
        #expect(!PopoverView.showsLoginControls(status: .ok(remainingPercent: 80, resetsAt: nil), loginState: nil))

        // 2) 실제 팝오버 렌더링 높이 검증(버튼 줄이 추가되면 높이가 뚜렷하게 커짐)
        func renderHeight(_ model: QuotaModel) -> Int? {
            let renderer = ImageRenderer(content: PopoverView(model: model, onRefresh: {}, onQuit: {}))
            renderer.scale = 1
            return renderer.cgImage?.height
        }

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        func makeModel(status: QuotaStatus?, loginState: QuotaModel.LoginState?) -> QuotaModel {
            let m = QuotaModel()
            m.enabledServices = [.codex]
            m.readings = status.map { [QuotaReading(service: .codex, status: $0, fetchedAt: fixedDate)] } ?? []
            m.lastUpdated = fixedDate
            if let loginState { m.loginStates[.codex] = loginState }
            return m
        }

        let failedPlainHeight = try #require(renderHeight(makeModel(status: .failed("network"), loginState: nil)))
        let pendingPlainHeight = try #require(renderHeight(makeModel(status: nil, loginState: nil)))
        for state in [QuotaModel.LoginState.signingIn, .failed, .cliNotFound] {
            let failedWithControlsHeight = try #require(renderHeight(makeModel(status: .failed("network"), loginState: state)))
            #expect(failedWithControlsHeight > failedPlainHeight, "상태가 - 여도 \(state) 컨트롤은 보여야 함")
            let pendingWithControlsHeight = try #require(renderHeight(makeModel(status: nil, loginState: state)))
            #expect(pendingWithControlsHeight > pendingPlainHeight, "조회 전(…) 상태여도 \(state) 컨트롤은 보여야 함")
        }

        let okPlainHeight = try #require(renderHeight(makeModel(status: .ok(remainingPercent: 80, resetsAt: nil), loginState: nil)))
        let okWithStaleStateHeight = try #require(renderHeight(makeModel(status: .ok(remainingPercent: 80, resetsAt: nil), loginState: .failed)))
        #expect(okWithStaleStateHeight == okPlainHeight, "정상(%) 상태에서는 로그인 컨트롤을 숨겨야 함")
    }
}

@MainActor @Suite struct LoginLauncherTests {
    private func makeScript(_ body: String, shell: String = "/bin/sh") throws -> (dir: URL, script: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-launcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("fake-cli")
        try Data("#!\(shell)\n\(body)\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return (dir, script)
    }

    private func waitForPID(in file: URL, timeout: TimeInterval = 2) async -> pid_t? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
                return pid
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return nil
    }

    private func waitUntilProcessExits(_ pid: pid_t, timeout: TimeInterval = 2) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Darwin.kill(pid, 0) != 0 { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return Darwin.kill(pid, 0) != 0
    }

    @Test func resolvesTerminalApplication() {
        let url = LoginLauncher.terminalApplicationURL()
        #expect(url != nil)
        #expect(url?.lastPathComponent == "Terminal.app")
    }

    /// L2: 백그라운드 CLI 로그인이 실제로 stdin에서 EOF를 만나지 않고 열린 상태를 유지하며 0으로 끝나야 한다.
    @Test func backgroundLoginSucceedsWithoutOpeningTerminalAndKeepsStdinOpen() async throws {
        // POSIX select(2): stdin이 열려 있으면 0.15초 대기 후 비어 있음(exit 0), /dev/null(즉시 EOF)이면 즉시 읽기 가능(exit 9).
        let (dir, script) = try makeScript("""
            if [ -n "${SSH_CONNECTION:-}" ] || [ -n "${BROWSER:-}" ] || [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then exit 2; fi
            /usr/bin/python3 -c 'import select, sys; r, _, _ = select.select([0], [], [], 0.15); sys.exit(9 if r else 0)'
            """)
        defer { try? FileManager.default.removeItem(at: dir) }

        var fallbackCount = 0
        var completions: [LoginLauncher.Completion] = []
        let launcher = LoginLauncher(
            locate: { _ in script.path },
            terminalFallback: { _ in fallbackCount += 1; return true },
            timeout: 5
        )

        #expect(launcher.start(.claude) { completions.append($0) } == .started)
        let deadline = Date().addingTimeInterval(3)
        while completions.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(completions == [.succeeded], "stdin이 열려 있어야 exit 0(EOF면 exit 9)")
        #expect(fallbackCount == 0, "성공 시 터미널 폴백을 열지 않아야 함")
    }

    /// CLI가 빠르게 0이 아닌 종료 코드로 실패하면 자동으로 터미널 폴백을 실행한다.
    @Test func quickFailureFallsBackToTerminal() async throws {
        let (dir, script) = try makeScript("exit 1")
        defer { try? FileManager.default.removeItem(at: dir) }

        var fallbackServices: [Service] = []
        var completions: [LoginLauncher.Completion] = []
        let launcher = LoginLauncher(
            locate: { _ in script.path },
            terminalFallback: { fallbackServices.append($0); return true },
            timeout: 5,
            quickFailureThreshold: 10
        )

        #expect(launcher.start(.antigravity) { completions.append($0) } == .started)
        let deadline = Date().addingTimeInterval(3)
        while completions.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(completions == [.fellBackToTerminal])
        #expect(fallbackServices == [.antigravity])
    }

    /// L2: 로그인 제한 시간을 넘기면 터미널을 열지 않고 실제 자식 프로세스까지 종료한다.
    @Test func timeoutTerminatesProcessWithoutTerminalFallback() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-launcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appendingPathComponent("child.pid")
        let script = dir.appendingPathComponent("slow-cli")
        try Data("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec sleep 30\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        var fallbackCount = 0
        var completions: [LoginLauncher.Completion] = []
        let launcher = LoginLauncher(
            locate: { _ in script.path },
            terminalFallback: { _ in fallbackCount += 1; return true },
            timeout: 1.0,
            killGrace: 0.15
        )

        #expect(launcher.start(.codex) { completions.append($0) } == .started)
        let childPID = try #require(await waitForPID(in: pidFile))
        let deadline = Date().addingTimeInterval(3)
        while completions.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(completions == [.timedOut])
        #expect(fallbackCount == 0)
        #expect(await waitUntilProcessExits(childPID), "시간 초과 시 자식 프로세스가 실제로 종료돼야 함")
    }

    /// L2: 같은 서비스의 다시 로그인을 거듭 누르면 이전 자식 프로세스를 실제로 종료하고 새 시도만 완료 콜백을 호출한다.
    @Test func restartingSameServiceReplacesPriorAttempt() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-launcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appendingPathComponent("first.pid")
        let slowScript = dir.appendingPathComponent("slow-cli")
        try Data("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec sleep 30\n".utf8).write(to: slowScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: slowScript.path)

        let fastScript = dir.appendingPathComponent("fast-cli")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fastScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fastScript.path)

        var useFast = false
        var firstCompletions: [LoginLauncher.Completion] = []
        var secondCompletions: [LoginLauncher.Completion] = []
        let launcher = LoginLauncher(
            locate: { _ in useFast ? fastScript.path : slowScript.path },
            terminalFallback: { _ in false },
            timeout: 5,
            killGrace: 0.1
        )

        #expect(launcher.start(.claude) { firstCompletions.append($0) } == .started)
        let firstPID = try #require(await waitForPID(in: pidFile))
        useFast = true
        #expect(launcher.start(.claude) { secondCompletions.append($0) } == .started)

        let deadline = Date().addingTimeInterval(3)
        while secondCompletions.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(firstCompletions.isEmpty, "교체된 이전 시도는 완료 콜백을 호출하지 않음")
        #expect(secondCompletions == [.succeeded])
        #expect(await waitUntilProcessExits(firstPID), "교체된 이전 자식 프로세스가 실제로 종료돼야 함")
        launcher.cancelAll()
    }

    /// M2: 대기 중인 브라우저 로그인을 터미널 복구로 전환하면 기존 자식을 종료하고 터미널을 1회 연다.
    @Test func switchToTerminalCancelsBackgroundProcessAndOpensTerminal() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-launcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appendingPathComponent("stuck.pid")
        let script = dir.appendingPathComponent("stuck-cli")
        try Data("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec sleep 30\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        var fallbackServices: [Service] = []
        var completions: [LoginLauncher.Completion] = []
        let launcher = LoginLauncher(
            locate: { _ in script.path },
            terminalFallback: { fallbackServices.append($0); return true },
            timeout: 5,
            killGrace: 0.1
        )

        #expect(launcher.start(.codex) { completions.append($0) } == .started)
        let stuckPID = try #require(await waitForPID(in: pidFile))
        #expect(launcher.switchToTerminal(.codex) == .opened)
        #expect(fallbackServices == [.codex])
        #expect(await waitUntilProcessExits(stuckPID))
        try await Task.sleep(for: .milliseconds(60))
        #expect(completions.isEmpty, "수동 취소·전환 후 이전 완료 콜백이 오지 않아야 함")
    }

    /// F3 회귀: CLI가 설치되어 있지 않으면 터미널 폴백 없이 `.cliNotFound`를 돌려준다.
    @Test func missingCLIReturnsCliNotFoundWithoutTerminalFallback() {
        var fallbackCount = 0
        var completions: [LoginLauncher.Completion] = []
        let launcher = LoginLauncher(
            locate: { _ in nil },
            terminalFallback: { _ in fallbackCount += 1; return true }
        )
        #expect(launcher.start(.claude) { completions.append($0) } == .cliNotFound)
        #expect(launcher.switchToTerminal(.claude) == .cliNotFound)
        #expect(fallbackCount == 0)
        #expect(completions.isEmpty)
    }

    /// F3·F5 회귀: 프로세스 실행(`process.run`) 실패 시 터미널 폴백 성공이면 `.fellBackToTerminal`, 실패면 `.launchFailed`.
    @Test func spawnFailureFallsBackOrReportsLaunchFailed() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-spawn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let nonExec = dir.appendingPathComponent("cli")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: nonExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: nonExec.path)

        for opened in [true, false] {
            var completions: [LoginLauncher.Completion] = []
            var fallbackCount = 0
            let launcher = LoginLauncher(
                locate: { _ in nonExec.path },
                terminalFallback: { _ in fallbackCount += 1; return opened }
            )
            let result = launcher.start(.codex) { completions.append($0) }
            try await Task.sleep(for: .milliseconds(60))
            #expect(result == (opened ? .fellBackToTerminal : .launchFailed))
            #expect(fallbackCount == 1)
            #expect(completions.isEmpty)
        }
    }

    /// F5 회귀: 빠른 오류 임계시간 이후의 지연 실패는 터미널 폴백을 열지 않고 `.failed`를 보고한다.
    @Test func lateFailureReportsFailedWithoutTerminalFallback() async throws {
        let (dir, script) = try makeScript("sleep 0.25\nexit 1")
        defer { try? FileManager.default.removeItem(at: dir) }

        var completions: [LoginLauncher.Completion] = []
        var fallbackCount = 0
        let launcher = LoginLauncher(
            locate: { _ in script.path },
            terminalFallback: { _ in fallbackCount += 1; return true },
            quickFailureThreshold: 0.05
        )
        #expect(launcher.start(.codex) { completions.append($0) } == .started)
        let deadline = Date().addingTimeInterval(3)
        while completions.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(completions == [.failed])
        #expect(fallbackCount == 0)
    }

    /// F5 회귀: SIGTERM을 무시하는 자식 프로세스도 유예 시간 뒤 SIGKILL로 강제 종료된다.
    @Test func sigtermIgnoringChildIsKilledAfterGrace() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuotaMini-sigterm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pidFile = dir.appendingPathComponent("child.pid")
        let script = dir.appendingPathComponent("stubborn-cli")
        try Data("#!/bin/sh\ntrap '' TERM\necho $$ > '\(pidFile.path)'\nwhile :; do sleep 0.1; done\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let launcher = LoginLauncher(
            locate: { _ in script.path },
            terminalFallback: { _ in true },
            killGrace: 0.2
        )
        #expect(launcher.start(.claude) == .started)
        let childPID = try #require(await waitForPID(in: pidFile))
        launcher.cancel(.claude)
        #expect(await waitUntilProcessExits(childPID, timeout: 3))
    }
}
