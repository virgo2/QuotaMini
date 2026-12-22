import Foundation

public enum QuotaFetcher {
    /// 지정한 활성 서비스만 동시에 조회해 항상 `Service.allCases` 순서로 돌려준다.
    /// 숨긴 서비스는 파일·키체인·네트워크·CLI 실행을 일절 수행하지 않는다.
    /// `onReading`은 서비스 하나가 끝날 때마다 불린다(느린 서비스를 기다리지 않고 먼저 보여 주기 위함).
    public static func fetchAll(
        services: [Service] = Service.allCases,
        onReading: @escaping @Sendable (QuotaReading) async -> Void = { _ in }
    ) async -> [QuotaReading] {
        await fetchAll(services: services, onReading: onReading) { service in
            switch service {
            case .codex: await CodexSource.fetch()
            case .claude: await ClaudeSource.fetch()
            case .antigravity: await AntigravitySource.fetch()
            }
        }
    }

    static func fetchAll(
        services: [Service],
        onReading: @escaping @Sendable (QuotaReading) async -> Void = { _ in },
        fetch: @escaping @Sendable (Service) async -> QuotaReading
    ) async -> [QuotaReading] {
        let targetSet = Set(services)
        let ordered = Service.allCases.filter { targetSet.contains($0) }
        guard !ordered.isEmpty else { return [] }
        let fetched = await withTaskGroup(of: QuotaReading.self, returning: [Service: QuotaReading].self) { group in
            for service in ordered {
                group.addTask { await fetch(service) }
            }
            var byService: [Service: QuotaReading] = [:]
            for await reading in group {
                byService[reading.service] = reading
                await onReading(reading)
            }
            return byService
        }
        return ordered.compactMap { fetched[$0] }
    }

    /// "Resets in 2h 14m" / "2h 14m 후 초기화" 형태의 문구.
    public static func resetText(_ date: Date?, now: Date = Date()) -> String {
        resetText(date, now: now, bundle: CoreL10n.defaultBundle)
    }

    static func resetText(_ date: Date?, now: Date = Date(), bundle: Bundle) -> String {
        guard let date else { return CoreL10n.string("reset.unknown", bundle: bundle) }
        let seconds = date.timeIntervalSince(now)
        guard seconds.isFinite else { return CoreL10n.string("reset.unknown", bundle: bundle) }
        let maxSeconds: TimeInterval = 365 * 24 * 60 * 60
        let mins = Int(min(maxSeconds, max(0, seconds)) / 60)
        return mins >= 60
            ? CoreL10n.format("reset.hours_minutes", bundle: bundle, mins / 60, mins % 60)
            : CoreL10n.format("reset.minutes", bundle: bundle, mins)
    }
}
