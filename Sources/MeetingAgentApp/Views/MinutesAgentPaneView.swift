import MeetingAgentCore
import SwiftUI

struct MinutesAgentPaneView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    let record: MeetingRecord

    enum MarkdownPreviewMode: String, CaseIterable, Identifiable {
        case formatted = "排版预览"
        case sourceEdit = "源码微调"

        var id: String { rawValue }
    }

    // Structured Minutes Inline Editing State
    @State private var isEditingSummary: Bool = false
    @State private var summaryDraft: String = ""

    @State private var hoveredDecisionID: UUID?
    @State private var newDecisionSummary: String = ""
    @State private var newDecisionRationale: String = ""

    @State private var hoveredActionItemID: UUID?
    @State private var editingActionItemID: UUID?
    @State private var editActionTitle: String = ""
    @State private var editActionOwner: String = ""
    @State private var editActionDue: String = ""

    @State private var newActionTitle: String = ""
    @State private var newActionOwner: String = "ME"
    @State private var newActionDue: String = ""

    // Markdown Preview & Override State
    @State private var markdownMode: MarkdownPreviewMode = .formatted
    @State private var markdownSourceDraft: String = ""
    @State private var isMarkdownDraftDirty: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            topInspectorBar
            Divider()

            switch viewModel.inspectorTab {
            case .minutes:
                structuredMinutesView
            case .markdown:
                markdownPreviewView
            case .agentChat:
                agentChatView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            resetTransientStateForRecord()
        }
        .onChange(of: record.id) { _, _ in
            resetTransientStateForRecord()
        }
    }

    // MARK: - Top Tab & Action Bar

    private var topInspectorBar: some View {
        HStack(spacing: 10) {
            Picker("", selection: $viewModel.inspectorTab) {
                ForEach(InspectorPaneTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)

            Spacer()

            if viewModel.isBusy {
                Button("取消") {
                    viewModel.cancelActiveTask()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                viewModel.triggerGenerateMinutes()
            } label: {
                Label(record.minutes == nil ? "生成纪要" : "重新生成", systemImage: "sparkles")
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.isBusy || record.segments.isEmpty)
            .help("使用离线大模型生成结构化纪要 (⌘G)")

            Button {
                viewModel.exportMarkdownToDefaultDirectory(for: record)
            } label: {
                Label("一键导出 .md", systemImage: "square.and.arrow.up")
            }
            .disabled(viewModel.isBusy)
            .help("导出 Markdown 到默认归档目录 (⌘E)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: - Structured Minutes Tab

    private var structuredMinutesView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if viewModel.isBusy && !viewModel.streamingMinutesPreview.isEmpty {
                    GroupBox("离线大模型实时生成中...") {
                        Text(viewModel.streamingMinutesPreview)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                    }
                } else if let minutes = record.minutes {
                    summaryCard(minutes)
                    decisionsCard(minutes)
                    actionItemsCard(minutes)

                    if !minutes.topics.isEmpty {
                        topicsCard(minutes)
                    }

                    if !record.toolProposals.isEmpty {
                        proposalsCard
                    }
                } else {
                    ContentUnavailableView(
                        "尚未生成会议纪要",
                        systemImage: "sparkles",
                        description: Text("点击右上角「生成纪要」(⌘G)，由本地或 API 大模型自动提炼结论、决策与行动项，并生成标准 Markdown。")
                    )
                    .padding(.top, 40)

                    if !record.toolProposals.isEmpty {
                        proposalsCard
                    }
                }
            }
            .padding(14)
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func summaryCard(_ minutes: MeetingMinutes) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("一句话结论", systemImage: "bolt.fill")
                        .font(.headline)
                    Spacer()
                    if !minutes.modelUsed.isEmpty {
                        Text(minutes.modelUsed)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        if isEditingSummary {
                            isEditingSummary = false
                        } else {
                            summaryDraft = minutes.oneLineSummary
                            isEditingSummary = true
                        }
                    } label: {
                        Image(systemName: "pencil")
                            .font(.caption)
                            .foregroundStyle(isEditingSummary ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("原地编辑一句话结论")
                }

                if isEditingSummary {
                    TextField("输入会议核心结论...", text: $summaryDraft, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...5)
                        .onSubmit {
                            saveSummaryEdit()
                        }

                    HStack(spacing: 6) {
                        Spacer()
                        Button("取消") {
                            isEditingSummary = false
                        }
                        .controlSize(.small)

                        Button("保存") {
                            saveSummaryEdit()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else {
                    Text(minutes.oneLineSummary.isEmpty ? "（点击右上角铅笔补充一句话结论）" : minutes.oneLineSummary)
                        .font(.body)
                        .foregroundStyle(minutes.oneLineSummary.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onTapGesture(count: 2) {
                            summaryDraft = minutes.oneLineSummary
                            isEditingSummary = true
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private func decisionsCard(_ minutes: MeetingMinutes) -> some View {
        GroupBox("核心决策 (\(minutes.decisions.count))") {
            VStack(alignment: .leading, spacing: 8) {
                if minutes.decisions.isEmpty {
                    Text("暂无核心决策记录，可在下方直接补充。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(minutes.decisions) { decision in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(decision.summary)
                                    .font(.body)
                                    .textSelection(.enabled)
                                if let rationale = decision.rationale, !rationale.isEmpty {
                                    Text("依据：\(rationale)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if hoveredDecisionID == decision.id {
                                Button {
                                    viewModel.deleteDecision(decisionID: decision.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .foregroundStyle(.red.opacity(0.85))
                                }
                                .buttonStyle(.plain)
                                .help("删除该条决策")
                            }
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, 6)
                        .background(
                            hoveredDecisionID == decision.id
                                ? Color.secondary.opacity(0.08)
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .onHover { hovering in
                            if hovering {
                                hoveredDecisionID = decision.id
                            } else if hoveredDecisionID == decision.id {
                                hoveredDecisionID = nil
                            }
                        }
                    }
                }

                Divider()
                    .padding(.vertical, 2)

                // + 添加决策输入行
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("添加新决策结论...", text: $newDecisionSummary)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit { submitNewDecision() }
                    TextField("决策依据（可选）", text: $newDecisionRationale)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .frame(maxWidth: 160)
                        .onSubmit { submitNewDecision() }
                    Button("添加决策") {
                        submitNewDecision()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(newDecisionSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private func actionItemsCard(_ minutes: MeetingMinutes) -> some View {
        GroupBox("行动项 Action Items (\(minutes.actionItems.count))") {
            VStack(alignment: .leading, spacing: 8) {
                if minutes.actionItems.isEmpty {
                    Text("暂无行动项，可在下方新增待办事项与负责人。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(minutes.actionItems) { item in
                        actionItemRow(item)
                    }
                }

                Divider()
                    .padding(.vertical, 2)

                // + 新增行动项快捷输入行
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("新增行动项内容...", text: $newActionTitle)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .onSubmit { submitNewActionItem() }
                    TextField("负责人", text: $newActionOwner)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .frame(width: 82)
                        .onSubmit { submitNewActionItem() }
                    TextField("截止日期", text: $newActionDue)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .frame(width: 96)
                        .onSubmit { submitNewActionItem() }
                    Button("+ 新增行动项") {
                        submitNewActionItem()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(newActionTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private func actionItemRow(_ item: ActionItem) -> some View {
        let isEditing = editingActionItemID == item.id
        let isHovered = hoveredActionItemID == item.id

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Button {
                    viewModel.toggleActionItemCompletion(item.id)
                } label: {
                    Image(systemName: item.isCompleted ? "checkmark.square.fill" : "square")
                        .foregroundStyle(item.isCompleted ? .green : .secondary)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .strikethrough(item.isCompleted)
                        .foregroundStyle(item.isCompleted ? .secondary : .primary)
                    HStack(spacing: 8) {
                        Text("@\(record.resolvedSpeakerName(for: item.owner))")
                            .font(.caption.bold())
                            .foregroundStyle(.blue)
                        if let due = item.dueDateText, !due.isEmpty {
                            Label(due, systemImage: "calendar")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    beginEditingActionItem(item)
                }
                .help("点击展开原地编辑该行动项")

                HStack(spacing: 6) {
                    if isHovered || isEditing {
                        Button {
                            if isEditing {
                                editingActionItemID = nil
                            } else {
                                beginEditingActionItem(item)
                            }
                        } label: {
                            Image(systemName: "pencil")
                                .font(.caption)
                                .foregroundStyle(isEditing ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help("修改行动项内容、负责人或截止日期")

                        Button {
                            if editingActionItemID == item.id {
                                editingActionItemID = nil
                            }
                            viewModel.deleteActionItem(itemID: item.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(.red.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                        .help("删除该行动项")
                    }
                }
            }

            if isEditing {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("事项标题", text: $editActionTitle)
                        .textFieldStyle(.roundedBorder)
                        .font(.callout)
                        .onSubmit { commitActionItemEdit(original: item) }

                    HStack(spacing: 8) {
                        HStack(spacing: 4) {
                            Text("负责人:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("负责人", text: $editActionOwner)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                                .frame(width: 100)
                        }

                        HStack(spacing: 4) {
                            Text("截止:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("如 周五前 / 2026-12-05", text: $editActionDue)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                                .frame(width: 140)
                        }

                        Spacer()

                        Button("取消") {
                            editingActionItemID = nil
                        }
                        .controlSize(.mini)

                        Button("保存") {
                            commitActionItemEdit(original: item)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(
            (isHovered || isEditing) ? Color.secondary.opacity(0.06) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .onHover { hovering in
            if hovering {
                hoveredActionItemID = item.id
            } else if hoveredActionItemID == item.id {
                hoveredActionItemID = nil
            }
        }
    }

    private func topicsCard(_ minutes: MeetingMinutes) -> some View {
        GroupBox("议题拆解 (\(minutes.topics.count))") {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(minutes.topics.enumerated()), id: \.element.id) { idx, topic in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(idx + 1). \(topic.title)")
                            .font(.headline)
                        ForEach(topic.keyPoints, id: \.self) { point in
                            Text("• \(point)")
                                .font(.body)
                                .padding(.leading, 8)
                                .textSelection(.enabled)
                        }
                        ForEach(topic.openQuestions, id: \.self) { q in
                            Text("? 待确认：\(q)")
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .padding(.leading, 8)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
    }

    private var proposalsCard: some View {
        let pendingCount = record.toolProposals.filter { $0.status == .pending }.count
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(record.toolProposals) { proposal in
                    proposalRow(proposal)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        } label: {
            HStack {
                Label("Agent 行动提案（需确认后写入系统）", systemImage: "wand.and.stars")
                    .font(.subheadline.bold())
                Spacer()
                if pendingCount > 0 {
                    Button {
                        Task { await viewModel.approveAllPendingProposals() }
                    } label: {
                        Label("一键全部批准 (\(pendingCount))", systemImage: "checkmark.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
    }

    private func proposalRow(_ proposal: AgentToolProposal) -> some View {
        HStack(spacing: 10) {
            Image(systemName: iconName(for: proposal.kind))
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text(proposal.title)
                    .font(.callout.weight(.medium))
                if let result = proposal.resultMessage {
                    Text(result)
                        .font(.caption)
                        .foregroundStyle(proposal.status == .approved ? .green : .red)
                } else if let due = proposal.dueDateISO, !due.isEmpty {
                    Text("时间：\(due)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            switch proposal.status {
            case .pending:
                Button("批准写入") {
                    Task { await viewModel.approveProposal(proposal) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("忽略") {
                    viewModel.rejectProposal(proposal)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            case .approved:
                Label("已执行", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            case .rejected:
                Text("已忽略")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed:
                Button("重试") {
                    Task { await viewModel.approveProposal(proposal) }
                }
                .controlSize(.small)
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func iconName(for kind: AgentToolProposalKind) -> String {
        switch kind {
        case .createReminder: return "checklist"
        case .createCalendarEvent: return "calendar.badge.plus"
        case .exportMarkdown: return "doc.text"
        }
    }

    // MARK: - Markdown Preview & Source Override Tab

    private var markdownPreviewView: some View {
        let rendered = viewModel.renderPreviewMarkdown(for: record)
        let templateBinding = Binding<MarkdownTemplateStyle>(
            get: { viewModel.settings.markdownTemplate },
            set: { newStyle in
                viewModel.setMarkdownTemplate(newStyle)
            }
        )

        return VStack(spacing: 0) {
            // 顶栏：模板下拉框 + 排版/源码双模切换 + 导出动作
            HStack(spacing: 8) {
                Picker("模板", selection: templateBinding) {
                    ForEach(MarkdownTemplateStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .labelsHidden()
                .frame(width: 175)
                .help("切换 Markdown 导出模板（即刻刷新预览）")

                Picker("", selection: $markdownMode) {
                    ForEach(MarkdownPreviewMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)

                if record.customMarkdownOverride != nil {
                    Text("已自定义")
                        .font(.caption2.bold())
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .help("当前使用源码微调后的自定义 Markdown")
                }

                Spacer()

                Button("复制 MD") {
                    viewModel.copyMarkdownToClipboard()
                }
                .controlSize(.small)

                Button("用默认应用打开") {
                    viewModel.openExportedMarkdownInDefaultApp(for: record)
                }
                .controlSize(.small)

                Button("保存到默认目录") {
                    viewModel.exportMarkdownToDefaultDirectory(for: record)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            switch markdownMode {
            case .formatted:
                FormattedMarkdownDocumentView(markdown: rendered)
            case .sourceEdit:
                markdownSourceEditor(rendered: rendered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            if !isMarkdownDraftDirty {
                markdownSourceDraft = rendered
            }
        }
        .onChange(of: rendered) { _, updated in
            if !isMarkdownDraftDirty {
                markdownSourceDraft = updated
            }
        }
    }

    private func markdownSourceEditor(rendered: String) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(
                    record.customMarkdownOverride != nil
                        ? "当前处于手动微调覆盖模式，导出与复制将以保存后的源码为准。"
                        : "可直接微调 Markdown 源码，点击「保存自定义修改」锁定当前内容。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                Spacer()

                Button("重置为自动生成") {
                    viewModel.updateCustomMarkdownOverride(nil)
                    isMarkdownDraftDirty = false
                    DispatchQueue.main.async {
                        if let latest = viewModel.selectedMeeting {
                            markdownSourceDraft = viewModel.renderPreviewMarkdown(for: latest)
                        }
                    }
                }
                .controlSize(.small)
                .disabled(record.customMarkdownOverride == nil && !isMarkdownDraftDirty)

                Button("保存自定义修改") {
                    viewModel.updateCustomMarkdownOverride(markdownSourceDraft)
                    isMarkdownDraftDirty = false
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(markdownSourceDraft == rendered && record.customMarkdownOverride != nil)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            TextEditor(text: Binding(
                get: { markdownSourceDraft },
                set: { newVal in
                    markdownSourceDraft = newVal
                    isMarkdownDraftDirty = (newVal != rendered)
                }
            ))
            .font(.system(.body, design: .monospaced))
            .padding(8)
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    // MARK: - Agent Chat Tab

    private var agentChatView: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if record.chatHistory.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("离线会议 Agent 对话")
                                .font(.headline)
                            Text("可直接提问当前会议细节、跨会议对比历史决策，或要求创建系统提醒事项/日历。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                quickPromptChip("总结所有未决争议点")
                                quickPromptChip("列出我负责的行动项并建提醒")
                                quickPromptChip("结合历史会议对比本次决策变化")
                            }
                        }
                        .padding(14)
                    } else {
                        ForEach(record.chatHistory) { msg in
                            HStack {
                                if msg.role == .user { Spacer(minLength: 40) }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(msg.role == .user ? "你" : "MeetingAgent")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.secondary)
                                    Text(msg.content)
                                        .textSelection(.enabled)
                                }
                                .padding(10)
                                .background(
                                    msg.role == .user
                                        ? Color.accentColor.opacity(0.15)
                                        : Color(nsColor: .controlBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 10)
                                )
                                if msg.role != .user { Spacer(minLength: 40) }
                            }
                        }
                    }
                }
                .padding(14)
            }
            .contentMargins(.top, 0, for: .scrollContent)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            let pendingCount = record.toolProposals.filter { $0.status == .pending }.count
            if pendingCount > 0 {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "wand.and.stars")
                        .foregroundStyle(.orange)
                    Text("有 \(pendingCount) 项待确认的系统行动提案")
                        .font(.caption)
                    Spacer()
                    Button("查看提案") {
                        viewModel.inspectorTab = .minutes
                    }
                    .controlSize(.mini)
                    Button("一键全部批准") {
                        Task { await viewModel.approveAllPendingProposals() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.08))
            }

            Divider()

            HStack(spacing: 8) {
                TextField("向离线 Agent 提问（支持跨历史会议检索）...", text: $viewModel.chatInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task { await viewModel.sendChatQuestion() }
                    }
                    .disabled(viewModel.isChatGenerating)

                if viewModel.isChatGenerating {
                    Button("取消") {
                        viewModel.cancelActiveTask()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button {
                    Task { await viewModel.sendChatQuestion() }
                } label: {
                    if viewModel.isChatGenerating {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("发送", systemImage: "paperplane.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    viewModel.isChatGenerating
                        || viewModel.chatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func quickPromptChip(_ text: String) -> some View {
        Button(text) {
            viewModel.chatInput = text
            Task { await viewModel.sendChatQuestion() }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    // MARK: - Edit Helpers

    private func resetTransientStateForRecord() {
        isEditingSummary = false
        editingActionItemID = nil
        newDecisionSummary = ""
        newDecisionRationale = ""
        newActionTitle = ""
        newActionOwner = "ME"
        newActionDue = ""
        isMarkdownDraftDirty = false
        markdownSourceDraft = viewModel.renderPreviewMarkdown(for: record)
    }

    private func saveSummaryEdit() {
        viewModel.updateOneLineSummary(summaryDraft.trimmingCharacters(in: .whitespacesAndNewlines))
        isEditingSummary = false
    }

    private func submitNewDecision() {
        let summary = newDecisionSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return }
        let rationale = newDecisionRationale.trimmingCharacters(in: .whitespacesAndNewlines)
        viewModel.addDecision(summary: summary, rationale: rationale.isEmpty ? nil : rationale)
        newDecisionSummary = ""
        newDecisionRationale = ""
    }

    private func beginEditingActionItem(_ item: ActionItem) {
        editingActionItemID = item.id
        editActionTitle = item.title
        editActionOwner = item.owner
        editActionDue = item.dueDateText ?? ""
    }

    private func commitActionItemEdit(original: ActionItem) {
        let trimmedTitle = editActionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            editingActionItemID = nil
            return
        }
        let trimmedOwner = editActionOwner.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDue = editActionDue.trimmingCharacters(in: .whitespacesAndNewlines)
        var updated = original
        updated.title = trimmedTitle
        updated.owner = trimmedOwner.isEmpty ? "ME" : trimmedOwner
        updated.dueDateText = trimmedDue.isEmpty ? nil : trimmedDue
        viewModel.updateActionItem(updated)
        editingActionItemID = nil
    }

    private func submitNewActionItem() {
        let title = newActionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let owner = newActionOwner.trimmingCharacters(in: .whitespacesAndNewlines)
        let due = newActionDue.trimmingCharacters(in: .whitespacesAndNewlines)
        viewModel.addActionItem(
            title: title,
            owner: owner.isEmpty ? "ME" : owner,
            dueDateText: due.isEmpty ? nil : due
        )
        newActionTitle = ""
        newActionDue = ""
    }
}

// MARK: - Rich Formatted Markdown Document Renderer

private struct FormattedMarkdownDocumentView: View {
    let markdown: String
    @State private var expandedCallouts: Set<Int> = []

    private enum Block {
        case frontmatter([(key: String, value: String)])
        case heading(level: Int, text: String)
        case taskItem(checked: Bool, text: String)
        case bullet(text: String)
        case callout(index: Int, title: String, lines: [String])
        case quote(lines: [String])
        case divider
        case paragraph(text: String)
    }

    private var parsedBlocks: [Block] {
        Self.parse(markdown: markdown)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(parsedBlocks.enumerated()), id: \.offset) { _, block in
                    renderBlock(block)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }

    @ViewBuilder
    private func renderBlock(_ block: Block) -> some View {
        switch block {
        case .frontmatter(let entries):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.badge.gearshape")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("YAML 元数据 (Obsidian Frontmatter)")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                }
                LazyVGrid(
                    columns: [
                        GridItem(.fixed(95), alignment: .leading),
                        GridItem(.flexible(), alignment: .leading)
                    ],
                    alignment: .leading,
                    spacing: 4
                ) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { _, item in
                        Text(item.key)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Text(item.value)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))

        case .heading(let level, let text):
            switch level {
            case 1:
                VStack(alignment: .leading, spacing: 6) {
                    Text(inlineMarkdown(text))
                        .font(.title2.bold())
                        .textSelection(.enabled)
                    Divider()
                }
                .padding(.top, 4)
            case 2:
                Text(inlineMarkdown(text))
                    .font(.headline)
                    .foregroundStyle(Color.accentColor)
                    .padding(.top, 8)
                    .textSelection(.enabled)
            default:
                Text(inlineMarkdown(text))
                    .font(.subheadline.bold())
                    .padding(.top, 4)
                    .textSelection(.enabled)
            }

        case .taskItem(let checked, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .foregroundStyle(checked ? .green : .secondary)
                    .font(.callout)
                Text(inlineMarkdown(text))
                    .font(.body)
                    .strikethrough(checked)
                    .foregroundStyle(checked ? .secondary : .primary)
                    .textSelection(.enabled)
            }
            .padding(.leading, 4)

        case .bullet(let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•")
                    .font(.body.bold())
                    .foregroundStyle(.secondary)
                Text(inlineMarkdown(text))
                    .font(.body)
                    .textSelection(.enabled)
            }
            .padding(.leading, 6)

        case .callout(let idx, let title, let lines):
            DisclosureGroup(
                isExpanded: Binding(
                    get: { expandedCallouts.contains(idx) },
                    set: { expand in
                        if expand { expandedCallouts.insert(idx) } else { expandedCallouts.remove(idx) }
                    }
                )
            ) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        let cleaned = line.hasPrefix("- ") ? String(line.dropFirst(2)) : line
                        Text(inlineMarkdown(cleaned))
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                }
                .padding(.top, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "text.quote")
                        .foregroundStyle(Color.accentColor)
                    Text(title)
                        .font(.callout.weight(.medium))
                }
            }
            .padding(10)
            .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

        case .quote(let lines):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.6))
                    .frame(width: 3)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(inlineMarkdown(line))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

        case .divider:
            Divider()
                .padding(.vertical, 4)

        case .paragraph(let text):
            Text(inlineMarkdown(text))
                .font(.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func inlineMarkdown(_ raw: String) -> AttributedString {
        if let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return parsed
        }
        return AttributedString(raw)
    }

    private static func parse(markdown: String) -> [Block] {
        let rawLines = markdown.components(separatedBy: .newlines)
        var index = 0
        var blocks: [Block] = []
        var calloutCounter = 0

        // 1. Parse optional YAML Frontmatter at top
        if rawLines.first?.trimmingCharacters(in: .whitespaces) == "---" {
            var fmLines: [String] = []
            var cursor = 1
            var foundEnd = false
            while cursor < rawLines.count {
                if rawLines[cursor].trimmingCharacters(in: .whitespaces) == "---" {
                    foundEnd = true
                    cursor += 1
                    break
                }
                fmLines.append(rawLines[cursor])
                cursor += 1
            }
            if foundEnd {
                let entries = parseFrontmatterEntries(fmLines)
                if !entries.isEmpty {
                    blocks.append(.frontmatter(entries))
                }
                index = cursor
            }
        }

        // 2. Parse Markdown body line-by-line
        while index < rawLines.count {
            let line = rawLines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            if trimmed == "---" || trimmed == "***" {
                blocks.append(.divider)
                index += 1
                continue
            }

            if trimmed.hasPrefix("### ") {
                blocks.append(.heading(level: 3, text: String(trimmed.dropFirst(4))))
                index += 1
                continue
            }
            if trimmed.hasPrefix("## ") {
                blocks.append(.heading(level: 2, text: String(trimmed.dropFirst(3))))
                index += 1
                continue
            }
            if trimmed.hasPrefix("# ") {
                blocks.append(.heading(level: 1, text: String(trimmed.dropFirst(2))))
                index += 1
                continue
            }

            if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") {
                blocks.append(.taskItem(checked: true, text: String(trimmed.dropFirst(6))))
                index += 1
                continue
            }
            if trimmed.hasPrefix("- [ ] ") {
                blocks.append(.taskItem(checked: false, text: String(trimmed.dropFirst(6))))
                index += 1
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                blocks.append(.bullet(text: String(trimmed.dropFirst(2))))
                index += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                var quoteGroup: [String] = []
                while index < rawLines.count {
                    let qTrim = rawLines[index].trimmingCharacters(in: .whitespaces)
                    guard qTrim.hasPrefix(">") else { break }
                    var content = String(qTrim.dropFirst())
                    if content.hasPrefix(" ") { content.removeFirst() }
                    quoteGroup.append(content)
                    index += 1
                }
                if let first = quoteGroup.first, first.hasPrefix("[!") {
                    let title: String
                    if let closeBracket = first.firstIndex(of: "]") {
                        var rest = String(first[first.index(after: closeBracket)...])
                        if rest.hasPrefix("-") || rest.hasPrefix("+") {
                            rest.removeFirst()
                        }
                        let cleanTitle = rest.trimmingCharacters(in: .whitespaces)
                        title = cleanTitle.isEmpty ? "折叠内容" : cleanTitle
                    } else {
                        title = first
                    }
                    blocks.append(.callout(index: calloutCounter, title: title, lines: Array(quoteGroup.dropFirst())))
                    calloutCounter += 1
                } else {
                    blocks.append(.quote(lines: quoteGroup))
                }
                continue
            }

            blocks.append(.paragraph(text: trimmed))
            index += 1
        }

        return blocks
    }

    private static func parseFrontmatterEntries(_ lines: [String]) -> [(key: String, value: String)] {
        var entries: [(key: String, value: String)] = []
        var currentKey: String?
        var currentList: [String] = []

        func flushListIfNeeded() {
            if let key = currentKey, !currentList.isEmpty {
                entries.append((key: key, value: currentList.joined(separator: " · ")))
            }
            currentKey = nil
            currentList = []
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- "), currentKey != nil {
                let item = String(trimmed.dropFirst(2)).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                currentList.append(item)
            } else if let colonIdx = trimmed.firstIndex(of: ":") {
                flushListIfNeeded()
                let key = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                let rawVal = String(trimmed[trimmed.index(after: colonIdx)...])
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if rawVal.isEmpty {
                    currentKey = key
                } else {
                    entries.append((key: key, value: rawVal))
                }
            }
        }
        flushListIfNeeded()
        return entries
    }
}
