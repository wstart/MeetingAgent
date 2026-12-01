import MeetingAgentCore
import SwiftUI

struct MinutesAgentPaneView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    let record: MeetingRecord

    enum PaneTab: String, CaseIterable, Identifiable {
        case minutes = "结构化纪要"
        case markdown = "Markdown 预览"
        case agentChat = "Agent 问答与工具"

        var id: String { rawValue }
    }

    @State private var selectedTab: PaneTab = .minutes

    var body: some View {
        VStack(spacing: 0) {
            // 顶部 Tab 与操作栏
            HStack(spacing: 10) {
                Picker("", selection: $selectedTab) {
                    ForEach(PaneTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)

                Spacer()

                Button {
                    Task { await viewModel.generateMinutesForSelectedMeeting() }
                } label: {
                    Label(record.minutes == nil ? "生成纪要" : "重新生成", systemImage: "sparkles")
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.isBusy || record.segments.isEmpty)

                Button {
                    viewModel.exportMarkdownToDefaultDirectory()
                } label: {
                    Label("一键导出 .md", systemImage: "square.and.arrow.up")
                }
                .disabled(viewModel.isBusy)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            switch selectedTab {
            case .minutes:
                structuredMinutesView
            case .markdown:
                markdownPreviewView
            case .agentChat:
                agentChatView
            }
        }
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
                    GroupBox {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Label("一句话结论", systemImage: "bolt.fill")
                                    .font(.headline)
                                Spacer()
                                Text(minutes.modelUsed)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(minutes.oneLineSummary)
                                .font(.body)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(4)
                    }

                    if !minutes.decisions.isEmpty {
                        GroupBox("核心决策 (\(minutes.decisions.count))") {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(minutes.decisions) { decision in
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "checkmark.seal.fill")
                                            .foregroundStyle(.green)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(decision.summary)
                                                .font(.body)
                                            if let rationale = decision.rationale, !rationale.isEmpty {
                                                Text("依据：\(rationale)")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(4)
                        }
                    }

                    if !minutes.actionItems.isEmpty {
                        GroupBox("行动项 Action Items (\(minutes.actionItems.count))") {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(minutes.actionItems) { item in
                                    HStack(alignment: .top, spacing: 8) {
                                        Button {
                                            viewModel.toggleActionItemCompletion(item.id)
                                        } label: {
                                            Image(systemName: item.isCompleted ? "checkmark.square.fill" : "square")
                                                .foregroundStyle(item.isCompleted ? .green : .secondary)
                                        }
                                        .buttonStyle(.plain)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title)
                                                .strikethrough(item.isCompleted)
                                            HStack(spacing: 8) {
                                                Text("@\(record.resolvedSpeakerName(for: item.owner))")
                                                    .font(.caption.bold())
                                                    .foregroundStyle(.blue)
                                                if let due = item.dueDateText, !due.isEmpty {
                                                    Text("截止：\(due)")
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                        }
                                        Spacer()
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(4)
                        }
                    }

                    if !minutes.topics.isEmpty {
                        GroupBox("议题拆解") {
                            VStack(alignment: .leading, spacing: 12) {
                                ForEach(Array(minutes.topics.enumerated()), id: \.element.id) { idx, topic in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("\(idx + 1). \(topic.title)")
                                            .font(.headline)
                                        ForEach(topic.keyPoints, id: \.self) { point in
                                            Text("• \(point)")
                                                .font(.body)
                                                .padding(.leading, 8)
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

                    // Agent 工具提案审批区（写入原生提醒事项/日历）
                    if !record.toolProposals.isEmpty {
                        GroupBox("Agent 行动提案（需确认后写入系统）") {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(record.toolProposals) { proposal in
                                    proposalRow(proposal)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(4)
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "尚未生成离线纪要",
                        systemImage: "sparkles",
                        description: Text("点击右上角「生成纪要」，由本地模型自动提炼结论、决策与行动项，并生成标准 Markdown。")
                    )
                    .padding(.top, 40)
                }
            }
            .padding(14)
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

    // MARK: - Markdown Preview Tab

    private var markdownPreviewView: some View {
        let rendered = viewModel.renderPreviewMarkdown(for: record)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("导出模板：\(viewModel.settings.markdownTemplate.displayName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("复制 MD") { viewModel.copyMarkdownToClipboard() }
                    .controlSize(.small)
                Button("另存为 .md...") { viewModel.exportMarkdownWithSavePanel() }
                    .controlSize(.small)
                Button("保存到默认目录") { viewModel.exportMarkdownToDefaultDirectory() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            ScrollView {
                Text(rendered)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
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

            Divider()

            HStack(spacing: 8) {
                TextField("向离线 Agent 提问（支持跨历史会议检索）...", text: $viewModel.chatInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task { await viewModel.sendChatQuestion() }
                    }
                    .disabled(viewModel.isChatGenerating)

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
                .disabled(viewModel.isChatGenerating || viewModel.chatInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(12)
        }
    }

    private func quickPromptChip(_ text: String) -> some View {
        Button(text) {
            viewModel.chatInput = text
            Task { await viewModel.sendChatQuestion() }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}
