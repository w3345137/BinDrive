import XCTest
@testable import BinDriveCore

final class StartupReadinessTests: XCTestCase {
    func testReadinessRequiresEveryUserEntryPointGate() {
        let ready = StartupReadiness(
            processIdentifier: 42, build: "397", statusItemAttached: true,
            imageHasVisiblePixels: true, mainItemVisible: true, boundaryReady: true,
            actionConfigured: true
        )
        XCTAssertTrue(ready.isReady)
        XCTAssertFalse(StartupReadiness(
            processIdentifier: 42, build: "397", statusItemAttached: true,
            imageHasVisiblePixels: false, mainItemVisible: true, boundaryReady: true,
            actionConfigured: true
        ).isReady)
    }

    func testReadinessRoundTripsWithStableSchema() throws {
        let value = StartupReadiness(
            processIdentifier: 7, build: "397", statusItemAttached: true,
            imageHasVisiblePixels: true, mainItemVisible: true, boundaryReady: true,
            actionConfigured: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(StartupReadiness.self, from: encoder.encode(value))
        XCTAssertEqual(decoded.processIdentifier, value.processIdentifier)
        XCTAssertEqual(decoded.build, value.build)
        XCTAssertEqual(decoded.isReady, value.isReady)
        XCTAssertEqual(decoded.checkedAt.timeIntervalSince1970, value.checkedAt.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(value.schema, 1)
    }
}
