import MeetingAgentCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @EnvironmentObject private var downloads: ModelDownloadStore
    @State private var showAPIKeyPlaintext: Bool = false

    var body: some View {
        Form {
            Section("语音转写引擎（纯离线）") {
                Picker("转写引擎", selection: $viewModel.settings.transcriptionBackend) {
                    ForEach(TranscriptionBackendKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .onChange(of: viewModel.settings.transcriptionBackend) { _, _ in
                    viewModel.saveSettings()
                }

                Toggle("对系统音频开启多人说话人分离 (Pyannote ANE)", isOn: $viewModel.settings.enableDiarization)
                    .onChange(of: viewModel.settings.enableDiarization) { _, _ in
                        viewModel.saveSettings()
                    }

                Picker("识别语言区域", selection: $viewModel.settings.speechLocaleIdentifier) {
                    Text("简体中文 (zh-CN)").tag("zh-CN")
                    Text("繁体中文 (zh-TW)").tag("zh-TW")
                    Text("粤语 (zh-HK)").tag("zh-HK")
                    Text("英文 (en-US)").tag("en-US")
                }
                .onChange(of: viewModel.settings.speechLocaleIdentifier) { _, _ in
                    viewModel.saveSettings()
                }

                TextField("语音模型镜像源 URL (hfd / hf-mirror)", text: $viewModel.settings.fluidAudioRegistryURL)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { viewModel.saveSettings() }

                if viewModel.settings.transcriptionBackend == .fluidAudio {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            Label(
                                downloads.fluidAudioStatus.senseVoiceReady ? "SenseVoice 转写模型：已就绪" : "SenseVoice 转写模型：未下载",
                                systemImage: downloads.fluidAudioStatus.senseVoiceReady ? "checkmark.circle.fill" : "exclamationmark.circle"
                            )
                            .foregroundStyle(downloads.fluidAudioStatus.senseVoiceReady ? .green : .orange)
                            .font(.caption)

                            Label(
                                downloads.fluidAudioStatus.diarizerReady ? "说话人分离：已就绪" : "说话人分离：未下载",
                                systemImage: downloads.fluidAudioStatus.diarizerReady ? "checkmark.circle.fill" : "exclamationmark.circle"
                            )
                            .foregroundStyle(downloads.fluidAudioStatus.diarizerReady ? .green : .secondary)
                            .font(.caption)
                        }

                        HStack(spacing: 8) {
                            Button {
                                viewModel.downloadFluidAudioModelsViaHFD()
                            } label: {
                                Label(
                                    downloads.isDownloadingASR ? "hfd 高速下载中..." : "一键高速下载语音模型 (hfd)",
                                    systemImage: "arrow.down.circle.fill"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(downloads.isDownloadingASR)

                            if downloads.isDownloadingASR {
                                Button("取消下载") {
                                    downloads.cancelASRDownload()
                                }
                                .buttonStyle(.bordered)
                            }

                            Button("指定本地目录...") {
                                viewModel.chooseCustomSenseVoiceDirectory()
                            }

                            Button("刷新状态") {
                                viewModel.refreshFluidAudioStatus()
                            }
                        }

                        if !downloads.asrDownloadStatus.isEmpty {
                            Text(downloads.asrDownloadStatus)
                                .font(.caption)
                                .foregroundStyle(downloads.asrDownloadStatus.hasPrefix("下载失败") ? .red : .secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            Section("大模型总结与问答引擎（支持本地/云端 API 与 MLX）") {
                Picker("LLM 后端", selection: $viewModel.settings.llmBackend) {
                    ForEach(LLMBackendKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .onChange(of: viewModel.settings.llmBackend) { _, _ in
                    viewModel.saveSettings()
                }

                if viewModel.settings.llmBackend.isAPIBased {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Text("快捷预设：")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Button("本地 Claude Code (1234)") {
                                viewModel.settings.llmBackend = .anthropicCompatible
                                viewModel.settings.apiBaseURL = "http://127.0.0.1:1234"
                                viewModel.settings.apiKey = "dummy"
                                viewModel.settings.apiModelName = "axis_model"
                                viewModel.saveSettings()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("本地 OpenAI (1234/v1)") {
                                viewModel.settings.llmBackend = .openAICompatible
                                viewModel.settings.apiBaseURL = "http://127.0.0.1:1234/v1"
                                viewModel.settings.apiKey = "dummy"
                                viewModel.settings.apiModelName = "axis_model"
                                viewModel.saveSettings()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("Claude 兼容网关") {
                                viewModel.settings.llmBackend = .anthropicCompatible
                                if viewModel.settings.apiBaseURL.contains("127.0.0.1") {
                                    viewModel.settings.apiBaseURL = "https://api.anthropic.com"
                                }
                                if viewModel.settings.apiModelName == "axis_model" {
                                    viewModel.settings.apiModelName = "claude-sonnet-4-6"
                                }
                                viewModel.saveSettings()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("OpenAI 兼容云端") {
                                viewModel.settings.llmBackend = .openAICompatible
                                if viewModel.settings.apiBaseURL.contains("127.0.0.1") {
                                    viewModel.settings.apiBaseURL = "https://api.openai.com/v1"
                                }
                                if viewModel.settings.apiModelName == "axis_model" {
                                    viewModel.settings.apiModelName = "gpt-4.1"
                                }
                                viewModel.saveSettings()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            TextField(
                                viewModel.settings.llmBackend == .anthropicCompatible
                                    ? "Base URL（如 http://127.0.0.1:1234 或 ANTHROPIC_BASE_URL）"
                                    : "Base URL（如 http://127.0.0.1:1234/v1 或 https://api.deepseek.com）",
                                text: $viewModel.settings.apiBaseURL
                            )
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: viewModel.settings.apiBaseURL) { _, _ in
                                SettingsStorage.save(viewModel.settings)
                            }

                            let style: APIProtocolStyle = viewModel.settings.llmBackend == .anthropicCompatible
                                ? .anthropicCompatible
                                : .openAICompatible
                            if let resolved = try? CompatibleAPILLMEngine.resolveEndpointURL(
                                baseURL: viewModel.settings.apiBaseURL,
                                style: style
                            ) {
                                Text("实际请求端点：\(resolved.absoluteString)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }

                        HStack(spacing: 8) {
                            if showAPIKeyPlaintext {
                                TextField("API Key / Auth Token（本地随便填，如 dummy）", text: $viewModel.settings.apiKey)
                                    .textFieldStyle(.roundedBorder)
                            } else {
                                SecureField("API Key / Auth Token（本地随便填，如 dummy）", text: $viewModel.settings.apiKey)
                                    .textFieldStyle(.roundedBorder)
                            }
                            Button {
                                showAPIKeyPlaintext.toggle()
                            } label: {
                                Image(systemName: showAPIKeyPlaintext ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.bordered)
                            .help(showAPIKeyPlaintext ? "隐藏密钥" : "显示明文密钥")
                        }
                        .onChange(of: viewModel.settings.apiKey) { _, _ in
                            SettingsStorage.save(viewModel.settings)
                        }

                        HStack(spacing: 8) {
                            TextField("模型名称（如 axis_model）", text: $viewModel.settings.apiModelName)
                                .textFieldStyle(.roundedBorder)
                                .onChange(of: viewModel.settings.apiModelName) { _, _ in
                                    SettingsStorage.save(viewModel.settings)
                                }

                            if !viewModel.discoveredAPIModels.isEmpty {
                                Menu("选择已发现模型") {
                                    ForEach(viewModel.discoveredAPIModels, id: \.self) { modelID in
                                        Button(modelID) {
                                            viewModel.settings.apiModelName = modelID
                                            viewModel.saveSettings()
                                        }
                                    }
                                }
                                .fixedSize()
                            }

                            Button("拉取模型列表") {
                                viewModel.fetchAPIModels()
                            }
                            .buttonStyle(.bordered)

                            Button {
                                viewModel.testAPIConnection()
                            } label: {
                                Label(
                                    viewModel.isTestingAPIConnection ? "测试中..." : "测试 API 连接",
                                    systemImage: "network"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(viewModel.isTestingAPIConnection)
                        }

                        if !viewModel.apiConnectionStatus.isEmpty {
                            Text(viewModel.apiConnectionStatus)
                                .font(.caption)
                                .foregroundStyle(
                                    viewModel.apiConnectionStatus.contains("失败")
                                        ? .red
                                        : (viewModel.apiConnectionStatus.contains("成功") ? .green : .secondary)
                                )
                                .textSelection(.enabled)
                        }
                    }
                } else if viewModel.settings.llmBackend == .mlxLocal {
                    if !viewModel.discoveredMLXModels.isEmpty {
                        Picker("当前使用的本机离线模型", selection: $viewModel.settings.mlxModelIDOrPath) {
                            Text("手动指定本地目录...").tag("")
                            ForEach(viewModel.discoveredMLXModels) { candidate in
                                Text(candidate.displayName).tag(candidate.snapshotPath)
                            }
                        }
                        .onChange(of: viewModel.settings.mlxModelIDOrPath) { _, _ in
                            viewModel.saveSettings()
                        }
                    }

                    HStack(spacing: 8) {
                        TextField("当前离线模型路径（本地文件夹）", text: $viewModel.settings.mlxModelIDOrPath)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { viewModel.saveSettings() }
                        Button("选择目录...") {
                            viewModel.chooseLocalMLXModelDirectory()
                        }
                        Button("刷新") {
                            viewModel.refreshLocalMLXModels()
                        }
                        Button {
                            viewModel.unloadMLXModelMemory()
                        } label: {
                            Label("释放本地大模型显存/内存", systemImage: "memorychip")
                        }
                        .help("立即卸载常驻内存中的 MLX 大模型权重，释放统一内存")
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("从 ModelScope 下载新模型（下载后自动切换并离线可用）")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)

                        TextField(
                            "粘贴 ModelScope 链接，如 https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit",
                            text: $downloads.modelScopeDownloadURL
                        )
                        .textFieldStyle(.roundedBorder)

                        HStack(spacing: 6) {
                            Text("一键填入推荐：")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(AppSettings.recommendedModelScopeURLs, id: \.url) { preset in
                                Button(preset.label.components(separatedBy: " ").first ?? preset.label) {
                                    downloads.modelScopeDownloadURL = preset.url
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help(preset.label)
                            }
                            Spacer()
                            if downloads.isDownloadingLLM {
                                Button("取消下载") {
                                    downloads.cancelModelScopeDownload()
                                }
                                .buttonStyle(.bordered)
                            }
                            Button {
                                viewModel.downloadCurrentModelFromModelScope()
                            } label: {
                                Label(
                                    downloads.isDownloadingLLM ? "下载中..." : "开始从 ModelScope 下载",
                                    systemImage: "arrow.down.circle.fill"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(downloads.isDownloadingLLM)
                        }

                        if downloads.isDownloadingLLM || !downloads.llmDownloadStatus.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                if downloads.isDownloadingLLM {
                                    ProgressView(value: downloads.llmDownloadProgress)
                                }
                                Text(downloads.llmDownloadStatus)
                                    .font(.caption)
                                    .foregroundStyle(downloads.llmDownloadStatus.hasPrefix("下载失败") ? .red : .secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                } else {
                    Text("使用 macOS 原生内置端侧模型，零额外下载；长会议自动采用 Map-Reduce 分块处理。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Markdown（.md）导出设置") {
                HStack {
                    TextField("默认归档目录", text: $viewModel.settings.defaultExportDirectory)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { viewModel.saveSettings() }

                    Button("选择目录...") {
                        viewModel.chooseDefaultExportDirectory()
                    }
                }

                Picker("默认 Markdown 模板", selection: $viewModel.settings.markdownTemplate) {
                    ForEach(MarkdownTemplateStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .onChange(of: viewModel.settings.markdownTemplate) { _, _ in
                    viewModel.saveSettings()
                }

                Toggle("在 MD 末尾包含折叠式原始逐字稿 (Obsidian Callout)", isOn: $viewModel.settings.includeCollapsedTranscriptInMarkdown)
                    .onChange(of: viewModel.settings.includeCollapsedTranscriptInMarkdown) { _, _ in
                        viewModel.saveSettings()
                    }

                Toggle("附带相关历史会议 [[双向链接]]", isOn: $viewModel.settings.includeObsidianWikiLinks)
                    .onChange(of: viewModel.settings.includeObsidianWikiLinks) { _, _ in
                        viewModel.saveSettings()
                    }

                Toggle("生成纪要后自动导出 .md 到默认目录", isOn: $viewModel.settings.autoExportMarkdownAfterMinutes)
                    .onChange(of: viewModel.settings.autoExportMarkdownAfterMinutes) { _, _ in
                        viewModel.saveSettings()
                    }

                Toggle("导出 .md 时同步拷贝音频文件至 attachments/ 目录", isOn: $viewModel.settings.copyAudioAlongsideMarkdown)
                    .onChange(of: viewModel.settings.copyAudioAlongsideMarkdown) { _, _ in
                        viewModel.saveSettings()
                    }
            }
        }
        .formStyle(.grouped)
        .padding(8)
    }
}
