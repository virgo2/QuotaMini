import Foundation
import Testing
@testable import QuotaCore

/// 조회 횟수와 전달된 서비스 목록을 세는 가짜 기록기.
private actor Counter {
    var count = 0
    var batches: [[Service]] = []
    func hit(_ services: [Service]) {
        count += 1
        batches.append(services)
    }
}

@Suite struct QuotaRefresherTests {
    private static func fakeFetch(_ counter: Counter, delay: Duration = .milliseconds(300)) -> QuotaRefresher.Fetch {
        { services in
            await counter.hit(services)
            try? await Task.sleep(for: delay)
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 42, resetsAt: nil)) }
        }
    }

    @Test func concurrentRefreshesShareOneFetch() async {
        let counter = Counter()
        let refresher = QuotaRefresher(fetch: Self.fakeFetch(counter))
        let results = await withTaskGroup(of: QuotaRefresher.Snapshot.self) { group in
            for _ in 0..<5 { group.addTask { await refresher.refreshSnapshot() } }
            var all: [QuotaRefresher.Snapshot] = []
            for await r in group { all.append(r) }
            return all
        }
        #expect(await counter.count == 1)
        #expect(results.count == 5)
        #expect(results.allSatisfy { $0.readings.first?.status == .ok(remainingPercent: 42, resetsAt: nil) })
        #expect(Set(results.map(\.sequence)).count == 1)
        #expect(await refresher.isRefreshing == false)
        #expect(await refresher.lastUpdated != nil)
    }

    @Test func sequentialRefreshesFetchEachTime() async {
        let counter = Counter()
        let refresher = QuotaRefresher(fetch: Self.fakeFetch(counter, delay: .milliseconds(10)))
        let first = await refresher.refreshSnapshot(services: [.codex])
        let readings = await refresher.refresh(services: [.codex])
        let second = await refresher.refreshSnapshot(services: [.codex])
        #expect(await counter.count == 3)
        #expect(readings.first?.status == .ok(remainingPercent: 42, resetsAt: nil))
        #expect(second.sequence == first.sequence + 2)
        #expect(await refresher.latest.count == 1)
    }

    /// 동시 호출로 합류한 호출자도 `lastUpdated` 갱신 전에 반환되지 않고 최신 시각을 받아야 한다.
    @Test func concurrentRefreshesAllSeeLatestUpdatedAt() async {
        for _ in 0..<50 {
            let refresher = QuotaRefresher { services in
                try? await Task.sleep(for: .milliseconds(1))
                return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 50, resetsAt: nil)) }
            }
            async let a: (Date, Date?) = {
                let snap = await refresher.refreshSnapshot()
                return (snap.updatedAt, await refresher.lastUpdated)
            }()
            async let b: (Date, Date?) = {
                let snap = await refresher.refreshSnapshot()
                return (snap.updatedAt, await refresher.lastUpdated)
            }()
            let ((sa, la), (sb, lb)) = await (a, b)
            #expect(sa == sb)
            #expect(la == sa)
            #expect(lb == sb)
        }

        // 직전 시각이 이미 있을 때도 합류한 호출자가 낡은 시각을 읽지 않아야 한다.
        let refresher = QuotaRefresher { services in
            try? await Task.sleep(for: .milliseconds(1))
            return services.map { QuotaReading(service: $0, status: .ok(remainingPercent: 50, resetsAt: nil)) }
        }
        let first = await refresher.refreshSnapshot().updatedAt
        try? await Task.sleep(for: .milliseconds(10))
        for _ in 0..<30 {
            let previous = await refresher.lastUpdated!
            try? await Task.sleep(for: .milliseconds(2))
            async let a = refresher.refreshSnapshot().updatedAt
            async let b = refresher.refreshSnapshot().updatedAt
            let (da, db) = await (a, b)
            #expect(da == db)
            #expect(da > previous)
            #expect(await refresher.lastUpdated == da)
        }
        #expect(await refresher.lastUpdated! > first)
    }

    /// 진행 중인 조회가 끝난 뒤 새로 추가된 서비스만 이어서 조회해 최종 스냅샷에 모두 포함한다.
    @Test func addingServiceMidFlightFetchesMissingServicesAndMerges() async {
        let counter = Counter()
        let refresher = QuotaRefresher { services in
            await counter.hit(services)
            try? await Task.sleep(for: .milliseconds(80))
            return services.map {
                let pct = switch $0 {
                case .codex: 10
                case .claude: 20
                case .antigravity: 30
                }
                return QuotaReading(service: $0, status: .ok(remainingPercent: pct, resetsAt: nil))
            }
        }

        async let firstTask = refresher.refreshSnapshot(services: [.codex])
        try? await Task.sleep(for: .milliseconds(20))
        async let expandedTask = refresher.refreshSnapshot(services: [.codex, .claude])

        let (first, expanded) = await (firstTask, expandedTask)
        #expect(first.readings.map(\.service) == [.codex])
        #expect(expanded.readings.map(\.service) == [.codex, .claude])
        #expect(expanded.sequence > first.sequence)
        // codex는 첫 조회에서, claude는 누락 보충 조회에서 각각 1번씩만 조회한다.
        #expect(await counter.batches == [[.codex], [.claude]])
        #expect(await refresher.latest.map(\.service) == [.codex, .claude])
    }

    /// 이미 더 넓은 서비스 집합이 조회 중이면 하위 집합 요청은 그 조회에 합류한다.
    @Test func subsetRequestJoinsSupersetInFlightFetch() async {
        let counter = Counter()
        let refresher = QuotaRefresher(fetch: Self.fakeFetch(counter, delay: .milliseconds(80)))

        async let full = refresher.refreshSnapshot(services: [.codex, .claude])
        try? await Task.sleep(for: .milliseconds(20))
        async let subset = refresher.refreshSnapshot(services: [.codex])

        let (a, b) = await (full, subset)
        #expect(await counter.count == 1)
        #expect(a.sequence == b.sequence)
    }

    /// 겹친 요청은 조회 중이 아닌 서비스만 곧바로 따로 조회한다(앞 조회가 끝나길 기다리며 줄 세우지 않는다).
    @Test func overlappingRequestsFetchMissingServicesInParallel() async {
        let counter = Counter()
        let refresher = QuotaRefresher(fetch: Self.fakeFetch(counter, delay: .milliseconds(200)))
        let started = ContinuousClock.now

        async let a = refresher.refreshSnapshot(services: [.codex])
        try? await Task.sleep(for: .milliseconds(20))
        async let b = refresher.refreshSnapshot(services: Service.allCases)
        try? await Task.sleep(for: .milliseconds(20))
        async let c = refresher.refreshSnapshot(services: [.codex, .claude])
        let (sa, sb, sc) = await (a, b, c)
        let elapsed = ContinuousClock.now - started

        #expect(await counter.batches == [[.codex], [.claude, .antigravity]], "같은 서비스는 한 번씩만 조회")
        #expect(elapsed < .milliseconds(380), "직렬이면 400ms 이상 걸림: \(elapsed)")
        #expect(sa.readings.map(\.service) == [.codex])
        #expect(sb.readings.map(\.service) == Service.allCases)
        #expect(sc.readings.map(\.service) == [.codex, .claude])
        #expect(sa.startedServices == [.codex])
        #expect(sb.startedServices == [.claude, .antigravity], "합류한 codex는 제외하고 새로 시작한 서비스만 기록")
        #expect(sc.startedServices.isEmpty, "기존 진행 중 조회에만 합류한 호출자는 빈 집합")
        #expect(await refresher.isRefreshing == false)
    }
}
