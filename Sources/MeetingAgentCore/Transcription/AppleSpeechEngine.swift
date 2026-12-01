import AVFoundation
import CoreMedia
import Foundation
import Speech

public enum AppleSpeechEngineError: Error, LocalizedError {
    case requiresMacOS26
    case transcriberUnavailable
    case localeNotSupported(String)

    public var errorDescription: String? {
        switch self {
        case .requiresMacOS26: return "Apple 原生 SpeechAnalyzer 需要 macOS 26 及以上系统"
        case .transcriberUnavailable: return "当前设备不支持 Apple 端侧 SpeechTranscriber"
        case .localeNotSupported(let id): return "Apple SpeechTranscriber 不支持语言区域：\(id)"
        }
    }
}

/// macOS 26 原生离线转写引擎（SpeechAnalyzer + SpeechTranscriber），零额外包体积，ANE 硬件加速
public struct AppleSpeechEngine: TranscriptionEngine {
    public let displayName = "Apple SpeechAnalyzer (原生离线)"

    public init() {}

    public func transcribeFile(
        url: URL,
        source: AudioTrackSource,
        defaultSpeakerID: String,
        enableDiarization: Bool,
        localeIdentifier: String,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [TranscriptSegment] {
        guard #available(macOS 26.0, *) else {
            throw AppleSpeechEngineError.requiresMacOS26
        }

        guard SpeechTranscriber.isAvailable else {
            throw AppleSpeechEngineError.transcriberUnavailable
        }

        onProgress?(TranscriptionProgress(stage: "检查 Apple 端侧语音模型...", fractionCompleted: 0.1))

        let requestedLocale = Locale(identifier: localeIdentifier)
        let targetLocale: Locale
        if let supported = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) {
            targetLocale = supported
        } else if let zh = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "zh-CN")) {
            targetLocale = zh
        } else {
            throw AppleSpeechEngineError.localeNotSupported(localeIdentifier)
        }

        let transcriber = SpeechTranscriber(
            locale: targetLocale,
            preset: .timeIndexedTranscriptionWithAlternatives
        )

        // 确保所需语言模型资产已在系统就绪
        if let installationRequest = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            onProgress?(TranscriptionProgress(stage: "准备 Apple 离线语音资产...", fractionCompleted: 0.25))
            try await installationRequest.downloadAndInstall()
        }

        onProgress?(TranscriptionProgress(stage: "正在使用 Apple Neural Engine 离线转写...", fractionCompleted: 0.45))

        let audioFile = try AVAudioFile(forReading: url)
        let analyzer = try await SpeechAnalyzer(
            inputAudioFile: audioFile,
            modules: [transcriber],
            finishAfterFile: true
        )

        var segments: [TranscriptSegment] = []
        for try await result in transcriber.results {
            guard result.isFinal else { continue }
            let rawText = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { continue }

            let startSec = max(0, CMTimeGetSeconds(result.range.start))
            let durSec = max(0.2, CMTimeGetSeconds(result.range.duration))
            segments.append(
                TranscriptSegment(
                    startTime: startSec.isFinite ? startSec : 0,
                    endTime: (startSec + durSec).isFinite ? (startSec + durSec) : 0.2,
                    speakerID: defaultSpeakerID,
                    text: rawText,
                    source: source
                )
            )
        }

        // 确保 analyzer 生命周期延续至消费结束
        _ = analyzer
        onProgress?(TranscriptionProgress(stage: "转写完成", fractionCompleted: 1.0))
        return TranscriptPostProcessor.mergeSortedSegments(segments)
    }
}
