import Foundation

public struct MarkdownExportOptions: Sendable, Equatable {
    public var template: MarkdownTemplateStyle
    public var includeCollapsedTranscript: Bool
    public var includeObsidianWikiLinks: Bool
    public var copyAudioAttachment: Bool

    public init(
        template: MarkdownTemplateStyle = .standard,
        includeCollapsedTranscript: Bool = true,
        includeObsidianWikiLinks: Bool = true,
        copyAudioAttachment: Bool = false
    ) {
        self.template = template
        self.includeCollapsedTranscript = includeCollapsedTranscript
        self.includeObsidianWikiLinks = includeObsidianWikiLinks
        self.copyAudioAttachment = copyAudioAttachment
    }

    public init(settings: AppSettings) {
        self.template = settings.markdownTemplate
        self.includeCollapsedTranscript = settings.includeCollapsedTranscriptInMarkdown
        self.includeObsidianWikiLinks = settings.includeObsidianWikiLinks
        self.copyAudioAttachment = settings.copyAudioAlongsideMarkdown
    }
}

public struct MarkdownExportResult: Sendable, Equatable {
    public let fileURL: URL
    public let markdownContent: String
    public let copiedAudioURL: URL?

    public init(fileURL: URL, markdownContent: String, copiedAudioURL: URL? = nil) {
        self.fileURL = fileURL
        self.markdownContent = markdownContent
        self.copiedAudioURL = copiedAudioURL
    }
}

/// 纯原生 Markdown 纪要渲染与文件导出器（兼容 Obsidian / Notion / 任意 Markdown 编辑器）
public struct MarkdownExporter: Sendable {
    private enum SharedFormatters {
        private static let lock = NSLock()
        nonisolated(unsafe) private static let filenameFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd_HHmm"
            return formatter
        }()
        nonisolated(unsafe) private static let frontmatterFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            return formatter
        }()

        static func formatFilenamePrefix(_ date: Date) -> String {
            lock.lock()
            defer { lock.unlock() }
            return filenameFormatter.string(from: date)
        }

        static func formatFrontmatterDate(_ date: Date) -> String {
            lock.lock()
            defer { lock.unlock() }
            return frontmatterFormatter.string(from: date)
        }
    }

    public init() {}

    public func suggestedFilename(for record: MeetingRecord) -> String {
        let prefix = SharedFormatters.formatFilenamePrefix(record.createdAt)
        let sanitizedTitle = Self.sanitizeFilenameComponent(record.title)
        return "\(prefix)_\(sanitizedTitle).md"
    }

    public func render(
        record: MeetingRecord,
        options: MarkdownExportOptions = MarkdownExportOptions(),
        relativeAudioPath: String? = nil
    ) -> String {
        let durationText = Self.formatDuration(record.duration)
        let participants = record.resolvedParticipants.isEmpty ? ["我"] : record.resolvedParticipants
        let tags = Self.mergedTags(for: record, template: options.template)

        var lines: [String] = []
        // 1. YAML Frontmatter
        lines.append("---")
        lines.append("title: \"\(Self.escapeYAML(record.title))\"")
        lines.append("date: \(SharedFormatters.formatFrontmatterDate(record.createdAt))")
        lines.append("duration: \"\(durationText)\"")
        lines.append("template: \"\(options.template.rawValue)\"")
        lines.append("participants:")
        for person in participants {
            lines.append("  - \(Self.escapeYAML(person))")
        }
        lines.append("tags:")
        for tag in tags {
            lines.append("  - \(tag)")
        }
        if let relativeAudioPath, !relativeAudioPath.isEmpty {
            lines.append("audio_file: \"\(Self.escapeYAML(relativeAudioPath))\"")
        }
        if let model = record.minutes?.modelUsed, !model.isEmpty {
            lines.append("agent_model: \"\(Self.escapeYAML(model))\"")
        }
        lines.append("---")
        lines.append("")

        // 2. H1 标题
        lines.append("# \(record.title)")
        lines.append("")

        // 3. 结构化纪要主体
        if let minutes = record.minutes {
            renderMinutesBody(minutes, record: record, options: options, into: &lines)
        } else {
            lines.append("> 提示：尚未运行离线 Agent 生成结构化纪要，以下仅包含原始逐字稿。")
            lines.append("")
        }

        // 3.5 会中随手记与重点打点（位于议题拆解之后、关联历史会议之前）
        renderNotesAndBookmarksSection(record: record, into: &lines)

        // 4. 关联历史会议（Obsidian 双链）
        if options.includeObsidianWikiLinks,
           let related = record.minutes?.relatedMeetingTitles,
           !related.isEmpty {
            lines.append("## 关联历史会议")
            for title in related {
                lines.append("- [[\(title)]]")
            }
            lines.append("")
        }

        // 5. 原始逐字稿
        if options.includeCollapsedTranscript || record.minutes == nil {
            renderTranscriptSection(record: record, collapsed: options.includeCollapsedTranscript, into: &lines)
        }

        return lines.joined(separator: "\n")
    }

    public func export(
        record: MeetingRecord,
        toDirectory directoryURL: URL,
        options: MarkdownExportOptions = MarkdownExportOptions()
    ) throws -> MarkdownExportResult {
        try exportRecord(
            record: record,
            toDirectory: directoryURL,
            markdownFilename: suggestedFilename(for: record),
            options: options
        )
    }

    public func export(
        record: MeetingRecord,
        toFileURL fileURL: URL,
        options: MarkdownExportOptions = MarkdownExportOptions()
    ) throws -> MarkdownExportResult {
        let markdown: String
        if let override = record.customMarkdownOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            markdown = override
        } else {
            markdown = render(record: record, options: options, relativeAudioPath: nil)
        }
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try markdown.write(to: fileURL, atomically: true, encoding: .utf8)
        return MarkdownExportResult(fileURL: fileURL, markdownContent: markdown)
    }

    public func exportAll(
        records: [MeetingRecord],
        toDirectory directoryURL: URL,
        options: MarkdownExportOptions = MarkdownExportOptions()
    ) throws -> [URL] {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        var usedLowercasedFilenames = Set<String>()
        var exportedURLs: [URL] = []
        exportedURLs.reserveCapacity(records.count)

        for record in records {
            let baseFilename = suggestedFilename(for: record)
            let baseStem = baseFilename.hasSuffix(".md")
                ? String(baseFilename.dropLast(3))
                : baseFilename

            var uniqueFilename = baseFilename
            if usedLowercasedFilenames.contains(uniqueFilename.lowercased()) {
                var suffix = 2
                while true {
                    let candidate = "\(baseStem)_\(suffix).md"
                    if !usedLowercasedFilenames.contains(candidate.lowercased()) {
                        uniqueFilename = candidate
                        break
                    }
                    suffix += 1
                }
            }
            usedLowercasedFilenames.insert(uniqueFilename.lowercased())

            let result = try exportRecord(
                record: record,
                toDirectory: directoryURL,
                markdownFilename: uniqueFilename,
                options: options
            )
            exportedURLs.append(result.fileURL)
        }

        return exportedURLs
    }

    // MARK: - Private Helpers

    private func exportRecord(
        record: MeetingRecord,
        toDirectory directoryURL: URL,
        markdownFilename: String,
        options: MarkdownExportOptions
    ) throws -> MarkdownExportResult {
        let fm = FileManager.default
        try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        var copiedAudioURL: URL?
        var relativeAudioPath: String?
        if options.copyAudioAttachment,
           let sourcePath = record.audioFilePath,
           fm.fileExists(atPath: sourcePath) {
            let sourceURL = URL(fileURLWithPath: sourcePath)
            let attachmentsDir = directoryURL.appendingPathComponent("attachments", isDirectory: true)
            try fm.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
            let ext = sourceURL.pathExtension.isEmpty ? "m4a" : sourceURL.pathExtension
            let stem = markdownFilename.hasSuffix(".md")
                ? String(markdownFilename.dropLast(3))
                : markdownFilename
            let audioFileName = "\(stem).\(ext)"
            let destinationAudioURL = attachmentsDir.appendingPathComponent(audioFileName)
            if fm.fileExists(atPath: destinationAudioURL.path) {
                try fm.removeItem(at: destinationAudioURL)
            }
            try fm.copyItem(at: sourceURL, to: destinationAudioURL)
            copiedAudioURL = destinationAudioURL
            relativeAudioPath = "attachments/\(audioFileName)"
        }

        let targetFileURL = directoryURL.appendingPathComponent(markdownFilename)
        let markdown: String
        if let override = record.customMarkdownOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            markdown = override
        } else {
            markdown = render(record: record, options: options, relativeAudioPath: relativeAudioPath)
        }
        try markdown.write(to: targetFileURL, atomically: true, encoding: .utf8)

        return MarkdownExportResult(
            fileURL: targetFileURL,
            markdownContent: markdown,
            copiedAudioURL: copiedAudioURL
        )
    }

    private func renderMinutesBody(
        _ minutes: MeetingMinutes,
        record: MeetingRecord,
        options: MarkdownExportOptions,
        into lines: inout [String]
    ) {
        if !minutes.oneLineSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("## 一句话结论")
            lines.append(replaceAliases(in: minutes.oneLineSummary, aliases: record.speakerAliases))
            lines.append("")
        }

        if !minutes.decisions.isEmpty {
            let sectionTitle = options.template == .technicalReview ? "## 架构与技术决策" : "## 核心决策"
            lines.append(sectionTitle)
            for item in minutes.decisions {
                let summary = replaceAliases(in: item.summary, aliases: record.speakerAliases)
                if let rationale = item.rationale?.trimmingCharacters(in: .whitespacesAndNewlines), !rationale.isEmpty {
                    let cleanRationale = replaceAliases(in: rationale, aliases: record.speakerAliases)
                    lines.append("- [x] \(summary)（依据：\(cleanRationale)）")
                } else {
                    lines.append("- [x] \(summary)")
                }
            }
            lines.append("")
        }

        if !minutes.actionItems.isEmpty {
            lines.append("## 行动项（Action Items）")
            for action in minutes.actionItems {
                let checkbox = action.isCompleted ? "[x]" : "[ ]"
                let owner = record.resolvedSpeakerName(for: action.owner)
                let title = replaceAliases(in: action.title, aliases: record.speakerAliases)
                if let due = action.dueDateText?.trimmingCharacters(in: .whitespacesAndNewlines), !due.isEmpty {
                    lines.append("- \(checkbox) **@\(owner)** \(title) 📅 \(due)")
                } else {
                    lines.append("- \(checkbox) **@\(owner)** \(title)")
                }
            }
            lines.append("")
        }

        if options.template != .concise, !minutes.topics.isEmpty {
            let topicHeader: String
            switch options.template {
            case .technicalReview: topicHeader = "## 评审议题与风险点"
            case .oneOnOne: topicHeader = "## 沟通要点与反馈"
            default: topicHeader = "## 议题拆解"
            }
            lines.append(topicHeader)
            for (idx, topic) in minutes.topics.enumerated() {
                lines.append("### \(idx + 1). \(replaceAliases(in: topic.title, aliases: record.speakerAliases))")
                for point in topic.keyPoints {
                    lines.append("- \(replaceAliases(in: point, aliases: record.speakerAliases))")
                }
                if !topic.openQuestions.isEmpty {
                    for question in topic.openQuestions {
                        lines.append("- **待确认**：\(replaceAliases(in: question, aliases: record.speakerAliases))")
                    }
                }
                lines.append("")
            }
        }
    }

    private func renderNotesAndBookmarksSection(
        record: MeetingRecord,
        into lines: inout [String]
    ) {
        let trimmedNotes = record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNotes.isEmpty || !record.bookmarks.isEmpty else { return }

        lines.append("## 会中随手记与重点打点")
        if !record.bookmarks.isEmpty {
            let sortedBookmarks = record.bookmarks.sorted { $0.timestamp < $1.timestamp }
            for bookmark in sortedBookmarks {
                let rawLabel = bookmark.label.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = rawLabel.isEmpty ? "重点标记" : replaceAliases(in: rawLabel, aliases: record.speakerAliases)
                lines.append("- 🔖 **[\(bookmark.formattedTimestamp)]** \(label)")
            }
            if !trimmedNotes.isEmpty {
                lines.append("")
            }
        }
        if !trimmedNotes.isEmpty {
            lines.append(replaceAliases(in: trimmedNotes, aliases: record.speakerAliases))
        }
        lines.append("")
    }

    private func renderTranscriptSection(
        record: MeetingRecord,
        collapsed: Bool,
        into lines: inout [String]
    ) {
        let sorted = record.segments.sorted { $0.startTime < $1.startTime }
        guard !sorted.isEmpty else { return }

        lines.append("## 原始逐字稿")
        if collapsed {
            lines.append("> [!abstract]- 点击展开完整逐字稿（含时间轴）")
            for seg in sorted {
                let name = record.resolvedSpeakerName(for: seg.speakerID)
                let starPrefix = seg.isStarred ? "⭐ " : ""
                lines.append("> - **[\(seg.formattedTimestamp)] \(starPrefix)\(name)**：\(seg.text)")
            }
        } else {
            for seg in sorted {
                let name = record.resolvedSpeakerName(for: seg.speakerID)
                let starPrefix = seg.isStarred ? "⭐ " : ""
                lines.append("- **[\(seg.formattedTimestamp)] \(starPrefix)\(name)**：\(seg.text)")
            }
        }
        lines.append("")
    }

    private func replaceAliases(in text: String, aliases: [String: String]) -> String {
        var output = text
        for (speakerID, alias) in aliases {
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, speakerID != trimmed else { continue }
            output = output.replacingOccurrences(of: speakerID, with: trimmed)
        }
        return output
    }

    private static func mergedTags(for record: MeetingRecord, template: MarkdownTemplateStyle) -> [String] {
        var tags = record.minutes?.tags ?? ["meeting"]
        if !tags.contains("meeting") {
            tags.insert("meeting", at: 0)
        }
        if template == .technicalReview && !tags.contains("tech-review") {
            tags.append("tech-review")
        } else if template == .oneOnOne && !tags.contains("1on1") {
            tags.append("1on1")
        }
        return Array(NSOrderedSet(array: tags).compactMap { $0 as? String })
    }

    public static func sanitizeFilenameComponent(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = raw
            .components(separatedBy: invalid)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "_")
        return cleaned.isEmpty ? "未命名会议" : String(cleaned.prefix(64))
    }

    private static func escapeYAML(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return "\(h)h\(m)m"
        }
        if m > 0 {
            return "\(m)m\(s)s"
        }
        return "\(s)s"
    }
}
