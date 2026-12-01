import FluidAudio
import Foundation

public enum FluidAudioEngineError: Error, LocalizedError {
    case emptyAudio

    public var errorDescription: String? {
        switch self {
        case .emptyAudio: return "音频中未检测到有效人声采样"
        }
    }
}

/// 基于 FluidAudio（CoreML + Apple Neural Engine）的纯原生离线转写与说话人分离引擎：
/// - ASR：SenseVoiceSmall (FP16 on ANE)，中文与中英混杂准确率高、低功耗不发热
/// - 分段：基于短时 RMS 能量自动在静音谷值处切分为 ≤22s 语音段，保留精确时间轴
/// - Diarization：OfflineDiarizerManager (Pyannote + WeSpeaker CoreML on ANE)
private final class SendableDiarizerBox: @unchecked Sendable {
    let manager: OfflineDiarizerManager
    init(_ manager: OfflineDiarizerManager) {
        self.manager = manager
    }
}

public actor FluidAudioEngine: TranscriptionEngine {
    public nonisolated let displayName = "FluidAudio (SenseVoice ANE + 说话人分离)"

    private var senseVoice: SenseVoiceManager?
    private var diarizerBox: SendableDiarizerBox?

    public init() {}

    public func configureRegistry(baseURL: String) {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            ModelRegistry.baseURL = trimmed
        }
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

        // 1. 加载或复用 SenseVoiceSmall CoreML 模型
        if senseVoice == nil {
            onProgress?(TranscriptionProgress(stage: "加载 SenseVoice CoreML 模型 (ANE)...", fractionCompleted: 0.15))
            senseVoice = try await SenseVoiceManager.load(precision: .fp16)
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
            try await created.prepareModels()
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
