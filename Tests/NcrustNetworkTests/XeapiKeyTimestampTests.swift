import XCTest
import Foundation
import NcrustCrypto
@testable import NcrustNetwork

final class XeapiKeyTimestampTests: XCTestCase {
    func testTimestampTextAcceptsJSONNumberAndString() {
        XCTAssertEqual(XeapiStateManager.timestampText(NSNumber(value: 1_779_955_023_124)), "1779955023124")
        XCTAssertEqual(XeapiStateManager.timestampText("1779955023124"), "1779955023124")
        XCTAssertNil(XeapiStateManager.timestampText(NSNull()))
        XCTAssertNil(XeapiStateManager.timestampText(true))
        XCTAssertNil(XeapiStateManager.timestampText(""))
    }

    func testNumericTimestampProducesExactServerSignatureFormula() throws {
        // 锁定 bug 场景：data.timestamp 为 NSNumber 时必须得到与 String(timestamp)+nonce 一致的 HMAC，
        // 而不是 jString 返回 nil 后拿空串去 sign。
        let json = "{\"code\":200,\"data\":{\"timestamp\":1779955023124,\"signature\":\"placeholder\"}}"
        let root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        let data = root["data"] as! [String: Any]
        let ts = XeapiStateManager.timestampText(data["timestamp"])
        XCTAssertEqual(ts, "1779955023124")
        let nonce = "1234567890123456"
        // fixture crypto/xeapi.json 中的 sign 输入正是 timestamp='1779955023124', nonce='1234567890123456'
        let expected = "ifwS7a8uKgwUqobqStzeaTDbzPEWYB23dWVCtfGI1Ko="
        XCTAssertEqual(XeapiCrypto.sign(timestamp: ts ?? "", nonce: nonce), expected)
        XCTAssertNotEqual(XeapiCrypto.sign(timestamp: "", nonce: nonce), expected)
    }
}
