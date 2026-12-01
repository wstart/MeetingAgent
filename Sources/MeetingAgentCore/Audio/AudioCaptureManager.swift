@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

public struct RecordedMeetingAudio: Sendable {
    public let micFileURL: URL?
    public let systemFileURL: URL?
    public let mixedFileURL: URL
    public let duration: TimeInterval
    public let micAppearedSilent: Bool
    public let systemAudioAppearedSilent: Bool

    public init(
        micFileURL: URL?,
        systemFileURL: URL?,
        mixedFileURL: URL,
        duration: TimeInterval,
        micAppearedSilent: Bool = false,
        systemAudioAppearedSilent: Bool
    ) {
        self.micFileURL = micFileURL
        self.systemFileURL = systemFileURL
        self.mixedFileURL = mixedFileURL
        self.duration = duration
        self.micAppearedSilent = micAppearedSilent
        self.systemAudioAppearedSilent = systemAudioAppearedSilent
    }
}

public struct LiveAudioChunk: Sendable {
    public let samples: [Float]
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let source: AudioTrackSource

    public init(
        samples: [Float],
        startTime: TimeInterval,
        endTime: TimeInterval,
        source: AudioTrackSource
    ) {
        self.samples = samples
        self.startTime = startTime
        self.endTime = endTime
        self.source = source
    }
}

public struct AudioLevelSnapshot: Sendable {
    public let micLevel: Float
    public let systemLevel: Float
    public let elapsedSeconds: TimeInterval
    public let systemSilenceWarning: Bool
    public let isPaused: Bool

    public init(
        micLevel: Float,
        systemLevel: Float,
        elapsedSeconds: TimeInterval,
        systemSilenceWarning: Bool,
        isPaused: Bool = false
    ) {
        self.micLevel = micLevel
        self.systemLevel = systemLevel
        self.elapsedSeconds = elapsedSeconds
        self.systemSilenceWarning = systemSilenceWarning
        self.isPaused = isPaused
    }
}

public enum AudioCaptureError: Error, LocalizedError {
    case alreadyRecording
    case notRecording
    case microphonePermissionDenied
    case processTapFailed(OSStatus)
    case aggregateDeviceFailed(OSStatus)
    case ioProcFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording: return "当前已在录音中"
        case .notRecording: return "当前未在录音"
        case .microphonePermissionDenied: return "麦克风权限未授权，请在「系统设置 → 隐私与安全性 → 麦克风」中允许 MeetingAgent"
        case .processTapFailed(let status): return "创建 Core Audio Process Tap 失败（OSStatus: \(status)）"
        case .aggregateDeviceFailed(let status): return "创建聚合音频设备失败（OSStatus: \(status)）"
        case .ioProcFailed(let status): return "启动系统音频 IO 回调失败（OSStatus: \(status)）"
        }
    }
}

/// 准实时字幕滚动切块缓冲器（16kHz Mono Float32，最多保留 6 秒 = 96,000 个采样）：
/// - 当缓冲时长 ≥ 4.0 秒且最近 300ms RMS < 0.008（说话停顿），或缓冲达到 6.0 秒上限时触发检查
/// - 若整块峰值 RMS ≥ 0.005，则输出 `LiveAudioChunk` 并清空缓冲；若为静音则直接清空缓冲以恒定内存上限
final class LiveChunkRollingBuffer: @unchecked Sendable {
    static let sampleRate: Double = AudioFileLoader.targetSampleRate
    static let minChunkSamples: Int = 64_000     // 4.0s @ 16kHz
    static let maxChunkSamples: Int = 96_000     // 6.0s @ 16kHz
    static let tailSilenceSamples: Int = 4_800   // 300ms @ 16kHz
    static let stepSamples: Int = 1_600          // 100ms 步进检查边界
    static let tailSilenceRMSThreshold: Float = 0.008
    static let chunkPeakRMSThreshold: Float = 0.005

    private let lock = NSLock()
    private let source: AudioTrackSource
    private var buffer: [Float] = []
    private var chunkStartFrame: Int = 0
    private var totalAcceptedFrames: Int = 0

    init(source: AudioTrackSource) {
        self.source = source
        self.buffer.reserveCapacity(Self.maxChunkSamples)
    }

    func append(_ incoming: [Float]) -> [LiveAudioChunk] {
        guard !incoming.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }

        var readyChunks: [LiveAudioChunk] = []
        var offset = 0

        while offset < incoming.count {
            let remainingCapacity = Self.maxChunkSamples - buffer.count
            let sliceCount = min(Self.stepSamples, min(remainingCapacity, incoming.count - offset))
            buffer.append(contentsOf: incoming[offset..<(offset + sliceCount)])
            totalAcceptedFrames += sliceCount
            offset += sliceCount

            let currentCount = buffer.count
            guard currentCount >= Self.minChunkSamples else { continue }

            let hitMaxCap = currentCount >= Self.maxChunkSamples
            let hitPause: Bool
            if hitMaxCap {
                hitPause = false
            } else {
                let tailStart = max(0, currentCount - Self.tailSilenceSamples)
                let tailRMS = Self.computeRangeRMS(buffer, start: tailStart, end: currentCount)
                hitPause = tailRMS < Self.tailSilenceRMSThreshold
            }

            if hitMaxCap || hitPause {
                let peakRMS = Self.computePeakFrameRMS(buffer, frameSize: Self.stepSamples)
                if peakRMS >= Self.chunkPeakRMSThreshold {
                    let startSec = Double(chunkStartFrame) / Self.sampleRate
                    let endSec = Double(totalAcceptedFrames) / Self.sampleRate
                    readyChunks.append(
                        LiveAudioChunk(
                            samples: buffer,
                            startTime: startSec,
                            endTime: endSec,
                            source: source
                        )
                    )
                }
                buffer.removeAll(keepingCapacity: true)
                chunkStartFrame = totalAcceptedFrames
            }
        }

        return readyChunks
    }

    func reset() {
        lock.lock()
        buffer.removeAll(keepingCapacity: false)
        buffer.reserveCapacity(Self.maxChunkSamples)
        chunkStartFrame = 0
        totalAcceptedFrames = 0
        lock.unlock()
    }

    static func computeRangeRMS(_ samples: [Float], start: Int, end: Int) -> Float {
        let clampedStart = max(0, start)
        let clampedEnd = min(samples.count, end)
        let count = clampedEnd - clampedStart
        guard count > 0 else { return 0 }

        var sumSquares: Float = 0
        for i in clampedStart..<clampedEnd {
            let s = samples[i]
            sumSquares += s * s
        }
        return sqrt(sumSquares / Float(count))
    }

    static func computePeakFrameRMS(_ samples: [Float], frameSize: Int = 1_600) -> Float {
        guard !samples.isEmpty else { return 0 }
        let step = max(1, frameSize)
        var peak: Float = 0
        var pos = 0
        while pos < samples.count {
            let end = min(samples.count, pos + step)
            let rms = computeRangeRMS(samples, start: pos, end: end)
            if rms > peak {
                peak = rms
            }
            pos = end
        }
        return peak
    }
}

/// 纯原生双轨流式音频采集器：
/// - 轨道 1（麦克风 / 我）：AVAudioEngine 直接采集原始 PCM 并无状态重采样至 16kHz Float32（不开启 VoiceProcessing，避免与 Process Tap 争抢 HAL Aggregate Device 导致静音）
/// - 轨道 2（系统音频 / 对方）：Core Audio Process Tap（macOS 14.2+，绑定默认输出设备时钟源，免虚拟声卡）
/// - 全程通过 `StreamingWAVWriter` 边录边写盘，支持暂停/继续与准实时语音块切分回调
public final class AudioCaptureManager: @unchecked Sendable {
    public typealias LevelHandler = @Sendable (AudioLevelSnapshot) -> Void
    public typealias LiveChunkHandler = @Sendable (LiveAudioChunk) -> Void

    private let stateLock = NSLock()
    private var isRecording = false
    private var isPaused = false
    private var startDate: Date?
    private var pauseStartDate: Date?
    private var accumulatedPauseDuration: TimeInterval = 0
    private var captureSystemAudioRequested = true

    private var activeOutputDirectory: URL?
    private var activeMeetingID: UUID?
    private var activeMicFileURL: URL?
    private var activeSystemFileURL: URL?

    // Streaming WAV Writers (Disk-backed, < 2MB constant memory)
    private var micWriter: StreamingWAVWriter?
    private var systemWriter: StreamingWAVWriter?

    // Live Subtitle Rolling Chunk Buffers (<= 6s each)
    private let micChunkBuffer = LiveChunkRollingBuffer(source: .microphone)
    private let systemChunkBuffer = LiveChunkRollingBuffer(source: .systemAudio)
    private let liveChunkCallbackQueue = DispatchQueue(label: "com.meetingagent.livechunk.callback", qos: .utility)

    // Microphone
    private var audioEngine: AVAudioEngine?

    // System Audio Process Tap
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let systemTapQueue = DispatchQueue(label: "com.meetingagent.systemtap", qos: .userInitiated)
    private var systemSampleRate: Double = 48_000
    private var systemChannels: Int = 1

    // Callbacks & Timers
    private var levelTimer: DispatchSourceTimer?
    private var levelHandler: LevelHandler?
    private var liveChunkHandler: LiveChunkHandler?

    public init() {}

    public var isCurrentlyPaused: Bool {
        stateLock.withLock {
            isRecording && isPaused
        }
    }

    public func requestMicrophonePermissionIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    /// 旧签名向后兼容重载：默认写入 Application Support/MeetingAgent/Audio 下的临时会议 ID，stopRecording 时可自动迁移到目标目录
    public func startRecording(
        captureSystemAudio: Bool = true,
        onLevelUpdate: LevelHandler? = nil
    ) async throws {
        let defaultAudioDir = AppSettings.appSupportDirectory().appendingPathComponent("Audio", isDirectory: true)
        try await startRecording(
            outputDirectory: defaultAudioDir,
            meetingID: UUID(),
            captureSystemAudio: captureSystemAudio,
            onLevelUpdate: onLevelUpdate,
            onLiveChunk: nil
        )
    }

    /// 流式边录边写盘入口：直接向 `\(meetingID)_mic.wav` 与 `\(meetingID)_system.wav` 流式写入 16kHz Float32 WAV
    public func startRecording(
        outputDirectory: URL,
        meetingID: UUID,
        captureSystemAudio: Bool = true,
        onLevelUpdate: LevelHandler? = nil,
        onLiveChunk: (@Sendable (LiveAudioChunk) -> Void)? = nil
    ) async throws {
        let granted = await requestMicrophonePermissionIfNeeded()
        guard granted else {
            throw AudioCaptureError.microphonePermissionDenied
        }

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let micURL = outputDirectory.appendingPathComponent("\(meetingID.uuidString)_mic.wav")
        let sysURL = captureSystemAudio
            ? outputDirectory.appendingPathComponent("\(meetingID.uuidString)_system.wav")
            : nil

        try beginRecordingState(
            outputDirectory: outputDirectory,
            meetingID: meetingID,
            micURL: micURL,
            sysURL: sysURL,
            captureSystemAudio: captureSystemAudio,
            onLevelUpdate: onLevelUpdate,
            onLiveChunk: onLiveChunk
        )

        micChunkBuffer.reset()
        systemChunkBuffer.reset()

        do {
            let createdMicWriter = try StreamingWAVWriter(url: micURL)
            let createdSysWriter = try sysURL.map { try StreamingWAVWriter(url: $0) }

            stateLock.withLock {
                self.micWriter = createdMicWriter
                self.systemWriter = createdSysWriter
            }

            try startMicrophoneCapture()
            if captureSystemAudio {
                do {
                    try startSystemAudioProcessTap()
                } catch {
                    // 系统音 Tap 失败时不阻塞麦克风录音，由静音警告机制反馈给用户
                    stopSystemAudioProcessTap()
                }
            }
            startLevelTimer()
        } catch {
            cleanupFailedStart()
            throw error
        }
    }

    public func pauseRecording() throws {
        try stateLock.withLock {
            guard isRecording else {
                throw AudioCaptureError.notRecording
            }
            guard !isPaused else { return }
            isPaused = true
            pauseStartDate = Date()
        }
    }

    public func resumeRecording() throws {
        try stateLock.withLock {
            guard isRecording else {
                throw AudioCaptureError.notRecording
            }
            guard isPaused else { return }
            if let pausedAt = pauseStartDate {
                accumulatedPauseDuration += max(0, Date().timeIntervalSince(pausedAt))
            }
            pauseStartDate = nil
            isPaused = false
        }
    }

    public func stopRecording() throws -> RecordedMeetingAudio {
        let (dir, id): (URL, UUID) = try stateLock.withLock {
            guard isRecording else {
                throw AudioCaptureError.notRecording
            }
            let d = activeOutputDirectory ?? AppSettings.appSupportDirectory().appendingPathComponent("Audio", isDirectory: true)
            let m = activeMeetingID ?? UUID()
            return (d, m)
        }
        return try stopRecording(outputDirectory: dir, meetingID: id)
    }

    public func stopRecording(outputDirectory: URL, meetingID: UUID) throws -> RecordedMeetingAudio {
        let stopContext: (
            elapsed: TimeInterval,
            captureSys: Bool,
            micWriter: StreamingWAVWriter?,
            sysWriter: StreamingWAVWriter?,
            writtenMicURL: URL?,
            writtenSysURL: URL?
        ) = try stateLock.withLock {
            guard isRecording else {
                throw AudioCaptureError.notRecording
            }
            let elapsed = effectiveElapsedLocked(at: Date())
            return (
                elapsed,
                captureSystemAudioRequested,
                micWriter,
                systemWriter,
                activeMicFileURL,
                activeSystemFileURL
            )
        }

        // 1. 停止硬件采集与轮询定时器，确保后续无新采样写入
        stopHardwareAndTimer()

        // 2. 同步等待流式写入队列落盘并释放句柄，再提取最终统计值
        stopContext.micWriter?.close()
        stopContext.sysWriter?.close()
        let micStats = stopContext.micWriter?.snapshotStats() ?? (totalFrames: 0, latestRMS: 0, peakRMS: 0)
        let sysStats = stopContext.sysWriter?.snapshotStats() ?? (totalFrames: 0, latestRMS: 0, peakRMS: 0)

        micChunkBuffer.reset()
        systemChunkBuffer.reset()
        resetState()

        let duration = max(0.1, stopContext.elapsed)
        let micAppearedSilent = duration >= 1.5 && micStats.peakRMS < 0.0001
        let systemAppearedSilent = stopContext.captureSys && duration >= 3.0 && sysStats.peakRMS < 0.0001

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let targetMicURL = outputDirectory.appendingPathComponent("\(meetingID.uuidString)_mic.wav")
        let targetSysURL = outputDirectory.appendingPathComponent("\(meetingID.uuidString)_system.wav")
        let targetMixedURL = outputDirectory.appendingPathComponent("\(meetingID.uuidString)_mixed.wav")

        // 兼容旧签名调用：若流式写入的临时路径与最终目标不一致，先做原子移动
        if let srcMic = stopContext.writtenMicURL,
           srcMic.standardizedFileURL != targetMicURL.standardizedFileURL,
           FileManager.default.fileExists(atPath: srcMic.path) {
            try? FileManager.default.removeItem(at: targetMicURL)
            try FileManager.default.moveItem(at: srcMic, to: targetMicURL)
        }
        if let srcSys = stopContext.writtenSysURL,
           srcSys.standardizedFileURL != targetSysURL.standardizedFileURL,
           FileManager.default.fileExists(atPath: srcSys.path) {
            try? FileManager.default.removeItem(at: targetSysURL)
            try FileManager.default.moveItem(at: srcSys, to: targetSysURL)
        }

        let hasAudibleMic = micStats.totalFrames > 0 && micStats.peakRMS >= 0.0001
        let hasAudibleSystem = stopContext.captureSys && sysStats.totalFrames > 0 && sysStats.peakRMS >= 0.0001

        // 3. 流式分块混音（每次读取 32,768 帧，内存峰值 < 1MB）
        try Self.mixWAVFilesStreaming(
            micURL: hasAudibleMic ? targetMicURL : nil,
            systemURL: hasAudibleSystem ? targetSysURL : nil,
            outputURL: targetMixedURL
        )

        // 4. 清理全静音或空轨道文件，避免下游对静音 WAV 空跑转写与说话人分离
        let finalMicURL: URL?
        if hasAudibleMic && !micAppearedSilent {
            finalMicURL = targetMicURL
        } else {
            try? FileManager.default.removeItem(at: targetMicURL)
            finalMicURL = nil
        }

        let finalSysURL: URL?
        if hasAudibleSystem && !systemAppearedSilent {
            finalSysURL = targetSysURL
        } else {
            try? FileManager.default.removeItem(at: targetSysURL)
            finalSysURL = nil
        }

        return RecordedMeetingAudio(
            micFileURL: finalMicURL,
            systemFileURL: finalSysURL,
            mixedFileURL: targetMixedURL,
            duration: duration,
            micAppearedSilent: micAppearedSilent,
            systemAudioAppearedSilent: systemAppearedSilent
        )
    }

    // MARK: - Internal State & Sample Routing

    private func beginRecordingState(
        outputDirectory: URL,
        meetingID: UUID,
        micURL: URL,
        sysURL: URL?,
        captureSystemAudio: Bool,
        onLevelUpdate: LevelHandler?,
        onLiveChunk: LiveChunkHandler?
    ) throws {
        try stateLock.withLock {
            if isRecording {
                throw AudioCaptureError.alreadyRecording
            }
            isRecording = true
            isPaused = false
            startDate = Date()
            pauseStartDate = nil
            accumulatedPauseDuration = 0
            captureSystemAudioRequested = captureSystemAudio
            activeOutputDirectory = outputDirectory
            activeMeetingID = meetingID
            activeMicFileURL = micURL
            activeSystemFileURL = sysURL
            levelHandler = onLevelUpdate
            liveChunkHandler = onLiveChunk
        }
    }

    /// 计算扣除暂停耗时后的有效录音秒数（调用方需持有 `stateLock`）
    private func effectiveElapsedLocked(at now: Date) -> TimeInterval {
        guard let started = startDate else { return 0 }
        let ongoingPause = (isPaused ? pauseStartDate.map { max(0, now.timeIntervalSince($0)) } : nil) ?? 0
        return max(0, now.timeIntervalSince(started) - accumulatedPauseDuration - ongoingPause)
    }

    private func processCapturedSamples(_ samples: [Float], source: AudioTrackSource) {
        guard !samples.isEmpty else { return }

        let (writer, chunkHandler): (StreamingWAVWriter?, LiveChunkHandler?) = stateLock.withLock {
            guard isRecording, !isPaused else {
                return (nil, nil)
            }
            let targetWriter = (source == .microphone) ? micWriter : systemWriter
            return (targetWriter, liveChunkHandler)
        }

        guard let writer else { return }
        writer.append(samples)

        if let chunkHandler {
            let rollingBuffer = (source == .microphone) ? micChunkBuffer : systemChunkBuffer
            let chunks = rollingBuffer.append(samples)
            if !chunks.isEmpty {
                liveChunkCallbackQueue.async {
                    for chunk in chunks {
                        chunkHandler(chunk)
                    }
                }
            }
        }
    }

    // MARK: - Microphone Capture (AVAudioEngine — Stateless Direct PCM Extraction)

    private func startMicrophoneCapture() throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        // 重要：不要启用 setVoiceProcessingEnabled(true)，
        // 在 macOS 上 VoiceProcessing 会创建私有 VoIP Aggregate Device，
        // 与 Core Audio Process Tap 争抢 HAL IO 导致音频流全 0 静音。
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioLoadError.unsupportedFormat
        }

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let mono = Self.extractMonoFloatSamples(from: buffer)
            guard !mono.isEmpty else { return }
            let resampled = Self.linearResample(
                mono,
                fromRate: buffer.format.sampleRate,
                toRate: AudioFileLoader.targetSampleRate
            )
            self.processCapturedSamples(resampled, source: .microphone)
        }

        engine.prepare()
        try engine.start()
        self.audioEngine = engine
    }

    public static func extractMonoFloatSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0 else { return [] }

        if let floatData = buffer.floatChannelData {
            if buffer.format.isInterleaved && channelCount > 1 {
                let ptr = floatData[0]
                var mono = [Float](repeating: 0, count: frameCount)
                let inv = 1.0 / Float(channelCount)
                for i in 0..<frameCount {
                    var sum: Float = 0
                    for ch in 0..<channelCount {
                        sum += ptr[i * channelCount + ch]
                    }
                    mono[i] = sum * inv
                }
                return mono
            } else if channelCount == 1 {
                return Array(UnsafeBufferPointer(start: floatData[0], count: frameCount))
            } else {
                var mono = [Float](repeating: 0, count: frameCount)
                let inv = 1.0 / Float(channelCount)
                for ch in 0..<channelCount {
                    let chPtr = floatData[ch]
                    for i in 0..<frameCount {
                        mono[i] += chPtr[i] * inv
                    }
                }
                return mono
            }
        }

        if let int16Data = buffer.int16ChannelData {
            let scale: Float = 1.0 / Float(Int16.max)
            var mono = [Float](repeating: 0, count: frameCount)
            let inv = scale / Float(channelCount)
            for ch in 0..<channelCount {
                let chPtr = int16Data[ch]
                for i in 0..<frameCount {
                    mono[i] += Float(chPtr[i]) * inv
                }
            }
            return mono
        }

        if let int32Data = buffer.int32ChannelData {
            let scale: Float = 1.0 / Float(Int32.max)
            var mono = [Float](repeating: 0, count: frameCount)
            let inv = scale / Float(channelCount)
            for ch in 0..<channelCount {
                let chPtr = int32Data[ch]
                for i in 0..<frameCount {
                    mono[i] += Float(chPtr[i]) * inv
                }
            }
            return mono
        }

        return []
    }

    // MARK: - System Audio Capture (Core Audio Process Tap)

    private func startSystemAudioProcessTap() throws {
        let tapDescription = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        tapDescription.name = "MeetingAgent System Audio Tap"
        tapDescription.uuid = UUID()
        tapDescription.isPrivate = true
        tapDescription.muteBehavior = .unmuted

        var createdTapID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
        guard tapStatus == noErr else {
            throw AudioCaptureError.processTapFailed(tapStatus)
        }
        self.tapID = createdTapID

        // 查询 Tap 的原生流格式（采样率 & 声道数）
        var streamDesc = AudioStreamBasicDescription()
        var descSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(createdTapID, &formatAddress, 0, nil, &descSize, &streamDesc) == noErr {
            if streamDesc.mSampleRate > 0 {
                self.systemSampleRate = streamDesc.mSampleRate
            }
            if streamDesc.mChannelsPerFrame > 0 {
                self.systemChannels = Int(streamDesc.mChannelsPerFrame)
            }
        }

        let aggregateUID = "com.meetingagent.tap.aggregate.\(UUID().uuidString)"
        var aggregateDict: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "MeetingAgent System Tap Aggregate",
            kAudioAggregateDeviceUIDKey as String: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [
                    kAudioSubTapUIDKey as String: tapDescription.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey as String: true
                ]
            ]
        ]

        // 绑定默认输出设备作为 Aggregate Device 的主时钟源，保证 IO 回调稳定触发
        if let outputUID = Self.defaultOutputDeviceUID() {
            aggregateDict[kAudioAggregateDeviceMainSubDeviceKey as String] = outputUID
            aggregateDict[kAudioAggregateDeviceSubDeviceListKey as String] = [
                [kAudioSubDeviceUIDKey as String: outputUID]
            ]
        }

        var createdAggregateID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDict as CFDictionary, &createdAggregateID)
        guard aggStatus == noErr else {
            throw AudioCaptureError.aggregateDeviceFailed(aggStatus)
        }
        self.aggregateDeviceID = createdAggregateID

        let sourceRate = self.systemSampleRate
        let channels = max(1, self.systemChannels)

        var createdIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProcID, createdAggregateID, systemTapQueue) {
            [weak self] _, inInputData, _, _, _ in
            guard let self else { return }
            let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard let first = bufferList.first, let mData = first.mData, first.mDataByteSize > 0 else {
                return
            }
            let floatCount = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            guard floatCount > 0 else { return }
            let ptr = mData.assumingMemoryBound(to: Float.self)
            let raw = UnsafeBufferPointer(start: ptr, count: floatCount)

            let mono: [Float]
            let actualChannels = max(1, Int(first.mNumberChannels))
            if actualChannels > 1 && channels > 1 {
                let frameCount = floatCount / actualChannels
                var downmixed = [Float](repeating: 0, count: frameCount)
                let inv = 1.0 / Float(actualChannels)
                for i in 0..<frameCount {
                    var sum: Float = 0
                    for c in 0..<actualChannels {
                        sum += raw[i * actualChannels + c]
                    }
                    downmixed[i] = sum * inv
                }
                mono = downmixed
            } else {
                mono = Array(raw)
            }

            let resampled = Self.linearResample(mono, fromRate: sourceRate, toRate: AudioFileLoader.targetSampleRate)
            self.processCapturedSamples(resampled, source: .systemAudio)
        }

        guard ioStatus == noErr, let createdIOProcID else {
            throw AudioCaptureError.ioProcFailed(ioStatus)
        }
        self.ioProcID = createdIOProcID

        let startStatus = AudioDeviceStart(createdAggregateID, createdIOProcID)
        guard startStatus == noErr else {
            throw AudioCaptureError.ioProcFailed(startStatus)
        }
    }

    private static func defaultOutputDeviceUID() -> String? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }

        var uid: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &uidAddress, 0, nil, &uidSize, &uid) == noErr,
              let cfUID = uid?.takeUnretainedValue() else {
            return nil
        }
        return cfUID as String
    }

    private func stopSystemAudioProcessTap() {
        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            if let ioProcID {
                AudioDeviceStop(aggregateDeviceID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
                self.ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    // MARK: - Timers & Cleanup

    private func startLevelTimer() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.15, repeating: 0.15)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Date()
            let state: (
                recording: Bool,
                paused: Bool,
                elapsed: TimeInterval,
                captureSys: Bool,
                micWriter: StreamingWAVWriter?,
                sysWriter: StreamingWAVWriter?,
                handler: LevelHandler?
            ) = self.stateLock.withLock {
                (
                    self.isRecording,
                    self.isPaused,
                    self.effectiveElapsedLocked(at: now),
                    self.captureSystemAudioRequested,
                    self.micWriter,
                    self.systemWriter,
                    self.levelHandler
                )
            }

            guard state.recording, let handler = state.handler else { return }
            let micStats = state.micWriter?.snapshotStats() ?? (totalFrames: 0, latestRMS: 0, peakRMS: 0)
            let sysStats = state.sysWriter?.snapshotStats() ?? (totalFrames: 0, latestRMS: 0, peakRMS: 0)

            let micLvl: Float = state.paused ? 0 : min(1.0, micStats.latestRMS * 6.0)
            let sysLvl: Float = state.paused ? 0 : min(1.0, sysStats.latestRMS * 6.0)
            let silentWarning = !state.paused
                && state.captureSys
                && state.elapsed >= 4.0
                && sysStats.peakRMS < 0.0001

            handler(AudioLevelSnapshot(
                micLevel: micLvl,
                systemLevel: sysLvl,
                elapsedSeconds: state.elapsed,
                systemSilenceWarning: silentWarning,
                isPaused: state.paused
            ))
        }
        timer.resume()
        self.levelTimer = timer
    }

    private func stopHardwareAndTimer() {
        levelTimer?.cancel()
        levelTimer = nil

        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            audioEngine = nil
        }

        stopSystemAudioProcessTap()
    }

    private func resetState() {
        stateLock.withLock {
            isRecording = false
            isPaused = false
            startDate = nil
            pauseStartDate = nil
            accumulatedPauseDuration = 0
            activeOutputDirectory = nil
            activeMeetingID = nil
            activeMicFileURL = nil
            activeSystemFileURL = nil
            micWriter = nil
            systemWriter = nil
            levelHandler = nil
            liveChunkHandler = nil
        }
    }

    private func cleanupFailedStart() {
        stopHardwareAndTimer()

        let (mWriter, sWriter, mURL, sURL) = stateLock.withLock {
            (micWriter, systemWriter, activeMicFileURL, activeSystemFileURL)
        }
        mWriter?.close()
        sWriter?.close()
        if let mURL { try? FileManager.default.removeItem(at: mURL) }
        if let sURL { try? FileManager.default.removeItem(at: sURL) }

        micChunkBuffer.reset()
        systemChunkBuffer.reset()
        resetState()
    }

    // MARK: - DSP & Streaming Mix Utilities

    public static func linearResample(_ samples: [Float], fromRate: Double, toRate: Double) -> [Float] {
        guard !samples.isEmpty, fromRate > 0, toRate > 0 else { return [] }
        if abs(fromRate - toRate) < 1.0 {
            return samples
        }
        let ratio = toRate / fromRate
        let outCount = max(1, Int(Double(samples.count) * ratio))
        var output = [Float](repeating: 0, count: outCount)
        let step = fromRate / toRate
        let maxIndex = samples.count - 1

        for i in 0..<outCount {
            let srcPos = Double(i) * step
            let idx = Int(srcPos)
            let frac = Float(srcPos - Double(idx))
            let s0 = samples[min(idx, maxIndex)]
            let s1 = samples[min(idx + 1, maxIndex)]
            output[i] = s0 + (s1 - s0) * frac
        }
        return output
    }

    public static func mixTracks(mic: [Float], system: [Float]) -> [Float] {
        let count = max(mic.count, system.count)
        guard count > 0 else { return [] }
        var mixed = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let m = i < mic.count ? mic[i] : 0
            let s = i < system.count ? system[i] : 0
            mixed[i] = max(-1.0, min(1.0, (m + s) * 0.8))
        }
        return mixed
    }

    /// 流式分块读取单声道 16kHz WAV 并混音输出（每次处理 32,768 帧，常驻内存约 384KB < 1MB）
    public static func mixWAVFilesStreaming(
        micURL: URL?,
        systemURL: URL?,
        outputURL: URL,
        chunkFrames: AVAudioFrameCount = 32_768
    ) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: AudioFileLoader.targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AudioLoadError.unsupportedFormat
        }

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let outFile = try AVAudioFile(
            forWriting: outputURL,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        let micFile: AVAudioFile? = micURL.flatMap { url in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try? AVAudioFile(forReading: url)
        }
        let sysFile: AVAudioFile? = systemURL.flatMap { url in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try? AVAudioFile(forReading: url)
        }

        let blockSize = max(1_024, chunkFrames)
        guard let micBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockSize),
              let sysBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockSize),
              let outBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockSize) else {
            throw AudioLoadError.unsupportedFormat
        }

        var micEOF = (micFile == nil) || ((micFile?.length ?? 0) <= 0)
        var sysEOF = (sysFile == nil) || ((sysFile?.length ?? 0) <= 0)
        var totalWrittenFrames = 0

        while !micEOF || !sysEOF {
            var micCount = 0
            if !micEOF, let mFile = micFile {
                let remaining = mFile.length - mFile.framePosition
                if remaining <= 0 {
                    micEOF = true
                } else {
                    let toRead = AVAudioFrameCount(min(AVAudioFramePosition(blockSize), remaining))
                    micBuf.frameLength = 0
                    do {
                        try mFile.read(into: micBuf, frameCount: toRead)
                        micCount = Int(micBuf.frameLength)
                        if micCount == 0 || mFile.framePosition >= mFile.length {
                            micEOF = true
                        }
                    } catch {
                        micEOF = true
                    }
                }
            }

            var sysCount = 0
            if !sysEOF, let sFile = sysFile {
                let remaining = sFile.length - sFile.framePosition
                if remaining <= 0 {
                    sysEOF = true
                } else {
                    let toRead = AVAudioFrameCount(min(AVAudioFramePosition(blockSize), remaining))
                    sysBuf.frameLength = 0
                    do {
                        try sFile.read(into: sysBuf, frameCount: toRead)
                        sysCount = Int(sysBuf.frameLength)
                        if sysCount == 0 || sFile.framePosition >= sFile.length {
                            sysEOF = true
                        }
                    } catch {
                        sysEOF = true
                    }
                }
            }

            let count = max(micCount, sysCount)
            if count == 0 {
                break
            }

            outBuf.frameLength = AVAudioFrameCount(count)
            if let outPtr = outBuf.floatChannelData?[0] {
                let micPtr = micBuf.floatChannelData?[0]
                let sysPtr = sysBuf.floatChannelData?[0]
                for i in 0..<count {
                    let m: Float = (i < micCount) ? (micPtr?[i] ?? 0) : 0
                    let s: Float = (i < sysCount) ? (sysPtr?[i] ?? 0) : 0
                    outPtr[i] = max(-1.0, min(1.0, (m + s) * 0.8))
                }
            }

            try outFile.write(from: outBuf)
            totalWrittenFrames += count
        }

        // 若双轨均为空或全静音，写入 0.1s（1,600 帧）合法静音 WAV 保证文件可被播放器/转写器正常打开
        if totalWrittenFrames == 0 {
            let fallbackFrames: AVAudioFrameCount = 1_600
            outBuf.frameLength = fallbackFrames
            if let outPtr = outBuf.floatChannelData?[0] {
                for i in 0..<Int(fallbackFrames) {
                    outPtr[i] = 0
                }
            }
            try outFile.write(from: outBuf)
        }
    }
}
