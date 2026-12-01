import MeetingAgentCore
import SwiftUI

struct TranscriptPaneView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    let record: MeetingRecord

    @State private var editingTitle: String = ""
    @State private var editingSpeakerID: String?
    @State private var speakerAliasDraft: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 顶部会议标题与元数据
            VStack(alignment: .leading, spacing: 8) {
                TextField("会议主题", text: $editingTitle, onCommit: {
                    viewModel.updateMeetingTitle(editingTitle)
                })
                .font(.title3.bold())
                .textFieldStyle(.plain)

                HStack(spacing: 10) {
                    Label(record.createdAt.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                    Label(TranscriptSegment.formatTime(record.duration), systemImage: "clock")
                    Label("\(record.segments.count) 段", systemImage: "text.bubble")
                    Spacer()
                    if record.audioFilePath != nil {
                        Button {
                            Task { await viewModel.retranscribeSelectedMeeting() }
                        } label: {
                            Label("重新转写", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(viewModel.isBusy || viewModel.isRecording)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                // 说话人标签栏（点击即可映射真实姓名，导出 MD 时全局生效）
                if !record.uniqueSpeakerIDs.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            Text("参会人:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(record.uniqueSpeakerIDs, id: \.self) { speakerID in
                                Button {
                                    editingSpeakerID = speakerID
                                    speakerAliasDraft = record.resolvedSpeakerName(for: speakerID)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: speakerID == "ME" ? "person.fill" : "person.2.fill")
                                            .font(.caption2)
                                        Text(record.resolvedSpeakerName(for: speakerID))
                                            .font(.caption)
                                        Image(systemName: "pencil")
                                            .font(.system(size: 9))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help("点击修改说话人姓名（导出 Markdown 时将自动全局替换）")
                            }
                        }
                    }
                }
            }
            .padding(14)

            Divider()

            // 逐字稿时间轴
            if record.segments.isEmpty {
                ContentUnavailableView(
                    "暂无逐字稿",
                    systemImage: "text.alignleft",
                    description: Text("录音结束或导入本地音频后，离线转写结果将显示在这里。")
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(record.segments.sorted { $0.startTime < $1.startTime }) { seg in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(seg.formattedTimestamp)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Text(record.resolvedSpeakerName(for: seg.speakerID))
                                        .font(.caption.bold())
                                        .foregroundStyle(seg.source == .microphone ? .blue : .purple)
                                    Spacer()
                                }
                                Text(seg.text)
                                    .font(.body)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(10)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .padding(12)
                }
            }
        }
        .onAppear { editingTitle = record.title }
        .onChange(of: record.id) { _, _ in editingTitle = record.title }
        .sheet(isPresented: Binding(
            get: { editingSpeakerID != nil },
            set: { if !$0 { editingSpeakerID = nil } }
        )) {
            VStack(alignment: .leading, spacing: 14) {
                Text("重命名说话人")
                    .font(.headline)
                if let speakerID = editingSpeakerID {
                    Text("原始标识：\(speakerID)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TextField("输入真实姓名（如：张总）", text: $speakerAliasDraft)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { editingSpeakerID = nil }
                    Button("保存") {
                        if let id = editingSpeakerID {
                            viewModel.updateSpeakerAlias(speakerID: id, alias: speakerAliasDraft)
                        }
                        editingSpeakerID = nil
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 320)
        }
    }
}
