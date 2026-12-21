import SwiftUI
import CodexTopCore

enum UsageText {
    static func window(_ minutes: Int) -> String {
        switch minutes {
        case 300: "5h"
        case 10080: "周"
        default: minutes.isMultiple(of: 60) ? "\(minutes / 60)h" : "\(minutes)m"
        }
    }
    static func expired(_ window: QuotaWindow, at date: Date) -> Bool {
        window.resetsAt.map { $0 <= date } ?? false
    }
    static func remaining(_ window: QuotaWindow, at date: Date) -> String {
        expired(window, at: date) ? "待更新" : "\(window.remainingPercent)%"
    }
    static func windows(_ quota: QuotaSnapshot) -> [QuotaWindow] {
        quota.windows.sorted { $0.minutes < $1.minutes }
    }
    static func summary(_ quota: QuotaSnapshot, at date: Date, abbreviated: Bool = false) -> String {
        let values = Array(windows(quota).prefix(2))
        if values.count == 1, let value = values.first {
            return "\(window(value.minutes))剩余 \(remaining(value, at: date))"
        }
        return (abbreviated ? "" : "剩余 ") + values.map { "\(window($0.minutes)) \(remaining($0, at: date))" }.joined(separator: " · ")
    }
    static func historical(_ quota: QuotaSnapshot, at date: Date) -> Bool {
        date.timeIntervalSince(quota.observedAt) > 300 || quota.windows.contains { expired($0, at: date) }
    }
    static func details(_ quota: QuotaSnapshot, at date: Date) -> String {
        let values = windows(quota).map { value in
            let reset = value.resetsAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "暂无重置时间"
            return "\(window(value.minutes)) 剩余 \(remaining(value, at: date)) · 重置：\(reset)"
        }
        let source = quota.origin == .account ? "账户额度" : "日志中的额度"
        let missing = quota.fiveHour == nil ? ["5h 额度：暂无数据"] : []
        return ([source] + values + missing + ["更新于 \(quota.observedAt.formatted(date: .abbreviated, time: .standard))"]).joined(separator: "\n")
    }
}

/// 两种来源在底栏使用相同的 10 格剩余额度条。
struct QuotaMeter: View {
    let window: QuotaWindow
    let date: Date
    let scheme: ColorScheme
    let origin: TaskOrigin
    let compact: Bool

    var body: some View {
        let dark = scheme == .dark
        let tint = origin == .claudeCode ? UsageCardText.orange(dark: dark) : Palette.secondary(scheme)
        HStack(spacing: compact ? 4 : 6) {
            Text(window.minutes == 10080 ? "本周" : UsageText.window(window.minutes))
                .foregroundStyle(Palette.secondary(scheme))
            if !UsageText.expired(window, at: date) {
                let lit = Int((Double(window.remainingPercent) / 10).rounded())
                HStack(spacing: compact ? 1 : 2) {
                    ForEach(0..<10, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(index < lit ? tint : Color(dark ? .white : .black).opacity(0.08))
                            .frame(width: compact ? 3 : 4, height: 8)
                    }
                }
            }
            Text(UsageText.remaining(window, at: date)).monospaced()
                .foregroundStyle(origin == .claudeCode ? tint : Palette.primary(scheme))
        }.fixedSize()
    }
}

struct UsageSummaryButton: View {
    @ObservedObject var store: TaskStore
    var pill: Namespace.ID
    @Environment(\.compactMonitorTypography) private var compactTypography
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            // 2026-11-10：点 CX 展开 Codex 用量卡片；官方用量网页放在卡片右上角和右键菜单里。
            Button { store.toggleUsageCard(.codex) } label: {
                ViewThatFits(in: .horizontal) {
                    summary(at: context.date, abbreviated: false)
                    summary(at: context.date, abbreviated: true)
                }
                .font(PanelFonts.readable(14, scale: store.uiScale, weight: .medium, compact: compactTypography))
                .foregroundStyle(Palette.primary(store.theme.colorScheme))
                .lineLimit(1)
                .padding(.horizontal, store.showsClaudeUsage ? 4 : 6).frame(height: 26)
                .background { UsagePill(open: store.openUsageCard == .codex, dark: store.theme.colorScheme == .dark, namespace: pill) }
                .contentShape(Rectangle())
            }
            .buttonStyle(QuietButtonStyle())
            .help(tooltip(at: context.date))
            .accessibilityLabel("Codex 额度和用量，点一下展开用量卡片")
            .accessibilityValue(store.quota.map { UsageText.details($0, at: context.date) } ?? "额度暂无数据")
            .contextMenu {
                Button("打开 Codex 用量网页") { store.openUsagePage() }
                Button("刷新额度") { store.refreshQuota(force: true) }.disabled(store.demo || store.quotaRefreshing)
            }
            // 按钮本身只有内容那么大：按下、悬停和选中的底色一样，只框住“CX 周剩余 0%”（2026-11-11 用户）；空出来的宽度放在按钮外面。
            .frame(maxWidth: .infinity, alignment: .trailing).frame(height: 30)
        }
    }
    private func summary(at date: Date, abbreviated: Bool) -> some View {
        HStack(spacing: store.showsClaudeUsage ? 4 : 6) {
            // 有 Claude Code 任务时写明这是 Codex 的额度（R-22）。
            // 旁边有 CC 用量时用 CX 小标，和任务行的来源标记一致（2026-11-10）。
            if store.showsClaudeUsage { SourceMark(origin: .codex, scale: store.uiScale) }
            else if store.hasClaudeTasks { Text("Codex").foregroundStyle(Palette.secondary(store.theme.colorScheme)) }
            if let quota = store.quota {
                if abbreviated {
                    Text(UsageText.windows(quota).prefix(2).map { "\(UsageText.window($0.minutes)) \(UsageText.remaining($0, at: date))" }.joined(separator: " · ")).monospacedDigit()
                }
                else { bars(quota, at: date) }
                if UsageText.historical(quota, at: date) || store.quotaWarning != nil {
                    Image(systemName: "clock").foregroundStyle(TaskPhase.waiting.tint(store.theme.colorScheme))
                }
            } else {
                Text(store.demo ? (abbreviated ? "演示 · 查看用量" : "演示模式 · 查看用量") : store.quotaRefreshing ? "正在读取额度…" : "额度暂无数据")
            }
        }.fixedSize()
    }
    private func bars(_ quota: QuotaSnapshot, at date: Date) -> some View {
        HStack(spacing: 10) {
            ForEach(Array(UsageText.windows(quota).prefix(2)), id: \.minutes) { window in
                QuotaMeter(window: window, date: date, scheme: store.theme.colorScheme, origin: .codex, compact: store.showsClaudeUsage)
            }
        }
    }
    private func tooltip(at date: Date) -> String {
        let value = store.quota.map { UsageText.details($0, at: date) }
            ?? (store.demo ? "演示模式不读取真实账户额度。" : "等待账户额度，或打开官方用量页面查看。")
        return value + (store.quotaWarning.map { "\n" + $0 } ?? "") + "\n点击查看 Codex 用量"
    }
}

struct UsageSettingsContent: View {
    @ObservedObject var store: TaskStore
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            if let quota = store.quota {
                ForEach(UsageText.windows(quota), id: \.minutes) { window in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("\(UsageText.window(window.minutes)) 额度")
                            Spacer()
                            Text("剩余 \(UsageText.remaining(window, at: context.date))").monospacedDigit()
                        }
                        if let reset = window.resetsAt {
                            Text("重置：\(reset.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Text("\(quota.origin == .account ? "账户额度" : "日志记录") · 更新于 \(quota.observedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
                if quota.fiveHour == nil { Text("5h 额度：暂无数据").font(.caption).foregroundStyle(.secondary) }
                if UsageText.historical(quota, at: context.date) { Text("这是最近一次记录，等待最新额度。").font(.caption).foregroundStyle(.orange) }
            } else {
                Text(store.demo ? "演示模式不读取真实账户额度。" : store.quotaRefreshing ? "正在读取账户额度…" : "暂时没有额度数据，请确认 Codex 已登录。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if let warning = store.quotaWarning { Text(warning).font(.caption).foregroundStyle(.orange) }
        if !store.demo {
            Text("每 60 秒独立读取账户额度，无需发送消息。切换所选 Codex 目录的账号后，可点击刷新；暂停任务刷新不影响额度读取。")
                .font(.caption).foregroundStyle(.secondary)
            if let historical = store.historicalQuota {
                DisclosureGroup("历史日志额度（不代表当前账号）") {
                    Text(UsageText.details(historical, at: .now)).font(.caption).foregroundStyle(.secondary)
                    Text("任务日志无法确认属于当前登录账号，因此不会覆盖上方账户额度。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        HStack {
            Button("刷新额度") { store.refreshQuota(force: true) }.disabled(store.demo || store.quotaRefreshing)
            Spacer()
            Button("打开官方用量网页") { store.openUsagePage() }
        }
    }
}
