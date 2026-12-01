import Foundation

public struct LLMGenerationRequest: Sendable {
    public let systemPrompt: String
    public let userPrompt: String
    public let maxTokens: Int
    public let temperature: Float

    public init(
        systemPrompt: String,
        userPrompt: String,
        maxTokens: Int = 2048,
        temperature: Float = 0.2
    ) {
        self.systemPrompt = systemPrompt
        self.userPrompt = userPrompt
        self.maxTokens = maxTokens
        self.temperature = temperature
    }
}

public protocol LLMEngine: Sendable {
    var displayName: String { get }
    var contextWindowChars: Int { get }

    func generate(
        request: LLMGenerationRequest,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String

    func unload() async
}

/// 纪要生成的结构化 JSON 协议与解析器，兼容主流开源模型（含 Qwen3 `<think>...</think>` 思考段剥离）
public enum MeetingPromptBuilder {
    public static func minutesSystemPrompt(template: MarkdownTemplateStyle) -> String {
        let styleHint: String
        switch template {
        case .standard:
            styleHint = "输出标准商务/研发会议纪要，重点突出结论、核心决策、明确负责人与截止时间的行动项，以及按议题拆解的讨论要点。"
        case .technicalReview:
            styleHint = "输出技术与架构评审纪要，重点突出技术选型结论、取舍依据、风险点与遗留待确认问题。"
        case .oneOnOne:
            styleHint = "输出 1-on-1 沟通纪要，重点突出共识、反馈建议、下一步承诺与跟进事项。"
        case .concise:
            styleHint = "输出极简纪要，仅保留一句话总结、关键决策和行动项。"
        }

        return """
        你是一名严谨的本地离线会议纪要 Agent。请基于给定的会议逐字稿，严格按 JSON 输出结构化会议纪要。
        要求：
        1. 忠实于原始逐字稿，严禁编造未提及的数据、人名或截止日期；不确定的字段留空字符串或 null。
        2. 保持简体中文输出，专有名词与代码/产品英文术语保留原样。
        3. \(styleHint)
        4. 只输出合法的 JSON 对象，不要包含额外解释文字，字段结构如下：
        {
          "suggestedTitle": "精炼准确的会议主题标题（6到18个字，不要带日期前缀）",
          "oneLineSummary": "一句话核心结论",
          "tags": ["meeting", "关键词标签"],
          "decisions": [
            {"summary": "已拍板的决策", "rationale": "决策依据，没有可为null"}
          ],
          "actionItems": [
            {"title": "具体可执行待办", "owner": "负责人姓名或Speaker标识", "dueDateText": "如 2026-12-05 或 本周五，没有可为null"}
          ],
          "topics": [
            {"title": "议题标题", "keyPoints": ["要点1", "要点2"], "openQuestions": ["待确认问题"]}
          ]
        }
        """
    }

    public static func minutesUserPrompt(
        title: String,
        transcript: String,
        relatedContext: String? = nil,
        userNotes: String = "",
        bookmarks: [MeetingBookmark] = []
    ) -> String {
        var prompt = "会议主题：\(title)\n"
        if let relatedContext, !relatedContext.isEmpty {
            prompt += "\n【相关历史会议背景参考】\n\(relatedContext)\n"
        }

        let trimmedNotes = userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty || !bookmarks.isEmpty {
            prompt += "\n【用户会中随手记与重点打点（请优先采纳进结论、决策与行动项）】\n"
            if !bookmarks.isEmpty {
                let sortedBookmarks = bookmarks.sorted { $0.timestamp < $1.timestamp }
                let bookmarkLines = sortedBookmarks
                    .map { "- [\($0.formattedTimestamp)] \($0.label)" }
                    .joined(separator: "\n")
                prompt += "重点打点：\n\(bookmarkLines)\n"
            }
            if !trimmedNotes.isEmpty {
                prompt += "用户随手记：\n\(trimmedNotes)\n"
            }
        }

        prompt += "\n【会议逐字稿】\n\(transcript)\n\n请输出严格合法的 JSON："
        return prompt
    }

    public static func chunkSummarySystemPrompt() -> String {
        """
        你是一名会议信息压缩助手。请把这一段会议逐字稿浓缩为结构化事实摘要，保留：
        - 关键结论与决定（及原因）
        - 明确行动项（含负责人与时间）
        - 讨论的核心议题、数字指标、专有名词和争议点
        使用简洁中文要点列表，不编造事实。
        """
    }

    public static func agentQASystemPrompt() -> String {
        """
        你是运行在用户 MacBook 上的纯离线会议 Agent。你可以结合当前会议逐字稿、已生成的纪要以及检索到的历史会议上下文回答问题。
        原则：
        - 先给结论，再给依据（尽量引用发言人或时间点）。
        - 如果信息在上下文中未提及，明确说明「当前记录未提及」，绝不猜测。
        - 如果用户明确要求创建提醒事项或日历日程，请在回复末尾额外输出一个 JSON 代码块：
          ```json
          {"proposals":[{"kind":"createReminder","title":"事项标题","detail":"补充说明","dueDateISO":"2026-12-05T10:00:00+08:00"}]}
          ```
          （kind 仅支持 createReminder / createCalendarEvent / exportMarkdown，不需要调用工具时不要输出该代码块。）
        """
    }

    /// 剥离 Qwen3/DeepSeek 风格 `<think>...</think>` 块并提取 JSON 主体
    public static func stripThinkingAndCodeFence(_ raw: String) -> String {
        var text = raw
        if let range = text.range(of: #"<think>[\s\S]*?</think>"#, options: .regularExpression) {
            text.removeSubrange(range)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            let lines = text.components(separatedBy: .newlines)
            if lines.count >= 2 {
                let droppedFirst = lines.dropFirst()
                let droppedLast = droppedFirst.last?.trimmingCharacters(in: .whitespaces) == "```"
                    ? droppedFirst.dropLast()
                    : droppedFirst[...]
                text = droppedLast.joined(separator: "\n")
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func parseMinutesJSON(_ raw: String, modelUsed: String) -> MeetingMinutes {
        let cleaned = stripThinkingAndCodeFence(raw)
        let candidateJSON: String
        if let firstBrace = cleaned.firstIndex(of: "{"),
           let lastBrace = cleaned.lastIndex(of: "}"),
           firstBrace <= lastBrace {
            candidateJSON = String(cleaned[firstBrace...lastBrace])
        } else {
            candidateJSON = cleaned
        }

        struct RawDecision: Decodable {
            let summary: String
            let rationale: String?
        }
        struct RawAction: Decodable {
            let title: String
            let owner: String?
            let dueDateText: String?
        }
        struct RawTopic: Decodable {
            let title: String
            let keyPoints: [String]?
            let openQuestions: [String]?
        }
        struct RawMinutes: Decodable {
            let suggestedTitle: String?
            let oneLineSummary: String?
            let tags: [String]?
            let decisions: [RawDecision]?
            let actionItems: [RawAction]?
            let topics: [RawTopic]?
        }

        if let data = candidateJSON.data(using: .utf8),
           let parsed = try? JSONDecoder().decode(RawMinutes.self, from: data) {
            let normalizedTitle: String? = {
                guard let rawTitle = parsed.suggestedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawTitle.isEmpty else {
                    return nil
                }
                return rawTitle
            }()

            return MeetingMinutes(
                suggestedTitle: normalizedTitle,
                oneLineSummary: parsed.oneLineSummary ?? "",
                decisions: (parsed.decisions ?? []).map {
                    DecisionItem(summary: $0.summary, rationale: $0.rationale)
                },
                actionItems: (parsed.actionItems ?? []).map {
                    ActionItem(
                        title: $0.title,
                        owner: ($0.owner?.isEmpty == false ? $0.owner! : "待认领"),
                        dueDateText: $0.dueDateText
                    )
                },
                topics: (parsed.topics ?? []).map {
                    TopicSection(
                        title: $0.title,
                        keyPoints: $0.keyPoints ?? [],
                        openQuestions: $0.openQuestions ?? []
                    )
                },
                tags: (parsed.tags?.isEmpty == false) ? parsed.tags! : ["meeting"],
                generatedAt: Date(),
                modelUsed: modelUsed
            )
        }

        // 若小模型输出非标准 JSON，保留原始纯文本作为总结，绝不丢数据
        return MeetingMinutes(
            oneLineSummary: cleaned.isEmpty ? "（模型未返回有效内容）" : cleaned,
            tags: ["meeting"],
            generatedAt: Date(),
            modelUsed: modelUsed
        )
    }

    public static func parseToolProposals(from reply: String) -> (cleanReply: String, proposals: [AgentToolProposal]) {
        guard let regex = try? NSRegularExpression(pattern: #"```json\s*([\s\S]*?)```"#),
              let match = regex.firstMatch(in: reply, range: NSRange(reply.startIndex..., in: reply)),
              let jsonRange = Range(match.range(at: 1), in: reply),
              let fullRange = Range(match.range(at: 0), in: reply) else {
            return (stripThinkingAndCodeFence(reply), [])
        }

        struct RawProposal: Decodable {
            let kind: String
            let title: String
            let detail: String?
            let dueDateISO: String?
        }
        struct Wrapper: Decodable {
            let proposals: [RawProposal]?
        }

        let jsonStr = String(reply[jsonRange])
        var parsedProposals: [AgentToolProposal] = []
        if let data = jsonStr.data(using: .utf8),
           let wrapper = try? JSONDecoder().decode(Wrapper.self, from: data) {
            for item in wrapper.proposals ?? [] {
                if let kind = AgentToolProposalKind(rawValue: item.kind) {
                    parsedProposals.append(
                        AgentToolProposal(
                            kind: kind,
                            title: item.title,
                            detail: item.detail ?? "",
                            dueDateISO: item.dueDateISO
                        )
                    )
                }
            }
        }

        var stripped = reply
        stripped.removeSubrange(fullRange)
        return (stripThinkingAndCodeFence(stripped), parsedProposals)
    }
}
