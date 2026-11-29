import Foundation
import CSQLite

public actor NoteStore {
    private let database: SQLiteDatabase

    public init(databaseURL: URL = AppPaths.databaseURL) throws {
        database = try SQLiteDatabase(url: databaseURL)
    }

    public func create(body: String, title: String? = nil, sourceURL: String? = nil) throws -> NoteRecord {
        try validateBody(body)
        let source = try validatedSource(sourceURL)
        let title = effectiveTitle(title, body: body)
        let now = Date()
        let id = UUID().uuidString
        return try database.transaction {
            try database.execute("INSERT INTO notes(id,title,body,source_url,created_at,updated_at,preview,search_key) VALUES(?,?,?,?,?,?,?,?)", [
                .text(id), .text(title), .text(body), .optional(source), .number(now.timeIntervalSince1970),
                .number(now.timeIntervalSince1970), .text(preview(body)), .text(searchKey(title: title, body: body, source: source, followUps: []))
            ])
            return try record(id: id)
        }
    }

    public func list(search: String = "", limit: Int = 200, offset: Int = 0) throws -> [NoteSummary] {
        let terms = normalized(search).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let conditions = terms.map { _ in "n.search_key LIKE ? ESCAPE '\\'" }.joined(separator: " AND ")
        let predicate = conditions.isEmpty ? "" : "WHERE \(conditions)"
        var values = terms.map { SQLValue.text("%\(escapedLike($0))%") }
        values.append(.integer(max(1, min(limit, 1000))))
        values.append(.integer(max(0, offset)))
        return try database.query("""
            SELECT n.id,n.title,n.preview,n.updated_at,
                (SELECT COUNT(*) FROM follow_ups f WHERE f.note_id=n.id)
            FROM notes n \(predicate) ORDER BY n.updated_at DESC,n.id LIMIT ? OFFSET ?
            """, values) { row in
                NoteSummary(id: sqlText(row, 0), title: sqlText(row, 1), preview: sqlText(row, 2),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 3)), followUpCount: Int(sqlite3_column_int64(row, 4)))
            }
    }

    public func record(id: String) throws -> NoteRecord {
        try database.readTransaction {
        guard let note = try database.query("SELECT id,title,body,source_url,created_at,updated_at FROM notes WHERE id=?", [.text(id)], map: { row in
            NoteRecord(id: sqlText(row, 0), title: sqlText(row, 1), body: sqlText(row, 2), sourceURL: sqlOptionalText(row, 3),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 4)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 5)), followUps: [])
        }).first else { throw NoteError.notFound }
        let followUps = try database.query("SELECT id,body,source_url,created_at FROM follow_ups WHERE note_id=? ORDER BY created_at,id", [.text(id)]) { row in
            FollowUp(id: sqlText(row, 0), body: sqlText(row, 1), sourceURL: sqlOptionalText(row, 2), createdAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 3)))
        }
        return NoteRecord(id: note.id, title: note.title, body: note.body, sourceURL: note.sourceURL,
            createdAt: note.createdAt, updatedAt: note.updatedAt, followUps: followUps)
        }
    }

    public func update(id: String, title: String, body: String, sourceURL: String?, expectedUpdatedAt: Date? = nil) throws -> NoteRecord {
        try validateBody(body)
        let source = try validatedSource(sourceURL)
        let title = effectiveTitle(title, body: body)
        return try database.transaction {
            let current = try record(id: id)
            if let expectedUpdatedAt, current.updatedAt != expectedUpdatedAt { throw NoteError.conflict }
            try database.execute("UPDATE notes SET title=?,body=?,source_url=?,updated_at=?,preview=?,search_key=? WHERE id=?", [
                .text(title), .text(body), .optional(source), .number(Date().timeIntervalSince1970), .text(preview(body)),
                .text(searchKey(title: title, body: body, source: source, followUps: current.followUps)), .text(id)
            ])
            return try record(id: id)
        }
    }

    public func append(id: String, body: String, sourceURL: String? = nil) throws -> NoteRecord {
        try validateBody(body)
        let source = try validatedSource(sourceURL)
        return try database.transaction {
            let current = try record(id: id)
            let followUp = FollowUp(id: UUID().uuidString, body: body, sourceURL: source, createdAt: Date())
            try database.execute("INSERT INTO follow_ups(id,note_id,body,source_url,created_at) VALUES(?,?,?,?,?)", [
                .text(followUp.id), .text(id), .text(body), .optional(source), .number(followUp.createdAt.timeIntervalSince1970)
            ])
            try database.execute("UPDATE notes SET updated_at=?,search_key=? WHERE id=?", [
                .number(followUp.createdAt.timeIntervalSince1970),
                .text(searchKey(title: current.title, body: current.body, source: current.sourceURL, followUps: current.followUps + [followUp])), .text(id)
            ])
            return try record(id: id)
        }
    }

    public func delete(id: String) throws {
        try database.transaction {
            _ = try record(id: id)
            try database.execute("DELETE FROM notes WHERE id=?", [.text(id)])
        }
    }

    private func validateBody(_ body: String) throws {
        guard body.utf8.count <= NoteError.maximumTextBytes else { throw NoteError.textTooLarge }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NoteError.emptyText }
    }

    private func validatedSource(_ value: String?) throws -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        guard value.utf8.count <= 8192,
              !value.contains(where: { $0.isWhitespace || $0.isNewline }),
              let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty, components.url != nil else { throw NoteError.invalidSourceURL }
        return value
    }

    private func effectiveTitle(_ explicit: String?, body: String) -> String {
        let title = explicit?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !title.isEmpty { return String(title.prefix(240)) }
        return String((body.split(whereSeparator: { $0.isNewline }).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?
            .trimmingCharacters(in: .whitespaces) ?? "问答记录").prefix(80))
    }

    private func preview(_ body: String) -> String {
        String(body.prefix(180)).replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
    }

    private func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased().replacingOccurrences(of: "\0", with: " ")
    }

    private func searchKey(title: String, body: String, source: String?, followUps: [FollowUp]) -> String {
        normalized(([title, body, source ?? ""] + followUps.flatMap { [$0.body, $0.sourceURL ?? ""] }).joined(separator: "\n"))
    }

    private func escapedLike(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }
}
