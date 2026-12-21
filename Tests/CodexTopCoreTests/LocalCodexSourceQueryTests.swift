import XCTest
import CSQLite
@testable import CodexTopCore

final class LocalCodexSourceQueryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let schema = "CREATE TABLE threads(id TEXT,title TEXT,cwd TEXT,rollout_path TEXT,created_at INTEGER,updated_at INTEGER,archived INTEGER)"

    /// 附属会话初始记录只含来源、设置和复制的输入，时间可在过期阈值之前。
    private func attachmentSetup(parent: String = "root", padding: Int = 0) throws -> Data {
        let header = try JSONSerialization.data(withJSONObject: [
            "type": "session_meta", "payload": ["attached_thread": true, "forked_from_id": parent] as [String: Any]
        ] as [String: Any]) + Data([10])
        let date = now.addingTimeInterval(-1_000)
        let settings = try rolloutRecord("thread_settings_applied", at: date, extra: [:])
        let input = try rolloutRecord("message", at: date, kind: "response_item",
                                      extra: ["role": "user", "padding": String(repeating: "x", count: padding)])
        return header + settings + input
    }

    private func attachedFixture() throws -> URL {
        let root = try fixture()
        try execute(root, schema + "; ALTER TABLE threads ADD COLUMN attached_thread_parent_id TEXT")
        try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0,NULL)", ["root", "同名", "/fixture", root.appendingPathComponent("rollout.jsonl").path])
        let child = root.appendingPathComponent("attached.jsonl")
        try attachmentSetup().write(to: child)
        try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,1800000000,0,'root')", ["attached", "同名", "/fixture", child.path])
        return root
    }

    /// 旧版超时的副本不占行、不计入子任务、不阻止已结束主任务按天清理。
    func testAttachedSetupDoesNotCountOrProtectAnExpiredRoot() async throws {
        let root = try attachedFixture()
        let old = now.addingTimeInterval(-10 * 86_400)
        try rolloutRecord("task_complete", at: old, extra: [:]).write(to: root.appendingPathComponent("rollout.jsonl"))
        let source = LocalCodexSource(root: root)
        let snapshot = try await source.snapshot(now: now, recoverTimingFor: ["root", "attached"])
        let graph = TaskGraph(tasks: snapshot.tasks)
        XCTAssertEqual(graph.roots.map(\.id), ["root"])
        XCTAssertEqual(graph.rootIDs["attached"], "root")
        XCTAssertNil(graph.children["root"])
        XCTAssertEqual(graph.activity(for: try XCTUnwrap(graph.roots.first)).phase, .completed)
        let child = try XCTUnwrap(snapshot.tasks.first { $0.id == "attached" })
        XCTAssertEqual(child.activity.phase, .idle)
        XCTAssertNil(child.activity.lastEventAt)
        XCTAssertNil(child.activity.startedAt)
        var preferences = MonitorPreferences()
        preferences.initialized = true
        preferences.selectedIDs = ["root", "attached"]
        MonitoringPolicy.reconcile(&preferences, tasks: snapshot.tasks, now: now)
        XCTAssertTrue(preferences.selectedIDs.isEmpty)
        XCTAssertEqual(preferences.automaticallyRemovedIDs, ["root"])
        XCTAssertTrue(preferences.excludedIDs.isEmpty)
    }

    /// 新近复制的输入和改名不能覆盖主任务计时，也不能把已经结束的主任务重新点亮。
    func testAttachedInputAndRenameKeepRealRootClockAndCompletion() async throws {
        let root = try attachedFixture()
        let file = root.appendingPathComponent("rollout.jsonl")
        let child = root.appendingPathComponent("attached.jsonl")
        let start = now.addingTimeInterval(-400)
        try rolloutRecord("task_started", at: start, extra: ["turn_id": "main"]).write(to: file)
        let source = LocalCodexSource(root: root)
        let first = try await source.snapshot(now: now)
        let graph = TaskGraph(tasks: first.tasks)
        XCTAssertEqual(graph.roots.count, 1)
        XCTAssertEqual(graph.activity(for: try XCTUnwrap(graph.roots.first)).startedAt, start)
        try append(rolloutRecord("task_complete", at: now, extra: ["turn_id": "main"]), to: file)
        try append(rolloutRecord("message", at: now, kind: "response_item", extra: ["role": "user"]), to: child)
        try append(rolloutRecord("thread_name_updated", at: now, extra: [:]), to: child)
        let updated = try await source.snapshot(now: now)
        let finished = TaskGraph(tasks: updated.tasks)
        XCTAssertNil(finished.children["root"])
        XCTAssertEqual(finished.activity(for: try XCTUnwrap(finished.roots.first)).phase, .completed)
    }

    /// 升级前就已单列且未读的完成，保留原跳转目标，查看后再归根。
    func testUnreadAttachedCompletionKeepsItsDestinationUntilSeen() async throws {
        let root = try attachedFixture(), source = LocalCodexSource(root: root)
        try append(rolloutRecord("task_complete", at: now, extra: [:]), to: root.appendingPathComponent("attached.jsonl"))
        let unread = try await source.snapshot(now: now, unseenRootIDs: ["attached"])
        let graph = TaskGraph(tasks: unread.tasks)
        let task = try XCTUnwrap(graph.roots.first { $0.id == "attached" })
        XCTAssertEqual(graph.navigationTarget(for: task).id, "attached")
        XCTAssertEqual(graph.activity(for: task).phase, .completed)
        let seen = try await source.snapshot(now: now)
        XCTAssertEqual(TaskGraph(tasks: seen.tasks).roots.map(\.id), ["root"])
    }

    /// 手选旧副本只能迁移给它的根，不能覆盖排除，也不能在父项归档时丢失原选择。
    func testAttachedSelectionMigratesOnlyToAnAvailableNonexcludedRoot() async throws {
        let root = try attachedFixture()
        let source = LocalCodexSource(root: root)
        let snapshot = try await source.snapshot(now: now)
        var original = MonitorPreferences()
        original.initialized = true
        original.autoMonitor = false
        MonitoringPolicy.applySelection(["attached"], original: [], preferences: &original)
        var manual = original
        MonitoringPolicy.reconcile(&manual, tasks: snapshot.tasks, now: now)
        XCTAssertEqual(manual.selectedIDs, ["root"])
        XCTAssertEqual(manual.retentionProtectedIDs, ["root"])
        var excluded = original
        excluded.excludedIDs = ["root"]
        MonitoringPolicy.reconcile(&excluded, tasks: snapshot.tasks, now: now)
        XCTAssertFalse(excluded.selectedIDs.contains("root"))
        XCTAssertEqual(excluded.excludedIDs, ["root"])
        try execute(root, "UPDATE threads SET archived=1 WHERE id='root'")
        let missing = try await source.snapshot(now: now)
        XCTAssertEqual(TaskGraph(tasks: missing.tasks).roots.map(\.id), ["attached"])
        MonitoringPolicy.reconcile(&original, tasks: missing.tasks, now: now)
        XCTAssertEqual(original.selectedIDs, ["attached"])
    }

    /// 本机真正开始、待答和中止后，沿用子任务的计时、跳转与状态规则。
    func testAttachedExecutionAndWaitUseTheRealTurn() async throws {
        let root = try attachedFixture(), file = root.appendingPathComponent("attached.jsonl")
        let source = LocalCodexSource(root: root)
        let initial = try await source.snapshot(now: now)
        let main = try XCTUnwrap(initial.tasks.first { $0.id == "root" })
        try append(rolloutRecord("task_started", at: now, extra: ["turn_id": "one"]), to: file)
        let active = try await source.snapshot(now: now)
        let graph = TaskGraph(tasks: active.tasks)
        XCTAssertEqual(graph.children["root"]?.map(\.id), ["attached"])
        XCTAssertEqual(graph.activity(for: main).startedAt, now)
        XCTAssertEqual(graph.activity(for: main).phase, .running)
        try append(rolloutRecord("request_user_input", at: now, extra: [:]), to: file)
        let waiting = try await source.snapshot(now: now)
        let pending = TaskGraph(tasks: waiting.tasks)
        XCTAssertEqual(pending.activity(for: main).phase, .waiting)
        XCTAssertEqual(pending.navigationTarget(for: main).id, "attached")
        try append(rolloutRecord("turn_aborted", at: now, extra: ["turn_id": "one"]), to: file)
        let stopped = try await source.snapshot(now: now)
        XCTAssertEqual(TaskGraph(tasks: stopped.tasks).children["root"]?.first?.activity.phase, .stopped)
    }

    /// 同名、单独的文件标记或冲突的父编号不能屏蔽真实输入，派生边优先。
    func testAttachedSetupRequiresMatchingDatabaseAndFileAndRespectsSpawn() async throws {
        let root = try attachedFixture(), file = root.appendingPathComponent("attached.jsonl")
        let source = LocalCodexSource(root: root)
        try execute(root, "INSERT INTO threads VALUES('separate','同名','/fixture',?,1,2,0,NULL)", [file.path])
        let initial = try await source.snapshot(now: now.addingTimeInterval(-1_000))
        XCTAssertEqual(Set(TaskGraph(tasks: initial.tasks).roots.map(\.id)), ["root", "separate"])
        XCTAssertEqual(initial.tasks.first { $0.id == "separate" }?.activity.phase, .running)
        try execute(root, "UPDATE threads SET attached_thread_parent_id='separate' WHERE id='attached'")
        let mismatch = try await source.snapshot(now: now.addingTimeInterval(-1_000))
        XCTAssertEqual(mismatch.tasks.first { $0.id == "attached" }?.activity.phase, .running)
        try execute(root, "CREATE TABLE thread_spawn_edges(parent_thread_id TEXT,child_thread_id TEXT); INSERT INTO thread_spawn_edges VALUES('root','attached')")
        let spawn = try await source.snapshot(now: now.addingTimeInterval(-1_000))
        XCTAssertEqual(TaskGraph(tasks: spawn.tasks).children["root"]?.first?.activity.phase, .running)
    }

    /// 冷启跨预算读到文件末尾后才确信只有初始化。未写完的下一条记录保留未知。
    func testAttachedColdReadAndIncompleteRecordDoNotInventActivity() async throws {
        let root = try attachedFixture(), file = root.appendingPathComponent("attached.jsonl")
        let padding = try rolloutRecord("thread_settings_applied", at: now, extra: ["padding": String(repeating: "x", count: 40_000)])
        try (attachmentSetup(padding: 40_000) + padding).write(to: file)
        let source = LocalCodexSource(root: root)
        let initial = try await source.snapshot(now: now, recoverTimingFor: ["root"])
        XCTAssertEqual(initial.tasks.first { $0.id == "attached" }?.activity.phase, .unknown)
        let complete = try await source.snapshot(now: now, recoverTimingFor: ["root"])
        XCTAssertNil(TaskGraph(tasks: complete.tasks).children["root"])
        let event = try rolloutRecord("turn_aborted", at: now, extra: [:])
        try append(Data(event.dropLast()), to: file)
        let partial = try await source.snapshot(now: now, recoverTimingFor: ["root"])
        XCTAssertEqual(partial.tasks.first { $0.id == "attached" }?.activity.phase, .unknown)
        try append(Data([10]), to: file)
        let final = try await source.snapshot(now: now, recoverTimingFor: ["root"])
        XCTAssertEqual(TaskGraph(tasks: final.tasks).children["root"]?.first?.activity.phase, .stopped)
    }

    /// 旧版自动关注的纯同步副本仍可手选；同标题的本机任务、手选及后来真实续聊分别按原规则监控。
    func testAutomaticTeamChatCopiesStaySelectableWithoutAutomaticMonitoring() async throws {
        let root = try fixture()
        try execute(root, schema)
        let imported = root.appendingPathComponent("import.jsonl")
        let native = root.appendingPathComponent("native.jsonl")
        let marker: [String: Any] = ["automatic": true, "sourceProject": "fixture-project", "sourceSession": "fixture-session"]
        let rows: [[String: Any]] = [
            ["ordinal": 0, "type": "session_meta", "payload": ["id": "import", "teamchat_copy": marker]],
            ["ordinal": 1, "type": "event_msg", "payload": ["type": "task_started", "turn_id": "imported", "root_turn_id": "imported"]],
            ["ordinal": 2, "type": "event_msg", "payload": ["type": "agent_message", "phase": "final_answer"]],
            ["type": "event_msg", "payload": ["type": "thread_settings_applied"]]
        ]
        var history = Data()
        for row in rows {
            history += try JSONSerialization.data(withJSONObject: row)
            history.append(10)
        }
        try history.write(to: imported)
        let start = try rolloutRecord("task_started", at: now, extra: ["turn_id": "native-turn"])
        try start.write(to: native)
        for (id, log) in [("import", imported), ("native", native)] {
            try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0)", [id, "同名样例", "/synthetic", log.path])
        }
        let source = LocalCodexSource(root: root)
        let snapshot = try await source.snapshot(now: now)
        XCTAssertEqual(snapshot.tasks.count, 2)
        XCTAssertTrue(try XCTUnwrap(snapshot.tasks.first { $0.id == "import" }).activity.isTeamChatImport)
        var prefs = MonitorPreferences()
        prefs.selectedIDs = ["import"]
        MonitoringPolicy.reconcile(&prefs, tasks: snapshot.tasks, now: now)
        XCTAssertEqual(prefs.selectedIDs, ["native"])
        XCTAssertTrue(prefs.excludedIDs.isEmpty)

        var manual = prefs
        MonitoringPolicy.applySelection(["import", "native"], original: prefs.selectedIDs, preferences: &manual)
        MonitoringPolicy.reconcile(&manual, tasks: snapshot.tasks, now: now)
        XCTAssertTrue(manual.selectedIDs.contains("import"))
        MonitoringPolicy.applySelection(["native"], original: manual.selectedIDs, preferences: &manual)
        try append(start, to: imported)
        let resumed = try await source.snapshot(now: now)
        let activity = try XCTUnwrap(resumed.tasks.first { $0.id == "import" }).activity
        XCTAssertEqual(activity.phase, .running)
        XCTAssertFalse(activity.isTeamChatImport)
        MonitoringPolicy.reconcile(&prefs, tasks: resumed.tasks, now: now)
        XCTAssertTrue(prefs.selectedIDs.contains("import"))
        MonitoringPolicy.reconcile(&manual, tasks: resumed.tasks, now: now)
        XCTAssertFalse(manual.selectedIDs.contains("import"))
    }

    /// 正常保留全部尾部时，不变文件读零字节；跨快照半行仍保留待答编号、开始时间和增量游标。
    func testWarmTailsKeepPendingHalfLineAndReadOnlyAppendedBytes() async throws {
        let root = try fixture()
        try execute(root, schema)
        let waitingLog = root.appendingPathComponent("waiting.jsonl")
        let otherLog = root.appendingPathComponent("other.jsonl")
        let started = now.addingTimeInterval(-20)
        let begin = try rolloutRecord("task_started", at: started, extra: ["turn_id": "waiting-turn"])
        let question = try rolloutRecord("function_call", at: now.addingTimeInterval(-10), kind: "response_item",
                                         extra: ["name": "request_user_input", "call_id": "synthetic-call"])
        let other = try rolloutRecord("task_started", at: now.addingTimeInterval(-30), extra: ["turn_id": "other-turn"])
        try (begin + question).write(to: waitingLog)
        try other.write(to: otherLog)
        try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0)", ["waiting", "合成待答", "/synthetic", waitingLog.path])
        try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,1,0)", ["other", "合成运行", "/synthetic", otherLog.path])
        let source = LocalCodexSource(root: root)
        let initial = try await source.snapshot(now: now)
        let waiting = try XCTUnwrap(initial.tasks.first { $0.id == "waiting" })
        let unchangedOther = try XCTUnwrap(initial.tasks.first { $0.id == "other" })
        XCTAssertEqual(initial.bytesRead, begin.count + question.count + other.count)
        XCTAssertEqual(waiting.activity.phase, .waiting)
        XCTAssertEqual(waiting.activity.startedAt, started)
        XCTAssertEqual(waiting.activity.turnID, "waiting-turn")
        let unchanged = try await source.snapshot(now: now)
        XCTAssertEqual(unchanged.tasks, initial.tasks)
        XCTAssertEqual(unchanged.bytesRead, 0)

        let reply = try rolloutRecord("function_call_output", at: now.addingTimeInterval(-5), kind: "response_item",
                                      extra: ["call_id": "synthetic-call", "output": "合成🙂"])
        let split = reply.count / 2
        try append(Data(reply.prefix(split)), to: waitingLog)
        let partial = try await source.snapshot(now: now)
        XCTAssertEqual(partial.bytesRead, split)
        XCTAssertEqual(partial.tasks, initial.tasks, "没有换行的事件不得提前归约")
        let repeatedPartial = try await source.snapshot(now: now)
        XCTAssertEqual(repeatedPartial.bytesRead, 0)
        XCTAssertEqual(repeatedPartial.tasks, initial.tasks)
        try append(Data(reply.dropFirst(split)), to: waitingLog)
        let completedLine = try await source.snapshot(now: now)
        let resumed = try XCTUnwrap(completedLine.tasks.first { $0.id == "waiting" })
        XCTAssertEqual(completedLine.bytesRead, reply.count - split)
        XCTAssertEqual(resumed.activity.phase, .running)
        XCTAssertEqual(resumed.activity.detail, "已收到回答，正在继续")
        XCTAssertEqual(resumed.activity.startedAt, started)
        XCTAssertEqual(resumed.activity.turnID, "waiting-turn")
        XCTAssertEqual(resumed.activity.lastEventAt, now.addingTimeInterval(-5))
        XCTAssertEqual(completedLine.tasks.first { $0.id == "other" }, unchangedOther)
        XCTAssertNil(completedLine.warning)
        let stable = try await source.snapshot(now: now)
        XCTAssertEqual(stable.tasks, completedLine.tasks)
        XCTAssertEqual(stable.bytesRead, 0)
    }

    /// 大部分任务归档时保留项继续增量读；归档项重开必须冷读，整批空集后也不能保留旧游标。
    func testArchiveReopenReadsRemovedTailsWithoutReReadingRetainedFiles() async throws {
        let root = try fixture()
        try execute(root, schema)
        let original = try rolloutRecord("task_complete", at: now.addingTimeInterval(-20), extra: ["turn_id": "original-turn"])
        let logs = (0..<65).map { root.appendingPathComponent("archive-\($0).jsonl") }
        for (index, log) in logs.enumerated() {
            try original.write(to: log)
            try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0)", ["tail-\(index)", "合成归档", "/synthetic", log.path])
        }
        let source = LocalCodexSource(root: root)
        let initial = try await source.snapshot(now: now)
        XCTAssertEqual(initial.tasks.count, logs.count)
        XCTAssertEqual(initial.bytesRead, original.count * logs.count)
        try execute(root, "UPDATE threads SET archived=1 WHERE id<>'tail-0'")
        let archived = try await source.snapshot(now: now)
        XCTAssertEqual(archived.tasks.map(\.id), ["tail-0"])
        XCTAssertEqual(archived.bytesRead, 0, "删除其他缓存项不得重读保留项")
        let newTurn = try rolloutRecord("task_started", at: now.addingTimeInterval(-5), extra: ["turn_id": "new-turn"])
        for log in logs { try append(newTurn, to: log) }
        let retained = try await source.snapshot(now: now)
        XCTAssertEqual(retained.bytesRead, newTurn.count)
        XCTAssertEqual(retained.tasks.first?.activity.phase, .running)
        XCTAssertEqual(retained.tasks.first?.activity.turnID, "new-turn")
        try execute(root, "UPDATE threads SET archived=0")
        let reopened = try await source.snapshot(now: now)
        XCTAssertEqual(reopened.tasks.count, logs.count)
        XCTAssertEqual(reopened.bytesRead, (original.count + newTurn.count) * (logs.count - 1))
        XCTAssertEqual(reopened.tasks.first { $0.id == "tail-0" }, retained.tasks.first)
        XCTAssertTrue(reopened.tasks.allSatisfy { $0.activity.phase == .running && $0.activity.turnID == "new-turn" })
        XCTAssertNil(reopened.warning)
        let unchanged = try await source.snapshot(now: now)
        XCTAssertEqual(unchanged.bytesRead, 0)
        XCTAssertEqual(unchanged.tasks, reopened.tasks)

        try execute(root, "UPDATE threads SET archived=1")
        let empty = try await source.snapshot(now: now)
        XCTAssertTrue(empty.tasks.isEmpty)
        XCTAssertEqual(empty.bytesRead, 0)
        try execute(root, "UPDATE threads SET archived=0 WHERE id='tail-0'")
        let afterEmpty = try await source.snapshot(now: now)
        XCTAssertEqual(afterEmpty.tasks, retained.tasks)
        XCTAssertEqual(afterEmpty.bytesRead, original.count + newTurn.count)
    }

    /// 本轮读失败逐项清空尾部后仍继续逐轮检查；恢复文件从新状态冷读，不复活开始时间或轮次。
    func testAllFailedTailsRecoverFromFreshFilesWithoutOldReducerState() async throws {
        let root = try fixture()
        try execute(root, schema)
        let logs = [root.appendingPathComponent("failed-a.jsonl"), root.appendingPathComponent("failed-b.jsonl")]
        let running = try rolloutRecord("task_started", at: now.addingTimeInterval(-20), extra: ["turn_id": "old-turn"])
        for (index, log) in logs.enumerated() {
            try running.write(to: log)
            try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0)", ["failed-\(index)", "合成缺失", "/synthetic", log.path])
        }
        let source = LocalCodexSource(root: root)
        let initial = try await source.snapshot(now: now)
        XCTAssertEqual(initial.bytesRead, running.count * logs.count)
        XCTAssertTrue(initial.tasks.allSatisfy { $0.activity.phase == .running && $0.activity.startedAt != nil })
        for log in logs { try FileManager.default.removeItem(at: log) }
        let failed = try await source.snapshot(now: now)
        XCTAssertEqual(failed.tasks.count, logs.count)
        XCTAssertTrue(failed.tasks.allSatisfy { $0.activity.phase == .unknown && $0.activity.startedAt == nil })
        XCTAssertEqual(failed.bytesRead, 0)
        XCTAssertNotNil(failed.warning)
        let stillMissing = try await source.snapshot(now: now)
        XCTAssertEqual(stillMissing.tasks, failed.tasks)
        XCTAssertEqual(stillMissing.bytesRead, 0)
        let finished = try rolloutRecord("task_complete", at: now.addingTimeInterval(-5), extra: ["turn_id": "fresh-turn"])
        for log in logs { try finished.write(to: log) }
        let restored = try await source.snapshot(now: now)
        XCTAssertEqual(restored.bytesRead, finished.count * logs.count)
        XCTAssertTrue(restored.tasks.allSatisfy { $0.activity.phase == .completed && $0.activity.startedAt == nil && $0.activity.turnID == nil })
        XCTAssertNil(restored.warning)
        let unchanged = try await source.snapshot(now: now)
        XCTAssertEqual(unchanged.tasks, restored.tasks)
        XCTAssertEqual(unchanged.bytesRead, 0)
    }

    /// 部分日志失败后仍保留可读日志的游标；恢复项冷读而保留项只读新增字节。
    func testPartialFailedTailsRecoverWithoutResettingRetainedTail() async throws {
        let root = try fixture()
        try execute(root, schema)
        let logs = (0..<65).map { root.appendingPathComponent("partial-failure-\($0).jsonl") }
        let original = try rolloutRecord("task_complete", at: now.addingTimeInterval(-20), extra: ["turn_id": "original-turn"])
        for (index, log) in logs.enumerated() {
            try original.write(to: log)
            try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0)", ["partial-\(index)", "合成部分失败", "/synthetic", log.path])
        }
        let source = LocalCodexSource(root: root)
        let initial = try await source.snapshot(now: now)
        XCTAssertEqual(initial.bytesRead, original.count * logs.count)
        for log in logs.dropFirst() { try FileManager.default.removeItem(at: log) }
        let failed = try await source.snapshot(now: now)
        XCTAssertEqual(failed.tasks.count, logs.count)
        XCTAssertEqual(failed.tasks.filter { $0.activity.phase == .unknown }.count, logs.count - 1)
        XCTAssertEqual(failed.tasks.first { $0.id == "partial-0" }, initial.tasks.first { $0.id == "partial-0" })
        XCTAssertEqual(failed.bytesRead, 0)
        XCTAssertNotNil(failed.warning)

        let newTurn = try rolloutRecord("task_started", at: now.addingTimeInterval(-5), extra: ["turn_id": "retained-turn"])
        try append(newTurn, to: logs[0])
        let retained = try await source.snapshot(now: now)
        XCTAssertEqual(retained.bytesRead, newTurn.count)
        XCTAssertEqual(retained.tasks.first { $0.id == "partial-0" }?.activity.turnID, "retained-turn")
        let fresh = try rolloutRecord("task_complete", at: now.addingTimeInterval(-5), extra: ["turn_id": "fresh-turn"])
        for log in logs.dropFirst() { try fresh.write(to: log) }
        let restored = try await source.snapshot(now: now)
        XCTAssertEqual(restored.bytesRead, fresh.count * (logs.count - 1))
        XCTAssertEqual(restored.tasks.first { $0.id == "partial-0" }, retained.tasks.first { $0.id == "partial-0" })
        XCTAssertTrue(restored.tasks.filter { $0.id != "partial-0" }.allSatisfy {
            $0.activity.phase == .completed && $0.activity.startedAt == nil
        })
        XCTAssertNil(restored.warning)
    }

    /// 超过缓存容量的历史仍使用当前字段；长标题、父关系切换与归档后恢复不复活旧标签。
    func testLargeHistoryLabelsStayCurrentAcrossReplacementAndArchive() async throws {
        let root = try fixture()
        try execute(root, schema + "; ALTER TABLE threads ADD COLUMN source TEXT")
        let path = root.appendingPathComponent("rollout.jsonl").path
        try execute(root, """
        WITH RECURSIVE numbers(n) AS (VALUES(0) UNION ALL SELECT n+1 FROM numbers WHERE n<2199)
        INSERT INTO threads SELECT printf('cache-%04d',n),'合成标题 ' || n,'/synthetic/project',?,1,n,0,?
        FROM numbers
        """, [path, "{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"old-parent\"}}}"])
        let source = LocalCodexSource(root: root)
        let initial = try await source.snapshot(now: now)
        XCTAssertEqual(initial.tasks.count, 2_200)
        XCTAssertTrue(initial.tasks.allSatisfy { $0.parentID == "old-parent" && $0.activity.phase == .completed })
        let repeated = try await source.snapshot(now: now)
        XCTAssertEqual(repeated.tasks, initial.tasks)
        XCTAssertEqual(repeated.bytesRead, 0)

        let longTitle = String(repeating: "改🙂", count: 900)
        try execute(root, "UPDATE threads SET title=?,source=NULL", [longTitle])
        let replaced = try await source.snapshot(now: now)
        XCTAssertEqual(replaced.tasks.count, 2_200)
        XCTAssertTrue(replaced.tasks.allSatisfy { $0.title == String(longTitle.prefix(300)) && $0.parentID == nil })
        XCTAssertEqual(replaced.bytesRead, 0)
        try execute(root, "UPDATE threads SET archived=1 WHERE id<'cache-2100'")
        try execute(root, "UPDATE threads SET title='短标题',source=?", ["{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"new-parent\"}}}"])
        let archived = try await source.snapshot(now: now)
        XCTAssertEqual(archived.tasks.count, 100)
        XCTAssertTrue(archived.tasks.allSatisfy { $0.title == "短标题" && $0.parentID == "new-parent" })
        try execute(root, "UPDATE threads SET archived=0")
        let restored = try await source.snapshot(now: now)
        XCTAssertEqual(restored.tasks.count, 2_200)
        XCTAssertTrue(restored.tasks.allSatisfy { $0.title == "短标题" && $0.parentID == "new-parent" && $0.activity.phase == .completed })
        XCTAssertNil(restored.warning)
    }

    /// SQLite 各存储类型仍先转 C 字符串；日期不改用 SQLite 数值转换，内嵌 NUL 继续在原边界截断。
    func testMainRowsPreserveStorageClassesDatesAndEmbeddedNUL() async throws {
        let root = try fixture()
        try execute(root, "CREATE TABLE threads(id,title,cwd,rollout_path,created_at,updated_at,archived,source)")
        let path = root.appendingPathComponent("rollout.jsonl").path
        let values: [(expression: String, expected: Double)] = [
            ("NULL", 0), ("''", 0), ("'invalid'", 0), ("17", 17), ("17.25", 17.25),
            ("'2e3'", 2_000), ("'-23.75'", -23.75), ("'0x1p4'", 16),
            ("X'34322E35003939'", 42.5), ("X'FF'", 0), ("'7' || char(0) || '99'", 7)
        ]
        for (index, value) in values.enumerated() {
            try execute(root, "INSERT INTO threads VALUES(?,123,456,?,\(value.expression),\(value.expression),0,NULL)",
                        ["storage-\(index)", path])
        }
        try execute(root, """
        INSERT INTO threads VALUES('nul-id' || char(0) || 'ignored',X'41FF420043',
        '/synthetic/project' || char(0) || 'ignored',? || char(0) || '/not-a-file',1,2,0,
        '{"subagent":{"thread_spawn":{"parent_thread_id":"parent"}}}' || char(0) || 'ignored')
        """, [path])
        let storedTypes = try readValues(root, "SELECT typeof(created_at) FROM threads WHERE id IN ('storage-0','storage-3','storage-4','storage-5','storage-8') ORDER BY id")
        XCTAssertEqual(storedTypes.map { $0[0] }, ["null", "integer", "real", "text", "blob"])

        let snapshot = try await LocalCodexSource(root: root).snapshot(now: now)
        let tasks = Dictionary(uniqueKeysWithValues: snapshot.tasks.map { ($0.id, $0) })
        XCTAssertEqual(tasks.count, values.count + 1)
        for (index, value) in values.enumerated() {
            let task = try XCTUnwrap(tasks["storage-\(index)"])
            XCTAssertEqual(task.createdAt.timeIntervalSince1970, value.expected, accuracy: 0.000_001)
            XCTAssertEqual(task.updatedAt.timeIntervalSince1970, value.expected, accuracy: 0.000_001)
            XCTAssertEqual(task.title, "123")
            XCTAssertEqual(task.project, "456")
        }
        let embeddedNUL = try XCTUnwrap(tasks["nul-id"])
        XCTAssertEqual(embeddedNUL.title, "A\u{FFFD}B")
        XCTAssertEqual(embeddedNUL.project, "project")
        XCTAssertEqual(embeddedNUL.parentID, "parent")
        XCTAssertEqual(embeddedNUL.rolloutURL, URL(fileURLWithPath: path, isDirectory: false).resolvingSymlinksInPath())
        XCTAssertTrue(tasks.values.allSatisfy { $0.activity.phase == .completed })
        XCTAssertNil(snapshot.warning)
    }

    /// 任务顺序由当轮 SQL 决定；建立排序索引后也不添加自定义并列排序，NULL 编号与路径继续过滤。
    func testMainRowsKeepSQLiteOrderingAcrossIndexChanges() async throws {
        let root = try fixture()
        try execute(root, schema)
        let path = root.appendingPathComponent("rollout.jsonl").path
        for (id, updated) in [("low", "1"), ("tie-z", "10"), ("high", "30"), ("tie-a", "10"), ("tie-m", "10"), ("null-time", "NULL")] {
            try execute(root, "INSERT INTO threads VALUES(?,?,?, ?,1,\(updated),0)", [id, id, "/synthetic/project", path])
        }
        try execute(root, "INSERT INTO threads VALUES(NULL,'missing id','/synthetic/project',?,1,100,0)", [path])
        try execute(root, "INSERT INTO threads VALUES('missing-path','missing path','/synthetic/project',NULL,1,100,0)")
        try execute(root, "INSERT INTO threads VALUES('archived','archived','/synthetic/project',?,1,1000,1)", [path])
        let source = LocalCodexSource(root: root)
        for indexed in [false, true] {
            if indexed { try execute(root, "CREATE INDEX threads_updated_idx ON threads(updated_at)") }
            let expected = try readValues(root, "SELECT id,title,cwd,rollout_path,created_at,updated_at,'' AS source FROM threads WHERE archived=0 ORDER BY updated_at DESC")
                .compactMap { row in row[3] == nil ? nil : row[0] }
            let snapshot = try await source.snapshot(now: now)
            XCTAssertEqual(snapshot.tasks.map(\.id), expected)
            XCTAssertEqual(snapshot.tasks.first?.id, "high")
            XCTAssertEqual(snapshot.tasks.last?.id, "null-time")
            XCTAssertEqual(Set(snapshot.tasks.dropFirst().dropLast().map(\.id)), ["tie-z", "tie-a", "tie-m", "low"])
            if indexed { XCTAssertEqual(snapshot.bytesRead, 0) }
        }
    }

    /// 分别触发主 SELECT 的 prepare 与 step 失败；修复合成 schema 后同一源必须重新读取并恢复。
    func testMainQueryPrepareAndStepFailuresRecoverOnSameSource() async throws {
        let root = try fixture()
        try execute(root, "CREATE TABLE threads(id TEXT,title TEXT,cwd TEXT,rollout_path TEXT,created_at INTEGER,updated_at TEXT COLLATE synthetic_order,archived INTEGER)", customCollation: true)
        let path = root.appendingPathComponent("rollout.jsonl").path
        try execute(root, "INSERT INTO threads VALUES('root','测试','/synthetic/project',?,1,2,0)", [path], customCollation: true)
        XCTAssertEqual(try readValues(root, "PRAGMA table_info(threads)").compactMap { $0[1] },
                       ["id", "title", "cwd", "rollout_path", "created_at", "updated_at", "archived"])
        let source = LocalCodexSource(root: root)
        do {
            _ = try await source.snapshot(now: now)
            XCTFail("主查询缺少排序规则时必须报告 prepare 失败")
        } catch {
            guard case CodexSourceError.incompatibleDatabase = error else { return XCTFail("错误分类改变：\(error)") }
        }
        try execute(root, "DROP TABLE threads; \(schema)")
        try execute(root, "INSERT INTO threads VALUES('root','已恢复','/synthetic/project',?,1,2,0)", [path])
        let recovered = try await source.snapshot(now: now)
        XCTAssertEqual(recovered.tasks.first?.title, "已恢复")

        try execute(root, """
        ALTER TABLE threads RENAME TO backing_threads;
        CREATE VIEW threads AS SELECT id,title,cwd,rollout_path,created_at,
        abs(-9223372036854775808) AS updated_at,archived FROM backing_threads;
        """)
        XCTAssertEqual(try readValues(root, "PRAGMA table_info(threads)").compactMap { $0[1] },
                       ["id", "title", "cwd", "rollout_path", "created_at", "updated_at", "archived"])
        do {
            _ = try await source.snapshot(now: now)
            XCTFail("主查询整数溢出时必须报告 step 失败")
        } catch {
            guard case CodexSourceError.databaseUnavailable = error else { return XCTFail("错误分类改变：\(error)") }
        }
        try execute(root, "DROP VIEW threads; ALTER TABLE backing_threads RENAME TO threads")
        let restored = try await source.snapshot(now: now)
        XCTAssertEqual(restored.tasks, recovered.tasks)
        XCTAssertEqual(restored.bytesRead, 0)
    }

    /// 边表结构错误只影响可选父子边；来源回退和边表修复继续逐轮生效。
    func testMalformedEdgeTableFallsBackAndRecoversOnSameSource() async throws {
        let root = try fixture()
        try execute(root, schema + "; ALTER TABLE threads ADD COLUMN source TEXT; CREATE TABLE thread_spawn_edges(unrelated TEXT)")
        let path = root.appendingPathComponent("rollout.jsonl").path
        try execute(root, "INSERT INTO threads VALUES('child','测试','/synthetic/project',?,1,2,0,?)",
                    [path, "{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"source-parent\"}}}"])
        let source = LocalCodexSource(root: root)
        let fallback = try await source.snapshot(now: now)
        XCTAssertEqual(fallback.tasks.first?.parentID, "source-parent")
        XCTAssertNil(fallback.warning)
        try execute(root, """
        DROP TABLE thread_spawn_edges;
        CREATE TABLE thread_spawn_edges(parent_thread_id TEXT,child_thread_id TEXT);
        INSERT INTO thread_spawn_edges VALUES('edge-parent','child'),(NULL,'child'),('ignored',NULL);
        """)
        let repaired = try await source.snapshot(now: now)
        XCTAssertEqual(repaired.tasks.first?.parentID, "edge-parent")
        XCTAssertEqual(repaired.bytesRead, 0)
        try execute(root, "ALTER TABLE thread_spawn_edges RENAME COLUMN parent_thread_id TO unrelated")
        let brokenAgain = try await source.snapshot(now: now)
        XCTAssertEqual(brokenAgain.tasks.first?.parentID, "source-parent")
        XCTAssertNil(brokenAgain.warning)
        XCTAssertEqual(brokenAgain.bytesRead, 0)
    }

    /// 通过实际快照核对清洗规则，逐字节保留换行、空白及300字素截断的旧输出。
    func testTitleCleanupPreservesUnicodeWhitespaceAndTruncation() async throws {
        let root = try fixture()
        try execute(root, schema)
        let separators = ["\n", "\r", "\r\n", "\u{000B}", "\u{000C}", "\u{0085}", "\u{2028}", "\u{2029}"]
        let whitespace = [" ", "\t", "\u{00A0}", "\u{2009}", "\u{3000}", "\u{FEFF}"]
        let graphemes = ["e\u{301}", "é", "👨‍👩‍👧‍👦", "🇨🇳", "👍🏽", "中"]
        var titles = ["", "普通标题", "  中间  空格  ", "甲\r\n乙", String(repeating: "👨‍👩‍👧‍👦", count: 301)]
        for separator in separators {
            titles += [separator, "甲" + separator + "乙", separator + "甲" + separator,
                       " " + separator + " 甲 " + separator + " ", String(repeating: "中", count: 299) + separator + "乙"]
        }
        for space in whitespace { titles += [space, space + "正文" + space, "甲" + space + "乙"] }
        for grapheme in graphemes {
            for count in [1, 299, 300, 301, 600] {
                titles += [String(repeating: grapheme, count: count), " " + String(repeating: grapheme, count: count) + "\t",
                           String(repeating: grapheme, count: count) + "\r\n末尾"]
            }
        }
        for (index, title) in titles.enumerated() {
            try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0)",
                        ["title-\(index)", title, "/synthetic/project", root.appendingPathComponent("rollout.jsonl").path])
        }

        let snapshot = try await LocalCodexSource(root: root).snapshot(now: now)
        let actual = Dictionary(uniqueKeysWithValues: snapshot.tasks.map { ($0.id, $0.title) })
        XCTAssertEqual(actual.count, titles.count)
        for (index, title) in titles.enumerated() {
            let cleaned = title.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            let expected = cleaned.isEmpty ? "未命名任务" : String(cleaned.prefix(300))
            XCTAssertEqual(actual["title-\(index)"].map { Array($0.utf8) }, Array(expected.utf8), "合成标题 \(index)")
        }
        XCTAssertEqual(actual["title-0"], "未命名任务")
        XCTAssertEqual(actual["title-3"], "甲  乙")
        XCTAssertEqual(actual["title-4"], String(repeating: "👨‍👩‍👧‍👦", count: 300))
    }

    /// 提前排除普通来源不得改变旧解析器对空白、BOM、嵌套类型或异常 JSON 的判定。
    func testSourceObjectDetectionPreservesOriginalJSONSemantics() async throws {
        let root = try fixture()
        try execute(root, schema + "; ALTER TABLE threads ADD COLUMN source TEXT")
        let object = "{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"parent\"}}}"
        let values: [String?] = [nil, "", "cli", "vscode", "null", "false", "123", "\"source\"", "[]", "[1]", "{}", "{", "\"{\"", "[" + object + "]", object, " \t\r\n" + object, "\u{FEFF}" + object,
            "{\"subagent\":[]}", "{\"subagent\":{\"thread_spawn\":null}}", "{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":3}}}",
            "{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"\"}}}"]
        let path = root.appendingPathComponent("rollout.jsonl").path
        for (index, value) in values.enumerated() {
            try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0,?)", ["source-\(index)", "测试", "/synthetic/project", path, value])
        }
        let snapshot = try await LocalCodexSource(root: root).snapshot(now: now)
        let tasks = Dictionary(uniqueKeysWithValues: snapshot.tasks.map { ($0.id, $0) })
        XCTAssertEqual(tasks.count, values.count)
        for (index, value) in values.enumerated() {
            let original = value?.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let subagent = original?["subagent"] as? [String: Any]
            let spawn = subagent?["thread_spawn"] as? [String: Any]
            XCTAssertEqual(tasks["source-\(index)"]?.parentID, spawn?["parent_thread_id"] as? String, "source case \(index)")
        }
        XCTAssertEqual(tasks["source-14"]?.parentID, "parent")
        XCTAssertEqual(tasks["source-20"]?.parentID, "")
    }

    /// 重复路径、缺字段和特殊字符保持原 URL 显示规则，且字段更新后不会沿用上轮名称。
    func testRepeatedProjectNamesPreservePathSemanticsAcrossSnapshots() async throws {
        let root = try fixture()
        try execute(root, schema)
        let paths: [String?] = [nil, "", "/", ".", "..", "relative/project", "/synthetic/项目/", "/synthetic/a/../b", "/synthetic/a%20b", "/synthetic/空 格#问?", "/synthetic/项目/", "/synthetic//重复///", "~/project", "/synthetic/e\u{301}"]
        let rollout = root.appendingPathComponent("rollout.jsonl").path
        for (index, path) in paths.enumerated() {
            try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0)", ["project-\(index)", "测试", path, rollout])
        }
        let source = LocalCodexSource(root: root)
        let first = try await source.snapshot(now: now)
        let tasks = Dictionary(uniqueKeysWithValues: first.tasks.map { ($0.id, $0) })
        for (index, path) in paths.enumerated() {
            XCTAssertEqual(tasks["project-\(index)"]?.project, URL(fileURLWithPath: path ?? "", isDirectory: true).lastPathComponent)
        }
        try execute(root, "UPDATE threads SET cwd=? WHERE id='project-10'", ["/synthetic/已移动"])
        let second = try await source.snapshot(now: now)
        XCTAssertEqual(second.tasks.first { $0.id == "project-10" }?.project, "已移动")
        XCTAssertEqual(second.tasks.first { $0.id == "project-6" }?.project, "项目")
        XCTAssertEqual(second.bytesRead, 0)
    }

    /// 多行读取保持列别名和原索引，前面列的 NULL 不得错位或污染后续行。
    func testAliasesNullColumnsAndMultipleRowsKeepTheirOwnValues() async throws {
        let root = try fixture()
        try execute(root, schema + "; ALTER TABLE threads ADD COLUMN name TEXT; ALTER TABLE threads ADD COLUMN source TEXT")
        let path = root.appendingPathComponent("rollout.jsonl").path
        let insert = "INSERT INTO threads VALUES(?,?,?,?,1,2,0,?,?)"
        try execute(root, insert, ["root", "原始标题", "/synthetic/根项目", path, nil, nil])
        try execute(root, insert, ["child", "被别名覆盖", nil, path, "重命名标题", "{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"root\"}}}"])
        try execute(root, insert, ["empty-name", "空名称回退", "/synthetic/空名称", path, "", nil])
        try execute(root, insert, ["null-title", nil, "/synthetic/标题为空", path, nil, nil])
        try execute(root, insert, [nil, "缺少编号", "/synthetic/不可见", path, nil, nil])
        try execute(root, insert, ["null-path", "缺少路径", "/synthetic/不可见", nil, nil, nil])
        let database = root.appendingPathComponent("state_5.sqlite")
        let original = try Data(contentsOf: database)

        let snapshot = try await LocalCodexSource(root: root).snapshot(now: now)

        let tasks = Dictionary(uniqueKeysWithValues: snapshot.tasks.map { ($0.id, $0) })
        XCTAssertEqual(Set(tasks.keys), ["root", "child", "empty-name", "null-title"])
        XCTAssertEqual(tasks["root"]?.title, "原始标题")
        XCTAssertEqual(tasks["root"]?.project, "根项目")
        XCTAssertNil(tasks["root"]?.parentID)
        XCTAssertEqual(tasks["child"]?.title, "重命名标题")
        XCTAssertEqual(tasks["child"]?.parentID, "root")
        XCTAssertEqual(tasks["empty-name"]?.title, "空名称回退")
        XCTAssertEqual(tasks["empty-name"]?.project, "空名称")
        XCTAssertEqual(tasks["null-title"]?.title, "未命名任务")
        XCTAssertEqual(tasks["null-title"]?.project, "标题为空")
        XCTAssertTrue(tasks.values.allSatisfy { $0.activity.phase == .completed })
        XCTAssertNil(snapshot.warning)
        XCTAssertEqual(try Data(contentsOf: database), original)
    }

    /// 同一源依次读取空表、增补可选列及移除可选列，不得复用上一条查询或上一轮的列布局。
    func testEmptyResultsAndSchemaChangesAreReadAgainOnSameSource() async throws {
        let root = try fixture()
        try execute(root, schema)
        let source = LocalCodexSource(root: root)
        let empty = try await source.snapshot(now: now)
        XCTAssertTrue(empty.tasks.isEmpty)
        let path = root.appendingPathComponent("rollout.jsonl").path
        try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0)", ["root", "原始标题", "/synthetic/项目", path])
        let original = try await source.snapshot(now: now)
        XCTAssertEqual(original.tasks.first?.title, "原始标题")
        XCTAssertNil(original.tasks.first?.parentID)

        try execute(root, "ALTER TABLE threads ADD COLUMN name TEXT; ALTER TABLE threads ADD COLUMN source TEXT")
        try execute(root, "UPDATE threads SET name=?,source=?", ["新增名称", "{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"new-parent\"}}}"])
        let extended = try await source.snapshot(now: now)
        XCTAssertEqual(extended.tasks.first?.title, "新增名称")
        XCTAssertEqual(extended.tasks.first?.parentID, "new-parent")

        try execute(root, """
        BEGIN;
        ALTER TABLE threads RENAME TO old_threads;
        \(schema);
        INSERT INTO threads SELECT id,title,cwd,rollout_path,created_at,updated_at,archived FROM old_threads;
        DROP TABLE old_threads;
        COMMIT;
        """)
        let restored = try await source.snapshot(now: now)
        XCTAssertEqual(restored.tasks.first?.title, "原始标题")
        XCTAssertNil(restored.tasks.first?.parentID)
        XCTAssertEqual(restored.tasks.first?.activity.phase, .completed)
        XCTAssertEqual(restored.bytesRead, 0, "字段变化不得迫使未变化的历史重新读取")
    }

    /// 标题和来源各自变化立即生效，即使 updated_at 没变；父子边的新增和删除每轮优先处理。
    func testLabelChangesAndParentEdgesDoNotRequireTimestampChanges() async throws {
        let root = try fixture()
        try execute(root, schema + "; ALTER TABLE threads ADD COLUMN source TEXT; CREATE TABLE thread_spawn_edges(parent_thread_id TEXT,child_thread_id TEXT)")
        let path = root.appendingPathComponent("rollout.jsonl").path
        let originalSource = "{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"original-parent\"}}}"
        try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0,?)", ["child", "  初始\n标题  ", "/synthetic/原项目/", path, originalSource])
        let source = LocalCodexSource(root: root)
        let first = try await source.snapshot(now: now)
        XCTAssertEqual(first.tasks.first?.title, "初始 标题")
        XCTAssertEqual(first.tasks.first?.parentID, "original-parent")
        let unchanged = try await source.snapshot(now: now)
        XCTAssertEqual(unchanged.tasks, first.tasks)
        XCTAssertEqual(unchanged.bytesRead, 0)

        try execute(root, "UPDATE threads SET title=?,cwd=?", ["  新\r\n标题  ", "/synthetic/新项目"])
        let renamed = try await source.snapshot(now: now)
        XCTAssertEqual(renamed.tasks.first?.title, "新  标题", "沿用原来的逐换行字符替换规则")
        XCTAssertEqual(renamed.tasks.first?.project, "新项目")
        XCTAssertEqual(renamed.tasks.first?.parentID, "original-parent")
        XCTAssertEqual(renamed.tasks.first?.updatedAt, first.tasks.first?.updatedAt)

        try execute(root, "UPDATE threads SET source=?", ["{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"new-parent\"}}}"])
        let reparented = try await source.snapshot(now: now)
        XCTAssertEqual(reparented.tasks.first?.parentID, "new-parent")
        try execute(root, "INSERT INTO thread_spawn_edges VALUES('edge-parent','child')")
        let edge = try await source.snapshot(now: now)
        XCTAssertEqual(edge.tasks.first?.parentID, "edge-parent")
        try execute(root, "DELETE FROM thread_spawn_edges")
        let fallback = try await source.snapshot(now: now)
        XCTAssertEqual(fallback.tasks.first?.parentID, "new-parent")
        try execute(root, "UPDATE threads SET title=NULL,source=NULL")
        let cleared = try await source.snapshot(now: now)
        XCTAssertEqual(cleared.tasks.first?.title, "未命名任务")
        XCTAssertNil(cleared.tasks.first?.parentID)
        XCTAssertEqual(cleared.bytesRead, 0)
    }

    /// 任务归档后重新出现及数据库版本替换，不能用旧标题或旧来源覆盖当前字段。
    func testArchivedAndReplacedDatabaseUseCurrentLabels() async throws {
        let root = try fixture()
        try execute(root, schema)
        let path = root.appendingPathComponent("rollout.jsonl").path
        try execute(root, "INSERT INTO threads VALUES(?,?,?,?,1,2,0)", ["root", "旧标题", "/synthetic/旧项目", path])
        let source = LocalCodexSource(root: root)
        _ = try await source.snapshot(now: now)
        try execute(root, "UPDATE threads SET archived=1")
        let archived = try await source.snapshot(now: now)
        XCTAssertTrue(archived.tasks.isEmpty)
        try execute(root, "UPDATE threads SET archived=0,title=?", [String(repeating: "新", count: 400)])
        let restored = try await source.snapshot(now: now)
        XCTAssertEqual(restored.tasks.first?.title, String(repeating: "新", count: 300))
        try execute(root, "UPDATE threads SET title='另一数据库'")
        try FileManager.default.copyItem(at: root.appendingPathComponent("state_5.sqlite"), to: root.appendingPathComponent("state_6.sqlite"))
        try execute(root, "UPDATE threads SET title='不该读取的旧库'")
        let replaced = try await source.snapshot(now: now)
        XCTAssertEqual(replaced.tasks.first?.title, "另一数据库")
        XCTAssertEqual(replaced.tasks.first?.activity.phase, .completed)
    }

    /// 构造单条合成元数据，时间固定且携带换行，增量测试可按字节拆分而无需等待真实活动。
    private func rolloutRecord(_ type: String, at date: Date, kind: String = "event_msg", extra: [String: Any]) throws -> Data {
        var payload = extra
        payload["type"] = type
        return try JSONSerialization.data(withJSONObject: ["type": kind, "timestamp": ISO8601DateFormatter().string(from: date), "payload": payload]) + Data([10])
    }

    /// 只向临时合成记录追加指定字节，保留 inode 与原前缀以验证真正的增量游标。
    private func append(_ bytes: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: bytes)
    }

    /// 独立临时目录仅包含合成数据库和一条完成事件，结束后自动移除。
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("query-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let record: [String: Any] = ["type": "event_msg", "timestamp": ISO8601DateFormatter().string(from: now),
                                    "payload": ["type": "task_complete", "turn_id": "synthetic-turn"]]
        try (JSONSerialization.data(withJSONObject: record) + Data([10])).write(to: root.appendingPathComponent("rollout.jsonl"))
        return root
    }

    /// 只为夹具写库；有参数时按位置绑定 NULL，避免路径与测试文本参与 SQL 拼接。
    private func execute(_ root: URL, _ sql: String, _ values: [String?] = [], customCollation: Bool = false) throws {
        var database: OpaquePointer?
        guard sqlite3_open(root.appendingPathComponent("state_5.sqlite").path, &database) == SQLITE_OK else {
            if let database { sqlite3_close(database) }
            throw NSError(domain: "SyntheticQueryFixture", code: 1)
        }
        defer { sqlite3_close(database) }
        if customCollation {
            // 仅写夹具时注册；正式只读连接没有此排序规则，可真实触发主查询 prepare 失败。
            guard sqlite3_create_collation(database, "synthetic_order", SQLITE_UTF8, nil, { _, _, _, _, _ in 0 }) == SQLITE_OK else {
                throw NSError(domain: "SyntheticQueryFixture", code: 6)
            }
        }
        if values.isEmpty {
            guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw NSError(domain: "SyntheticQueryFixture", code: 2) }
            return
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw NSError(domain: "SyntheticQueryFixture", code: 3) }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let result = value.map { sqlite3_bind_text(statement, Int32(index + 1), $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
                ?? sqlite3_bind_null(statement, Int32(index + 1))
            guard result == SQLITE_OK else { throw NSError(domain: "SyntheticQueryFixture", code: 4) }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw NSError(domain: "SyntheticQueryFixture", code: 5) }
    }

    /// 独立只读 SQL 给出 SQLite 的顺序和存储事实，不依赖生产行结构或默认值处理。
    private func readValues(_ root: URL, _ sql: String) throws -> [[String?]] {
        var database: OpaquePointer?
        guard sqlite3_open_v2(root.appendingPathComponent("state_5.sqlite").path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let database { sqlite3_close(database) }
            throw NSError(domain: "SyntheticQueryFixture", code: 7)
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw NSError(domain: "SyntheticQueryFixture", code: 8) }
        defer { sqlite3_finalize(statement) }
        var rows: [[String?]] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return rows }
            guard result == SQLITE_ROW else { throw NSError(domain: "SyntheticQueryFixture", code: 9) }
            rows.append((0..<sqlite3_column_count(statement)).map { index in
                sqlite3_column_text(statement, index).map { String(cString: $0) }
            })
        }
    }
}
