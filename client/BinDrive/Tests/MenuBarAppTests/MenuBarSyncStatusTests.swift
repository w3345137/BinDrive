import XCTest
import AppKit
import BinDriveCore
@testable import BinDrive

final class MenuBarSyncStatusTests: XCTestCase {
    func testHungTimeMachineCommandYieldsToNextRefresh() async {
        let timeout = await TimeMachineCommand.run(["5"], executable: "/bin/sleep", timeout: 0.1)
        XCTAssertEqual(timeout.status, -1)
        XCTAssertTrue(timeout.output.contains("超时"))
        let next = await TimeMachineCommand.run(["ok"], executable: "/bin/echo", timeout: 2)
        XCTAssertEqual(next.status, 0)
        XCTAssertEqual(next.output, "ok\n")
    }

    func testIsolatedDeleteKeepsOriginalFailureAndDoesNotAdvertiseRetry() {
        var row = NamespaceActivityRecord(id: "kernel:op", kind: .delete, relativePath: "folder", previousPath: nil,
            status: .failed, startedAt: Date(), updatedAt: Date(), completedAt: nil, errorMessage: "等待重试 · 超时")
        XCTAssertTrue(NASDashboardActivity.namespace(row).isWaitingForRetry)
        row.isHeldForReview = true
        let display = NASDashboardActivity.namespace(row)
        XCTAssertTrue(display.isHeldForReview)
        XCTAssertFalse(display.isWaitingForRetry)
        XCTAssertEqual(display.status, .failed)
        XCTAssertEqual(row.errorMessage, "等待重试 · 超时")
    }

    @MainActor
    func testEveryStatusRendersVisiblePixelsAtMenuBarSize() throws {
        for state in [MenuBarSyncStatus.ready, .changingFiles, .checking, .waitingForSystem(count: 2, limited: false), .waitingForRetry, .maintaining, .paused, .disconnected, .attention, .transferring(downloads: 1, uploads: 1)] {
            XCTAssertNotNil(NSImage(systemSymbolName: state.symbol, accessibilityDescription: nil))
            let image = MenuBarStatusImage.make(symbol: state.symbol)
            XCTAssertEqual(image.size, NSSize(width: 22, height: 18))
            XCTAssertTrue(image.isTemplate)
            let rep = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
            var nonempty = false
            for x in 0..<rep.pixelsWide {
                for y in 0..<rep.pixelsHigh where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 { nonempty = true }
            }
            XCTAssertTrue(nonempty, state.symbol)
        }
    }

    func testNamespaceWorkAndRetryHaveDistinctMenuStatesWithoutByteTransfers() {
        XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [], connected: true, paused: false,
            maintaining: false, failed: false, changingFiles: true, waitingForRetry: true), .changingFiles)
        XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [], connected: true, paused: false,
            maintaining: false, failed: false, waitingForRetry: true), .waitingForRetry)
        XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [], connected: true, paused: true,
            maintaining: false, failed: false, waitingForRetry: true), .paused)
    }

    func testOnlyWaitingUsesAnHourglassAndReportsItsReason() {
        let checking = MenuBarSyncStatus.resolve(transfers: [], connected: true, paused: false,
            maintaining: false, failed: false, pendingCount: nil)
        let waiting = MenuBarSyncStatus.resolve(transfers: [], connected: true, paused: false,
            maintaining: false, failed: false, pendingCount: 3, pendingCountIsLimited: true)
        let retry = MenuBarSyncStatus.resolve(transfers: [], connected: true, paused: false,
            maintaining: false, failed: false, waitingForRetry: true, pendingCount: 0)
        XCTAssertEqual(checking, .checking)
        XCTAssertFalse(checking.symbol.contains("hourglass"))
        XCTAssertEqual(waiting.symbol, "hourglass")
        XCTAssertTrue(waiting.label.contains("至少 3 项"))
        XCTAssertTrue(retry.symbol.contains("hourglass"))
        XCTAssertTrue(retry.label.contains("自动重试"))
    }

    @MainActor
    func testIdlePendingFallbackDoesNotFlipStatusIconToChecking() {
        XCTAssertGreaterThanOrEqual(AppModel.systemPendingFreshnessInterval, 180)
        let model = AppModel()
        model.systemPendingCount = 0
        model.systemPendingObservedAt = Date().addingTimeInterval(-55)
        XCTAssertEqual(model.dashboardSystemPendingCount, 0)
        model.systemPendingObservedAt = Date().addingTimeInterval(-(AppModel.systemPendingFreshnessInterval + 5))
        XCTAssertNil(model.dashboardSystemPendingCount)
    }

    private func record(_ status: TransferStatus, _ direction: TransferDirection = .download, age: Double = 0) -> TransferRecord {
        TransferRecord(id: UUID().uuidString, direction: direction, relativePath: "sample",
            totalBytes: 100, transferredBytes: status == .completed ? 100 : 10, status: status,
            startedAt: Date().addingTimeInterval(-10), updatedAt: Date().addingTimeInterval(-age), completedAt: nil, errorMessage: nil)
    }
    func testOnlyConfirmedSystemDownloadsUseQuietFailurePresentation() {
        for source in [DownloadRequestSource.system, .unknown, .fileViewer, .application, .keepDownloaded] {
            for direction in [TransferDirection.download, .upload] {
                let item = TransferRecord(id: UUID().uuidString, direction: direction, relativePath: "sample",
                    totalBytes: 10, transferredBytes: 10, status: .failed, startedAt: Date(), updatedAt: Date(),
                    completedAt: Date(), errorMessage: "远端哈希校验失败", requestSource: source)
                let quiet = source == .system && direction == .download
                XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [item], connected: true,
                    paused: false, maintaining: false, failed: false), quiet ? .ready : .attention)
            }
        }
    }

    func testSamePathDirectionsDoNotHideEachOthersActivity() {
        XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [record(.active, .upload, age: 10), record(.completed, .download)], connected: true, paused: false, maintaining: false, failed: false), .transferring(downloads: 0, uploads: 1))
    }
    func testDirectoryMaintenanceDoesNotAppearAsTransfer() {
        let state = MenuBarSyncStatus.resolve(transfers: [], connected: true, paused: false, maintaining: true, failed: false)
        XCTAssertEqual(state, .maintaining)
        XCTAssertFalse(state.symbol.contains("arrow"))
    }
    func testCompletedHistoryLeavesAppReady() {
        XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [record(.completed)], connected: true, paused: false, maintaining: false, failed: false), .ready)
    }
    func testActiveTransferRemainsVisibleWhileMaintenancePaused() {
        XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [record(.active, .upload)], connected: true, paused: true, maintaining: false, failed: false), .transferring(downloads: 0, uploads: 1))
    }
    func testOldActiveRowSupersededByCompletionDoesNotKeepSyncIcon() {
        XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [record(.active, age: 10), record(.completed)], connected: true, paused: false, maintaining: false, failed: false), .ready)
    }
    func testConnectionPauseAndFailureHaveDistinctStates() {
        XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [], connected: false, paused: false, maintaining: false, failed: false), .disconnected)
        XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [], connected: true, paused: true, maintaining: false, failed: false), .paused)
        XCTAssertEqual(MenuBarSyncStatus.resolve(transfers: [], connected: true, paused: false, maintaining: false, failed: true), .attention)
    }
    func testDashboardDoesNotHideSystemWorkWhenLocalDownloadsAreComplete() {
        let state = DashboardSyncStatus.resolve(connected: true, paused: false, failed: false,
            transferring: false, maintaining: false, pendingCount: 1, pendingCountIsLimited: false)
        XCTAssertEqual(state.title, "等待系统同步")
        XCTAssertTrue(state.detail.contains("1 项"))
        let recovery = DashboardSyncStatus.resolve(connected: true, paused: false, failed: false,
            transferring: true, maintaining: false, pendingCount: 0, pendingCountIsLimited: false)
        XCTAssertEqual(recovery.title, "正在同步")
    }

    func testDashboardUnknownOrCappedSnapshotCannotReportIdle() {
        XCTAssertEqual(DashboardSyncStatus.resolve(connected: true, paused: false, failed: false,
            transferring: false, maintaining: false, pendingCount: nil, pendingCountIsLimited: false).title, "正在核对 Finder 状态")
        let capped = DashboardSyncStatus.resolve(connected: true, paused: false, failed: false,
            transferring: false, maintaining: false, pendingCount: 0, pendingCountIsLimited: true)
        XCTAssertEqual(capped.title, "等待系统同步")
        XCTAssertTrue(capped.detail.contains("至少"))
    }

    func testDashboardPauseAndDisconnectDoNotReportIdle() {
        XCTAssertEqual(DashboardSyncStatus.resolve(connected: false, paused: false, failed: false,
            transferring: false, maintaining: false, pendingCount: 0, pendingCountIsLimited: false).title, "连接未就绪")
        XCTAssertEqual(DashboardSyncStatus.resolve(connected: true, paused: true, failed: false,
            transferring: false, maintaining: false, pendingCount: 0, pendingCountIsLimited: false).title, "同步已暂停")
    }

    /// "同步需处理" must name what is failing. The previous detail only pointed
    /// at a list that could contain nothing but successful transfers.
    func testFailureDetailCarriesTheReasonWhenOneIsKnown() {
        let named = DashboardSyncStatus.resolve(connected: true, paused: false, failed: true,
            transferring: false, maintaining: false, pendingCount: 0, pendingCountIsLimited: false,
            failureReason: KernelLaneIssue(reasons: ["remote": "网络异常", "dispatch": "版本冲突"]).errorDescription)
        XCTAssertEqual(named.title, "同步需处理")
        XCTAssertTrue(named.detail.contains("操作派发 · 版本冲突，远端变更 · 网络异常。后台正在重试"))

        let unnamed = DashboardSyncStatus.resolve(connected: true, paused: false, failed: true,
            transferring: false, maintaining: false, pendingCount: 0, pendingCountIsLimited: false)
        XCTAssertTrue(unnamed.detail.contains("最近活动"))
    }

    func testDashboardActivityIssueClassificationAndConciseErrorMessage() {
        let failedTransfer = NASDashboardActivity.transfer(TransferRecord(
            id: "t1", direction: .upload, relativePath: "docs/report.pdf",
            totalBytes: 100, transferredBytes: 10, status: .failed,
            startedAt: Date(), updatedAt: Date(), completedAt: nil,
            errorMessage: "远端版本冲突"
        ))
        XCTAssertTrue(failedTransfer.isIssue)
        XCTAssertEqual(failedTransfer.conciseErrorMessage, "远端版本冲突")

        let completedTransfer = NASDashboardActivity.transfer(record(.completed, .upload))
        XCTAssertFalse(completedTransfer.isIssue)
        XCTAssertNil(completedTransfer.conciseErrorMessage)

        var held = NamespaceActivityRecord(
            id: "kernel:del1", kind: .delete, relativePath: "archive", previousPath: nil,
            status: .failed, startedAt: Date(), updatedAt: Date(), completedAt: nil, errorMessage: nil
        )
        held.isHeldForReview = true
        let heldActivity = NASDashboardActivity.namespace(held)
        XCTAssertTrue(heldActivity.isIssue)
        XCTAssertTrue(heldActivity.conciseErrorMessage?.contains("已隔离") == true)
    }
}
