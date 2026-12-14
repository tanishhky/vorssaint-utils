// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import Foundation

/// Reads Google Antigravity (`agy` CLI, IDE and desktop) transcripts from
/// `<dataDir>/brain/<conversation-id>/.system_generated/logs/transcript.jsonl`.
struct AntigravityReader: AgentHarnessReader {
    var provider: AgentProvider { .antigravity }

    private static let subagentHintMarkers = ["sender="]
    private static let metadataMarkers = ["<USER_SETTINGS_CHANGE>", "<ADDITIONAL_METADATA>", "<user_information>"]

    static func adopt(path: String, into state: inout AgentLogState) {
        guard let info = AgentAntigravityIndex.transcriptInfo(for: path) else { return }
        state.session = info.session
        if !info.project.isEmpty { state.project = info.project }
        if let parentPath = info.parentPath {
            state.antigravitySubagent = true
            let parentID = URL(fileURLWithPath: parentPath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .lastPathComponent
            if !parentID.isEmpty { state.parentSession = AgentLogParser.native(parentID) }
        }
    }

    func parse(_ line: Data, state: inout AgentLogState, now _: Date) -> [AgentLogEntry] {
        guard let object = AgentLogObject(line),
              let type = object.string("type") else { return [] }

        let date = object.string("created_at").flatMap(AgentTimestamp.parse)

        switch type {
        case "SYSTEM_MESSAGE":
            let stepIndex = object.unsignedInteger("step_index")
            if mayContainMetadata(line, stepType: type, stepIndex: stepIndex),
               let content = object.string("content") {
                extractSystemMetadata(from: content, stepIndex: stepIndex, into: &state)
            }
            guard !state.antigravitySubagent, state.turnOpen, let date else { return [] }
            return [.turnActive(date)]

        case "USER_INPUT":
            if mayContainMetadata(line, stepType: type, stepIndex: nil),
               let content = object.string("content") {
                extractUserMetadata(from: content, into: &state)
            }
            guard let date, !state.antigravitySubagent else { return [] }
            var entries: [AgentLogEntry] = []
            if state.turnOpen {
                // A fresh prompt while the previous turn remained open means that
                // earlier turn never wrote a final reply; close without completion.
                entries.append(.turnEnded(date, completed: false, duration: nil))
            }
            state.turnOpen = true
            entries.append(.turnBegan(date))
            if !state.model.isEmpty || !state.project.isEmpty {
                entries.append(.turnContext(model: state.model, project: state.project))
            }
            return entries

        case "ERROR_MESSAGE":
            guard let date, !state.antigravitySubagent, state.turnOpen else { return [] }
            state.turnOpen = false
            return [.turnEnded(date, completed: false, duration: nil)]

        case "CHECKPOINT":
            let hasCounters = hasTokenCounters(object)
            guard let date else { return [] }
            var entries: [AgentLogEntry] = []
            if hasCounters {
                let usage = buildUsage(object: object, date: date, requests: 0, state: state)
                entries.append(usage)
            }
            if !state.antigravitySubagent, state.turnOpen {
                entries.append(.turnActive(date))
            }
            return entries

        case "PLANNER_RESPONSE":
            guard let date else { return [] }
            let status = (object.string("status") ?? "").uppercased()
            let hasToolCalls = object.hasItems("tool_calls")
            let failed = status == "ERROR" || status == "CANCELED" || status == "CANCELLED"
            let finishedTurn = !failed && !hasToolCalls && status == "DONE"
            let continuesTurn = !failed && (hasToolCalls || (status != "DONE" && !status.isEmpty))
            let stepGeneration = object.unsignedInteger("step_index").flatMap {
                AgentAntigravityIndex.stepGeneration(session: state.session, stepIndex: $0)
            }
            if let resolvedModel = stepGeneration?.model, !resolvedModel.isEmpty {
                state.model = resolvedModel
            }

            var entries: [AgentLogEntry] = []
            if !state.antigravitySubagent {
                if failed {
                    if state.turnOpen {
                        state.turnOpen = false
                        entries.append(.turnEnded(date, completed: false, duration: nil))
                    }
                } else if continuesTurn {
                    entries.append(state.turnOpen ? .turnActive(date) : .turnBegan(date))
                    state.turnOpen = true
                    if !state.model.isEmpty || !state.project.isEmpty {
                        entries.append(.turnContext(model: state.model, project: state.project))
                    }
                }
            }

            entries.append(buildUsage(object: object, date: date, requests: 1, state: state,
                                      reasoningFallback: stepGeneration?.reasoningTokens ?? 0))

            if !state.antigravitySubagent, finishedTurn, state.turnOpen {
                state.turnOpen = false
                entries.append(.turnEnded(date, completed: true, duration: nil))
            }
            return entries

        case "GENERIC":
            guard !state.antigravitySubagent, state.turnOpen, let date else { return [] }
            return [.turnActive(date)]

        default:
            return []
        }
    }

    private func mayContainMetadata(_ line: Data, stepType: String, stepIndex: Int?) -> Bool {
        if stepType == "SYSTEM_MESSAGE" && stepIndex == 0 && AgentLogParser.contains(line, "sender=") {
            return true
        }
        return AgentLogParser.contains(line, "Model Selection")
            || AgentLogParser.contains(line, "<user_information>")
            || AgentLogParser.contains(line, "<ADDITIONAL_METADATA>")
            || AgentLogParser.contains(line, "<USER_SETTINGS_CHANGE>")
    }

    private func hasTokenCounters(_ object: AgentLogObject) -> Bool {
        object.unsignedInteger("input_tokens") != nil
            || object.unsignedInteger("output_tokens") != nil
            || object.unsignedInteger("cache_read_tokens") != nil
            || object.unsignedInteger("thinking_tokens") != nil
    }

    private func buildUsage(object: AgentLogObject, date: Date, requests: Int, state: AgentLogState,
                            reasoningFallback: Int = 0) -> AgentLogEntry {
        let stepKey = object.unsignedInteger("step_index").map(String.init) ?? String(date.timeIntervalSince1970)
        let key = "antigravity:\(state.session):\(stepKey)"
        guard hasTokenCounters(object) else {
            var billable = AgentBillable()
            billable.unmeasured = true
            let record = AgentUsageRecord(provider: .antigravity, date: date, model: state.model, project: state.project,
                                          session: state.session, requests: requests, tokens: AgentTokens(),
                                          cost: nil, savings: 0)
            return .usage(key: key, record: record, billable: billable)
        }
        let outputTokens = object.unsignedInteger("output_tokens") ?? 0
        let reasoningTokens = object.unsignedInteger("thinking_tokens") ?? min(outputTokens, max(0, reasoningFallback))
        let tokens = AgentTokens(
            input: object.unsignedInteger("input_tokens") ?? 0,
            cacheWrite: 0,
            cacheRead: object.unsignedInteger("cache_read_tokens") ?? 0,
            output: outputTokens,
            reasoning: reasoningTokens
        )
        let billable = AgentBillable(tokens: tokens)
        let priced = AgentPricing.cost(billable, model: state.model, at: date)
        let record = AgentUsageRecord(provider: .antigravity, date: date, model: state.model, project: state.project,
                                      session: state.session, requests: requests, tokens: tokens,
                                      cost: priced.cost, savings: priced.savings)
        return .usage(key: key, record: record, billable: billable)
    }

    private func extractSystemMetadata(from content: String, stepIndex: Int?, into state: inout AgentLogState) {
        let sanitized = stripUserRequests(from: content)
        if stepIndex == 0, let range = sanitized.range(of: "sender=") {
            state.antigravitySubagent = true
            let tail = sanitized[range.upperBound...]
            let senderID = tail.prefix { !$0.isWhitespace && $0 != "]" && $0 != ")" && $0 != "," }
            if state.parentSession.isEmpty, senderID.count >= 8 {
                state.parentSession = AgentLogParser.native(String(senderID))
            }
        }
        extractSharedMetadata(from: sanitized, into: &state)
    }

    private func extractUserMetadata(from content: String, into state: inout AgentLogState) {
        let sanitized = stripUserRequests(from: content)
        extractSharedMetadata(from: sanitized, into: &state)
    }

    private func extractSharedMetadata(from sanitized: String, into state: inout AgentLogState) {
        for block in tagContents("USER_SETTINGS_CHANGE", in: sanitized) {
            if let model = parseModelSelection(in: block) {
                state.model = AgentLogParser.native(model)
            }
        }
        for block in tagContents("ADDITIONAL_METADATA", in: sanitized) {
            if let model = parseAdditionalModel(in: block) {
                state.model = AgentLogParser.native(model)
            }
        }
        if state.project.isEmpty {
            for block in tagContents("user_information", in: sanitized) {
                if let workspace = parseWorkspace(in: block) {
                    state.project = AgentLogParser.native(workspace)
                    break
                }
            }
        }
    }

    private func stripUserRequests(from text: String) -> String {
        var result = text
        while let start = result.range(of: "<USER_REQUEST>") {
            if let end = result.range(of: "</USER_REQUEST>", range: start.upperBound..<result.endIndex) {
                result.removeSubrange(start.lowerBound..<end.upperBound)
            } else {
                result.removeSubrange(start.lowerBound..<result.endIndex)
                break
            }
        }
        return result
    }

    private func tagContents(_ tag: String, in text: String) -> [String] {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        var results: [String] = []
        var cursor = text.startIndex
        while let start = text.range(of: open, range: cursor..<text.endIndex),
              let end = text.range(of: close, range: start.upperBound..<text.endIndex) {
            results.append(String(text[start.upperBound..<end.lowerBound]))
            cursor = end.upperBound
        }
        return results
    }

    private func parseModelSelection(in block: String) -> String? {
        guard let range = block.range(of: "The user changed setting `Model Selection` from ") else { return nil }
        guard let toRange = block.range(of: " to ", range: range.upperBound..<block.endIndex) else { return nil }
        let rest = block[toRange.upperBound...]
        var end = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
        var cursor = rest.startIndex
        while cursor < end {
            if rest[cursor] == "." {
                let next = rest.index(after: cursor)
                if next == end || rest[next].isWhitespace {
                    end = cursor
                    break
                }
            }
            cursor = rest.index(after: cursor)
        }
        let selected = String(rest[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty else { return nil }
        return Self.normalizeModel(selected)
    }

    private func parseAdditionalModel(in block: String) -> String? {
        for rawLine in block.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("Model:") {
                let value = String(line.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return Self.normalizeModel(value) }
            }
        }
        return nil
    }

    private func parseWorkspace(in block: String) -> String? {
        let lines = block.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        var inWorkspaces = false
        for line in lines {
            if line == "Active Workspaces:" { inWorkspaces = true; continue }
            if inWorkspaces {
                if line.hasPrefix("- /") {
                    return AgentLogParser.projectName(String(line.dropFirst(2)))
                }
                if !line.hasPrefix("- ") { inWorkspaces = false }
            }
            if line.hasPrefix("Command Working Directory:") {
                let path = String(line.dropFirst("Command Working Directory:".count)).trimmingCharacters(in: .whitespaces)
                if path.hasPrefix("/") { return AgentLogParser.projectName(path) }
            }
        }
        return nil
    }

    static func normalizeModel(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        while text.hasSuffix(")"), let open = text.lastIndex(of: "(") {
            let inner = text[text.index(after: open)..<text.index(before: text.endIndex)]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if ["low", "medium", "high", "xhigh", "minimal", "thinking", "fast", "standard"].contains(inner) {
                text = String(text[..<open]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if text.lowercased().hasPrefix("orchestrator") {
                let prefix = String(text[..<open]).trimmingCharacters(in: .whitespacesAndNewlines)
                text = "\(prefix)-\(inner)"
                break
            } else {
                break
            }
        }
        if text.contains(" ") {
            let parts = text.lowercased().split { $0.isWhitespace }.map(String.init)
            if parts.first == "claude" {
                return parts.joined(separator: "-").replacingOccurrences(of: ".", with: "-")
            }
            return parts.joined(separator: "-")
        }
        return AgentPricing.normalized(text)
    }
}
