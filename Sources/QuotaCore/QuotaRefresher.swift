import Foundation

/// 서비스 조회를 관리한다. 요청한 서비스가 이미 조회 중이면 새로 조회하지 않고 그 결과를 함께 받는다.
/// 조회 중이 아닌 서비스만 곧바로 따로 조회하고(같은 서비스를 동시에 두 번 조회하지 않는다), 끝나면 결과를 합친다.
public actor QuotaRefresher {
    public typealias Fetch = @Sendable ([Service]) async -> [QuotaReading]

    /// 같은 조회기 안에서 결과의 순서는 시스템 시계가 바뀌어도 증가하는 순번으로 판단한다.
    public struct Snapshot: Sendable {
        public let readings: [QuotaReading]
        public let updatedAt: Date
        public let sequence: UInt64

        public init(readings: [QuotaReading], updatedAt: Date, sequence: UInt64 = 0) {
            self.readings = readings
            self.updatedAt = updatedAt
            self.sequence = sequence
        }
    }

    private struct InFlight {
        let id: UInt64
        let services: Set<Service>
        let task: Task<Snapshot, Never>
    }

    private let fetch: Fetch
    private let now: @Sendable () -> Date
    private var inFlight: [InFlight] = []
    private var nextTaskID: UInt64 = 0
    private var sequence: UInt64 = 0
    public private(set) var latest: [QuotaReading] = []
    public private(set) var lastUpdated: Date?

    public init(fetch: @escaping Fetch = { await QuotaFetcher.fetchAll(services: $0) }) {
        self.now = Date.init
        self.fetch = fetch
    }

    public init(
        now: @escaping @Sendable () -> Date,
        fetch: @escaping Fetch = { await QuotaFetcher.fetchAll(services: $0) }
    ) {
        self.now = now
        self.fetch = fetch
    }

    public var isRefreshing: Bool { !inFlight.isEmpty }

    /// 지정한 서비스 집합을 조회하고 결과와 완료 시각을 한 묶음으로 돌려준다.
    /// 조회 중에 합류한 호출도 같은 최신 스냅샷을 받고, 반환 시점에 `latest`·`lastUpdated`가 이미 갱신돼 있다.
    public func refreshSnapshot(services: [Service] = Service.allCases) async -> Snapshot {
        let requested = Self.normalized(services)
        let requestedSet = Set(requested)

        var relevant = inFlight.filter { !$0.services.isDisjoint(with: requestedSet) }
        let covered = relevant.reduce(into: Set<Service>()) { $0.formUnion($1.services) }
        let missing = requested.filter { !covered.contains($0) }
        if !missing.isEmpty { relevant.append(start(missing)) }

        // 조회 하나가 요청을 모두 덮으면 그 스냅샷을 그대로 받는다(합류한 호출끼리 같은 순번).
        if relevant.count == 1, relevant[0].services.isSuperset(of: requestedSet) {
            return await relevant[0].task.value
        }

        // 여러 조회에 걸치면 모두 동시에 진행되게 두고, 끝난 결과를 요청 순서대로 합친다.
        var merged: [Service: QuotaReading] = [:]
        for part in relevant {
            for reading in await part.task.value.readings where requestedSet.contains(reading.service) {
                merged[reading.service] = reading
            }
        }
        return publish(requested.compactMap { merged[$0] })
    }

    @discardableResult
    public func refresh(services: [Service] = Service.allCases) async -> [QuotaReading] {
        await refreshSnapshot(services: services).readings
    }

    private func start(_ services: [Service]) -> InFlight {
        nextTaskID += 1
        let id = nextTaskID
        // 공유 작업 안에서 한 번만 반영한다. 늦게 재개된 호출자는 결과만 받아 간다.
        let task = Task {
            let fetched = await fetch(services)
            let wanted = Set(services)
            let ordered = Service.allCases.compactMap { service in
                fetched.first { $0.service == service && wanted.contains(service) }
            }
            inFlight.removeAll { $0.id == id }
            return publish(ordered)
        }
        let entry = InFlight(id: id, services: Set(services), task: task)
        inFlight.append(entry)
        return entry
    }

    private func publish(_ readings: [QuotaReading]) -> Snapshot {
        let updatedAt = now()
        sequence += 1
        latest = readings
        lastUpdated = updatedAt
        return Snapshot(readings: readings, updatedAt: updatedAt, sequence: sequence)
    }

    private static func normalized(_ services: [Service]) -> [Service] {
        let set = Set(services)
        let ordered = Service.allCases.filter { set.contains($0) }
        return ordered.isEmpty ? ServicePreferences.defaultServices : ordered
    }
}
