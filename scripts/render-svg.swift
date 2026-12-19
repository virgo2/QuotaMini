// SVG를 WebKit으로 그려 정사각 PNG로 저장한다(SVG 필터까지 브라우저와 같게 그림). 외부 도구 없음.
//   swift scripts/render-svg.swift <입력.svg> <출력.png> <픽셀> [--full-bleed]
// --full-bleed: 아이콘 SVG의 둥근 틀·바깥 그림자·테두리 빛을 빼고 824pt 본체를 캔버스 끝까지 채운다.
//               Icon Composer 아이콘(.icon)은 둥근 틀·그림자·테두리를 시스템이 입히기 때문이다.
import AppKit
import WebKit

let args = CommandLine.arguments
guard args.count >= 4, let px = Double(args[3]) else {
    FileHandle.standardError.write("사용법: render-svg.swift <in.svg> <out.png> <px> [--full-bleed]\n".data(using: .utf8)!)
    exit(64)
}
let input = URL(fileURLWithPath: args[1])
let output = URL(fileURLWithPath: args[2])
var svg = try String(contentsOf: input, encoding: .utf8)

func fail(_ message: String) -> Never {
    FileHandle.standardError.write("\(message)\n".data(using: .utf8)!)
    exit(1)
}

if args.contains("--full-bleed") {
    func removeOnce(_ pattern: String, _ what: String) {
        let regex = try! NSRegularExpression(pattern: pattern)
        let range = NSRange(svg.startIndex..., in: svg)
        let count = regex.numberOfMatches(in: svg, range: range)
        guard count == 1 else { fail("SVG 구조가 예상과 다름: \(what) \(count)개") }
        svg = regex.stringByReplacingMatches(in: svg, range: range, withTemplate: "")
    }
    guard svg.contains(#"viewBox="0 0 1024 1024""#) else { fail("SVG viewBox가 0 0 1024 1024가 아님") }
    svg = svg.replacingOccurrences(of: #"viewBox="0 0 1024 1024""#, with: #"viewBox="100 100 824 824""#)
    removeOnce(##"\s*<path d="M 315 100[^"]*" fill="#[0-9A-Fa-f]+" filter="url\(#iconShadow\)"/>"##, "바깥 그림자")
    removeOnce(##" clip-path="url\(#squircleClip\)""##, "둥근 틀 자르기")
    removeOnce(##"\s*<path d="M 315 100[^"]*" fill="none" stroke="url\(#rim\w+\)" stroke-width="\d+"/>"##, "테두리 빛")
}

final class Renderer: NSObject, WKNavigationDelegate {
    let px: Double
    let output: URL
    init(px: Double, output: URL) { self.px = px; self.output = output }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let config = WKSnapshotConfiguration()
        config.rect = CGRect(x: 0, y: 0, width: 1024, height: 1024)
        // 스냅샷 폭은 pt 단위라 화면 배율로 나눠 원하는 픽셀 수를 얻는다.
        config.snapshotWidth = NSNumber(value: px / Double(webView.window?.backingScaleFactor ?? 2))
        let px = px, output = output
        webView.takeSnapshot(with: config) { image, _ in
            guard let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { fail("그리기 실패") }
            let side = Int(px)
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSGraphicsContext.current!.cgContext.draw(cg, in: CGRect(x: 0, y: 0, width: px, height: px))
            NSGraphicsContext.current = nil
            do { try rep.representation(using: .png, properties: [:])!.write(to: output) } catch { fail("저장 실패") }
            exit(0)
        }
    }
}

let app = NSApplication.shared
let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 1024))
web.setValue(false, forKey: "drawsBackground")  // 둥근 틀 바깥을 투명하게 둔다
let renderer = Renderer(px: px, output: output)
web.navigationDelegate = renderer
let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
window.contentView = web
window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
window.orderBack(nil)
web.loadHTMLString("<html><body style='margin:0;background:transparent'>\(svg)</body></html>", baseURL: nil)
DispatchQueue.main.asyncAfter(deadline: .now() + 30) { fail("시간 초과") }
app.run()
