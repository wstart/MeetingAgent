import AppKit
import MeetingAgentCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @EnvironmentObject private var downloads: ModelDownloadStore

    var onClose: (() -> Void)? = nil

    enum SettingsTab: String, CaseIterable, Identifiable {
        case llm = "大模型与 API"
        case transcription = "语音与转写"
        case markdown = "Markdown 导出"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .llm: return "sparkles.rectangle.stack"
            case .transcription: return "waveform.badge.mic"
            case .markdown: return "doc.richtext"
            }
        }
    }

    private struct APIPreset: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let backend: LLMBackendKind
        let baseURL: String
        let defaultModel: String
        let defaultKey: String?
    }

    private let apiPresets: [APIPreset] = [
        APIPreset(
            id: "local_claude",
            title: "本地 Claude Code",
            subtitle: "127.0.0.1:1234 · axis_model",
            backend: .anthropicCompatible,
            baseURL: "http://127.0.0.1:1234",
            defaultModel: "axis_model",
            defaultKey: "dummy"
        ),
        APIPreset(
            id: "local_openai",
            title: "本地 OpenAI 兼容",
            subtitle: "127.0.0.1:1234/v1 · axis_model",
            backend: .openAICompatible,
            baseURL: "http://127.0.0.1:1234/v1",
            defaultModel: "axis_model",
            defaultKey: "dummy"
        ),
        APIPreset(
            id: "anthropic_cloud",
            title: "Anthropic / Claude 网关",
            subtitle: "api.anthropic.com · /v1/messages",
            backend: .anthropicCompatible,
            baseURL: "https://api.anthropic.com",
            defaultModel: "claude-sonnet-4-6",
            defaultKey: nil
        ),
        APIPreset(
            id: "openai_cloud",
            title: "OpenAI 官方兼容",
            subtitle: "api.openai.com/v1",
            backend: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-4.1",
            defaultKey: nil
        ),
        APIPreset(
            id: "deepseek_cloud",
            title: "DeepSeek 官方",
            subtitle: "api.deepseek.com",
            backend: .openAICompatible,
            baseURL: "https://api.deepseek.com",
            defaultModel: "deepseek-chat",
            defaultKey: nil
        )
    ]

    @State private var selectedTab: SettingsTab = .llm
    @State private var showAPIKeyPlaintext: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch selectedTab {
                    case .llm:
                        llmSettingsContent
                    case .transcription:
                        transcriptionSettingsContent
                    case .markdown:
                        markdownSettingsContent
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .contentMargins(.top, 0, for: .scrollContent)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()
            footerBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Top Header & Tab Switcher

    private var headerBar: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                        .frame(width: 38, height: 38)
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("系统与模型设置")
                        .font(.headline)
                    Text("所有更改实时自动保存 · 支持本地 127.0.0.1:1234 / 云端 API / 离线 MLX 随时切换")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                statusSummaryPill
            }

            HStack(spacing: 8) {
                ForEach(SettingsTab.allCases) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            selectedTab = tab
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 12, weight: .semibold))
                            Text(tab.rawValue)
                                .font(.callout.weight(isSelected ? .semibold : .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .padding(.horizontal, 12)
                        .background(
                            isSelected
                                ? Color.accentColor.opacity(0.16)
                                : Color(nsColor: .controlBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.16),
                                    lineWidth: 1
                                )
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : .primary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private var statusSummaryPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(
                    viewModel.settings.llmBackend.isAPIBased
                        ? Color.green
                        : (downloads.fluidAudioStatus.senseVoiceReady ? Color.blue : Color.orange)
                )
                .frame(width: 7, height: 7)
            Text(activeLLMShortSummary)
                .font(.caption.monospaced())
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1))
    }

    private var activeLLMShortSummary: String {
        let thinkBadge = viewModel.settings.apiEnableThinking ? "Think开" : "Think关"
        switch viewModel.settings.llmBackend {
        case .anthropicCompatible:
            let model = viewModel.settings.apiModelName.isEmpty ? "未设模型" : viewModel.settings.apiModelName
            return "ClaudeAPI · \(model) · \(thinkBadge)"
        case .openAICompatible:
            let model = viewModel.settings.apiModelName.isEmpty ? "未设模型" : viewModel.settings.apiModelName
            return "OpenAI · \(model) · \(thinkBadge)"
        case .mlxLocal:
            return "MLX 本地权重"
        case .appleFoundation:
            return "Apple 端侧 3B"
        }
    }

    // MARK: - Tab 1: LLM & API Settings

    private var llmSettingsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsCard(
                title: "选择总结与问答引擎架构",
                subtitle: "点击卡片切换纪要提炼与 Agent 问答所使用的推理后端",
                icon: "cpu"
            ) {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 10),
                        GridItem(.flexible(), spacing: 10)
                    ],
                    spacing: 10
                ) {
                    backendModeCard(
                        kind: .anthropicCompatible,
                        title: "Claude Code / Anthropic 兼容",
                        subtitle: "支持本地 127.0.0.1:1234 (/v1/messages) 及 Claude 官方或代理网关",
                        icon: "terminal.fill",
                        badge: "推荐"
                    )
                    backendModeCard(
                        kind: .openAICompatible,
                        title: "OpenAI 通用兼容 API",
                        subtitle: "支持 127.0.0.1:1234/v1、LM Studio、vLLM、OpenAI、DeepSeek、智谱等",
                        icon: "network",
                        badge: "通用"
                    )
                    backendModeCard(
                        kind: .mlxLocal,
                        title: "内置 MLX 本地权重",
                        subtitle: "Apple Silicon 统一内存直接加载 safetensors 模型，100% 断网可用",
                        icon: "memorychip.fill",
                        badge: "纯离线"
                    )
                    backendModeCard(
                        kind: .appleFoundation,
                        title: "Apple 系统内置模型",
                        subtitle: "macOS 26 FoundationModels 3B 端侧模型，零配置即开即用",
                        icon: "apple.logo",
                        badge: "轻量"
                    )
                }
            }

            if viewModel.settings.llmBackend.isAPIBased {
                apiConfigurationCard
            } else if viewModel.settings.llmBackend == .mlxLocal {
                mlxConfigurationCard
            } else {
                settingsCard(
                    title: "Apple FoundationModels 端侧模式",
                    subtitle: "系统原生内置推理说明",
                    icon: "apple.logo"
                ) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.blue)
                            .padding(.top, 2)
                        Text("当前使用 macOS 原生系统内置 3B 模型，无需配置 API Key 或下载模型权重。对于超过 4K 上下文的长会议，编排器会自动执行 Map-Reduce 分段摘要与汇总。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func backendModeCard(
        kind: LLMBackendKind,
        title: String,
        subtitle: String,
        icon: String,
        badge: String
    ) -> some View {
        let isSelected = viewModel.settings.llmBackend == kind
        return Button {
            guard viewModel.settings.llmBackend != kind else { return }
            viewModel.settings.llmBackend = kind
            viewModel.saveSettings()
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.12),
                            in: Capsule()
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                }

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
            .background(
                isSelected
                    ? Color.accentColor.opacity(0.09)
                    : Color(nsColor: .textBackgroundColor).opacity(0.65),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? Color.accentColor : Color.secondary.opacity(0.18),
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var apiConfigurationCard: some View {
        settingsCard(
            title: viewModel.settings.llmBackend == .anthropicCompatible
                ? "Claude Code / Anthropic 兼容接口配置"
                : "OpenAI 兼容接口配置",
            subtitle: "支持一键套用常用预设，也可随时修改为任意自定义网关地址与模型",
            icon: "link.badge.plus"
        ) {
            VStack(alignment: .leading, spacing: 14) {
                // 1. 快捷预设按钮区
                VStack(alignment: .leading, spacing: 6) {
                    Text("一键填入预设")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(apiPresets) { preset in
                                let active = isPresetMatched(preset)
                                Button {
                                    applyPreset(preset)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 4) {
                                            if active {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(Color.accentColor)
                                            }
                                            Text(preset.title)
                                                .font(.caption.weight(.semibold))
                                        }
                                        Text(preset.subtitle)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        active
                                            ? Color.accentColor.opacity(0.15)
                                            : Color(nsColor: .textBackgroundColor),
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(
                                                active ? Color.accentColor : Color.secondary.opacity(0.2),
                                                lineWidth: 1
                                            )
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                // 2. 对齐表单项（Base URL / API Key / Model）
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 12) {
                    GridRow {
                        fieldLabel("Base URL", hint: "接口根地址")
                        VStack(alignment: .leading, spacing: 5) {
                            TextField(
                                viewModel.settings.llmBackend == .anthropicCompatible
                                    ? "例如 http://127.0.0.1:1234 或 https://api.anthropic.com"
                                    : "例如 http://127.0.0.1:1234/v1 或 https://api.openai.com/v1",
                                text: $viewModel.settings.apiBaseURL
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                            .onChange(of: viewModel.settings.apiBaseURL) { _, _ in
                                SettingsStorage.save(viewModel.settings)
                            }

                            resolvedEndpointBadge
                        }
                    }

                    GridRow {
                        fieldLabel("API Key", hint: "本地可填 dummy")
                        HStack(spacing: 8) {
                            Group {
                                if showAPIKeyPlaintext {
                                    TextField("输入 API Key 或 Auth Token（本地服务随便填）", text: $viewModel.settings.apiKey)
                                } else {
                                    SecureField("输入 API Key 或 Auth Token（本地服务随便填）", text: $viewModel.settings.apiKey)
                                }
                            }
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                            .onChange(of: viewModel.settings.apiKey) { _, _ in
                                SettingsStorage.save(viewModel.settings)
                            }

                            Button {
                                showAPIKeyPlaintext.toggle()
                            } label: {
                                Image(systemName: showAPIKeyPlaintext ? "eye.slash" : "eye")
                                    .frame(width: 18)
                            }
                            .buttonStyle(.bordered)
                            .help(showAPIKeyPlaintext ? "隐藏明文" : "显示明文 Token")
                        }
                    }

                    GridRow {
                        fieldLabel("模型名称", hint: "Model ID")
                        HStack(spacing: 8) {
                            TextField("例如 axis_model / claude-sonnet-4-6 / gpt-4.1", text: $viewModel.settings.apiModelName)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .onChange(of: viewModel.settings.apiModelName) { _, _ in
                                    SettingsStorage.save(viewModel.settings)
                                }

                            if !viewModel.discoveredAPIModels.isEmpty {
                                Menu {
                                    Section("服务端可用模型 (\(viewModel.discoveredAPIModels.count))") {
                                        ForEach(viewModel.discoveredAPIModels, id: \.self) { modelID in
                                            Button {
                                                viewModel.settings.apiModelName = modelID
                                                viewModel.saveSettings()
                                            } label: {
                                                HStack {
                                                    Text(modelID)
                                                    if modelID == viewModel.settings.apiModelName {
                                                        Image(systemName: "checkmark")
                                                    }
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    Label("选择模型", systemImage: "chevron.up.chevron.down")
                                }
                                .fixedSize()
                            }

                            Button {
                                viewModel.fetchAPIModels()
                            } label: {
                                Label("拉取列表", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .buttonStyle(.bordered)
                            .help("请求 /v1/models 自动获取当前服务支持的模型 ID")
                        }
                    }

                    GridRow {
                        fieldLabel("深度思考", hint: "Think 推理链")
                        HStack(spacing: 10) {
                            Toggle(isOn: $viewModel.settings.apiEnableThinking) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text("开启模型深度思考（Think / Reasoning）")
                                            .font(.callout.weight(.medium))
                                        Text(viewModel.settings.apiEnableThinking ? "已开启" : "已关闭（极速直出）")
                                            .font(.system(size: 10, weight: .semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(
                                                (viewModel.settings.apiEnableThinking ? Color.purple : Color.secondary).opacity(0.14),
                                                in: Capsule()
                                            )
                                            .foregroundStyle(viewModel.settings.apiEnableThinking ? .purple : .secondary)
                                    }
                                    Text(
                                        viewModel.settings.apiEnableThinking
                                            ? "自动下发 thinking: enabled / enable_thinking: true，适合复杂议题推演；最终纪要自动剥离思考过程。"
                                            : "自动下发 thinking: disabled / enable_thinking: false，跳过思考链直接输出总结，响应速度显著更快。"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .toggleStyle(.switch)
                            .onChange(of: viewModel.settings.apiEnableThinking) { _, _ in
                                viewModel.apiConnectionStatus = ""
                                viewModel.saveSettings()
                            }
                        }
                    }
                }

                Divider()

                // 3. 连通性测试与状态反馈横幅
                HStack(spacing: 12) {
                    apiStatusBanner

                    Spacer(minLength: 8)

                    Button {
                        viewModel.testAPIConnection()
                    } label: {
                        HStack(spacing: 6) {
                            if viewModel.isTestingAPIConnection {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "bolt.horizontal.circle.fill")
                            }
                            Text(viewModel.isTestingAPIConnection ? "正在请求..." : "测试 API 连接")
                        }
                        .padding(.horizontal, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isTestingAPIConnection)
                }
            }
        }
    }

    @ViewBuilder
    private var resolvedEndpointBadge: some View {
        let style: APIProtocolStyle = viewModel.settings.llmBackend == .anthropicCompatible
            ? .anthropicCompatible
            : .openAICompatible
        if let resolved = try? CompatibleAPILLMEngine.resolveEndpointURL(
            baseURL: viewModel.settings.apiBaseURL,
            style: style
        ) {
            HStack(spacing: 6) {
                Text("POST")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(Color.accentColor)
                Text(resolved.absoluteString)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        } else {
            Label("请输入以 http:// 或 https:// 开头的有效地址", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var apiStatusBanner: some View {
        if viewModel.apiConnectionStatus.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield")
                    .foregroundStyle(.secondary)
                Text("配置修改后自动生效，可点击右侧按钮实测接口延迟")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            let isError = viewModel.apiConnectionStatus.contains("失败")
            let isSuccess = viewModel.apiConnectionStatus.contains("成功") || viewModel.apiConnectionStatus.contains("已发现")
            HStack(spacing: 6) {
                Image(
                    systemName: isError
                        ? "xmark.octagon.fill"
                        : (isSuccess ? "checkmark.circle.fill" : "ellipsis.circle")
                )
                .foregroundStyle(isError ? .red : (isSuccess ? .green : .secondary))

                Text(viewModel.apiConnectionStatus)
                    .font(.caption)
                    .foregroundStyle(isError ? .red : (isSuccess ? .primary : .secondary))
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                (isError ? Color.red : (isSuccess ? Color.green : Color.secondary)).opacity(0.1),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
        }
    }

    private var mlxConfigurationCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsCard(
                title: "本机 MLX 离线权重目录",
                subtitle: "直接加载本机已缓存的 Qwen / Llama 等 MLX 4bit/bf16 模型文件夹",
                icon: "externaldrive.fill.badge.checkmark"
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    if !viewModel.discoveredMLXModels.isEmpty {
                        HStack(spacing: 12) {
                            fieldLabel("已发现本地模型", hint: "自动扫描缓存")
                            Picker("", selection: $viewModel.settings.mlxModelIDOrPath) {
                                Text("手动指定目录...").tag("")
                                ForEach(viewModel.discoveredMLXModels) { candidate in
                                    Text(candidate.displayName).tag(candidate.snapshotPath)
                                }
                            }
                            .labelsHidden()
                            .onChange(of: viewModel.settings.mlxModelIDOrPath) { _, _ in
                                viewModel.saveSettings()
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        fieldLabel("模型文件夹", hint: "含 config.json")
                        TextField("本地 MLX 模型目录路径", text: $viewModel.settings.mlxModelIDOrPath)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                            .onSubmit { viewModel.saveSettings() }

                        Button("选择目录...") {
                            viewModel.chooseLocalMLXModelDirectory()
                        }

                        Button("刷新") {
                            viewModel.refreshLocalMLXModels()
                        }
                    }

                    HStack {
                        Text("推理完成后若需回收统一内存，可随时卸载已驻留的权重缓存。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            viewModel.unloadMLXModelMemory()
                        } label: {
                            Label("释放本地大模型内存", systemImage: "memorychip")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            settingsCard(
                title: "从 ModelScope 高速拉取新模型",
                subtitle: "使用原生零拷贝下载器拉取权重，下载完成后自动切换为当前离线模型",
                icon: "arrow.down.doc.fill"
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    TextField(
                        "粘贴 ModelScope 模型链接，例如 https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit",
                        text: $downloads.modelScopeDownloadURL
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))

                    HStack(spacing: 6) {
                        Text("推荐模型：")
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
                                downloads.isDownloadingLLM ? "下载中..." : "开始下载",
                                systemImage: "arrow.down.circle.fill"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(downloads.isDownloadingLLM)
                    }

                    if downloads.isDownloadingLLM || !downloads.llmDownloadStatus.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            if downloads.isDownloadingLLM {
                                ProgressView(value: downloads.llmDownloadProgress)
                            }
                            Text(downloads.llmDownloadStatus)
                                .font(.caption)
                                .foregroundStyle(downloads.llmDownloadStatus.hasPrefix("下载失败") ? .red : .secondary)
                                .textSelection(.enabled)
                        }
                        .padding(.top, 2)
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: Speech & Transcription Settings

    private var transcriptionSettingsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsCard(
                title: "离线语音识别与说话人分离",
                subtitle: "录音与导入音频全程在 Mac 本机离线完成，音频绝不上传外网",
                icon: "waveform"
            ) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 14) {
                    GridRow {
                        fieldLabel("语音转写引擎", hint: "ASR 后端")
                        Picker("", selection: $viewModel.settings.transcriptionBackend) {
                            ForEach(TranscriptionBackendKind.allCases) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 380, alignment: .leading)
                        .onChange(of: viewModel.settings.transcriptionBackend) { _, _ in
                            viewModel.saveSettings()
                        }
                    }

                    GridRow {
                        fieldLabel("主要识别语言", hint: "中英混杂自适应")
                        Picker("", selection: $viewModel.settings.speechLocaleIdentifier) {
                            Text("简体中文 + 英文混排 (zh-CN)").tag("zh-CN")
                            Text("繁体中文 (zh-TW)").tag("zh-TW")
                            Text("粤语 (zh-HK)").tag("zh-HK")
                            Text("纯英文会议 (en-US)").tag("en-US")
                        }
                        .labelsHidden()
                        .frame(maxWidth: 260, alignment: .leading)
                        .onChange(of: viewModel.settings.speechLocaleIdentifier) { _, _ in
                            viewModel.saveSettings()
                        }
                    }

                    GridRow {
                        fieldLabel("多人说话人分离", hint: "Pyannote ANE")
                        Toggle(
                            "对系统音轨自动区分多位远端参会人（Speaker 1 / Speaker 2 ...）",
                            isOn: $viewModel.settings.enableDiarization
                        )
                        .onChange(of: viewModel.settings.enableDiarization) { _, _ in
                            viewModel.saveSettings()
                        }
                    }
                }
            }

            if viewModel.settings.transcriptionBackend == .fluidAudio {
                settingsCard(
                    title: "CoreML ANE 语音模型状态与高速镜像",
                    subtitle: "SenseVoiceSmall (FP16) 跑在 Apple Neural Engine 上，7 秒音频转写仅需约 0.26 秒",
                    icon: "bolt.badge.checkmark"
                ) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 12) {
                            modelStatusBadge(
                                title: "SenseVoice 语音模型",
                                ready: downloads.fluidAudioStatus.senseVoiceReady,
                                required: true
                            )
                            modelStatusBadge(
                                title: "Pyannote 说话人分离",
                                ready: downloads.fluidAudioStatus.diarizerReady,
                                required: viewModel.settings.enableDiarization
                            )
                            Spacer()
                        }

                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 10) {
                            GridRow {
                                fieldLabel("HF 镜像源", hint: "hfd 下载加速")
                                TextField("https://hf-mirror.com", text: $viewModel.settings.fluidAudioRegistryURL)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.callout, design: .monospaced))
                                    .onChange(of: viewModel.settings.fluidAudioRegistryURL) { _, _ in
                                        SettingsStorage.save(viewModel.settings)
                                    }
                            }

                            if !viewModel.settings.customSenseVoiceDirectory.isEmpty {
                                GridRow {
                                    fieldLabel("自定义目录", hint: "优先读取")
                                    HStack(spacing: 8) {
                                        Text(viewModel.settings.customSenseVoiceDirectory)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        Button("清除自定义路径") {
                                            viewModel.settings.customSenseVoiceDirectory = ""
                                            viewModel.saveSettings()
                                        }
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }

                        Divider()

                        HStack(spacing: 8) {
                            Button {
                                viewModel.downloadFluidAudioModelsViaHFD()
                            } label: {
                                Label(
                                    downloads.isDownloadingASR ? "hfd 多线程下载中..." : "一键高速下载语音模型 (hfd)",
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

                            Spacer()

                            Button("指定本地目录...") {
                                viewModel.chooseCustomSenseVoiceDirectory()
                            }
                            .buttonStyle(.bordered)

                            Button {
                                viewModel.refreshFluidAudioStatus()
                            } label: {
                                Label("刷新状态", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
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
        }
    }

    private func modelStatusBadge(title: String, ready: Bool, required: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ready ? "checkmark.circle.fill" : (required ? "exclamationmark.triangle.fill" : "minus.circle"))
                .foregroundStyle(ready ? .green : (required ? .orange : .secondary))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(ready ? "已就绪（本机离线可用）" : (required ? "尚未下载" : "可选未下载"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            (ready ? Color.green : (required ? Color.orange : Color.secondary)).opacity(0.1),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    // MARK: - Tab 3: Markdown Export Settings

    private var markdownSettingsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsCard(
                title: "默认归档目录与 Obsidian 联动",
                subtitle: "一键导出（⌘E）与批量导出（⌘⇧E）会将标准 .md 文件写入该目录，可直接指向 Obsidian Vault 子文件夹",
                icon: "folder.fill.badge.gearshape"
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        TextField("默认归档目录路径", text: $viewModel.settings.defaultExportDirectory)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.callout, design: .monospaced))
                            .onChange(of: viewModel.settings.defaultExportDirectory) { _, _ in
                                SettingsStorage.save(viewModel.settings)
                            }

                        Button("选择目录...") {
                            viewModel.chooseDefaultExportDirectory()
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            let url = URL(fileURLWithPath: viewModel.settings.defaultExportDirectory, isDirectory: true)
                            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(url)
                        } label: {
                            Label("打开目录", systemImage: "arrow.up.forward.folder")
                        }
                        .buttonStyle(.bordered)
                    }

                    HStack(spacing: 14) {
                        fieldLabel("默认排版模板", hint: "也可在预览栏随时切换")
                        Picker("", selection: $viewModel.settings.markdownTemplate) {
                            ForEach(MarkdownTemplateStyle.allCases) { style in
                                Text(style.displayName).tag(style)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 260, alignment: .leading)
                        .onChange(of: viewModel.settings.markdownTemplate) { _, _ in
                            viewModel.saveSettings()
                        }
                    }
                }
            }

            settingsCard(
                title: "文档结构与自动化选项",
                subtitle: "自定义导出的 YAML Frontmatter、双向链接与附件归档行为",
                icon: "doc.badge.gearshape"
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    settingToggleRow(
                        title: "在文档末尾附带折叠式原始逐字稿",
                        subtitle: "使用 Obsidian `> [!abstract]-` 折叠语法写入带时间戳与说话人姓名的完整对话",
                        isOn: $viewModel.settings.includeCollapsedTranscriptInMarkdown
                    )
                    Divider()
                    settingToggleRow(
                        title: "自动注入相关历史会议 `[[双向链接]]`",
                        subtitle: "检索本地知识库中议题相近的历史会议，在文档中生成 Obsidian 双链引用",
                        isOn: $viewModel.settings.includeObsidianWikiLinks
                    )
                    Divider()
                    settingToggleRow(
                        title: "纪要生成完成后自动导出 `.md` 文件",
                        subtitle: "每次生成或重新生成纪要后，无需手动按 ⌘E 即自动覆盖归档至默认目录",
                        isOn: $viewModel.settings.autoExportMarkdownAfterMinutes
                    )
                    Divider()
                    settingToggleRow(
                        title: "导出时同步拷贝录音至 `attachments/` 子目录",
                        subtitle: "便于将整个笔记库连同原始会议音频一起备份或跨设备同步",
                        isOn: $viewModel.settings.copyAudioAlongsideMarkdown
                    )
                }
            }
        }
    }

    // MARK: - Footer Bar

    private var footerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
            Text("配置已自动持久化至本机偏好设置")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            if let onClose {
                Button("完成") {
                    viewModel.saveSettings()
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    // MARK: - Reusable Layout Building Blocks

    private func settingsCard<Content: View>(
        title: String,
        subtitle: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.14), lineWidth: 1)
        )
    }

    private func fieldLabel(_ title: String, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.callout.weight(.medium))
            Text(hint)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(width: 112, alignment: .leading)
    }

    private func settingToggleRow(
        title: String,
        subtitle: String,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.medium))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.switch)
        .onChange(of: isOn.wrappedValue) { _, _ in
            viewModel.saveSettings()
        }
    }

    private func isPresetMatched(_ preset: APIPreset) -> Bool {
        let currentURL = viewModel.settings.apiBaseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let presetURL = preset.baseURL
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return viewModel.settings.llmBackend == preset.backend
            && currentURL.caseInsensitiveCompare(presetURL) == .orderedSame
    }

    private func applyPreset(_ preset: APIPreset) {
        viewModel.settings.llmBackend = preset.backend
        viewModel.settings.apiBaseURL = preset.baseURL
        viewModel.settings.apiModelName = preset.defaultModel
        if let defaultKey = preset.defaultKey {
            viewModel.settings.apiKey = defaultKey
        }
        viewModel.apiConnectionStatus = ""
        viewModel.saveSettings()
    }
}
