// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Darwin
import Foundation
import SQLite3

/// Reads workspace basenames and parent links from Google Antigravity's
/// `conversation_summaries.db` in read-only mode. Conversation titles, message
/// previews and full-text search tables are never queried.
enum AgentAntigravityIndex {
    struct Entry: Equatable {
        var project: String
        var parentID: String
    }

    struct TranscriptInfo: Equatable {
        let session: String
        let project: String
        let parentPath: String?
    }

    private struct CacheKey: Equatable {
        let identity: UInt64
        let modified: Date
        let size: UInt64
        let walModified: Date
        let walSize: UInt64
    }

    private struct CachedIndex {
        let key: CacheKey
        let entries: [String: Entry]
    }

    private static let lock = NSLock()
    private static var cache: [String: CachedIndex] = [:]

    /// Extracts `<conversation-id>` and optional `conversation_summaries.db` metadata
    /// from `<dataDir>/brain/<conversation-id>/.system_generated/logs/transcript.jsonl`.
    static func transcriptInfo(for path: String) -> TranscriptInfo? {
        let file = URL(fileURLWithPath: path, isDirectory: false)
        guard file.lastPathComponent == "transcript.jsonl" else { return nil }
        let logs = file.deletingLastPathComponent()
        guard logs.lastPathComponent == "logs" else { return nil }
        let generated = logs.deletingLastPathComponent()
        guard generated.lastPathComponent == ".system_generated" else { return nil }
        let conversation = generated.deletingLastPathComponent()
        let session = AgentLogParser.native(conversation.lastPathComponent)
        guard !session.isEmpty, !session.hasPrefix(".") else { return nil }
        let brain = conversation.deletingLastPathComponent()
        let dataDir = brain.deletingLastPathComponent()
        let dbPath = dataDir.appending(path: "conversation_summaries.db", directoryHint: .notDirectory).path
        let entries = index(at: dbPath)
        guard let entry = entries[session] else {
            return TranscriptInfo(session: session, project: "", parentPath: nil)
        }
        let parentPath: String?
        if !entry.parentID.isEmpty, entry.parentID != session, !entry.parentID.hasPrefix("."), !entry.parentID.contains("/") {
            parentPath = brain.appending(path: entry.parentID, directoryHint: .isDirectory)
                .appending(path: ".system_generated/logs/transcript.jsonl", directoryHint: .notDirectory).path
        } else {
            parentPath = nil
        }
        return TranscriptInfo(session: session, project: entry.project, parentPath: parentPath)
    }

    static func index(at databasePath: String) -> [String: Entry] {
        guard let key = cacheKey(at: databasePath) else {
            lock.withLock { cache[databasePath] = nil }
            return [:]
        }
        if let cached = lock.withLock({ cache[databasePath] }), cached.key == key {
            return cached.entries
        }
        let entries = readDatabase(at: databasePath)
        lock.withLock {
            if cache.count > 32 { cache.removeAll() }
            cache[databasePath] = CachedIndex(key: key, entries: entries)
        }
        return entries
    }

    static func projectName(fromWorkspaceURIs jsonText: String) -> String {
        guard !jsonText.isEmpty,
              let data = jsonText.data(using: .utf8),
              let uris = (try? JSONSerialization.jsonObject(with: data)) as? [String] else { return "" }
        let paths = uris.compactMap { raw -> String? in
            if raw.hasPrefix("file://"), let url = URL(string: raw), !url.path.isEmpty {
                return url.path
            }
            return raw.hasPrefix("/") ? raw : nil
        }
        guard !paths.isEmpty else { return "" }
        let preferred = paths.first { !isTemporaryPath($0) } ?? paths[0]
        return AgentLogParser.projectName(preferred)
    }

    private static func isTemporaryPath(_ path: String) -> Bool {
        path == "/tmp" || path.hasPrefix("/tmp/")
            || path == "/private/tmp" || path.hasPrefix("/private/tmp/")
            || path.hasPrefix("/var/folders/") || path.hasPrefix("/private/var/folders/")
    }

    private static func cacheKey(at path: String) -> CacheKey? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        var wal = stat()
        let hasWAL = stat(path + "-wal", &wal) == 0 && (wal.st_mode & S_IFMT) == S_IFREG
        return CacheKey(
            identity: UInt64(info.st_ino),
            modified: timestamp(info.st_mtimespec),
            size: UInt64(max(0, info.st_size)),
            walModified: hasWAL ? timestamp(wal.st_mtimespec) : .distantPast,
            walSize: hasWAL ? UInt64(max(0, wal.st_size)) : 0
        )
    }

    private static func timestamp(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }

    private static func readDatabase(at path: String) -> [String: Entry] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else { return [:] }
        sqlite3_busy_timeout(db, 1000)

        var entries: [String: Entry] = [:]
        if tableExists(db, name: "conversation_summaries") {
            let hasWorkspace = columnExists(db, table: "conversation_summaries", column: "workspace_uris")
            let hasParent = columnExists(db, table: "conversation_summaries", column: "parent_conversation_id")
            let wsSelect = hasWorkspace ? "workspace_uris" : "''"
            let parentSelect = hasParent ? "parent_conversation_id" : "''"
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = "SELECT conversation_id, \(wsSelect), \(parentSelect) FROM conversation_summaries"
            if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement {
                while sqlite3_step(statement) == SQLITE_ROW {
                    let cid = AgentLogParser.native(columnString(statement, index: 0))
                    guard !cid.isEmpty else { continue }
                    let workspaceJSON = columnString(statement, index: 1)
                    let parentID = AgentLogParser.native(columnString(statement, index: 2))
                    entries[cid] = Entry(project: projectName(fromWorkspaceURIs: workspaceJSON), parentID: parentID)
                }
            }
        }

        if tableExists(db, name: "conversation_parents") {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = "SELECT conversation_id, parent_id FROM conversation_parents"
            if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement {
                while sqlite3_step(statement) == SQLITE_ROW {
                    let cid = AgentLogParser.native(columnString(statement, index: 0))
                    let parentID = AgentLogParser.native(columnString(statement, index: 1))
                    guard !cid.isEmpty, !parentID.isEmpty else { continue }
                    var current = entries[cid] ?? Entry(project: "", parentID: "")
                    current.parentID = parentID
                    entries[cid] = current
                }
            }
        }
        return entries
    }

    private static func tableExists(_ db: OpaquePointer, name: String) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", -1, &statement, nil) == SQLITE_OK,
              let statement else { return false }
        name.withCString { pointer in
            _ = sqlite3_bind_text(statement, 1, pointer, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private static func columnExists(_ db: OpaquePointer, table: String, column: String) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM pragma_table_info('\(table)') WHERE name = ?", -1, &statement, nil) == SQLITE_OK,
              let statement else { return false }
        column.withCString { pointer in
            _ = sqlite3_bind_text(statement, 1, pointer, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private static func columnString(_ statement: OpaquePointer, index: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: pointer)
    }
}
