import Foundation

public enum TranscriptionBackendKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case fluidAudio = "fluid_audio"
    case appleSpeech = "apple_speech"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fluidAudio: return "FluidAudio (CoreML ANE + 说话人分离)"
        case .appleSpeech: return "Apple 原生离线转写 (SpeechAnalyzer)"
        }
    }
}

public enum LLMBackendKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case mlxLocal = "mlx_local"
    case appleFoundation = "apple_foundation"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .mlxLocal: return "MLX 本地大模型 (长上下文 + Tool Calling)"
        case .appleFoundation: return "Apple FoundationModels (系统内置 3B)"
        }
    }
}

public struct LocalMLXModelCandidate: Identifiable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let snapshotPath: String

    public init(id: String, displayName: String, snapshotPath: String) {
        self.id = id
        self.displayName = displayName
        self.snapshotPath = snapshotPath
    }
}

public struct AppSettings: Codable, Sendable, Equatable {
    public var transcriptionBackend: TranscriptionBackendKind
    public var enableDiarization: Bool
    public var speechLocaleIdentifier: String
    public var llmBackend: LLMBackendKind
    public var mlxModelIDOrPath: String
    public var defaultExportDirectory: String
    public var markdownTemplate: MarkdownTemplateStyle
    public var includeCollapsedTranscriptInMarkdown: Bool
    public var includeObsidianWikiLinks: Bool
    public var autoExportMarkdownAfterMinutes: Bool
    public var copyAudioAlongsideMarkdown: Bool

    public init(
        transcriptionBackend: TranscriptionBackendKind = .fluidAudio,
        enableDiarization: Bool = true,
        speechLocaleIdentifier: String = "zh-CN",
        llmBackend: LLMBackendKind = .mlxLocal,
        mlxModelIDOrPath: String = "",
        defaultExportDirectory: String = AppSettings.defaultMeetingsDirectory().path,
        markdownTemplate: MarkdownTemplateStyle = .standard,
        includeCollapsedTranscriptInMarkdown: Bool = true,
        includeObsidianWikiLinks: Bool = true,
        autoExportMarkdownAfterMinutes: Bool = false,
        copyAudioAlongsideMarkdown: Bool = false
    ) {
        self.transcriptionBackend = transcriptionBackend
        self.enableDiarization = enableDiarization
        self.speechLocaleIdentifier = speechLocaleIdentifier
        self.llmBackend = llmBackend
        self.mlxModelIDOrPath = mlxModelIDOrPath
        self.defaultExportDirectory = defaultExportDirectory
        self.markdownTemplate = markdownTemplate
        self.includeCollapsedTranscriptInMarkdown = includeCollapsedTranscriptInMarkdown
        self.includeObsidianWikiLinks = includeObsidianWikiLinks
        self.autoExportMarkdownAfterMinutes = autoExportMarkdownAfterMinutes
        self.copyAudioAlongsideMarkdown = copyAudioAlongsideMarkdown
    }

    public static func defaultMeetingsDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("MeetingAgentNotes", isDirectory: true)
    }

    public static func appSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("MeetingAgent", isDirectory: true)
    }

    /// 扫描本机 `~/.cache/huggingface/hub` 中已下载的纯文本 MLX 模型，优先支持离线零下载直接加载。
    public static func discoverLocalMLXModels(
        hubDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    ) -> [LocalMLXModelCandidate] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: hubDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var candidates: [LocalMLXModelCandidate] = []
        for dir in entries where dir.lastPathComponent.hasPrefix("models--") {
            let folderName = dir.lastPathComponent
            let lower = folderName.lowercased()
            // 排除 OCR / Whisper / Embedding / 纯视觉或非 LLM 模型
            if lower.contains("whisper") || lower.contains("ocr") || lower.contains("embed") || lower.contains("florence") || lower.contains("tokenizer") || lower.contains("-vl-") {
                continue
            }
            // 仅筛选 MLX 社区或含 safetensors + config.json 的本地权重目录
            let snapshotsDir = dir.appendingPathComponent("snapshots", isDirectory: true)
            guard let snaps = try? fm.contentsOfDirectory(
                at: snapshotsDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for snap in snaps {
                let configURL = snap.appendingPathComponent("config.json")
                guard fm.fileExists(atPath: configURL.path),
                      let files = try? fm.contentsOfDirectory(atPath: snap.path),
                      files.contains(where: { $0.hasSuffix(".safetensors") }) else {
                    continue
                }
                let readable = folderName
                    .replacingOccurrences(of: "models--", with: "")
                    .replacingOccurrences(of: "--", with: "/")
                candidates.append(
                    LocalMLXModelCandidate(
                        id: snap.path,
                        displayName: readable,
                        snapshotPath: snap.path
                    )
                )
                break
            }
        }

        return candidates.sorted { lhs, rhs in
            // 优先把 mlx-community 的模型排在前面
            let lMLX = lhs.displayName.lowercased().contains("mlx")
            let rMLX = rhs.displayName.lowercased().contains("mlx")
            if lMLX != rMLX { return lMLX }
            return lhs.displayName < rhs.displayName
        }
    }
}

public enum SettingsStorage {
    private static let key = "com.meetingagent.appSettings.v1"

    public static func load() -> AppSettings {
        if let data = UserDefaults.standard.data(forKey: key),
           var decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            if decoded.mlxModelIDOrPath.isEmpty,
               let first = AppSettings.discoverLocalMLXModels().first {
                decoded.mlxModelIDOrPath = first.snapshotPath
            }
            return decoded
        }
        var defaults = AppSettings()
        if let first = AppSettings.discoverLocalMLXModels().first {
            defaults.mlxModelIDOrPath = first.snapshotPath
        }
        return defaults
    }

    public static func save(_ settings: AppSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
