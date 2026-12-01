<p align="center">
  <img src="Assets/AppIcon.png" width="128" height="128" alt="MeetingAgent Icon" />
</p>

<h1 align="center">MeetingAgent</h1>

<p align="center">
  MacBook 纯原生离线会议纪要 Agent（SwiftUI + Core Audio Process Tap + FluidAudio ANE + MLX + ModelScope）
</p>

---

100% 纯 Swift 原生 macOS 应用，零 Python、零 Electron、零外置服务。完全在本地离线完成 **「双轨纯音频录制 → 离线转写与说话人分离 → 本地大模型 Agent 纪要/问答/工具提案 → Markdown（`.md`）文档导出」**。

## 核心特性

1. **纯原生双轨音频采集（免虚拟声卡）**
   - 麦克风（我）：`AVAudioEngine`（优先启用原生回声消除 AEC）
   - 系统音频（对方）：`Core Audio Process Tap`（macOS 14.2+），内置静音权限检测提示
   - 支持直接导入本地 `.m4a` / `.wav` / `.mp3` 音频文件离线转写
2. **离线语音转写与说话人分离（ANE 硬件加速）**
   - **FluidAudio (CoreML ANE)**：SenseVoiceSmall（中英混杂强、低功耗）+ Pyannote 离线说话人分离
   - **Apple SpeechAnalyzer (macOS 26 原生)**：零额外下载的系统级端侧转写备选
3. **本地离线 LLM Agent + ModelScope 直连下载**
   - **ModelScope 原生下载器 (`ModelScopeDownloader`)**：内置遵循 `MLXLMCommon.Downloader` 的纯 Swift 下载器，直接粘贴 ModelScope 链接（如 `https://modelscope.cn/models/Qwen/Qwen3-8B-MLX-4bit`）即可高速拉取权重到本地，支持断点跳过，下载后 100% 离线推理
   - **自动扫描本机已有缓存**：自动识别本应用 ModelScope 缓存与 `~/.cache/huggingface/hub` 中的 MLX 权重
   - **Apple FoundationModels (macOS 26 原生)**：零下载内置 3B 模型，长会议自动走 Map-Reduce 分块汇总
   - **本地知识库检索**：原生 `SQLite3 + FTS5` 跨会议检索
   - **安全工具审批流**：行动项与日程先生成提案卡片，经用户一键确认后通过 `EventKit` 写入系统「提醒事项」或「日历」
4. **原生 Markdown（`.md`）导出**
   - 兼容 Obsidian / Notion / 任意编辑器：YAML Frontmatter、一句话结论、核心决策、行动项复选框、议题拆解、历史会议 `[[双向链接]]`、折叠逐字稿 Callout
   - 支持 4 种预设模板、点击重命名说话人后全局替换、一键归档到默认目录 / 另存为 / 复制剪贴板

## 从源码编译与打包

> 环境要求：Apple Silicon Mac、macOS 15+（使用 Apple SpeechAnalyzer / FoundationModels 需 macOS 26+）、Xcode 26+（需先运行 `xcodebuild -downloadComponent MetalToolchain` 安装 Metal 编译链）。

```bash
# 1. 运行纯离线单元测试（不调用麦克风）
swift test

# 2. 编译包含 MLX Metal Shaders 与图标的 Release 原生 .app
./scripts/bundle_app.sh Release

# 3. 启动应用
open dist/MeetingAgent.app
```

## 权限说明

首次使用相关功能时，macOS 会按需请求：
- **麦克风**：录制你的发言
- **系统音频录制**：通过 Process Tap 捕获会议软件对方声音
- **提醒事项 / 日历**（可选）：仅当你手动点击「批准写入」时生效
