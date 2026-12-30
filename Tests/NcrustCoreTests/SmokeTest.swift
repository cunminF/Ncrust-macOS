import XCTest
@testable import NcrustCore

final class SmokeTest: XCTestCase {
    func testVersionPresent() {
        XCTAssertEqual(NcrustCoreInfo.bundleIdentifier, "com.takahashirinta.ncrust.macos")
    }
}
