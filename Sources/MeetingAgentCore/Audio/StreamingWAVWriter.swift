@preconcurrency import AVFoundation
import Foundation

/// 线程安全的 16kHz Mono Float32 流式 WAV 写入器：
/// - 内部使用串行队列与固定大小（32,768 帧 ≈ 128KB）复用缓冲直接落盘
/// - 不在内存中驻留历史采样，2 小时会议内存占用恒定 < 2MB，异常退出时磁盘仍保留已写采样
public final class StreamingWAVWriter: @unchecked Sendable {
    public let url: URL
    public let sampleRate: Double

    private let writerQueue = DispatchQueue(label: "com.meetingagent.streamingwavwriter", qos: .utility)
    private let chunkCapacity: Int = 32_768
    private let reusableBuffer: AVAudioPCMBuffer

    private var audioFile: AVAudioFile?
    private var totalFrames: Int = 0
    private var latestRMS: Float = 0
    private var peakRMS: Float = 0
    private var isClosed: Bool = false

    public init(url: URL, sampleRate: Double = AudioFileLoader.targetSampleRate) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ),
        let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(chunkCapacity)
        ) else {
            throw AudioLoadError.unsupportedFormat
        }

        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        self.url = url
        self.sampleRate = sampleRate
        self.reusableBuffer = buffer
        self.audioFile = file
    }

    deinit {
        audioFile = nil
    }

    public func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        writerQueue.async { [self] in
            guard !self.isClosed, let file = self.audioFile else { return }

            let rms = AudioFileLoader.computeRMS(samples)
            self.latestRMS = rms
            if rms > self.peakRMS {
                self.peakRMS = rms
            }

            var offset = 0
            while offset < samples.count {
                let count = min(self.chunkCapacity, samples.count - offset)
                self.reusableBuffer.frameLength = AVAudioFrameCount(count)
                if let dst = self.reusableBuffer.floatChannelData?[0] {
                    samples.withUnsafeBufferPointer { src in
                        guard let base = src.baseAddress else { return }
                        dst.update(from: base.advanced(by: offset), count: count)
                    }
                }
                do {
                    try file.write(from: self.reusableBuffer)
                    self.totalFrames += count
                } catch {
                    break
                }
                offset += count
            }
        }
    }

    public func snapshotStats() -> (totalFrames: Int, latestRMS: Float, peakRMS: Float) {
        writerQueue.sync {
            (totalFrames: self.totalFrames, latestRMS: self.latestRMS, peakRMS: self.peakRMS)
        }
    }

    public func close() {
        writerQueue.sync {
            self.isClosed = true
            self.audioFile = nil
        }
    }
}
