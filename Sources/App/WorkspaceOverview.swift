import SwiftUI

struct WorkspaceOverview: View {
    @EnvironmentObject private var model: AppModel
    @State private var page: InspectorTab?
    @State private var workflowName: String?

    var body: some View {
        let path = model.config.workspacePath
        let name = URL(fileURLWithPath: path).lastPathComponent
        VStack(alignment: .leading, spacing: 0) {
            Button {
                page = nil
                workflowName = nil
            } label: {
                Label(name, systemImage: page == nil ? "folder" : "chevron.left")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.plain).disabled(page == nil).help(page == nil ? path : "返回工作区")
            .padding(14)
            Divider()
            switch page {
            case .team: TeamPanel()
            case .tasks: TaskGraphPanel()
            case .schedule: SchedulePanel()
            case .activity: ActivityPanel()
            case .background: BackgroundPanel()
            case .changes: ChangesPanel()
            case .memory: MemoryPanel()
            case .skills: SkillsPanel()
            case .workflow: WorkflowPanel(workflowName: workflowName)
            default: overview
            }
        }
    }

    private var overview: some View {
        let h = model.harness
        let memory = h.memory
        let workflows = h.workflows.definitions
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())]) {
                    ForEach(InspectorTab.workspaceShortcuts) { tab in
                        Button { page = tab } label: {
                            HStack {
                                Label(tab.title, systemImage: tab.icon)
                                if tab == .team, model.pendingPlanCount > 0 {
                                    Text(String(model.pendingPlanCount)).font(.caption.bold())
                                        .foregroundStyle(.white).padding(.horizontal, 6)
                                        .padding(.vertical, 1).background(.orange, in: Capsule())
                                }
                            }.frame(maxWidth: .infinity)
                        }
                    }
                }.buttonStyle(.bordered)
                Divider()
                RecentResources(tab: .memory, rows: memory.list().map {
                    ResourceRow(name: $0.name, summary: $0.description, content: $0.body,
                                file: memory.directory.appendingPathComponent($0.filename))
                }) { page = .memory }
                Divider()
                RecentResources(tab: .skills, rows: h.skills.all.map {
                    ResourceRow(name: $0.name, summary: $0.description, content: $0.content,
                                file: URL(fileURLWithPath: $0.path))
                }) { page = .skills }
                Divider()
                WorkspaceMCPSection()
                Divider()
                HStack {
                    Label("工作流", systemImage: InspectorTab.workflow.icon).font(.headline)
                    Spacer()
                    Button("管理") { page = .workflow }.buttonStyle(.link)
                }
                if workflows.isEmpty { Text("暂无工作流").font(.caption).foregroundStyle(.secondary) }
                ForEach(workflows) { definition in
                    Button {
                        workflowName = definition.name
                        page = .workflow
                    } label: {
                        HStack {
                            Text(definition.name).lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help(definition.description)
                }
            }.padding(14)
        }
    }
}

private struct ResourceRow: Identifiable {
    let name: String
    let summary: String
    let content: String
    let file: URL
    var id: URL { file }
}

private struct RecentResources: View {
    let tab: InspectorTab
    let rows: [ResourceRow]
    let manage: () -> Void
    @State private var expanded = true
    @State private var showAll = false

    private var recent: [ResourceRow] {
        var dated: [(row: ResourceRow, date: Date)] = rows.map { row in
            let values = try? row.file.resourceValues(forKeys: [.contentModificationDateKey])
            return (row, values?.contentModificationDate ?? Date.distantPast)
        }
        dated.sort { a, b in
            if a.date == b.date { return a.row.file.path < b.row.file.path }
            return a.date > b.date
        }
        return dated.map { $0.row }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    expanded.toggle()
                    if !expanded { showAll = false }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption).frame(width: 12)
                        Text(tab.title).font(.headline)
                        Text(String(rows.count)).foregroundStyle(.secondary)
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Button("管理", action: manage).buttonStyle(.link)
            }
            if expanded {
                if rows.isEmpty { Text("暂无\(tab.title)").font(.callout).foregroundStyle(.secondary) }
                ForEach(recent.prefix(showAll ? rows.count : 5)) { row in
                    DisclosureGroup {
                        Text(row.content).font(.callout).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
                    } label: {
                        Text(row.name).lineLimit(1).help(row.summary)
                    }
                }
                if rows.count > 5 {
                    Button(showAll ? "收起" : "…") { showAll.toggle() }
                        .buttonStyle(.link).help(showAll ? "只显示最近 5 条" : "展开全部\(tab.title)")
                }
            }
        }
    }
}
