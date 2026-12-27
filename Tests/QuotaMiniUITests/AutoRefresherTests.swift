import AppKit
import Foundation
import QuotaCore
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
}

@MainActor @Suite struct LoginLauncherTests {
    @Test func resolvesTerminalApplication() {
        let url = LoginLauncher.terminalApplicationURL()
        #expect(url != nil)
        #expect(url?.lastPathComponent == "Terminal.app")
    }
}
