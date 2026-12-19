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
        #expect(next.timeIntervalSince(updated) == TimeInterval(coordinator.model.intervalMinutes * 60))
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
        let quotaRefresher = QuotaRefresher { _ in
            try? await Task.sleep(for: .milliseconds(80))
            return [QuotaReading(service: .claude, status: .ok(remainingPercent: 55, resetsAt: nil))]
        }
        let coordinator = RefreshCoordinator(
            refresher: quotaRefresher, defaults: defaults, center: NotificationCenter(), wakeDelay: 0.1
        )
        defer { coordinator.stop() }

        coordinator.refresh()
        coordinator.setInterval(minutes: 5)
        #expect(coordinator.model.intervalMinutes == 5)
        #expect(defaults.integer(forKey: RefreshPolicy.defaultsKey) == 5)
        #expect(coordinator.autoRefresher.nextFireDate == nil, "조회 중에는 아직 다음 예약을 잡지 않음")

        await waitUntil { !coordinator.model.isRefreshing }
        let updated = try #require(coordinator.model.lastUpdated)
        let next = try #require(coordinator.autoRefresher.nextFireDate)
        #expect(abs(next.timeIntervalSince(updated) - 5 * 60) < 1.0)
    }

    @Test func sleepDuringRefreshSkipsScheduleAndWakeRefreshes() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = NotificationCenter()
        let counter = FetchCounter()
        let quotaRefresher = QuotaRefresher { services in
            await counter.hit(services)
            try? await Task.sleep(for: .milliseconds(80))
            return [QuotaReading(service: .antigravity, status: .ok(remainingPercent: 80, resetsAt: nil))]
        }
        let coordinator = RefreshCoordinator(
            refresher: quotaRefresher, defaults: defaults, center: center, wakeDelay: 0.1
        )
        coordinator.autoRefresher.start()
        defer { coordinator.stop() }

        coordinator.refresh()
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        await waitUntil { !coordinator.model.isRefreshing }
        #expect(coordinator.autoRefresher.nextFireDate == nil, "잠든 동안에는 예약하지 않음")
        #expect(await counter.count == 1)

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
}

@MainActor @Suite struct LoginLauncherTests {
    @Test func resolvesTerminalApplication() {
        let url = LoginLauncher.terminalApplicationURL()
        #expect(url != nil)
        #expect(url?.lastPathComponent == "Terminal.app")
    }
}
