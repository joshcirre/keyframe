import XCTest

// The app sources are compiled into this bundle rather than hosted in the app, so
// tests run without launching Keyframe or touching saved sessions.
final class SmokeTests: XCTestCase {
    func testSessionRoundTrips() throws {
        let session = Session.defaultSession()
        let decoded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded, session)
    }
}
