import Foundation

public struct TranscriptionProgress: Sendable {
    public let stage: String
    public let fractionCompleted: Double

    public init(stage: String, fractionCompleted: Double) {
        self.stage = stage
        self.fractionCompleted = fractionCompleted
    }
}

public protocol TranscriptionEngine: Sendable {
    var displayName: String { get }

    func transcribeFile(
        url: URL,
        source: AudioTrackSource,
        defaultSpeakerID: String,
        enableDiarization: Bool,
        localeIdentifier: String,
        onProgress: (@Sendable (TranscriptionProgress) -> Void)?
    ) async throws -> [TranscriptSegment]
}

public struct SpeakerTurn: Sendable, Equatable {
    public let speakerID: String
    public let startTime: TimeInterval
    public let endTime: TimeInterval

    public init(speakerID: String, startTime: TimeInterval, endTime: TimeInterval) {
        self.speakerID = speakerID
        self.startTime = startTime
        self.endTime = endTime
    }
}

/// 将转写片段与说话人分离时间段按最大重叠时长对齐，并合并相邻同说话人的碎句
public enum TranscriptPostProcessor {
    public static func assignSpeakers(
        segments: [TranscriptSegment],
        turns: [SpeakerTurn]
    ) -> [TranscriptSegment] {
        guard !turns.isEmpty else { return segments }

        return segments.map { segment in
            var bestSpeaker = segment.speakerID
            var bestOverlap: TimeInterval = 0

            for turn in turns {
                let overlapStart = max(segment.startTime, turn.startTime)
                let overlapEnd = min(segment.endTime, turn.endTime)
                let overlap = overlapEnd - overlapStart
                if overlap > bestOverlap {
                    bestOverlap = overlap
                    bestSpeaker = turn.speakerID
                }
            }

            var updated = segment
            updated.speakerID = bestSpeaker
            return updated
        }
    }

    public static func mergeSortedSegments(
        _ segments: [TranscriptSegment],
        maxGapSeconds: TimeInterval = 1.8
    ) -> [TranscriptSegment] {
        let sorted = segments
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startTime < $1.startTime }

        var merged: [TranscriptSegment] = []
        for seg in sorted {
            if var last = merged.last,
               last.speakerID == seg.speakerID,
               last.source == seg.source,
               (seg.startTime - last.endTime) <= maxGapSeconds,
               (last.text.count + seg.text.count) <= 220 {
                let joiner = needsSpace(between: last.text, and: seg.text) ? " " : ""
                last.text += joiner + seg.text
                last.endTime = max(last.endTime, seg.endTime)
                merged[merged.count - 1] = last
            } else {
                merged.append(seg)
            }
        }
        return merged
    }

    private static func needsSpace(between lhs: String, and rhs: String) -> Bool {
        guard let lastChar = lhs.last, let firstChar = rhs.first else { return false }
        return lastChar.isASCII && lastChar.isLetter && firstChar.isASCII && firstChar.isLetter
    }
}
