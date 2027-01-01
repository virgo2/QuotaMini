import AppKit
import QuotaCore
import SwiftUI

/// 검증용: 메뉴바 그림을 라이트(위)·다크(아래) 배경에 2배율로 그려 PNG로 만든다.
/// 실제 메뉴바에서는 시스템이 템플릿 이미지에 색을 입히고, 여기서는 그 동작을 흉내 낸다.
public enum PreviewRenderer {
    @MainActor public static func png(
        for items: [StatusBarRenderer.Item],
        style: MenuBarStyle = .standard,
        height: CGFloat = 24,
        scale: CGFloat = 2
    ) -> Data? {
        let image = StatusBarRenderer.image(for: items, style: style, height: height)
        let bandHeight = max(height, image.size.height)
        let pad: CGFloat = 8
        let band = CGSize(width: image.size.width + pad * 2, height: bandHeight)
        let px = (w: Int(ceil(band.width * scale)), h: Int(ceil(band.height * 2 * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: px.w, pixelsHigh: px.h, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        // 문맥을 만들기 전에 pt 크기를 정해야 2배율로 그려진다.
        rep.size = CGSize(width: band.width, height: band.height * 2)
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        let bands: [(bg: NSColor, fg: NSColor, appearance: NSAppearance.Name, y: CGFloat)] = [
            (NSColor(white: 0.96, alpha: 1), NSColor(white: 0, alpha: 0.85), .aqua, bandHeight),       // 라이트
            (NSColor(white: 0.16, alpha: 1), NSColor(white: 1, alpha: 0.9), .darkAqua, 0),             // 다크
        ]
        for b in bands {
            b.bg.setFill()
            CGRect(x: 0, y: b.y, width: band.width, height: bandHeight).fill()
            let drawRect = CGRect(
                x: pad,
                y: b.y + (bandHeight - image.size.height) / 2,
                width: image.size.width,
                height: image.size.height
            )
            if image.isTemplate {
                tinted(image, color: b.fg).draw(in: drawRect)
            } else if let appearance = NSAppearance(named: b.appearance) {
                appearance.performAsCurrentDrawingAppearance {
                    image.draw(in: drawRect)
                }
            } else {
                image.draw(in: drawRect)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// 검증용: 팝오버 화면을 주어진 조회 결과로 그려 PNG로 만든다(2배율).
    @MainActor public static func popoverPNG(
        readings: [QuotaReading],
        enabledServices: [Service] = Service.allCases,
        display: UsageDisplay = .remaining,
        menuBarStyle: MenuBarStyle = .standard,
        versionText: String? = "v0.0.0",
        lastUpdated: Date?,
        dark: Bool = false
    ) -> Data? {
        let model = QuotaModel()
        model.enabledServices = ServicePreferences.sanitizedEnabledServices(enabledServices.map(\.rawValue))
        model.readings = readings
        model.usageDisplay = display
        model.menuBarStyle = menuBarStyle
        model.lastUpdated = lastUpdated
        let view = PopoverView(model: model, onRefresh: {}, onQuit: {}, versionText: versionText)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let cg = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
    }

    private static func tinted(_ template: NSImage, color: NSColor) -> NSImage {
        NSImage(size: template.size, flipped: false) { rect in
            template.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
}
