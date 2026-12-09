// 目录监听的事件快照及入队失败合并。
import Testing
@testable import GatherHost

@Suite("目录监听：待入队事件")
struct SessionDirectoryMonitorTests {
    @Test("同一目录的新事件独立于正在提交的快照")
    func repeatedDirectoryKeepsNewEvent() {
        var pending = SessionDirectoryMonitor.PendingScan()
        pending.note(["/shoot/a"], eventID: 10)
        let submitted = pending
        pending = SessionDirectoryMonitor.PendingScan()
        pending.note(["/shoot/a"], eventID: 11)
        #expect(submitted.directories == ["/shoot/a"])
        #expect(submitted.eventID == 10)
        #expect(pending.directories == ["/shoot/a"])
        #expect(pending.eventID == 11)
    }

    @Test("入队失败合回旧批次，保留后来事件的游标")
    func mergesFailedBatchWithLaterEvents() {
        var pending = SessionDirectoryMonitor.PendingScan()
        pending.note(["/shoot/b"], eventID: 12)
        pending.note(["/shoot/a"], eventID: 10)
        #expect(pending.directories == ["/shoot/a", "/shoot/b"])
        #expect(pending.eventID == 12)
    }
}
