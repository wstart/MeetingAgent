import AppKit
import Combine
import Foundation
import MeetingAgentCore
import SwiftUI
import UniformTypeIdentifiers

private final class ChatStreamAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ chunk: String) -> String {
        lock.withLock {
            text += chunk
            return text
        }
    }
}

@MainActor
final class AppViewModel: ObservableObject {
    // Sub-controllers
    let playback = AudioPlaybackController()
    let downloads = ModelDownloadStore()

    // Core Data & Selection
    @Published var meetings: [MeetingRecord] = []
    @Published var selectedMeetingID: UUID? {
        didSet {
            guard oldValue != selectedMeetingID else { return }
            playback.stop()
            playback.loadIfNeeded(path: selectedMeeting?.audioFilePath)
        }
    }
    @Published var searchQuery: String = ""
    @Published var settings: AppSettings = SettingsStorage.load()
    @Published var discoveredMLXModels: [LocalMLXModelCandidate] = AppSettings.discoverLocalMLXModels()
    @Published var discoveredAPIModels: [String] = []
    @Published var isTestingAPIConnection: Bool = false
    @Published var apiConnectionStatus: String = ""
    @Published var inspectorTab: InspectorPaneTab = .minutes

    // Recording State
    @Published var isRecording: Bool = false
    @Published var isRecordingPaused: Bool = false
    @Published var captureSystemAudio: Bool = true
    @Published var micLevel: Float = 0
    @Published var systemLevel: Float = 0
    @Published var recordingElapsed: TimeInterval = 0
    @Published var systemSilenceWarning: Bool = false
    @Published var liveSegments: [TranscriptSegment] = []
    @Published var liveRecordingNoteDraft: String = ""

    // Pipeline & UI State
    @Published var isBusy: Bool = false
    @Published var canCancelActiveTask: Bool = false
    @Published var statusMessage: String = "就绪（纯离线模式）"
    @Published var progressValue: Double = 0
    @Published var streamingMinutesPreview: String = ""
    @Published var errorBanner: String?
    @Published var toastMessage: String?

    // Agent Chat
    @Published var chatInput: String = ""
    @Published var isChatGenerating: Bool = false

    // Compatibility Forwarding Properties -> downloads
    var modelScopeDownloadURL: String {
        get { downloads.modelScopeDownloadURL }
        set { downloads.modelScopeDownloadURL = newValue }
    }
    var isDownloadingModel: Bool { downloads.isDownloadingLLM }
    var modelDownloadProgress: Double { downloads.llmDownloadProgress }
    var modelDownloadStatus: String { downloads.llmDownloadStatus }
    var fluidAudioStatus: FluidAudioModelStatus { downloads.fluidAudioStatus }
    var isDownloadingASRModel: Bool { downloads.isDownloadingASR }
    var asrDownloadStatus: String { downloads.asrDownloadStatus }

    // Engines & Persistence
    private let captureManager = AudioCaptureManager()
    private let appleSpeechEngine = AppleSpeechEngine()
    private let fluidAudioEngine = FluidAudioEngine()
    private let appleLLMEngine = AppleFoundationLLMEngine()
    private let markdownExporter = MarkdownExporter()

    private var mlxLLMEngine: MLXLLMEngine?
    private var store: MeetingStore?
    private var orchestrator: MeetingAgentOrchestrator?

    // Active Tasks & Recording Buffers
    private var activePipelineTask: Task<Void, Never>?
    private var activePipelineTaskID: UUID?
    private var chatTask: Task<Void, Never>?
    private var chatTaskID: UUID?

    private var activeRecordingMeetingID: UUID?
    private var activeRecordingBookmarks: [MeetingBookmark] = []
    private var liveASRInFlightCount: Int = 0
    private var cancellables = Set<AnyCancellable>()

    init() {
        playback.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        downloads.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        bootstrapStore()
        downloads.refreshASRStatus(customSenseVoiceDirectory: settings.customSenseVoiceDirectory)

        let registryURL = settings.fluidAudioRegistryURL
        let customSenseVoiceDir = settings.customSenseVoiceDirectory
        let engine = fluidAudioEngine
        Task {
            await engine.configure(
                registryBaseURL: registryURL,
                customSenseVoiceDirectory: customSenseVoiceDir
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
            || record.userNotes.lowercased().contains(q)
            || record.plainTranscriptText.lowercased().contains(q)
        }
    }

    // MARK: - Store & Settings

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
            } else {
                playback.loadIfNeeded(path: selectedMeeting?.audioFilePath)
            }
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func saveSettings() {
        SettingsStorage.save(settings)
        refreshFluidAudioStatus()

        let registryURL = settings.fluidAudioRegistryURL
        let customSenseVoiceDir = settings.customSenseVoiceDirectory
        let engine = fluidAudioEngine
        Task {
            await engine.configure(
                registryBaseURL: registryURL,
                customSenseVoiceDirectory: customSenseVoiceDir
            )
        }

        if let current = mlxLLMEngine,
           current.modelIDOrPath != settings.mlxModelIDOrPath || current.modelScopeBaseURL != settings.modelScopeBaseURL {
            mlxLLMEngine = nil
            Task { await current.unload() }
        }
        showToast("设置已保存")
    }

    func refreshFluidAudioStatus() {
        downloads.refreshASRStatus(customSenseVoiceDirectory: settings.customSenseVoiceDirectory)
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
        errorBanner = nil
        downloads.startASRDownload(
            endpoint: settings.fluidAudioRegistryURL,
            includeDiarizer: settings.enableDiarization,
            engine: fluidAudioEngine,
            onCompleted: { [weak self] in
                guard let self else { return }
                self.refreshFluidAudioStatus()
                self.showToast("语音转写模型已就绪")
            },
            onError: { [weak self] message in
                self?.errorBanner = message
            }
        )
    }

    func downloadCurrentModelFromModelScope() {
        errorBanner = nil
        downloads.startModelScopeDownload(
            baseURL: settings.modelScopeBaseURL,
            onCompleted: { [weak self] localPath in
                guard let self else { return }
                self.settings.mlxModelIDOrPath = localPath
                self.refreshLocalMLXModels()
                self.saveSettings()
                self.showToast("已从 ModelScope 下载并切换到本地离线模型")
            },
            onError: { [weak self] message in
                self?.errorBanner = message
            }
        )
    }

    func refreshLocalMLXModels() {
        discoveredMLXModels = AppSettings.discoverLocalMLXModels()
    }

    func fetchAPIModels() {
        let baseURL = settings.apiBaseURL
        let apiKey = settings.apiKey
        apiConnectionStatus = "正在从服务端拉取模型列表..."
        Task {
            do {
                let models = try await CompatibleAPILLMEngine.fetchAvailableModels(
                    baseURL: baseURL,
                    apiKey: apiKey
                )
                self.discoveredAPIModels = models
                if self.settings.apiModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let first = models.first {
                    self.settings.apiModelName = first
                    SettingsStorage.save(self.settings)
                }
                if models.isEmpty {
                    self.apiConnectionStatus = "接口已响应，但未返回模型列表（请手动填写模型名）"
                } else {
                    self.apiConnectionStatus = "已发现 \(models.count) 个可用模型：\(models.joined(separator: ", "))"
                    self.showToast("已拉取 \(models.count) 个模型")
                }
            } catch {
                self.apiConnectionStatus = "拉取模型失败：\(error.localizedDescription)"
            }
        }
    }

    func testAPIConnection() {
        guard !isTestingAPIConnection else { return }
        SettingsStorage.save(settings)
        isTestingAPIConnection = true
        apiConnectionStatus = "正在测试 API 连通性..."

        let style: APIProtocolStyle = settings.llmBackend == .anthropicCompatible
            ? .anthropicCompatible
            : .openAICompatible
        let engine = CompatibleAPILLMEngine(
            style: style,
            baseURL: settings.apiBaseURL,
            apiKey: settings.apiKey,
            modelName: settings.apiModelName,
            enableThinking: settings.apiEnableThinking
        )

        Task {
            defer { self.isTestingAPIConnection = false }
            do {
                let msg = try await engine.testConnection()
                self.apiConnectionStatus = msg
                self.showToast("API 连通测试通过")
            } catch {
                self.apiConnectionStatus = "测试失败：\(error.localizedDescription)"
            }
        }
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

    // MARK: - Task Control & Memory Management

    func triggerGenerateMinutes() {
        runPipelineTask { [weak self] in
            await self?.generateMinutesForSelectedMeeting()
        }
    }

    func triggerRetranscribe() {
        runPipelineTask { [weak self] in
            await self?.retranscribeSelectedMeeting()
        }
    }

    func cancelActiveTask() {
        activePipelineTask?.cancel()
        activePipelineTask = nil
        activePipelineTaskID = nil

        chatTask?.cancel()
        chatTask = nil
        chatTaskID = nil

        isBusy = false
        isChatGenerating = false
        canCancelActiveTask = false
        progressValue = 0
        streamingMinutesPreview = ""
        statusMessage = "已取消当前任务"
        showToast("已取消当前任务")
    }

    func unloadMLXModelMemory() {
        let engineToUnload = mlxLLMEngine
        mlxLLMEngine = nil
        Task {
            await engineToUnload?.unload()
        }
        statusMessage = "已释放本地大模型内存"
        showToast("已释放本地大模型内存")
    }

    private func runPipelineTask(_ operation: @escaping @MainActor () async -> Void) {
        activePipelineTask?.cancel()
        let taskID = UUID()
        activePipelineTaskID = taskID
        canCancelActiveTask = true

        activePipelineTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.activePipelineTaskID == taskID {
                    self.activePipelineTask = nil
                    self.activePipelineTaskID = nil
                    self.canCancelActiveTask = self.chatTask != nil || self.isChatGenerating
                }
            }
            await operation()
        }
    }

    private func runOrJoinPipelineTask(_ operation: @escaping @MainActor () async -> Void) async {
        if activePipelineTask != nil {
            await operation()
            return
        }
        let taskID = UUID()
        activePipelineTaskID = taskID
        canCancelActiveTask = true
        let worker = Task { @MainActor [weak self] in
            defer {
                if let self, self.activePipelineTaskID == taskID {
                    self.activePipelineTask = nil
                    self.activePipelineTaskID = nil
                    self.canCancelActiveTask = self.chatTask != nil || self.isChatGenerating
                }
            }
            await operation()
        }
        activePipelineTask = worker
        await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    // MARK: - Recording (Streaming + Pause/Resume + Bookmarks + Live ASR)

    func toggleRecording() {
        if isRecording {
            runPipelineTask { [weak self] in
                await self?.stopRecordingAndProcess()
            }
        } else {
            Task { await startRecording() }
        }
    }

    func togglePauseRecording() {
        guard isRecording else { return }
        do {
            if captureManager.isCurrentlyPaused || isRecordingPaused {
                try captureManager.resumeRecording()
                isRecordingPaused = false
                statusMessage = captureSystemAudio ? "正在双轨录音（麦克风 + 系统音频）..." : "正在录音（仅麦克风）..."
                showToast("已恢复录音")
            } else {
                try captureManager.pauseRecording()
                isRecordingPaused = true
                micLevel = 0
                systemLevel = 0
                statusMessage = "录音已暂停"
                showToast("已暂停录音")
            }
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    func addBookmarkAtCurrentTime(label: String = "") {
        let cleaned = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLabel = cleaned.isEmpty ? "重点标记" : cleaned

        if isRecording {
            let bookmark = MeetingBookmark(
                timestamp: max(0, recordingElapsed),
                label: effectiveLabel
            )
            activeRecordingBookmarks.append(bookmark)
            activeRecordingBookmarks.sort { $0.timestamp < $1.timestamp }
            showToast("已添加重点标记")
        } else if var record = selectedMeeting {
            let bookmark = MeetingBookmark(
                timestamp: max(0, playback.currentTime),
                label: effectiveLabel
            )
            record.bookmarks.append(bookmark)
            record.bookmarks.sort { $0.timestamp < $1.timestamp }
            persistMeeting(record)
            showToast("已添加重点标记")
        }
    }

    func startRecording() async {
        errorBanner = nil
        playback.stop()

        let meetingID = UUID()
        let audioDir = AppSettings.appSupportDirectory().appendingPathComponent("Audio", isDirectory: true)
        activeRecordingMeetingID = meetingID
        activeRecordingBookmarks = []
        liveSegments = []
        liveRecordingNoteDraft = ""
        isRecordingPaused = false
        liveASRInFlightCount = 0

        do {
            try await captureManager.startRecording(
                outputDirectory: audioDir,
                meetingID: meetingID,
                captureSystemAudio: captureSystemAudio,
                onLevelUpdate: { [weak self] snapshot in
                    Task { @MainActor [weak self] in
                        guard let self, self.isRecording else { return }
                        self.micLevel = snapshot.micLevel
                        self.systemLevel = snapshot.systemLevel
                        self.recordingElapsed = snapshot.elapsedSeconds
                        self.systemSilenceWarning = snapshot.systemSilenceWarning
                        self.isRecordingPaused = snapshot.isPaused
                    }
                },
                onLiveChunk: { [weak self] chunk in
                    Task { @MainActor [weak self] in
                        self?.handleLiveAudioChunk(chunk, meetingID: meetingID)
                    }
                }
            )
            isRecording = true
            isRecordingPaused = false
            recordingElapsed = 0
            systemSilenceWarning = false
            statusMessage = captureSystemAudio ? "正在双轨录音（麦克风 + 系统音频）..." : "正在录音（仅麦克风）..."
        } catch {
            activeRecordingMeetingID = nil
            activeRecordingBookmarks = []
            liveSegments = []
            errorBanner = error.localizedDescription
        }
    }

    private func handleLiveAudioChunk(_ chunk: LiveAudioChunk, meetingID: UUID) {
        guard isRecording,
              !isRecordingPaused,
              activeRecordingMeetingID == meetingID,
              settings.transcriptionBackend == .fluidAudio,
              downloads.fluidAudioStatus.senseVoiceReady,
              liveASRInFlightCount < 2 else {
            return
        }

        let speakerID = chunk.source == .microphone ? "ME" : "Speaker 1"
        let engine = fluidAudioEngine
        liveASRInFlightCount += 1

        Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.liveASRInFlightCount = max(0, self.liveASRInFlightCount - 1)
                }
            }
            guard let segment = try? await engine.transcribeLiveSamples(
                chunk.samples,
                startTime: chunk.startTime,
                endTime: chunk.endTime,
                source: chunk.source,
                speakerID: speakerID
            ) else {
                return
            }
            await MainActor.run {
                guard let self,
                      self.isRecording,
                      self.activeRecordingMeetingID == meetingID else {
                    return
                }
                self.liveSegments.append(segment)
                self.liveSegments.sort { $0.startTime < $1.startTime }
            }
        }
    }

    func stopRecordingAndProcess() async {
        guard isRecording else { return }
        let meetingID = activeRecordingMeetingID ?? UUID()
        let audioDir = AppSettings.appSupportDirectory().appendingPathComponent("Audio", isDirectory: true)
        let savedNotes = liveRecordingNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedBookmarks = activeRecordingBookmarks.sorted { $0.timestamp < $1.timestamp }

        do {
            let recorded = try captureManager.stopRecording(outputDirectory: audioDir, meetingID: meetingID)
            isRecording = false
            isRecordingPaused = false
            activeRecordingMeetingID = nil
            activeRecordingBookmarks = []
            liveSegments = []
            liveRecordingNoteDraft = ""
            micLevel = 0
            systemLevel = 0
            systemSilenceWarning = false

            let df = DateFormatter()
            df.dateFormat = "MM-dd HH:mm"
            var record = MeetingRecord(
                id: meetingID,
                title: "会议记录 \(df.string(from: Date()))",
                createdAt: Date(),
                duration: recorded.duration,
                audioFilePath: recorded.mixedFileURL.path,
                userNotes: savedNotes,
                bookmarks: savedBookmarks
            )
            upsertMeetingInMemory(record)
            selectedMeetingID = record.id
            playback.loadIfNeeded(path: record.audioFilePath)
            try await store?.save(record)

            if recorded.micAppearedSilent && recorded.systemAudioAppearedSilent {
                errorBanner = "本次录音双轨均为静音（0 音量），请检查「系统设置 → 声音 → 输入设备」及麦克风/系统音频录制权限。"
            } else if recorded.micAppearedSilent {
                showToast("未捕获到麦克风声音，请检查默认输入设备或麦克风是否静音。")
            } else if recorded.systemAudioAppearedSilent && captureSystemAudio {
                showToast("未捕获到系统音频，若需录制对方声音请在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」授权。")
            }

            await runOrJoinPipelineTask { [weak self] in
                guard let self else { return }
                self.isBusy = true
                self.progressValue = 0.05
                self.statusMessage = "开始离线语音转写..."
                defer {
                    if !Task.isCancelled {
                        self.isBusy = false
                        self.progressValue = 0
                    }
                }

                do {
                    let engine = self.activeTranscriptionEngine()
                    var combinedSegments: [TranscriptSegment] = []

                    if let micURL = recorded.micFileURL {
                        try Task.checkCancellation()
                        let micSegs = try await engine.transcribeFile(
                            url: micURL,
                            source: .microphone,
                            defaultSpeakerID: "ME",
                            enableDiarization: false,
                            localeIdentifier: self.settings.speechLocaleIdentifier
                        ) { [weak self] prog in
                            Task { @MainActor [weak self] in
                                guard let self, !Task.isCancelled else { return }
                                self.statusMessage = "[麦克风] \(prog.stage)"
                                self.progressValue = prog.fractionCompleted * 0.45
                            }
                        }
                        combinedSegments.append(contentsOf: micSegs)
                    }

                    if let sysURL = recorded.systemFileURL {
                        try Task.checkCancellation()
                        let sysSegs = try await engine.transcribeFile(
                            url: sysURL,
                            source: .systemAudio,
                            defaultSpeakerID: "Speaker 1",
                            enableDiarization: self.settings.enableDiarization,
                            localeIdentifier: self.settings.speechLocaleIdentifier
                        ) { [weak self] prog in
                            Task { @MainActor [weak self] in
                                guard let self, !Task.isCancelled else { return }
                                self.statusMessage = "[对方音轨] \(prog.stage)"
                                self.progressValue = 0.45 + prog.fractionCompleted * 0.45
                            }
                        }
                        combinedSegments.append(contentsOf: sysSegs)
                    }

                    try Task.checkCancellation()
                    let merged = TranscriptPostProcessor.mergeSortedSegments(combinedSegments)
                    if var latest = self.meetings.first(where: { $0.id == record.id }) {
                        latest.segments = merged
                        record = latest
                    } else {
                        record.segments = merged
                    }
                    self.upsertMeetingInMemory(record)
                    try await self.store?.save(record)

                    await self.fluidAudioEngine.unload()

                    if !record.segments.isEmpty, !Task.isCancelled {
                        self.statusMessage = "转写完成，正在由离线 Agent 生成会议纪要..."
                        await self.generateMinutesForSelectedMeeting()
                    } else if !Task.isCancelled {
                        self.statusMessage = "录音已保存（未检测到清晰语音，可手动重新转写）"
                    }
                } catch is CancellationError {
                    self.statusMessage = "已取消当前任务"
                } catch {
                    if Task.isCancelled {
                        self.statusMessage = "已取消当前任务"
                        return
                    }
                    self.errorBanner = error.localizedDescription
                    self.statusMessage = "处理失败"
                }
            }
        } catch {
            isRecording = false
            isRecordingPaused = false
            liveSegments = []
            errorBanner = error.localizedDescription
            statusMessage = "处理失败"
        }
    }

    // MARK: - Re-transcribe Existing Meeting Audio

    func retranscribeSelectedMeeting() async {
        guard let initialRecord = selectedMeeting,
              let audioPath = initialRecord.audioFilePath,
              FileManager.default.fileExists(atPath: audioPath) else {
            errorBanner = "该会议没有关联的本地音频文件，无法重新转写"
            return
        }

        let targetID = initialRecord.id
        await runOrJoinPipelineTask { [weak self] in
            guard let self else { return }
            self.errorBanner = nil
            self.isBusy = true
            self.progressValue = 0.05
            self.statusMessage = "正在重新离线转写..."
            defer {
                if !Task.isCancelled {
                    self.isBusy = false
                    self.progressValue = 0
                }
            }

            do {
                let engine = self.activeTranscriptionEngine()
                let segs = try await engine.transcribeFile(
                    url: URL(fileURLWithPath: audioPath),
                    source: .importedFile,
                    defaultSpeakerID: "ME",
                    enableDiarization: self.settings.enableDiarization,
                    localeIdentifier: self.settings.speechLocaleIdentifier
                ) { [weak self] prog in
                    Task { @MainActor [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        self.statusMessage = prog.stage
                        self.progressValue = prog.fractionCompleted
                    }
                }
                try Task.checkCancellation()

                var updated = self.meetings.first(where: { $0.id == targetID }) ?? initialRecord
                updated.segments = segs
                self.upsertMeetingInMemory(updated)
                try await self.store?.save(updated)
                await self.fluidAudioEngine.unload()

                if segs.isEmpty {
                    self.errorBanner = "转写结果为空：请检查该音频文件是否包含人声（非纯静音）。"
                } else {
                    self.statusMessage = "重新转写完成（共 \(segs.count) 段）"
                    self.showToast("已重新转写完成，共 \(segs.count) 段")
                }
            } catch is CancellationError {
                self.statusMessage = "已取消当前任务"
            } catch {
                if Task.isCancelled {
                    self.statusMessage = "已取消当前任务"
                    return
                }
                self.errorBanner = error.localizedDescription
                self.statusMessage = "重新转写失败"
            }
        }
    }

    // MARK: - Import & Drag-and-Drop Multi-file Queue

    func importAudioFile() {
        let panel = NSOpenPanel()
        panel.title = "选择本地会议录音文件（支持多选）"
        panel.allowedContentTypes = [.audio, .mpeg4Audio, .wav, .mp3, .aiff]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        handleDroppedAudioURLs(panel.urls)
    }

    func handleDroppedAudioURLs(_ urls: [URL]) {
        let allowedExtensions: Set<String> = ["wav", "m4a", "mp3", "aac", "caf", "flac", "aiff"]
        let audioURLs = urls.filter { allowedExtensions.contains($0.pathExtension.lowercased()) }

        guard !audioURLs.isEmpty else {
            errorBanner = "未识别到支持的音频格式（支持 wav / m4a / mp3 / aac / caf / flac / aiff）"
            return
        }

        runPipelineTask { [weak self] in
            guard let self else { return }
            for (idx, url) in audioURLs.enumerated() {
                guard !Task.isCancelled else { break }
                if audioURLs.count > 1 {
                    self.statusMessage = "批量导入队列 (\(idx + 1)/\(audioURLs.count))：\(url.lastPathComponent)"
                }
                await self.processImportedAudio(url: url)
            }
            if !Task.isCancelled, audioURLs.count > 1 {
                self.showToast("已完成 \(audioURLs.count) 个音频文件的队列导入")
            }
        }
    }

    func processImportedAudio(url: URL) async {
        await runOrJoinPipelineTask { [weak self] in
            guard let self else { return }
            self.errorBanner = nil
            self.isBusy = true
            self.progressValue = 0.05
            self.statusMessage = "导入本地音频：\(url.lastPathComponent)"
            defer {
                if !Task.isCancelled {
                    self.isBusy = false
                    self.progressValue = 0
                }
            }

            do {
                try Task.checkCancellation()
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
                self.upsertMeetingInMemory(record)
                self.selectedMeetingID = record.id
                self.playback.loadIfNeeded(path: record.audioFilePath)
                try await self.store?.save(record)

                let engine = self.activeTranscriptionEngine()
                let segs = try await engine.transcribeFile(
                    url: url,
                    source: .importedFile,
                    defaultSpeakerID: "Speaker 1",
                    enableDiarization: self.settings.enableDiarization,
                    localeIdentifier: self.settings.speechLocaleIdentifier
                ) { [weak self] prog in
                    Task { @MainActor [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        self.statusMessage = prog.stage
                        self.progressValue = prog.fractionCompleted
                    }
                }
                try Task.checkCancellation()

                if var latest = self.meetings.first(where: { $0.id == meetingID }) {
                    latest.segments = segs
                    record = latest
                } else {
                    record.segments = segs
                }
                self.upsertMeetingInMemory(record)
                try await self.store?.save(record)
                await self.fluidAudioEngine.unload()

                self.statusMessage = "转写完成（共 \(segs.count) 段），点击「生成纪要」或自动生成中..."
                if !segs.isEmpty, !Task.isCancelled {
                    await self.generateMinutesForSelectedMeeting()
                }
            } catch is CancellationError {
                self.statusMessage = "已取消当前任务"
            } catch {
                if Task.isCancelled {
                    self.statusMessage = "已取消当前任务"
                    return
                }
                self.errorBanner = error.localizedDescription
                self.statusMessage = "导入转写失败"
            }
        }
    }

    // MARK: - Create Demo Meeting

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
                    source: .microphone,
                    isStarred: true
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
                    source: .microphone,
                    isStarred: true
                )
            ],
            speakerAliases: ["ME": "我", "Speaker 1": "张工", "Speaker 2": "李工"],
            userNotes: "- 确认零 Python 运行时依赖\n- 默认支持 Obsidian 双链与折叠逐字稿",
            bookmarks: [
                MeetingBookmark(timestamp: 24, label: "双轨免虚拟声卡方案"),
                MeetingBookmark(timestamp: 74, label: "周五前完成 MVP 联调")
            ]
        )
        upsertMeetingInMemory(sample)
        selectedMeetingID = sample.id
        Task { try? await store?.save(sample) }
        showToast("已创建示例会议，可直接体验离线 Agent 生成纪要与 MD 导出")
    }

    // MARK: - Agent Minutes & Chat

    func generateMinutesForSelectedMeeting() async {
        guard let initialRecord = selectedMeeting, let orchestrator else { return }
        let targetID = initialRecord.id

        await runOrJoinPipelineTask { [weak self] in
            guard let self else { return }
            self.errorBanner = nil
            self.isBusy = true
            self.streamingMinutesPreview = ""
            self.statusMessage = "离线 Agent 启动中..."
            defer {
                if !Task.isCancelled {
                    self.isBusy = false
                    self.streamingMinutesPreview = ""
                }
            }

            do {
                let currentSnapshot = self.meetings.first(where: { $0.id == targetID }) ?? initialRecord
                let engine = self.activeLLMEngine()
                let (minutes, proposals) = try await orchestrator.generateMinutes(
                    for: currentSnapshot,
                    template: self.settings.markdownTemplate,
                    engine: engine
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        self.statusMessage = progress.stage
                        if !progress.streamingPreview.isEmpty {
                            self.streamingMinutesPreview = progress.streamingPreview
                        }
                    }
                }
                try Task.checkCancellation()

                var updated = self.meetings.first(where: { $0.id == targetID }) ?? currentSnapshot
                updated.minutes = minutes
                updated.toolProposals = proposals
                if let suggested = minutes.suggestedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !suggested.isEmpty,
                   updated.hasDefaultPlaceholderTitle {
                    updated.title = suggested
                }

                self.upsertMeetingInMemory(updated)
                try await self.store?.save(updated)

                if self.settings.autoExportMarkdownAfterMinutes {
                    self.exportMarkdownToDefaultDirectory(for: updated)
                } else {
                    self.statusMessage = "纪要已生成（\(minutes.modelUsed)）"
                }
            } catch is CancellationError {
                self.statusMessage = "已取消当前任务"
            } catch {
                if Task.isCancelled {
                    self.statusMessage = "已取消当前任务"
                    return
                }
                self.errorBanner = error.localizedDescription
                self.statusMessage = "生成纪要失败"
            }
        }
    }

    func sendChatQuestion() async {
        let question = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, var record = selectedMeeting, let orchestrator else { return }

        chatTask?.cancel()
        let currentTaskID = UUID()
        chatTaskID = currentTaskID

        chatInput = ""
        errorBanner = nil
        isChatGenerating = true
        canCancelActiveTask = true

        let targetMeetingID = record.id
        record.chatHistory.append(AgentChatMessage(role: .user, content: question))
        let assistantMsgID = UUID()
        record.chatHistory.append(AgentChatMessage(id: assistantMsgID, role: .assistant, content: "思考中..."))
        upsertMeetingInMemory(record)
        let snapshotRecord = record

        let worker = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.chatTaskID == currentTaskID {
                    self.chatTask = nil
                    self.chatTaskID = nil
                    self.isChatGenerating = false
                    self.canCancelActiveTask = self.activePipelineTask != nil || self.isBusy
                }
            }

            do {
                let engine = self.activeLLMEngine()
                let accumulator = ChatStreamAccumulator()
                let (reply, newProposals) = try await orchestrator.askAgent(
                    question: question,
                    record: snapshotRecord,
                    engine: engine
                ) { [weak self] token in
                    let partial = accumulator.append(token)
                    Task { @MainActor [weak self] in
                        guard let self, self.chatTaskID == currentTaskID else { return }
                        self.updateAssistantMessage(
                            meetingID: targetMeetingID,
                            messageID: assistantMsgID,
                            content: partial
                        )
                    }
                }
                try Task.checkCancellation()

                if var latest = self.meetings.first(where: { $0.id == targetMeetingID }) {
                    if let idx = latest.chatHistory.firstIndex(where: { $0.id == assistantMsgID }) {
                        latest.chatHistory[idx].content = reply
                    }
                    if !newProposals.isEmpty {
                        latest.toolProposals.append(contentsOf: newProposals)
                    }
                    self.upsertMeetingInMemory(latest)
                    try await self.store?.save(latest)
                }
            } catch is CancellationError {
                self.updateAssistantMessage(
                    meetingID: targetMeetingID,
                    messageID: assistantMsgID,
                    content: "（已取消生成）"
                )
            } catch {
                if Task.isCancelled {
                    self.updateAssistantMessage(
                        meetingID: targetMeetingID,
                        messageID: assistantMsgID,
                        content: "（已取消生成）"
                    )
                    return
                }
                self.updateAssistantMessage(
                    meetingID: targetMeetingID,
                    messageID: assistantMsgID,
                    content: "执行失败：\(error.localizedDescription)"
                )
                self.errorBanner = error.localizedDescription
            }
        }

        chatTask = worker
        await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    // MARK: - Tool Proposals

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

    func approveAllPendingProposals() async {
        guard var record = selectedMeeting, let orchestrator else { return }
        let pending = record.toolProposals.filter { $0.status == .pending }
        guard !pending.isEmpty else { return }

        var approvedCount = 0
        var failedCount = 0
        for proposal in pending {
            let executed = await orchestrator.approveAndExecute(
                proposal: proposal,
                record: record,
                settings: settings
            )
            if let idx = record.toolProposals.firstIndex(where: { $0.id == proposal.id }) {
                record.toolProposals[idx] = executed
            }
            if executed.status == .approved {
                approvedCount += 1
            } else {
                failedCount += 1
            }
        }
        upsertMeetingInMemory(record)
        try? await store?.save(record)

        if failedCount == 0 {
            showToast("已批量批准并执行 \(approvedCount) 项提案")
        } else {
            showToast("批量执行完成：成功 \(approvedCount) 项，失败 \(failedCount) 项")
        }
    }

    func rejectProposal(_ proposal: AgentToolProposal) {
        guard var record = selectedMeeting else { return }
        if let idx = record.toolProposals.firstIndex(where: { $0.id == proposal.id }) {
            record.toolProposals[idx].status = .rejected
            persistMeeting(record)
        }
    }

    // MARK: - In-Place Proofreading & Editing (Persisted to MeetingStore)

    func updateMeetingTitle(_ newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var record = selectedMeeting, record.title != trimmed else { return }
        record.title = trimmed
        persistMeeting(record)
    }

    func updateSpeakerAlias(speakerID: String, alias: String) {
        guard var record = selectedMeeting else { return }
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            record.speakerAliases.removeValue(forKey: speakerID)
        } else {
            record.speakerAliases[speakerID] = trimmed
        }
        persistMeeting(record)
    }

    func updateUserNotes(_ notes: String) {
        guard var record = selectedMeeting, record.userNotes != notes else { return }
        record.userNotes = notes
        persistMeeting(record)
    }

    func addBookmarkToSelectedMeeting(timestamp: TimeInterval, label: String) {
        guard var record = selectedMeeting else { return }
        let cleaned = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let bookmark = MeetingBookmark(
            timestamp: max(0, timestamp),
            label: cleaned.isEmpty ? "重点标记" : cleaned
        )
        record.bookmarks.append(bookmark)
        record.bookmarks.sort { $0.timestamp < $1.timestamp }
        persistMeeting(record)
    }

    func removeBookmark(_ bookmarkID: UUID) {
        guard var record = selectedMeeting else { return }
        record.bookmarks.removeAll { $0.id == bookmarkID }
        persistMeeting(record)
    }

    func updateSegmentText(segmentID: UUID, newText: String) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var record = selectedMeeting,
              let idx = record.segments.firstIndex(where: { $0.id == segmentID }),
              record.segments[idx].text != trimmed else { return }
        record.segments[idx].text = trimmed
        persistMeeting(record)
    }

    func updateSegmentSpeaker(segmentID: UUID, newSpeakerID: String) {
        let trimmed = newSpeakerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var record = selectedMeeting,
              let idx = record.segments.firstIndex(where: { $0.id == segmentID }),
              record.segments[idx].speakerID != trimmed else { return }
        record.segments[idx].speakerID = trimmed
        persistMeeting(record)
    }

    func toggleSegmentStar(segmentID: UUID) {
        guard var record = selectedMeeting,
              let idx = record.segments.firstIndex(where: { $0.id == segmentID }) else { return }
        record.segments[idx].isStarred.toggle()
        persistMeeting(record)
    }

    func deleteSegment(segmentID: UUID) {
        guard var record = selectedMeeting else { return }
        record.segments.removeAll { $0.id == segmentID }
        persistMeeting(record)
    }

    func mergeSegmentWithNext(segmentID: UUID) {
        guard var record = selectedMeeting else { return }
        var sorted = record.segments.sorted { $0.startTime < $1.startTime }
        guard let idx = sorted.firstIndex(where: { $0.id == segmentID }),
              idx + 1 < sorted.count else { return }

        var current = sorted[idx]
        let next = sorted[idx + 1]
        let joiner = Self.needsSpaceBetween(current.text, next.text) ? " " : ""
        current.text = current.text + joiner + next.text
        current.endTime = max(current.endTime, next.endTime)
        current.isStarred = current.isStarred || next.isStarred

        sorted[idx] = current
        sorted.remove(at: idx + 1)
        record.segments = sorted
        persistMeeting(record)
    }

    func updateOneLineSummary(_ summary: String) {
        guard var record = selectedMeeting else { return }
        var minutes = record.minutes ?? MeetingMinutes(modelUsed: "手动编辑")
        minutes.oneLineSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        record.minutes = minutes
        persistMeeting(record)
    }

    func addDecision(summary: String, rationale: String?) {
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanSummary.isEmpty, var record = selectedMeeting else { return }
        var minutes = record.minutes ?? MeetingMinutes(modelUsed: "手动编辑")
        let cleanRationale = rationale?.trimmingCharacters(in: .whitespacesAndNewlines)
        minutes.decisions.append(
            DecisionItem(
                summary: cleanSummary,
                rationale: (cleanRationale?.isEmpty == false) ? cleanRationale : nil
            )
        )
        record.minutes = minutes
        persistMeeting(record)
    }

    func deleteDecision(decisionID: UUID) {
        guard var record = selectedMeeting, var minutes = record.minutes else { return }
        minutes.decisions.removeAll { $0.id == decisionID }
        record.minutes = minutes
        persistMeeting(record)
    }

    func addActionItem(title: String, owner: String, dueDateText: String?) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, var record = selectedMeeting else { return }
        var minutes = record.minutes ?? MeetingMinutes(modelUsed: "手动编辑")
        let cleanOwner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDue = dueDateText?.trimmingCharacters(in: .whitespacesAndNewlines)
        minutes.actionItems.append(
            ActionItem(
                title: cleanTitle,
                owner: cleanOwner.isEmpty ? "ME" : cleanOwner,
                dueDateText: (cleanDue?.isEmpty == false) ? cleanDue : nil
            )
        )
        record.minutes = minutes
        persistMeeting(record)
    }

    func updateActionItem(_ updated: ActionItem) {
        guard var record = selectedMeeting,
              var minutes = record.minutes,
              let idx = minutes.actionItems.firstIndex(where: { $0.id == updated.id }) else { return }
        minutes.actionItems[idx] = updated
        record.minutes = minutes
        persistMeeting(record)
    }

    func deleteActionItem(itemID: UUID) {
        guard var record = selectedMeeting, var minutes = record.minutes else { return }
        minutes.actionItems.removeAll { $0.id == itemID }
        record.minutes = minutes
        persistMeeting(record)
    }

    func toggleActionItemCompletion(_ itemID: UUID) {
        guard var record = selectedMeeting,
              var minutes = record.minutes,
              let idx = minutes.actionItems.firstIndex(where: { $0.id == itemID }) else { return }
        minutes.actionItems[idx].isCompleted.toggle()
        record.minutes = minutes
        persistMeeting(record)
    }

    func setMarkdownTemplate(_ style: MarkdownTemplateStyle) {
        guard settings.markdownTemplate != style else { return }
        settings.markdownTemplate = style
        SettingsStorage.save(settings)
        showToast("已切换模板：\(style.displayName)")
    }

    func updateCustomMarkdownOverride(_ markdown: String?) {
        guard var record = selectedMeeting else { return }
        if let markdown, !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            record.customMarkdownOverride = markdown
        } else {
            record.customMarkdownOverride = nil
        }
        persistMeeting(record)
    }

    func deleteMeeting(_ id: UUID) {
        if selectedMeetingID == id {
            playback.stop()
        }
        meetings.removeAll { $0.id == id }
        if selectedMeetingID == id {
            selectedMeetingID = meetings.first?.id
        }
        Task { try? await store?.delete(id: id) }
    }

    // MARK: - Markdown Export & Finder / External Editor Integration

    func renderPreviewMarkdown(for record: MeetingRecord) -> String {
        if let custom = record.customMarkdownOverride,
           !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return custom
        }
        return markdownExporter.render(record: record, options: MarkdownExportOptions(settings: settings))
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
            persistMeeting(target)
            statusMessage = "已导出 MD：\(result.fileURL.lastPathComponent)"
            showToast("已保存 Markdown 到 \(result.fileURL.path)")
        } catch {
            errorBanner = "导出 Markdown 失败：\(error.localizedDescription)"
        }
    }

    func exportAllMeetingsToDefaultDirectory() {
        guard !meetings.isEmpty else {
            showToast("暂无可导出的会议记录")
            return
        }
        let dirURL = URL(fileURLWithPath: settings.defaultExportDirectory, isDirectory: true)
        do {
            let urls = try markdownExporter.exportAll(
                records: meetings,
                toDirectory: dirURL,
                options: MarkdownExportOptions(settings: settings)
            )
            if urls.count == meetings.count {
                for (index, fileURL) in urls.enumerated() {
                    meetings[index].lastExportedMarkdownPath = fileURL.path
                    let updated = meetings[index]
                    Task { try? await store?.save(updated) }
                }
            }
            statusMessage = "已批量导出 \(urls.count) 篇 Markdown"
            showToast("已批量导出 \(urls.count) 篇 Markdown 到默认目录")
        } catch {
            errorBanner = "批量导出 Markdown 失败：\(error.localizedDescription)"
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
            persistMeeting(target)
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

    func openExportedMarkdownInDefaultApp(for record: MeetingRecord? = nil) {
        guard let initialTarget = record ?? selectedMeeting else { return }
        let targetID = initialTarget.id

        var exportedPath = initialTarget.lastExportedMarkdownPath
        if exportedPath == nil || !FileManager.default.fileExists(atPath: exportedPath ?? "") {
            exportMarkdownToDefaultDirectory(for: initialTarget)
            exportedPath = meetings.first(where: { $0.id == targetID })?.lastExportedMarkdownPath
        }

        guard let path = exportedPath, FileManager.default.fileExists(atPath: path) else {
            return
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func revealLastExportedMarkdownInFinder(for record: MeetingRecord? = nil) {
        guard let target = record ?? selectedMeeting,
              let path = target.lastExportedMarkdownPath,
              FileManager.default.fileExists(atPath: path) else {
            showToast("尚未导出 Markdown 文件或文件已移动")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func revealAudioFileInFinder(for record: MeetingRecord? = nil) {
        guard let target = record ?? selectedMeeting,
              let path = target.audioFilePath,
              FileManager.default.fileExists(atPath: path) else {
            showToast("未找到关联的本地音频文件")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    // MARK: - Private Helpers

    private func activeTranscriptionEngine() -> any TranscriptionEngine {
        switch settings.transcriptionBackend {
        case .fluidAudio: return fluidAudioEngine
        case .appleSpeech: return appleSpeechEngine
        }
    }

    private func activeLLMEngine() -> any LLMEngine {
        switch settings.llmBackend {
        case .anthropicCompatible:
            return CompatibleAPILLMEngine(
                style: .anthropicCompatible,
                baseURL: settings.apiBaseURL,
                apiKey: settings.apiKey,
                modelName: settings.apiModelName,
                enableThinking: settings.apiEnableThinking
            )
        case .openAICompatible:
            return CompatibleAPILLMEngine(
                style: .openAICompatible,
                baseURL: settings.apiBaseURL,
                apiKey: settings.apiKey,
                modelName: settings.apiModelName,
                enableThinking: settings.apiEnableThinking
            )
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

    private func persistMeeting(_ record: MeetingRecord) {
        upsertMeetingInMemory(record)
        let db = store
        Task {
            try? await db?.save(record)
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

    private static func needsSpaceBetween(_ lhs: String, _ rhs: String) -> Bool {
        guard let lastChar = lhs.last, let firstChar = rhs.first else { return false }
        return lastChar.isASCII && lastChar.isLetter && firstChar.isASCII && firstChar.isLetter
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
