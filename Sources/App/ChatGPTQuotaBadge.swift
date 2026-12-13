import SwiftUI

private extension ChatGPTQuota {
    var warningColor: Color {
        switch 100 - used {
        case ...0: return .red
        case ..<10: return .orange
        case ..<50: return .yellow
        default: return .green
        }
    }

    var remainingPercent: String { (100 - used).formatted(.number.precision(.fractionLength(0...1))) + "%" }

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
            let title = minutes == 300 ? "上弧 · 5 小时" : "下弧 · 每周"
            guard let item = value(minutes, at: date) else { return title + "：暂无数据" }
            return title + "：剩余 \(item.remainingPercent)，\(item.countdown(date))"
        }.joined(separator: "\n")
    }

    private func segment(_ item: ChatGPTQuota?, start: CGFloat, length: CGFloat) -> some View {
        let style = StrokeStyle(lineWidth: 3, lineCap: .round)
        return ZStack {
            Circle().trim(from: start, to: start + length)
                .stroke(Color.gray.opacity(item == nil ? 0.3 : 1), style: style)
            if let item {
                // Split used capacity equally between both ends. At zero, show a full red alert.
                let inset: CGFloat = item.used >= 100 ? 0 : length * item.used / 200
                Circle().trim(from: start + inset, to: start + length - inset)
                    .stroke(item.warningColor, style: style)
            }
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Button { showing.toggle() } label: {
                ZStack {
                    // Leave room for the rounded caps at both boundaries.
                    segment(value(300, at: context.date), start: 0.035, length: 2.0 / 3 - 0.07)
                    segment(value(10080, at: context.date), start: 2.0 / 3 + 0.035, length: 1.0 / 3 - 0.07)
                }
                .frame(width: 23, height: 23)
                .rotationEffect(.degrees(150))
                .frame(width: 32, height: 32)
                .background(Color.primary.opacity(hovered ? 0.08 : 0), in: Circle())
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .help(summary(context.date))
            .accessibilityLabel("Codex 额度")
            .accessibilityValue(summary(context.date))
        }
        .onChange(of: showing) { _, open in
            if open { Task { await store.refresh(id) } }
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
                Text("Codex 额度").font(.headline)
                Spacer()
                if store.loading.contains(id) {
                    ProgressView().controlSize(.small)
                } else {
                    Button { Task { await store.refresh(id, manual: true) } } label: {
                        Image(systemName: "arrow.clockwise")
                    }.buttonStyle(.plain).help("尝试刷新额度")
                }
            }
            row("5 小时 · 上弧", value(300, at: now), now)
            row("每周 · 下弧", value(10080, at: now), now)
            Divider()
            if !ChatGPTAuthManager.shared.isSignedIn(id) {
                Text("请先在模型设置中登录 ChatGPT。")
            } else if ChatGPTAuthManager.shared.credential(for: id)?.planUsageEnabled != true {
                Text("请先授权使用 ChatGPT 套餐。")
            } else if let message = store.message[id] {
                Text(message).fixedSize(horizontal: false, vertical: true)
            } else if value(300, at: now) == nil && value(10080, at: now) == nil {
                Text("正在读取本机 Codex 额度…")
            }
            Link("在 ChatGPT 中管理用量 ↗", destination: ChatGPTOAuth.usageSettingsURL)
        }
        .font(.callout).padding(16).frame(width: 310)
    }

    private func row(_ title: String, _ item: ChatGPTQuota?, _ now: Date) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle().fill(item?.warningColor ?? .gray.opacity(0.3)).frame(width: 8, height: 8)
                Text(title).fontWeight(.medium)
                Spacer()
                Text(item.map { "剩余 \($0.remainingPercent) · 已用 \($0.percent)" } ?? "暂无数据").monospacedDigit()
            }
            if let item {
                ProgressView(value: 100 - item.used, total: 100).tint(item.warningColor)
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
