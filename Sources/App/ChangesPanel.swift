import AppKit
import SwiftUI

enum ChangesSubtab: String, CaseIterable, Identifiable {
    case session
    case checkpoints
    case git

    var id: String { rawValue }
    var title: String {
        switch self {
        case .session: return "本次改动"
        case .checkpoints: return "检查点"
        case .git: return "Git"
        }
    }
}

struct ChangesPanel: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("inspector.changes.subtab") private var subtabRaw: String = ChangesSubtab.session.rawValue

    private var subtab: Binding<ChangesSubtab> {
        Binding(
            get: { ChangesSubtab(rawValue: subtabRaw) ?? .session },
            set: { subtabRaw = $0.rawValue }
        )
    }

    var body: some View {
        let _ = model.stateVersion
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                PanelHeader(title: "变更与检查点", subtitle: "审阅本次会话改动 Diff、一键回滚快照或管理 Git 提交")
                Picker("", selection: subtab) {
                    ForEach(ChangesSubtab.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(12)

            Divider()

            switch subtab.wrappedValue {
            case .session:
                SessionChangesSection()
            case .checkpoints:
                CheckpointsTimelineSection()
            case .git:
                GitRepositorySection()
            }
        }
    }
}

// MARK: - Subtab 1: Session Net Changes & Diff Review

private struct SessionChangesSection: View {
    @EnvironmentObject var model: AppModel
    @State private var expandedPaths: Set<String> = []
    @State private var confirmRevertAll = false

    var body: some View {
        let _ = model.stateVersion
        let session = model.selectedSession
        let store = model.harness.checkpoints
        let items = store.sessionChanges(for: session?.id)
        let totalAdded = items.reduce(0) { $0 + $1.addedLines }
        let totalRemoved = items.reduce(0) { $0 + $1.removedLines }
        let busy = session?.isRunning == true

        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("共 \(items.count) 个文件")
                        .font(.subheadline.weight(.semibold))
                    if !items.isEmpty {
                        DiffStatLabel(added: totalAdded, removed: totalRemoved)
                    }
                    Spacer()
                    if !items.isEmpty {
                        Button(expandedPaths.count == items.count ? "全部收起" : "全部展开") {
                            if expandedPaths.count == items.count {
                                expandedPaths.removeAll()
                            } else {
                                expandedPaths = Set(items.map(\.absolutePath))
                            }
                        }
                        .controlSize(.small)
                        Button("全部还原…", role: .destructive) {
                            confirmRevertAll = true
                        }
                        .controlSize(.small)
                        .disabled(busy)
                    }
                }

                if items.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("当前会话暂无文件改动")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("智能体通过 write_file、edit_file 或 bash 修改的工作区文件会自动记录原始基线，并在此展示行级 Diff 与单文件还原按钮。")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 12)
                }

                ForEach(items) { item in
                    let isExpanded = expandedPaths.contains(item.absolutePath)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Button {
                                if isExpanded { expandedPaths.remove(item.absolutePath) }
                                else { expandedPaths.insert(item.absolutePath) }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 10)
                                    ChangeKindBadge(kind: item.kind, label: item.kind.badgeText)
                                    Text(item.relativePath)
                                        .font(.callout.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if item.touchCount > 1 {
                                        Text("×\(item.touchCount)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 4)
                                    DiffStatLabel(added: item.addedLines, removed: item.removedLines)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                revealFile(URL(fileURLWithPath: item.absolutePath))
                            } label: {
                                Image(systemName: "folder")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .help("在 Finder 中显示")

                            Button("还原") {
                                revertSingle(item, session: session, store: store)
                            }
                            .controlSize(.mini)
                            .disabled(busy)
                            .help("还原此文件到本会话修改前的状态（自动保存备份快照）")
                        }

                        if isExpanded {
                            UnifiedDiffView(diff: store.diff(for: item))
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                }
            }
            .padding(12)
        }
        .alert("还原当前会话的全部改动？", isPresented: $confirmRevertAll) {
            Button("取消", role: .cancel) {}
            Button("全部还原", role: .destructive) {
                do {
                    let count = try store.revertAllSessionFiles(for: session?.id)
                    session?.record.notices.append(ChatNotice(text: "已还原当前会话修改的 \(count) 个文件（可在「检查点」标签页恢复回滚前备份）"))
                    session?.save()
                    expandedPaths.removeAll()
                    model.bump()
                } catch {
                    model.lastError = error.localizedDescription
                }
            }
        } message: {
            Text("将把当前会话涉及的 \(items.count) 个文件恢复到修改前的状态。系统会自动生成一份「回滚前备份」检查点，以防误操作。")
        }
    }

    private func revertSingle(_ item: SessionFileDiffSummary, session: SessionController?, store: CheckpointStore) {
        do {
            _ = try store.revertSingleFile(item, sessionID: session?.id)
            session?.record.notices.append(ChatNotice(text: "已还原文件 \(item.relativePath)"))
            session?.save()
            expandedPaths.remove(item.absolutePath)
            model.bump()
        } catch {
            model.lastError = error.localizedDescription
        }
    }
}

// MARK: - Subtab 2: Checkpoints Timeline & 1-Click Rewind

private struct CheckpointsTimelineSection: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("checkpoints.rewindMessages") private var rewindMessages = false
    @State private var manualTitle = ""
    @State private var expandedIDs: Set<String> = []
    @State private var pendingRestore: CheckpointRecord?

    var body: some View {
        let _ = model.stateVersion
        let session = model.selectedSession
        let store = model.harness.checkpoints
        let records = store.list(for: session?.id)
        let busy = session?.isRunning == true

        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("自动记录工具改动检查点", isOn: Binding(
                    get: { model.config.settings.checkpointsEnabled },
                    set: { var s = model.config.settings; s.checkpointsEnabled = $0; model.updateSettings(s) }
                ))
                .font(.callout)

                Toggle("回滚检查点时同步回退对话消息到对应轮次", isOn: $rewindMessages)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    TextField("手动检查点备注（可选）", text: $manualTitle)
                        .textFieldStyle(.roundedBorder)
                    Button("创建快照") {
                        _ = store.createManualCheckpoint(
                            title: manualTitle,
                            sessionID: session?.id,
                            anchorMessageCount: session?.runner.messages.count
                        )
                        manualTitle = ""
                        model.bump()
                    }
                    .disabled(busy)
                }

                Divider()

                if records.isEmpty {
                    Text("暂无检查点。每次 write_file、edit_file 或修改文件的 bash 执行前都会自动保存快照，也可点击上方「创建快照」手动打点。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                }

                ForEach(records) { cp in
                    let isExpanded = expandedIDs.contains(cp.id)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: icon(for: cp))
                                .foregroundStyle(iconColor(for: cp))
                                .frame(width: 16)
                                .padding(.top, 2)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(cp.title)
                                        .font(.callout.weight(.semibold))
                                        .lineLimit(1)
                                    Text(cp.kind.label)
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(iconColor(for: cp).opacity(0.14)))
                                        .foregroundStyle(iconColor(for: cp))
                                }
                                HStack(spacing: 8) {
                                    Text(cp.createdAt, format: .dateTime.month().day().hour().minute().second())
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    if !cp.changes.isEmpty {
                                        Text("\(cp.changes.count) 个文件")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        if cp.kind == .tool {
                                            DiffStatLabel(added: cp.totalAddedLines, removed: cp.totalRemovedLines)
                                        }
                                    } else if let tree = cp.workspaceSnapshot {
                                        Text("已快照 \(tree.count) 个工作区文件")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }

                            Spacer(minLength: 4)

                            if cp.kind == .autoBackup {
                                Button("恢复备份") {
                                    performRestore(cp, session: session, store: store)
                                }
                                .controlSize(.small)
                                .disabled(busy)
                            } else {
                                Button(cp.kind == .manual ? "恢复到此快照…" : "回滚到此步前…") {
                                    pendingRestore = cp
                                }
                                .controlSize(.small)
                                .disabled(busy)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard !cp.changes.isEmpty else { return }
                            if isExpanded { expandedIDs.remove(cp.id) }
                            else { expandedIDs.insert(cp.id) }
                        }

                        if isExpanded && !cp.changes.isEmpty {
                            let diffs = store.diffs(for: cp)
                            ForEach(diffs) { d in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        ChangeKindBadge(kind: d.kind, label: d.kind.badgeText)
                                        Text(d.path)
                                            .font(.caption.monospaced())
                                            .lineLimit(1)
                                        Spacer()
                                        DiffStatLabel(added: d.addedLines, removed: d.removedLines)
                                    }
                                    if cp.kind == .tool {
                                        UnifiedDiffView(diff: d)
                                    }
                                }
                                .padding(.top, 4)
                            }
                        }
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                }
            }
            .padding(12)
        }
        .alert(
            pendingRestore?.kind == .manual ? "恢复到该手动快照？" : "回滚到此检查点之前？",
            isPresented: Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } })
        ) {
            Button("取消", role: .cancel) { pendingRestore = nil }
            Button("确认回滚", role: .destructive) {
                if let target = pendingRestore {
                    pendingRestore = nil
                    performRestore(target, session: session, store: store)
                }
            }
        } message: {
            if let target = pendingRestore {
                let msgExtra = (rewindMessages && target.anchorMessageCount != nil)
                    ? "同时会将当前会话消息截断到该步所在轮次之前。"
                    : "当前对话消息将保留不变。"
                Text("将回退「\(target.title)」及之后的文件改动（回滚前会自动保存一份备份快照）。\(msgExtra)")
            }
        }
    }

    private func performRestore(_ cp: CheckpointRecord, session: SessionController?, store: CheckpointStore) {
        do {
            if let session {
                _ = try session.rewindCheckpoint(cp.id, rewindMessages: rewindMessages && cp.kind != .autoBackup)
            } else {
                _ = try store.restore(checkpointID: cp.id, createBackup: cp.kind != .autoBackup)
                model.bump()
            }
        } catch {
            model.lastError = error.localizedDescription
        }
    }

    private func icon(for cp: CheckpointRecord) -> String {
        switch cp.kind {
        case .manual: return "bookmark.fill"
        case .autoBackup: return "arrow.uturn.backward.circle.fill"
        case .tool:
            return cp.toolName == "bash" ? "terminal" : "square.and.pencil"
        }
    }

    private func iconColor(for cp: CheckpointRecord) -> Color {
        switch cp.kind {
        case .manual: return .purple
        case .autoBackup: return .orange
        case .tool: return .accentColor
        }
    }
}

// MARK: - Subtab 3: Git Status, Diff Review, Stage & Commit

private struct GitRepositorySection: View {
    @EnvironmentObject var model: AppModel
    @State private var status = GitWorkspaceStatus()
    @State private var loading = false
    @State private var actionBusy = false
    @State private var commitMessage = ""
    @State private var bannerMessage: String?
    @State private var bannerIsError = false
    @State private var expandedFileIDs: Set<String> = []
    @State private var fileDiffs: [String: FileUnifiedDiff] = [:]
    @State private var expandedCommitHash: String?
    @State private var commitDiffs: [String: [FileUnifiedDiff]] = [:]
    @State private var pendingDiscard: GitFileItem?

    private var workspaceURL: URL { model.harness.workspace }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !status.isRepo && !loading {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("当前工作区尚未初始化 Git 仓库")
                            .font(.callout.weight(.semibold))
                        Text("你仍然可以在「本次改动」和「检查点」标签页查看所有文件 Diff 并一键回滚；若需要分支、暂存与提交管理，可在此初始化 Git 仓库。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("初始化 Git 仓库 (git init)") {
                                runAction {
                                    switch await GitRepositoryService.initRepository(in: workspaceURL) {
                                    case .success:
                                        setBanner("已初始化 Git 仓库", isError: false)
                                    case .failure(let err):
                                        setBanner(err.localizedDescription, isError: true)
                                    }
                                }
                            }
                            .disabled(actionBusy)
                            Button("刷新") { Task { await refresh() } }
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
                } else {
                    gitHeaderBar
                    commitComposer
                    if let bannerMessage {
                        HStack(spacing: 6) {
                            Image(systemName: bannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            Text(bannerMessage)
                                .font(.caption)
                                .textSelection(.enabled)
                            Spacer()
                            Button { self.bannerMessage = nil } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                        }
                        .foregroundStyle(bannerIsError ? Color.red : Color.green)
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 7).fill((bannerIsError ? Color.red : Color.green).opacity(0.1)))
                    }

                    if status.staged.isEmpty && status.unstaged.isEmpty && !loading {
                        Text("工作树干净，没有未提交的更改")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                    }

                    if !status.staged.isEmpty {
                        gitSectionHeader(title: "已暂存的更改 (\(status.staged.count))", actionTitle: "全部取消暂存") {
                            runAction {
                                _ = await GitRepositoryService.unstageAll(in: workspaceURL)
                            }
                        }
                        ForEach(status.staged) { item in
                            gitFileCard(item)
                        }
                    }

                    if !status.unstaged.isEmpty {
                        gitSectionHeader(title: "未暂存的更改 (\(status.unstaged.count))", actionTitle: "全部暂存") {
                            runAction {
                                _ = await GitRepositoryService.stageAll(in: workspaceURL)
                            }
                        }
                        ForEach(status.unstaged) { item in
                            gitFileCard(item)
                        }
                    }

                    if !status.recentCommits.isEmpty {
                        Divider()
                        DisclosureGroup("最近提交（\(status.recentCommits.count)）") {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(status.recentCommits) { c in
                                    commitRow(c)
                                }
                            }
                            .padding(.top, 6)
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                }
            }
            .padding(12)
        }
        .task(id: "\(model.config.workspacePath):\(model.stateVersion)") {
            await refresh()
        }
        .alert(
            "放弃文件改动？",
            isPresented: Binding(get: { pendingDiscard != nil }, set: { if !$0 { pendingDiscard = nil } })
        ) {
            Button("取消", role: .cancel) { pendingDiscard = nil }
            Button("放弃改动", role: .destructive) {
                if let item = pendingDiscard {
                    pendingDiscard = nil
                    runAction {
                        let res = await GitRepositoryService.discard(
                            item: item,
                            in: workspaceURL,
                            checkpointStore: model.harness.checkpoints,
                            sessionID: model.selectedSession?.id
                        )
                        if case .failure(let err) = res {
                            setBanner(err.localizedDescription, isError: true)
                        } else {
                            setBanner("已放弃 \(item.path) 的改动（已自动保存检查点备份）", isError: false)
                            model.bump()
                        }
                    }
                }
            }
        } message: {
            if let item = pendingDiscard {
                Text("将丢弃「\(item.path)」尚未暂存的本地修改。系统会自动在检查点中保存一份备份以防误删。")
            }
        }
    }

    private var gitHeaderBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.caption.weight(.semibold))
                Text(status.branch.isEmpty ? "HEAD" : status.branch)
                    .font(.callout.monospaced().weight(.semibold))
                    .lineLimit(1)
                if status.ahead > 0 || status.behind > 0 {
                    Text("↑\(status.ahead) ↓\(status.behind)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.accentColor.opacity(0.14)))

            if loading || actionBusy {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button {
                Task { await refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .controlSize(.small)
            .help("刷新 Git 状态")

            if status.upstream != nil {
                Button("拉取") {
                    runAction {
                        switch await GitRepositoryService.pull(in: workspaceURL) {
                        case .success(let msg):
                            setBanner(msg.isEmpty ? "已拉取最新提交" : msg, isError: false)
                        case .failure(let err):
                            setBanner(err.localizedDescription, isError: true)
                        }
                    }
                }
                .controlSize(.small)
                .disabled(actionBusy)
            }

            Button("推送") {
                runAction {
                    switch await GitRepositoryService.push(in: workspaceURL) {
                    case .success(let msg):
                        setBanner(msg.isEmpty ? "推送成功" : msg, isError: false)
                    case .failure(let err):
                        setBanner(err.localizedDescription, isError: true)
                    }
                }
            }
            .controlSize(.small)
            .disabled(actionBusy)
        }
    }

    private var commitComposer: some View {
        let trimmed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasStaged = !status.staged.isEmpty
        let hasUnstaged = !status.unstaged.isEmpty
        let buttonTitle: String = {
            if hasStaged { return "提交已暂存 (\(status.staged.count))" }
            if hasUnstaged { return "暂存全部并提交 (\(status.unstaged.count))" }
            return "提交"
        }()

        return VStack(alignment: .leading, spacing: 6) {
            TextField("提交说明（Commit Message）", text: $commitMessage)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(buttonTitle) {
                    let msg = trimmed
                    runAction {
                        switch await GitRepositoryService.commit(message: msg, stageAllIfEmpty: !hasStaged, in: workspaceURL) {
                        case .success(let summary):
                            commitMessage = ""
                            setBanner(summary, isError: false)
                        case .failure(let err):
                            setBanner(err.localizedDescription, isError: true)
                        }
                    }
                }
                .controlSize(.small)
                .disabled(actionBusy || trimmed.isEmpty || (!hasStaged && !hasUnstaged))
            }
        }
    }

    private func gitSectionHeader(title: String, actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Button(actionTitle, action: action)
                .font(.caption)
                .buttonStyle(.borderless)
                .disabled(actionBusy)
        }
    }

    @ViewBuilder
    private func gitFileCard(_ item: GitFileItem) -> some View {
        let isExpanded = expandedFileIDs.contains(item.id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    toggleFileDiff(item)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)
                        ChangeKindBadge(kind: item.kind, label: item.badgeLabel)
                        Text(item.path)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if item.addedLines > 0 || item.removedLines > 0 {
                            DiffStatLabel(added: item.addedLines, removed: item.removedLines)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if item.staged {
                    Button {
                        runAction { _ = await GitRepositoryService.unstage(paths: [item.path], in: workspaceURL) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(actionBusy)
                    .help("取消暂存")
                } else {
                    Button {
                        runAction { _ = await GitRepositoryService.stage(paths: [item.path], in: workspaceURL) }
                    } label: {
                        Image(systemName: "plus.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(actionBusy)
                    .help("暂存此文件")

                    Button {
                        pendingDiscard = item
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .buttonStyle(.borderless)
                    .disabled(actionBusy)
                    .help("放弃未暂存的修改")
                }
            }

            if isExpanded {
                if let diff = fileDiffs[item.id] {
                    UnifiedDiffView(diff: diff)
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("正在加载 Diff…").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.07)))
    }

    @ViewBuilder
    private func commitRow(_ c: GitCommitItem) -> some View {
        let expanded = expandedCommitHash == c.hash
        VStack(alignment: .leading, spacing: 5) {
            Button {
                if expanded {
                    expandedCommitHash = nil
                } else {
                    expandedCommitHash = c.hash
                    if commitDiffs[c.hash] == nil {
                        let ws = workspaceURL
                        Task {
                            let diffs = await GitRepositoryService.commitDiff(hash: c.hash, in: ws)
                            commitDiffs[c.hash] = diffs
                        }
                    }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(c.shortHash)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(c.subject)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(c.relativeDate)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                if let diffs = commitDiffs[c.hash] {
                    if diffs.isEmpty {
                        Text("无文件差异").font(.caption2).foregroundStyle(.secondary)
                    }
                    ForEach(diffs) { d in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                ChangeKindBadge(kind: d.kind, label: d.kind.shortCode)
                                Text(d.path).font(.caption.monospaced()).lineLimit(1)
                                Spacer()
                                DiffStatLabel(added: d.addedLines, removed: d.removedLines)
                            }
                            UnifiedDiffView(diff: d)
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.05)))
    }

    private func toggleFileDiff(_ item: GitFileItem) {
        if expandedFileIDs.contains(item.id) {
            expandedFileIDs.remove(item.id)
            return
        }
        expandedFileIDs.insert(item.id)
        let ws = workspaceURL
        Task {
            let d = await GitRepositoryService.diff(for: item, in: ws)
            fileDiffs[item.id] = d
        }
    }

    private func runAction(_ work: @escaping () async -> Void) {
        actionBusy = true
        Task {
            await work()
            await refresh()
            actionBusy = false
        }
    }

    private func refresh() async {
        loading = true
        let next = await GitRepositoryService.status(in: workspaceURL)
        status = next
        fileDiffs.removeAll()
        for id in expandedFileIDs {
            if let item = (next.staged + next.unstaged).first(where: { $0.id == id }) {
                fileDiffs[id] = await GitRepositoryService.diff(for: item, in: workspaceURL)
            }
        }
        loading = false
    }

    private func setBanner(_ text: String, isError: Bool) {
        bannerMessage = text
        bannerIsError = isError
    }
}

// MARK: - Reusable Diff & Status Components

struct ChangeKindBadge: View {
    let kind: FileChangeKind
    let label: String

    private var color: Color {
        switch kind {
        case .added: return .green
        case .modified: return .blue
        case .deleted: return .red
        case .renamed: return .orange
        }
    }

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.14)))
    }
}

struct DiffStatLabel: View {
    let added: Int
    let removed: Int

    var body: some View {
        HStack(spacing: 4) {
            if added > 0 || removed == 0 {
                Text("+\(added)")
                    .foregroundStyle(.green)
            }
            if removed > 0 || added == 0 {
                Text("-\(removed)")
                    .foregroundStyle(.red)
            }
        }
        .font(.caption2.monospaced().weight(.semibold))
    }
}

struct UnifiedDiffView: View {
    let diff: FileUnifiedDiff

    var body: some View {
        if diff.isBinary {
            Text("二进制文件已变更")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(6)
        } else if diff.hunks.isEmpty {
            Text("无文本行差异")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(6)
        } else {
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(diff.hunks) { hunk in
                        Text(hunk.header)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.accentColor.opacity(0.08))

                        ForEach(hunk.lines) { line in
                            HStack(alignment: .top, spacing: 6) {
                                Text(line.oldLine.map(String.init) ?? "")
                                    .frame(width: 30, alignment: .trailing)
                                    .foregroundStyle(.tertiary)
                                Text(line.newLine.map(String.init) ?? "")
                                    .frame(width: 30, alignment: .trailing)
                                    .foregroundStyle(.tertiary)
                                Text(prefixChar(line.kind))
                                    .foregroundStyle(prefixColor(line.kind))
                                Text(line.text.isEmpty ? " " : line.text)
                                    .foregroundStyle(textColor(line.kind))
                                    .textSelection(.enabled)
                            }
                            .font(.system(size: 11.5, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(rowBackground(line.kind))
                        }
                    }
                    if diff.truncated {
                        Text("… 差异较大，后续行已省略")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(6)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor).opacity(0.65)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.18)))
        }
    }

    private func prefixChar(_ k: DiffLineKind) -> String {
        switch k {
        case .added: return "+"
        case .removed: return "-"
        case .context: return " "
        }
    }

    private func prefixColor(_ k: DiffLineKind) -> Color {
        switch k {
        case .added: return .green
        case .removed: return .red
        case .context: return .secondary
        }
    }

    private func textColor(_ k: DiffLineKind) -> Color {
        switch k {
        case .added: return .primary
        case .removed: return .primary.opacity(0.88)
        case .context: return .primary.opacity(0.78)
        }
    }

    private func rowBackground(_ k: DiffLineKind) -> Color {
        switch k {
        case .added: return Color.green.opacity(0.13)
        case .removed: return Color.red.opacity(0.13)
        case .context: return Color.clear
        }
    }
}

private func revealFile(_ url: URL) {
    if FileManager.default.fileExists(atPath: url.path) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    } else {
        NSWorkspace.shared.open(url.deletingLastPathComponent())
    }
}
