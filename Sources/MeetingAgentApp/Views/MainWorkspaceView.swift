import Foundation
import MeetingAgentCore
import SwiftUI
import UniformTypeIdentifiers

private final class DroppedURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    func snapshot() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }
}

struct MainWorkspaceView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @State private var showSidebar = true
    @State private var showSettingsSheet = false
    @State private var isDropTargeted = false
    @State private var pulseActive = false

    var body: some View {
        HSplitView {
            if showSidebar {
                sidebar
                    .frame(minWidth: 280, idealWidth: 320, maxWidth: 480, maxHeight: .infinity, alignment: .top)
                    .layoutPriority(1)
            }

            detailContent
                .frame(minWidth: 740, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showSidebar.toggle()
                    }
                } label: {
                    Label("切换侧边栏", systemImage: "sidebar.left")
                }
                .help(showSidebar ? "收起会议列表侧边栏" : "展开会议列表侧边栏")
            }

            ToolbarItemGroup(placement: .primaryAction) {
                recordingControlButton

                Toggle(isOn: $viewModel.captureSystemAudio) {
                    Label("含系统音频", systemImage: "speaker.wave.2")
                }
                .toggleStyle(.checkbox)
                .disabled(viewModel.isRecording)
                .help("开启后通过 Core Audio Process Tap 同时捕获会议软件对方声音")

                Button {
                    viewModel.importAudioFile()
                } label: {
                    Label("导入音频", systemImage: "square.and.arrow.down")
                }
                .disabled(viewModel.isRecording || viewModel.isBusy)
                .help("导入本地音频文件进行离线转写 (⌘O)")

                Divider()

                Menu {
                    Button("一键归档导出 .md") {
                        viewModel.exportMarkdownToDefaultDirectory()
                    }
                    .disabled(viewModel.selectedMeeting == nil)

                    Button("用默认应用打开 .md") {
                        viewModel.openExportedMarkdownInDefaultApp()
                    }
                    .disabled(viewModel.selectedMeeting == nil)

                    Button("另存为 .md 文件...") {
                        viewModel.exportMarkdownWithSavePanel()
                    }
                    .disabled(viewModel.selectedMeeting == nil)

                    Button("复制 Markdown 内容") {
                        viewModel.copyMarkdownToClipboard()
                    }
                    .disabled(viewModel.selectedMeeting == nil)

                    if viewModel.selectedMeeting?.lastExportedMarkdownPath != nil {
                        Divider()
                        Button("在 Finder 中显示上次导出") {
                            viewModel.revealLastExportedMarkdownInFinder()
                        }
                    }

                    Divider()

                    Button("批量导出全部会议 .md") {
                        viewModel.exportAllMeetingsToDefaultDirectory()
                    }
                    .disabled(viewModel.meetings.isEmpty)
                } label: {
                    Label("导出 MD", systemImage: "doc.text.fill")
                }
                .disabled(viewModel.selectedMeeting == nil && viewModel.meetings.isEmpty)

                Button {
                    showSettingsSheet = true
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
            }
        }
        .sheet(isPresented: $showSettingsSheet) {
            VStack(spacing: 0) {
                SettingsView()
                    .environmentObject(viewModel)
                    .environmentObject(viewModel.playback)
                    .environmentObject(viewModel.downloads)
                Divider()
                HStack {
                    Spacer()
                    Button("完成") {
                        showSettingsSheet = false
                    }
                    .keyboardShortcut(.defaultAction)
                }
                .padding(12)
            }
            .frame(width: 680, height: 600)
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleFileDrop(providers: providers)
        }
        .overlay {
            if isDropTargeted {
                dropTargetOverlay
            }
        }
        .overlay(alignment: .bottom) {
            bottomBanners
        }
    }

    // MARK: - Drop Overlay & Handler

    private var dropTargetOverlay: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14)
                .fill(.ultraThinMaterial)

            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(
                    Color.accentColor,
                    style: StrokeStyle(lineWidth: 3, dash: [10, 6])
                )
                .padding(10)

            VStack(spacing: 12) {
                Image(systemName: "waveform.badge.plus")
                    .font(.system(size: 46, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("松开鼠标即可离线导入并转写音频")
                    .font(.title3.bold())
                Text("支持 wav / m4a / mp3 / aac / caf / flac / aiff 等音频文件 · 全程 100% 本机离线处理")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(28)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        }
        .padding(8)
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !matching.isEmpty else { return false }

        let vm = viewModel
        let collector = DroppedURLCollector()
        let group = DispatchGroup()

        for provider in matching {
            group.enter()
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                if let data {
                    if let url = URL(dataRepresentation: data, relativeTo: nil) {
                        collector.append(url)
                    } else if let raw = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                              let url = URL(string: raw) {
                        collector.append(url)
                    }
                }
                group.leave()
            }
        }

        group.notify(queue: .main) {
            let urls = collector.snapshot()
            guard !urls.isEmpty else { return }
            Task { @MainActor in
                vm.handleDroppedAudioURLs(urls)
            }
        }
        return true
    }

    // MARK: - Toolbar Recording Control

    private var recordingControlButton: some View {
        Button {
            viewModel.toggleRecording()
        } label: {
            if viewModel.isRecording {
                Label(
                    "停止 \(TranscriptSegment.formatTime(viewModel.recordingElapsed))",
                    systemImage: "stop.circle.fill"
                )
                .foregroundStyle(.red)
            } else {
                Label("开始录音", systemImage: "record.circle")
            }
        }
        .disabled(viewModel.isBusy)
        .help(viewModel.isRecording ? "停止录音并开始离线转写 (⌘R)" : "开始离线录音 (⌘R)")
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索会议标题或内容...", text: $viewModel.searchQuery)
                    .textFieldStyle(.plain)
                if !viewModel.searchQuery.isEmpty {
                    Button {
                        viewModel.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 6)

            if viewModel.filteredMeetings.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "waveform.badge.mic")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text(viewModel.searchQuery.isEmpty ? "暂无本地会议记录" : "未找到匹配的会议")
                        .font(.headline)
                    Text(
                        viewModel.searchQuery.isEmpty
                            ? "点击右上角「开始录音」、拖入本地音频或点击「导入音频」，所有处理 100% 离线完成。"
                            : "请尝试更换搜索关键词。"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)

                    if viewModel.searchQuery.isEmpty {
                        Button("加载示例会议") {
                            viewModel.createSampleMeeting()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $viewModel.selectedMeetingID) {
                    ForEach(viewModel.filteredMeetings) { meeting in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(meeting.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)

                            if let summary = meeting.minutes?.oneLineSummary.trimmingCharacters(in: .whitespacesAndNewlines),
                               !summary.isEmpty {
                                Text(summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }

                            HStack(spacing: 6) {
                                Text(meeting.createdAt.formatted(date: .numeric, time: .shortened))
                                    .lineLimit(1)
                                Text("·")
                                Text(TranscriptSegment.formatTime(meeting.duration))
                                Spacer(minLength: 4)
                                if meeting.minutes != nil {
                                    Image(systemName: "sparkles")
                                        .foregroundStyle(.blue)
                                        .help("已生成离线纪要")
                                }
                                if meeting.lastExportedMarkdownPath != nil {
                                    Image(systemName: "doc.text.fill")
                                        .foregroundStyle(.green)
                                        .help("已导出 Markdown")
                                }
                                if !meeting.bookmarks.isEmpty {
                                    Image(systemName: "bookmark.fill")
                                        .foregroundStyle(.orange)
                                        .help("包含 \(meeting.bookmarks.count) 个重点打点")
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(meeting.title)
                        .tag(meeting.id)
                        .contextMenu {
                            Button("一键导出 Markdown") {
                                viewModel.exportMarkdownToDefaultDirectory(for: meeting)
                            }
                            Button("在默认应用（Obsidian）打开 .md") {
                                viewModel.openExportedMarkdownInDefaultApp(for: meeting)
                            }
                            Divider()
                            Button("在 Finder 显示原音频") {
                                viewModel.revealAudioFileInFinder(for: meeting)
                            }
                            .disabled(meeting.audioFilePath == nil)

                            Button("在 Finder 显示已导出 .md") {
                                viewModel.revealLastExportedMarkdownInFinder(for: meeting)
                            }
                            .disabled(meeting.lastExportedMarkdownPath == nil)

                            Divider()
                            Button("删除记录", role: .destructive) {
                                viewModel.deleteMeeting(meeting.id)
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .contentMargins(.top, 4, for: .scrollContent)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            HStack(spacing: 10) {
                Button {
                    viewModel.createSampleMeeting()
                } label: {
                    Label("新建示例", systemImage: "plus.circle")
                        .font(.caption)
                        .lineLimit(1)
                }
                .buttonStyle(.borderless)

                Button {
                    viewModel.exportAllMeetingsToDefaultDirectory()
                } label: {
                    Label("全部导出", systemImage: "square.and.arrow.up.on.square")
                        .font(.caption)
                        .lineLimit(1)
                }
                .buttonStyle(.borderless)
                .disabled(viewModel.meetings.isEmpty)
                .help("将所有本地会议记录批量导出为 Markdown (⌘⇧E)")

                Spacer(minLength: 4)
                Text("共 \(viewModel.meetings.count) 场")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Detail Workspace

    private var detailContent: some View {
        VStack(spacing: 0) {
            if viewModel.isRecording || viewModel.isBusy {
                statusBar
                Divider()
            }

            if let record = viewModel.selectedMeeting {
                HSplitView {
                    TranscriptPaneView(record: record)
                        .frame(minWidth: 330, idealWidth: 410, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    MinutesAgentPaneView(record: record)
                        .frame(minWidth: 410, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ContentUnavailableView(
                    "选择或开始一场会议",
                    systemImage: "mic.badge.plus",
                    description: Text("支持直接拖入本地音频文件 · 纯原生 Swift 离线语音转写、本地/云端大模型纪要生成与 Markdown 导出。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Enhanced Recording & Task Status Bar

    private var statusBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if viewModel.isRecording {
                HStack(spacing: 12) {
                    recordingIndicator

                    HStack(spacing: 8) {
                        levelMeter(
                            label: "麦克风",
                            level: viewModel.isRecordingPaused ? 0 : viewModel.micLevel,
                            color: .green
                        )
                        if viewModel.captureSystemAudio {
                            levelMeter(
                                label: "系统音",
                                level: viewModel.isRecordingPaused ? 0 : viewModel.systemLevel,
                                color: .blue
                            )
                        }
                    }

                    if viewModel.systemSilenceWarning && !viewModel.isRecordingPaused {
                        Label("系统音无信号，请检查权限", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    Spacer()

                    Button {
                        viewModel.togglePauseRecording()
                    } label: {
                        Label(
                            viewModel.isRecordingPaused ? "继续" : "暂停",
                            systemImage: viewModel.isRecordingPaused ? "play.fill" : "pause.fill"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(viewModel.isRecordingPaused ? .orange : nil)
                    .help("暂停或继续录音 (⌘⇧P)")

                    Button {
                        viewModel.addBookmarkAtCurrentTime()
                    } label: {
                        Label("⭐ 重点打点", systemImage: "bookmark.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("在当前时间点记重点打点 (⌘B)")
                }

                // 快捷随手记输入框
                HStack(spacing: 8) {
                    Image(systemName: "note.text")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(
                        "随手记重点（生成纪要时优先采纳）...",
                        text: $viewModel.liveRecordingNoteDraft
                    )
                    .textFieldStyle(.plain)
                    .font(.callout)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

                // 准实时滚动字幕预览（最新 2 条）
                if !viewModel.liveSegments.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: "captions.bubble.fill")
                                .font(.caption2)
                                .foregroundStyle(.blue)
                            Text("会中准实时字幕")
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("共 \(viewModel.liveSegments.count) 段")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        ForEach(Array(viewModel.liveSegments.suffix(2))) { seg in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(seg.formattedTimestamp)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(seg.speakerID == "ME" ? "我:" : "\(seg.speakerID):")
                                    .font(.caption.bold())
                                    .foregroundStyle(seg.source == .microphone ? .blue : .purple)
                                Text(seg.text)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                }
            }

            if viewModel.isBusy {
                HStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.small)
                    Text(viewModel.statusMessage)
                        .font(.callout)
                        .lineLimit(1)
                    if viewModel.progressValue > 0 {
                        ProgressView(value: viewModel.progressValue)
                            .frame(width: 150)
                    }
                    Spacer()
                    Button("取消") {
                        viewModel.cancelActiveTask()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var recordingIndicator: some View {
        HStack(spacing: 8) {
            if viewModel.isRecordingPaused {
                Circle()
                    .fill(.orange)
                    .frame(width: 9, height: 9)
                Text("已暂停")
                    .font(.caption.bold())
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.15), in: Capsule())
                Text(TranscriptSegment.formatTime(viewModel.recordingElapsed))
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.orange)
            } else {
                ZStack {
                    Circle()
                        .fill(.red.opacity(0.32))
                        .frame(width: 16, height: 16)
                        .scaleEffect(pulseActive ? 1.25 : 0.75)
                    Circle()
                        .fill(.red)
                        .frame(width: 9, height: 9)
                }
                .onAppear {
                    withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                        pulseActive = true
                    }
                }
                .onDisappear {
                    pulseActive = false
                }

                Text(viewModel.statusMessage)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)

                Text(TranscriptSegment.formatTime(viewModel.recordingElapsed))
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.red)
            }
        }
    }

    private func levelMeter(label: String, level: Float, color: Color) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule()
                        .fill(color)
                        .frame(width: max(2, geo.size.width * CGFloat(min(1, max(0, level)))))
                }
            }
            .frame(width: 56, height: 6)
        }
    }

    // MARK: - Bottom Toast & Error Banners

    private var bottomBanners: some View {
        VStack(spacing: 6) {
            if let error = viewModel.errorBanner {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                    Text(error)
                        .font(.callout)
                        .lineLimit(3)
                    Spacer()
                    Button("关闭") { viewModel.errorBanner = nil }
                        .buttonStyle(.borderless)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                .shadow(radius: 4)
                .padding(.horizontal, 20)
            }

            if let toast = viewModel.toastMessage {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(toast)
                        .font(.callout)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThickMaterial, in: Capsule())
                .shadow(radius: 3)
            }
        }
        .padding(.bottom, 16)
    }
}
