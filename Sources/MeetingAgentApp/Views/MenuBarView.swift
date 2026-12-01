import AppKit
import MeetingAgentCore
import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject private var viewModel: AppViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(
                    systemName: viewModel.isRecording
                        ? (viewModel.isRecordingPaused ? "pause.circle.fill" : "record.circle.fill")
                        : "waveform.circle.fill"
                )
                .foregroundStyle(
                    viewModel.isRecording
                        ? (viewModel.isRecordingPaused ? .orange : .red)
                        : .accentColor
                )
                Text("MeetingAgent (纯离线)")
                    .font(.headline)
                Spacer()
                if viewModel.isRecording && viewModel.isRecordingPaused {
                    Text("已暂停")
                        .font(.caption2.bold())
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                }
            }

            Text(viewModel.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            if viewModel.isRecording {
                Text(
                    "\(viewModel.isRecordingPaused ? "暂停于" : "已录制")：\(TranscriptSegment.formatTime(viewModel.recordingElapsed))"
                )
                .font(.title3.monospacedDigit().bold())
                .foregroundStyle(viewModel.isRecordingPaused ? .orange : .red)
            }

            Divider()

            Button {
                viewModel.toggleRecording()
            } label: {
                Label(
                    viewModel.isRecording ? "停止录音并生成纪要" : "开始离线录音",
                    systemImage: viewModel.isRecording ? "stop.fill" : "mic.fill"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(viewModel.isRecording ? .red : .accentColor)
            .disabled(viewModel.isBusy)

            if viewModel.isRecording {
                HStack(spacing: 8) {
                    Button {
                        viewModel.togglePauseRecording()
                    } label: {
                        Label(
                            viewModel.isRecordingPaused ? "继续" : "暂停",
                            systemImage: viewModel.isRecordingPaused ? "play.fill" : "pause.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(viewModel.isRecordingPaused ? .orange : nil)

                    Button {
                        viewModel.addBookmarkAtCurrentTime()
                    } label: {
                        Label("⭐ 记重点打点", systemImage: "bookmark.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.small)
            }

            Button {
                viewModel.exportMarkdownToDefaultDirectory()
            } label: {
                Label("一键导出当前会议为 .md", systemImage: "doc.text.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(viewModel.selectedMeeting == nil)

            Divider()

            HStack {
                Button("打开主窗口") {
                    NSApp.activate(ignoringOtherApps: true)
                    if let window = NSApp.windows.first(where: { $0.canBecomeMain }) {
                        window.makeKeyAndOrderFront(nil)
                    }
                }
                Spacer()
                Button("退出") {
                    NSApp.terminate(nil)
                }
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
        .padding(14)
        .frame(width: 296)
    }
}
