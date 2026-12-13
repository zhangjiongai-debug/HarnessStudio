import SwiftUI

private extension ChatGPTQuota {
    var tint: Color {
        switch used {
        case 95...: return .red
        case 80...: return .orange
        case 60...: return .yellow
        default: return .green
        }
    }

    var percent: String { used.formatted(.number.precision(.fractionLength(0...1))) + "%" }

    func countdown(_ now: Date) -> String {
        guard let reset else { return "未提供重置时间" }
        let minutes = max(1, Int(ceil(reset.timeIntervalSince(now) / 60)))
        let days = minutes / 1440, hours = minutes / 60 % 24
        return (days > 0 ? "\(days)天 " : "") + (hours > 0 ? "\(hours)小时 " : "") + "\(minutes % 60)分钟后重置"
    }
}

struct ChatGPTQuotaBadge: View {
    let id: UUID
    @ObservedObject private var store = ChatGPTQuotaStore.shared
    @State private var showing = false
    @State private var hovered = false

    private func value(_ minutes: Int, at date: Date) -> ChatGPTQuota? {
        guard let item = store.values[id]?[minutes], item.valid(at: date) else { return nil }
        return item
    }

    private func summary(_ date: Date) -> String {
        [300, 10080].map { minutes in
            let title = minutes == 300 ? "外环 · 5 小时" : "内环 · 每周"
            guard let item = value(minutes, at: date) else { return title + "：暂无数据" }
            return title + "：已用 \(item.percent)，\(item.countdown(date))"
        }.joined(separator: "\n")
    }

    private func ring(_ item: ChatGPTQuota?, size: CGFloat) -> some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(item == nil ? 0.55 : 0.2),
                            style: StrokeStyle(lineWidth: 2.2, lineCap: .round, dash: item == nil ? [size * 0.62, size * 0.165] : []))
            if let item, item.used > 0 {
                Circle().trim(from: 0, to: item.used / 100)
                    .stroke(item.tint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }.frame(width: size, height: size)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Button { showing.toggle() } label: {
                ZStack {
                    ring(value(300, at: context.date), size: 22)
                    ring(value(10080, at: context.date), size: 14)
                    RoundedRectangle(cornerRadius: 1.3).fill(.secondary)
                        .frame(width: 5, height: 5).rotationEffect(.degrees(45))
                }
                .frame(width: 32, height: 32)
                .background(Color.primary.opacity(hovered ? 0.08 : 0), in: Circle())
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .help(summary(context.date))
            .accessibilityLabel("ChatGPT 套餐用量")
            .accessibilityValue(summary(context.date))
        }
        .popover(isPresented: $showing, arrowEdge: .top) {
            TimelineView(.periodic(from: .now, by: 10)) { context in
                details(context.date)
            }
        }
        .task(id: id) {
            while !Task.isCancelled {
                await store.refresh(id)
                do { try await Task.sleep(for: .seconds(300)) } catch { break }
            }
        }
    }

    private func details(_ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("ChatGPT 套餐用量").font(.headline)
                Spacer()
                if store.loading.contains(id) {
                    ProgressView().controlSize(.small)
                } else {
                    Button { Task { await store.refresh(id, manual: true) } } label: {
                        Image(systemName: "arrow.clockwise")
                    }.buttonStyle(.plain).help("尝试刷新额度")
                }
            }
            row("5 小时 · 外环", value(300, at: now), now)
            row("每周 · 内环", value(10080, at: now), now)
            Divider()
            if !ChatGPTAuthManager.shared.isSignedIn(id) {
                Text("请先在模型设置中登录 ChatGPT。")
            } else if let message = store.message[id] {
                Text(message).fixedSize(horizontal: false, vertical: true)
            } else if value(300, at: now) == nil && value(10080, at: now) == nil {
                Text("等待 ChatGPT 返回额度信息。")
            }
            Link("在 ChatGPT 中管理用量 ↗", destination: ChatGPTOAuth.usageSettingsURL)
        }
        .font(.callout).padding(16).frame(width: 310)
    }

    private func row(_ title: String, _ item: ChatGPTQuota?, _ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).fontWeight(.medium)
                Spacer()
                Text(item.map { "已用 \($0.percent)" } ?? "暂无数据").monospacedDigit()
            }
            if let item {
                ProgressView(value: item.used, total: 100).tint(item.tint)
                HStack {
                    Text(item.countdown(now))
                    Spacer()
                    if let reset = item.reset {
                        Text(reset, format: .dateTime.month().day().hour().minute())
                    }
                }.font(.caption).foregroundStyle(.secondary)
                Text("更新于 \(item.received.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}
