import UIKit
import XCTest
@testable import Snapper

/// The app runs exactly one scene. Pending-order state is guarded per
/// process by ``PendingOrderStore`` and its namespace claims; a second
/// scene would add a second set of view models racing the same slot,
/// so the Info.plist rules it out explicitly instead of relying on the
/// iPhone-only target (snapper-ios #258, plan section 3.4).
@MainActor
final class InfoPlistSceneTests: XCTestCase {

    func testMultipleScenesAreDisabled() throws {
        let manifest = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest") as? [String: Any],
            "Info.plist must declare UIApplicationSceneManifest."
        )

        XCTAssertEqual(manifest["UIApplicationSupportsMultipleScenes"] as? Bool, false)
        XCTAssertFalse(UIApplication.shared.supportsMultipleScenes)
    }
}
