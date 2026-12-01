import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

public enum FoundationLLMEngineError: Error, LocalizedError {
    case requiresMacOS26
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .requiresMacOS26:
            return "Apple FoundationModels 需要 macOS 26 及以上系统"
        case .unavailable(let reason):
            return "Apple 端侧内置模型当前不可用：\(reason)。请在设置中切换为「MLX 本地大模型」。"
        }
    }
}

/// macOS 26 原生系统端侧模型引擎（零下载即用；受 4,096 token 窗口限制，Orchestrator 会自动为其启用 Map-Reduce 分块）
public struct AppleFoundationLLMEngine: LLMEngine {
    public let displayName = "Apple FoundationModels (系统 3B)"
    // 4096 tokens 在中文下约 3500-4000 字符，为 system prompt 和输出预留安全空间
    public let contextWindowChars = 2400

    public init() {}

    public func generate(
        request: LLMGenerationRequest,
        onToken: (@Sendable (String) -> Void)?
    ) async throws -> String {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            throw FoundationLLMEngineError.requiresMacOS26
        }

        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            throw FoundationLLMEngineError.unavailable("\(model.availability)")
        }

        let session = LanguageModelSession(model: model, instructions: request.systemPrompt)
        let options = GenerationOptions(temperature: Double(request.temperature))
        let response = try await session.respond(to: request.userPrompt, options: options)
        let content = response.content
        onToken?(content)
        return content
        #else
        throw FoundationLLMEngineError.requiresMacOS26
        #endif
    }

    public func unload() async {}
}
