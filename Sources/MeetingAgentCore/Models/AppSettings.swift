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
    case anthropicCompatible = "anthropic_api"
    case openAICompatible = "openai_api"
    case mlxLocal = "mlx_local"
    case appleFoundation = "apple_foundation"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .anthropicCompatible: return "Claude Code / Anthropic 兼容 API (本地 1234 / 云端)"
        case .openAICompatible: return "OpenAI 兼容 API (本地 1234/v1 / 云端通用)"
        case .mlxLocal: return "内置 MLX 本地权重引擎"
        case .appleFoundation: return "Apple FoundationModels (系统内置 3B)"
        }
    }

    public var isAPIBased: Bool {
        self == .anthropicCompatible || self == .openAICompatible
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
    public var apiBaseURL: String
    public var apiKey: String
    public var apiModelName: String
    public var apiEnableThinking: Bool
    public var didMigrateToAPIBackendV1: Bool
    public var modelScopeBaseURL: String
    public var fluidAudioRegistryURL: String
    public var customSenseVoiceDirectory: String
    public var mlxModelIDOrPath: String
    public var defaultExportDirectory: String
    public var markdownTemplate: MarkdownTemplateStyle
    public var includeCollapsedTranscriptInMarkdown: Bool
    public var includeObsidianWikiLinks: Bool
    public var autoExportMarkdownAfterMinutes: Bool
    public var copyAudioAlongsideMarkdown: Bool

    public static func defaultAPIBaseURL() -> String {
        let env = ProcessInfo.processInfo.environment
        return env["ANTHROPIC_BASE_URL"] ?? env["OPENAI_BASE_URL"] ?? "http://127.0.0.1:1234"
    }

    public static func defaultAPIKey() -> String {
        let env = ProcessInfo.processInfo.environment
        return env["ANTHROPIC_AUTH_TOKEN"] ?? env["ANTHROPIC_API_KEY"] ?? env["OPENAI_API_KEY"] ?? "dummy"
    }

    public static func defaultAPIModel() -> String {
        let env = ProcessInfo.processInfo.environment
        return env["ANTHROPIC_MODEL"] ?? env["OPENAI_MODEL"] ?? "axis_model"
    }

    public init(
        transcriptionBackend: TranscriptionBackendKind = .fluidAudio,
        enableDiarization: Bool = true,
        speechLocaleIdentifier: String = "zh-CN",
        llmBackend: LLMBackendKind = .anthropicCompatible,
        apiBaseURL: String = AppSettings.defaultAPIBaseURL(),
        apiKey: String = AppSettings.defaultAPIKey(),
        apiModelName: String = AppSettings.defaultAPIModel(),
        apiEnableThinking: Bool = false,
        didMigrateToAPIBackendV1: Bool = true,
        modelScopeBaseURL: String = "https://modelscope.cn",
        fluidAudioRegistryURL: String = "https://hf-mirror.com",
        customSenseVoiceDirectory: String = "",
        mlxModelIDOrPath: String = "https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit",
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
        self.apiBaseURL = apiBaseURL
        self.apiKey = apiKey
        self.apiModelName = apiModelName
        self.apiEnableThinking = apiEnableThinking
        self.didMigrateToAPIBackendV1 = didMigrateToAPIBackendV1
        self.modelScopeBaseURL = modelScopeBaseURL
        self.fluidAudioRegistryURL = fluidAudioRegistryURL
        self.customSenseVoiceDirectory = customSenseVoiceDirectory
        self.mlxModelIDOrPath = mlxModelIDOrPath
        self.defaultExportDirectory = defaultExportDirectory
        self.markdownTemplate = markdownTemplate
        self.includeCollapsedTranscriptInMarkdown = includeCollapsedTranscriptInMarkdown
        self.includeObsidianWikiLinks = includeObsidianWikiLinks
        self.autoExportMarkdownAfterMinutes = autoExportMarkdownAfterMinutes
        self.copyAudioAlongsideMarkdown = copyAudioAlongsideMarkdown
    }

    public static let recommendedModelScopeURLs: [(label: String, url: String)] = [
        ("Qwen3-4B-MLX-4bit (约 2.5GB，轻量快速)", "https://modelscope.cn/models/Qwen/Qwen3-4B-MLX-4bit"),
        ("Qwen3-8B-MLX-4bit (约 4.6GB，推荐主力)", "https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit"),
        ("Qwen3-14B-MLX-4bit (约 8.2GB，高精度)", "https://modelscope.cn/models/Qwen/Qwen3-14B-MLX-4bit")
    ]

    private enum CodingKeys: String, CodingKey {
        case transcriptionBackend, enableDiarization, speechLocaleIdentifier
        case llmBackend, apiBaseURL, apiKey, apiModelName, apiEnableThinking, didMigrateToAPIBackendV1
        case modelScopeBaseURL, fluidAudioRegistryURL, customSenseVoiceDirectory, mlxModelIDOrPath
        case defaultExportDirectory, markdownTemplate
        case includeCollapsedTranscriptInMarkdown, includeObsidianWikiLinks
        case autoExportMarkdownAfterMinutes, copyAudioAlongsideMarkdown
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        transcriptionBackend = try c.decodeIfPresent(TranscriptionBackendKind.self, forKey: .transcriptionBackend) ?? .fluidAudio
        enableDiarization = try c.decodeIfPresent(Bool.self, forKey: .enableDiarization) ?? true
        speechLocaleIdentifier = try c.decodeIfPresent(String.self, forKey: .speechLocaleIdentifier) ?? "zh-CN"
        llmBackend = try c.decodeIfPresent(LLMBackendKind.self, forKey: .llmBackend) ?? .anthropicCompatible
        apiBaseURL = try c.decodeIfPresent(String.self, forKey: .apiBaseURL) ?? AppSettings.defaultAPIBaseURL()
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? AppSettings.defaultAPIKey()
        apiModelName = try c.decodeIfPresent(String.self, forKey: .apiModelName) ?? AppSettings.defaultAPIModel()
        apiEnableThinking = try c.decodeIfPresent(Bool.self, forKey: .apiEnableThinking) ?? false
        didMigrateToAPIBackendV1 = try c.decodeIfPresent(Bool.self, forKey: .didMigrateToAPIBackendV1) ?? false
        modelScopeBaseURL = try c.decodeIfPresent(String.self, forKey: .modelScopeBaseURL) ?? "https://modelscope.cn"
        fluidAudioRegistryURL = try c.decodeIfPresent(String.self, forKey: .fluidAudioRegistryURL) ?? "https://hf-mirror.com"
        customSenseVoiceDirectory = try c.decodeIfPresent(String.self, forKey: .customSenseVoiceDirectory) ?? ""
        mlxModelIDOrPath = try c.decodeIfPresent(String.self, forKey: .mlxModelIDOrPath) ?? "https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit"
        defaultExportDirectory = try c.decodeIfPresent(String.self, forKey: .defaultExportDirectory) ?? AppSettings.defaultMeetingsDirectory().path
        markdownTemplate = try c.decodeIfPresent(MarkdownTemplateStyle.self, forKey: .markdownTemplate) ?? .standard
        includeCollapsedTranscriptInMarkdown = try c.decodeIfPresent(Bool.self, forKey: .includeCollapsedTranscriptInMarkdown) ?? true
        includeObsidianWikiLinks = try c.decodeIfPresent(Bool.self, forKey: .includeObsidianWikiLinks) ?? true
        autoExportMarkdownAfterMinutes = try c.decodeIfPresent(Bool.self, forKey: .autoExportMarkdownAfterMinutes) ?? false
        copyAudioAlongsideMarkdown = try c.decodeIfPresent(Bool.self, forKey: .copyAudioAlongsideMarkdown) ?? false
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

    /// 扫描本机 ModelScope 缓存与 `~/.cache/huggingface/hub` 中已下载的纯文本 MLX 模型，优先支持离线零下载直接加载。
    public static func discoverLocalMLXModels(
        hubDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true),
        modelScopeCacheDirectory: URL = ModelScopeDownloader.defaultCacheDirectory()
    ) -> [LocalMLXModelCandidate] {
        let fm = FileManager.default
        var candidates: [LocalMLXModelCandidate] = []

        // 1. 优先扫描本应用从 ModelScope 下载的本地模型
        if let msDirs = try? fm.contentsOfDirectory(
            at: modelScopeCacheDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for dir in msDirs where ModelScopeDownloader.hasCompleteLocalModel(at: dir) {
                let readable = "ModelScope: " + dir.lastPathComponent.replacingOccurrences(of: "--", with: "/")
                candidates.append(
                    LocalMLXModelCandidate(
                        id: dir.path,
                        displayName: readable,
                        snapshotPath: dir.path
                    )
                )
            }
        }

        // 2. 扫描 ~/.cache/huggingface/hub 中的已有本地模型
        guard let entries = try? fm.contentsOfDirectory(
            at: hubDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return candidates
        }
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
            if !decoded.didMigrateToAPIBackendV1 {
                decoded.llmBackend = .anthropicCompatible
                decoded.apiBaseURL = AppSettings.defaultAPIBaseURL()
                decoded.apiKey = AppSettings.defaultAPIKey()
                decoded.apiModelName = AppSettings.defaultAPIModel()
                decoded.didMigrateToAPIBackendV1 = true
                save(decoded)
            }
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
