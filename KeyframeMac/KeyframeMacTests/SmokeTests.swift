import XCTest

// The Mac sources are compiled into this bundle rather than hosted in the app, so
// running tests never launches Keyframe or touches the user's saved sessions.
final class SmokeTests: XCTestCase {
    func testSessionRoundTrips() throws {
        let session = MacSession()
        let decoded = try JSONDecoder().decode(MacSession.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(decoded.id, session.id)
    }
}
