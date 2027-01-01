import AppKit
import CoreText
import QuotaCore

/// 메뉴바 항목 하나에 들어갈 그림을 만든다.
/// - 기본(`standard`): [로고] 2%  [로고] 70%  [로고] 48% (단색 템플릿 이미지)
/// - 초미니(`compact`, C08-D): 고대비 링 도트 + 숫자 1~3줄 스택 (라이트/다크 자동 대응)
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

    public struct CompactLayout: Equatable {
        public struct Row: Equatable {
            public let service: Service
            public let label: String
            public let dotRect: CGRect
            public let centerY: CGFloat
            public let textMinX: CGFloat
            public let textMaxX: CGFloat
        }
        public let size: CGSize
        public let rows: [Row]
        public let fontSize: CGFloat
        public let fontWeight: NSFont.Weight
        public let haloOutset: CGFloat
        public let rightAlignText: Bool
    }

    /// 초미니 모드에서 행 수에 따라 표시할 문자열을 만든다.
    /// 1줄은 `%`를 유지하고, 2~3줄은 공간 확보를 위해 숫자 끝의 `%`만 떼어 낸다(`?`·`-`·`…`는 그대로).
    public static func compactLabel(for label: String, rowCount: Int) -> String {
        if rowCount <= 1 { return label }
        return label.hasSuffix("%") ? String(label.dropLast()) : label
    }

    /// 초미니(C08-D) 모드에서 서비스별 고대비 브랜드 색상을 반환한다.
    public static func compactBrandColor(for service: Service, isDark: Bool) -> NSColor {
        switch service {
        case .codex:
            return isDark
                ? NSColor(srgbRed: 0.36, green: 0.98, blue: 0.72, alpha: 1.0)
                : NSColor(srgbRed: 0.02, green: 0.54, blue: 0.38, alpha: 1.0)
        case .claude:
            return isDark
                ? NSColor(srgbRed: 1.00, green: 0.55, blue: 0.36, alpha: 1.0)
                : NSColor(srgbRed: 0.84, green: 0.33, blue: 0.16, alpha: 1.0)
        case .antigravity:
            return isDark
                ? NSColor(srgbRed: 0.44, green: 0.76, blue: 1.00, alpha: 1.0)
                : NSColor(srgbRed: 0.12, green: 0.42, blue: 0.94, alpha: 1.0)
        }
    }

    /// 초미니(C08-D) 레이아웃: 활성 에이전트 수(1·2·3)에 따라 도트와 글자 크기를 비례 조정한다.
    public static func compactLayout(for items: [Item], height: CGFloat) -> CompactLayout {
        let count = items.count
        guard count > 0 else {
            return CompactLayout(
                size: CGSize(width: 0, height: height),
                rows: [],
                fontSize: 13.0,
                fontWeight: .medium,
                haloOutset: 0.75,
                rightAlignText: false
            )
        }

        let haloOutset: CGFloat = 0.75
        let dotX: CGFloat = 1.25
        let trailingPad: CGFloat = 0.5

        let canvasHeight: CGFloat
        let stackHeight: CGFloat
        let dotDiameter: CGFloat
        let dotToText: CGFloat
        let fontSize: CGFloat
        let fontWeight: NSFont.Weight
        let minSample: String
        let rightAlign: Bool

        switch count {
        case 1:
            canvasHeight = max(height, 22)
            stackHeight = canvasHeight
            dotDiameter = 7.2
            dotToText = 2.8
            fontSize = 13.0
            fontWeight = .medium
            minSample = "00%"
            rightAlign = false
        case 2:
            canvasHeight = max(height, 22)
            stackHeight = 21.0
            dotDiameter = 5.8
            dotToText = 2.2
            fontSize = 10.5
            fontWeight = .semibold
            minSample = "00"
            rightAlign = true
        default:
            canvasHeight = max(height, 24)
            stackHeight = 24.0
            dotDiameter = 4.8
            dotToText = 2.0
            fontSize = 8.0
            fontWeight = .semibold
            minSample = "00"
            rightAlign = true
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: fontWeight)
        let labels = items.map { compactLabel(for: $0.label, rowCount: count) }
        let minTextW = ceil(coreTextWidth(minSample, font: font))
        let maxTextW = labels.reduce(minTextW) { max($0, ceil(coreTextWidth($1, font: font))) }

        let textMinX = dotX + dotDiameter + haloOutset + dotToText
        let totalWidth = ceil(textMinX + maxTextW + trailingPad)
        let textMaxX = totalWidth - trailingPad

        let rowStep = stackHeight / CGFloat(count)
        let topY = (canvasHeight + stackHeight) / 2.0
        var rows: [CompactLayout.Row] = []
        rows.reserveCapacity(count)

        for (i, item) in items.enumerated() {
            let cy = count == 1 ? canvasHeight / 2.0 : topY - rowStep * (CGFloat(i) + 0.5)
            let dotRect = CGRect(x: dotX, y: cy - dotDiameter / 2.0, width: dotDiameter, height: dotDiameter)
            rows.append(.init(
                service: item.service,
                label: labels[i],
                dotRect: dotRect,
                centerY: cy,
                textMinX: textMinX,
                textMaxX: textMaxX
            ))
        }

        return CompactLayout(
            size: CGSize(width: totalWidth, height: canvasHeight),
            rows: rows,
            fontSize: fontSize,
            fontWeight: fontWeight,
            haloOutset: haloOutset,
            rightAlignText: rightAlign
        )
    }

    /// 메뉴바에 넣을 이미지. 기본 모드는 단색 템플릿 이미지, 초미니(C08-D) 모드는 표시 시점의 라이트/다크 외관에 맞춰 실시간 그린다.
    @MainActor public static func image(
        for items: [Item],
        style: MenuBarStyle = .standard,
        height: CGFloat
    ) -> NSImage {
        switch style {
        case .standard:
            return standardImage(for: items, height: height)
        case .compact:
            return compactImage(for: items, height: height)
        }
    }

    @MainActor private static func standardImage(for items: [Item], height: CGFloat) -> NSImage {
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

    @MainActor private static func compactImage(for items: [Item], height: CGFloat) -> NSImage {
        let layout = compactLayout(for: items, height: height)
        let font = NSFont.monospacedDigitSystemFont(ofSize: layout.fontSize, weight: layout.fontWeight)
        let image = NSImage(size: layout.size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let isDark = isDarkMenuBarAppearance(NSAppearance.currentDrawing())
            let textColor = isDark
                ? NSColor(white: 1.0, alpha: 0.95)
                : NSColor(white: 0.08, alpha: 0.88)
            let haloColor = isDark
                ? NSColor(white: 0.0, alpha: 0.38)
                : NSColor(white: 1.0, alpha: 0.85)
            let innerStrokeColor = isDark
                ? NSColor(white: 1.0, alpha: 0.35)
                : NSColor(white: 0.0, alpha: 0.18)

            for row in layout.rows {
                ctx.saveGState()
                let haloRect = row.dotRect.insetBy(dx: -layout.haloOutset, dy: -layout.haloOutset)
                ctx.setFillColor(haloColor.cgColor)
                ctx.fillEllipse(in: haloRect)

                ctx.setFillColor(compactBrandColor(for: row.service, isDark: isDark).cgColor)
                ctx.fillEllipse(in: row.dotRect)

                ctx.setStrokeColor(innerStrokeColor.cgColor)
                ctx.setLineWidth(isDark ? 0.5 : 0.4)
                ctx.strokeEllipse(in: row.dotRect.insetBy(dx: 0.25, dy: 0.25))
                ctx.restoreGState()

                drawCoreText(
                    row.label,
                    in: ctx,
                    minX: row.textMinX,
                    maxX: row.textMaxX,
                    centerY: row.centerY,
                    font: font,
                    color: textColor,
                    rightAligned: layout.rightAlignText
                )
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = accessibilityText(for: items)
        return image
    }

    static func isDarkMenuBarAppearance(_ appearance: NSAppearance) -> Bool {
        guard let match = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight]) else {
            return false
        }
        return match == .darkAqua || match == .vibrantDark
    }

    private static func coreTextWidth(_ text: String, font: NSFont) -> CGFloat {
        let attrStr = NSAttributedString(string: text, attributes: [.font: font])
        let line = CTLineCreateWithAttributedString(attrStr)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private static func drawCoreText(
        _ text: String,
        in ctx: CGContext,
        minX: CGFloat,
        maxX: CGFloat,
        centerY: CGFloat,
        font: NSFont,
        color: NSColor,
        rightAligned: Bool
    ) {
        let attrStr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let line = CTLineCreateWithAttributedString(attrStr)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let x = rightAligned ? (maxX - width) : minX
        let baselineY = centerY - font.capHeight / 2.0
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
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
