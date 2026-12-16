import SwiftUI

/// Live subagent / external-agent progress shown inside a task or delegate_agent card.
struct SubagentCardSection: View {
    let harness: Harness
    let toolUseID: String
    let running: Bool

    var body: some View {
        if let h = harness.subagent(forToolUse: toolUseID) {
            SubagentLiveView(handle: h)
        } else if running {
            // The handle is registered a moment after the card appears.
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                if let h = harness.subagent(forToolUse: toolUseID) {
                    SubagentLiveView(handle: h)
                }
            }
        }
    }
}

struct SubagentLiveView: View {
    @ObservedObject var handle: SubagentHandle
    @State private var showTranscript = false

    private var modeLabel: String {
        switch handle.mode {
        case "readonly": return "只读"
        case "write": return "可写"
        default: return "外部智能体"
        }
    }

    private var modelLabel: String {
        if handle.kind == .acp { return handle.model }
        return handle.model == "light" ? "轻量模型" : "主模型"
    }

    private var statusColor: Color {
        switch handle.status {
        case "running": return .blue
        case "completed": return .green
        case "cancelled": return .orange
        default: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(handle.name).font(.caption.monospaced().bold())
                tag(modeLabel)
                tag(modelLabel)
                if let p = handle.profile { tag("配置 \(p)") }
                if handle.kind == .builtin {
                    Text("第 \(handle.turn)\(handle.maxTurns > 0 ? "/\(handle.maxTurns)" : "") 轮 · \(handle.usage.total) tokens")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if handle.background { tag("后台") }
                Text(handle.statusLabel).font(.caption2.bold()).foregroundStyle(statusColor)
                Spacer()
                if handle.isRunning {
                    Button("取消") { handle.requestCancel() }
                        .controlSize(.small)
                }
                Button("查看完整记录") { showTranscript = true }
                    .controlSize(.small)
            }
            ForEach(handle.steps.suffix(6)) { step in
                HStack(spacing: 6) {
                    stepIcon(step.status).frame(width: 12)
                    Text(step.title).font(.caption.monospaced())
                    Text(step.detail).font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            if handle.steps.count > 6 {
                Text("……共 \(handle.steps.count) 步").font(.caption2).foregroundStyle(.secondary)
            }
            if handle.isRunning, !handle.liveText.isEmpty {
                Text(handle.liveText.suffix(240)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let wt = handle.worktree {
                Text("隔离工作树：\(wt.path)").font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.06)))
        .sheet(isPresented: $showTranscript) { SubagentTranscriptView(handle: handle) }
    }

    private func tag(_ s: String) -> some View {
        Text(s).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(0.15)))
    }

    @ViewBuilder private func stepIcon(_ status: String) -> some View {
        switch status {
        case "done": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.caption2)
        case "error": Image(systemName: "xmark.circle.fill").foregroundStyle(.red).font(.caption2)
        default: ProgressView().controlSize(.mini)
        }
    }
}

struct SubagentTranscriptView: View {
    @ObservedObject var handle: SubagentHandle
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(handle.name) · \(handle.title)").font(.headline).lineLimit(1)
                Spacer()
                Text(handle.statusLabel).foregroundStyle(.secondary)
                if handle.isRunning { Button("取消") { handle.requestCancel() } }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("agent_id：\(handle.id)\(handle.acpSessionID.map { "　session_id：\($0)" } ?? "")")
                .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let runner = handle.runner {
                        ForEach(Array(runner.messages.enumerated()), id: \.offset) { _, m in
                            messageRow(m)
                        }
                    } else {
                        ForEach(Array(handle.transcript.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.callout).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !handle.steps.isEmpty {
                            Text("工具调用").font(.caption.bold()).foregroundStyle(.secondary)
                            ForEach(handle.steps) { s in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("[\(s.status)] \(s.title) \(s.detail)").font(.caption.monospaced())
                                    if !s.output.isEmpty {
                                        Text(s.output.prefix(1500)).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    if let r = handle.result {
                        Divider()
                        Text("结果").font(.caption.bold()).foregroundStyle(.secondary)
                        Text(r).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .padding(16)
        .frame(minWidth: 640, minHeight: 480)
    }

    @ViewBuilder private func messageRow(_ m: ChatMessage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(m.role == .assistant ? "子智能体" : "输入").font(.caption.bold()).foregroundStyle(.secondary)
            ForEach(Array(m.blocks.enumerated()), id: \.offset) { _, b in
                switch b {
                case .text(let t):
                    if !t.isEmpty { Text(t.count > 6000 ? String(t.prefix(6000)) + "…" : t).font(.callout).textSelection(.enabled) }
                case .toolUse(_, let name, let input):
                    Text("→ \(name) \(input.jsonString().prefix(300))").font(.caption.monospaced())
                case .toolResult(_, let content, let isError):
                    Text(content.count > 2000 ? String(content.prefix(2000)) + "…" : content)
                        .font(.caption2.monospaced()).foregroundStyle(isError ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                default:
                    EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
