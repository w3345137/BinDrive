import XCTest
import AppKit
@testable import BinDrive

final class MenuBarLayoutTopologyTests: XCTestCase {
    let screen = CGRect(x: 0, y: 0, width: 1280, height: 800)
    func testCornerStrandedHiddenItemIsUnresolved() {
        let main = CGRect(x: 803, y: 0, width: 38, height: 33)
        let anchor = CGRect(x: -4213, y: 0, width: 5016, height: 33)
        let item = MenuBarLayoutPeer(id: "claude", windowID: 42, ownerPID: 123, mode: "drawer",
            fixedSystemItem: false, frame: CGRect(x: 1279, y: 799, width: 40, height: 33))
        let health = MenuBarLayoutHealth.evaluate(main: main, anchor: anchor, mainOnScreen: true,
            peers: [item], screens: [screen], enabled: true)
        XCTAssertEqual(health.unresolvedIDs, ["claude"])
        XCTAssertFalse(health.policySatisfied)
    }

    func testDisappearedWindowIsUnknownRatherThanHealthy() {
        let h = MenuBarLayoutHealth(mainVisible: true, gateAdjacent: true,
            exposedHiddenIDs: [], misplacedVisibleIDs: [], fixedSystemIDs: [])
        let report = MenuBarLayoutReport(build: "test", processIdentifier: 10, checkedAt: Date(),
            reason: "test", phase: "healthy", enabled: true, dragAttemptCount: 0, repairCount: 0,
            lifecycleEvents: [:], mainWindowID: 1, anchorWindowID: 2,
            peers: [peer("sogou", 927, mode: "visible")], health: h)
        let windows = [MenuBarWindowReference(windowID: 1, ownerPID: 10,
                frame: CGRect(x: 889,y: 0,width: 38,height: 33),title: "main"),
            MenuBarWindowReference(windowID: 2, ownerPID: 10,
                frame: CGRect(x: -4127,y: 0,width: 5016,height: 33),title: "anchor")]
        let actual = report.liveHealth(windows: windows, screens: [screen])
        XCTAssertEqual(actual.unresolvedIDs, ["sogou"])
        XCTAssertFalse(actual.policySatisfied)
    }
    func testVisiblePlacementDropsOutsideHiddenSpacerAndPreservesMainAsBoundary() {
        let main = CGRect(x:889,y:0,width:38,height:33)
        let anchor = CGRect(x:-4127,y:0,width:5016,height:33)
        let point = MenuBarLayoutHealth.visibleDropPoint(main:main,sourceY:16.5)
        XCTAssertGreaterThan(point.x,main.maxX)
        XCTAssertFalse(anchor.contains(point))
        let restored = peer("sogou",927,mode:"visible")
        let health = MenuBarLayoutHealth.evaluate(main:main,anchor:anchor,mainOnScreen:true,
            peers:[restored],screens:[screen],enabled:true)
        XCTAssertTrue(health.policySatisfied)
        let oldSide = peer("sogou",848,mode:"visible")
        XCTAssertFalse(MenuBarLayoutHealth.evaluate(main:main,anchor:anchor,mainOnScreen:true,
            peers:[oldSide],screens:[screen],enabled:true).policySatisfied)
    }
    func testSystemPreferenceKeyIsIndependentOfRedactedWindowTitle() {
        XCTAssertEqual(MenuBarLayoutHealth.systemPositionKey(id:"com.apple.controlcenter|com.apple.menuextra.sound"), "NSStatusItem Preferred Position Sound")
        XCTAssertEqual(MenuBarLayoutHealth.ownPosition(nextToVisible:317),318)
        XCTAssertNil(MenuBarLayoutHealth.systemPositionKey(id:"third.party|sound"))
    }
    func testRedactedWindowTitlesDoNotTurnFixedClockIntoMovableItem() {
        XCTAssertTrue(MenuBarLayoutHealth.isFixedSystemItem(id:"com.apple.controlcenter|com.apple.menuextra.clock"))
        XCTAssertTrue(MenuBarLayoutHealth.isFixedSystemItem(id:"com.apple.controlcenter|com.apple.menuextra.controlcenter"))
        XCTAssertFalse(MenuBarLayoutHealth.isFixedSystemItem(id:"com.apple.controlcenter|com.apple.menuextra.focusmode"))
    }
    func peer(_ id: String, _ x: Double, mode: String = "drawer", fixed: Bool = false) -> MenuBarLayoutPeer {
        MenuBarLayoutPeer(id: id, windowID: 42, ownerPID: 1, mode: mode,
            fixedSystemItem: fixed, frame: CGRect(x: x, y: 0, width: 38, height: 33))
    }
    func testIncidentCannotPassMerelyBecauseOwnItemsAreAdjacent() {
        let health = MenuBarLayoutHealth.evaluate(main: CGRect(x: 515,y: 0,width: 38,height: 33),
            anchor: CGRect(x: -4501,y: 0,width: 5016,height: 33),mainOnScreen: false,
            peers: [peer("input",774),peer("focus",889),peer("sound",927,mode:"visible")],
            screens:[screen],enabled:true)
        XCTAssertTrue(health.gateAdjacent)
        XCTAssertEqual(health.exposedHiddenIDs,["focus","input"])
        XCTAssertFalse(health.boundaryReady)
        XCTAssertFalse(health.policySatisfied)
    }
    func testFixedClockIsExplicitlyReportedAndOffscreenVisibleItemIsNotHiddenBySuccess() {
        let health = MenuBarLayoutHealth.evaluate(main:CGRect(x:889,y:0,width:38,height:33),
            anchor:CGRect(x:-4127,y:0,width:5016,height:33),mainOnScreen:true,
            peers:[peer("input",-4165),peer("sogou",-4203,mode:"visible"),peer("clock",1238,fixed:true),peer("sound",927,mode:"visible")],
            screens:[screen],enabled:true)
        XCTAssertTrue(health.boundaryReady)
        XCTAssertEqual(health.fixedSystemIDs,["clock"])
        XCTAssertEqual(health.misplacedVisibleIDs,["sogou"])
        XCTAssertFalse(health.policySatisfied)
    }
    func testExposedClassificationOnAnotherDisplayRowDoesNotMoveThisBoundary() {
        var other = peer("other",300)
        other = MenuBarLayoutPeer(id:other.id,windowID:other.windowID,ownerPID:1,mode:other.mode,
            fixedSystemItem:false,frame:CGRect(x:300,y:900,width:38,height:33))
        let h = MenuBarLayoutHealth.evaluate(main:CGRect(x:600,y:0,width:38,height:33),
            anchor:CGRect(x:-4416,y:0,width:5016,height:33),mainOnScreen:true,
            peers:[other],screens:[screen,CGRect(x:0,y:900,width:1280,height:800)],enabled:true)
        XCTAssertTrue(h.policySatisfied)
    }
    func testNegativeCoordinateOnRealSecondaryScreenIsNotAssumedHidden() {
        let h = MenuBarLayoutHealth.evaluate(main:CGRect(x:600,y:0,width:38,height:33),
            anchor:CGRect(x:-4416,y:0,width:5016,height:33),mainOnScreen:true,
            peers:[peer("left-display",-100)],screens:[screen,CGRect(x:-1280,y:0,width:1280,height:800)],enabled:true)
        XCTAssertEqual(h.exposedHiddenIDs,["left-display"])
    }
    @MainActor
    func testStoppedObserverDropsQueuedWakeAndOldLifetimeEvents() async throws {
        let workspace = NotificationCenter(); let application = NotificationCenter()
        var events:[MenuBarLayoutLifecycle.Event] = []
        let observer = MenuBarLayoutLifecycle(workspace:workspace,application:application) {events.append($0)}
        observer.start()
        workspace.post(name:NSWorkspace.didWakeNotification,object:nil)
        observer.stop() // event is queued on MainActor, but belongs to the old epoch.
        observer.start()
        workspace.post(name:NSWorkspace.activeSpaceDidChangeNotification,object:nil)
        try await Task.sleep(for:.milliseconds(40))
        XCTAssertEqual(events,[.space])
        observer.stop()
        application.post(name:NSApplication.didChangeScreenParametersNotification,object:nil)
        workspace.post(name:NSWorkspace.screensDidWakeNotification,object:nil)
        try await Task.sleep(for:.milliseconds(40))
        XCTAssertEqual(events,[.space])
    }
    @MainActor
    func testSleepWakeSpaceAndDisplayEventsDeliveredOnceAcrossRestart() async throws {
        let workspace = NotificationCenter(); let application = NotificationCenter()
        var events:[MenuBarLayoutLifecycle.Event] = []
        let observer = MenuBarLayoutLifecycle(workspace:workspace,application:application) {events.append($0)}
        observer.start(); observer.start() // must replace, not duplicate registrations.
        workspace.post(name:NSWorkspace.willSleepNotification,object:nil)
        workspace.post(name:NSWorkspace.didWakeNotification,object:nil)
        workspace.post(name:NSWorkspace.screensDidWakeNotification,object:nil)
        workspace.post(name:NSWorkspace.activeSpaceDidChangeNotification,object:nil)
        application.post(name:NSApplication.didChangeScreenParametersNotification,object:nil)
        try await Task.sleep(for:.milliseconds(60))
        XCTAssertEqual(events,[.sleep,.wake,.screenWake,.space,.screen])
        observer.stop()
    }
}
