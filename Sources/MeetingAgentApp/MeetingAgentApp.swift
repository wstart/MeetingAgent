import MeetingAgentCore
import SwiftUI

@main
struct MeetingAgentApp: App {
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        WindowGroup("MeetingAgent — 纯原生离线会议纪要") {
            MainWorkspaceView()
                .environmentObject(viewModel)
                .environmentObject(viewModel.playback)
                .environmentObject(viewModel.downloads)
                .frame(minWidth: 1120, minHeight: 680)
        }
        .defaultSize(width: 1380, height: 820)
        .commands {
            CommandMenu("会议操作") {
                Button(viewModel.isRecording ? "停止录音" : "开始录音") {
                    viewModel.toggleRecording()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(viewModel.isBusy)

                Button(viewModel.isRecordingPaused ? "继续录音" : "暂停录音") {
                    viewModel.togglePauseRecording()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!viewModel.isRecording)

                Button("添加重点打点") {
                    viewModel.addBookmarkAtCurrentTime()
                }
                .keyboardShortcut("b", modifiers: [.command])
                .disabled(!viewModel.isRecording && viewModel.selectedMeeting == nil)

                Divider()

                Button("导入本地音频文件...") {
                    viewModel.importAudioFile()
                }
                .keyboardShortcut("o", modifiers: [.command])
                .disabled(viewModel.isRecording || viewModel.isBusy)

                Button("生成 / 重新生成离线纪要") {
                    viewModel.triggerGenerateMinutes()
                }
                .keyboardShortcut("g", modifiers: [.command])
                .disabled(viewModel.isBusy || (viewModel.selectedMeeting?.segments.isEmpty ?? true))

                Divider()

                Button("一键导出当前会议 .md") {
                    viewModel.exportMarkdownToDefaultDirectory()
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(viewModel.selectedMeeting == nil)

                Button("批量导出全部会议 .md") {
                    viewModel.exportAllMeetingsToDefaultDirectory()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(viewModel.meetings.isEmpty)

                Button("复制 Markdown 到剪贴板") {
                    viewModel.copyMarkdownToClipboard()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(viewModel.selectedMeeting == nil)

                Divider()

                Button("切换到「结构化纪要」") {
                    viewModel.inspectorTab = .minutes
                }
                .keyboardShortcut("1", modifiers: [.command])

                Button("切换到「Markdown 预览」") {
                    viewModel.inspectorTab = .markdown
                }
                .keyboardShortcut("2", modifiers: [.command])

                Button("切换到「Agent 问答与工具」") {
                    viewModel.inspectorTab = .agentChat
                }
                .keyboardShortcut("3", modifiers: [.command])
            }
        }

        Settings {
            SettingsView()
                .environmentObject(viewModel)
                .environmentObject(viewModel.playback)
                .environmentObject(viewModel.downloads)
                .frame(minWidth: 720, idealWidth: 740, minHeight: 580, idealHeight: 610)
        }

        MenuBarExtra {
            MenuBarView()
                .environmentObject(viewModel)
                .environmentObject(viewModel.playback)
                .environmentObject(viewModel.downloads)
        } label: {
            Label(
                menuBarTitle,
                systemImage: menuBarIcon
            )
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarTitle: String {
        guard viewModel.isRecording else { return "MeetingAgent" }
        return viewModel.isRecordingPaused ? "已暂停" : "录音中"
    }

    private var menuBarIcon: String {
        guard viewModel.isRecording else { return "waveform.circle" }
        return viewModel.isRecordingPaused ? "pause.circle.fill" : "record.circle.fill"
    }
}
