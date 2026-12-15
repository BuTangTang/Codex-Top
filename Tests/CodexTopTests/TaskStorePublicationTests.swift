import Combine
import XCTest
import CSQLite
import CodexTopCore
@testable import CodexTop

final class TaskStorePublicationTests: XCTestCase {
    /// 相同文件仍参与刷新，但不得广播整个数据仓库或触发窗口重排，刷新按钮仍接收忙碌状态。
    @MainActor func testUnchangedRefreshOnlyPublishesBusyTransitions() async throws {
        let directory = try makeFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(stateDirectory: directory)
        await store.refresh()
        let firstRefresh = store.lastRefresh
        var updates = 0, layoutUpdates = 0, storeUpdates = 0
        var busy: [Bool] = []
        var subscriptions = Set<AnyCancellable>()
        store.objectWillChange.sink { storeUpdates += 1 }.store(in: &subscriptions)
        store.$tasks.dropFirst().sink { _ in updates += 1 }.store(in: &subscriptions)
        store.$graph.dropFirst().sink { _ in updates += 1 }.store(in: &subscriptions)
        store.$preferences.dropFirst().sink { _ in updates += 1 }.store(in: &subscriptions)
        store.$historicalQuota.dropFirst().sink { _ in updates += 1 }.store(in: &subscriptions)
        store.$quota.dropFirst().sink { _ in updates += 1 }.store(in: &subscriptions)
        store.$sourceWarning.dropFirst().sink { _ in updates += 1 }.store(in: &subscriptions)
        store.$loading.dropFirst().sink { _ in updates += 1 }.store(in: &subscriptions)
        store.refreshState.$isRefreshing.dropFirst().sink { busy.append($0) }.store(in: &subscriptions)
        store.onChange = { layoutUpdates += 1 }

        await store.refresh()

        XCTAssertEqual(updates, 0)
        XCTAssertEqual(storeUpdates, 0, "后台检查的忙碌切换不能唤醒圆环和隐藏任务列表")
        XCTAssertEqual(layoutUpdates, 0)
        XCTAssertEqual(busy, [true, false])
        XCTAssertGreaterThan(try XCTUnwrap(store.lastRefresh), try XCTUnwrap(firstRefresh))
        XCTAssertEqual(store.runningCount, 1)
        withExtendedLifetime(subscriptions) {}
    }

    /// 新完成事件及数据源丢失仍立即发布；相同失败不反复重排，恢复后重新显示真实状态。
    @MainActor func testChangedRecordAndSourceRecoveryStillUpdate() async throws {
        let directory = try makeFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(stateDirectory: directory)
        await store.refresh()
        var layoutUpdates = 0
        var busy: [Bool] = []
        let subscription = store.refreshState.$isRefreshing.dropFirst().sink { busy.append($0) }
        store.onChange = { layoutUpdates += 1 }
        try appendEvent("task_complete", to: directory.appendingPathComponent("task.jsonl"))
        await store.refresh()
        XCTAssertEqual(store.selected.first?.activity.phase, .completed)
        XCTAssertEqual(store.completionSequence, 1)
        XCTAssertEqual(layoutUpdates, 1)

        let database = directory.appendingPathComponent("state_5.sqlite")
        let backup = directory.appendingPathComponent("synthetic-backup.sqlite")
        try FileManager.default.moveItem(at: database, to: backup)
        await store.refresh()
        XCTAssertEqual(store.selected.first?.activity.phase, .unknown)
        XCTAssertNotNil(store.sourceWarning)
        XCTAssertTrue(store.freshTasks.isEmpty, "数据不可用时不能把未读记录当成完成证据")
        let afterFailure = layoutUpdates
        await store.refresh()
        XCTAssertEqual(layoutUpdates, afterFailure)
        try FileManager.default.moveItem(at: backup, to: database)
        await store.refresh()
        XCTAssertEqual(store.selected.first?.activity.phase, .completed)
        XCTAssertNil(store.sourceWarning)
        XCTAssertEqual(store.freshTasks.map(\.id), ["synthetic"])
        XCTAssertEqual(store.completionSequence, 1, "读取恢复不重复提醒")
        XCTAssertGreaterThan(layoutUpdates, afterFailure)
        XCTAssertEqual(busy, [true, false, true, false, true, false, true, false])
        XCTAssertFalse(store.refreshing, "数据源失败及恢复后仍须解除刷新按钮的忙碌禁用")
        store.markFinishedSeen("synthetic")
        try FileManager.default.moveItem(at: database, to: backup)
        await store.refresh()
        try FileManager.default.moveItem(at: backup, to: database)
        await store.refresh()
        XCTAssertTrue(store.freshTasks.isEmpty, "恢复后不能把已经看过的结果重新算作未读")
        XCTAssertEqual(store.completionSequence, 1)
        withExtendedLifetime(subscription) {}
    }

    /// 用同一个合成时钟跨过旧的十分钟期限和默认七天自动移出期限。
    @MainActor func testUnseenCompletionSurvivesTimeAndRestartUntilSeen() async throws {
        let directory = try makeFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(stateDirectory: directory)
        await store.refresh()
        try appendEvent("task_complete", to: directory.appendingPathComponent("task.jsonl"))
        await store.refresh()
        let original = try XCTUnwrap(store.freshFinished["synthetic"])

        await store.refresh(now: original.addingTimeInterval(11 * 60))
        XCTAssertEqual(store.freshTasks.map(\.id), ["synthetic"])
        XCTAssertTrue(store.finished.isEmpty)
        XCTAssertTrue(store.ledGroups(sleeping: true).contains(.init(text: "1", tone: .done)))

        let later = original.addingTimeInterval(8 * 86_400)
        await store.refresh(now: later)
        XCTAssertEqual(store.preferences.selectedIDs, ["synthetic"])
        XCTAssertEqual(store.freshFinished["synthetic"], original)
        let restored = TaskStore(stateDirectory: directory)
        await restored.refresh(now: later)
        XCTAssertEqual(restored.freshFinished["synthetic"], original, "重启不能重置完成时间")
        XCTAssertEqual(restored.completionSequence, 0, "恢复未读不重播完成动画")
        XCTAssertEqual(restored.deviceListedTasks().map(\.section), [.fresh])

        restored.markFinishedSeen("synthetic")
        await restored.refresh(now: later)
        XCTAssertTrue(restored.freshTasks.isEmpty)
        XCTAssertEqual(restored.preferences.automaticallyRemovedIDs, ["synthetic"], "已看后恢复原有的自动移出规则")
    }

    @MainActor func testSeeingOneOrAllCompletionsPersistsWithoutReplayingHistory() async throws {
        let directory = try makeFixture(extraTasks: ["second": "task_started", "history": "task_complete", "running": "task_started"])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(stateDirectory: directory)
        await store.refresh()
        XCTAssertTrue(store.freshTasks.isEmpty, "旧偏好首次读取已完成的任务不补报")
        try appendEvent("task_complete", to: directory.appendingPathComponent("task.jsonl"))
        try appendEvent("task_complete", to: directory.appendingPathComponent("second.jsonl"))
        await store.refresh()
        XCTAssertEqual(Set(store.freshTasks.map(\.id)), ["synthetic", "second"])
        XCTAssertEqual(store.ledGroups().map(\.text), ["1", "2"])
        store.markFinishedSeen("synthetic")
        XCTAssertEqual(store.ledGroups().map(\.text), ["1", "1"])

        let restored = TaskStore(stateDirectory: directory)
        var resizedTo: [String] = []
        restored.onChange = { [weak restored] in resizedTo = restored?.ledGroups().map(\.text) ?? [] }
        await restored.refresh()
        XCTAssertEqual(resizedTo, ["1", "1"], "首次调整窗口宽度时必须包含恢复的未读数字")
        restored.paused = true
        XCTAssertEqual(resizedTo, ["?"])
        restored.paused = false
        XCTAssertEqual(resizedTo, ["1", "1"])
        XCTAssertEqual(restored.freshTasks.map(\.id), ["second"])
        XCTAssertEqual(Set(restored.finished.map(\.id)), ["history", "synthetic"])
        restored.markAllFinishedSeen()
        XCTAssertEqual(restored.ledGroups().map(\.text), ["1"])
        let afterAllSeen = TaskStore(stateDirectory: directory)
        await afterAllSeen.refresh()
        XCTAssertTrue(afterAllSeen.freshTasks.isEmpty)
        XCTAssertEqual(Set(afterAllSeen.finished.map(\.id)), ["history", "synthetic", "second"])
    }

    @MainActor func testAnotherTurnFinishingBetweenReadsReplacesOldReminder() async throws {
        let directory = try makeFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(stateDirectory: directory)
        let log = directory.appendingPathComponent("task.jsonl")
        await store.refresh()
        try appendEvent("task_complete", to: log)
        let now = Date()
        await store.refresh(now: now)
        for offset in [60.0, 120.0] {
            let next = now.addingTimeInterval(offset)
            try appendEvent("task_started", to: log, at: next.addingTimeInterval(-10))
            try appendEvent("task_complete", to: log, at: next)
            await store.refresh(now: next)
            XCTAssertEqual(store.freshFinished, ["synthetic": next])
            store.markAllFinishedSeen()
        }
        XCTAssertEqual(store.completionSequence, 3)
    }

    @MainActor func testDeselectionAndRerunClearUnseenCompletionsAcrossRestart() async throws {
        let directory = try makeFixture(extraTasks: ["second": "task_started"])
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TaskStore(stateDirectory: directory)
        let second = directory.appendingPathComponent("second.jsonl")
        await store.refresh()
        try appendEvent("task_complete", to: directory.appendingPathComponent("task.jsonl"))
        try appendEvent("task_complete", to: second)
        await store.refresh()
        XCTAssertEqual(store.freshTasks.count, 2)

        store.removeFromMonitoring("synthetic")
        store.applySelection(["synthetic"], original: [])
        XCTAssertEqual(store.freshTasks.map(\.id), ["second"], "重新关注不能找回已移除的提醒")
        try appendEvent("task_started", to: second)
        await store.refresh()
        XCTAssertTrue(store.freshTasks.isEmpty)
        let restored = TaskStore(stateDirectory: directory)
        await restored.refresh()
        XCTAssertTrue(restored.freshTasks.isEmpty)
        XCTAssertEqual(restored.finished.map(\.id), ["synthetic"])
        XCTAssertEqual(restored.active.map(\.id), ["second"])
        try appendEvent("task_complete", to: second)
        await restored.refresh()
        XCTAssertEqual(restored.freshTasks.map(\.id), ["second"], "新一轮完成仍提醒")
    }

    /// 子任务从等待进入终态后，本轮过期判断必须读取新图，不能沿用刷新前的等待状态。
    @MainActor func testRetentionUsesUpdatedChildGraphInSameRefresh() async throws {
        let directory = try makeFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = Date().addingTimeInterval(-8 * 86_400)
        let childLog = directory.appendingPathComponent("child.jsonl")
        try event("task_complete", at: old).write(to: directory.appendingPathComponent("task.jsonl"))
        try event("exec_approval_request", at: old).write(to: childLog)
        var connection: OpaquePointer?
        guard sqlite3_open(directory.appendingPathComponent("state_5.sqlite").path, &connection) == SQLITE_OK else {
            if let connection { sqlite3_close(connection) }
            throw NSError(domain: "fixture", code: 1)
        }
        defer { sqlite3_close(connection) }
        let timestamp = Int(old.timeIntervalSince1970)
        let sql = """
        UPDATE threads SET created_at=\(timestamp),updated_at=\(timestamp);
        INSERT INTO threads VALUES('child','合成子任务','/synthetic','\(childLog.path)',\(timestamp),\(timestamp),0);
        CREATE TABLE thread_spawn_edges(parent_thread_id TEXT,child_thread_id TEXT);
        INSERT INTO thread_spawn_edges VALUES('synthetic','child');
        """
        XCTAssertEqual(sqlite3_exec(connection, sql, nil, nil, nil), SQLITE_OK)
        let store = TaskStore(stateDirectory: directory)
        await store.refresh()
        XCTAssertEqual(store.preferences.selectedIDs, ["synthetic"])
        XCTAssertEqual(store.graph.activity(for: try XCTUnwrap(store.graph.roots.first)).phase, .waiting)

        let handle = try FileHandle(forWritingTo: childLog)
        try handle.seekToEnd()
        try handle.write(contentsOf: event("turn_aborted", at: old))
        try handle.close()
        await store.refresh()

        XCTAssertEqual(store.tasks.first(where: { $0.id == "child" })?.activity.phase, .stopped)
        XCTAssertTrue(store.preferences.selectedIDs.isEmpty)
        XCTAssertEqual(store.preferences.automaticallyRemovedIDs, ["synthetic"])
    }

    /// 根已完成而子任务仍运行时，完成提示跟随子项；取消关注后完成不提示。
    @MainActor func testCompletionFollowsSelectedChildAndStopsAfterDeselection() async throws {
        let directory = try makeFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        try event("task_complete").write(to: directory.appendingPathComponent("task.jsonl"))
        let childLog = directory.appendingPathComponent("child.jsonl")
        try event("task_started").write(to: childLog)
        var connection: OpaquePointer?
        guard sqlite3_open(directory.appendingPathComponent("state_5.sqlite").path, &connection) == SQLITE_OK else {
            if let connection { sqlite3_close(connection) }; throw NSError(domain: "fixture", code: 1)
        }
        defer { sqlite3_close(connection) }
        let now = Int(Date().timeIntervalSince1970)
        let sql = """
        INSERT INTO threads VALUES('child','合成子任务','/synthetic','\(childLog.path)',\(now),\(now),0);
        CREATE TABLE thread_spawn_edges(parent_thread_id TEXT,child_thread_id TEXT);
        INSERT INTO thread_spawn_edges VALUES('synthetic','child');
        """
        XCTAssertEqual(sqlite3_exec(connection, sql, nil, nil, nil), SQLITE_OK)
        let store = TaskStore(stateDirectory: directory)
        await store.refresh()
        XCTAssertEqual(store.runningCount, 1)
        XCTAssertEqual(store.completionSequence, 0)
        try appendEvent("task_complete", to: childLog)
        await store.refresh()
        XCTAssertEqual(store.completionSequence, 1)
        XCTAssertEqual(store.runningCount, 0)
        XCTAssertEqual(store.statusSummary.phase, .completed, "已读取的运行汇总必须跟随子项完成失效")
        // D-91：刚完成的进“刚完成”一段和悬浮球的绿色个数，不在“已结束”里。
        XCTAssertEqual(store.freshTasks.map(\.id), ["synthetic"])
        XCTAssertFalse(store.finished.contains { $0.id == "synthetic" })
        await store.refresh()
        XCTAssertEqual(store.completionSequence, 1, "同一完成状态不重复提示")
        try appendEvent("task_started", to: childLog)
        await store.refresh()
        XCTAssertEqual(store.runningCount, 1)
        XCTAssertTrue(store.freshTasks.isEmpty, "又开始跑就不算刚完成")
        store.removeFromMonitoring("synthetic")
        try appendEvent("task_complete", to: childLog)
        await store.refresh()
        XCTAssertEqual(store.completionSequence, 1, "不提示已经取消关注的任务")
        XCTAssertTrue(store.freshTasks.isEmpty)
    }

    /// 使用独立临时数据库与合成事件，不接触真实任务或账号。
    private func makeFixture(extraTasks: [String: String] = [:]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("publication-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("state_5.sqlite")
        var connection: OpaquePointer?
        guard sqlite3_open(database.path, &connection) == SQLITE_OK else { throw NSError(domain: "fixture", code: 1) }
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_exec(connection, "CREATE TABLE threads(id TEXT,title TEXT,cwd TEXT,rollout_path TEXT,created_at INTEGER,updated_at INTEGER,archived INTEGER)", nil, nil, nil), SQLITE_OK)
        var tasks = extraTasks
        tasks["synthetic"] = "task_started"
        let now = Int(Date().timeIntervalSince1970)
        for (id, type) in tasks {
            let log = directory.appendingPathComponent(id == "synthetic" ? "task.jsonl" : "\(id).jsonl")
            try event(type).write(to: log)
            let sql = "INSERT INTO threads VALUES('\(id)','合成任务','/synthetic','\(log.path)',\(now),\(now),0)"
            XCTAssertEqual(sqlite3_exec(connection, sql, nil, nil, nil), SQLITE_OK)
        }
        var preferences = MonitorPreferences()
        preferences.codexHome = directory.path
        preferences.selectedIDs = Set(tasks.keys)
        preferences.initialized = true
        preferences.autoBaselineIDs = preferences.selectedIDs
        try PreferencesFile(url: directory.appendingPathComponent("preferences.json")).save(preferences)
        return directory
    }

    private func appendEvent(_ type: String, to log: URL, at time: Date = Date()) throws {
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: event(type, at: time))
    }

    /// 按用例时间生成当前轮次的完整事件行，保留真实解析和状态转换路径。
    private func event(_ type: String, at time: Date = Date()) throws -> Data {
        let record: [String: Any] = ["type": "event_msg", "timestamp": ISO8601DateFormatter().string(from: time),
                                   "payload": ["type": type, "turn_id": "synthetic-turn"]]
        var data = try JSONSerialization.data(withJSONObject: record)
        data.append(10)
        return data
    }
}
