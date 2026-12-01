import EventKit
import Foundation

public enum AgentToolError: Error, LocalizedError {
    case reminderAccessDenied
    case calendarAccessDenied
    case noDefaultCalendar

    public var errorDescription: String? {
        switch self {
        case .reminderAccessDenied:
            return "未获得「提醒事项」权限，请在系统设置 → 隐私与安全性 → 提醒事项中授权"
        case .calendarAccessDenied:
            return "未获得「日历」权限，请在系统设置 → 隐私与安全性 → 日历中授权"
        case .noDefaultCalendar:
            return "未找到默认日历或提醒事项列表"
        }
    }
}

/// 原生 macOS 工具执行层：统一以「人机确认后执行」的方式写入系统提醒事项、日历和本地 Markdown 目录
public actor NativeAgentToolExecutor {
    private let eventStore = EKEventStore()
    private let exporter = MarkdownExporter()

    public init() {}

    public func execute(
        proposal: AgentToolProposal,
        record: MeetingRecord,
        settings: AppSettings
    ) async throws -> String {
        switch proposal.kind {
        case .createReminder:
            return try await createReminder(
                title: proposal.title,
                notes: proposal.detail,
                dueDateISO: proposal.dueDateISO
            )
        case .createCalendarEvent:
            return try await createCalendarEvent(
                title: proposal.title,
                notes: proposal.detail,
                startDateISO: proposal.dueDateISO
            )
        case .exportMarkdown:
            let dir = URL(fileURLWithPath: settings.defaultExportDirectory, isDirectory: true)
            let result = try exporter.export(
                record: record,
                toDirectory: dir,
                options: MarkdownExportOptions(settings: settings)
            )
            return "已导出 Markdown：\(result.fileURL.path)"
        }
    }

    public func createReminder(title: String, notes: String, dueDateISO: String?) async throws -> String {
        let granted = try await eventStore.requestFullAccessToReminders()
        guard granted else { throw AgentToolError.reminderAccessDenied }

        guard let calendar = eventStore.defaultCalendarForNewReminders() else {
            throw AgentToolError.noDefaultCalendar
        }

        let reminder = EKReminder(eventStore: eventStore)
        reminder.title = title
        reminder.notes = notes.isEmpty ? "由 MeetingAgent 离线生成" : notes
        reminder.calendar = calendar

        if let due = parseFlexibleDate(dueDateISO) {
            reminder.dueDateComponents = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute],
                from: due
            )
        }

        try eventStore.save(reminder, commit: true)
        return "已写入「提醒事项」：\(title)"
    }

    public func createCalendarEvent(title: String, notes: String, startDateISO: String?) async throws -> String {
        let granted = try await eventStore.requestFullAccessToEvents()
        guard granted else { throw AgentToolError.calendarAccessDenied }

        guard let calendar = eventStore.defaultCalendarForNewEvents else {
            throw AgentToolError.noDefaultCalendar
        }

        let startDate = parseFlexibleDate(startDateISO) ?? Date().addingTimeInterval(3600)
        let event = EKEvent(eventStore: eventStore)
        event.title = title
        event.notes = notes.isEmpty ? "由 MeetingAgent 离线生成" : notes
        event.startDate = startDate
        event.endDate = startDate.addingTimeInterval(3600)
        event.calendar = calendar

        try eventStore.save(event, span: .thisEvent, commit: true)
        return "已写入「日历」：\(title)"
    }

    private func parseFlexibleDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: raw) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: raw) { return d }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            df.dateFormat = fmt
            if let d = df.date(from: raw) { return d }
        }
        return nil
    }
}
