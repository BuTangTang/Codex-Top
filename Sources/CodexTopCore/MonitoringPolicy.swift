import Foundation

public enum PanelTheme: String, Codable, CaseIterable, Sendable {
    case dark, light, system
}
public enum PanelPlacement: String, Codable, CaseIterable, Sendable {
    case top, floating, orb, menuBar
}
public enum OrbAppearance: String, Codable, CaseIterable, Sendable {
    case ring, twinArc

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        // Preserve the rest of the preferences when replacing the retired prototype.
        self = value == "robot" ? .twinArc : Self(rawValue: value) ?? .ring
    }
}

public struct MonitorPreferences: Codable, Equatable, Sendable {
    public var selectedIDs: Set<String> = []
    public var excludedIDs: Set<String> = []
    public var initialized = false
    public var autoMonitor = true
    public var autoEnabledAt = Date()
    // Optional so older preferences can establish a conservative baseline on refresh.
    public var autoBaselineIDs: Set<String>?
    public var codexHome: String?
    public var preferredDisplay: String?
    public var floating = false
    public var floatingDisplay: String?
    public var floatingX: Double = 0.72
    public var floatingY: Double = 0.7
    // Optional for compatibility with preferences written before themes were added.
    public var theme: PanelTheme?
    // Missing in older preferences: keep the original ring until explicitly changed.
    public var orbAppearance: OrbAppearance?
    public var placement: PanelPlacement?
    public var floatingReturnPlacement: PanelPlacement?
    // Persist the rendering factor so legacy 0.75 retains its exact size.
    public var uiScale: Double?
    public var visibleTaskCount: Int?
    // Keep automatic retirement separate from the user's explicit exclusions.
    public var finishedRetentionDays: Int?
    public var automaticallyRemovedIDs: Set<String>?
    public var retentionProtectedIDs: Set<String>?
    /// D-91：仅保存尚未查看的根任务编号和发现完成的时间。旧版偏好没有此字段。
    public var unseenFinishedAt: [String: Date]?
    // REQ-003：Claude Code 来源。全部可选，旧设置文件照常读取；未设置时默认开启。
    public var claudeEnabled: Bool?
    public var claudeHome: String?
    public var claudeBaselineApplied: Bool?
    /// REQ-005 设备读取：允许局域网设备读（默认关）、口令（6 位数字）、给任务标题（默认给）。
    public var deviceLANAccess: Bool?
    public var deviceToken: String?
    public var deviceShareTitles: Bool?
    public var resolvedDeviceLANAccess: Bool { deviceLANAccess ?? false }
    public var resolvedDeviceShareTitles: Bool { deviceShareTitles ?? true }
    public var resolvedClaudeEnabled: Bool { claudeEnabled ?? true }
    public static let finishedRetentionOptions = [0, 3, 7, 14, 30]
    public var resolvedFinishedRetentionDays: Int {
        let days = finishedRetentionDays ?? 7
        return Self.finishedRetentionOptions.contains(days) ? days : 7
    }
    public static let visibleTaskCountRange = 1...12
    public var resolvedVisibleTaskCount: Int {
        min(Self.visibleTaskCountRange.upperBound, max(Self.visibleTaskCountRange.lowerBound, visibleTaskCount ?? 4))
    }
    public var resolvedPlacement: PanelPlacement { placement ?? (floating ? .floating : .top) }
    public var resolvedOrbAppearance: OrbAppearance { orbAppearance ?? .ring }
    public var resolvedUnpinnedPlacement: PanelPlacement {
        guard let previous = floatingReturnPlacement, previous != .floating else { return .top }
        return previous
    }
    public var resolvedScale: Double {
        MonitorScale.renderingScale(for: resolvedDisplayScale)
    }
    public var resolvedDisplayScale: Double {
        MonitorScale.displayScale(forRenderingScale: uiScale ?? MonitorScale.baseline)
    }
    public init() {}
    public mutating func setPlacement(_ value: PanelPlacement) {
        if value == .floating && resolvedPlacement != .floating {
            floatingReturnPlacement = resolvedPlacement
        }
        placement = value
        floating = value == .floating
    }
}

public enum MonitoringPolicy {
    public static func rootID(for id: String, tasks: [CodexTask]) -> String {
        TaskGraph(tasks: tasks).rootIDs[id] ?? id
    }
    public static func roots(in tasks: [CodexTask]) -> [CodexTask] {
        TaskGraph(tasks: tasks).roots
    }
    public static func children(of id: String, tasks: [CodexTask]) -> [CodexTask] {
        TaskGraph(tasks: tasks).children[id] ?? []
    }
    public static func activity(for task: CodexTask, tasks: [CodexTask]) -> TaskActivity {
        let active = children(of: task.id, tasks: tasks).filter { $0.activity.phase.isActive || $0.activity.phase == .failed }
        guard let child = active.min(by: { $0.activity.phase.priority < $1.activity.phase.priority }), child.activity.phase.priority < task.activity.phase.priority else { return task.activity }
        var activity = child.activity
        activity.detail = "子任务 · \(child.activity.detail)"
        return activity
    }
    /// 保留公开入口，为没有现成任务图的调用方构图后执行关注与过期策略。
    public static func reconcile(_ preferences: inout MonitorPreferences, tasks: [CodexTask], now: Date) {
        reconcile(&preferences, tasks: tasks, graph: TaskGraph(tasks: tasks), now: now)
    }
    /// 复用同一份任务快照的图；调用方须保证匹配，任务不变时仍按本轮时间执行过期判断。
    package static func reconcile(_ preferences: inout MonitorPreferences, tasks: [CodexTask], graph: TaskGraph, now: Date) {
        if !preferences.initialized {
            preferences.autoEnabledAt = now
            preferences.autoBaselineIDs = Set(tasks.map(\.id))
            for t in tasks where t.activity.phase.isActive {
                let root = graph.rootIDs[t.id] ?? t.id
                if !preferences.excludedIDs.contains(root) { preferences.selectedIDs.insert(root) }
            }
            preferences.initialized = true
        }
        if preferences.autoBaselineIDs == nil {
            // Keep legacy catch-up for later tasks, without guessing which same-second IDs were new.
            preferences.autoBaselineIDs = Set(tasks.filter { $0.createdAt < preferences.autoEnabledAt }.map(\.id))
        }
        if preferences.autoMonitor {
            // SQLite creation timestamps have whole-second precision; Date() does not.
            let creationBoundary = Date(timeIntervalSince1970: floor(preferences.autoEnabledAt.timeIntervalSince1970))
            for t in tasks where t.createdAt >= creationBoundary && preferences.autoBaselineIDs?.contains(t.id) != true && (t.activity.startedAt != nil || t.activity.phase.isActive || t.activity.phase.isFinished || t.activity.phase == .failed) {
                let root = graph.rootIDs[t.id] ?? t.id
                if !preferences.excludedIDs.contains(root), preferences.automaticallyRemovedIDs?.contains(root) != true {
                    preferences.selectedIDs.insert(root)
                }
            }
            // 开启自动监控前就有的任务，重新开始跑或在等你时也加入关注；手动移出过的不加（2026-11-09 用户：“自动加入”）。
            for t in tasks where t.activity.phase.isActive {
                let root = graph.rootIDs[t.id] ?? t.id
                if !preferences.excludedIDs.contains(root) { preferences.selectedIDs.insert(root) }
            }
        }
        // 旧版可能把附属会话当成独立任务。手选随归根迁移，尊重根任务的手动排除。
        // 纯初始化产生的自动关注不转给主会话；父项缺失、读取未定时不清理旧选择。
        for task in tasks where task.isAttachedThread && preferences.selectedIDs.contains(task.id) {
            guard let root = graph.rootIDs[task.id], root != task.id else { continue }
            let manual = preferences.retentionProtectedIDs?.contains(task.id) == true
            if manual || !task.isAttachmentSetup {
                guard (manual || task.activity.phase != .unknown), !preferences.excludedIDs.contains(root) else { continue }
                preferences.selectedIDs.insert(root)
                if manual {
                    preferences.retentionProtectedIDs?.remove(task.id)
                    preferences.retentionProtectedIDs?.insert(root)
                    preferences.automaticallyRemovedIDs?.remove(root)
                }
            }
            preferences.selectedIDs.remove(task.id)
        }
        applyRetention(&preferences, graph: graph, now: now)
        // 旧版可能已自动关注纯导入历史。保留选择器里的手动关注和有本机子任务的根。
        // 不记入排除名单，本机开始续聊后仍能按原有策略加入。
        for root in graph.roots where root.activity.isTeamChatImport
            && preferences.selectedIDs.contains(root.id)
            && preferences.retentionProtectedIDs?.contains(root.id) != true
            && (graph.children[root.id] ?? []).allSatisfy({ $0.activity.isTeamChatImport }) {
            preferences.selectedIDs.remove(root.id)
        }
    }
    private static func applyRetention(_ preferences: inout MonitorPreferences, graph: TaskGraph, now: Date) {
        var retired = preferences.automaticallyRemovedIDs ?? []
        retired.subtract(preferences.excludedIDs)
        let days = preferences.resolvedFinishedRetentionDays
        guard days > 0 else {
            preferences.selectedIDs.formUnion(retired)
            preferences.automaticallyRemovedIDs = []
            return
        }
        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        for root in graph.roots where preferences.selectedIDs.contains(root.id) || retired.contains(root.id) {
            let phase = graph.activity(for: root).phase
            // An explicit resumed state is sufficient even if its clock is missing.
            if retired.contains(root.id), phase.isActive || phase == .failed {
                retired.remove(root.id)
                if !preferences.excludedIDs.contains(root.id) { preferences.selectedIDs.insert(root.id) }
                continue
            }
            let members = [root] + (graph.children[root.id] ?? [])
            // Use real activity/database update timestamps, never task creation or file mtime.
            // A missing/unknown member is not evidence that the whole conversation ended.
            let dates = members.map { [$0.updatedAt, $0.activity.lastEventAt].compactMap { $0 } }
            guard dates.joined().allSatisfy({ $0.timeIntervalSince1970.isFinite }) else { continue }
            // The source represents an absent DB timestamp as epoch zero. Every
            // member needs a usable date; an old sibling cannot stand in for it.
            let latestPerMember = dates.compactMap { $0.filter { $0.timeIntervalSince1970 > 0 }.max() }
            guard latestPerMember.count == members.count, let latest = latestPerMember.max() else { continue }
            let expired = members.allSatisfy { $0.activity.phase.isFinished } && latest <= cutoff
            if retired.contains(root.id) {
                if phase.isFinished && latest > cutoff {
                    retired.remove(root.id)
                    if !preferences.excludedIDs.contains(root.id) { preferences.selectedIDs.insert(root.id) }
                }
            } else if expired && preferences.retentionProtectedIDs?.contains(root.id) != true
                        && preferences.unseenFinishedAt?[root.id] == nil {
                preferences.selectedIDs.remove(root.id)
                retired.insert(root.id)
            }
        }
        preferences.automaticallyRemovedIDs = retired
    }
    public static func setAutoMonitor(_ enabled: Bool, preferences: inout MonitorPreferences, tasks: [CodexTask], now: Date) {
        preferences.autoMonitor = enabled
        if enabled {
            preferences.autoEnabledAt = now
            preferences.autoBaselineIDs = Set(tasks.map(\.id))
        }
    }
    public static func applySelection(_ draft: Set<String>, original: Set<String>, preferences: inout MonitorPreferences) {
        let removed = original.subtracting(draft), added = draft.subtracting(original)
        preferences.selectedIDs.subtract(removed)
        preferences.selectedIDs.formUnion(added)
        for id in removed { preferences.unseenFinishedAt?[id] = nil }
        preferences.excludedIDs.formUnion(removed)
        preferences.excludedIDs.subtract(added)
        var protected = preferences.retentionProtectedIDs ?? []
        protected.formUnion(added)
        protected.subtract(removed)
        preferences.retentionProtectedIDs = protected
        preferences.automaticallyRemovedIDs?.subtract(added.union(removed))
    }
    public static func selectVisible(_ visible: Set<String>, selected: inout Set<String>) {
        if visible.isSubset(of: selected) { selected.subtract(visible) } else { selected.formUnion(visible) }
    }
}

/// Build once per snapshot rather than rebuilding parent relationships for each row.
public struct TaskGraph: Sendable {
    public let rootIDs: [String: String]
    public let roots: [CodexTask]
    public let children: [String: [CodexTask]]
    private let activityChildren: [String: CodexTask]
    /// 按当前快照归根，并为每个根保留最高优先级的活跃或失败子任务，不跨图复用。
    public init(tasks: [CodexTask]) {
        let resolved = Self.resolveRootIDs(tasks: tasks)
        rootIDs = resolved
        // 同一次遍历按原输入顺序追加根和后代，省去两次过滤及后代中间数组。
        var rootTasks: [CodexTask] = []
        var grouped: [String: [CodexTask]] = [:]
        for task in tasks {
            let rootID = resolved[task.id]
            if rootID == task.id { rootTasks.append(task) }
            else if !task.isAttachmentSetup { grouped[rootID ?? task.id, default: []].append(task) }
        }
        roots = rootTasks
        children = grouped
        var indexed: [String: CodexTask] = [:]
        indexed.reserveCapacity(children.count)
        for (rootID, descendants) in children {
            var source: CodexTask?
            for child in descendants {
                let phase = child.activity.phase
                guard phase.isActive || phase == .failed else { continue }
                // 同级不覆盖，确保详情、计时与跳转继续来自输入中最先出现的子任务。
                if let source, source.activity.phase.priority <= phase.priority { continue }
                source = child
            }
            if let source { indexed[rootID] = source }
        }
        activityChildren = indexed
    }
    /// 唯一的当前快照归根算法；仅读取祖先映射时不创建展示分组或活动索引。
    package static func resolveRootIDs(tasks: [CodexTask]) -> [String: String] {
        // 保留“存在但没有父项”和“不存在”的区别，不复制归根不需要的任务内容。
        struct ParentReference { let parentID: String? }
        let lookup = Dictionary(tasks.map { ($0.id, ParentReference(parentID: $0.parentID)) }, uniquingKeysWith: { first, _ in first })
        var resolved: [String: String] = [:]
        for task in tasks {
            var current = task.id, path: [String] = [], positions: [String: Int] = [:]
            while resolved[current] == nil, positions[current] == nil, let item = lookup[current] {
                positions[current] = path.count; path.append(current)
                guard let parent = item.parentID, lookup[parent] != nil else { break }
                current = parent
            }
            let root: String
            if let known = resolved[current] { root = known }
            else if let cycleStart = positions[current], path.last != current { root = path[cycleStart...].min() ?? current }
            else { root = current }
            for id in path { resolved[id] = root }
        }
        return resolved
    }
    public func activity(for root: CodexTask) -> TaskActivity {
        let source = activitySource(for: root)
        guard source.id != root.id else { return root.activity }
        var result = source.activity; result.detail = "子任务 · \(result.detail)"; return result
    }
    /// 从当前图取子任务候选；仍以调用者传入的父任务活动比较，同级保留父任务。
    public func activitySource(for root: CodexTask) -> CodexTask {
        guard let child = activityChildren[root.id],
              child.activity.phase.priority < root.activity.phase.priority else { return root }
        return child
    }
    /// A pending row opens the task that actually supplied its question or approval.
    /// Other rows keep their existing root-task destination.
    public func navigationTarget(for root: CodexTask) -> CodexTask {
        let source = activitySource(for: root)
        return source.activity.phase == .waiting ? source : root
    }
}

public struct PreferencesFile: Sendable {
    public let url: URL
    public init(url: URL) { self.url = url }
    public func load() throws -> MonitorPreferences {
        guard FileManager.default.fileExists(atPath: url.path) else { return MonitorPreferences() }
        return try JSONDecoder().decode(MonitorPreferences.self, from: Data(contentsOf: url))
    }
    public func save(_ preferences: MonitorPreferences) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(preferences).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
