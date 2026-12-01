import Foundation

// MARK: - Speaker & Transcript

public enum AudioTrackSource: String, Codable, Sendable, CaseIterable {
    case microphone = "mic"
    case systemAudio = "system"
    case importedFile = "file"

    public var displayName: String {
        switch self {
        case .microphone: return "我 (麦克风)"
        case .systemAudio: return "对方 (系统音频)"
        case .importedFile: return "导入音频"
        }
    }
}

public struct TranscriptSegment: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var startTime: TimeInterval
    public var endTime: TimeInterval
    public var speakerID: String
    public var text: String
    public var source: AudioTrackSource
    public var confidence: Double?

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        speakerID: String,
        text: String,
        source: AudioTrackSource,
        confidence: Double? = nil
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.speakerID = speakerID
        self.text = text
        self.source = source
        self.confidence = confidence
    }

    public var formattedTimestamp: String {
        Self.formatTime(startTime)
    }

    public static func formatTime(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        if h > 0 {
            return String(format: "%02d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Structured Minutes & Action Items

public struct DecisionItem: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var summary: String
    public var rationale: String?

    public init(id: UUID = UUID(), summary: String, rationale: String? = nil) {
        self.id = id
        self.summary = summary
        self.rationale = rationale
    }
}

public struct ActionItem: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var title: String
    public var owner: String
    public var dueDateText: String?
    public var isCompleted: Bool
    public var exportedToReminders: Bool

    public init(
        id: UUID = UUID(),
        title: String,
        owner: String,
        dueDateText: String? = nil,
        isCompleted: Bool = false,
        exportedToReminders: Bool = false
    ) {
        self.id = id
        self.title = title
        self.owner = owner
        self.dueDateText = dueDateText
        self.isCompleted = isCompleted
        self.exportedToReminders = exportedToReminders
    }
}

public struct TopicSection: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var title: String
    public var keyPoints: [String]
    public var openQuestions: [String]

    public init(
        id: UUID = UUID(),
        title: String,
        keyPoints: [String] = [],
        openQuestions: [String] = []
    ) {
        self.id = id
        self.title = title
        self.keyPoints = keyPoints
        self.openQuestions = openQuestions
    }
}

public struct MeetingMinutes: Codable, Sendable, Equatable {
    public var oneLineSummary: String
    public var decisions: [DecisionItem]
    public var actionItems: [ActionItem]
    public var topics: [TopicSection]
    public var tags: [String]
    public var relatedMeetingTitles: [String]
    public var generatedAt: Date
    public var modelUsed: String

    public init(
        oneLineSummary: String = "",
        decisions: [DecisionItem] = [],
        actionItems: [ActionItem] = [],
        topics: [TopicSection] = [],
        tags: [String] = ["meeting"],
        relatedMeetingTitles: [String] = [],
        generatedAt: Date = Date(),
        modelUsed: String = ""
    ) {
        self.oneLineSummary = oneLineSummary
        self.decisions = decisions
        self.actionItems = actionItems
        self.topics = topics
        self.tags = tags
        self.relatedMeetingTitles = relatedMeetingTitles
        self.generatedAt = generatedAt
        self.modelUsed = modelUsed
    }
}

// MARK: - Agent Chat & Pending Tool Proposals

public enum AgentRole: String, Codable, Sendable {
    case user
    case assistant
    case system
}

public struct AgentChatMessage: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var role: AgentRole
    public var content: String
    public var createdAt: Date

    public init(id: UUID = UUID(), role: AgentRole, content: String, createdAt: Date = Date()) {
        self.id = id
        self.role = role
        self.content = content
        self.createdAt = createdAt
    }
}

public enum AgentToolProposalKind: String, Codable, Sendable {
    case createReminder
    case createCalendarEvent
    case exportMarkdown
}

public enum ProposalStatus: String, Codable, Sendable {
    case pending
    case approved
    case rejected
    case failed
}

public struct AgentToolProposal: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var kind: AgentToolProposalKind
    public var title: String
    public var detail: String
    public var dueDateISO: String?
    public var status: ProposalStatus
    public var resultMessage: String?

    public init(
        id: UUID = UUID(),
        kind: AgentToolProposalKind,
        title: String,
        detail: String,
        dueDateISO: String? = nil,
        status: ProposalStatus = .pending,
        resultMessage: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.dueDateISO = dueDateISO
        self.status = status
        self.resultMessage = resultMessage
    }
}

// MARK: - Meeting Record

public struct MeetingRecord: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var title: String
    public var createdAt: Date
    public var duration: TimeInterval
    public var audioFilePath: String?
    public var segments: [TranscriptSegment]
    public var speakerAliases: [String: String]
    public var minutes: MeetingMinutes?
    public var chatHistory: [AgentChatMessage]
    public var toolProposals: [AgentToolProposal]
    public var lastExportedMarkdownPath: String?

    public init(
        id: UUID = UUID(),
        title: String,
        createdAt: Date = Date(),
        duration: TimeInterval = 0,
        audioFilePath: String? = nil,
        segments: [TranscriptSegment] = [],
        speakerAliases: [String: String] = ["ME": "我"],
        minutes: MeetingMinutes? = nil,
        chatHistory: [AgentChatMessage] = [],
        toolProposals: [AgentToolProposal] = [],
        lastExportedMarkdownPath: String? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.duration = duration
        self.audioFilePath = audioFilePath
        self.segments = segments
        self.speakerAliases = speakerAliases
        self.minutes = minutes
        self.chatHistory = chatHistory
        self.toolProposals = toolProposals
        self.lastExportedMarkdownPath = lastExportedMarkdownPath
    }

    public func resolvedSpeakerName(for speakerID: String) -> String {
        if let alias = speakerAliases[speakerID]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !alias.isEmpty {
            return alias
        }
        return speakerID
    }

    public var uniqueSpeakerIDs: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for segment in segments {
            if seen.insert(segment.speakerID).inserted {
                ordered.append(segment.speakerID)
            }
        }
        return ordered
    }

    public var resolvedParticipants: [String] {
        uniqueSpeakerIDs.map { resolvedSpeakerName(for: $0) }
    }

    public var plainTranscriptText: String {
        segments
            .sorted { $0.startTime < $1.startTime }
            .map { seg in
                "[\(seg.formattedTimestamp)] \(resolvedSpeakerName(for: seg.speakerID)): \(seg.text)"
            }
            .joined(separator: "\n")
    }
}

// MARK: - Markdown Templates

public enum MarkdownTemplateStyle: String, Codable, Sendable, CaseIterable, Identifiable {
    case standard = "standard"
    case technicalReview = "technical_review"
    case oneOnOne = "one_on_one"
    case concise = "concise"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standard: return "常规会议纪要 (Obsidian 兼容)"
        case .technicalReview: return "技术评审 / 架构会议"
        case .oneOnOne: return "1-on-1 沟通记录"
        case .concise: return "极简结论与待办"
        }
    }
}
