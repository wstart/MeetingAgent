@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

public struct RecordedMeetingAudio: Sendable {
    public let micFileURL: URL?
    public let systemFileURL: URL?
    public let mixedFileURL: URL
    public let duration: TimeInterval
    public let systemAudioAppearedSilent: Bool

    public init(
        micFileURL: URL?,
        systemFileURL: URL?,
        mixedFileURL: URL,
        duration: TimeInterval,
        systemAudioAppearedSilent: Bool
    ) {
        self.micFileURL = micFileURL
        self.systemFileURL = systemFileURL
        self.mixedFileURL = mixedFileURL
        self.duration = duration
        self.systemAudioAppearedSilent = systemAudioAppearedSilent
    }
}

public struct AudioLevelSnapshot: Sendable {
    public let micLevel: Float
    public let systemLevel: Float
    public let elapsedSeconds: TimeInterval
    public let systemSilenceWarning: Bool

    public init(
        micLevel: Float,
        systemLevel: Float,
        elapsedSeconds: TimeInterval,
        systemSilenceWarning: Bool
    ) {
        self.micLevel = micLevel
        self.systemLevel = systemLevel
        self.elapsedSeconds = elapsedSeconds
        self.systemSilenceWarning = systemSilenceWarning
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

/// 线程安全的 16kHz Mono Float32 采样累加缓冲器
private final class SampleAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var latestRMS: Float = 0
    private var maxObservedRMS: Float = 0

    func append(_ newSamples: [Float]) {
        guard !newSamples.isEmpty else { return }
        let rms = AudioFileLoader.computeRMS(newSamples)
        lock.lock()
        samples.append(contentsOf: newSamples)
        latestRMS = rms
        if rms > maxObservedRMS {
            maxObservedRMS = rms
        }
        lock.unlock()
    }

    func snapshotRMS() -> (latest: Float, peak: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (latestRMS, maxObservedRMS)
    }

    func drainSamples() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let copy = samples
        samples.removeAll(keepingCapacity: false)
        return copy
    }
}

/// 纯原生双轨音频采集器：
/// - 轨道 1（麦克风 / 我）：AVAudioEngine（优先开启 VoiceProcessing 回声消除）
/// - 轨道 2（系统音频 / 对方）：Core Audio Process Tap（macOS 14.2+，免虚拟声卡）
public final class AudioCaptureManager: @unchecked Sendable {
    public typealias LevelHandler = @Sendable (AudioLevelSnapshot) -> Void

    private let stateLock = NSLock()
    private var isRecording = false
    private var startDate: Date?

    // Microphone
    private var audioEngine: AVAudioEngine?
    private var micConverter: AVAudioConverter?
    private let micAccumulator = SampleAccumulator()

    // System Audio Process Tap
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let systemTapQueue = DispatchQueue(label: "com.meetingagent.systemtap", qos: .userInitiated)
    private var systemSampleRate: Double = 48_000
    private var systemChannels: Int = 1
    private let systemAccumulator = SampleAccumulator()

    // Level polling timer
    private var levelTimer: DispatchSourceTimer?
    private var levelHandler: LevelHandler?

    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: AudioFileLoader.targetSampleRate,
        channels: 1,
        interleaved: false
    )!

    public init() {}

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

    public func startRecording(
        captureSystemAudio: Bool = true,
        onLevelUpdate: LevelHandler? = nil
    ) async throws {
        let granted = await requestMicrophonePermissionIfNeeded()
        guard granted else {
            throw AudioCaptureError.microphonePermissionDenied
        }

        try beginRecordingState(onLevelUpdate: onLevelUpdate)

        _ = micAccumulator.drainSamples()
        _ = systemAccumulator.drainSamples()

        do {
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
            cleanupAll()
            throw error
        }
    }

    public func stopRecording(outputDirectory: URL, meetingID: UUID) throws -> RecordedMeetingAudio {
        stateLock.lock()
        guard isRecording else {
            stateLock.unlock()
            throw AudioCaptureError.notRecording
        }
        let started = startDate ?? Date()
        stateLock.unlock()

        let duration = max(0.1, Date().timeIntervalSince(started))
        let systemPeak = systemAccumulator.snapshotRMS().peak
        let systemAppearedSilent = duration >= 3.0 && systemPeak < 0.0001

        cleanupAll()

        let micSamples = micAccumulator.drainSamples()
        let sysSamples = systemAccumulator.drainSamples()

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        var micURL: URL?
        if !micSamples.isEmpty {
            let url = outputDirectory.appendingPathComponent("\(meetingID.uuidString)_mic.wav")
            try AudioFileLoader.write16kMonoWAV(samples: micSamples, to: url)
            micURL = url
        }

        var sysURL: URL?
        if !sysSamples.isEmpty && !systemAppearedSilent {
            let url = outputDirectory.appendingPathComponent("\(meetingID.uuidString)_system.wav")
            try AudioFileLoader.write16kMonoWAV(samples: sysSamples, to: url)
            sysURL = url
        }

        let mixedSamples = Self.mixTracks(mic: micSamples, system: sysSamples)
        let mixedURL = outputDirectory.appendingPathComponent("\(meetingID.uuidString)_mixed.wav")
        try AudioFileLoader.write16kMonoWAV(
            samples: mixedSamples.isEmpty ? [Float](repeating: 0, count: 1600) : mixedSamples,
            to: mixedURL
        )

        return RecordedMeetingAudio(
            micFileURL: micURL,
            systemFileURL: sysURL,
            mixedFileURL: mixedURL,
            duration: duration,
            systemAudioAppearedSilent: systemAppearedSilent
        )
    }

    private func beginRecordingState(onLevelUpdate: LevelHandler?) throws {
        try stateLock.withLock {
            if isRecording {
                throw AudioCaptureError.alreadyRecording
            }
            isRecording = true
            startDate = Date()
            levelHandler = onLevelUpdate
        }
    }

    // MARK: - Microphone Capture (AVAudioEngine)

    private func startMicrophoneCapture() throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        // 优先启用苹果原生回声消除（AEC），失败时自动降级
        try? inputNode.setVoiceProcessingEnabled(true)

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: inputFormat, to: Self.targetFormat) else {
            throw AudioLoadError.converterCreationFailed
        }
        self.micConverter = converter

        let accumulator = self.micAccumulator
        let targetFormat = Self.targetFormat
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            guard buffer.frameLength > 0 else { return }
            let ratio = targetFormat.sampleRate / buffer.format.sampleRate
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }
            var error: NSError?
            final class OnceFlag: @unchecked Sendable { var consumed = false }
            let flag = OnceFlag()
            converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if flag.consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                flag.consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            if error == nil, outBuffer.frameLength > 0, let channelData = outBuffer.floatChannelData?[0] {
                let samples = Array(UnsafeBufferPointer(start: channelData, count: Int(outBuffer.frameLength)))
                accumulator.append(samples)
            }
        }

        engine.prepare()
        try engine.start()
        self.audioEngine = engine
    }

    // MARK: - System Audio Capture (Core Audio Process Tap)

    private func startSystemAudioProcessTap() throws {
        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDescription.name = "MeetingAgent System Audio Tap"
        tapDescription.uuid = UUID()
        tapDescription.isMono = true
        tapDescription.isExclusive = true
        tapDescription.isMixdown = true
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
        let aggregateDict: [String: Any] = [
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

        var createdAggregateID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDict as CFDictionary, &createdAggregateID)
        guard aggStatus == noErr else {
            throw AudioCaptureError.aggregateDeviceFailed(aggStatus)
        }
        self.aggregateDeviceID = createdAggregateID

        let accumulator = self.systemAccumulator
        let sourceRate = self.systemSampleRate
        let channels = max(1, self.systemChannels)

        var createdIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&createdIOProcID, createdAggregateID, systemTapQueue) {
            _, inInputData, _, _, _ in
            let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard let first = bufferList.first, let mData = first.mData, first.mDataByteSize > 0 else {
                return
            }
            let floatCount = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            guard floatCount > 0 else { return }
            let ptr = mData.assumingMemoryBound(to: Float.self)
            let raw = UnsafeBufferPointer(start: ptr, count: floatCount)

            let mono: [Float]
            if channels > 1 && first.mNumberChannels > 1 {
                let frameCount = floatCount / Int(first.mNumberChannels)
                let ch = Int(first.mNumberChannels)
                var downmixed = [Float](repeating: 0, count: frameCount)
                for i in 0..<frameCount {
                    var sum: Float = 0
                    for c in 0..<ch {
                        sum += raw[i * ch + c]
                    }
                    downmixed[i] = sum / Float(ch)
                }
                mono = downmixed
            } else {
                mono = Array(raw)
            }

            let resampled = Self.linearResample(mono, fromRate: sourceRate, toRate: AudioFileLoader.targetSampleRate)
            accumulator.append(resampled)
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
            self.stateLock.lock()
            let recording = self.isRecording
            let started = self.startDate
            let handler = self.levelHandler
            self.stateLock.unlock()

            guard recording, let started, let handler else { return }
            let elapsed = Date().timeIntervalSince(started)
            let mic = self.micAccumulator.snapshotRMS()
            let sys = self.systemAccumulator.snapshotRMS()
            let silentWarning = elapsed >= 4.0 && sys.peak < 0.0001
            handler(AudioLevelSnapshot(
                micLevel: min(1.0, mic.latest * 4.0),
                systemLevel: min(1.0, sys.latest * 4.0),
                elapsedSeconds: elapsed,
                systemSilenceWarning: silentWarning
            ))
        }
        timer.resume()
        self.levelTimer = timer
    }

    private func cleanupAll() {
        levelTimer?.cancel()
        levelTimer = nil

        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            audioEngine = nil
        }
        micConverter = nil

        stopSystemAudioProcessTap()

        stateLock.lock()
        isRecording = false
        startDate = nil
        levelHandler = nil
        stateLock.unlock()
    }

    // MARK: - DSP Utilities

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
}
