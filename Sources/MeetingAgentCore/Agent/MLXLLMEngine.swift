import Foundation
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

public enum MLXLLMEngineError: Error, LocalizedError {
    case missingModelConfiguration
    case modelDirectoryInvalid(String)

    public var errorDescription: String? {
        switch self {
        case .missingModelConfiguration:
            return "尚未配置 ModelScope 模型链接或本地 MLX 模型路径，请在「设置」中填写 ModelScope URL 或选择本地目录。"
        case .modelDirectoryInvalid(let path):
            return "所选模型目录无效（缺少 config.json）：\(path)"
        }
    }
}

/// 基于 Apple MLX Swift (`mlx-swift-lm` 3.x) 的纯原生离线大模型引擎：
/// - 远程下载默认通过 **ModelScope URL**（`https://modelscope.cn`）直接拉取并缓存到本地
/// - 同时支持零下载直接加载本机已缓存的 MLX safetensors 权重目录
/// - 支持长上下文（默认单次送入 48,000 字符，完整覆盖 1.5–2 小时中文会议）与流式生成
public actor MLXLLMEngine: LLMEngine {
    public nonisolated let modelIDOrPath: String
    public nonisolated let modelScopeBaseURL: String
    public nonisolated let contextWindowChars: Int = 48_000

    private var cachedContainer: ModelContainer?

    public init(
        modelIDOrPath: String,
        modelScopeBaseURL: String = "https://modelscope.cn"
    ) {
        self.modelIDOrPath = modelIDOrPath.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelScopeBaseURL = modelScopeBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public nonisolated var displayName: String {
        if modelIDOrPath.isEmpty {
            return "MLX 本地大模型 (未配置)"
        }
        let expanded = (modelIDOrPath as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: expanded) {
            let url = URL(fileURLWithPath: expanded)
            let comps = url.pathComponents
            if let modelComp = comps.first(where: { $0.hasPrefix("models--") }) {
                let readable = modelComp
                    .replacingOccurrences(of: "models--", with: "")
                    .replacingOccurrences(of: "--", with: "/")
                return "MLX: \(readable)"
            }
            return "MLX: \(url.lastPathComponent.replacingOccurrences(of: "--", with: "/"))"
        }
        if let ref = try? ModelScopeRepoReference.parse(modelIDOrPath, defaultBaseURL: modelScopeBaseURL) {
            return "MLX (ModelScope): \(ref.repoID)"
        }
        return "MLX: \(modelIDOrPath)"
    }

    /// 主动从 ModelScope URL 下载模型到本地缓存目录（下载完成后即可完全离线推理）
    public func preDownloadFromModelScope(
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard !modelIDOrPath.isEmpty else {
            throw MLXLLMEngineError.missingModelConfiguration
        }
        let downloader = ModelScopeDownloader(baseURL: modelScopeBaseURL)
        return try await downloader.download(
            id: modelIDOrPath,
            revision: nil,
            matching: ["*.safetensors", "*.json", "*.jinja"],
            useLatest: false
        ) { progress in
            onProgress?(progress.fractionCompleted)
        }
    }

    public func generate(
        request: LLMGenerationRequest,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String {
        try Task.checkCancellation()
        let container = try await ensureLoaded()
        try Task.checkCancellation()

        let params = GenerateParameters(
            maxTokens: request.maxTokens,
            temperature: request.temperature
        )
        let session = ChatSession(
            container,
            instructions: request.systemPrompt,
            generateParameters: params
        )

        var output = ""
        for try await chunk in session.streamResponse(to: request.userPrompt) {
            try Task.checkCancellation()
            output += chunk
            onToken?(chunk)
        }
        return output
    }

    public func unload() {
        cachedContainer = nil
        MLX.GPU.clearCache()
    }

    public func clearGPUMemoryCache() {
        MLX.GPU.clearCache()
    }

    private func ensureLoaded() async throws -> ModelContainer {
        if let cachedContainer {
            return cachedContainer
        }

        guard !modelIDOrPath.isEmpty else {
            throw MLXLLMEngineError.missingModelConfiguration
        }

        let fm = FileManager.default
        let isLocalPath = modelIDOrPath.hasPrefix("/") || modelIDOrPath.hasPrefix("~")
        let expandedPath = (modelIDOrPath as NSString).expandingTildeInPath

        let container: ModelContainer
        if isLocalPath || fm.fileExists(atPath: expandedPath) {
            let directoryURL = URL(fileURLWithPath: expandedPath, isDirectory: true)
            let configURL = directoryURL.appendingPathComponent("config.json")
            guard fm.fileExists(atPath: configURL.path) else {
                throw MLXLLMEngineError.modelDirectoryInvalid(expandedPath)
            }
            container = try await LLMModelFactory.shared.loadContainer(
                from: directoryURL,
                using: #huggingFaceTokenizerLoader()
            )
        } else {
            let downloader = ModelScopeDownloader(baseURL: modelScopeBaseURL)
            container = try await LLMModelFactory.shared.loadContainer(
                from: downloader,
                using: #huggingFaceTokenizerLoader(),
                configuration: ModelConfiguration(id: modelIDOrPath)
            )
        }

        self.cachedContainer = container
        return container
    }
}
