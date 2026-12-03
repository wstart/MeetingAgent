import Foundation
import Testing
@testable import MeetingAgentCore

// MARK: - Mock LLM Engine (纯离线确定性测试，绝不调用麦克风/网络/大模型)

private actor MockLLMEngine: LLMEngine {
    nonisolated let displayName = "MockOfflineLLM"
    nonisolated let contextWindowChars: Int
    private var recordedPrompts: [String] = []
    private let responder: @Sendable (LLMGenerationRequest) -> String

    init(
        contextWindowChars: Int = 10_000,
        responder: @escaping @Sendable (LLMGenerationRequest) -> String
    ) {
        self.contextWindowChars = contextWindowChars
        self.responder = responder
    }

    func generate(
        request: LLMGenerationRequest,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String {
        recordedPrompts.append(request.userPrompt)
        let reply = responder(request)
        onToken?(reply)
        return reply
    }

    func unload() async {}

    func callCount() -> Int {
        recordedPrompts.count
    }
}

// MARK: - 1. Markdown Exporter Tests

@Test func markdownExporterRendersFrontmatterAliasesAndObsidianCallout() throws {
    let fixedDate = Date(timeIntervalSince1970: 1_764_568_800) // 2025-12-01
    let record = MeetingRecord(
        title: "Q4 架构/评审: 会议",
        createdAt: fixedDate,
        duration: 2715,
        segments: [
            TranscriptSegment(
                startTime: 12,
                endTime: 25,
                speakerID: "ME",
                text: "今天确定离线 Agent 的 Markdown 导出规范。",
                source: .microphone
            ),
            TranscriptSegment(
                startTime: 28,
                endTime: 45,
                speakerID: "Speaker 1",
                text: "建议默认带 YAML Frontmatter 和 Obsidian 折叠块。",
                source: .systemAudio
            )
        ],
        speakerAliases: ["ME": "我", "Speaker 1": "张工"],
        minutes: MeetingMinutes(
            oneLineSummary: "敲定纯原生离线会议 Agent 架构，由 Speaker 1 负责验证导出。",
            decisions: [
                DecisionItem(summary: "采用纯 Swift 原生实现", rationale: "零 Python 依赖")
            ],
            actionItems: [
                ActionItem(title: "完善 MD 模板", owner: "Speaker 1", dueDateText: "2026-12-05")
            ],
            topics: [
                TopicSection(
                    title: "导出格式",
                    keyPoints: ["YAML Frontmatter", "行动项复选框"],
                    openQuestions: ["是否同步归档音频"]
                )
            ],
            tags: ["meeting", "架构"],
            relatedMeetingTitles: ["2026-11-24_周会纪要"],
            modelUsed: "MLX: Qwen3-8B-4bit"
        )
    )

    let exporter = MarkdownExporter()
    let md = exporter.render(record: record, options: MarkdownExportOptions(template: .technicalReview))

    // 验证 YAML Frontmatter 与真实姓名全局替换
    #expect(md.contains("---"))
    #expect(md.contains("title: \"Q4 架构/评审: 会议\""))
    #expect(md.contains("  - 张工"))
    #expect(md.contains("tech-review"))
    #expect(md.contains("敲定纯原生离线会议 Agent 架构，由 张工 负责验证导出。"))
    #expect(md.contains("- [ ] **@张工** 完善 MD 模板 📅 2026-12-05"))
    #expect(md.contains("## 架构与技术决策"))
    #expect(md.contains("- [[2026-11-24_周会纪要]]"))
    #expect(md.contains("> [!abstract]- 点击展开完整逐字稿（含时间轴）"))
    #expect(md.contains("> - **[00:28] 张工**：建议默认带 YAML Frontmatter"))

    // 验证文件命名清洗与磁盘落盘
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeetingAgentMDTest-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let result = try exporter.export(record: record, toDirectory: tempDir)
    #expect(!result.fileURL.lastPathComponent.contains("/"))
    #expect(!result.fileURL.lastPathComponent.contains(":"))
    #expect(result.fileURL.pathExtension == "md")
    let diskText = try String(contentsOf: result.fileURL, encoding: .utf8)
    #expect(diskText == result.markdownContent)
}

// MARK: - 2. SQLite + FTS5 MeetingStore Tests

@Test func meetingStorePersistsAndSearchesChineseAndEnglishContent() async throws {
    let dbURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("meeting-store-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: dbURL) }

    let store = try MeetingStore(databaseURL: dbURL)

    let m1 = MeetingRecord(
        title: "供应链风控复盘",
        duration: 600,
        segments: [
            TranscriptSegment(
                startTime: 1,
                endTime: 10,
                speakerID: "ME",
                text: "我们需要在 SwiftUI 中集成 Core Audio Process Tap。",
                source: .microphone
            )
        ],
        minutes: MeetingMinutes(oneLineSummary: "完成供应链复盘并确定音频架构")
    )
    let m2 = MeetingRecord(
        title: "前端样式评审",
        duration: 300,
        segments: [
            TranscriptSegment(
                startTime: 2,
                endTime: 8,
                speakerID: "ME",
                text: "确认菜单栏图标的暗色模式适配。",
                source: .microphone
            )
        ]
    )

    try await store.save(m1)
    try await store.save(m2)

    let all = try await store.fetchAll()
    #expect(all.count == 2)

    let enHits = try await store.search(query: "Process Tap")
    #expect(enHits.contains { $0.id == m1.id })

    let zhHits = try await store.search(query: "暗色模式")
    #expect(zhHits.contains { $0.id == m2.id })

    try await store.delete(id: m2.id)
    let afterDelete = try await store.fetchAll()
    #expect(afterDelete.count == 1)
    #expect(afterDelete.first?.id == m1.id)
}

// MARK: - 3. Synthetic Audio Pipeline Tests (零麦克风访问，仅使用内存合成正弦波)

@Test func syntheticAudioWriteReadResampleAndVADSegmentation() throws {
    let sampleRate = 16_000
    // 构造 5 秒合成音频：0-1s 静音，1-2.5s 440Hz 语音模拟，2.5-3.5s 静音，3.5-4.5s 660Hz 语音模拟，4.5-5s 静音
    var samples = [Float](repeating: 0, count: sampleRate * 5)
    for i in (sampleRate * 1)..<(sampleRate * 25 / 10) {
        samples[i] = 0.25 * sin(2 * .pi * 440 * Float(i) / Float(sampleRate))
    }
    for i in (sampleRate * 35 / 10)..<(sampleRate * 45 / 10) {
        samples[i] = 0.20 * sin(2 * .pi * 660 * Float(i) / Float(sampleRate))
    }

    let wavURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("synthetic-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: wavURL) }

    try AudioFileLoader.write16kMonoWAV(samples: samples, to: wavURL)
    let loaded = try AudioFileLoader.load16kMonoSamples(from: wavURL)
    #expect(abs(loaded.duration - 5.0) < 0.05)

    let windows = FluidAudioEngine.segmentSpeechWindows(samples: loaded.samples, sampleRate: loaded.sampleRate)
    #expect(windows.count == 2)

    // 验证重采样和双轨混音纯数学逻辑
    let resampled = AudioCaptureManager.linearResample(samples, fromRate: 48_000, toRate: 16_000)
    #expect(abs(resampled.count - samples.count / 3) <= 2)

    let mixed = AudioCaptureManager.mixTracks(mic: [0.5, -0.5], system: [0.5, 0.25])
    #expect(mixed.count == 2)
    #expect(mixed[0] <= 1.0 && mixed[0] > 0.7)
}

@Test func transcriptPostProcessorAlignsSpeakersAndMergesAdjacentSegments() {
    let segs = [
        TranscriptSegment(startTime: 0.0, endTime: 2.0, speakerID: "Speaker 1", text: "第一句", source: .systemAudio),
        TranscriptSegment(startTime: 2.5, endTime: 4.0, speakerID: "Speaker 1", text: "第二句", source: .systemAudio),
        TranscriptSegment(startTime: 5.0, endTime: 8.0, speakerID: "Speaker 1", text: "第三句", source: .systemAudio)
    ]
    let turns = [
        SpeakerTurn(speakerID: "Speaker 1", startTime: 0.0, endTime: 4.5),
        SpeakerTurn(speakerID: "Speaker 2", startTime: 4.8, endTime: 9.0)
    ]

    let assigned = TranscriptPostProcessor.assignSpeakers(segments: segs, turns: turns)
    let merged = TranscriptPostProcessor.mergeSortedSegments(assigned)
    #expect(merged.count == 2)
    #expect(merged[0].speakerID == "Speaker 1")
    #expect(merged[0].text == "第一句第二句")
    #expect(merged[1].speakerID == "Speaker 2")
}

// MARK: - 4. Agent Orchestrator, Think-Tag Stripping & Map-Reduce Tests

@Test func agentOrchestratorParsesQwenThinkOutputAndSupportsMapReduce() async throws {
    let dbURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("orchestrator-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: dbURL) }
    let store = try MeetingStore(databaseURL: dbURL)

    // 先存一条历史会议验证 RAG 注入
    let oldMeeting = MeetingRecord(
        title: "离线会议方案初稿",
        segments: [
            TranscriptSegment(startTime: 0, endTime: 5, speakerID: "ME", text: "初稿讨论离线会议方案。", source: .microphone)
        ]
    )
    try await store.save(oldMeeting)

    // 构造一段较长逐字稿触发 Map-Reduce（mock 上下文设为 1800 字符）
    let longLine = String(repeating: "讨论离线会议纪要细节与测试方案。", count: 40)
    let segments = (0..<6).map { i in
        TranscriptSegment(
            startTime: TimeInterval(i * 20),
            endTime: TimeInterval(i * 20 + 18),
            speakerID: i % 2 == 0 ? "ME" : "Speaker 1",
            text: longLine,
            source: i % 2 == 0 ? .microphone : .systemAudio
        )
    }
    let current = MeetingRecord(title: "离线会议方案终审", duration: 120, segments: segments)

    let mockLLM = MockLLMEngine(contextWindowChars: 1800) { request in
        if request.systemPrompt.contains("会议信息压缩助手") {
            return "- 阶段摘要：确认纯 Swift 原生与 Markdown 导出。"
        }
        return """
        <think>
        需要汇总各分段摘要并生成合法 JSON。
        </think>
        ```json
        {
          "oneLineSummary": "终审通过纯原生离线会议 Agent 方案。",
          "tags": ["meeting", "离线Agent"],
          "decisions": [{"summary": "导出统一使用 Markdown", "rationale": "便于 Obsidian 管理"}],
          "actionItems": [{"title": "交付 MVP 安装包", "owner": "ME", "dueDateText": "2026-12-05"}],
          "topics": [{"title": "工程架构", "keyPoints": ["SwiftUI + CoreAudio + MLX"], "openQuestions": []}]
        }
        ```
        """
    }

    let orchestrator = MeetingAgentOrchestrator(store: store)
    let (minutes, proposals) = try await orchestrator.generateMinutes(
        for: current,
        template: .standard,
        engine: mockLLM
    )

    let calls = await mockLLM.callCount()
    #expect(calls >= 3) // 多次 Map 分块压缩 + 1 次 Reduce 汇总
    #expect(minutes.oneLineSummary == "终审通过纯原生离线会议 Agent 方案。")
    #expect(minutes.decisions.count == 1)
    #expect(minutes.actionItems.count == 1)
    #expect(proposals.count == 1)
    #expect(proposals.first?.kind == .createReminder)
    #expect(proposals.first?.status == .pending)
}

@Test func agentChatExtractsToolProposalsCleanly() {
    let raw = """
    <think>用户要求创建提醒。</think>
    好的，已为你整理提醒事项提案，请确认后写入系统提醒事项。
    ```json
    {"proposals":[{"kind":"createReminder","title":"提交架构文档","detail":"会议确认项","dueDateISO":"2026-12-05T10:00:00+08:00"}]}
    ```
    """
    let (reply, proposals) = MeetingPromptBuilder.parseToolProposals(from: raw)
    #expect(!reply.contains("<think>"))
    #expect(!reply.contains("```json"))
    #expect(reply.contains("已为你整理提醒事项提案"))
    #expect(proposals.count == 1)
    #expect(proposals[0].kind == .createReminder)
    #expect(proposals[0].title == "提交架构文档")
}

// MARK: - 5. ModelScope URL Parsing & File Pattern Matching Tests

@Test func modelScopeURLParserAndGlobMatcher() throws {
    let fullURL = try ModelScopeRepoReference.parse("https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit")
    #expect(fullURL.baseURL == "https://modelscope.cn")
    #expect(fullURL.repoID == "Qwen/Qwen3-8B-MLX-4bit")
    #expect(fullURL.fileDownloadURL(for: "config.json")?.absoluteString == "https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit/resolve/master/config.json")

    let filesSubpage = try ModelScopeRepoReference.parse("https://www.modelscope.cn/models/mlx-community/Qwen3-8B-4bit/files")
    #expect(filesSubpage.repoID == "mlx-community/Qwen3-8B-4bit")

    let shortID = try ModelScopeRepoReference.parse("Qwen/Qwen3-14B-MLX-4bit")
    #expect(shortID.baseURL == "https://modelscope.cn")
    #expect(shortID.repoID == "Qwen/Qwen3-14B-MLX-4bit")

    // 回归测试：绝不能把本地文件系统路径误解析为 ModelScope repoID（如 /Users/bbc/... -> Users/bbc）
    #expect(throws: ModelScopeDownloadError.self) {
        _ = try ModelScopeRepoReference.parse("/Users/bbc/.cache/huggingface/hub/models--mlx-community--Qwen3-0.6B-bf16")
    }
    #expect(throws: ModelScopeDownloadError.self) {
        _ = try ModelScopeRepoReference.parse("~/models/Qwen3-8B")
    }

    #expect(ModelScopeDownloader.matches(path: "model-00001-of-00002.safetensors", patterns: ["*.safetensors", "*.json"]))
    #expect(ModelScopeDownloader.matches(path: "tokenizer_config.json", patterns: ["*.safetensors", "*.json"]))
    #expect(!ModelScopeDownloader.matches(path: "README.md", patterns: ["*.safetensors", "*.json"]))
}

// MARK: - 6. Real Local SenseVoice Offline Transcription Verification (仅用合成文件，零麦克风)

@Test func fluidAudioLocalSenseVoiceTranscribesSyntheticChineseWAV() async throws {
    let wavURL = URL(fileURLWithPath: "/tmp/meeting_tts_zh.wav")
    let status = FluidAudioEngine.inspectModelStatus()
    guard FileManager.default.fileExists(atPath: wavURL.path), status.senseVoiceReady else {
        return
    }

    let engine = FluidAudioEngine()
    let segments = try await engine.transcribeFile(
        url: wavURL,
        source: .importedFile,
        defaultSpeakerID: "ME",
        enableDiarization: false,
        localeIdentifier: "zh-CN",
        onProgress: nil
    )
    let joined = segments.map(\.text).joined(separator: " ")
    print("SenseVoice real transcript:", joined)
    #expect(!segments.isEmpty)
    #expect(joined.contains("会议") || joined.contains("评审") || joined.contains("导出"))
}

// MARK: - 7. v0.2.0 Refactor Verification Tests (零麦克风、纯内存与磁盘测试)

@Test func streamingWAVWriterStreamsToDiskWithConstantMemory() throws {
    let tempURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("stream-writer-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: tempURL) }

    let writer = try StreamingWAVWriter(url: tempURL)
    let chunk1 = (0..<8000).map { i in 0.3 * sin(2 * Float.pi * 440 * Float(i) / 16_000) }
    let chunk2 = (0..<8000).map { i in 0.1 * sin(2 * Float.pi * 880 * Float(i) / 16_000) }

    writer.append(chunk1)
    writer.append(chunk2)
    writer.close()

    let stats = writer.snapshotStats()
    #expect(stats.totalFrames == 16_000)
    #expect(stats.peakRMS > 0.15)

    let loaded = try AudioFileLoader.load16kMonoSamples(from: tempURL)
    #expect(abs(loaded.duration - 1.0) < 0.02)
}

@Test func markdownExporterSupportsNotesBookmarksStarsOverrideAndBatchExport() throws {
    let fixedDate = Date(timeIntervalSince1970: 1_764_568_800)
    let m1 = MeetingRecord(
        title: "产品周会",
        createdAt: fixedDate,
        duration: 600,
        segments: [
            TranscriptSegment(
                startTime: 15,
                endTime: 22,
                speakerID: "ME",
                text: "这句结论非常重要。",
                source: .microphone,
                isStarred: true
            )
        ],
        userNotes: "老板强调周五前必须发版。",
        bookmarks: [MeetingBookmark(timestamp: 15, label: "关键发版节点")],
        minutes: MeetingMinutes(suggestedTitle: "V2 发版周会", oneLineSummary: "周五发版")
    )
    var m2 = MeetingRecord(
        title: "产品周会", // 同时间同标题，验证批量导出防重名覆盖
        createdAt: fixedDate,
        duration: 300
    )
    m2.customMarkdownOverride = "# 手动微调版纪要\n\n已人工确认。"

    let exporter = MarkdownExporter()
    let rendered = exporter.render(record: m1)
    #expect(rendered.contains("## 会中随手记与重点打点"))
    #expect(rendered.contains("老板强调周五前必须发版"))
    #expect(rendered.contains("关键发版节点"))
    #expect(rendered.contains("⭐"))

    let batchDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("batch-md-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: batchDir) }

    let exportedURLs = try exporter.exportAll(records: [m1, m2], toDirectory: batchDir)
    #expect(exportedURLs.count == 2)
    #expect(Set(exportedURLs.map(\.lastPathComponent)).count == 2)

    let secondContent = try String(contentsOf: exportedURLs[1], encoding: .utf8)
    #expect(secondContent.contains("# 手动微调版纪要"))
}

@Test func storeIndexesUserNotesAndSuggestedTitleParsedByOrchestrator() async throws {
    let dbURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("store-v2-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: dbURL) }

    let store = try MeetingStore(databaseURL: dbURL)
    let record = MeetingRecord(
        title: "会议记录 12-01 23:00",
        segments: [
            TranscriptSegment(startTime: 1, endTime: 6, speakerID: "ME", text: "讨论 100%_纯离线架构演进。", source: .microphone)
        ],
        userNotes: "特别备忘：使用 StreamingWAVWriter 防丢录音",
        bookmarks: [MeetingBookmark(timestamp: 3, label: "流式写盘决策")]
    )
    try await store.save(record)

    let noteHits = try await store.search(query: "StreamingWAVWriter")
    #expect(noteHits.contains { $0.id == record.id })

    let specialCharHits = try await store.search(query: "100%_纯离线")
    #expect(specialCharHits.contains { $0.id == record.id })

    let mockLLM = MockLLMEngine { req in
        // 确认随手记与打点被注入了 Prompt
        #expect(req.userPrompt.contains("StreamingWAVWriter"))
        #expect(req.userPrompt.contains("流式写盘决策"))
        return """
        {
          "suggestedTitle": "纯离线流式录音架构评审",
          "oneLineSummary": "确定采用 StreamingWAVWriter 边录边写盘。",
          "tags": ["meeting"],
          "decisions": [],
          "actionItems": [],
          "topics": []
        }
        """
    }

    let orchestrator = MeetingAgentOrchestrator(store: store)
    let (minutes, _) = try await orchestrator.generateMinutes(
        for: record,
        template: .standard,
        engine: mockLLM
    )
    #expect(minutes.suggestedTitle == "纯离线流式录音架构评审")
    #expect(record.hasDefaultPlaceholderTitle == true)
}

// MARK: - 8. v0.2.2 OpenAI & Anthropic/Claude Code Compatible API Engine Tests (纯离线解析测试，零麦克风)

@Test func compatibleAPIEngineResolvesEndpointsAndParsesBothProtocols() throws {
    // 1. Anthropic / Claude Code 端点智能拼接
    let claudeLocal = try CompatibleAPILLMEngine.resolveEndpointURL(
        baseURL: "http://127.0.0.1:1234",
        style: .anthropicCompatible
    )
    #expect(claudeLocal.absoluteString == "http://127.0.0.1:1234/v1/messages")

    let claudeWithV1 = try CompatibleAPILLMEngine.resolveEndpointURL(
        baseURL: "http://127.0.0.1:1234/v1/",
        style: .anthropicCompatible
    )
    #expect(claudeWithV1.absoluteString == "http://127.0.0.1:1234/v1/messages")

    // 2. OpenAI 兼容端点智能拼接（支持 /v1、根路径及 /v4 自定义网关）
    let openAILocalV1 = try CompatibleAPILLMEngine.resolveEndpointURL(
        baseURL: "http://127.0.0.1:1234/v1",
        style: .openAICompatible
    )
    #expect(openAILocalV1.absoluteString == "http://127.0.0.1:1234/v1/chat/completions")

    let openAILocalRoot = try CompatibleAPILLMEngine.resolveEndpointURL(
        baseURL: "http://127.0.0.1:1234",
        style: .openAICompatible
    )
    #expect(openAILocalRoot.absoluteString == "http://127.0.0.1:1234/v1/chat/completions")

    let openAICustomV4 = try CompatibleAPILLMEngine.resolveEndpointURL(
        baseURL: "https://open.bigmodel.cn/api/paas/v4",
        style: .openAICompatible
    )
    #expect(openAICustomV4.absoluteString == "https://open.bigmodel.cn/api/paas/v4/chat/completions")

    // 3. /v1/models 发现地址拼接
    let modelsFromRoot = try CompatibleAPILLMEngine.resolveModelsURL(baseURL: "http://127.0.0.1:1234")
    #expect(modelsFromRoot.absoluteString == "http://127.0.0.1:1234/v1/models")
    let modelsFromV1 = try CompatibleAPILLMEngine.resolveModelsURL(baseURL: "http://127.0.0.1:1234/v1")
    #expect(modelsFromV1.absoluteString == "http://127.0.0.1:1234/v1/models")

    // 4. 非流式响应体解析（含 thinking 块过滤）
    let openAIJSON = """
    {"choices":[{"message":{"role":"assistant","reasoning_content":"先思考","content":"最终总结结论"}}]}
    """.data(using: .utf8)!
    let parsedOpenAI = try CompatibleAPILLMEngine.parseNonStreamingBody(data: openAIJSON, style: .openAICompatible)
    #expect(parsedOpenAI == "最终总结结论")

    let anthropicJSON = """
    {"content":[{"type":"thinking","thinking":"思考过程"},{"type":"text","text":"Claude Code 兼容总结"}]}
    """.data(using: .utf8)!
    let parsedAnthropic = try CompatibleAPILLMEngine.parseNonStreamingBody(data: anthropicJSON, style: .anthropicCompatible)
    #expect(parsedAnthropic == "Claude Code 兼容总结")

    // 5. SSE 流式增量行解析
    let openAISSE = #"{"choices":[{"delta":{"content":"流式片段A"}}]}"#
    #expect(CompatibleAPILLMEngine.parseSSEDataLine(openAISSE, style: .openAICompatible) == "流式片段A")

    let anthropicSSE = #"{"type":"content_block_delta","delta":{"type":"text_delta","text":"流式片段B"}}"#
    #expect(CompatibleAPILLMEngine.parseSSEDataLine(anthropicSSE, style: .anthropicCompatible) == "流式片段B")

    // 6. Think 开关请求载荷校验（覆盖本地 127.0.0.1:1234 双协议、官方 Anthropic 及智谱网关）
    let sampleReq = LLMGenerationRequest(systemPrompt: "sys", userPrompt: "hi", maxTokens: 256, temperature: 0.2)

    let claudeLocalThinkOff = CompatibleAPILLMEngine.buildRequestPayload(
        style: .anthropicCompatible,
        baseURL: "http://127.0.0.1:1234",
        modelName: "axis_model",
        request: sampleReq,
        stream: false,
        enableThinking: false
    )
    #expect((claudeLocalThinkOff["thinking"] as? [String: Any])?["type"] as? String == "disabled")
    #expect((claudeLocalThinkOff["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"] == false)

    let claudeLocalThinkOn = CompatibleAPILLMEngine.buildRequestPayload(
        style: .anthropicCompatible,
        baseURL: "http://127.0.0.1:1234",
        modelName: "axis_model",
        request: sampleReq,
        stream: false,
        enableThinking: true
    )
    let thinkingDict = claudeLocalThinkOn["thinking"] as? [String: Any]
    let budget = thinkingDict?["budget_tokens"] as? Int ?? 0
    let maxTok = claudeLocalThinkOn["max_tokens"] as? Int ?? 0
    #expect(thinkingDict?["type"] as? String == "enabled")
    #expect(budget >= 1024)
    #expect(maxTok > budget)
    #expect((claudeLocalThinkOn["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"] == true)

    let officialAnthropicThinkOn = CompatibleAPILLMEngine.buildRequestPayload(
        style: .anthropicCompatible,
        baseURL: "https://api.anthropic.com",
        modelName: "claude-sonnet-4-6",
        request: sampleReq,
        stream: true,
        enableThinking: true
    )
    #expect(officialAnthropicThinkOn["chat_template_kwargs"] == nil)
    #expect(officialAnthropicThinkOn["temperature"] as? Float == 1.0)

    let openAILocalThinkOff = CompatibleAPILLMEngine.buildRequestPayload(
        style: .openAICompatible,
        baseURL: "http://127.0.0.1:1234/v1",
        modelName: "axis_model",
        request: sampleReq,
        stream: false,
        enableThinking: false
    )
    #expect(openAILocalThinkOff["enable_thinking"] as? Bool == false)
    #expect((openAILocalThinkOff["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"] == false)

    let openAILocalThinkOn = CompatibleAPILLMEngine.buildRequestPayload(
        style: .openAICompatible,
        baseURL: "http://127.0.0.1:1234/v1",
        modelName: "axis_model",
        request: sampleReq,
        stream: false,
        enableThinking: true
    )
    #expect(openAILocalThinkOn["enable_thinking"] as? Bool == true)
    #expect((openAILocalThinkOn["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"] == true)

    // 7. SSE 思考增量与正文增量分离解析
    let openAIThinkSSE = #"{"choices":[{"delta":{"reasoning_content":"思考片段"}}]}"#
    #expect(CompatibleAPILLMEngine.parseSSEStreamPiece(openAIThinkSSE, style: .openAICompatible).thinkingDelta == "思考片段")
    let anthropicThinkSSE = #"{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"思考B"}}"#
    #expect(CompatibleAPILLMEngine.parseSSEStreamPiece(anthropicThinkSSE, style: .anthropicCompatible).thinkingDelta == "思考B")
}
