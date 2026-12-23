import Foundation
import XCTest

final class PluginLoadMessageTests: XCTestCase {
    func testBareStatusHasAnActionAndKeepsTheCode() {
        let message = PluginLoadMessage(NSError(domain: NSOSStatusErrorDomain, code: -3000))
        XCTAssertTrue(message.detail.contains("installed"))
        XCTAssertEqual(message.status, -3000)
        XCTAssertTrue(message.alertText.hasSuffix("(OSStatus -3000)"))
        #if os(iOS)
        let retry = PluginLoadMessage(NSError(domain: NSOSStatusErrorDomain, code: -3000), afterRetry: true)
        XCTAssertTrue(retry.detail.contains("save your session and reopen Keyframe"))
        XCTAssertFalse(message.detail.contains("reopen Keyframe"))
        XCTAssertEqual(message.status, retry.status)
        #endif
        let other = PluginLoadMessage(NSError(domain: NSURLErrorDomain, code: -3000,
                                               userInfo: [NSLocalizedDescriptionKey: "Couldn’t create the file."]))
        XCTAssertNil(other.status)
        XCTAssertEqual(other.alertText, "Couldn’t create the file.")
    }

    func testPluginInstructionsSurviveInBothLayouts() {
        let error = NSError(domain: NSOSStatusErrorDomain, code: -1, userInfo: [
            NSLocalizedDescriptionKey: "Samples unavailable.",
            NSLocalizedRecoverySuggestionErrorKey: "Open the instrument to download them."
        ])
        let message = PluginLoadMessage(error)
        XCTAssertEqual(message.detail, "Samples unavailable. Open the instrument to download them.")
        XCTAssertEqual(message.alertText, message.detail + " (OSStatus -1)")
        XCTAssertEqual(PluginLoadMessage(error, afterRetry: true), message)
        XCTAssertNil(PluginLoadMessage.skipped.status)
    }
}
