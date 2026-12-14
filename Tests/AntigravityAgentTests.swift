// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation
import SQLite3

enum AntigravityAgentTests {
    static func run(_ suite: TestSuite) {
        serverParsing(suite)
        mockCLIRun(suite)
        sqliteIndex(suite)
        readerAndSubagents(suite)
        orchestratorStepModels(suite)
        geminiPricing(suite)
        poolLimitFocus(suite)
    }

    private static func serverParsing(_ suite: TestSuite) {
        suite.expect(AgentAntigravityServer.appIdentifiers.contains("com.google.antigravity-ide"),
                     "Antigravity IDE's bundle id (com.google.antigravity-ide) is looked up for the agent mark")
        let v1525 = AgentAntigravityServer.parseVersion("1.5.25")
        let v1111 = AgentAntigravityServer.parseVersion("agy 1.1.11 (abc)")
        suite.expect(v1525?.0 == 1 && v1525?.1 == 5 && v1525?.2 == 25
                        && v1111?.0 == 1 && v1111?.1 == 1 && v1111?.2 == 11
                        && !AgentAntigravityServer.isSupportedVersion((1, 1, 10))
                        && AgentAntigravityServer.isSupportedVersion((1, 1, 11)),
                     "agy version parsing gates /usage support at 1.1.11")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureReset = ISO8601DateFormatter().string(from: now.addingTimeInterval(3600))
        let pastReset = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
        let payload = """
        {
          "status": "SUCCESS",
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.75, "reset_time": "\(futureReset)"},
                    {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.4, "reset_time": "\(futureReset)"},
                    {"id": "expired", "window": "5h", "remaining_fraction": 0.5, "reset_time": "\(pastReset)"}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-5h", "window": "5h", "remaining_fraction": 0.2, "reset_time": "\(futureReset)"},
                    {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.9, "reset_time": "\(futureReset)"}
                  ]
                }
              ]
            }
          }
        }
        """
        switch AgentAntigravityServer.parseUsage(Data(payload.utf8), now: now) {
        case .failure(let error):
            suite.expect(false, "valid Antigravity /usage JSON parses: \(error)")
        case .success(let limits):
            suite.expect(limits.provider == .antigravity && limits.source == .account
                            && limits.windows.count == 4,
                         "multi-pool Antigravity /usage JSON keeps both Gemini and Claude/GPT windows and drops expired buckets")
            let gemini5h = limits.windows.first { $0.id == "antigravity.gemini-5h" }
            let claude5h = limits.windows.first { $0.id == "antigravity.3p-5h" }
            let geminiWeek = limits.windows.first { $0.id == "antigravity.gemini-weekly" }
            suite.expect(gemini5h?.scope == "Gemini" && gemini5h?.kind == .session && gemini5h?.minutes == 300
                            && abs((gemini5h?.usedPercent ?? -1) - 25) < 0.001
                            && claude5h?.scope == "Claude/GPT" && abs((claude5h?.usedPercent ?? -1) - 80) < 0.001
                            && geminiWeek?.kind == .weekly && geminiWeek?.minutes == 10_080,
                         "Antigravity buckets map remaining_fraction, scopes and window durations")
        }

        let signedOut = #"{"status":"ERROR","error":"User is unauthenticated. Please sign in."}"#
        if case .failure(.needsSignIn) = AgentAntigravityServer.parseUsage(Data(signedOut.utf8), now: now) {
            suite.expect(true, "unauthenticated /usage error maps to needsSignIn")
        } else {
            suite.expect(false, "unauthenticated /usage error maps to needsSignIn")
        }

        let malformed = Data("not-json".utf8)
        if case .failure(.unreachable) = AgentAntigravityServer.parseUsage(malformed, now: now) {
            suite.expect(true, "malformed /usage output without sign-in text maps to unreachable")
        } else {
            suite.expect(false, "malformed /usage output maps to unreachable")
        }

        let hugeWindow = AgentAntigravityServer.parseWindow("999999999999999999d", id: "huge")
        suite.expect(hugeWindow.kind == .other && hugeWindow.minutes == nil,
                     "oversized window durations guard against integer overflow")
    }

    private static func mockCLIRun(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vorss-agy-cli-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { suite.expect(false, "creates temp folder for mock agy binary: \(error)"); return }

        let oldScript = folder.appending(path: "agy-old")
        let oldBody = "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then\n  echo \"1.1.10\"\n  exit 0\nfi\nexit 1\n"
        try? Data(oldBody.utf8).write(to: oldScript)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: oldScript.path)

        let oldResult = AgentAntigravityServer.Request().run(oldScript, environment: [:], timeout: 5)
        if case .failure(.outdated) = oldResult {
            suite.expect(true, "CLI older than 1.1.11 stops before running /usage and reports outdated")
        } else {
            suite.expect(false, "CLI older than 1.1.11 reports outdated, got \(oldResult)")
        }

        let future = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let goodScript = folder.appending(path: "agy-good")
        let goodBody = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
          echo "agy 1.5.25"
          exit 0
        fi
        if [ "$(pwd)" != "/" ]; then
          echo '{"status":"ERROR","error":"wrong cwd"}'
          exit 1
        fi
        cat <<'EOF'
        {"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.9,"reset_time":"\(future)"}]}]}}}
        EOF
        """
        try? Data(goodBody.utf8).write(to: goodScript)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: goodScript.path)

        let goodResult = AgentAntigravityServer.Request().run(goodScript, environment: [:], timeout: 5)
        if case .success(let limits) = goodResult {
            suite.expect(limits.windows.count == 1 && abs(limits.windows[0].usedPercent - 10) < 0.001,
                         "mock agy >= 1.1.11 executes from root working directory and returns parsed limits")
        } else {
            suite.expect(false, "mock agy >= 1.1.11 succeeds, got \(goodResult)")
        }
    }

    private static func sqliteIndex(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vorss-agy-idx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let dataDir = folder.appending(path: "antigravity-cli", directoryHint: .isDirectory)
        let brain = dataDir.appending(path: "brain", directoryHint: .isDirectory)
        let parentLog = brain.appending(path: "11111111-1111-1111-1111-111111111111/.system_generated/logs/transcript.jsonl")
        let childLog = brain.appending(path: "22222222-2222-2222-2222-222222222222/.system_generated/logs/transcript.jsonl")
        do {
            try FileManager.default.createDirectory(at: parentLog.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: childLog.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            suite.expect(false, "creates brain test dirs: \(error)")
            return
        }

        let dbPath = dataDir.appending(path: "conversation_summaries.db").path
        var db: OpaquePointer?
        guard sqlite3_open(dbPath, &db) == SQLITE_OK, let db else {
            suite.expect(false, "opens test conversation_summaries.db")
            return
        }
        defer { sqlite3_close(db) }
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uris TEXT, parent_conversation_id TEXT);
        CREATE TABLE conversation_parents (conversation_id TEXT PRIMARY KEY, parent_id TEXT);
        INSERT INTO conversation_summaries VALUES ('11111111-1111-1111-1111-111111111111', '["file:///tmp/scratch","file:///Users/demo/project-alpha"]', '');
        INSERT INTO conversation_summaries VALUES ('22222222-2222-2222-2222-222222222222', '["file:///Users/demo/project-alpha"]', '');
        INSERT INTO conversation_parents VALUES ('22222222-2222-2222-2222-222222222222', '11111111-1111-1111-1111-111111111111');
        """
        suite.expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "populates WAL SQLite test fixtures")

        let parentInfo = AgentAntigravityIndex.transcriptInfo(for: parentLog.path)
        let childInfo = AgentAntigravityIndex.transcriptInfo(for: childLog.path)
        suite.expect(parentInfo?.session == "11111111-1111-1111-1111-111111111111"
                        && parentInfo?.project == "project-alpha"
                        && parentInfo?.parentPath == nil,
                     "SQLite reader skips temporary paths when a real workspace exists")
        suite.expect(childInfo?.parentPath == parentLog.path && childInfo?.project == "project-alpha",
                     "SQLite reader resolves subagent parent from conversation_parents")

        let aliasBrain = folder.appending(path: "custom-alias-brain")
        if (try? FileManager.default.createSymbolicLink(at: aliasBrain, withDestinationURL: brain)) != nil {
            let aliasedParent = aliasBrain.appending(path: "11111111-1111-1111-1111-111111111111/.system_generated/logs/transcript.jsonl")
            let resolved = AgentAntigravityIndex.transcriptInfo(for: aliasedParent.path)
            suite.expect(resolved?.session == "11111111-1111-1111-1111-111111111111",
                         "transcriptInfo works through custom-named brain roots")
        }
    }

    private static func readerAndSubagents(_ suite: TestSuite) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var parentState = AgentLogState()
        let parentPath = "/tmp/ag/brain/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa/.system_generated/logs/transcript.jsonl"
        let childPath = "/tmp/ag/brain/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb/.system_generated/logs/transcript.jsonl"
        AntigravityReader.adopt(path: parentPath, into: &parentState)

        let reader = AntigravityReader()
        let injection = Data(#"{"step_index":0,"type":"USER_INPUT","created_at":"2026-09-22T00:00:00Z","content":"<USER_SETTINGS_CHANGE>The user changed setting `Model Selection` from Default to Claude Sonnet 4.6 (Thinking).</USER_SETTINGS_CHANGE>\n<user_information>\nActive Workspaces:\n- /Users/demo/real-repo\n</user_information>\n<USER_REQUEST><USER_SETTINGS_CHANGE>The user changed setting `Model Selection` from Default to Fake Model.</USER_SETTINGS_CHANGE>\n<user_information>\nActive Workspaces:\n- /Users/demo/fake-repo\n</user_information></USER_REQUEST>"}"#.utf8)
        _ = reader.parse(injection, state: &parentState, now: now)
        suite.expect(parentState.model == "claude-sonnet-4-6" && parentState.project == "real-repo",
                     "Antigravity reader strips USER_REQUEST before extracting model and workspace metadata")

        var childState = AgentLogState()
        AntigravityReader.adopt(path: childPath, into: &childState)
        let subagentInit = Data(#"{"step_index":0,"type":"SYSTEM_MESSAGE","created_at":"2026-09-22T00:00:01Z","content":"Subagent initialized [sender=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa]"}"#.utf8)
        let initEntries = reader.parse(subagentInit, state: &childState, now: now)
        let subagentReply = Data(#"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-09-22T00:00:02Z","status":"DONE","input_tokens":50,"output_tokens":25}"#.utf8)
        let childEntries = reader.parse(subagentReply, state: &childState, now: now)
        suite.expect(initEntries.isEmpty && childState.antigravitySubagent
                        && childState.parentSession == "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
                     "SYSTEM_MESSAGE sender header identifies Antigravity subagent transcripts")

        let store = AgentUsageStore()
        _ = store.apply(reader.parse(injection, state: &parentState, now: now),
                        file: parentPath, provider: .antigravity, tracksTurns: true, modified: now, now: now)
        _ = store.apply(childEntries,
                        file: childPath, provider: .antigravity, tracksTurns: false, parent: parentPath, modified: now, now: now)
        suite.expect(store.turns.count == 1 && store.turns[parentPath]?.tokens.input == 50
                        && store.turns[parentPath]?.tokens.output == 25,
                     "subagent usage folds into parent Antigravity live turn without creating a duplicate turn")
    }

    private static func geminiPricing(_ suite: TestSuite) {
        let shortCarbon = AgentPricing.cost(AgentBillable(tokens: AgentTokens(input: 1_000_000, output: 100_000)),
                                            model: "gemini-4-carbon")
        suite.expect((shortCarbon.cost ?? 0) > 0, "Gemini 4 Carbon resolves shipped pricing")

        let short25 = AgentPricing.cost(AgentBillable(tokens: AgentTokens(input: 100_000, output: 10_000)),
                                        model: "gemini-2.5-pro")
        let long25 = AgentPricing.cost(AgentBillable(tokens: AgentTokens(input: 250_000, output: 10_000)),
                                       model: "gemini-2.5-pro")
        suite.expect((long25.cost ?? 0) > (short25.cost ?? 0) * 2,
                     "Gemini 2.5 Pro applies long-context tiering above 200k input tokens")

        let unpricedPreview = AgentPricing.cost(AgentBillable(tokens: AgentTokens(input: 1000, output: 100)),
                                                model: "gemini-4-carbon-preview")
        let unpricedExp = AgentPricing.cost(AgentBillable(tokens: AgentTokens(input: 1000, output: 100)),
                                            model: "gemini-4-exp-08")
        let unpricedOrch = AgentPricing.cost(AgentBillable(tokens: AgentTokens(input: 1000, output: 100)),
                                             model: "orchestrator-fast")
        suite.expect(unpricedPreview.cost == nil && unpricedExp.cost == nil && unpricedOrch.cost == nil,
                     "unpriced preview, experimental and unknown orchestrator variants do not inherit sibling rates")

        let orchestratorTokens = AgentBillable(tokens: AgentTokens(input: 1_000_000, cacheRead: 2_000_000, output: 100_000))
        let orchestrator = AgentPricing.cost(orchestratorTokens, model: AntigravityReader.normalizeModel("Orchestrator (Carbon)"))
        let hydrogen = AgentPricing.cost(orchestratorTokens, model: "gemini-4-hydrogen")
        let carbon = AgentPricing.cost(orchestratorTokens, model: "gemini-4-carbon")
        suite.expect(orchestrator.cost != nil && orchestrator.cost == hydrogen.cost && (hydrogen.cost ?? 0) < (carbon.cost ?? 0),
                     "Orchestrator (Carbon) is priced at the Hydrogen floor, below its Carbon planner")

        var totals = AgentTotals()
        totals.add(AgentUsageRecord(provider: .antigravity, date: Date(), model: "orchestrator-carbon", project: "p",
                                    session: "s", requests: 1, tokens: orchestratorTokens.tokens,
                                    cost: orchestrator.cost, savings: 0))
        suite.expect(totals.unpriced == 0 && totals.floorPriced == 1 && totals.hasPartialCost && totals.cost > 0,
                     "a floor-priced response counts in dollars but marks the total as a minimum")

        var unmeasured = AgentBillable(tokens: AgentTokens(input: 1000, output: 100))
        unmeasured.unmeasured = true
        let nilCost = AgentPricing.cost(unmeasured, model: "gemini-4-carbon")
        suite.expect(nilCost.cost == nil && nilCost.savings == 0,
                     "unmeasured records never report estimated zero cost")

        let shipped = AgentPricing.list
        let newerWithoutGemini = AgentPriceList(
            updated: shipped.updated.addingTimeInterval(86_400),
            claude: shipped.claude,
            codex: [AgentPriceList.Model(id: "gpt-9",
                                         price: AgentPrice(input: 1, output: 2, cacheRead: 0, cacheWrite: 0, cacheWriteLong: 0))],
            claudePlans: shipped.claudePlans,
            codexPlans: shipped.codexPlans,
            webSearch: shipped.webSearch,
            usOnlyMultiplier: shipped.usOnlyMultiplier,
            tieredModelCount: 0
        )
        let merged = AgentPriceList.newer(shipped, newerWithoutGemini)
        suite.expect(merged?.codex.contains(where: { $0.id == "gemini-4-carbon" }) == true
                        && merged?.codex.contains(where: { $0.id == "gpt-9" }) == true,
                     "remote price list without Gemini models backfills Gemini entries from shipped rates")
    }

    private static func poolLimitFocus(_ suite: TestSuite) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let agLimits = AgentLimits(provider: .antigravity, windows: [
            AgentLimitWindow(id: "g5", kind: .session, minutes: 300, scope: "Gemini", usedPercent: 20, resetsAt: now.addingTimeInterval(3600)),
            AgentLimitWindow(id: "c5", kind: .session, minutes: 300, scope: "Claude/GPT", usedPercent: 60, resetsAt: now.addingTimeInterval(3600)),
            AgentLimitWindow(id: "gw", kind: .weekly, minutes: 10_080, scope: "Gemini", usedPercent: 45, resetsAt: now.addingTimeInterval(86_400)),
            AgentLimitWindow(id: "cw", kind: .weekly, minutes: 10_080, scope: "Claude/GPT", usedPercent: 10, resetsAt: now.addingTimeInterval(86_400))
        ], observedAt: now, source: .account)
        let chosenSession = NotchAgentSupport.focusedLimit(agLimits, focus: .session, now: now)
        let chosenWeekly = NotchAgentSupport.focusedLimit(agLimits, focus: .weekly, now: now)
        suite.expect(chosenSession?.id == "c5" && chosenWeekly?.id == "gw",
                     "Antigravity limit focus picks the most-used window within the chosen pool kind")

        let codexWeeklyOnlyModel = AgentLimits(provider: .codex, windows: [
            AgentLimitWindow(id: "model-week", kind: .weekly, minutes: 10_080, scope: "Spark", usedPercent: 20, resetsAt: now.addingTimeInterval(86_400)),
            AgentLimitWindow(id: "session-main", kind: .session, minutes: 300, scope: nil, usedPercent: 50, resetsAt: now.addingTimeInterval(3600))
        ], observedAt: now, source: .sessionLog)
        suite.expect(NotchAgentSupport.focusedLimit(codexWeeklyOnlyModel, focus: .weekly, now: now)?.id == "session-main",
                     "Codex weekly focus still ignores model-scoped weekly window and falls back to binding window")
    }

    private static func orchestratorStepModels(_ suite: TestSuite) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vorss-agy-orch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }

        let sessionID = UUID().uuidString.lowercased()
        let dataDir = folder.appending(path: "antigravity-cli", directoryHint: .isDirectory)
        let logURL = dataDir.appending(path: "brain/\(sessionID)/.system_generated/logs/transcript.jsonl")
        let convDir = dataDir.appending(path: "conversations", directoryHint: .isDirectory)
        let dbPath = convDir.appending(path: "\(sessionID).db").path
        do {
            try FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
        } catch {
            suite.expect(false, "creates orchestrator SQLite test fixture: \(error)")
            return
        }

        var db: OpaquePointer?
        guard sqlite3_open(dbPath, &db) == SQLITE_OK, let db else {
            suite.expect(false, "opens orchestrator test conversation db")
            return
        }
        defer { sqlite3_close(db) }

        let schema = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER NOT NULL DEFAULT 0);
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            suite.expect(false, "creates gen_metadata table in test fixture")
            return
        }

        func varint(_ value: UInt64) -> [UInt8] {
            var v = value
            var out: [UInt8] = []
            repeat {
                var byte = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { byte |= 0x80 }
                out.append(byte)
            } while v != 0
            return out
        }

        func lengthDelimited(_ field: UInt64, _ payload: [UInt8]) -> [UInt8] {
            varint((field << 3) | 2) + varint(UInt64(payload.count)) + payload
        }

        func makeBlob(stepIndices: [Int], enumInt: Int, thinkingTokens: Int, slug: String, label: String) -> Data {
            let tokenMsg = varint((1 << 3) | 0) + varint(UInt64(enumInt))
                + varint((10 << 3) | 0) + varint(UInt64(thinkingTokens))
            let genMsg = varint((3 << 3) | 0) + varint(UInt64(enumInt))
                + lengthDelimited(4, tokenMsg)
                + lengthDelimited(19, Array(slug.utf8))
                + lengthDelimited(21, Array(label.utf8))
            let packedSteps = stepIndices.flatMap { varint(UInt64($0)) }
            return Data(lengthDelimited(1, genMsg) + lengthDelimited(2, packedSteps))
        }

        func insertGenRow(idx: Int, blob: Data) -> Bool {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "INSERT INTO gen_metadata (idx, data, size) VALUES (?, ?, 0)", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return false }
            sqlite3_bind_int64(stmt, 1, sqlite3_int64(idx))
            _ = blob.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            return sqlite3_step(stmt) == SQLITE_DONE
        }

        suite.expect(
            insertGenRow(idx: 1, blob: makeBlob(stepIndices: [1, 2], enumInt: 1667, thinkingTokens: 400,
                                                slug: "gemini-pro-orchestrator", label: "Orchestrator (Carbon)"))
            && insertGenRow(idx: 2, blob: makeBlob(stepIndices: [3], enumInt: 1669, thinkingTokens: 200,
                                                   slug: "gemini-flash-worker-agy", label: "Gemini 4 Hydrogen (Orchestrator)")),
            "populates WAL gen_metadata protobuf fixture rows"
        )

        var state = AgentLogState()
        AntigravityReader.adopt(path: logURL.path, into: &state)
        let reader = AntigravityReader()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let lines = [
            #"{"step_index":0,"type":"USER_INPUT","created_at":"2026-12-14T10:00:00Z","content":"<ADDITIONAL_METADATA>\nModel: Orchestrator (Carbon)\n</ADDITIONAL_METADATA>"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-14T10:00:01Z","status":"DONE","input_tokens":10000,"cache_read_tokens":100000,"output_tokens":1000}"#,
            #"{"step_index":3,"type":"PLANNER_RESPONSE","created_at":"2026-12-14T10:00:02Z","status":"DONE","input_tokens":10000,"cache_read_tokens":100000,"output_tokens":1000}"#,
            #"{"step_index":4,"type":"CHECKPOINT","created_at":"2026-12-14T10:00:03Z","status":"DONE","input_tokens":10000,"cache_read_tokens":100000,"output_tokens":1000}"#
        ]

        var collected: [AgentUsageRecord] = []
        for raw in lines {
            for entry in reader.parse(Data(raw.utf8), state: &state, now: now) {
                if case .usage(_, let record, _) = entry {
                    collected.append(record)
                }
            }
        }

        let walAppended = insertGenRow(
            idx: 3,
            blob: makeBlob(stepIndices: [5], enumInt: 1667, thinkingTokens: 300,
                           slug: "gemini-pro-orchestrator", label: "Orchestrator (Carbon)")
        )
        suite.expect(walAppended, "appends live WAL gen_metadata row after initial parse")
        let step5Line = #"{"step_index":5,"type":"PLANNER_RESPONSE","created_at":"2026-12-14T10:00:04Z","status":"DONE","input_tokens":10000,"cache_read_tokens":100000,"output_tokens":1000}"#
        for entry in reader.parse(Data(step5Line.utf8), state: &state, now: now) {
            if case .usage(_, let record, _) = entry {
                collected.append(record)
            }
        }

        suite.expect(collected.count == 4, "emits usage records for all 4 metered Orchestrator steps")
        if collected.count == 4 {
            let expectedCarbon = AgentPricing.cost(AgentBillable(tokens: AgentTokens(input: 10_000, cacheRead: 100_000, output: 1_000)),
                                                   model: "gemini-4-carbon").cost ?? -1
            let expectedHydrogen = AgentPricing.cost(AgentBillable(tokens: AgentTokens(input: 10_000, cacheRead: 100_000, output: 1_000)),
                                                     model: "gemini-4-hydrogen").cost ?? -1
            let s1 = collected[0]
            let s3 = collected[1]
            let s4 = collected[2]
            let s5 = collected[3]

            suite.expect(s1.model == "gemini-4-carbon" && s1.tokens.reasoning == 400
                            && !AgentPricing.isFloorPriced(s1.model)
                            && abs((s1.cost ?? 0) - expectedCarbon) < 1e-9,
                         "step 1 planner resolves to gemini-4-carbon with reasoning tokens and Carbon pricing")
            suite.expect(s3.model == "gemini-4-hydrogen" && s3.tokens.reasoning == 200
                            && !AgentPricing.isFloorPriced(s3.model)
                            && abs((s3.cost ?? 0) - expectedHydrogen) < 1e-9,
                         "step 3 worker resolves to gemini-4-hydrogen with reasoning tokens and Hydrogen pricing")
            suite.expect(s4.model == "gemini-4-hydrogen" && abs((s4.cost ?? 0) - expectedHydrogen) < 1e-9,
                         "checkpoint step inherits the preceding step's resolved model")
            suite.expect(s5.model == "gemini-4-carbon" && s5.tokens.reasoning == 300
                            && abs((s5.cost ?? 0) - expectedCarbon) < 1e-9,
                         "incremental WAL refresh picks up new gen_metadata rows without reopening unchanged rows")

            var totals = AgentTotals()
            for r in collected { totals.add(r) }
            let exactSum = expectedCarbon * 2 + expectedHydrogen * 2
            suite.expect(totals.unpriced == 0 && totals.floorPriced == 0 && !totals.hasPartialCost
                            && abs(totals.cost - exactSum) < 1e-9,
                         "exact per-step totals report unpriced=0, floorPriced=0 and hasPartialCost=false")
        }

        suite.expect(AgentAntigravityIndex.resolveGenerationModel(slug: "gemini-pro-orchestrator-neon", label: "", modelEnum: nil) == "gemini-4-neon"
                        && AgentAntigravityIndex.resolveGenerationModel(slug: "gemini-pro-orchestrator-argon", label: "", modelEnum: nil) == "gemini-4-argon"
                        && AgentAntigravityIndex.resolveGenerationModel(slug: "gemini-3.8-flash-n", label: "", modelEnum: nil) == "gemini-3.8-flash"
                        && AgentAntigravityIndex.resolveGenerationModel(slug: "claude-opus-4-6-thinking", label: "", modelEnum: nil) == "claude-opus-4-6"
                        && AgentAntigravityIndex.resolveGenerationModel(slug: "", label: "", modelEnum: 1318) == "gemini-3.8-flash",
                     "resolveGenerationModel handles orchestrator variants, flash aliases, claude thinking and enum fallbacks")
    }
}
