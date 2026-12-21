import Foundation
import CodexTopCore

/// 只读 Claude 桌面版保留的组织订阅采样。不使用登录凭据、API Key、网关账单或会话 token 数。
actor ClaudeQuotaReader {
    private let directory: URL

    /// 只解码确认当前组织、采样时间和两个额度窗口所需的字段。
    private struct Configuration: Decodable {
        let lastActiveOrgUuid: String
    }

    private struct History: Decodable {
        struct Sample: Decodable {
            struct Utilization: Decodable {
                let fh: Double?
                let sd: Double?
            }
            let org: String?
            let t: Int64
            let u: Utilization
        }
        let version: Int
        let samples: [Sample]
    }

    /// 调用方提供 Claude 桌面版数据目录，测试只使用临时目录。
    init(directory: URL) {
        self.directory = directory
    }

    /// 桌面版通常每 5 或 15 分钟采样，休眠、停止轮询和系统时钟回拨时不把旧值当作实时数据。
    static let lifetime: TimeInterval = 20 * 60
    static func isCurrent(_ observedAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(observedAt)
        return age >= 0 && age < lifetime
    }

    /// 设备请求和面板绘制时都要再判一次，避免两次轮询之间跨过过期或重置时刻。
    static func current(_ snapshot: QuotaSnapshot?, now: Date) -> QuotaSnapshot? {
        guard let snapshot, snapshot.origin == .account, isCurrent(snapshot.observedAt, now: now) else { return nil }
        let windows = snapshot.windows.filter { ($0.resetsAt ?? .distantFuture) > now }
        return windows.isEmpty ? nil : QuotaSnapshot(observedAt: snapshot.observedAt, windows: windows, origin: .account)
    }

    /// 选择同一组织最新的完整一份采样，缺失的窗口或重置时间不从旧记录拼补。
    func snapshot(now: Date = .now) -> QuotaSnapshot? {
        guard let config: Configuration = read("config.json"), !config.lastActiveOrgUuid.isEmpty else { return nil }
        let org = config.lastActiveOrgUuid
        var candidates = ClaudePlanCache.samples(directory: directory, organization: org)
        if let history = historySample(organization: org) { candidates.append(history) }
        guard let confirmed: Configuration = read("config.json"), confirmed.lastActiveOrgUuid == org else { return nil }
        let latest = candidates.filter { $0.observedAt <= now }.max { $0.observedAt < $1.observedAt }
        return Self.current(latest, now: now)
    }

    private func historySample(organization: String) -> QuotaSnapshot? {
        guard let history: History = read("plan-usage-history.json"), history.version == 2,
              let sample = history.samples.last(where: { $0.org == organization }) else { return nil }
        let observedAt = Date(timeIntervalSince1970: Double(sample.t) / 1_000)
        let windows = [(300, sample.u.fh), (10_080, sample.u.sd)].compactMap { minutes, used -> QuotaWindow? in
            guard let used, (0...100).contains(used) else { return nil }
            return QuotaWindow(minutes: minutes, usedPercent: used)
        }
        return windows.isEmpty ? nil : QuotaSnapshot(observedAt: observedAt, windows: windows, origin: .account)
    }

    /// 限制每次读取大小，遇到格式变化、缺失或正在替换的文件返回不可用。
    private func read<Value: Decodable>(_ name: String) -> Value? {
        guard let data = Self.readFile(directory.appendingPathComponent(name), limit: 4 * 1024 * 1024) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    static func readFile(_ url: URL, limit: Int) -> Data? {
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }
}
