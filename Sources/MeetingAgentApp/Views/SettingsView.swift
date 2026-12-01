import MeetingAgentCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var viewModel: AppViewModel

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
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 12) {
                            Label(
                                viewModel.fluidAudioStatus.senseVoiceReady ? "SenseVoice 转写模型：已就绪" : "SenseVoice 转写模型：未下载",
                                systemImage: viewModel.fluidAudioStatus.senseVoiceReady ? "checkmark.circle.fill" : "exclamationmark.circle"
                            )
                            .foregroundStyle(viewModel.fluidAudioStatus.senseVoiceReady ? .green : .orange)
                            .font(.caption)

                            Label(
                                viewModel.fluidAudioStatus.diarizerReady ? "说话人分离：已就绪" : "说话人分离：未下载",
                                systemImage: viewModel.fluidAudioStatus.diarizerReady ? "checkmark.circle.fill" : "exclamationmark.circle"
                            )
                            .foregroundStyle(viewModel.fluidAudioStatus.diarizerReady ? .green : .secondary)
                            .font(.caption)
                        }

                        HStack(spacing: 8) {
                            Button {
                                viewModel.downloadFluidAudioModelsViaHFD()
                            } label: {
                                Label(
                                    viewModel.isDownloadingASRModel ? "hfd 高速下载中..." : "一键高速下载语音模型 (hfd)",
                                    systemImage: "arrow.down.circle.fill"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(viewModel.isDownloadingASRModel)

                            Button("指定本地目录...") {
                                viewModel.chooseCustomSenseVoiceDirectory()
                            }

                            Button("刷新状态") {
                                viewModel.refreshFluidAudioStatus()
                            }
                        }

                        if !viewModel.asrDownloadStatus.isEmpty {
                            Text(viewModel.asrDownloadStatus)
                                .font(.caption)
                                .foregroundStyle(viewModel.asrDownloadStatus.hasPrefix("下载失败") ? .red : .secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            Section("离线大模型 Agent（ModelScope 下载）") {
                Picker("LLM 后端", selection: $viewModel.settings.llmBackend) {
                    ForEach(LLMBackendKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .onChange(of: viewModel.settings.llmBackend) { _, _ in
                    viewModel.saveSettings()
                }

                if viewModel.settings.llmBackend == .mlxLocal {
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

                    HStack {
                        TextField("当前离线模型路径（本地文件夹）", text: $viewModel.settings.mlxModelIDOrPath)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { viewModel.saveSettings() }
                        Button("选择目录...") {
                            viewModel.chooseLocalMLXModelDirectory()
                        }
                        Button("刷新") {
                            viewModel.refreshLocalMLXModels()
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("从 ModelScope 下载新模型（下载后自动切换并离线可用）")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)

                        TextField(
                            "粘贴 ModelScope 链接，如 https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit",
                            text: $viewModel.modelScopeDownloadURL
                        )
                        .textFieldStyle(.roundedBorder)

                        HStack(spacing: 6) {
                            Text("一键填入推荐：")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(AppSettings.recommendedModelScopeURLs, id: \.url) { preset in
                                Button(preset.label.components(separatedBy: " ").first ?? preset.label) {
                                    viewModel.modelScopeDownloadURL = preset.url
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .help(preset.label)
                            }
                            Spacer()
                            Button {
                                viewModel.downloadCurrentModelFromModelScope()
                            } label: {
                                Label(
                                    viewModel.isDownloadingModel ? "下载中..." : "开始从 ModelScope 下载",
                                    systemImage: "arrow.down.circle.fill"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(viewModel.isDownloadingModel)
                        }

                        if viewModel.isDownloadingModel || !viewModel.modelDownloadStatus.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                if viewModel.isDownloadingModel {
                                    ProgressView(value: viewModel.modelDownloadProgress)
                                }
                                Text(viewModel.modelDownloadStatus)
                                    .font(.caption)
                                    .foregroundStyle(viewModel.modelDownloadStatus.hasPrefix("下载失败") ? .red : .secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                } else {
                    Text("使用 macOS 26 原生内置端侧模型，零额外下载；长会议自动采用 Map-Reduce 分块处理。")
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
