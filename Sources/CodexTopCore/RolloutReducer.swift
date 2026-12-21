import Foundation
import Darwin

/// Consumes only event metadata. Message bodies and tool arguments are never retained.
public struct RolloutReducer: Sendable {
    public private(set) var activity = TaskActivity()
    public private(set) var quota: QuotaSnapshot?
    private var waitingCallIDs: Set<String> = []
    private var asynchronousQuestion = false
    private var replyQuestions: [String: ReplyQuestion] = [:]
    private var untrackedWait = false
    private var turnEnded = false
    private var expectsFileHeader = true
    private(set) var isAutomaticTeamChatCopy = false
    private var hasNativePagination = false
    private var onlyImportedRecords = false

    /// 只保留问题编号、选项序号和提问时间，不保留提问或回答正文。
    private struct ReplyQuestion: Sendable {
        let askedAt: Date
        let items: Set<Int>
    }
    public init() {}

    /// 只有文件首行的正式布尔标记才能确认自动副本；字符串和数字不作布尔值解释。
    static func isAutomaticCopyHeader(_ row: [String: Any]) -> Bool {
        guard row["type"] as? String == "session_meta", let payload = row["payload"] as? [String: Any],
              let copy = payload["teamchat_copy"] as? [String: Any], let flag = copy["automatic"] as? NSNumber else { return false }
        return CFGetTypeID(flag) == CFBooleanGetTypeID() && flag.boolValue
    }

    /// 副本生成器为每条导入记录写入顶层的非负整数序号；只在已确认的自动副本内使用。
    static func hasImportedOrdinal(_ row: [String: Any]) -> Bool {
        guard let number = row["ordinal"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let ordinal = row["ordinal"] as? Int else { return false }
        return ordinal >= 0
    }

    /// 同步器只生成这些显示历史的事件，新出现的记录种类不能作为纯导入证据。
    private static func isTeamChatProjection(kind: String, type: String?) -> Bool {
        switch kind {
        case "event_msg":
            return ["task_started", "task_complete", "user_message", "agent_message", "mcp_tool_call_begin", "mcp_tool_call_end"].contains(type)
        case "response_item":
            return ["message", "function_call", "function_call_output"].contains(type)
        default: return false
        }
    }

    /// 已进入可识别本机执行后，较长的原生事件仍沿用压缩读取器的原有摘要规则。
    var acceptsNativeLineSummary: Bool {
        !isAutomaticTeamChatCopy || hasNativePagination || activity.phase.isActive || activity.phase.isFinished || activity.phase == .failed
    }

    /// 漏读、损坏或未识别的本机行会撤销“只有导入记录”的结论；后续明确本机事件仍照常归约。
    mutating func noteUninspectedRecord() {
        expectsFileHeader = false
        activity.attachmentSetupParentID = nil
        onlyImportedRecords = false
        if activity.isTeamChatImport { activity = TaskActivity() }
    }

    /// 一行被拆成几次写入或仍在追赶时先显示未知，读取完整后才可以恢复纯导入标记。
    mutating func publishImportIfComplete(_ complete: Bool) {
        guard onlyImportedRecords else { return }
        activity = complete ? .teamChatImport : TaskActivity()
    }

    /// 按任务记录更新真实状态，并保存可供早期回复证据核对的问题元数据。
    public mutating func consume(_ line: Data) {
        let first = expectsFileHeader
        expectsFileHeader = false
        guard let value = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = value["payload"] as? [String: Any],
              let kind = value["type"] as? String else { noteUninspectedRecord(); return }
        if first && Self.isAutomaticCopyHeader(value) {
            isAutomaticTeamChatCopy = true
            onlyImportedRecords = true
            activity = .teamChatImport
            return
        }
        // 附属会话创建时会复制用户输入。只为可核实的初始化前缀保留来源证据，
        // 普通会话仍按原规则处理该输入；最终由数据源与数据库父编号交叉核对。
        if first, kind == "session_meta", let flag = payload["attached_thread"] as? NSNumber,
           CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue {
            activity.attachmentSetupParentID = payload["forked_from_id"] as? String
        } else if activity.attachmentSetupParentID != nil {
            let type = payload["type"] as? String
            let settings = kind == "event_msg" && (type == "thread_settings_applied" || type == "thread_name_updated")
            let input = kind == "response_item" && type == "message" && payload["role"] as? String == "user"
            if !settings && !input { activity.attachmentSetupParentID = nil }
        }
        if isAutomaticTeamChatCopy {
            let type = payload["type"] as? String
            // 原生分页续聊也带序号。同步器不会生成 turn_context 或带这些原生字段的开始事件。
            if kind == "turn_context" || (kind == "event_msg" && (type == "turn_started" ||
                (type == "task_started" && (payload["started_at"] != nil || payload["turn_attribution"] != nil)))) {
                hasNativePagination = true
            }
            if !hasNativePagination && Self.hasImportedOrdinal(value) && Self.isTeamChatProjection(kind: kind, type: type) { return }
            // 登记副本时桌面会追加设置/改名事件；这两种记录在同步器中也只算登记。
            if kind == "event_msg" && (type == "thread_settings_applied" || type == "thread_name_updated") { return }
            noteUninspectedRecord()
        }
        let at = Self.date(value["timestamp"])
        // Old records may arrive after newer records during a compaction/replay.
        if let at, let last = activity.lastEventAt, at < last { return }
        let type = payload["type"] as? String ?? ""
        if kind == "event_msg", ["task_complete", "turn_complete", "turn_aborted", "task_cancelled", "turn_cancelled", "task_failed", "turn_failed"].contains(type),
           let turn = payload["turn_id"] as? String, let current = activity.turnID, turn != current { return }
        let userItem = type == "item_completed" && ((payload["item"] as? [String: Any])?["type"] as? String)?.lowercased() == "usermessage"
        let responseUserMessage = kind == "response_item" && type == "message" && (payload["role"] as? String) == "user"
        let explicitContinuation = responseUserMessage || (kind == "event_msg" && (["task_started", "turn_started", "user_message", "user_input", "approval_resolved"].contains(type) || userItem))
        // A trailing explanation or tool result does not prove a failed turn resumed.
        if activity.phase == .failed && !explicitContinuation {
            if kind == "event_msg", type == "token_count", let limits = payload["rate_limits"] as? [String: Any], let at {
                updateQuota(limits, at: at); activity.lastEventAt = at
            }
            return
        }
        if kind == "event_msg" {
            switch type {
            case "task_started", "turn_started":
                activity = TaskActivity(phase: .running, detail: "正在执行", lastEventAt: at, startedAt: at)
                activity.turnID = payload["turn_id"] as? String
                waitingCallIDs.removeAll()
                asynchronousQuestion = false
                clearReplyQuestions()
            case "task_complete", "turn_complete":
                turnEnded = true
                if asynchronousQuestion { waiting(at, detail: "等待你的回答") }
                else {
                    activity.phase = .completed; activity.detail = "本轮执行已结束"
                    activity.waitingStartedAt = nil
                }
                waitingCallIDs.removeAll()
            case "turn_aborted", "task_cancelled", "turn_cancelled":
                activity.phase = .stopped; activity.detail = "本轮执行已停止"; waitingCallIDs.removeAll()
                activity.waitingStartedAt = nil; asynchronousQuestion = false
                clearReplyQuestions()
            case "task_failed", "turn_failed":
                activity.phase = .failed; activity.detail = "执行遇到问题，请回到 Codex 查看"; waitingCallIDs.removeAll()
                activity.waitingStartedAt = nil; asynchronousQuestion = false
                clearReplyQuestions()
            case "request_user_input", "user_input_requested", "exec_approval_request", "apply_patch_approval_request":
                untrackedWait = true
                waiting(at, detail: "等待你的输入或确认")
            case "user_message", "user_input", "approval_resolved":
                active(at, detail: "收到输入，正在继续"); waitingCallIDs.removeAll(); asynchronousQuestion = false
                clearReplyQuestions()
            case "agent_message", "agent_reasoning":
                if activity.phase != .waiting && !activity.phase.isFinished { active(at, detail: type == "agent_reasoning" ? "正在思考" : "正在处理任务") }
            case "token_count":
                if let limits = payload["rate_limits"] as? [String: Any], let at { updateQuota(limits, at: at) }
            case "item_completed":
                if let item = payload["item"] as? [String: Any] {
                    let itemType = (item["type"] as? String ?? "").lowercased()
                    if itemType == "usermessage" {
                        active(at, detail: "收到输入，正在继续"); waitingCallIDs.removeAll(); asynchronousQuestion = false
                        clearReplyQuestions()
                    }
                    else if ["commandexecution", "filechange", "reasoning", "mcptoolcall"].contains(itemType), activity.phase != .waiting, !activity.phase.isFinished {
                        active(at, detail: itemType == "filechange" ? "正在修改文件" : "正在执行任务")
                    }
                }
            default: return
            }
            if let at { activity.lastEventAt = at }
        } else if kind == "response_item" {
            if responseUserMessage {
                // The response record can precede the corresponding UserMessage event.
                active(at, detail: "收到输入，正在继续")
                waitingCallIDs.removeAll(); asynchronousQuestion = false
                clearReplyQuestions()
                if let at { activity.lastEventAt = at }
            } else if type == "function_call" || type == "custom_tool_call" {
                let name = payload["name"] as? String ?? ""
                if name == "request_user_input" || name == "request_user_input_async" || name.hasSuffix("__request_user_input") {
                    waiting(at, detail: "等待你的回答")
                    if name == "request_user_input_async" {
                        asynchronousQuestion = true
                        rememberReplyQuestion(payload, at: at)
                    }
                    else if let id = payload["call_id"] as? String { waitingCallIDs.insert(id) }
                    else { untrackedWait = true }
                } else if activity.phase != .waiting { active(at, detail: ToolActivityText.detail(forTool: name)) }
                if let at { activity.lastEventAt = at }
            } else if type == "function_call_output" || type == "custom_tool_call_output" {
                if let id = payload["call_id"] as? String, waitingCallIDs.remove(id) != nil, waitingCallIDs.isEmpty, !asynchronousQuestion {
                    active(at, detail: "已收到回答，正在继续")
                }
                if let at { activity.lastEventAt = at }
            }
        }
    }

    /// 压缩扫描用保守估算限制归约元数据，避免异常历史累积大量待答编号。
    var retainedMetadataBytes: Int {
        waitingCallIDs.reduce(0) { $0 + $1.utf8.count + 128 }
        + replyQuestions.reduce(0) { $0 + $1.key.utf8.count + $1.value.items.count * 64 + 256 }
        + (activity.turnID?.utf8.count ?? 0) + activity.detail.utf8.count + 1_024
    }

    /// 仅可识别的活动轮次异步提问允许查询辅助证据；审批、结束和缺失元数据沿用原状态。
    public var awaitingReplySince: Date? {
        guard activity.phase == .waiting, asynchronousQuestion, !turnEnded, !untrackedWait,
              waitingCallIDs.isEmpty, activity.turnID != nil, !replyQuestions.isEmpty else { return nil }
        return replyQuestions.values.map(\.askedAt).min()
    }

    /// 用已核实的接收回执投影当前快照，不改写任务记录、计时锚点或归约器本身。
    public func activity(acknowledging receipts: [QuestionReplyReceipt], for threadID: String, at now: Date) -> TaskActivity {
        guard awaitingReplySince != nil, let turnID = activity.turnID else { return activity.effective(at: now) }
        var latestReceipt: Date?
        for (callID, question) in replyQuestions {
            var answered: Set<Int> = []
            for receipt in receipts where receipt.threadID == threadID && receipt.turnID == turnID
                && receipt.receivedAt >= question.askedAt && receipt.receivedAt <= now {
                guard let items = receipt.questionItems[callID], items.isSubset(of: question.items) else { continue }
                answered.formUnion(items)
                latestReceipt = max(latestReceipt ?? receipt.receivedAt, receipt.receivedAt)
            }
            // 多个提问或一组中的部分回答，不能把其余仍待答的问题一起清除。
            guard answered == question.items else { return activity.effective(at: now) }
        }
        guard let latestReceipt else { return activity.effective(at: now) }
        var projected = activity
        projected.waitingStartedAt = nil
        // 接收时间只判断辅助证据是否过期，不冒充模型活动时间或本轮开始时间。
        let latestEvidence = max(activity.lastEventAt ?? latestReceipt, latestReceipt)
        if now.timeIntervalSince(latestEvidence) > 900 {
            projected.phase = .unknown
            projected.detail = "已回复，较久未收到后续活动"
        } else {
            projected.phase = .running
            projected.detail = "已回复，等待继续"
        }
        return projected
    }

    /// 从工具参数提取问题总数；格式未知时禁止提前解除等待。
    private mutating func rememberReplyQuestion(_ payload: [String: Any], at: Date?) {
        guard let id = payload["call_id"] as? String, !id.isEmpty, let at,
              let arguments = payload["arguments"] as? String, let data = arguments.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let questions = value["questions"] as? [[String: Any]], !questions.isEmpty, questions.count <= 64 else {
            untrackedWait = true
            return
        }
        if replyQuestions[id] == nil { replyQuestions[id] = ReplyQuestion(askedAt: at, items: Set(questions.indices)) }
    }

    /// 明确的新轮次、正式用户输入或终止清除旧提问，避免回执跨轮次生效。
    private mutating func clearReplyQuestions() {
        replyQuestions.removeAll()
        untrackedWait = false
        turnEnded = false
    }
    private mutating func active(_ at: Date?, detail: String) {
        if activity.phase.isFinished || activity.phase == .failed { activity.startedAt = at; activity.turnID = nil }
        activity.phase = .running; activity.detail = detail
        activity.waitingStartedAt = nil
    }
    private mutating func waiting(_ at: Date?, detail: String) {
        if activity.phase != .waiting {
            // A terminal turn cannot supply a start for a new wait with no observed start event.
            if activity.phase.isFinished { activity.startedAt = nil; activity.turnID = nil }
            activity.waitingStartedAt = at
        }
        // A missing first timestamp stays unknown; a repeated wait must not invent a later anchor.
        activity.phase = .waiting; activity.detail = detail
    }
    fileprivate mutating func recoverTiming(from recovered: TaskActivity) {
        guard activity.startedAt == nil, activity.phase == .running || activity.phase == .waiting,
              recovered.phase == activity.phase, let last = activity.lastEventAt,
              recovered.lastEventAt == last, let start = recovered.startedAt,
              start.timeIntervalSinceReferenceDate.isFinite, start <= last,
              activity.turnID == nil || recovered.turnID == activity.turnID,
              activity.waitingStartedAt.map({ start <= $0 }) ?? true else { return }
        activity.startedAt = start
        if activity.turnID == nil { activity.turnID = recovered.turnID }
    }
    private mutating func updateQuota(_ limits: [String: Any], at: Date) {
        if let id = limits["limit_id"] as? String, id != "codex" { return }
        var windows: [QuotaWindow] = []
        for key in ["primary", "secondary"] {
            guard let w = limits[key] as? [String: Any], let used = w["used_percent"] as? Double, used.isFinite else { continue }
            let minutes = (w["window_minutes"] as? Int) ?? ((w["limit_window_seconds"] as? Int).map { $0 / 60 })
            guard let minutes, minutes > 0 else { continue }
            windows.append(QuotaWindow(minutes: minutes, usedPercent: used, resetsAt: (w["resets_at"] as? Double).map(Date.init(timeIntervalSince1970:))))
        }
        if !windows.isEmpty { quota = QuotaSnapshot(observedAt: at, windows: windows) }
    }
    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }
}

/// 只读取增量游标所需的元数据，避免成功路径读取扩展属性；保留链接自身的原有语义。
private struct RolloutFileMetadata: Sendable {
    struct ModificationTime: Equatable, Sendable {
        let seconds: Int
        let nanoseconds: Int
    }
    let size: UInt64
    let inode: UInt64
    let modified: ModificationTime

    /// 使用 lstat 保持原 attributesOfItem 不跟随末级符号链接的行为，并保留纳秒精度。
    static func read(_ url: URL) throws -> Self {
        var value = stat()
        let errorCode = url.path.withCString { path in
            lstat(path, &value) == 0 ? 0 : errno
        }
        guard errorCode == 0 else {
            // 失败时沿用 Foundation 的错误域、错误码和说明；该分支不进入正常轮询热路径。
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
            // 若检查之间文件已恢复，仍报告本次未取得可靠快照，交给下一轮重新读取。
            throw POSIXError(POSIXErrorCode(rawValue: errorCode) ?? .EIO)
        }
        return Self(size: UInt64(value.st_size), inode: UInt64(value.st_ino),
                    modified: ModificationTime(seconds: value.st_mtimespec.tv_sec, nanoseconds: value.st_mtimespec.tv_nsec))
    }
}

public struct IncrementalRollout: Sendable {
    public private(set) var reducer = RolloutReducer()
    public private(set) var offset: UInt64 = 0
    /// The cursor reached the file size sampled by the latest refresh; a partial final line still waits for its newline.
    public private(set) var isCaughtUp = false
    var hasCompleteRecords: Bool { isCaughtUp && pending.isEmpty && !skippingLongLine }
    /// 需核验附属来源时从头分批读取，仍受每轮字节预算限制。
    var readFromStart = false
    private var inode: UInt64?
    private var observedSize: UInt64?
    private var modified: RolloutFileMetadata.ModificationTime?
    private var pending = Data()
    private var skippingLongLine = false
    private var timingRecovery: RolloutTimingRecovery?
    private let maximumRead: Int
    private let maximumCatchUpRead: Int
    public init(maximumRead: Int = 65_536, maximumCatchUpRead: Int = 4 * 1_024 * 1_024) {
        self.maximumRead = max(1024, maximumRead)
        self.maximumCatchUpRead = max(self.maximumRead, maximumCatchUpRead)
    }
    /// 返回实际读取字节数；未变文件只检查元数据，重写或替换时清空旧游标与状态。
    public mutating func refresh(url: URL) throws -> Int {
        let metadata = try RolloutFileMetadata.read(url)
        let size = metadata.size
        let newInode = metadata.inode
        let newModified = metadata.modified
        if inode == newInode && size == offset && modified == newModified { return 0 }
        let rewritten = observedSize.map { size < $0 || (size == $0 && modified != newModified) } ?? false
        let reset = inode != newInode || size < offset || rewritten
        if reset { reducer = RolloutReducer(); offset = 0; pending.removeAll(); skippingLongLine = false; isCaughtUp = false; timingRecovery = nil }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        // Cold starts remain bounded. Warm reads must not skip events or discard pending questions/turn IDs.
        var prefetched = Data()
        var bytesRead = 0
        if reset && !readFromStart && size > UInt64(maximumRead) {
            // Qt 生成器按键顺序写紧凑 JSON，只有这种序号零前缀才需读完首行核实身份。
            let prefix = Data(#"{"ordinal":0,"#.utf8)
            prefetched = try handle.read(upToCount: prefix.count) ?? Data()
            if prefetched == prefix {
                while !prefetched.contains(10), prefetched.count < maximumRead {
                    let chunk = try handle.read(upToCount: min(1_024, maximumRead - prefetched.count)) ?? Data()
                    guard !chunk.isEmpty else { break }
                    prefetched.append(chunk)
                }
            }
            bytesRead = prefetched.count
            // 从头顺读已确认的副本，下轮继续有限追赶；仅凭最后一段看不到本机活动不能将其隐藏。
            let header = prefetched.firstIndex(of: 10).flatMap { newline in
                try? JSONSerialization.jsonObject(with: prefetched[..<newline]) as? [String: Any]
            }
            if header.map(RolloutReducer.isAutomaticCopyHeader) != true {
                // 首部检查与冷尾读共用预算；极长候选头用完预算时，下一轮仍从冷尾边界继续。
                let tailBudget = maximumRead - bytesRead
                offset = size - UInt64(tailBudget > 0 ? tailBudget : maximumRead)
                skippingLongLine = true
                reducer.noteUninspectedRecord()
                prefetched.removeAll()
            }
        }
        try handle.seek(toOffset: offset + UInt64(prefetched.count))
        inode = newInode; observedSize = size; modified = newModified
        let budget = reset ? maximumRead : maximumCatchUpRead
        while offset < size && (!prefetched.isEmpty || bytesRead < budget) {
            let data: Data
            if !prefetched.isEmpty {
                data = prefetched
                prefetched = Data()
            } else {
                let count = min(maximumRead, budget - bytesRead, Int(min(UInt64(maximumRead), size - offset)))
                data = try handle.read(upToCount: count) ?? Data()
                bytesRead += data.count
            }
            guard !data.isEmpty else { break }
            offset += UInt64(data.count)
            pending.append(data)
            while let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                if !line.isEmpty && !skippingLongLine {
                    if line.count <= maximumRead { reducer.consume(Data(line)) }
                    else { reducer.noteUninspectedRecord() }
                }
                skippingLongLine = false
                pending.removeSubrange(...newline)
            }
            if pending.count > maximumRead {
                reducer.noteUninspectedRecord()
                pending.removeAll(); skippingLongLine = true
            }
        }
        isCaughtUp = offset >= size
        reducer.publishImportIfComplete(hasCompleteRecords)
        if reducer.activity.startedAt != nil { timingRecovery = nil }
        return bytesRead
    }

    /// 仅为所选任务补查开始时间；未变或追加保留进度，读取前后核对替换、重写与截断。
    public mutating func recoverTiming(url: URL, maximumBytes: Int = 4 * 1_024 * 1_024) throws -> Int {
        guard reducer.activity.startedAt == nil else { timingRecovery = nil; return 0 }
        // 自动副本始终从字节零顺读，已处理全部可用的本机开始；另行回放可能借用导入时间。
        guard !reducer.isAutomaticTeamChatCopy, isCaughtUp, reducer.activity.phase == .running || reducer.activity.phase == .waiting,
              timingRecovery?.isFinished != true else { return 0 }
        let metadata = try RolloutFileMetadata.read(url)
        let size = metadata.size
        let currentInode = metadata.inode
        let currentModified = metadata.modified
        guard currentInode == inode, size >= offset,
              !(size == observedSize && currentModified != modified) else { return 0 }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var before = stat()
        guard fstat(handle.fileDescriptor, &before) == 0,
              UInt64(before.st_ino) == inode, before.st_size >= 0,
              UInt64(before.st_size) >= offset else { return 0 }
        var recovery = timingRecovery ?? RolloutTimingRecovery(end: offset)
        let bytes = recovery.advance(handle: handle, through: offset, blockSize: maximumRead, budget: max(1_024, maximumBytes))
        var after = stat()
        let currentPath = try? RolloutFileMetadata.read(url)
        let pathInode = currentPath?.inode
        let pathSize = currentPath?.size
        let pathModified = currentPath?.modified
        guard fstat(handle.fileDescriptor, &after) == 0,
              before.st_ino == after.st_ino, after.st_size >= before.st_size,
              !(after.st_size == before.st_size && (after.st_mtimespec.tv_sec != before.st_mtimespec.tv_sec || after.st_mtimespec.tv_nsec != before.st_mtimespec.tv_nsec)),
              pathInode == inode, let pathSize, pathSize >= offset,
              !(pathSize == size && pathModified != currentModified) else {
            timingRecovery = nil
            return bytes
        }
        timingRecovery = recovery
        if let recovered = recovery.recovered { reducer.recoverTiming(from: recovered) }
        return bytes
    }
}
