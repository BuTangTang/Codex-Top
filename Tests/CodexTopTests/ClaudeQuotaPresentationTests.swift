import CodexTopCore
import Combine
import XCTest
@testable import CodexTop

@MainActor
final class ClaudeQuotaPresentationTests: XCTestCase {
    /// 周重置用本地 24 小时制，覆盖同一瞬间在两个时区分别是晚上和次日早上的情况。
    func testResetTimeIncludesEveningHour() throws {
        let reset = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-28T00:00:00Z"))
        let window = QuotaWindow(minutes: 10_080, usedPercent: 0, resetsAt: reset)
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US")
        for (zone, text) in [("America/New_York", "周日 19:00 重置"), ("Asia/Shanghai", "周一 08:00 重置")] {
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            XCTAssertEqual(UsageCardText.reset(window, at: reset.addingTimeInterval(-172_800), calendar: calendar), text)
        }
    }

    /// 仅手工传入合成快照。隔离目录不能因用户刷新而去读桌面版，也不能把历史日志转成订阅。
    func testCurrentPlanRejectsLogsAndExpiredWindows() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(stateDirectory: directory)
        defer { store.stop() }
        let now = Date()
        let windows = [QuotaWindow(minutes: 300, usedPercent: 100, resetsAt: now.addingTimeInterval(600)),
                       QuotaWindow(minutes: 10_080, usedPercent: 0)]
        store.publishClaudeQuota(QuotaSnapshot(observedAt: now, windows: windows, origin: .log))
        XCTAssertNil(store.claudeQuota(at: now))
        store.publishClaudeQuota(QuotaSnapshot(observedAt: now, windows: windows, origin: .account))
        XCTAssertEqual(store.claudeQuota(at: now)?.fiveHour?.remainingPercent, 0)
        XCTAssertEqual(store.claudeQuota(at: now.addingTimeInterval(600))?.windows, [windows[1]])
        XCTAssertNil(store.claudeQuota(at: now.addingTimeInterval(1_200)))
        store.refreshClaudeQuota()
        XCTAssertNil(store.claudePlanSnapshot)
    }

    /// 两张卡片始终等高，重复采样不触发发布，到达窗口重置时间后主动撤下旧比例。
    func testSharedCardHeightAndExpiryPublication() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(stateDirectory: directory)
        defer { store.stop() }
        let base = UsageCard.height(.codex, store: store)
        let now = Date()
        let snapshot = QuotaSnapshot(observedAt: now, windows: [
            QuotaWindow(minutes: 300, usedPercent: 50, resetsAt: now.addingTimeInterval(0.4)),
            QuotaWindow(minutes: 10_080, usedPercent: 10)
        ], origin: .account)
        var publications = 0
        let updates = store.$claudePlanSnapshot.dropFirst().sink { _ in publications += 1 }
        store.publishClaudeQuota(snapshot)
        store.publishClaudeQuota(snapshot)
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(UsageCard.height(.codex, store: store), base + UsageCard.quotaRow)
        XCTAssertEqual(UsageCard.height(.claudeCode, store: store), UsageCard.height(.codex, store: store))
        for _ in 0..<100 where publications < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(publications, 2)
        XCTAssertEqual(store.claudePlanSnapshot?.windows, [snapshot.windows[1]])
        XCTAssertEqual(UsageCard.height(.claudeCode, store: store), base)
        withExtendedLifetime(updates) {}
    }
}
