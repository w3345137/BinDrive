import XCTest
@testable import BinDriveAuth
final class ConnectionCandidatesTests: XCTestCase {
    func testLANThenDirectThenOverlayWithoutDuplicate() {
        let lan = URL(string: "https://192.168.1.2:5001")!
        let direct = URL(string: "https://nas.example.com")!
        let overlay = URL(string: "https://127.0.0.1:55446")!
        XCTAssertEqual(SynologyNASService.connectionCandidates(local: lan, direct: direct, overlay: overlay, localIsEligible: true, remoteOnly: false), [lan, direct, overlay])
        XCTAssertEqual(SynologyNASService.connectionCandidates(local: lan, direct: direct, overlay: overlay, localIsEligible: false, remoteOnly: false), [direct, overlay])
        XCTAssertEqual(SynologyNASService.connectionCandidates(local: lan, direct: overlay, overlay: overlay, localIsEligible: true, remoteOnly: true), [overlay])
    }
    func testUnavailableRemoteNeverProbesUnrelatedLAN() {
        let lan = URL(string: "https://192.168.1.2:5001")!
        XCTAssertTrue(SynologyNASService.connectionCandidates(local: lan, direct: nil, overlay: nil, localIsEligible: false, remoteOnly: false).isEmpty)
    }
}
