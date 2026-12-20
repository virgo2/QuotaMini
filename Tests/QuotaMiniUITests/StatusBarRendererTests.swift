import AppKit
import Testing
@testable import QuotaCore
@testable import QuotaMiniUI

@Suite struct StatusBarRendererTests {
    @Test func itemsKeepServiceOrderAndLabels() {
        let readings = [
            QuotaReading(service: .antigravity, status: .ok(remainingPercent: 48, resetsAt: nil)),
            QuotaReading(service: .codex, status: .needsLogin("x")),
        ]
        let items = StatusBarRenderer.items(from: readings)
        #expect(items.map(\.service) == [.codex, .claude, .antigravity])
        #expect(items.map(\.label) == ["?", StatusBarRenderer.pendingLabel, "48%"])
    }

    @Test func layoutUsesNarrowGaps() {
        let items = [Service.codex, .claude, .antigravity].map { StatusBarRenderer.Item(service: $0, label: "70%") }
        let layout = StatusBarRenderer.layout(for: items, height: 24)
        #expect(layout.slots.count == 3)
        for (a, b) in zip(layout.slots, layout.slots.dropFirst()) {
            // 앞 숫자 끝 → 다음 로고 시작 = itemGap
            let gap = b.iconRect.minX - (a.textOrigin.x + a.textWidth)
            #expect(abs(gap - StatusBarRenderer.itemGap) < 0.001)
            #expect(gap >= 5 && gap <= 7, "100% 뒤에서도 구분되면서 촘촘해야 함")
        }
        for s in layout.slots {
            #expect(abs(s.textOrigin.x - s.iconRect.maxX - StatusBarRenderer.iconToText) < 0.001)
            #expect(s.iconRect.minY >= 0 && s.iconRect.maxY <= 24)
        }
        let last = layout.slots[2]
        #expect(layout.size.width == ceil(last.textOrigin.x + last.textWidth))
    }

    @Test func sameDigitCountGivesSameWidth() {
        // 고정폭 숫자: 값이 바뀌어도 자릿수가 같으면 폭이 그대로(흔들림 없음)
        func width(_ label: String) -> CGFloat {
            StatusBarRenderer.layout(for: [.init(service: .codex, label: label)], height: 24).size.width
        }
        #expect(width("11%") == width("88%"))
        #expect(width("1%") == width("7%"))
    }

    /// 켤 때(`…`)·오류(`?`·`-`)·한 자리 %로 바뀌어도 메뉴바 폭이 두 자리 % 때와 같아야 한다(왼쪽 항목이 밀리지 않게).
    @Test func shortLabelsKeepTwoDigitWidth() {
        func width(_ labels: [String]) -> CGFloat {
            let items = zip(Service.allCases, labels).map { StatusBarRenderer.Item(service: $0, label: $1) }
            return StatusBarRenderer.layout(for: items, height: 24).size.width
        }
        let twoDigits = width(["64%", "25%", "10%"])
        #expect(width(["…", "…", "…"]) == twoDigits)
        #expect(width(["?", "-", "5%"]) == twoDigits)
        #expect(width(["0%", "9%", "99%"]) == twoDigits)
        // 100%만 한 자리만큼 넓어진다
        let oneDigit = width(["100%", "25%", "10%"]) - twoDigits
        #expect(oneDigit > 0 && oneDigit <= 9)
    }

    /// 빈 자리는 숫자 뒤에 둔다: 로고→숫자 간격은 라벨과 상관없이 같다.
    @Test func paddingGoesAfterLabel() {
        let items = [StatusBarRenderer.Item(service: .codex, label: "5%"),
                     StatusBarRenderer.Item(service: .claude, label: "64%")]
        let layout = StatusBarRenderer.layout(for: items, height: 24)
        for s in layout.slots {
            #expect(abs(s.textOrigin.x - s.iconRect.maxX - StatusBarRenderer.iconToText) < 0.001)
        }
        #expect(layout.slots[0].textWidth == layout.slots[1].textWidth)
    }

    @MainActor @Test func imageIsTemplateWithAccessibilityText() {
        let items = StatusBarRenderer.items(from: [QuotaReading(service: .claude, status: .failed("x"))])
        let image = StatusBarRenderer.image(for: items, height: 22)
        #expect(image.isTemplate)
        #expect(image.size.height == 22)
        #expect(image.accessibilityDescription == "Codex …, Claude -, Antigravity …")
    }

    @MainActor @Test func allIconsLoadFromSVG() {
        for s in Service.allCases {
            let image = ServiceIcons.image(for: s)
            #expect(image != nil, "\(s) 로고를 읽지 못함")
            #expect(image?.size == CGSize(width: 100, height: 100))
        }
    }

    @Test func antigravityIconAppliesOpticalScaleCenteredInSlot() {
        let slotRect = CGRect(x: 10, y: 4, width: StatusBarRenderer.iconSize, height: StatusBarRenderer.iconSize)
        let codexRect = StatusBarRenderer.iconDrawRect(for: .codex, in: slotRect)
        let claudeRect = StatusBarRenderer.iconDrawRect(for: .claude, in: slotRect)
        let agyRect = StatusBarRenderer.iconDrawRect(for: .antigravity, in: slotRect)

        #expect(codexRect == slotRect)
        #expect(claudeRect == slotRect)
        #expect(agyRect.width < slotRect.width)
        #expect(agyRect.height < slotRect.height)
        #expect(abs(agyRect.midX - slotRect.midX) < 0.001)
        #expect(abs(agyRect.midY - slotRect.midY) < 0.001)
    }

    @MainActor @Test func previewPNGHasTwoBandsAt2x() throws {
        let items = StatusBarRenderer.items(from: [])
        let data = try #require(PreviewRenderer.png(for: items, height: 24))
        let rep = try #require(NSBitmapImageRep(data: data))
        #expect(rep.pixelsHigh == 24 * 2 * 2)
    }

    @Test func enabledServicesFilterItemsWidthAndAccessibility() {
        let readings = [
            QuotaReading(service: .codex, status: .ok(remainingPercent: 64, resetsAt: nil)),
            QuotaReading(service: .claude, status: .ok(remainingPercent: 25, resetsAt: nil)),
            QuotaReading(service: .antigravity, status: .ok(remainingPercent: 48, resetsAt: nil)),
        ]

        let one = StatusBarRenderer.items(from: readings, enabledServices: [.claude])
        let two = StatusBarRenderer.items(from: readings, enabledServices: [.antigravity, .codex])
        let three = StatusBarRenderer.items(from: readings, enabledServices: Service.allCases)

        #expect(one.map(\.service) == [.claude])
        #expect(two.map(\.service) == [.codex, .antigravity])
        #expect(three.map(\.service) == [.codex, .claude, .antigravity])

        let w1 = StatusBarRenderer.layout(for: one, height: 24).size.width
        let w2 = StatusBarRenderer.layout(for: two, height: 24).size.width
        let w3 = StatusBarRenderer.layout(for: three, height: 24).size.width
        #expect(w1 < w2 && w2 < w3)

        #expect(StatusBarRenderer.accessibilityText(for: one) == "Claude 25%")
        #expect(StatusBarRenderer.accessibilityText(for: two) == "Codex 64%, Antigravity 48%")
    }

    @MainActor @Test func popoverPNGSupportsServiceSubsets() throws {
        let readings = [
            QuotaReading(service: .codex, status: .ok(remainingPercent: 64, resetsAt: Date().addingTimeInterval(3600))),
        ]
        for subset: [Service] in [[.codex], [.codex, .claude], Service.allCases] {
            let data = try #require(
                PreviewRenderer.popoverPNG(readings: readings, enabledServices: subset, lastUpdated: Date())
            )
            #expect(!data.isEmpty)
        }
    }
}
