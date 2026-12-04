//
//  UpdateControllerTests.swift
//  TapEQTests
//

import XCTest
@testable import TapEQ

final class UpdateControllerTests: XCTestCase {
    /// 32 bytes, base64: the shape of a real EdDSA public key.
    private let realKey = Data(repeating: 7, count: 32).base64EncodedString()
    private let feed = "https://raw.githubusercontent.com/owner/repo/master/appcast.xml"

    private func info(feed: String? = nil, key: String? = nil) -> [String: Any] {
        var info: [String: Any] = [:]
        info["SUFeedURL"] = feed
        info["SUPublicEDKey"] = key
        return info
    }

    func testReleaseBuildWithFeedAndKeyIsAvailable() {
        let result = UpdateController.availability(infoDictionary: info(feed: feed, key: realKey), isDebugBuild: false, isRunningTests: false)
        XCTAssertEqual(result, .available)
    }

    func testDebugBuildNeverUpdates() {
        let result = UpdateController.availability(infoDictionary: info(feed: feed, key: realKey), isDebugBuild: true, isRunningTests: false)
        XCTAssertNotEqual(result, .available)
    }

    func testTestHostNeverUpdates() {
        let result = UpdateController.availability(infoDictionary: info(feed: feed, key: realKey), isDebugBuild: false, isRunningTests: true)
        XCTAssertNotEqual(result, .available)
    }

    func testPlaceholderKeyIsNotAvailable() {
        let result = UpdateController.availability(infoDictionary: info(feed: feed, key: "REPLACE_WITH_PUBLIC_ED_KEY"), isDebugBuild: false, isRunningTests: false)
        XCTAssertNotEqual(result, .available)
    }

    func testMissingOrUnexpandedFeedIsNotAvailable() {
        for feed in [nil, "", "http://example.com/appcast.xml", "https://raw.githubusercontent.com/$(APP_GITHUB_REPOSITORY)/master/appcast.xml"] {
            let result = UpdateController.availability(infoDictionary: info(feed: feed, key: realKey), isDebugBuild: false, isRunningTests: false)
            XCTAssertNotEqual(result, .available, "feed: \(feed ?? "nil")")
        }
    }

    func testPublicKeyMustDecodeToThirtyTwoBytes() {
        XCTAssertTrue(UpdateController.isValidPublicEDKey(realKey))
        XCTAssertFalse(UpdateController.isValidPublicEDKey(nil))
        XCTAssertFalse(UpdateController.isValidPublicEDKey(""))
        XCTAssertFalse(UpdateController.isValidPublicEDKey(Data(repeating: 7, count: 31).base64EncodedString()))
        XCTAssertFalse(UpdateController.isValidPublicEDKey("not base64!"))
    }

    /// The feed URL ships in every build and can never change, so it must
    /// come out of the build fully expanded.
    func testBuiltFeedURLIsExpanded() throws {
        let feed = try XCTUnwrap(Bundle(for: AppModel.self).object(forInfoDictionaryKey: "SUFeedURL") as? String)
        XCTAssertFalse(feed.contains("$("), feed)
        XCTAssertTrue(feed.hasPrefix("https://raw.githubusercontent.com/"), feed)
        XCTAssertTrue(feed.hasSuffix("/appcast.xml"), feed)
    }
}
