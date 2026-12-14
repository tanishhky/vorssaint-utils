// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Darwin
import Foundation
import SQLite3

/// Reads workspace basenames, parent links and per-step generation model
/// attribution from Google Antigravity's `conversation_summaries.db` and
/// `conversations/<id>.db` (`gen_metadata`) in read-only mode. Conversation
/// titles, message previews, prompts and full-text search tables are never queried.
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

    struct StepGeneration: Equatable {
        let model: String
        let reasoningTokens: Int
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

    private struct CachedStepGenerations {
        var key: CacheKey
        var maxRowIndex: Int
        var steps: [Int: StepGeneration]
    }

    private static let lock = NSLock()
    private static var cache: [String: CachedIndex] = [:]
    private static var sessionDatabasePaths: [String: String] = [:]
    private static var stepCache: [String: CachedStepGenerations] = [:]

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
        let conversationDB = dataDir
            .appending(path: "conversations/\(session).db", directoryHint: .notDirectory).path
        lock.withLock {
            if sessionDatabasePaths.count > 512 { sessionDatabasePaths.removeAll() }
            sessionDatabasePaths[session] = conversationDB
        }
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

    static func stepGeneration(session: String, stepIndex: Int) -> StepGeneration? {
        guard !session.isEmpty, stepIndex >= 0,
              let dbPath = conversationDatabasePath(for: session),
              let key = cacheKey(at: dbPath) else { return nil }

        let cached = lock.withLock { stepCache[dbPath] }
        if let cached, cached.key == key {
            return cached.steps[stepIndex]
        }

        if let cached, cached.key.identity == key.identity {
            guard let incremental = readStepGenerations(at: dbPath, afterRow: cached.maxRowIndex) else {
                return cached.steps[stepIndex]
            }
            if incremental.maxRow < cached.maxRowIndex {
                if let full = readStepGenerations(at: dbPath, afterRow: -1) {
                    let updated = CachedStepGenerations(key: key, maxRowIndex: full.maxRow, steps: full.steps)
                    lock.withLock {
                        if stepCache.count > 64 { stepCache.removeAll() }
                        stepCache[dbPath] = updated
                    }
                    return full.steps[stepIndex]
                }
                return cached.steps[stepIndex]
            }
            var merged = cached.steps
            for (step, gen) in incremental.steps {
                merged[step] = gen
            }
            let updated = CachedStepGenerations(key: key, maxRowIndex: max(cached.maxRowIndex, incremental.maxRow), steps: merged)
            lock.withLock {
                if stepCache.count > 64 { stepCache.removeAll() }
                stepCache[dbPath] = updated
            }
            return merged[stepIndex]
        }

        guard let full = readStepGenerations(at: dbPath, afterRow: -1) else { return nil }
        let updated = CachedStepGenerations(key: key, maxRowIndex: full.maxRow, steps: full.steps)
        lock.withLock {
            if stepCache.count > 64 { stepCache.removeAll() }
            stepCache[dbPath] = updated
        }
        return full.steps[stepIndex]
    }

    private static func conversationDatabasePath(for session: String) -> String? {
        if let known = lock.withLock({ sessionDatabasePaths[session] }) {
            return known
        }
        guard !session.contains("/"), !session.hasPrefix(".") else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        for root in [".gemini/antigravity-cli", ".gemini/antigravity", ".gemini/antigravity-ide"] {
            let candidate = home.appending(path: "\(root)/conversations/\(session).db", directoryHint: .notDirectory).path
            var info = stat()
            if stat(candidate, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG {
                lock.withLock {
                    if sessionDatabasePaths.count > 512 { sessionDatabasePaths.removeAll() }
                    sessionDatabasePaths[session] = candidate
                }
                return candidate
            }
        }
        return nil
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

    private static func readStepGenerations(at path: String, afterRow: Int) -> (maxRow: Int, steps: [Int: StepGeneration])? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else { return nil }
        sqlite3_busy_timeout(db, 1000)

        guard tableExists(db, name: "gen_metadata") else { return (-1, [:]) }

        var effectiveAfterRow = afterRow
        if effectiveAfterRow >= 0 {
            var maxStatement: OpaquePointer?
            defer { sqlite3_finalize(maxStatement) }
            if sqlite3_prepare_v2(db, "SELECT IFNULL(MAX(idx), -1) FROM gen_metadata", -1, &maxStatement, nil) == SQLITE_OK,
               let maxStatement, sqlite3_step(maxStatement) == SQLITE_ROW {
                let tableMax = Int(sqlite3_column_int64(maxStatement, 0))
                if tableMax == effectiveAfterRow {
                    return (tableMax, [:])
                }
                if tableMax < effectiveAfterRow {
                    return (tableMax, [:])
                }
            } else {
                effectiveAfterRow = -1
            }
        }

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = effectiveAfterRow >= 0
            ? "SELECT idx, data FROM gen_metadata WHERE idx > ? ORDER BY idx"
            : "SELECT idx, data FROM gen_metadata ORDER BY idx"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        if effectiveAfterRow >= 0 {
            sqlite3_bind_int64(statement, 1, sqlite3_int64(effectiveAfterRow))
        }

        var maxRow = effectiveAfterRow
        var steps: [Int: StepGeneration] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let rowIndex = Int(sqlite3_column_int64(statement, 0))
            maxRow = max(maxRow, rowIndex)
            let count = Int(sqlite3_column_bytes(statement, 1))
            guard count > 0, let rawPointer = sqlite3_column_blob(statement, 1) else { continue }
            let buffer = UnsafeBufferPointer(start: rawPointer.assumingMemoryBound(to: UInt8.self), count: count)
            guard let decoded = decodeGenMetadata(buffer) else { continue }
            for stepIndex in decoded.stepIndices {
                steps[stepIndex] = decoded.generation
            }
        }
        return (maxRow, steps)
    }

    static func decodeGenMetadata(_ data: Data) -> (stepIndices: [Int], generation: StepGeneration)? {
        data.withUnsafeBytes { raw in
            decodeGenMetadata(raw.bindMemory(to: UInt8.self))
        }
    }

    private static func decodeGenMetadata(_ bytes: UnsafeBufferPointer<UInt8>) -> (stepIndices: [Int], generation: StepGeneration)? {
        var stepIndices: [Int] = []
        var slug = ""
        var label = ""
        var enumInt: Int?
        var tokenEnumInt: Int?
        var reasoningTokens = 0

        var index = 0
        while index < bytes.count {
            guard let tag = readVarint(bytes, at: &index) else { break }
            let field = tag >> 3
            let wire = tag & 7
            guard field != 0 else { break }

            switch field {
            case 2 where wire == 0:
                guard let value = readVarint(bytes, at: &index) else { return nil }
                if value <= 10_000_000 { stepIndices.append(Int(value)) }

            case 2 where wire == 2:
                guard let range = readLengthDelimited(bytes, at: &index) else { return nil }
                var sub = range.lowerBound
                while sub < range.upperBound {
                    guard let value = readBoundedVarint(bytes, at: &sub, end: range.upperBound) else { break }
                    if value <= 10_000_000 { stepIndices.append(Int(value)) }
                }

            case 1 where wire == 2:
                guard let range = readLengthDelimited(bytes, at: &index) else { return nil }
                var sub = range.lowerBound
                while sub < range.upperBound {
                    guard let tag2 = readBoundedVarint(bytes, at: &sub, end: range.upperBound) else { break }
                    let f2 = tag2 >> 3
                    let w2 = tag2 & 7
                    guard f2 != 0 else { break }

                    switch (f2, w2) {
                    case (3, 0):
                        guard let value = readBoundedVarint(bytes, at: &sub, end: range.upperBound) else { sub = range.upperBound; break }
                        if value <= 100_000 { enumInt = Int(value) }
                    case (19, 2):
                        guard let strRange = readBoundedLengthDelimited(bytes, at: &sub, end: range.upperBound) else { sub = range.upperBound; break }
                        slug = String(decoding: bytes[strRange], as: UTF8.self)
                    case (21, 2):
                        guard let strRange = readBoundedLengthDelimited(bytes, at: &sub, end: range.upperBound) else { sub = range.upperBound; break }
                        label = String(decoding: bytes[strRange], as: UTF8.self)
                    case (4, 2):
                        guard let tokRange = readBoundedLengthDelimited(bytes, at: &sub, end: range.upperBound) else { sub = range.upperBound; break }
                        var tok = tokRange.lowerBound
                        while tok < tokRange.upperBound {
                            guard let tag3 = readBoundedVarint(bytes, at: &tok, end: tokRange.upperBound) else { break }
                            let f3 = tag3 >> 3
                            let w3 = tag3 & 7
                            guard f3 != 0 else { break }
                            if (f3, w3) == (1, 0), let val = readBoundedVarint(bytes, at: &tok, end: tokRange.upperBound) {
                                if val <= 100_000 { tokenEnumInt = Int(val) }
                            } else if (f3, w3) == (10, 0), let val = readBoundedVarint(bytes, at: &tok, end: tokRange.upperBound) {
                                reasoningTokens = Int(clamping: val)
                            } else if !skipBoundedField(bytes, wireType: w3, at: &tok, end: tokRange.upperBound) {
                                tok = tokRange.upperBound
                            }
                        }
                    default:
                        if !skipBoundedField(bytes, wireType: w2, at: &sub, end: range.upperBound) {
                            sub = range.upperBound
                        }
                    }
                }

            default:
                if !skipBoundedField(bytes, wireType: wire, at: &index, end: bytes.count) {
                    return nil
                }
            }
        }

        let resolved = resolveGenerationModel(slug: slug, label: label, modelEnum: enumInt ?? tokenEnumInt)
        guard !resolved.isEmpty, !stepIndices.isEmpty else { return nil }
        return (stepIndices, StepGeneration(model: AgentLogParser.native(resolved), reasoningTokens: max(0, reasoningTokens)))
    }

    static func resolveGenerationModel(slug: String, label: String, modelEnum: Int?) -> String {
        let s = slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let l = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if s == "gemini-flash-worker-agy" { return "gemini-4-hydrogen" }
        if s == "gemini-pro-orchestrator" { return "gemini-4-carbon" }
        if s.hasPrefix("gemini-pro-orchestrator-") {
            let planner = String(s.dropFirst("gemini-pro-orchestrator-".count))
            if !planner.isEmpty {
                if planner.hasPrefix("claude-") {
                    return stripModelModifiers(AgentPricing.normalized(planner))
                }
                return planner.hasPrefix("gemini-") ? stripModelModifiers(planner) : "gemini-4-\(planner)"
            }
        }
        if s == "gemini-3.8-flash-n" { return "gemini-3.8-flash" }

        if l.hasPrefix("gemini 4 hydrogen") { return "gemini-4-hydrogen" }
        if l == "orchestrator (carbon)" { return "gemini-4-carbon" }
        if l == "orchestrator (neon)" { return "gemini-4-neon" }
        if l == "orchestrator (argon)" { return "gemini-4-argon" }

        if !s.isEmpty {
            return stripModelModifiers(AgentPricing.normalized(s))
        }

        if !l.isEmpty {
            var cleanedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanedLabel.lowercased().hasSuffix(" (orchestrator)") {
                cleanedLabel = String(cleanedLabel.dropLast(" (orchestrator)".count))
            }
            let normalizedLabel = AntigravityReader.normalizeModel(cleanedLabel)
            if normalizedLabel.hasPrefix(AgentPricing.orchestratorPrefix) {
                return "gemini-4-" + normalizedLabel.dropFirst(AgentPricing.orchestratorPrefix.count)
            }
            return stripModelModifiers(normalizedLabel)
        }

        switch modelEnum {
        case 1667: return "gemini-4-carbon"
        case 1669, 1525: return "gemini-4-hydrogen"
        case 1418: return "gemini-4-argon"
        case 1318: return "gemini-3.8-flash"
        case 1026: return "claude-opus-4-6"
        default: return ""
        }
    }

    private static func stripModelModifiers(_ id: String) -> String {
        var clean = id
        if clean.hasPrefix("claude-") && clean.hasSuffix("-thinking") {
            clean = String(clean.dropLast("-thinking".count))
        }
        for effort in ["-minimal", "-low", "-medium", "-high", "-xhigh"] where clean.hasSuffix(effort) {
            clean = String(clean.dropLast(effort.count))
            break
        }
        return clean
    }

    private static func readVarint(_ bytes: UnsafeBufferPointer<UInt8>, at index: inout Int) -> UInt64? {
        readBoundedVarint(bytes, at: &index, end: bytes.count)
    }

    private static func readBoundedVarint(_ bytes: UnsafeBufferPointer<UInt8>, at index: inout Int, end: Int) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while index < end {
            let byte = UInt64(bytes[index])
            index += 1
            value |= (byte & 0x7F) << shift
            if (byte & 0x80) == 0 { return value }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }

    private static func readLengthDelimited(_ bytes: UnsafeBufferPointer<UInt8>, at index: inout Int) -> Range<Int>? {
        readBoundedLengthDelimited(bytes, at: &index, end: bytes.count)
    }

    private static func readBoundedLengthDelimited(_ bytes: UnsafeBufferPointer<UInt8>, at index: inout Int, end: Int) -> Range<Int>? {
        guard let length64 = readBoundedVarint(bytes, at: &index, end: end),
              length64 <= UInt64(max(0, end - index)) else { return nil }
        let start = index
        index += Int(length64)
        return start..<index
    }

    private static func skipBoundedField(_ bytes: UnsafeBufferPointer<UInt8>, wireType: UInt64, at index: inout Int, end: Int) -> Bool {
        switch wireType {
        case 0: return readBoundedVarint(bytes, at: &index, end: end) != nil
        case 1:
            guard end - index >= 8 else { return false }
            index += 8
            return true
        case 2: return readBoundedLengthDelimited(bytes, at: &index, end: end) != nil
        case 5:
            guard end - index >= 4 else { return false }
            index += 4
            return true
        default: return false
        }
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
