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
/// - 轨道 1（麦克风 / 我）：AVAudioEngine 直接采集原始 PCM 并无状态重采样至 16kHz Float32（不开启 VoiceProcessing，避免与 Process Tap 争抢 HAL Aggregate Device 导致静音）
/// - 轨道 2（系统音频 / 对方）：Core Audio Process Tap（macOS 14.2+，绑定默认输出设备时钟源，免虚拟声卡）
public final class AudioCaptureManager: @unchecked Sendable {
    public typealias LevelHandler = @Sendable (AudioLevelSnapshot) -> Void

    private let stateLock = NSLock()
    private var isRecording = false
    private var startDate: Date?

    // Microphone
    private var audioEngine: AVAudioEngine?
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
        let started: Date = try stateLock.withLock {
            guard isRecording else {
                throw AudioCaptureError.notRecording
            }
            return startDate ?? Date()
        }

        let duration = max(0.1, Date().timeIntervalSince(started))
        let micPeak = micAccumulator.snapshotRMS().peak
        let systemPeak = systemAccumulator.snapshotRMS().peak
        let micAppearedSilent = duration >= 1.5 && micPeak < 0.0001
        let systemAppearedSilent = duration >= 3.0 && systemPeak < 0.0001

        cleanupAll()

        let micSamples = micAccumulator.drainSamples()
        let sysSamples = systemAccumulator.drainSamples()

        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        var micURL: URL?
        if !micSamples.isEmpty && !micAppearedSilent {
            let url = outputDirectory.appendingPathComponent("\(meetingID.uuidString)_mic.wav")
            try AudioFileLoader.write16kMonoWAV(samples: micSamples, to: url)
            micURL = url
        } else if !micSamples.isEmpty {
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
            micAppearedSilent: micAppearedSilent,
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

        let accumulator = self.micAccumulator
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            let mono = Self.extractMonoFloatSamples(from: buffer)
            guard !mono.isEmpty else { return }
            let resampled = Self.linearResample(
                mono,
                fromRate: buffer.format.sampleRate,
                toRate: AudioFileLoader.targetSampleRate
            )
            accumulator.append(resampled)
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
                micLevel: min(1.0, mic.latest * 6.0),
                systemLevel: min(1.0, sys.latest * 6.0),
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
