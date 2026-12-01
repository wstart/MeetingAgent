import FluidAudio
import Foundation

public enum FluidAudioEngineError: Error, LocalizedError {
    case emptyAudio
    case hfdDownloadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyAudio: return "音频中未检测到有效人声采样"
        case .hfdDownloadFailed(let detail): return "高速下载语音模型失败：\(detail)"
        }
    }
}

public struct FluidAudioModelStatus: Sendable, Equatable {
    public let senseVoiceReady: Bool
    public let diarizerReady: Bool
    public let senseVoicePath: String
    public let diarizerPath: String

    public init(
        senseVoiceReady: Bool,
        diarizerReady: Bool,
        senseVoicePath: String,
        diarizerPath: String
    ) {
        self.senseVoiceReady = senseVoiceReady
        self.diarizerReady = diarizerReady
        self.senseVoicePath = senseVoicePath
        self.diarizerPath = diarizerPath
    }
}

private final class SendableDiarizerBox: @unchecked Sendable {
    let manager: OfflineDiarizerManager
    init(_ manager: OfflineDiarizerManager) {
        self.manager = manager
    }
}

/// 基于 FluidAudio（CoreML + Apple Neural Engine）的纯原生离线转写与说话人分离引擎：
/// - 优先直接从本机 `~/Library/Application Support/FluidAudio/Models/`（或用户自定义目录）零联网加载
/// - 支持通过 `hfd` (`hf-mirror.com` + `aria2c` 多线程) 或镜像源一键高速拉取离线权重
/// - ASR：SenseVoiceSmall (FP16 on ANE)，中文与中英混杂准确率高、低功耗不发热
/// - 分段：基于短时 RMS 能量自动在静音谷值处切分为 ≤22s 语音段，保留精确时间轴
/// - Diarization：OfflineDiarizerManager (Pyannote + WeSpeaker CoreML on ANE)
public actor FluidAudioEngine: TranscriptionEngine {
    public nonisolated let displayName = "FluidAudio (SenseVoice ANE + 说话人分离)"

    private var senseVoice: SenseVoiceManager?
    private var diarizerBox: SendableDiarizerBox?
    private var customSenseVoicePath: String = ""
    private var customDiarizerPath: String = ""

    public init() {}

    public static func defaultModelsRootDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    public static func defaultSenseVoiceDirectory() -> URL {
        defaultModelsRootDirectory().appendingPathComponent("sensevoice-small-coreml", isDirectory: true)
    }

    public static func defaultDiarizerDirectory() -> URL {
        defaultModelsRootDirectory().appendingPathComponent("speaker-diarization-coreml", isDirectory: true)
    }

    public static func inspectModelStatus(
        customSenseVoiceDirectory: String = "",
        customDiarizerDirectory: String = ""
    ) -> FluidAudioModelStatus {
        let svURL = resolveDirectory(custom: customSenseVoiceDirectory, fallback: defaultSenseVoiceDirectory())
        let dzURL = resolveDirectory(custom: customDiarizerDirectory, fallback: defaultDiarizerDirectory())
        let svReady = SenseVoiceModels.modelsExist(at: svURL, precision: .fp16)
        let dzReady = hasOfflineDiarizerArtifacts(at: dzURL)
        return FluidAudioModelStatus(
            senseVoiceReady: svReady,
            diarizerReady: dzReady,
            senseVoicePath: svURL.path,
            diarizerPath: dzURL.path
        )
    }

    private static func resolveDirectory(custom: String, fallback: URL) -> URL {
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }

    private static func hasOfflineDiarizerArtifacts(at directory: URL) -> Bool {
        let fm = FileManager.default
        let candidates = [
            directory.appendingPathComponent("plda-parameters.json"),
            directory.appendingPathComponent("speaker-diarization-coreml/plda-parameters.json"),
            directory.appendingPathComponent("Segmentation.mlmodelc"),
            directory.appendingPathComponent("FBank.mlmodelc")
        ]
        return candidates.contains { fm.fileExists(atPath: $0.path) }
    }

    public func configure(
        registryBaseURL: String,
        customSenseVoiceDirectory: String = "",
        customDiarizerDirectory: String = ""
    ) {
        let trimmed = registryBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            ModelRegistry.baseURL = trimmed
        }
        if customSenseVoicePath != customSenseVoiceDirectory {
            customSenseVoicePath = customSenseVoiceDirectory
            senseVoice = nil
        }
        if customDiarizerPath != customDiarizerDirectory {
            customDiarizerPath = customDiarizerDirectory
            diarizerBox = nil
        }
    }

    /// 优先调用本机 `aria2c` + `hfd.sh`（走 `hf-mirror.com` 8 线程极速拉取），无 `aria2c` 时回退到 FluidAudio 内置镜像下载
    public func downloadModels(
        registryBaseURL: String,
        includeDiarizer: Bool = true,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> FluidAudioModelStatus {
        let endpoint = registryBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "https://hf-mirror.com"
            : registryBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        ModelRegistry.baseURL = endpoint

        let modelsRoot = Self.defaultModelsRootDirectory()
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)

        if let aria2Path = Self.findAria2Binary() {
            onStatus?("检测到 aria2c，正在通过 hfd (\(endpoint)) 8 线程下载 SenseVoiceSmall...")
            try await Self.runHFDDownload(
                repoID: "FluidInference/sensevoice-small-coreml",
                excludePatterns: ["*fp32*", "*int8*"],
                modelsRoot: modelsRoot,
                hfEndpoint: endpoint,
                aria2Path: aria2Path,
                onStatus: onStatus
            )
            if includeDiarizer {
                onStatus?("正在通过 hfd (\(endpoint)) 8 线程下载说话人分离模型...")
                try await Self.runHFDDownload(
                    repoID: "FluidInference/speaker-diarization-coreml",
                    excludePatterns: [],
                    modelsRoot: modelsRoot,
                    hfEndpoint: endpoint,
                    aria2Path: aria2Path,
                    onStatus: onStatus
                )
            }
        } else {
            onStatus?("正在通过镜像源 (\(endpoint)) 下载 SenseVoiceSmall 模型...")
            _ = try await SenseVoiceModels.download(precision: .fp16)
            if includeDiarizer {
                onStatus?("正在通过镜像源 (\(endpoint)) 下载说话人分离模型...")
                let manager = OfflineDiarizerManager()
                try await manager.prepareModels()
            }
        }

        senseVoice = nil
        diarizerBox = nil
        return Self.inspectModelStatus(
            customSenseVoiceDirectory: customSenseVoicePath,
            customDiarizerDirectory: customDiarizerPath
        )
    }

    public func transcribeFile(
        url: URL,
        source: AudioTrackSource,
        defaultSpeakerID: String,
        enableDiarization: Bool,
        localeIdentifier: String,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [TranscriptSegment] {
        onProgress?(TranscriptionProgress(stage: "加载并重采样音频至 16kHz...", fractionCompleted: 0.05))
        let audio = try AudioFileLoader.load16kMonoSamples(from: url)
        guard !audio.samples.isEmpty else {
            throw FluidAudioEngineError.emptyAudio
        }

        // 1. 优先从本机目录直接零联网加载 SenseVoiceSmall CoreML 模型
        if senseVoice == nil {
            let localDir = Self.resolveDirectory(
                custom: customSenseVoicePath,
                fallback: Self.defaultSenseVoiceDirectory()
            )
            if SenseVoiceModels.modelsExist(at: localDir, precision: .fp16) {
                onProgress?(TranscriptionProgress(stage: "从本地离线加载 SenseVoice CoreML 模型（首次需 ANE 编译约 2 分钟，后续秒开）...", fractionCompleted: 0.15))
                let loaded = try SenseVoiceModels.load(from: localDir, precision: .fp16)
                senseVoice = SenseVoiceManager(models: loaded)
            } else {
                onProgress?(TranscriptionProgress(stage: "首次下载并加载 SenseVoice CoreML 模型 (ANE)...", fractionCompleted: 0.15))
                senseVoice = try await SenseVoiceManager.load(precision: .fp16)
            }
        }
        guard let manager = senseVoice else {
            throw FluidAudioEngineError.emptyAudio
        }

        // 2. 按静音谷值切分语音段（每段 1.5s ~ 22s）
        let windows = Self.segmentSpeechWindows(
            samples: audio.samples,
            sampleRate: audio.sampleRate
        )
        guard !windows.isEmpty else {
            return []
        }

        // 3. 逐段运行 SenseVoice 推理
        var rawSegments: [TranscriptSegment] = []
        for (idx, window) in windows.enumerated() {
            let progress = 0.2 + 0.55 * (Double(idx) / Double(max(1, windows.count)))
            onProgress?(TranscriptionProgress(
                stage: "ANE 离线转写中 (\(idx + 1)/\(windows.count))...",
                fractionCompleted: progress
            ))

            let slice = Array(audio.samples[window.startSample..<window.endSample])
            let result = try await manager.transcribeDetailed(audio: slice)
            let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }

            rawSegments.append(
                TranscriptSegment(
                    startTime: Double(window.startSample) / audio.sampleRate,
                    endTime: Double(window.endSample) / audio.sampleRate,
                    speakerID: defaultSpeakerID,
                    text: cleaned,
                    source: source
                )
            )
        }

        // 4. 若为系统音/导入单轨且开启说话人分离，则运行 OfflineDiarizerManager
        var finalSegments = rawSegments
        if enableDiarization && source != .microphone && !rawSegments.isEmpty && audio.duration >= 3.0 {
            onProgress?(TranscriptionProgress(stage: "正在运行端侧说话人分离 (Pyannote ANE)...", fractionCompleted: 0.82))
            do {
                let turns = try await runOfflineDiarization(samples: audio.samples)
                if !turns.isEmpty {
                    finalSegments = TranscriptPostProcessor.assignSpeakers(
                        segments: rawSegments,
                        turns: turns
                    )
                }
            } catch {
                // 说话人分离模型不可用时降级保留完整转写结果，不中断流程
            }
        }

        onProgress?(TranscriptionProgress(stage: "转写完成", fractionCompleted: 1.0))
        return TranscriptPostProcessor.mergeSortedSegments(finalSegments)
    }

    /// 会中准实时短音频块轻量转写（仅当本地 SenseVoice FP16 模型已就绪时零联网加载，避免录音期间阻塞下载）
    public func transcribeLiveSamples(
        _ samples: [Float],
        startTime: TimeInterval,
        endTime: TimeInterval,
        source: AudioTrackSource,
        speakerID: String
    ) async throws -> TranscriptSegment? {
        guard samples.count >= 4800, AudioFileLoader.computeRMS(samples) >= 0.004 else {
            return nil
        }

        if senseVoice == nil {
            let localDir = Self.resolveDirectory(
                custom: customSenseVoicePath,
                fallback: Self.defaultSenseVoiceDirectory()
            )
            guard SenseVoiceModels.modelsExist(at: localDir, precision: .fp16) else {
                return nil
            }
            let loaded = try SenseVoiceModels.load(from: localDir, precision: .fp16)
            senseVoice = SenseVoiceManager(models: loaded)
        }

        guard let manager = senseVoice else {
            return nil
        }

        let result = try await manager.transcribeDetailed(audio: samples)
        let cleaned = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return nil
        }

        return TranscriptSegment(
            startTime: startTime,
            endTime: endTime,
            speakerID: speakerID,
            text: cleaned,
            source: source
        )
    }

    public func unload() {
        senseVoice = nil
        diarizerBox = nil
    }

    private func runOfflineDiarization(samples: [Float]) async throws -> [SpeakerTurn] {
        let box: SendableDiarizerBox
        if let existing = diarizerBox {
            box = existing
        } else {
            let created = OfflineDiarizerManager()
            let dir = customDiarizerPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : Self.resolveDirectory(custom: customDiarizerPath, fallback: Self.defaultDiarizerDirectory())
            try await created.prepareModels(directory: dir)
            let wrapped = SendableDiarizerBox(created)
            self.diarizerBox = wrapped
            box = wrapped
        }

        let result = try await box.manager.process(audio: samples)
        return result.segments.map { seg in
            SpeakerTurn(
                speakerID: Self.normalizeSpeakerLabel(seg.speakerId),
                startTime: TimeInterval(seg.startTimeSeconds),
                endTime: TimeInterval(seg.endTimeSeconds)
            )
        }
    }

    // MARK: - HFD (hf-mirror + aria2c) Helper

    private static func findAria2Binary() -> String? {
        let candidates = ["/opt/homebrew/bin/aria2c", "/usr/local/bin/aria2c", "/usr/bin/aria2c"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func runHFDDownload(
        repoID: String,
        excludePatterns: [String] = [],
        modelsRoot: URL,
        hfEndpoint: String,
        aria2Path: String,
        onStatus: (@Sendable (String) -> Void)?
    ) async throws {
        let hfdScript = modelsRoot.appendingPathComponent("hfd.sh")
        if !FileManager.default.isExecutableFile(atPath: hfdScript.path) {
            guard let url = URL(string: "\(hfEndpoint)/hfd/hfd.sh") else {
                throw FluidAudioEngineError.hfdDownloadFailed("无效镜像地址 \(hfEndpoint)")
            }
            let (data, _) = try await URLSession.shared.data(from: url)
            try data.write(to: hfdScript, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hfdScript.path)
        }

        let ariaDir = URL(fileURLWithPath: aria2Path).deletingLastPathComponent().path
        var args = [hfdScript.path, repoID]
        for pattern in excludePatterns {
            args.append(contentsOf: ["--exclude", pattern])
        }
        args.append(contentsOf: ["-x", "8"])
        let finalArgs = args
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/bash")
                proc.arguments = finalArgs
                proc.currentDirectoryURL = modelsRoot

                var env = ProcessInfo.processInfo.environment
                env["HF_ENDPOINT"] = hfEndpoint
                let existingPath = env["PATH"] ?? "/usr/bin:/bin"
                env["PATH"] = "\(ariaDir):/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
                proc.environment = env

                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe

                do {
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0 {
                        onStatus?("已完成下载：\(repoID)")
                        continuation.resume()
                    } else {
                        let tail = String(data: data.suffix(500), encoding: .utf8) ?? "exit code \(proc.terminationStatus)"
                        continuation.resume(throwing: FluidAudioEngineError.hfdDownloadFailed(tail))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func normalizeSpeakerLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Speaker 1" }
        if trimmed.hasPrefix("Speaker") { return trimmed }
        if let num = Int(trimmed.replacingOccurrences(of: "SPEAKER_", with: "")) {
            return "Speaker \(num + 1)"
        }
        return trimmed
    }

    // MARK: - Lightweight Energy VAD Segmentation

    public struct SampleWindow: Sendable, Equatable {
        public let startSample: Int
        public let endSample: Int

        public init(startSample: Int, endSample: Int) {
            self.startSample = startSample
            self.endSample = endSample
        }
    }

    /// 基于 100ms 短时 RMS 能量将长音频切分为带静音停顿边界的语音窗口（每段不超过 22 秒）
    public static func segmentSpeechWindows(
        samples: [Float],
        sampleRate: Double = 16_000,
        energyThreshold: Float = 0.008,
        minSilenceDuration: TimeInterval = 0.55,
        maxWindowDuration: TimeInterval = 22.0,
        minWindowDuration: TimeInterval = 0.6
    ) -> [SampleWindow] {
        let total = samples.count
        guard total > 0 else { return [] }

        let frameSamples = max(1, Int(sampleRate * 0.1)) // 100ms
        let frameCount = (total + frameSamples - 1) / frameSamples
        var frameRMS = [Float](repeating: 0, count: frameCount)

        for f in 0..<frameCount {
            let start = f * frameSamples
            let end = min(total, start + frameSamples)
            var sumSq: Float = 0
            for i in start..<end {
                let v = samples[i]
                sumSq += v * v
            }
            frameRMS[f] = sqrt(sumSq / Float(max(1, end - start)))
        }

        let silenceFramesNeeded = max(1, Int((minSilenceDuration / 0.1).rounded()))
        let maxFrames = max(10, Int((maxWindowDuration / 0.1).rounded()))
        let minFrames = max(1, Int((minWindowDuration / 0.1).rounded()))
        let paddingFrames = 2 // 前后各留 200ms 缓冲避免切字

        var windows: [SampleWindow] = []
        var activeStart: Int?
        var silenceRun = 0

        func flush(endFrame: Int) {
            guard let start = activeStart else { return }
            let length = endFrame - start
            if length >= minFrames {
                let paddedStart = max(0, (start - paddingFrames) * frameSamples)
                let paddedEnd = min(total, (endFrame + paddingFrames) * frameSamples)
                if paddedEnd > paddedStart {
                    windows.append(SampleWindow(startSample: paddedStart, endSample: paddedEnd))
                }
            }
            activeStart = nil
            silenceRun = 0
        }

        for f in 0..<frameCount {
            let isSpeech = frameRMS[f] >= energyThreshold
            if isSpeech {
                if activeStart == nil {
                    activeStart = f
                }
                silenceRun = 0
                if let start = activeStart, (f - start) >= maxFrames {
                    flush(endFrame: f)
                    activeStart = f
                }
            } else if let start = activeStart {
                silenceRun += 1
                if silenceRun >= silenceFramesNeeded {
                    let cutFrame = max(start + 1, f - silenceRun + 1)
                    flush(endFrame: cutFrame)
                } else if (f - start) >= maxFrames {
                    flush(endFrame: f)
                }
            }
        }

        if let start = activeStart {
            flush(endFrame: max(start + 1, frameCount))
        }

        // 若整段音频能量偏低但有声音，回退为固定 20s 切片以免漏录小声会议
        if windows.isEmpty {
            let globalPeak = frameRMS.max() ?? 0
            if globalPeak > 0.0005 {
                let chunk = Int(sampleRate * 20.0)
                var pos = 0
                while pos < total {
                    let end = min(total, pos + chunk)
                    windows.append(SampleWindow(startSample: pos, endSample: end))
                    pos = end
                }
            }
        }

        return windows
    }
}
