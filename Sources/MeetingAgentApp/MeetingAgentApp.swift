import SwiftUI

@main
struct MeetingAgentApp: App {
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        WindowGroup("MeetingAgent — 纯原生离线会议纪要") {
            MainWorkspaceView()
                .environmentObject(viewModel)
                .frame(minWidth: 1080, minHeight: 680)
        }
        .defaultSize(width: 1280, height: 800)

        Settings {
            SettingsView()
                .environmentObject(viewModel)
                .frame(width: 620, height: 520)
        }

        MenuBarExtra {
            MenuBarView()
                .environmentObject(viewModel)
        } label: {
            Label(
                viewModel.isRecording ? "录音中" : "MeetingAgent",
                systemImage: viewModel.isRecording ? "record.circle.fill" : "waveform.circle"
            )
        }
        .menuBarExtraStyle(.window)
    }
}
