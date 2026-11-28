import XCTest
@testable import BinDriveAuth

final class NASBackgroundTaskInventoryTests: XCTestCase {
    func testOnlyCompleteExplicitFinishedTasksProveDatedDrain() throws {
        let empty = try NASBackgroundTaskInventory.decode(Data(#"{"success":true,"data":{"total":0,"offset":0,"tasks":[]}}"#.utf8))
        XCTAssertTrue(empty.allObservedTasksFinished)
        let missing = try NASBackgroundTaskInventory.decode(Data(#"{"success":true,"data":{"total":2,"offset":0,"tasks":[{"taskid":"a","api":"SYNO.FileStation.CopyMove","finished":true},{"taskid":"b","api":"SYNO.FileStation.Compress"}]}}"#.utf8))
        XCTAssertEqual(missing.unfinishedCount,1); XCTAssertFalse(missing.allObservedTasksFinished)
        for payload in [
            #"{"success":true,"data":{"total":2,"offset":0,"tasks":[]}}"#,
            #"{"success":true,"data":{"total":0,"offset":1,"tasks":[]}}"#,
            #"{"success":true,"data":{"total":0,"offset":0}}"#,
            #"{"success":true,"data":{"total":2,"offset":0,"tasks":[{"taskid":"a","api":"SYNO.FileStation.CopyMove","finished":true},{"taskid":"a","api":"SYNO.FileStation.CopyMove","finished":true}]}}"#
        ] { XCTAssertThrowsError(try NASBackgroundTaskInventory.decode(Data(payload.utf8))) }
    }
}
