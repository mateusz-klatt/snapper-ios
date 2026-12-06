import XCTest
@testable import Snapper

/// ``StrictJSON``: well-formed JSON with no repeated member name in any
/// object passes; a duplicate, including one hidden behind an escape,
/// or malformed input does not.
final class StrictJSONTests: XCTestCase {

    private func check(_ text: String) -> Bool {
        StrictJSON.isFreeOfDuplicateKeys(Data(text.utf8))
    }

    func testWellFormedInputPasses() {
        XCTAssertTrue(check(#" {"a":1,"b":[true,false,null,-1.5e3,"x\"\\\/\b\f\n\r\té"],"c":{},"d":[],"e":{"a":1}} "#))
        XCTAssertTrue(check(#"[{"a":1},{"a":2}]"#), "The same name in sibling objects is fine.")
        XCTAssertTrue(check(#""text""#))
        XCTAssertTrue(check("42"))
        XCTAssertTrue(check(String(decoding: PendingOrderFixture.wire(), as: UTF8.self)))
    }

    func testDuplicatesAreRefusedAtAnyDepth() {
        XCTAssertFalse(check(#"{"a":1,"a":2}"#))
        XCTAssertFalse(check(#"{"x":[{"a":1,"b":2,"a":3}]}"#))
        XCTAssertFalse(check(#"{"a_b":1,"a_b":2}"#), "Escapes are compared after unescaping.")
    }

    func testMalformedInputIsRefused() {
        let malformed = [
            "", "{", "}", "[1,]", "[1 2]", #"{"a" 1}"#, #"{"a":1,}"#, #"{"a":1 "b":2}"#, #"{1:2}"#,
            "tru", "nul", "-", #""unterminated"#, #""bad \q escape""#, #""\u12""#, #""\uzzzz""#,
            "{\"a\":\"line\nbreak\"}", "1 2", #"{"a":1}x"#, "\"\\",
        ]
        for text in malformed {
            XCTAssertFalse(check(text), text)
        }
    }

    func testNestingBeyondTheLimitIsRefused() {
        let depth = StrictJSON.maximumDepth
        XCTAssertTrue(check(String(repeating: "[", count: depth) + String(repeating: "]", count: depth)))
        XCTAssertFalse(check(String(repeating: "[", count: depth + 2) + String(repeating: "]", count: depth + 2)))
    }
}
