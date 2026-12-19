// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "QuotaMini",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    targets: [
        // 세 서비스 조회·해석 로직(앱과 시험 프로그램이 함께 씀)
        .target(
            name: "QuotaCore",
            resources: [.process("Resources")]
        ),
        // 메뉴바 그림·팝오버·앱 제어(AppKit + SwiftUI)
        .target(
            name: "QuotaMiniUI",
            dependencies: ["QuotaCore"],
            resources: [.process("Resources")]
        ),
        // 메뉴바 앱 실행 파일
        .executableTarget(name: "QuotaMiniApp", dependencies: ["QuotaMiniUI"]),
        // 시험 프로그램: 터미널 출력, `--render <png>`로 메뉴바 그림 미리보기
        .executableTarget(name: "quota-probe", dependencies: ["QuotaCore", "QuotaMiniUI"], path: "Sources/QuotaProbe"),
        .testTarget(name: "QuotaCoreTests", dependencies: ["QuotaCore"]),
        .testTarget(name: "QuotaMiniUITests", dependencies: ["QuotaMiniUI"]),
    ]
)
