import Foundation

/// 서비스 조회를 관리한다. 요청한 서비스가 이미 조회 중이면 새로 조회하지 않고 그 결과를 함께 받는다.
/// 조회 중이 아닌 서비스만 곧바로 따로 조회하고(같은 서비스를 동시에 두 번 조회하지 않는다), 끝나면 결과를 합친다.
public actor QuotaRefresher {
    public typealias Fetch = @Sendable ([Service]) async -> [QuotaReading]
    /// 서비스 하나의 결과가 먼저 나왔을 때 부르는 함수. 전체 결과는 그 뒤 스냅샷으로 따로 온다.
    public typealias OnReading = @Sendable (QuotaReading) async -> Void
    public typealias ProgressiveFetch = @Sendable ([Service], @escaping OnReading) async -> [QuotaReading]

    /// 같은 조회기 안에서 결과의 순서는 시스템 시계가 바뀌어도 증가하는 순번으로 판단한다.
    /// 여러 진행 중 조회를 합친 스냅샷에서도 각 서비스의 원천 조회 순번(`serviceSequences`)을 보존해
    /// 이미 반영한 서비스 결과(예: HTTP 429)가 새 병합 순번으로 중복 적용되지 않게 한다.
    /// `startedServices`는 이 `refreshSnapshot` 호출이 기존 진행 중 조회에 합류하지 않고 실제로 새로 시작한 서비스 집합이다.
    public struct Snapshot: Sendable {
        public let readings: [QuotaReading]
        public let updatedAt: Date
        public let sequence: UInt64
        public let serviceSequences: [Service: UInt64]
        public let startedServices: Set<Service>

        public init(
            readings: [QuotaReading],
            updatedAt: Date,
            sequence: UInt64 = 0,
            serviceSequences: [Service: UInt64] = [:],
            startedServices: Set<Service> = []
        ) {
            self.readings = readings
            self.updatedAt = updatedAt
            self.sequence = sequence
            self.serviceSequences = serviceSequences
            self.startedServices = startedServices
        }

        public func sequence(for service: Service) -> UInt64 {
            serviceSequences[service] ?? sequence
        }
    }

    private struct InFlight {
        let id: UInt64
        let services: Set<Service>
        let task: Task<Snapshot, Never>
    }

    private let fetch: ProgressiveFetch
    private let now: @Sendable () -> Date
    private var inFlight: [InFlight] = []
    private var nextTaskID: UInt64 = 0
    private var sequence: UInt64 = 0
    public private(set) var latest: [QuotaReading] = []
    public private(set) var lastUpdated: Date?

    public init() {
        self.init(progressiveFetch: { await QuotaFetcher.fetchAll(services: $0, onReading: $1) })
    }

    public init(fetch: @escaping Fetch) {
        self.init(now: Date.init, fetch: fetch)
    }

    public init(now: @escaping @Sendable () -> Date = Date.init, progressiveFetch: @escaping ProgressiveFetch) {
        self.now = now
        self.fetch = progressiveFetch
    }

    public init(
        now: @escaping @Sendable () -> Date,
        fetch: @escaping Fetch
    ) {
        self.now = now
        self.fetch = { services, _ in await fetch(services) }
    }

    public var isRefreshing: Bool { !inFlight.isEmpty }

    /// 지정한 서비스 집합을 조회하고 결과와 완료 시각을 한 묶음으로 돌려준다.
    /// 조회 중에 합류한 호출도 같은 최신 스냅샷을 받고, 반환 시점에 `latest`·`lastUpdated`가 이미 갱신돼 있다.
    /// `onReading`은 이 호출이 새로 시작한 조회에서만 불리고, 항상 해당 스냅샷보다 먼저 끝난다.
    public func refreshSnapshot(
        services: [Service] = Service.allCases,
        onReading: @escaping OnReading = { _ in }
    ) async -> Snapshot {
        let requested = Self.normalized(services)
        let requestedSet = Set(requested)

        var relevant = inFlight.filter { !$0.services.isDisjoint(with: requestedSet) }
        let covered = relevant.reduce(into: Set<Service>()) { $0.formUnion($1.services) }
        let missing = requested.filter { !covered.contains($0) }
        let started = Set(missing)
        if !missing.isEmpty { relevant.append(start(missing, onReading: onReading)) }

        // 조회 하나가 요청을 모두 덮으면 그 스냅샷의 순번·결과를 그대로 받되,
        // `startedServices`에는 이 호출이 실제로 새로 시작한 서비스만 담는다(합류 호출자는 빈 집합).
        if relevant.count == 1, relevant[0].services.isSuperset(of: requestedSet) {
            let snap = await relevant[0].task.value
            return Snapshot(
                readings: snap.readings,
                updatedAt: snap.updatedAt,
                sequence: snap.sequence,
                serviceSequences: snap.serviceSequences,
                startedServices: started
            )
        }

        // 여러 조회에 걸치면 모두 동시에 진행되게 두고, 끝난 결과를 요청 순서대로 합친다.
        // 각 서비스는 실제 조회 완료 때 부여된 원천 순번을 유지해, 이미 반영된 결과가 중복 집계되지 않게 한다.
        var merged: [Service: QuotaReading] = [:]
        var mergedSequences: [Service: UInt64] = [:]
        for part in relevant {
            let partSnapshot = await part.task.value
            for reading in partSnapshot.readings where requestedSet.contains(reading.service) {
                let seq = partSnapshot.sequence(for: reading.service)
                if let existingSeq = mergedSequences[reading.service], existingSeq > seq {
                    continue
                }
                merged[reading.service] = reading
                mergedSequences[reading.service] = seq
            }
        }
        return publish(
            requested.compactMap { merged[$0] },
            serviceSequences: mergedSequences,
            startedServices: started
        )
    }

    @discardableResult
    public func refresh(services: [Service] = Service.allCases) async -> [QuotaReading] {
        await refreshSnapshot(services: services).readings
    }

    private func start(_ services: [Service], onReading: @escaping OnReading) -> InFlight {
        nextTaskID += 1
        let id = nextTaskID
        // 공유 작업 안에서 한 번만 반영한다. 늦게 재개된 호출자는 결과만 받아 간다.
        let task = Task {
            let fetched = await fetch(services, onReading)
            let wanted = Set(services)
            let ordered = Service.allCases.compactMap { service in
                fetched.first { $0.service == service && wanted.contains(service) }
            }
            inFlight.removeAll { $0.id == id }
            return publish(ordered, startedServices: wanted)
        }
        let entry = InFlight(id: id, services: Set(services), task: task)
        inFlight.append(entry)
        return entry
    }

    private func publish(
        _ readings: [QuotaReading],
        serviceSequences: [Service: UInt64]? = nil,
        startedServices: Set<Service> = []
    ) -> Snapshot {
        let updatedAt = now()
        sequence += 1
        let perService = serviceSequences ?? Dictionary(uniqueKeysWithValues: readings.map { ($0.service, sequence) })
        latest = readings
        lastUpdated = updatedAt
        return Snapshot(
            readings: readings,
            updatedAt: updatedAt,
            sequence: sequence,
            serviceSequences: perService,
            startedServices: startedServices
        )
    }

    private static func normalized(_ services: [Service]) -> [Service] {
        let set = Set(services)
        let ordered = Service.allCases.filter { set.contains($0) }
        return ordered.isEmpty ? ServicePreferences.defaultServices : ordered
    }
}
