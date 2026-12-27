import Foundation

/// 팝오버 맨 아래에 보이는 앱 버전. 값은 굽기 때 `scripts/build-app.sh`가 Info.plist에 넣는다.
enum AppVersion {
    static func label(from info: [String: Any]?) -> String? {
        guard let version = info?["CFBundleShortVersionString"] as? String, !version.isEmpty else { return nil }
        return "v\(version)"
    }
}
