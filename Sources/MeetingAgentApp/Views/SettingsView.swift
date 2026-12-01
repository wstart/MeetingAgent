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
            }

            Section("离线大模型 Agent 引擎") {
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
                        Picker("本机已缓存 MLX 模型", selection: $viewModel.settings.mlxModelIDOrPath) {
                            Text("手动指定...").tag("")
                            ForEach(viewModel.discoveredMLXModels) { candidate in
                                Text(candidate.displayName).tag(candidate.snapshotPath)
                            }
                        }
                        .onChange(of: viewModel.settings.mlxModelIDOrPath) { _, _ in
                            viewModel.saveSettings()
                        }
                    }

                    HStack {
                        TextField(
                            "本地权重目录路径 或 HF 模型 ID (如 mlx-community/Qwen3-8B-4bit)",
                            text: $viewModel.settings.mlxModelIDOrPath
                        )
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { viewModel.saveSettings() }

                        Button("选择目录...") {
                            viewModel.chooseLocalMLXModelDirectory()
                        }
                        Button("刷新扫描") {
                            viewModel.refreshLocalMLXModels()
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
