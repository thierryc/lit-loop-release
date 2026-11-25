import Foundation
import XCTest
@testable import Lit_Loop

final class UpdateTests: XCTestCase {
    func testSignedPublicFeedAndAutomaticUpdateDefaults() {
        let app = Bundle(for: AppUpdates.self)
        XCTAssertEqual(app.object(forInfoDictionaryKey: "SUFeedURL") as? String,
                       "https://raw.githubusercontent.com/thierryc/lit-loop-release/HEAD/appcast.xml")
        for key in ["SURequireSignedFeed", "SUEnableAutomaticChecks", "SUAutomaticallyUpdate"] {
            XCTAssertEqual(app.object(forInfoDictionaryKey: key) as? Bool, true, key)
        }
    }

    @MainActor func testPublicArchiveRequestsUseBinaryMediaTypeOnlyForReleaseAssets() {
        for (url, isReleaseAsset) in [
            ("https://api.github.com/repos/thierryc/lit-loop-release/releases/assets/123", true),
            ("https://api.github.com/repos/thierryc/lit-loop-release/releases/assets/", false),
            ("https://api.github.com/repos/thierryc/lit-loop/releases/assets/123", false),
            ("https://api.github.com/repos/another/repository/releases/assets/123", false),
            ("https://release-assets.githubusercontent.com/github-production-release-asset/123", false)
        ] {
            let request = NSMutableURLRequest(url: URL(string: url)!)
            request.setValue("old value", forHTTPHeaderField: "Authorization")
            AppUpdates.prepareArchive(request)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), isReleaseAsset ? "application/octet-stream" : nil)
        }
    }
}
