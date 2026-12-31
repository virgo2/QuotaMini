import AppKit
import QuotaCore

/// 메뉴바 항목 하나에 들어갈 그림을 만든다: [로고] 2%  [로고] 70%  [로고] 48%
/// 단색 템플릿 이미지라 다크/라이트 모드에서 시스템이 색을 자동으로 바꾼다.
public enum StatusBarRenderer {
    /// 로고 틀 크기. SVG 안쪽 여백(약 10%)을 빼면 보이는 로고 높이는 약 12.5pt(캡처와 같음).
    public static let iconSize: CGFloat = 15
    /// 기본 로고 틀과 숫자 틀 사이(Codex·Claude). Antigravity는 축소 보정(`0.86`)으로 자체 여백이 생겨 `1.0pt`를 쓴다.
    public static let iconToText: CGFloat = 2.0
    /// 앞 숫자 틀과 다음 로고 틀 사이. 100%처럼 세 자리일 때도 다음 서비스 로고와 구분되도록 여유를 둔다.
    public static let itemGap: CGFloat = 5.5
    public static let fontSize: CGFloat = 13
    /// 아직 조회 전일 때의 표시.
    public static let pendingLabel = "…"
    /// 숫자 칸이 적어도 차지하는 폭의 기준 문자열(고정폭 숫자 두 자리).
    static let minWidthLabel = "00%"

    /// 서비스별 로고 틀과 숫자 틀 사이 간격.
    /// Antigravity는 `opticalScale`(0.86)로 슬롯 안에 좌우 여백이 약 1pt 더 생기므로 간격을 1.0pt로 맞춰 시각 균형을 맞춘다.
    public static func iconToText(for service: Service) -> CGFloat {
        switch service {
        case .antigravity: 1.0
        case .codex, .claude: iconToText
        }
    }

    public struct Item: Equatable, Sendable {
        public let service: Service
        public let label: String
        public init(service: Service, label: String) {
            self.service = service
            self.label = label
        }
    }

    public struct Layout: Equatable {
        public struct Slot: Equatable {
            public let service: Service
            public let label: String
            public let iconRect: CGRect
            public let textOrigin: CGPoint
            public let textWidth: CGFloat
        }
        public let size: CGSize
        public let slots: [Slot]
    }

    /// 조회 결과를 활성 서비스 순서(`Service.allCases`)의 표시 항목으로 바꾼다. 아직 결과가 없는 활성 서비스는 "…".
    public static func items(
        from readings: [QuotaReading],
        enabledServices: [Service] = Service.allCases,
        display: UsageDisplay = .remaining
    ) -> [Item] {
        let enabledSet = Set(enabledServices)
        let ordered = Service.allCases.filter { enabledSet.contains($0) }
        let targets = ordered.isEmpty ? ServicePreferences.defaultServices : ordered
        return targets.map { service in
            let label = readings.first { $0.service == service }?.status.label(as: display) ?? pendingLabel
            return Item(service: service, label: label)
        }
    }

    static var font: NSFont { NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular) }

    static func textAttributes() -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: NSColor.black]
    }

    public static func layout(for items: [Item], height: CGFloat) -> Layout {
        let attrs = textAttributes()
        var x: CGFloat = 0
        var slots: [Layout.Slot] = []
        let iconY = ((height - iconSize) / 2).rounded()
        let textHeight = ceil(("0%" as NSString).size(withAttributes: attrs).height)
        let textY = ((height - textHeight) / 2).rounded()
        // 숫자 칸은 최소 두 자리(`00%`) 폭을 잡는다. `…`·`?`·`-`·한 자리 %로 바뀌어도 메뉴바 폭이 그대로다.
        // 빈 자리는 숫자 뒤(다음 로고 앞)에 둔다. 로고와 숫자는 붙어 있어야 어느 서비스 값인지 읽기 쉽다.
        // `100%`일 때만 한 자리만큼 넓어진다(모든 칸을 세 자리로 잡으면 평소 간격이 벌어짐).
        let minTextWidth = ceil((minWidthLabel as NSString).size(withAttributes: attrs).width)
        for (i, item) in items.enumerated() {
            if i > 0 { x += itemGap }
            let iconRect = CGRect(x: x, y: iconY, width: iconSize, height: iconSize)
            x += iconSize + iconToText(for: item.service)
            let w = max(minTextWidth, ceil((item.label as NSString).size(withAttributes: attrs).width))
            slots.append(.init(service: item.service, label: item.label, iconRect: iconRect,
                               textOrigin: CGPoint(x: x, y: textY), textWidth: w))
            x += w
        }
        return Layout(size: CGSize(width: ceil(x), height: height), slots: slots)
    }

    /// 서비스별 시각적 크기 보정을 적용한 실제 로고 그리기 사각형(슬롯 `iconRect` 안 중앙 정렬).
    public static func iconDrawRect(for service: Service, in iconRect: CGRect) -> CGRect {
        let scale = ServiceIcons.opticalScale(for: service)
        let w = iconRect.width * scale
        let h = iconRect.height * scale
        return CGRect(
            x: iconRect.minX + (iconRect.width - w) / 2,
            y: iconRect.minY + (iconRect.height - h) / 2,
            width: w,
            height: h
        )
    }

    /// 메뉴바에 넣을 템플릿 이미지. 그리기는 화면 배율에 맞춰 표시할 때마다 일어나 레티나에서도 선명하다.
    @MainActor public static func image(for items: [Item], height: CGFloat) -> NSImage {
        let layout = layout(for: items, height: height)
        let icons = Dictionary(uniqueKeysWithValues: Service.allCases.map { ($0, ServiceIcons.image(for: $0)) })
        let attrs = textAttributes()
        let image = NSImage(size: layout.size, flipped: false) { _ in
            for slot in layout.slots {
                icons[slot.service]??.draw(in: iconDrawRect(for: slot.service, in: slot.iconRect))
                (slot.label as NSString).draw(at: slot.textOrigin, withAttributes: attrs)
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityText(for: items)
        return image
    }

    /// 메뉴바에는 숫자만 있으므로, 남은 양인지 사용량인지는 마우스를 올렸을 때의 설명과 VoiceOver로 알려 준다.
    static func toolTip(for display: UsageDisplay, bundle: Bundle = UIL10n.defaultBundle) -> String {
        switch display {
        case .remaining: UIL10n.string("statusbar.tooltip.remaining", bundle: bundle)
        case .used: UIL10n.string("statusbar.tooltip.used", bundle: bundle)
        }
    }

    public static func accessibilityText(for items: [Item]) -> String {
        items.map { "\($0.service.displayName) \($0.label)" }.joined(separator: ", ")
    }
}
