import Foundation
import UserNotifications
import XCTest
@testable import Ghostty

/// While Floaterm is frontmost, `willPresent` decides whether a delivered notice shows at all.
/// App-level notices (login expired, account switch, auto-login) carry no `surface`: they must not vanish.
final class FloatForegroundNoticeTests: XCTestCase {
    func testAppLevelNoticeWithoutSurfaceShowsAsBannerAndInTheList() {
        var asked = false
        let options = AppDelegate.foregroundPresentation(userInfo: [:]) {
            asked = true
            return false
        }
        XCTAssertTrue(options.contains(.banner))
        XCTAssertTrue(options.contains(.list))
        XCTAssertFalse(asked, "app-level notices do not depend on a surface's focus")
    }

    func testSurfaceNoticeStillFollowsTheSurfaceFocusRule() {
        let info: [AnyHashable: Any] = ["surface": UUID().uuidString, "requireFocus": true]
        XCTAssertEqual(AppDelegate.foregroundPresentation(userInfo: info) { false }, [])
        XCTAssertEqual(AppDelegate.foregroundPresentation(userInfo: info) { true }, [.banner, .sound])
    }
}
