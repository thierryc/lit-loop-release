import Foundation
import XCTest
@testable import Lit_Loop

final class UpdateTests: XCTestCase {
    private final class GitHubFixture: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let correct = request.url?.absoluteString == "https://api.github.com/repos/thierryc/lit-loop-release/contents/appcast.xml"
                && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture"
                && request.value(forHTTPHeaderField: "Accept") == "application/vnd.github.raw+json"
            let response = HTTPURLResponse(url: request.url!, statusCode: correct ? 200 : 401, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("<rss/>".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    func testPrivateFeedNegotiatesRawXMLAndRejectsBrowserOrigins() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let feed = try await PrivateUpdateFeed.start(token: "fixture", session: session)
        defer { feed.task.cancel() }
        let (data, response) = try await URLSession.shared.data(from: feed.url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "<rss/>")
        var browser = URLRequest(url: feed.url)
        browser.setValue("https://example.org", forHTTPHeaderField: "Origin")
        let (_, rejected) = try await URLSession.shared.data(for: browser)
        XCTAssertEqual((rejected as? HTTPURLResponse)?.statusCode, 403)
    }

    @MainActor func testGitHubArchiveCredentialIsScopedToReleaseAssets() {
        for (url, authorized) in [
            ("https://api.github.com/repos/thierryc/lit-loop-release/releases/assets/123", true),
            ("https://api.github.com/repos/thierryc/lit-loop-release/releases/assets/", false),
            ("https://api.github.com/repos/thierryc/lit-loop/releases/assets/123", false),
            ("https://api.github.com/repos/another/repository/releases/assets/123", false),
            ("https://release-assets.githubusercontent.com/github-production-release-asset/123", false)
        ] {
            let request = NSMutableURLRequest(url: URL(string: url)!)
            request.setValue("old value", forHTTPHeaderField: "Authorization")
            AppUpdates.prepareArchive(request, token: "fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), authorized ? "Bearer fixture" : nil)
            if authorized { XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/octet-stream") }
        }
    }
}
