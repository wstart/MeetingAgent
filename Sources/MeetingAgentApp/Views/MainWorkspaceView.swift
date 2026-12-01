import MeetingAgentCore
import SwiftUI

struct MainWorkspaceView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @State private var showSettingsSheet = false

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detailContent
        }
        .toolbar {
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

                Divider()

                Menu {
                    Button("一键归档导出 .md") {
                        viewModel.exportMarkdownToDefaultDirectory()
                    }
                    Button("另存为 .md 文件...") {
                        viewModel.exportMarkdownWithSavePanel()
                    }
                    Button("复制 Markdown 内容") {
                        viewModel.copyMarkdownToClipboard()
                    }
                    if viewModel.selectedMeeting?.lastExportedMarkdownPath != nil {
                        Divider()
                        Button("在 Finder 中显示上次导出") {
                            viewModel.revealLastExportedMarkdownInFinder()
                        }
                    }
                } label: {
                    Label("导出 MD", systemImage: "doc.text.fill")
                }
                .disabled(viewModel.selectedMeeting == nil)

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
            .frame(width: 640, height: 540)
        }
        .overlay(alignment: .bottom) {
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
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索会议标题或内容...", text: $viewModel.searchQuery)
                    .textFieldStyle(.plain)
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
                    Text("暂无本地会议记录")
                        .font(.headline)
                    Text("点击右上角「开始录音」或「导入音频」，所有处理 100% 离线完成。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                    Button("加载示例会议") {
                        viewModel.createSampleMeeting()
                    }
                    .buttonStyle(.borderedProminent)
                    Spacer()
                }
            } else {
                List(selection: $viewModel.selectedMeetingID) {
                    ForEach(viewModel.filteredMeetings) { meeting in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(meeting.title)
                                .font(.headline)
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text(meeting.createdAt, style: .date)
                                Text("·")
                                Text(TranscriptSegment.formatTime(meeting.duration))
                                if meeting.minutes != nil {
                                    Image(systemName: "sparkles")
                                        .foregroundStyle(.blue)
                                }
                                if meeting.lastExportedMarkdownPath != nil {
                                    Image(systemName: "doc.text.fill")
                                        .foregroundStyle(.green)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                        .tag(meeting.id)
                        .contextMenu {
                            Button("导出 Markdown") {
                                viewModel.exportMarkdownToDefaultDirectory(for: meeting)
                            }
                            Divider()
                            Button("删除记录", role: .destructive) {
                                viewModel.deleteMeeting(meeting.id)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
            }

            Divider()
            HStack {
                Button {
                    viewModel.createSampleMeeting()
                } label: {
                    Label("新建示例", systemImage: "plus.circle")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                Spacer()
                Text("离线模式")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
    }

    private var detailContent: some View {
        VStack(spacing: 0) {
            if viewModel.isRecording || viewModel.isBusy {
                statusBar
                Divider()
            }

            if let record = viewModel.selectedMeeting {
                HSplitView {
                    TranscriptPaneView(record: record)
                        .frame(minWidth: 340, idealWidth: 420)
                    MinutesAgentPaneView(record: record)
                        .frame(minWidth: 440)
                }
            } else {
                ContentUnavailableView(
                    "选择或开始一场会议",
                    systemImage: "mic.badge.plus",
                    description: Text("纯原生 Swift 离线语音转写、本地大模型纪要生成与 Markdown 导出。")
                )
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 14) {
            if viewModel.isRecording {
                Circle()
                    .fill(.red)
                    .frame(width: 9, height: 9)
                Text(viewModel.statusMessage)
                    .font(.callout.weight(.medium))

                HStack(spacing: 8) {
                    levelMeter(label: "麦克风", level: viewModel.micLevel, color: .green)
                    if viewModel.captureSystemAudio {
                        levelMeter(label: "系统音", level: viewModel.systemLevel, color: .blue)
                    }
                }

                if viewModel.systemSilenceWarning {
                    Text("系统音无信号，请检查系统音频录制权限")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } else if viewModel.isBusy {
                ProgressView()
                    .controlSize(.small)
                Text(viewModel.statusMessage)
                    .font(.callout)
                if viewModel.progressValue > 0 {
                    ProgressView(value: viewModel.progressValue)
                        .frame(width: 140)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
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
}
