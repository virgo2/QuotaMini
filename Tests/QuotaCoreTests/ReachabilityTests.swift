import Foundation
import Testing
@testable import QuotaCore

/// 로그인 요구를 믿거나 CLI에 갱신을 맡기기 전에 하는 연결 확인. 실제 네트워크는 쓰지 않는다.
@Suite struct ReachabilityTests {
    /// 주소의 마지막 칸을 상태 코드로 돌려준다(`offline`이면 연결 실패). HEAD가 아니거나 토큰이 실리면 실패시킨다.
    final class StubProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            guard request.httpMethod == "HEAD", request.value(forHTTPHeaderField: "Authorization") == nil,
                  let url = request.url, let code = Int(url.lastPathComponent),
                  let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func reachable(_ answer: String) async throws -> Bool {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        return await isServerReachable(try #require(URL(string: "https://stub.invalid/\(answer)")), session: session)
    }

    /// 두 서버 모두 평소 HEAD에 404를 준다. 4xx도 서버까지 닿은 것이다.
    @Test(arguments: ["200", "404", "429"]) func serverAnswerMeansReachable(_ code: String) async throws {
        #expect(try await reachable(code))
    }

    /// 서버·프록시 장애(5xx)를 연결로 보면 로그인이 멀쩡한데도 `?`가 뜰 수 있다.
    @Test(arguments: ["500", "502", "503", "504"]) func serverFailureMeansUnreachable(_ code: String) async throws {
        #expect(try await !reachable(code))
    }

    @Test func noConnectionMeansUnreachable() async throws {
        #expect(try await !reachable("offline"))
    }
}
