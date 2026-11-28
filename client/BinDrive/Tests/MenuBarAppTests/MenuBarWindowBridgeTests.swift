import XCTest
import CoreGraphics
@testable import BinDrive

final class MenuBarWindowBridgeTests: XCTestCase {
    private let frame = CGRect(x: 900, y: 0, width: 38, height: 33)

    private func window(_ id: CGWindowID, frame: CGRect, pid: Int32 = 42,
                        onScreen: Bool = true) -> MenuBarWindowReference {
        MenuBarWindowReference(windowID: id, ownerPID: pid, frame: frame,
                               title: "", onScreen: onScreen)
    }

    func testExactMatchRequiresSameOwner() {
        let other = window(1, frame: frame, pid: 43)
        let own = window(2, frame: frame)
        XCTAssertEqual(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: frame,
                                                     in: [other, own])?.windowID, 2)
        XCTAssertNil(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: frame, in: [other]))
    }

    func testMoveRowAllowsInsetItemsAndHiddenSiblingsButRejectsOtherRows() {
        let peer = CGRect(x: -4400, y: 0, width: 38, height: 24)
        XCTAssertTrue(MenuBarWindowBridge.sharesMenuRow(frame, peer))
        XCTAssertFalse(MenuBarWindowBridge.sharesMenuRow(frame, peer.offsetBy(dx: 0, dy: 30)))
        XCTAssertFalse(MenuBarWindowBridge.sharesMenuRow(frame, .zero))
        XCTAssertFalse(MenuBarWindowBridge.sharesMenuRow(frame, peer.offsetBy(dx: 0, dy: 20_000)))
    }

    func testOffscreenWindowRemainsMatchable() {
        let hidden = CGRect(x: -4203, y: 0, width: 38, height: 33)
        XCTAssertEqual(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: hidden,
            in: [window(7, frame: hidden, onScreen: false)])?.windowID, 7)
    }

    func testVerticalButtonInsetDifferenceCanMatch() {
        let ax = CGRect(x: 900, y: 4.5, width: 38, height: 24)
        XCTAssertEqual(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: ax,
            in: [window(3, frame: frame)])?.windowID, 3)
    }

    func testActualPaddedAXContentBindsToWholeStatusWindowWithoutPickingNeighbor() {
        let fixtures: [(CGRect, CGRect)] = [
            (CGRect(x: 935, y: 5.5, width: 22, height: 22), CGRect(x: 927, y: 0, width: 38, height: 33)),
            (CGRect(x: -4160, y: 5.5, width: 25, height: 22), CGRect(x: -4168, y: 0, width: 41, height: 33)),
            (CGRect(x: -4231, y: 5.5, width: 16.5, height: 22), CGRect(x: -4239, y: 0, width: 33, height: 33)),
            (CGRect(x: -4355, y: 5.5, width: 22, height: 22), CGRect(x: -4365, y: 0, width: 44, height: 33)),
            (CGRect(x: 1011, y: 5.5, width: 142.5, height: 22), CGRect(x: 1003, y: 0, width: 159, height: 33))
        ]
        for (ax, whole) in fixtures {
            XCTAssertEqual(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: ax,
                in: [window(1, frame: whole.offsetBy(dx: whole.width, dy: 0)), window(2, frame: whole)])?.windowID, 2)
        }
    }

    func testDistantWindowIsNotFallbackForMissingItem() {
        let neighbor = frame.offsetBy(dx: 38, dy: 0)
        XCTAssertNil(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: frame,
            in: [window(4, frame: neighbor)]))
        XCTAssertNil(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: frame,
            in: [window(5, frame: frame.offsetBy(dx: 0, dy: 900))]))
    }

    func testEqualDistanceIsAmbiguousRegardlessOfInventoryOrder() {
        let left = window(1, frame: frame.offsetBy(dx: -2, dy: 0))
        let right = window(2, frame: frame.offsetBy(dx: 2, dy: 0))
        for inventory in [[left, right], [right, left]] {
            XCTAssertNil(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: frame, in: inventory))
        }
    }

    func testNearlyEqualDistanceAlsoRejectsIdentityGuess() {
        let exact = window(1, frame: frame)
        let near = window(2, frame: frame.offsetBy(dx: 1, dy: 0))
        XCTAssertNil(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: frame, in: [exact, near]))
    }

    func testClearUniqueNearestCandidateWins() {
        let exact = window(1, frame: frame)
        let near = window(2, frame: frame.offsetBy(dx: 4, dy: 0))
        XCTAssertEqual(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: frame,
            in: [near, exact])?.windowID, 1)
    }

    func testInvalidObservationGeometryCannotMatch() {
        let invalid = [CGRect.zero, CGRect.null, CGRect.infinite,
                       CGRect(x: CGFloat.nan, y: 0, width: 38, height: 33),
                       CGRect(x: 900, y: 0, width: -38, height: 33)]
        for bad in invalid {
            XCTAssertNil(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: bad,
                in: [window(1, frame: frame)]))
        }
    }

    func testInvalidCandidateGeometryCannotDisplaceValidMatch() {
        let invalid = [CGRect.zero, CGRect.null, CGRect.infinite,
                       CGRect(x: 900, y: CGFloat.nan, width: 38, height: 33)]
        let inventory = invalid.enumerated().map { window(CGWindowID($0.offset + 10), frame: $0.element) }
            + [window(1, frame: frame)]
        XCTAssertEqual(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: frame,
            in: inventory)?.windowID, 1)
        XCTAssertNil(MenuBarWindowBridge.bestMatch(ownerPID: 0, frame: frame,
            in: [window(2, frame: frame, pid: 0)]))
    }

    func testWrongSizedWindowIsNotAStatusItemMatch() {
        let wide = CGRect(x: 900, y: 0, width: 5000, height: 33)
        XCTAssertNil(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: frame,
            in: [window(1, frame: wide)]))
        XCTAssertNil(MenuBarWindowBridge.bestMatch(ownerPID: 42, frame: frame,
            in: [window(0, frame: frame)]))
    }
}
