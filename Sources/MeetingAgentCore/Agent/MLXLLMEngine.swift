import Foundation
import HuggingFace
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
            return "尚未配置本地 MLX 模型路径或模型 ID，请在「设置」中选择本机模型目录或输入 HuggingFace MLX 模型 ID。"
        case .modelDirectoryInvalid(let path):
            return "所选模型目录无效（缺少 config.json）：\(path)"
        }
    }
}

/// 基于 Apple MLX Swift (`mlx-swift-lm` 3.x) 的纯原生离线大模型引擎：
/// - 支持零下载直接加载本机已缓存的 MLX safetensors 权重目录（如 Qwen3 / Qwen3.5 / Qwen2.5）
/// - 也支持传入 HuggingFace 模型 ID（如 `mlx-community/Qwen3-8B-4bit`）自动缓存后离线运行
/// - 支持长上下文（默认单次送入 48,000 字符，完整覆盖 1.5–2 小时中文会议）与流式生成
public actor MLXLLMEngine: LLMEngine {
    public nonisolated let modelIDOrPath: String
    public nonisolated let contextWindowChars: Int = 48_000

    private var cachedContainer: ModelContainer?

    public init(modelIDOrPath: String) {
        self.modelIDOrPath = modelIDOrPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public nonisolated var displayName: String {
        if modelIDOrPath.isEmpty {
            return "MLX 本地大模型 (未配置)"
        }
        let url = URL(fileURLWithPath: modelIDOrPath)
        if FileManager.default.fileExists(atPath: modelIDOrPath) {
            // 若路径位于 ~/.cache/huggingface/hub/models--org--name/snapshots/hash，提取易读名
            let comps = url.pathComponents
            if let modelComp = comps.first(where: { $0.hasPrefix("models--") }) {
                let readable = modelComp
                    .replacingOccurrences(of: "models--", with: "")
                    .replacingOccurrences(of: "--", with: "/")
                return "MLX: \(readable)"
            }
            return "MLX: \(url.lastPathComponent)"
        }
        return "MLX: \(modelIDOrPath)"
    }

    public func generate(
        request: LLMGenerationRequest,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let container = try await ensureLoaded()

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
            output += chunk
            onToken?(chunk)
        }
        return output
    }

    public func unload() {
        cachedContainer = nil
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
            container = try await LLMModelFactory.shared.loadContainer(
                from: #hubDownloader(),
                using: #huggingFaceTokenizerLoader(),
                configuration: ModelConfiguration(id: modelIDOrPath)
            )
        }

        self.cachedContainer = container
        return container
    }
}
