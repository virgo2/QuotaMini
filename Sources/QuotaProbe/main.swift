import Foundation
import QuotaCore
import QuotaMiniUI

// 시험 프로그램: 토큰은 절대 출력하지 않는다.
//   quota-probe                                    세 서비스 실조회 결과를 터미널에 출력
//   quota-probe --services codex,claude            지정 서비스만 조회
//   quota-probe --sample                           실조회 없이 합성 데이터로만 렌더링/출력 확인
//   quota-probe --used                             남은 양 대신 사용량으로 표시(그림에도 적용)
//   quota-probe --compact                          메뉴바 초미니(C08-D) 모드로 그림 저장
//   quota-probe --render <png>                     메뉴바 그림(라이트·다크)을 PNG로 저장
//   quota-probe --render-popover <png>             팝오버 화면을 PNG로 저장
let args = CommandLine.arguments

func parseServices(from args: [String]) -> [Service] {
    guard let i = args.firstIndex(of: "--services"), i + 1 < args.count else {
        return Service.allCases
    }
    let raw = args[i + 1].split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces).lowercased() }
    return ServicePreferences.sanitizedEnabledServices(raw)
}

let enabledServices = parseServices(from: args)
let display: UsageDisplay = args.contains("--used") ? .used : .remaining
let style: MenuBarStyle = args.contains("--compact") ? .compact : .standard
let readings: [QuotaReading]
if args.contains("--sample") {
    let now = Date()
    let sampleByService: [Service: QuotaStatus] = [
        .codex: .ok(remainingPercent: 64, resetsAt: now.addingTimeInterval(2 * 3600 + 14 * 60)),
        .claude: .needsLogin("HTTP 401"),
        .antigravity: .ok(remainingPercent: 48, resetsAt: now.addingTimeInterval(45 * 60)),
    ]
    readings = enabledServices.map { QuotaReading(service: $0, status: sampleByService[$0] ?? .failed("sample")) }
} else {
    readings = await QuotaFetcher.fetchAll(services: enabledServices)
}

for r in readings {
    let name = r.service.displayName.padding(toLength: 12, withPad: " ", startingAt: 0)
    switch r.status {
    case let .ok(_, reset):
        print("\(name) \(r.status.label(as: display).padding(toLength: 5, withPad: " ", startingAt: 0)) \(QuotaFetcher.resetText(reset))")
    case let .needsLogin(why):
        print("\(name) ?     \(why)")
    case let .failed(why):
        print("\(name) -     \(why)")
    }
}

if let i = args.firstIndex(of: "--render"), i + 1 < args.count {
    let path = args[i + 1]
    let items = StatusBarRenderer.items(from: readings, enabledServices: enabledServices, display: display)
    let data = await MainActor.run { PreviewRenderer.png(for: items, style: style) }
    guard let data else { print("Failed to render menu bar PNG"); exit(1) }
    try data.write(to: URL(fileURLWithPath: path))
    print("Saved menu bar PNG: \(path)")
}

if let i = args.firstIndex(of: "--render-popover"), i + 1 < args.count {
    let path = args[i + 1]
    let dark = args.contains("--dark")
    let data = await MainActor.run {
        PreviewRenderer.popoverPNG(
            readings: readings,
            enabledServices: enabledServices,
            display: display,
            menuBarStyle: style,
            lastUpdated: Date(),
            dark: dark
        )
    }
    guard let data else { print("Failed to render popover PNG"); exit(1) }
    try data.write(to: URL(fileURLWithPath: path))
    print("Saved popover PNG: \(path)")
}
