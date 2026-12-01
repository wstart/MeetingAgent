import Foundation
import SQLite3

public struct MeetingSearchHit: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let title: String
    public let createdAt: Date
    public let snippet: String

    public init(id: UUID, title: String, createdAt: Date, snippet: String) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.snippet = snippet
    }
}

public enum MeetingStoreError: Error, LocalizedError {
    case openDatabaseFailed(String)
    case executeFailed(String)
    case prepareFailed(String)
    case encodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openDatabaseFailed(let msg): return "无法打开本地会议数据库：\(msg)"
        case .executeFailed(let msg): return "数据库写入失败：\(msg)"
        case .prepareFailed(let msg): return "数据库查询准备失败：\(msg)"
        case .encodingFailed(let msg): return "会议数据序列化失败：\(msg)"
        }
    }
}

/// 纯原生 SQLite3 + FTS5 会议知识库存储层（零第三方依赖）
public actor MeetingStore {
    nonisolated(unsafe) private var db: OpaquePointer?
    private let databaseURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(databaseURL: URL? = nil) throws {
        let resolvedURL: URL
        if let databaseURL {
            resolvedURL = databaseURL
        } else {
            let dir = AppSettings.appSupportDirectory()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            resolvedURL = dir.appendingPathComponent("meetings.sqlite")
        }
        self.databaseURL = resolvedURL

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(resolvedURL.path, &handle, flags, nil) != SQLITE_OK {
            let errMsg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw MeetingStoreError.openDatabaseFailed(errMsg)
        }
        self.db = handle

        let didMigrateColumns = try Self.bootstrapSchema(db: handle)
        if didMigrateColumns {
            Self.backfillIndexedColumns(db: handle, decoder: dec)
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    @discardableResult
    private static func bootstrapSchema(db: OpaquePointer?) throws -> Bool {
        let sql = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS meetings (
            id TEXT PRIMARY KEY NOT NULL,
            title TEXT NOT NULL,
            created_at REAL NOT NULL,
            duration REAL NOT NULL,
            payload_json TEXT NOT NULL,
            summary_text TEXT NOT NULL DEFAULT '',
            transcript_text TEXT NOT NULL DEFAULT '',
            user_notes TEXT NOT NULL DEFAULT ''
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS meetings_fts USING fts5(
            meeting_id UNINDEXED,
            title,
            summary,
            transcript,
            tokenize = 'unicode61'
        );
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? "schema error"
            sqlite3_free(errMsg)
            throw MeetingStoreError.executeFailed(message)
        }

        // 检查已有数据库的 meetings 表列信息，安全幂等补齐新增索引列
        let existingColumns = Self.tableColumnNames(db: db, table: "meetings")
        let requiredMigrations: [(column: String, ddl: String)] = [
            ("summary_text", "ALTER TABLE meetings ADD COLUMN summary_text TEXT NOT NULL DEFAULT '';"),
            ("transcript_text", "ALTER TABLE meetings ADD COLUMN transcript_text TEXT NOT NULL DEFAULT '';"),
            ("user_notes", "ALTER TABLE meetings ADD COLUMN user_notes TEXT NOT NULL DEFAULT '';")
        ]

        var addedAnyColumn = false
        for migration in requiredMigrations where !existingColumns.contains(migration.column) {
            var alterErr: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, migration.ddl, nil, nil, &alterErr)
            if rc != SQLITE_OK {
                let message = alterErr.map { String(cString: $0) } ?? ""
                sqlite3_free(alterErr)
                // 幂等容错：若并发或重复迁移报 duplicate column name 则安全忽略
                if !message.lowercased().contains("duplicate column") {
                    throw MeetingStoreError.executeFailed(message)
                }
            } else {
                addedAnyColumn = true
            }
        }
        return addedAnyColumn
    }

    private static func tableColumnNames(db: OpaquePointer?, table: String) -> Set<String> {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        var names = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cName = sqlite3_column_text(stmt, 1) {
                names.insert(String(cString: cName))
            }
        }
        return names
    }

    private static func backfillIndexedColumns(db: OpaquePointer?, decoder: JSONDecoder) {
        guard let db else { return }
        var selectStmt: OpaquePointer?
        defer { sqlite3_finalize(selectStmt) }
        guard sqlite3_prepare_v2(db, "SELECT id, payload_json FROM meetings;", -1, &selectStmt, nil) == SQLITE_OK else {
            return
        }

        var rows: [(id: String, json: String)] = []
        while sqlite3_step(selectStmt) == SQLITE_ROW {
            guard let cID = sqlite3_column_text(selectStmt, 0),
                  let cJSON = sqlite3_column_text(selectStmt, 1) else {
                continue
            }
            rows.append((String(cString: cID), String(cString: cJSON)))
        }
        guard !rows.isEmpty else { return }

        let updateSQL = """
        UPDATE meetings
        SET summary_text = ?, transcript_text = ?, user_notes = ?
        WHERE id = ?;
        """
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for row in rows {
            guard let data = row.json.data(using: .utf8),
                  let record = try? decoder.decode(MeetingRecord.self, from: data) else {
                continue
            }
            var updStmt: OpaquePointer?
            defer { sqlite3_finalize(updStmt) }
            if sqlite3_prepare_v2(db, updateSQL, -1, &updStmt, nil) == SQLITE_OK {
                let summaryText = Self.summaryColumnText(for: record)
                let transcriptText = record.plainTranscriptText
                sqlite3_bind_text(updStmt, 1, summaryText, -1, transient)
                sqlite3_bind_text(updStmt, 2, transcriptText, -1, transient)
                sqlite3_bind_text(updStmt, 3, record.userNotes, -1, transient)
                sqlite3_bind_text(updStmt, 4, row.id, -1, transient)
                sqlite3_step(updStmt)
            }
        }
    }

    private static func summaryColumnText(for record: MeetingRecord) -> String {
        let parts: [String] = [
            record.minutes?.oneLineSummary ?? "",
            (record.minutes?.decisions.map(\.summary) ?? []).joined(separator: " "),
            (record.minutes?.actionItems.map { "\($0.owner) \($0.title)" } ?? []).joined(separator: " ")
        ]
        return parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    public func save(_ record: MeetingRecord) throws {
        guard let db else { throw MeetingStoreError.openDatabaseFailed("数据库已关闭") }
        guard let data = try? encoder.encode(record),
              let jsonString = String(data: data, encoding: .utf8) else {
            throw MeetingStoreError.encodingFailed(record.id.uuidString)
        }

        let summaryText = Self.summaryColumnText(for: record)
        let transcriptText = record.plainTranscriptText
        let userNotes = record.userNotes

        let upsertSQL = """
        INSERT INTO meetings (
            id, title, created_at, duration, payload_json,
            summary_text, transcript_text, user_notes
        )
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            title = excluded.title,
            created_at = excluded.created_at,
            duration = excluded.duration,
            payload_json = excluded.payload_json,
            summary_text = excluded.summary_text,
            transcript_text = excluded.transcript_text,
            user_notes = excluded.user_notes;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, upsertSQL, -1, &stmt, nil) == SQLITE_OK else {
            throw MeetingStoreError.prepareFailed(lastErrorMessage())
        }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, record.id.uuidString, -1, transient)
        sqlite3_bind_text(stmt, 2, record.title, -1, transient)
        sqlite3_bind_double(stmt, 3, record.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 4, record.duration)
        sqlite3_bind_text(stmt, 5, jsonString, -1, transient)
        sqlite3_bind_text(stmt, 6, summaryText, -1, transient)
        sqlite3_bind_text(stmt, 7, transcriptText, -1, transient)
        sqlite3_bind_text(stmt, 8, userNotes, -1, transient)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw MeetingStoreError.executeFailed(lastErrorMessage())
        }

        try rebuildFTSIndex(for: record)
    }

    public func fetchAll() throws -> [MeetingRecord] {
        guard let db else { throw MeetingStoreError.openDatabaseFailed("数据库已关闭") }
        let sql = "SELECT payload_json FROM meetings ORDER BY created_at DESC;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MeetingStoreError.prepareFailed(lastErrorMessage())
        }

        var results: [MeetingRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 0) {
                let json = String(cString: cStr)
                if let data = json.data(using: .utf8),
                   let record = try? decoder.decode(MeetingRecord.self, from: data) {
                    results.append(record)
                }
            }
        }
        return results
    }

    public func fetch(id: UUID) throws -> MeetingRecord? {
        guard let db else { throw MeetingStoreError.openDatabaseFailed("数据库已关闭") }
        let sql = "SELECT payload_json FROM meetings WHERE id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MeetingStoreError.prepareFailed(lastErrorMessage())
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient)

        if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
            let json = String(cString: cStr)
            if let data = json.data(using: .utf8) {
                return try? decoder.decode(MeetingRecord.self, from: data)
            }
        }
        return nil
    }

    public func delete(id: UUID) throws {
        guard let db else { throw MeetingStoreError.openDatabaseFailed("数据库已关闭") }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        for sql in [
            "DELETE FROM meetings WHERE id = ?;",
            "DELETE FROM meetings_fts WHERE meeting_id = ?;"
        ] {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw MeetingStoreError.prepareFailed(lastErrorMessage())
            }
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw MeetingStoreError.executeFailed(lastErrorMessage())
            }
        }
    }

    /// 跨会议检索：优先使用 FTS5 匹配；对中文子串检索（无空格分词）自动回退到 LIKE 模糊扫描保证高召回率。
    public func search(query: String, limit: Int = 8) throws -> [MeetingSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let ftsHits = (try? searchFTS(query: trimmed, limit: limit)) ?? []
        if !ftsHits.isEmpty {
            return ftsHits
        }
        return try searchSubstringFallback(query: trimmed, limit: limit)
    }

    private func searchFTS(query: String, limit: Int) throws -> [MeetingSearchHit] {
        guard let db else { throw MeetingStoreError.openDatabaseFailed("数据库已关闭") }
        let tokens = query
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .map { "\"" + $0.replacingOccurrences(of: "\"", with: "") + "\"*" }
        guard !tokens.isEmpty else { return [] }
        let ftsQuery = tokens.joined(separator: " OR ")

        let sql = """
        SELECT m.id, m.title, m.created_at,
               snippet(meetings_fts, 3, '【', '】', '…', 20)
        FROM meetings_fts
        JOIN meetings m ON m.id = meetings_fts.meeting_id
        WHERE meetings_fts MATCH ?
        ORDER BY bm25(meetings_fts)
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MeetingStoreError.prepareFailed(lastErrorMessage())
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, ftsQuery, -1, transient)
        sqlite3_bind_int(stmt, 2, Int32(limit))

        var hits: [MeetingSearchHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }),
                  let uuid = UUID(uuidString: idStr),
                  let title = sqlite3_column_text(stmt, 1).map({ String(cString: $0) }) else {
                continue
            }
            let ts = sqlite3_column_double(stmt, 2)
            let snippet = sqlite3_column_text(stmt, 3).map({ String(cString: $0) }) ?? ""
            hits.append(MeetingSearchHit(
                id: uuid,
                title: title,
                createdAt: Date(timeIntervalSince1970: ts),
                snippet: snippet
            ))
        }
        return hits
    }

    private func searchSubstringFallback(query: String, limit: Int) throws -> [MeetingSearchHit] {
        guard let db else { throw MeetingStoreError.openDatabaseFailed("数据库已关闭") }

        let escaped = query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        let likePattern = "%\(escaped)%"

        let sql = """
        SELECT payload_json FROM meetings
        WHERE title LIKE ? ESCAPE '\\'
           OR summary_text LIKE ? ESCAPE '\\'
           OR transcript_text LIKE ? ESCAPE '\\'
           OR user_notes LIKE ? ESCAPE '\\'
        ORDER BY created_at DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MeetingStoreError.prepareFailed(lastErrorMessage())
        }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, likePattern, -1, transient)
        sqlite3_bind_text(stmt, 2, likePattern, -1, transient)
        sqlite3_bind_text(stmt, 3, likePattern, -1, transient)
        sqlite3_bind_text(stmt, 4, likePattern, -1, transient)
        sqlite3_bind_int(stmt, 5, Int32(max(1, limit)))

        var hits: [MeetingSearchHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
            let json = String(cString: cStr)
            guard let data = json.data(using: .utf8),
                  let record = try? decoder.decode(MeetingRecord.self, from: data) else {
                continue
            }

            let summary = Self.summaryColumnText(for: record)
            let transcript = record.plainTranscriptText
            let notes = record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            let haystack = [record.title, summary, notes, transcript]
                .filter { !$0.isEmpty }
                .joined(separator: "\n")

            let snippet: String
            if let range = haystack.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
                let sliceStart = haystack.index(range.lowerBound, offsetBy: -40, limitedBy: haystack.startIndex) ?? haystack.startIndex
                let sliceEnd = haystack.index(range.upperBound, offsetBy: 100, limitedBy: haystack.endIndex) ?? haystack.endIndex
                snippet = String(haystack[sliceStart..<sliceEnd]).replacingOccurrences(of: "\n", with: " ")
            } else {
                snippet = String(haystack.prefix(120)).replacingOccurrences(of: "\n", with: " ")
            }

            hits.append(MeetingSearchHit(
                id: record.id,
                title: record.title,
                createdAt: record.createdAt,
                snippet: snippet
            ))
        }
        return hits
    }

    private func rebuildFTSIndex(for record: MeetingRecord) throws {
        guard let db else { return }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        var delStmt: OpaquePointer?
        defer { sqlite3_finalize(delStmt) }
        if sqlite3_prepare_v2(db, "DELETE FROM meetings_fts WHERE meeting_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(delStmt, 1, record.id.uuidString, -1, transient)
            sqlite3_step(delStmt)
        }

        let summaryParts: [String] = [
            Self.summaryColumnText(for: record),
            record.userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        ].filter { !$0.isEmpty }
        let summaryText = summaryParts.joined(separator: "\n")

        var insStmt: OpaquePointer?
        defer { sqlite3_finalize(insStmt) }
        let insSQL = "INSERT INTO meetings_fts (meeting_id, title, summary, transcript) VALUES (?, ?, ?, ?);"
        guard sqlite3_prepare_v2(db, insSQL, -1, &insStmt, nil) == SQLITE_OK else {
            throw MeetingStoreError.prepareFailed(lastErrorMessage())
        }
        sqlite3_bind_text(insStmt, 1, record.id.uuidString, -1, transient)
        sqlite3_bind_text(insStmt, 2, record.title, -1, transient)
        sqlite3_bind_text(insStmt, 3, summaryText, -1, transient)
        sqlite3_bind_text(insStmt, 4, record.plainTranscriptText, -1, transient)
        guard sqlite3_step(insStmt) == SQLITE_DONE else {
            throw MeetingStoreError.executeFailed(lastErrorMessage())
        }
    }

    private func lastErrorMessage() -> String {
        guard let db else { return "unknown sqlite error" }
        return String(cString: sqlite3_errmsg(db))
    }
}
