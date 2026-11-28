import XCTest
@testable import BinDrive

final class InputMethodSwitchingTests: XCTestCase {
    func testFinderUsesSogouByDefault() {
        let policy = InputMethodRulePolicy(
            englishBundleIDs: InputMethodRulePolicy.initialEnglishBundleIDs
        )

        XCTAssertEqual(
            policy.targetSourceID(for: "com.apple.finder"),
            InputMethodRulePolicy.sogouPinyinSourceID
        )
    }

    func testKnownEnglishExceptionUsesABC() {
        let policy = InputMethodRulePolicy(
            englishBundleIDs: InputMethodRulePolicy.initialEnglishBundleIDs
        )

        XCTAssertEqual(
            policy.targetSourceID(for: "com.factorio"),
            InputMethodRulePolicy.abcSourceID
        )
    }

    func testRemovingExceptionReturnsApplicationToSogou() {
        var policy = InputMethodRulePolicy(englishBundleIDs: ["com.example.Editor"])
        XCTAssertEqual(
            policy.targetSourceID(for: "com.example.Editor"),
            InputMethodRulePolicy.abcSourceID
        )

        policy.englishBundleIDs.remove("com.example.Editor")
        XCTAssertEqual(
            policy.targetSourceID(for: "com.example.Editor"),
            InputMethodRulePolicy.sogouPinyinSourceID
        )
    }

    func testCustomDefaultSourceReplacesSogou() {
        let policy = InputMethodRulePolicy(
            englishBundleIDs: ["com.example.Editor"],
            defaultSourceID: "com.apple.inputmethod.SCIM.ITABC"
        )

        XCTAssertEqual(
            policy.targetSourceID(for: "com.apple.finder"),
            "com.apple.inputmethod.SCIM.ITABC"
        )
        XCTAssertEqual(
            policy.targetSourceID(for: "com.example.Editor"),
            InputMethodRulePolicy.abcSourceID
        )
    }
}
