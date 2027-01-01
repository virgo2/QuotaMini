import Foundation
import Testing
@testable import QuotaCore

@Suite struct ServicePreferencesTests {
    @Test func sanitizesValidAndInvalidStoredValues() {
        #expect(ServicePreferences.sanitizedEnabledServices(nil) == Service.allCases)
        #expect(ServicePreferences.sanitizedEnabledServices([]) == Service.allCases)
        #expect(ServicePreferences.sanitizedEnabledServices(["unknown"]) == Service.allCases)
        #expect(ServicePreferences.sanitizedEnabledServices(true) == Service.allCases)
        #expect(ServicePreferences.sanitizedEnabledServices(123) == Service.allCases)
        #expect(ServicePreferences.sanitizedEnabledServices("codex") == Service.allCases)
        #expect(ServicePreferences.sanitizedEnabledServices(["codex": true]) == Service.allCases)

        // 중복·순서 뒤바뀜·알 수 없는 값 혼합 → 정규화(Service.allCases 순서)
        #expect(ServicePreferences.sanitizedEnabledServices(["antigravity", "codex", "codex", "bogus"]) == [.codex, .antigravity])
        #expect(ServicePreferences.sanitizedEnabledServices(["claude", 42, true] as [Any]) == [.claude])
        #expect(ServicePreferences.sanitizedEnabledServices(["claude"]) == [.claude])
    }

    @Test func encodesInCanonicalOrderAndNeverEmpty() {
        #expect(ServicePreferences.encoded([.antigravity, .codex, .antigravity]) == ["codex", "antigravity"])
        #expect(ServicePreferences.encoded([]) == ["codex", "claude", "antigravity"])
    }

    @Test func togglingEnforcesMinimumOneService() {
        var services = Service.allCases
        services = ServicePreferences.toggling(.antigravity, enabled: false, in: services)
        #expect(services == [.codex, .claude])
        services = ServicePreferences.toggling(.codex, enabled: false, in: services)
        #expect(services == [.claude])

        // 마지막 1개 서비스는 끌 수 없다.
        services = ServicePreferences.toggling(.claude, enabled: false, in: services)
        #expect(services == [.claude])

        // 다시 켜면 항상 Service.allCases 순서 유지.
        services = ServicePreferences.toggling(.antigravity, enabled: true, in: services)
        #expect(services == [.claude, .antigravity])
        services = ServicePreferences.toggling(.codex, enabled: true, in: services)
        #expect(services == [.codex, .claude, .antigravity])
    }

    @Test func sanitizesMenuBarStyleStoredValues() {
        #expect(MenuBarStyle.sanitized(nil) == .standard)
        #expect(MenuBarStyle.sanitized("standard") == .standard)
        #expect(MenuBarStyle.sanitized("compact") == .compact)
        #expect(MenuBarStyle.sanitized("mini") == .standard)
        #expect(MenuBarStyle.sanitized("") == .standard)
        #expect(MenuBarStyle.sanitized(123) == .standard)
        #expect(MenuBarStyle.sanitized(true) == .standard)
    }
}

@Suite struct SelectiveFetchingTests {
    private actor CallRecorder {
        var services: [Service] = []
        func record(_ service: Service) { services.append(service) }
    }

    @Test func disabledServicesAreNeverFetched() async {
        let subsets: [[Service]] = [
            [.codex],
            [.claude],
            [.antigravity],
            [.codex, .claude],
            [.antigravity, .codex],
            [.claude, .codex, .claude],
        ]
        for subset in subsets {
            let recorder = CallRecorder()
            let readings = await QuotaFetcher.fetchAll(services: subset) { service in
                await recorder.record(service)
                return QuotaReading(service: service, status: .ok(remainingPercent: 50, resetsAt: nil))
            }
            let expected = Service.allCases.filter { subset.contains($0) }
            #expect(readings.map(\.service) == expected)
            let recorded = await recorder.services
            #expect(Set(recorded) == Set(expected))
            #expect(recorded.count == expected.count, "중복 호출 없어야 함")
        }
    }

    @Test func emptyServicesFetchesNothing() async {
        let recorder = CallRecorder()
        let readings = await QuotaFetcher.fetchAll(services: []) { service in
            await recorder.record(service)
            return QuotaReading(service: service, status: .ok(remainingPercent: 50, resetsAt: nil))
        }
        #expect(readings.isEmpty)
        #expect(await recorder.services.isEmpty)
    }
}
