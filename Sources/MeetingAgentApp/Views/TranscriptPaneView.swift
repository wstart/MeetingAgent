import AppKit
import MeetingAgentCore
import SwiftUI

struct TranscriptPaneView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @EnvironmentObject private var playback: AudioPlaybackController
    let record: MeetingRecord

    // Title & Speaker Rename
    @State private var loadedRecordID: UUID?
    @State private var editingTitle: String = ""
    @FocusState private var isTitleFocused: Bool
    @State private var editingSpeakerID: String?
    @State private var speakerAliasDraft: String = ""

    // Audio Scrubbing
    @State private var isScrubbing: Bool = false
    @State private var scrubValue: TimeInterval = 0

    // In-pane Filter & Search
    @State private var selectedSpeakerFilter: String?
    @State private var onlyStarred: Bool = false
    @State private var transcriptFilterText: String = ""

    // Notes & Bookmarks Disclosure
    @State private var isNotesExpanded: Bool = false
    @State private var notesDraft: String = ""
    @FocusState private var isNotesFocused: Bool
    @State private var isAddingBookmark: Bool = false
    @State private var newBookmarkLabel: String = ""
    @State private var newBookmarkTimeText: String = ""

    // Segment Inline Edit & Hover
    @State private var hoveredSegmentID: UUID?
    @State private var editingSegmentID: UUID?
    @State private var editingSegmentText: String = ""

    private let playbackRates: [Float] = [1.0, 1.25, 1.5, 2.0]

    private var sortedSegments: [TranscriptSegment] {
        record.segments.sorted { $0.startTime < $1.startTime }
    }

    private var filteredSegments: [TranscriptSegment] {
        let query = transcriptFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
        return sortedSegments.filter { seg in
            if let speaker = selectedSpeakerFilter, seg.speakerID != speaker {
                return false
            }
            if onlyStarred && !seg.isStarred {
                return false
            }
            if !query.isEmpty {
                let speakerName = record.resolvedSpeakerName(for: seg.speakerID)
                let matchesText = seg.text.localizedCaseInsensitiveContains(query)
                let matchesSpeaker = speakerName.localizedCaseInsensitiveContains(query)
                if !matchesText && !matchesSpeaker {
                    return false
                }
            }
            return true
        }
    }

    private var candidateSpeakerIDs: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in ["ME", "Speaker 1", "Speaker 2", "Speaker 3"] + record.uniqueSpeakerIDs {
            if seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection

            if let audioPath = record.audioFilePath {
                Divider()
                audioPlayerBar(audioPath: audioPath)
            }

            Divider()
            notesAndBookmarksSection

            Divider()
            filterAndSearchSection

            Divider()
            transcriptListSection
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            syncFromRecord(initial: true)
        }
        .onChange(of: record.id) { _, _ in
            syncFromRecord(initial: true)
        }
        .onChange(of: record.title) { _, newTitle in
            if !isTitleFocused && editingTitle != newTitle {
                editingTitle = newTitle
            }
        }
        .onChange(of: record.userNotes) { _, newNotes in
            if !isNotesFocused && notesDraft != newNotes {
                notesDraft = newNotes
            }
        }
        .sheet(isPresented: Binding(
            get: { editingSpeakerID != nil },
            set: { if !$0 { editingSpeakerID = nil } }
        )) {
            speakerRenameSheet
        }
    }

    // MARK: - Header (Auto-save Title & Metadata)

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("会议主题", text: $editingTitle)
                .font(.title3.bold())
                .textFieldStyle(.plain)
                .focused($isTitleFocused)
                .onSubmit {
                    commitTitleIfNeeded()
                }
                .onChange(of: isTitleFocused) { _, focused in
                    if !focused {
                        commitTitleIfNeeded()
                    }
                }

            HStack(spacing: 10) {
                Label(record.createdAt.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                Label(TranscriptSegment.formatTime(record.duration), systemImage: "clock")
                Label("\(record.segments.count) 段", systemImage: "text.bubble")
                if record.segments.contains(where: \.isStarred) {
                    Label("\(record.segments.filter(\.isStarred).count) 标星", systemImage: "star.fill")
                        .foregroundStyle(.orange)
                }
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    // MARK: - Embedded Native Audio Playback Bar

    private func audioPlayerBar(audioPath: String) -> some View {
        let isLoaded = playback.loadedFilePath == audioPath
        let isPlayingCurrent = isLoaded && playback.isPlaying
        let totalDuration = max(isLoaded && playback.duration > 0 ? playback.duration : record.duration, 1.0)
        let displayedTime = isScrubbing
            ? scrubValue
            : (isLoaded ? min(playback.currentTime, totalDuration) : 0)

        return VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    playback.togglePlayPause(path: audioPath)
                } label: {
                    Image(systemName: isPlayingCurrent ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(isPlayingCurrent ? "暂停回放" : "播放会议原声")

                Text("\(TranscriptSegment.formatTime(displayedTime)) / \(TranscriptSegment.formatTime(totalDuration))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 82, alignment: .leading)

                Slider(
                    value: Binding(
                        get: { displayedTime },
                        set: { newVal in
                            scrubValue = newVal
                        }
                    ),
                    in: 0...totalDuration,
                    onEditingChanged: { editing in
                        isScrubbing = editing
                        if !editing {
                            playback.seek(to: scrubValue, path: audioPath, autoPlay: isPlayingCurrent)
                        }
                    }
                )
                .controlSize(.small)
            }

            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    ForEach(playbackRates, id: \.self) { rate in
                        let isSelected = abs(playback.playbackRate - rate) < 0.01
                        Button {
                            playback.setRate(rate)
                        } label: {
                            Text(formatRate(rate))
                                .font(.caption2.monospacedDigit().weight(isSelected ? .semibold : .regular))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1),
                                    in: Capsule()
                                )
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                Button {
                    viewModel.revealAudioFileInFinder(for: record)
                } label: {
                    Image(systemName: "folder")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("在 Finder 中显示原音频文件")

                Button {
                    viewModel.triggerRetranscribe()
                } label: {
                    Label("重新转写", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(viewModel.isBusy || viewModel.isRecording)
                .help("使用当前语音引擎重新离线转写该音频")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }

    private func formatRate(_ rate: Float) -> String {
        if rate == 1.25 { return "1.25x" }
        return String(format: "%.1fx", rate)
    }

    // MARK: - Collapsible Notes & Bookmarks Disclosure

    private var notesAndBookmarksSection: some View {
        DisclosureGroup(isExpanded: $isNotesExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                // 随手记编辑区
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("会中随手记（生成纪要时作为重点上下文）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if notesDraft != record.userNotes {
                            Button("保存笔记") {
                                commitNotesIfNeeded()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        }
                    }

                    TextEditor(text: $notesDraft)
                        .font(.callout)
                        .frame(minHeight: 58, maxHeight: 88)
                        .padding(4)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                        )
                        .focused($isNotesFocused)
                        .onChange(of: isNotesFocused) { _, focused in
                            if !focused {
                                commitNotesIfNeeded()
                            }
                        }
                }

                // 重点打点胶囊区
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("重点时刻打点")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            let currentTS = (playback.loadedFilePath == record.audioFilePath && playback.currentTime > 0)
                                ? playback.currentTime
                                : 0
                            newBookmarkTimeText = TranscriptSegment.formatTime(currentTS)
                            newBookmarkLabel = ""
                            isAddingBookmark.toggle()
                        } label: {
                            Label("+ 打点", systemImage: "plus")
                                .font(.caption2)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    if isAddingBookmark {
                        HStack(spacing: 6) {
                            TextField("00:00", text: $newBookmarkTimeText)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption.monospacedDigit())
                                .frame(width: 66)
                            TextField("打点备注（如：敲定上线时间）", text: $newBookmarkLabel)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                                .onSubmit { submitNewBookmark() }
                            Button("添加") {
                                submitNewBookmark()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            Button("取消") {
                                isAddingBookmark = false
                            }
                            .controlSize(.small)
                        }
                    }

                    if record.bookmarks.isEmpty {
                        Text("暂无重点打点，录音时按 ⌘B 或点击「+ 打点」记录关键时间点。")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(record.bookmarks.sorted { $0.timestamp < $1.timestamp }) { bm in
                                    HStack(spacing: 4) {
                                        Button {
                                            if let audioPath = record.audioFilePath {
                                                playback.seek(to: bm.timestamp, path: audioPath, autoPlay: true)
                                            }
                                        } label: {
                                            HStack(spacing: 4) {
                                                Image(systemName: "bookmark.fill")
                                                    .font(.system(size: 9))
                                                    .foregroundStyle(.orange)
                                                Text(bm.formattedTimestamp)
                                                    .font(.caption2.monospacedDigit().bold())
                                                Text(bm.label.isEmpty ? "重点标记" : bm.label)
                                                    .font(.caption2)
                                                    .lineLimit(1)
                                            }
                                        }
                                        .buttonStyle(.plain)
                                        .help(record.audioFilePath != nil ? "点击跳转到 \(bm.formattedTimestamp) 播放" : bm.label)

                                        Button {
                                            viewModel.removeBookmark(bm.id)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.system(size: 10))
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .help("删除该打点")
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.orange.opacity(0.12), in: Capsule())
                                }
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "note.text.badge.plus")
                    .foregroundStyle(.orange)
                Text("会中随手记与重点打点")
                    .font(.caption.weight(.medium))
                if !record.bookmarks.isEmpty {
                    Text("\(record.bookmarks.count) 处打点")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                }
                if !record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("含笔记")
                        .font(.caption2)
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.blue.opacity(0.12), in: Capsule())
                }
                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Speaker Filter & In-Pane Search Bar

    private var filterAndSearchSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 参会人胶囊栏 + 只看标星
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Button {
                        selectedSpeakerFilter = nil
                    } label: {
                        Text("全部")
                            .font(.caption.weight(selectedSpeakerFilter == nil ? .semibold : .regular))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                selectedSpeakerFilter == nil
                                    ? Color.accentColor.opacity(0.2)
                                    : Color.secondary.opacity(0.1),
                                in: Capsule()
                            )
                            .foregroundStyle(selectedSpeakerFilter == nil ? Color.accentColor : .primary)
                    }
                    .buttonStyle(.plain)

                    ForEach(record.uniqueSpeakerIDs, id: \.self) { speakerID in
                        let isSelected = selectedSpeakerFilter == speakerID
                        HStack(spacing: 4) {
                            Button {
                                selectedSpeakerFilter = isSelected ? nil : speakerID
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: speakerID == "ME" ? "person.fill" : "person.2.fill")
                                        .font(.caption2)
                                    Text(record.resolvedSpeakerName(for: speakerID))
                                        .font(.caption.weight(isSelected ? .semibold : .regular))
                                }
                            }
                            .buttonStyle(.plain)
                            .help(isSelected ? "取消只看该说话人" : "只看「\(record.resolvedSpeakerName(for: speakerID))」发言")

                            Button {
                                editingSpeakerID = speakerID
                                speakerAliasDraft = record.resolvedSpeakerName(for: speakerID)
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(2)
                            }
                            .buttonStyle(.plain)
                            .help("重命名说话人（导出 Markdown 时全局生效）")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.22) : Color.accentColor.opacity(0.09),
                            in: Capsule()
                        )
                        .foregroundStyle(isSelected ? Color.accentColor : .primary)
                    }

                    Button {
                        onlyStarred.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: onlyStarred ? "star.fill" : "star")
                                .font(.caption2)
                            Text("只看标星")
                                .font(.caption.weight(onlyStarred ? .semibold : .regular))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            onlyStarred ? Color.orange.opacity(0.22) : Color.secondary.opacity(0.1),
                            in: Capsule()
                        )
                        .foregroundStyle(onlyStarred ? .orange : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            // 页内实时过滤与高亮搜索框
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("页内搜索逐字稿关键词...", text: $transcriptFilterText)
                    .textFieldStyle(.plain)
                    .font(.caption)
                if !transcriptFilterText.isEmpty || selectedSpeakerFilter != nil || onlyStarred {
                    Text("\(filteredSegments.count)/\(record.segments.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if !transcriptFilterText.isEmpty {
                    Button {
                        transcriptFilterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Transcript Timeline & In-Place Segment Cards

    @ViewBuilder
    private var transcriptListSection: some View {
        if record.segments.isEmpty {
            ContentUnavailableView(
                "暂无逐字稿",
                systemImage: "text.alignleft",
                description: Text("录音结束或导入本地音频后，离线转写结果将显示在这里。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredSegments.isEmpty {
            ContentUnavailableView(
                "无匹配的逐字稿段落",
                systemImage: "line.3.horizontal.decrease.circle",
                description: Text("请调整说话人筛选、标星过滤或页内搜索词。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(filteredSegments) { seg in
                        segmentCard(seg)
                    }
                }
                .padding(12)
            }
            .contentMargins(.top, 0, for: .scrollContent)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func segmentCard(_ seg: TranscriptSegment) -> some View {
        let isAudioMatched = record.audioFilePath == nil || playback.loadedFilePath == record.audioFilePath
        let isActivePlaying = playback.isPlaying
            && isAudioMatched
            && playback.currentTime >= seg.startTime
            && playback.currentTime <= max(seg.endTime, seg.startTime + 0.4)
        let isHovered = hoveredSegmentID == seg.id
        let isEditing = editingSegmentID == seg.id

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                // 点击时间戳胶囊直接跳转播放
                Button {
                    if let audioPath = record.audioFilePath {
                        playback.seek(to: seg.startTime, path: audioPath, autoPlay: true)
                    }
                } label: {
                    HStack(spacing: 3) {
                        if record.audioFilePath != nil {
                            Image(systemName: isActivePlaying ? "speaker.wave.2.fill" : "play.fill")
                                .font(.system(size: 8))
                        }
                        Text(seg.formattedTimestamp)
                            .font(.caption.monospacedDigit())
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        isActivePlaying
                            ? Color.accentColor.opacity(0.2)
                            : Color.secondary.opacity(0.12),
                        in: Capsule()
                    )
                    .foregroundStyle(isActivePlaying ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .disabled(record.audioFilePath == nil)
                .help(record.audioFilePath != nil ? "点击跳至 \(seg.formattedTimestamp) 播放" : seg.formattedTimestamp)

                // 点击说话人名字菜单：改派说话人或重命名
                Menu {
                    Section("改派本段说话人") {
                        ForEach(candidateSpeakerIDs, id: \.self) { candidateID in
                            Button {
                                viewModel.updateSegmentSpeaker(segmentID: seg.id, newSpeakerID: candidateID)
                            } label: {
                                HStack {
                                    Text(record.resolvedSpeakerName(for: candidateID))
                                    if candidateID == seg.speakerID {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    Button("重命名「\(record.resolvedSpeakerName(for: seg.speakerID))」...") {
                        editingSpeakerID = seg.speakerID
                        speakerAliasDraft = record.resolvedSpeakerName(for: seg.speakerID)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(record.resolvedSpeakerName(for: seg.speakerID))
                            .font(.caption.bold())
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .foregroundStyle(seg.source == .microphone ? .blue : .purple)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Spacer()

                // 右侧悬浮快捷操作：标星 + 编辑
                if seg.isStarred || isHovered || isEditing {
                    HStack(spacing: 6) {
                        Button {
                            viewModel.toggleSegmentStar(segmentID: seg.id)
                        } label: {
                            Image(systemName: seg.isStarred ? "star.fill" : "star")
                                .font(.caption)
                                .foregroundStyle(seg.isStarred ? .orange : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help(seg.isStarred ? "取消标星" : "标记为重点段落")

                        Button {
                            if isEditing {
                                editingSegmentID = nil
                            } else {
                                startEditingSegment(seg)
                            }
                        } label: {
                            Image(systemName: "pencil")
                                .font(.caption)
                                .foregroundStyle(isEditing ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help("原地校对编辑文字（也可双击正文）")
                    }
                }
            }

            if isEditing {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("校对本段逐字稿...", text: $editingSegmentText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.body)
                        .lineLimit(2...8)
                        .onSubmit {
                            commitSegmentEdit(segmentID: seg.id)
                        }

                    HStack(spacing: 6) {
                        Spacer()
                        Button("取消") {
                            editingSegmentID = nil
                        }
                        .controlSize(.mini)

                        Button("保存") {
                            commitSegmentEdit(segmentID: seg.id)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }
            } else {
                Text(highlightedSegmentText(seg.text, query: transcriptFilterText))
                    .font(.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        startEditingSegment(seg)
                    }
            }
        }
        .padding(10)
        .background(
            isActivePlaying
                ? Color.accentColor.opacity(0.08)
                : Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(alignment: .leading) {
            if isActivePlaying {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor)
                    .frame(width: 3.5)
                    .padding(.vertical, 4)
            }
        }
        .onHover { hovering in
            if hovering {
                hoveredSegmentID = seg.id
            } else if hoveredSegmentID == seg.id {
                hoveredSegmentID = nil
            }
        }
        .contextMenu {
            Button("复制本段") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(seg.text, forType: .string)
            }

            Button("播放本段") {
                if let audioPath = record.audioFilePath {
                    playback.seek(to: seg.startTime, path: audioPath, autoPlay: true)
                }
            }
            .disabled(record.audioFilePath == nil)

            Button(seg.isStarred ? "取消标星" : "⭐ 标星本段") {
                viewModel.toggleSegmentStar(segmentID: seg.id)
            }

            Button("编辑本段文字") {
                startEditingSegment(seg)
            }

            Button("与下一段合并") {
                viewModel.mergeSegmentWithNext(segmentID: seg.id)
            }

            Divider()

            Button("删除本段", role: .destructive) {
                viewModel.deleteSegment(segmentID: seg.id)
            }
        }
    }

    // MARK: - Speaker Rename Sheet

    private var speakerRenameSheet: some View {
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
                .onSubmit {
                    saveSpeakerRename()
                }
            HStack {
                Spacer()
                Button("取消") { editingSpeakerID = nil }
                Button("保存") {
                    saveSpeakerRename()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 320)
    }

    // MARK: - Helpers

    private func syncFromRecord(initial: Bool) {
        loadedRecordID = record.id
        editingTitle = record.title
        notesDraft = record.userNotes
        if initial {
            selectedSpeakerFilter = nil
            onlyStarred = false
            transcriptFilterText = ""
            editingSegmentID = nil
            isAddingBookmark = false
            isNotesExpanded = !record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !record.bookmarks.isEmpty
            if let audioPath = record.audioFilePath, !playback.isPlaying {
                playback.loadIfNeeded(path: audioPath)
            }
        }
    }

    private func commitTitleIfNeeded() {
        guard loadedRecordID == record.id else { return }
        let trimmed = editingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            editingTitle = record.title
            return
        }
        if trimmed != record.title {
            viewModel.updateMeetingTitle(trimmed)
        }
    }

    private func commitNotesIfNeeded() {
        guard loadedRecordID == record.id else { return }
        if notesDraft != record.userNotes {
            viewModel.updateUserNotes(notesDraft)
        }
    }

    private func submitNewBookmark() {
        let timestamp = parseTimestamp(newBookmarkTimeText)
        let label = newBookmarkLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        viewModel.addBookmarkToSelectedMeeting(
            timestamp: timestamp,
            label: label.isEmpty ? "重点标记" : label
        )
        newBookmarkLabel = ""
        isAddingBookmark = false
    }

    private func parseTimestamp(_ raw: String) -> TimeInterval {
        let parts = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":")
            .compactMap { Double($0) }
        switch parts.count {
        case 1:
            return max(0, parts[0])
        case 2:
            return max(0, parts[0] * 60 + parts[1])
        case 3:
            return max(0, parts[0] * 3600 + parts[1] * 60 + parts[2])
        default:
            return playback.loadedFilePath == record.audioFilePath ? playback.currentTime : 0
        }
    }

    private func startEditingSegment(_ seg: TranscriptSegment) {
        editingSegmentID = seg.id
        editingSegmentText = seg.text
    }

    private func commitSegmentEdit(segmentID: UUID) {
        let trimmed = editingSegmentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            viewModel.updateSegmentText(segmentID: segmentID, newText: trimmed)
        }
        editingSegmentID = nil
    }

    private func saveSpeakerRename() {
        if let id = editingSpeakerID {
            viewModel.updateSpeakerAlias(speakerID: id, alias: speakerAliasDraft)
        }
        editingSpeakerID = nil
    }

    private func highlightedSegmentText(_ text: String, query: String) -> AttributedString {
        var attributed = AttributedString(text)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return attributed }

        var searchRange = attributed.startIndex..<attributed.endIndex
        while let matchRange = attributed[searchRange].range(
            of: trimmed,
            options: [.caseInsensitive, .diacriticInsensitive]
        ) {
            attributed[matchRange].backgroundColor = .yellow.opacity(0.42)
            attributed[matchRange].foregroundColor = .primary
            guard matchRange.upperBound < attributed.endIndex else { break }
            searchRange = matchRange.upperBound..<attributed.endIndex
        }
        return attributed
    }
}
