import Combine
import Foundation
import MeetingAgentCore

@MainActor
final class ModelDownloadStore: ObservableObject {
    @Published var modelScopeDownloadURL: String = "https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit"
    @Published var isDownloadingLLM: Bool = false
    @Published var llmDownloadProgress: Double = 0
    @Published var llmDownloadStatus: String = ""

    @Published var fluidAudioStatus: FluidAudioModelStatus = FluidAudioEngine.inspectModelStatus()
    @Published var isDownloadingASR: Bool = false
    @Published var asrDownloadStatus: String = ""

    private var llmDownloadTask: Task<Void, Never>?
    private var asrDownloadTask: Task<Void, Never>?

    init() {}

    func refreshASRStatus(customSenseVoiceDirectory: String = "") {
        fluidAudioStatus = FluidAudioEngine.inspectModelStatus(
            customSenseVoiceDirectory: customSenseVoiceDirectory
        )
    }

    func startModelScopeDownload(
        baseURL: String,
        onCompleted: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        guard !isDownloadingLLM else { return }
        let target = modelScopeDownloadURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            onError("请先填写 ModelScope 模型链接（例如 https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit）")
            return
        }

        llmDownloadTask?.cancel()
        isDownloadingLLM = true
        llmDownloadProgress = 0
        llmDownloadStatus = "正在连接 ModelScope 获取文件列表..."

        let engine = MLXLLMEngine(
            modelIDOrPath: target,
            modelScopeBaseURL: baseURL
        )

        llmDownloadTask = Task { @MainActor [weak self] in
            do {
                let localURL = try await engine.preDownloadFromModelScope { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, self.isDownloadingLLM else { return }
                        self.llmDownloadProgress = fraction
                        let pct = Int((fraction * 100).rounded())
                        self.llmDownloadStatus = "正在从 ModelScope 下载模型权重：\(pct)%"
                    }
                }
                try Task.checkCancellation()
                guard let self else { return }
                self.isDownloadingLLM = false
                self.llmDownloadProgress = 1.0
                self.llmDownloadStatus = "下载完成：\(localURL.lastPathComponent)"
                self.llmDownloadTask = nil
                onCompleted(localURL.path)
            } catch is CancellationError {
                guard let self else { return }
                self.isDownloadingLLM = false
                self.llmDownloadStatus = "已取消下载"
                self.llmDownloadTask = nil
            } catch {
                guard let self else { return }
                if Task.isCancelled {
                    self.isDownloadingLLM = false
                    self.llmDownloadStatus = "已取消下载"
                    self.llmDownloadTask = nil
                    return
                }
                self.isDownloadingLLM = false
                self.llmDownloadStatus = "下载失败：\(error.localizedDescription)"
                self.llmDownloadTask = nil
                onError(error.localizedDescription)
            }
        }
    }

    func cancelModelScopeDownload() {
        llmDownloadTask?.cancel()
        llmDownloadTask = nil
        isDownloadingLLM = false
        llmDownloadStatus = "已取消下载"
    }

    func startASRDownload(
        endpoint: String,
        includeDiarizer: Bool,
        engine: FluidAudioEngine,
        onCompleted: @escaping @MainActor () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        guard !isDownloadingASR else { return }

        asrDownloadTask?.cancel()
        isDownloadingASR = true
        asrDownloadStatus = "准备通过 hfd (\(endpoint)) 高速下载语音模型..."

        asrDownloadTask = Task { @MainActor [weak self] in
            do {
                let status = try await engine.downloadModels(
                    registryBaseURL: endpoint,
                    includeDiarizer: includeDiarizer
                ) { [weak self] msg in
                    Task { @MainActor [weak self] in
                        guard let self, self.isDownloadingASR else { return }
                        self.asrDownloadStatus = msg
                    }
                }
                try Task.checkCancellation()
                guard let self else { return }
                self.isDownloadingASR = false
                self.fluidAudioStatus = status
                self.asrDownloadStatus = "语音转写模型已下载完成，现已支持 100% 离线转写"
                self.asrDownloadTask = nil
                onCompleted()
            } catch is CancellationError {
                guard let self else { return }
                self.isDownloadingASR = false
                self.asrDownloadStatus = "已取消下载"
                self.asrDownloadTask = nil
            } catch {
                guard let self else { return }
                if Task.isCancelled {
                    self.isDownloadingASR = false
                    self.asrDownloadStatus = "已取消下载"
                    self.asrDownloadTask = nil
                    return
                }
                self.isDownloadingASR = false
                self.asrDownloadStatus = "下载失败：\(error.localizedDescription)"
                self.asrDownloadTask = nil
                onError(error.localizedDescription)
            }
        }
    }

    func cancelASRDownload() {
        asrDownloadTask?.cancel()
        asrDownloadTask = nil
        isDownloadingASR = false
        asrDownloadStatus = "已取消下载"
    }
}
