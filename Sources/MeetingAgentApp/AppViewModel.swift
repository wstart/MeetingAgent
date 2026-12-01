import AppKit
import Foundation
import MeetingAgentCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppViewModel: ObservableObject {
    @Published var meetings: [MeetingRecord] = []
    @Published var selectedMeetingID: UUID?
    @Published var searchQuery: String = ""
    @Published var settings: AppSettings = SettingsStorage.load()
    @Published var discoveredMLXModels: [LocalMLXModelCandidate] = AppSettings.discoverLocalMLXModels()

    // Recording State
    @Published var isRecording: Bool = false
    @Published var captureSystemAudio: Bool = true
    @Published var micLevel: Float = 0
    @Published var systemLevel: Float = 0
    @Published var recordingElapsed: TimeInterval = 0
    @Published var systemSilenceWarning: Bool = false

    // Pipeline State
    @Published var isBusy: Bool = false
    @Published var statusMessage: String = "就绪（纯离线模式）"
    @Published var progressValue: Double = 0
    @Published var streamingMinutesPreview: String = ""
    @Published var errorBanner: String?
    @Published var toastMessage: String?

    // Agent Chat
    @Published var chatInput: String = ""
    @Published var isChatGenerating: Bool = false

    // ModelScope Download State
    @Published var modelScopeDownloadURL: String = "https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit"
    @Published var isDownloadingModel: Bool = false
    @Published var modelDownloadProgress: Double = 0
    @Published var modelDownloadStatus: String = ""

    // FluidAudio ASR Model State (hfd / hf-mirror)
    @Published var fluidAudioStatus: FluidAudioModelStatus = FluidAudioEngine.inspectModelStatus()
    @Published var isDownloadingASRModel: Bool = false
    @Published var asrDownloadStatus: String = ""

    private let captureManager = AudioCaptureManager()
    private let appleSpeechEngine = AppleSpeechEngine()
    private let fluidAudioEngine = FluidAudioEngine()
    private let appleLLMEngine = AppleFoundationLLMEngine()
    private let markdownExporter = MarkdownExporter()

    private var mlxLLMEngine: MLXLLMEngine?
    private var store: MeetingStore?
    private var orchestrator: MeetingAgentOrchestrator?

    private var activeRecordingMeetingID: UUID?

    init() {
        bootstrapStore()
        fluidAudioStatus = FluidAudioEngine.inspectModelStatus(
            customSenseVoiceDirectory: settings.customSenseVoiceDirectory
        )
        Task {
            await fluidAudioEngine.configure(
                registryBaseURL: settings.fluidAudioRegistryURL,
                customSenseVoiceDirectory: settings.customSenseVoiceDirectory
            )
        }
    }

    var selectedMeeting: MeetingRecord? {
        guard let id = selectedMeetingID else { return nil }
        return meetings.first { $0.id == id }
    }

    var filteredMeetings: [MeetingRecord] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return meetings }
        return meetings.filter { record in
            record.title.lowercased().contains(q)
            || (record.minutes?.oneLineSummary.lowercased().contains(q) ?? false)
            || record.plainTranscriptText.lowercased().contains(q)
        }
    }

    private func bootstrapStore() {
        do {
            let db = try MeetingStore()
            self.store = db
            self.orchestrator = MeetingAgentOrchestrator(store: db)
            Task {
                await reloadMeetings()
            }
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func reloadMeetings() async {
        guard let store else { return }
        do {
            let loaded = try await store.fetchAll()
            self.meetings = loaded
            if selectedMeetingID == nil {
                selectedMeetingID = loaded.first?.id
            }
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func saveSettings() {
        SettingsStorage.save(settings)
        refreshFluidAudioStatus()
        Task {
            await fluidAudioEngine.configure(
                registryBaseURL: settings.fluidAudioRegistryURL,
                customSenseVoiceDirectory: settings.customSenseVoiceDirectory
            )
        }
        // 若 MLX 模型路径或 ModelScope 源改变，重置缓存的容器以便下次重新加载
        if let current = mlxLLMEngine,
           current.modelIDOrPath != settings.mlxModelIDOrPath || current.modelScopeBaseURL != settings.modelScopeBaseURL {
            Task { await current.unload() }
            mlxLLMEngine = nil
        }
        showToast("设置已保存")
    }

    func refreshFluidAudioStatus() {
        fluidAudioStatus = FluidAudioEngine.inspectModelStatus(
            customSenseVoiceDirectory: settings.customSenseVoiceDirectory
        )
    }

    func chooseCustomSenseVoiceDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择本地 SenseVoiceSmall CoreML 模型目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            settings.customSenseVoiceDirectory = url.path
            saveSettings()
        }
    }

    func downloadFluidAudioModelsViaHFD() {
        guard !isDownloadingASRModel else { return }
        isDownloadingASRModel = true
        asrDownloadStatus = "准备通过 hfd (\(settings.fluidAudioRegistryURL)) 高速下载语音模型..."
        errorBanner = nil

        let endpoint = settings.fluidAudioRegistryURL
        let includeDiarizer = settings.enableDiarization
        Task {
            do {
                let status = try await fluidAudioEngine.downloadModels(
                    registryBaseURL: endpoint,
                    includeDiarizer: includeDiarizer
                ) { [weak self] msg in
                    Task { @MainActor in
                        self?.asrDownloadStatus = msg
                    }
                }
                self.isDownloadingASRModel = false
                self.fluidAudioStatus = status
                self.asrDownloadStatus = "语音转写模型已下载完成，现已支持 100% 离线转写"
                self.showToast("语音转写模型已就绪")
            } catch {
                self.isDownloadingASRModel = false
                self.asrDownloadStatus = "下载失败：\(error.localizedDescription)"
                self.errorBanner = error.localizedDescription
            }
        }
    }

    func downloadCurrentModelFromModelScope() {
        guard !isDownloadingModel else { return }
        let target = modelScopeDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            errorBanner = "请先填写 ModelScope 模型链接（例如 https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit）"
            return
        }
        isDownloadingModel = true
        modelDownloadProgress = 0
        modelDownloadStatus = "正在连接 ModelScope 获取文件列表..."
        errorBanner = nil

        let engine = MLXLLMEngine(
            modelIDOrPath: target,
            modelScopeBaseURL: settings.modelScopeBaseURL
        )
        Task {
            do {
                let localURL = try await engine.preDownloadFromModelScope { [weak self] fraction in
                    Task { @MainActor in
                        self?.modelDownloadProgress = fraction
                        let pct = Int((fraction * 100).rounded())
                        self?.modelDownloadStatus = "正在从 ModelScope 下载模型权重：\(pct)%"
                    }
                }
                self.isDownloadingModel = false
                self.modelDownloadProgress = 1.0
                self.modelDownloadStatus = "下载完成：\(localURL.lastPathComponent)"
                self.settings.mlxModelIDOrPath = localURL.path
                self.refreshLocalMLXModels()
                self.saveSettings()
                self.showToast("已从 ModelScope 下载并切换到本地离线模型")
            } catch {
                self.isDownloadingModel = false
                self.modelDownloadStatus = "下载失败：\(error.localizedDescription)"
                self.errorBanner = error.localizedDescription
            }
        }
    }

    func refreshLocalMLXModels() {
        discoveredMLXModels = AppSettings.discoverLocalMLXModels()
    }

    // MARK: - Recording

    func toggleRecording() {
        if isRecording {
            Task { await stopRecordingAndProcess() }
        } else {
            Task { await startRecording() }
        }
    }

    func startRecording() async {
        errorBanner = nil
        do {
            let meetingID = UUID()
            activeRecordingMeetingID = meetingID
            try await captureManager.startRecording(captureSystemAudio: captureSystemAudio) { [weak self] snapshot in
                Task { @MainActor in
                    guard let self else { return }
                    self.micLevel = snapshot.micLevel
                    self.systemLevel = snapshot.systemLevel
                    self.recordingElapsed = snapshot.elapsedSeconds
                    self.systemSilenceWarning = snapshot.systemSilenceWarning
                }
            }
            isRecording = true
            recordingElapsed = 0
            systemSilenceWarning = false
            statusMessage = captureSystemAudio ? "正在双轨录音（麦克风 + 系统音频）..." : "正在录音（仅麦克风）..."
        } catch {
            activeRecordingMeetingID = nil
            errorBanner = error.localizedDescription
        }
    }

    func stopRecordingAndProcess() async {
        guard isRecording else { return }
        let meetingID = activeRecordingMeetingID ?? UUID()
        let audioDir = AppSettings.appSupportDirectory().appendingPathComponent("Audio", isDirectory: true)

        do {
            let recorded = try captureManager.stopRecording(outputDirectory: audioDir, meetingID: meetingID)
            isRecording = false
            micLevel = 0
            systemLevel = 0

            let df = DateFormatter()
            df.dateFormat = "MM-dd HH:mm"
            var record = MeetingRecord(
                id: meetingID,
                title: "会议记录 \(df.string(from: Date()))",
                createdAt: Date(),
                duration: recorded.duration,
                audioFilePath: recorded.mixedFileURL.path
            )
            upsertMeetingInMemory(record)
            selectedMeetingID = record.id
            try await store?.save(record)

            if recorded.micAppearedSilent && recorded.systemAudioAppearedSilent {
                errorBanner = "本次录音双轨均为静音（0 音量），请检查「系统设置 → 声音 → 输入设备」及麦克风/系统音频录制权限。"
            } else if recorded.micAppearedSilent {
                showToast("未捕获到麦克风声音，请检查默认输入设备或麦克风是否静音。")
            } else if recorded.systemAudioAppearedSilent && captureSystemAudio {
                showToast("未捕获到系统音频，若需录制对方声音请在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」授权。")
            }

            // 离线转写（双轨分别转写再按时间轴归并）
            isBusy = true
            progressValue = 0.05
            statusMessage = "开始离线语音转写..."
            defer {
                isBusy = false
                progressValue = 0
            }

            let engine = activeTranscriptionEngine()
            var combinedSegments: [TranscriptSegment] = []

            if let micURL = recorded.micFileURL {
                let micSegs = try await engine.transcribeFile(
                    url: micURL,
                    source: .microphone,
                    defaultSpeakerID: "ME",
                    enableDiarization: false,
                    localeIdentifier: settings.speechLocaleIdentifier
                ) { [weak self] prog in
                    Task { @MainActor in
                        self?.statusMessage = "[麦克风] \(prog.stage)"
                        self?.progressValue = prog.fractionCompleted * 0.45
                    }
                }
                combinedSegments.append(contentsOf: micSegs)
            }

            if let sysURL = recorded.systemFileURL {
                let sysSegs = try await engine.transcribeFile(
                    url: sysURL,
                    source: .systemAudio,
                    defaultSpeakerID: "Speaker 1",
                    enableDiarization: settings.enableDiarization,
                    localeIdentifier: settings.speechLocaleIdentifier
                ) { [weak self] prog in
                    Task { @MainActor in
                        self?.statusMessage = "[对方音轨] \(prog.stage)"
                        self?.progressValue = 0.45 + prog.fractionCompleted * 0.45
                    }
                }
                combinedSegments.append(contentsOf: sysSegs)
            }

            record.segments = TranscriptPostProcessor.mergeSortedSegments(combinedSegments)
            upsertMeetingInMemory(record)
            try await store?.save(record)

            // 错峰卸载 ANE ASR 模型释放内存
            await fluidAudioEngine.unload()

            if !record.segments.isEmpty {
                statusMessage = "转写完成，正在由离线 Agent 生成会议纪要..."
                await generateMinutesForSelectedMeeting()
            } else {
                statusMessage = "录音已保存（未检测到清晰语音，可手动重新转写）"
            }
        } catch {
            isRecording = false
            errorBanner = error.localizedDescription
            statusMessage = "处理失败"
        }
    }

    // MARK: - Re-transcribe Existing Meeting Audio

    func retranscribeSelectedMeeting() async {
        guard var record = selectedMeeting,
              let audioPath = record.audioFilePath,
              FileManager.default.fileExists(atPath: audioPath) else {
            errorBanner = "该会议没有关联的本地音频文件，无法重新转写"
            return
        }
        errorBanner = nil
        isBusy = true
        progressValue = 0.05
        statusMessage = "正在重新离线转写..."
        defer {
            isBusy = false
            progressValue = 0
        }

        do {
            let engine = activeTranscriptionEngine()
            let segs = try await engine.transcribeFile(
                url: URL(fileURLWithPath: audioPath),
                source: .importedFile,
                defaultSpeakerID: "ME",
                enableDiarization: settings.enableDiarization,
                localeIdentifier: settings.speechLocaleIdentifier
            ) { [weak self] prog in
                Task { @MainActor in
                    self?.statusMessage = prog.stage
                    self?.progressValue = prog.fractionCompleted
                }
            }
            record.segments = segs
            upsertMeetingInMemory(record)
            try await store?.save(record)
            if segs.isEmpty {
                errorBanner = "转写结果为空：请检查该音频文件是否包含人声（非纯静音）。"
            } else {
                statusMessage = "重新转写完成（共 \(segs.count) 段）"
                showToast("已重新转写完成，共 \(segs.count) 段")
            }
        } catch {
            errorBanner = error.localizedDescription
            statusMessage = "重新转写失败"
        }
    }

    // MARK: - Import Existing Audio File

    func importAudioFile() {
        let panel = NSOpenPanel()
        panel.title = "选择本地会议录音文件"
        panel.allowedContentTypes = [.audio, .mpeg4Audio, .wav, .mp3]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await processImportedAudio(url: url) }
    }

    func processImportedAudio(url: URL) async {
        errorBanner = nil
        isBusy = true
        progressValue = 0.05
        statusMessage = "导入本地音频：\(url.lastPathComponent)"
        defer {
            isBusy = false
            progressValue = 0
        }

        do {
            let loaded = try AudioFileLoader.load16kMonoSamples(from: url)
            let meetingID = UUID()
            let title = url.deletingPathExtension().lastPathComponent
            var record = MeetingRecord(
                id: meetingID,
                title: title.isEmpty ? "导入会议录音" : title,
                createdAt: Date(),
                duration: loaded.duration,
                audioFilePath: url.path
            )
            upsertMeetingInMemory(record)
            selectedMeetingID = record.id
            try await store?.save(record)

            let engine = activeTranscriptionEngine()
            let segs = try await engine.transcribeFile(
                url: url,
                source: .importedFile,
                defaultSpeakerID: "Speaker 1",
                enableDiarization: settings.enableDiarization,
                localeIdentifier: settings.speechLocaleIdentifier
            ) { [weak self] prog in
                Task { @MainActor in
                    self?.statusMessage = prog.stage
                    self?.progressValue = prog.fractionCompleted
                }
            }

            record.segments = segs
            upsertMeetingInMemory(record)
            try await store?.save(record)
            await fluidAudioEngine.unload()

            statusMessage = "转写完成（共 \(segs.count) 段），点击「生成纪要」或自动生成中..."
            if !segs.isEmpty {
                await generateMinutesForSelectedMeeting()
            }
        } catch {
            errorBanner = error.localizedDescription
            statusMessage = "导入转写失败"
        }
    }

    // MARK: - Create Demo Meeting (Quick Verification)

    func createSampleMeeting() {
        let sample = MeetingRecord(
            title: "纯原生离线会议 Agent 架构评审",
            createdAt: Date(),
            duration: 1840,
            segments: [
                TranscriptSegment(
                    startTime: 5,
                    endTime: 22,
                    speakerID: "ME",
                    text: "今天我们敲定 MacBook 离线会议纪要 Agent 的最终方案，核心原则是纯 Swift 原生、零 Python 依赖、100% 离线。",
                    source: .microphone
                ),
                TranscriptSegment(
                    startTime: 24,
                    endTime: 46,
                    speakerID: "Speaker 1",
                    text: "音频采集直接用 Core Audio Process Tap 抓系统音，加上 AVAudioEngine 抓麦克风，这样不用装 BlackHole 虚拟声卡。",
                    source: .systemAudio
                ),
                TranscriptSegment(
                    startTime: 48,
                    endTime: 71,
                    speakerID: "Speaker 2",
                    text: "我同意。转写这块建议默认 FluidAudio 的 SenseVoice 跑在 ANE 上省电，大模型用 mlx-swift-lm 直接加载本地 Qwen3 权重。",
                    source: .systemAudio
                ),
                TranscriptSegment(
                    startTime: 74,
                    endTime: 96,
                    speakerID: "ME",
                    text: "好，那就拍板这个架构。导出必须原生支持 Markdown 文档，带 YAML Frontmatter 和 Obsidian 折叠逐字稿。周五前完成 MVP 联调。",
                    source: .microphone
                )
            ],
            speakerAliases: ["ME": "我", "Speaker 1": "张工", "Speaker 2": "李工"]
        )
        upsertMeetingInMemory(sample)
        selectedMeetingID = sample.id
        Task { try? await store?.save(sample) }
        showToast("已创建示例会议，可直接体验离线 Agent 生成纪要与 MD 导出")
    }

    // MARK: - Agent Minutes & Chat

    func generateMinutesForSelectedMeeting() async {
        guard var record = selectedMeeting, let orchestrator else { return }
        errorBanner = nil
        isBusy = true
        streamingMinutesPreview = ""
        statusMessage = "离线 Agent 启动中..."
        defer {
            isBusy = false
            streamingMinutesPreview = ""
        }

        do {
            let engine = activeLLMEngine()
            let (minutes, proposals) = try await orchestrator.generateMinutes(
                for: record,
                template: settings.markdownTemplate,
                engine: engine
            ) { [weak self] progress in
                Task { @MainActor in
                    self?.statusMessage = progress.stage
                    if !progress.streamingPreview.isEmpty {
                        self?.streamingMinutesPreview = progress.streamingPreview
                    }
                }
            }

            record.minutes = minutes
            record.toolProposals = proposals
            upsertMeetingInMemory(record)
            try await store?.save(record)

            if settings.autoExportMarkdownAfterMinutes {
                exportMarkdownToDefaultDirectory(for: record)
            } else {
                statusMessage = "纪要已生成（\(minutes.modelUsed)）"
            }
        } catch {
            errorBanner = error.localizedDescription
            statusMessage = "生成纪要失败"
        }
    }

    func sendChatQuestion() async {
        let question = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, var record = selectedMeeting, let orchestrator else { return }

        chatInput = ""
        errorBanner = nil
        isChatGenerating = true
        defer { isChatGenerating = false }

        record.chatHistory.append(AgentChatMessage(role: .user, content: question))
        let assistantMsgID = UUID()
        record.chatHistory.append(AgentChatMessage(id: assistantMsgID, role: .assistant, content: "思考中..."))
        upsertMeetingInMemory(record)

        do {
            let engine = activeLLMEngine()
            final class ChatAccumulator: @unchecked Sendable {
                private let lock = NSLock()
                private var text = ""
                func append(_ chunk: String) -> String {
                    lock.withLock {
                        text += chunk
                        return text
                    }
                }
            }
            let accumulator = ChatAccumulator()
            let (reply, newProposals) = try await orchestrator.askAgent(
                question: question,
                record: record,
                engine: engine
            ) { [weak self] token in
                let snapshot = accumulator.append(token)
                Task { @MainActor in
                    self?.updateAssistantMessage(meetingID: record.id, messageID: assistantMsgID, content: snapshot)
                }
            }

            if var latest = meetings.first(where: { $0.id == record.id }) {
                if let idx = latest.chatHistory.firstIndex(where: { $0.id == assistantMsgID }) {
                    latest.chatHistory[idx].content = reply
                }
                if !newProposals.isEmpty {
                    latest.toolProposals.append(contentsOf: newProposals)
                }
                upsertMeetingInMemory(latest)
                try await store?.save(latest)
            }
        } catch {
            updateAssistantMessage(
                meetingID: record.id,
                messageID: assistantMsgID,
                content: "执行失败：\(error.localizedDescription)"
            )
            errorBanner = error.localizedDescription
        }
    }

    func approveProposal(_ proposal: AgentToolProposal) async {
        guard var record = selectedMeeting, let orchestrator else { return }
        let executed = await orchestrator.approveAndExecute(
            proposal: proposal,
            record: record,
            settings: settings
        )
        if let idx = record.toolProposals.firstIndex(where: { $0.id == proposal.id }) {
            record.toolProposals[idx] = executed
        }
        upsertMeetingInMemory(record)
        try? await store?.save(record)
        if let msg = executed.resultMessage {
            showToast(msg)
        }
    }

    func rejectProposal(_ proposal: AgentToolProposal) {
        guard var record = selectedMeeting else { return }
        if let idx = record.toolProposals.firstIndex(where: { $0.id == proposal.id }) {
            record.toolProposals[idx].status = .rejected
            upsertMeetingInMemory(record)
            Task { try? await store?.save(record) }
        }
    }

    // MARK: - Editing & Speaker Alias

    func updateMeetingTitle(_ newTitle: String) {
        guard var record = selectedMeeting else { return }
        record.title = newTitle
        upsertMeetingInMemory(record)
        Task { try? await store?.save(record) }
    }

    func updateSpeakerAlias(speakerID: String, alias: String) {
        guard var record = selectedMeeting else { return }
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            record.speakerAliases.removeValue(forKey: speakerID)
        } else {
            record.speakerAliases[speakerID] = trimmed
        }
        upsertMeetingInMemory(record)
        Task { try? await store?.save(record) }
    }

    func toggleActionItemCompletion(_ itemID: UUID) {
        guard var record = selectedMeeting, var minutes = record.minutes else { return }
        if let idx = minutes.actionItems.firstIndex(where: { $0.id == itemID }) {
            minutes.actionItems[idx].isCompleted.toggle()
            record.minutes = minutes
            upsertMeetingInMemory(record)
            Task { try? await store?.save(record) }
        }
    }

    func deleteMeeting(_ id: UUID) {
        meetings.removeAll { $0.id == id }
        if selectedMeetingID == id {
            selectedMeetingID = meetings.first?.id
        }
        Task { try? await store?.delete(id: id) }
    }

    // MARK: - Markdown Export

    func renderPreviewMarkdown(for record: MeetingRecord) -> String {
        markdownExporter.render(record: record, options: MarkdownExportOptions(settings: settings))
    }

    func exportMarkdownToDefaultDirectory(for record: MeetingRecord? = nil) {
        guard var target = record ?? selectedMeeting else { return }
        let dirURL = URL(fileURLWithPath: settings.defaultExportDirectory, isDirectory: true)
        do {
            let result = try markdownExporter.export(
                record: target,
                toDirectory: dirURL,
                options: MarkdownExportOptions(settings: settings)
            )
            target.lastExportedMarkdownPath = result.fileURL.path
            upsertMeetingInMemory(target)
            Task { try? await store?.save(target) }
            statusMessage = "已导出 MD：\(result.fileURL.lastPathComponent)"
            showToast("已保存 Markdown 到 \(result.fileURL.path)")
        } catch {
            errorBanner = "导出 Markdown 失败：\(error.localizedDescription)"
        }
    }

    func exportMarkdownWithSavePanel() {
        guard var target = selectedMeeting else { return }
        let panel = NSSavePanel()
        panel.title = "导出会议纪要为 Markdown"
        panel.nameFieldStringValue = markdownExporter.suggestedFilename(for: target)
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let fileURL = panel.url else { return }
        do {
            let result = try markdownExporter.export(
                record: target,
                toFileURL: fileURL,
                options: MarkdownExportOptions(settings: settings)
            )
            target.lastExportedMarkdownPath = result.fileURL.path
            upsertMeetingInMemory(target)
            Task { try? await store?.save(target) }
            showToast("已导出：\(result.fileURL.lastPathComponent)")
        } catch {
            errorBanner = "导出 Markdown 失败：\(error.localizedDescription)"
        }
    }

    func copyMarkdownToClipboard() {
        guard let target = selectedMeeting else { return }
        let md = renderPreviewMarkdown(for: target)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        showToast("已复制 Markdown 到剪贴板")
    }

    func revealLastExportedMarkdownInFinder() {
        guard let path = selectedMeeting?.lastExportedMarkdownPath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func chooseDefaultExportDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择默认 Markdown 导出目录（可指向 Obsidian Vault）"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            settings.defaultExportDirectory = url.path
            saveSettings()
        }
    }

    func chooseLocalMLXModelDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择本地 MLX 模型目录（需包含 config.json 与 .safetensors）"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            settings.mlxModelIDOrPath = url.path
            saveSettings()
        }
    }

    // MARK: - Helpers

    private func activeTranscriptionEngine() -> any TranscriptionEngine {
        switch settings.transcriptionBackend {
        case .fluidAudio: return fluidAudioEngine
        case .appleSpeech: return appleSpeechEngine
        }
    }

    private func activeLLMEngine() -> any LLMEngine {
        switch settings.llmBackend {
        case .appleFoundation:
            return appleLLMEngine
        case .mlxLocal:
            if let existing = mlxLLMEngine,
               existing.modelIDOrPath == settings.mlxModelIDOrPath,
               existing.modelScopeBaseURL == settings.modelScopeBaseURL {
                return existing
            }
            let engine = MLXLLMEngine(
                modelIDOrPath: settings.mlxModelIDOrPath,
                modelScopeBaseURL: settings.modelScopeBaseURL
            )
            mlxLLMEngine = engine
            return engine
        }
    }

    private func upsertMeetingInMemory(_ record: MeetingRecord) {
        if let idx = meetings.firstIndex(where: { $0.id == record.id }) {
            meetings[idx] = record
        } else {
            meetings.insert(record, at: 0)
        }
    }

    private func updateAssistantMessage(meetingID: UUID, messageID: UUID, content: String) {
        guard let mIdx = meetings.firstIndex(where: { $0.id == meetingID }),
              let cIdx = meetings[mIdx].chatHistory.firstIndex(where: { $0.id == messageID }) else {
            return
        }
        meetings[mIdx].chatHistory[cIdx].content = content
    }

    private func showToast(_ text: String) {
        toastMessage = text
        Task {
            try? await Task.sleep(for: .seconds(4))
            if self.toastMessage == text {
                self.toastMessage = nil
            }
        }
    }
}
