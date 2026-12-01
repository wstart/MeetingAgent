import Foundation

public struct AgentProgress: Sendable {
    public let stage: String
    public let streamingPreview: String

    public init(stage: String, streamingPreview: String = "") {
        self.stage = stage
        self.streamingPreview = streamingPreview
    }
}

/// 离线会议 Agent 编排器：
/// 1. 自动识别上下文窗口，超长会议按 Map-Reduce 分块汇总
/// 2. 自动从本地 SQLite 检索相关历史会议（RAG）并注入关联标题
/// 3. 自动将 Action Items 转化为「待确认的原生工具提案」，避免端侧模型误写日历/提醒事项
/// 4. 支持针对当前会议 + 历史会议库进行多轮对话问答
private final class StreamingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ chunk: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        text += chunk
        return text
    }
}

public actor MeetingAgentOrchestrator {
    private let store: MeetingStore
    private let toolExecutor: NativeAgentToolExecutor

    public init(store: MeetingStore, toolExecutor: NativeAgentToolExecutor = NativeAgentToolExecutor()) {
        self.store = store
        self.toolExecutor = toolExecutor
    }

    public func generateMinutes(
        for record: MeetingRecord,
        template: MarkdownTemplateStyle,
        engine: any LLMEngine,
        onProgress: (@Sendable (AgentProgress) -> Void)? = nil
    ) async throws -> (minutes: MeetingMinutes, newProposals: [AgentToolProposal]) {
        try Task.checkCancellation()

        let fullTranscript = record.plainTranscriptText
        let trimmedNotes = record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fullTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !trimmedNotes.isEmpty else {
            return (
                MeetingMinutes(
                    oneLineSummary: "暂无有效逐字稿内容。",
                    modelUsed: engine.displayName
                ),
                []
            )
        }

        // 1. 检索历史相关会议（RAG）
        onProgress?(AgentProgress(stage: "检索本地历史会议上下文..."))
        let relatedHits = (try? await store.search(query: record.title, limit: 4)) ?? []
        try Task.checkCancellation()

        let filteredRelated = relatedHits.filter { $0.id != record.id }
        let relatedContext: String? = filteredRelated.isEmpty ? nil : filteredRelated
            .map { "-《\($0.title)》：\($0.snippet)" }
            .joined(separator: "\n")

        // 2. 判断是否需要 Map-Reduce 分块（例如 Apple FoundationModels 4K 窗口或超长 3 小时会议）
        let effectiveInput: String
        let maxChars = max(1800, engine.contextWindowChars)
        if fullTranscript.count > maxChars {
            let chunks = Self.splitTranscript(fullTranscript, maxChunkChars: maxChars)
            var summaries: [String] = []
            for (idx, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                onProgress?(AgentProgress(stage: "长会议分块压缩 (\(idx + 1)/\(chunks.count))..."))
                let chunkReply = try await engine.generate(
                    request: LLMGenerationRequest(
                        systemPrompt: MeetingPromptBuilder.chunkSummarySystemPrompt(),
                        userPrompt: "第 \(idx + 1)/\(chunks.count) 段会议记录：\n\(chunk)",
                        maxTokens: 700,
                        temperature: 0.15
                    ),
                    onToken: nil
                )
                try Task.checkCancellation()
                summaries.append("【第 \(idx + 1) 段摘要】\n\(MeetingPromptBuilder.stripThinkingAndCodeFence(chunkReply))")
            }
            effectiveInput = summaries.joined(separator: "\n\n")
        } else {
            effectiveInput = fullTranscript
        }

        // 3. Reduce / 主体结构化纪要生成
        try Task.checkCancellation()
        onProgress?(AgentProgress(stage: "正在由 \(engine.displayName) 生成结构化纪要..."))
        let systemPrompt = MeetingPromptBuilder.minutesSystemPrompt(template: template)
        let userPrompt = MeetingPromptBuilder.minutesUserPrompt(
            title: record.title,
            transcript: effectiveInput,
            relatedContext: relatedContext,
            userNotes: record.userNotes,
            bookmarks: record.bookmarks
        )

        let streamBuffer = StreamingBuffer()
        let generated = try await engine.generate(
            request: LLMGenerationRequest(
                systemPrompt: systemPrompt,
                userPrompt: userPrompt,
                maxTokens: 2400,
                temperature: 0.2
            ),
            onToken: { token in
                let snapshot = streamBuffer.append(token)
                onProgress?(AgentProgress(stage: "正在生成结构化纪要...", streamingPreview: snapshot))
            }
        )
        try Task.checkCancellation()

        var minutes = MeetingPromptBuilder.parseMinutesJSON(generated, modelUsed: engine.displayName)
        minutes.relatedMeetingTitles = filteredRelated.map(\.title)

        // 4. 自动把行动项转为「待审批工具提案」
        let proposals = minutes.actionItems.map { item in
            let owner = record.resolvedSpeakerName(for: item.owner)
            return AgentToolProposal(
                kind: .createReminder,
                title: "[\(owner)] \(item.title)",
                detail: "来源会议：\(record.title)",
                dueDateISO: item.dueDateText
            )
        }

        return (minutes, proposals)
    }

    public func askAgent(
        question: String,
        record: MeetingRecord,
        engine: any LLMEngine,
        onToken: (@Sendable (String) -> Void)? = nil
    ) async throws -> (reply: String, proposals: [AgentToolProposal]) {
        try Task.checkCancellation()

        // 检索跨会议上下文
        let hits = (try? await store.search(query: question, limit: 5)) ?? []
        try Task.checkCancellation()

        let crossMeetingBlock = hits
            .filter { $0.id != record.id }
            .map { "- 历史会议《\($0.title)》：\($0.snippet)" }
            .joined(separator: "\n")

        let maxTranscriptChars = max(1600, engine.contextWindowChars - 1200)
        let transcriptSlice = String(record.plainTranscriptText.prefix(maxTranscriptChars))

        var contextParts: [String] = [
            "【当前会议】\(record.title)",
            "【一句话结论】\(record.minutes?.oneLineSummary ?? "暂未生成")"
        ]
        if let items = record.minutes?.actionItems, !items.isEmpty {
            let list = items.map { "- @\(record.resolvedSpeakerName(for: $0.owner)): \($0.title)" }.joined(separator: "\n")
            contextParts.append("【行动项】\n\(list)")
        }
        let trimmedNotes = record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty {
            contextParts.append("【会中随手记】\n\(trimmedNotes)")
        }
        if !record.bookmarks.isEmpty {
            let bmLines = record.bookmarks
                .sorted { $0.timestamp < $1.timestamp }
                .map { "- [\($0.formattedTimestamp)] \($0.label)" }
                .joined(separator: "\n")
            contextParts.append("【重点打点】\n\(bmLines)")
        }
        if !transcriptSlice.isEmpty {
            contextParts.append("【当前会议逐字稿片段】\n\(transcriptSlice)")
        }
        if !crossMeetingBlock.isEmpty {
            contextParts.append("【检索到的相关历史会议】\n\(crossMeetingBlock)")
        }
        contextParts.append("【用户问题】\n\(question)")

        try Task.checkCancellation()
        let raw = try await engine.generate(
            request: LLMGenerationRequest(
                systemPrompt: MeetingPromptBuilder.agentQASystemPrompt(),
                userPrompt: contextParts.joined(separator: "\n\n"),
                maxTokens: 1200,
                temperature: 0.25
            ),
            onToken: onToken
        )
        try Task.checkCancellation()

        let parsed = MeetingPromptBuilder.parseToolProposals(from: raw)
        return (reply: parsed.cleanReply, proposals: parsed.proposals)
    }

    public func approveAndExecute(
        proposal: AgentToolProposal,
        record: MeetingRecord,
        settings: AppSettings
    ) async -> AgentToolProposal {
        var updated = proposal
        do {
            let msg = try await toolExecutor.execute(proposal: proposal, record: record, settings: settings)
            updated.status = .approved
            updated.resultMessage = msg
        } catch {
            updated.status = .failed
            updated.resultMessage = error.localizedDescription
        }
        return updated
    }

    public static func splitTranscript(_ text: String, maxChunkChars: Int) -> [String] {
        guard text.count > maxChunkChars, maxChunkChars > 200 else {
            return [text]
        }
        let lines = text.components(separatedBy: .newlines)
        var chunks: [String] = []
        var current = ""

        for line in lines {
            if !current.isEmpty && (current.count + line.count + 1) > maxChunkChars {
                chunks.append(current)
                current = line
            } else {
                current = current.isEmpty ? line : (current + "\n" + line)
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }
}
