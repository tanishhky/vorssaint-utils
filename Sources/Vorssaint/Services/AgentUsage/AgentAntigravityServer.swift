// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import AppKit
import Darwin
import Foundation

/// Queries live quota pools from the locally signed-in Google Antigravity CLI
/// (`agy --output-format json --print /usage`) after verifying the binary is
/// at least 1.1.11 so `/usage` never opens or bills a model conversation.
enum AgentAntigravityServer {
    enum Failure: Error, Equatable {
        case missing, needsSignIn, outdated, unreachable
    }

    static let minimumVersion = (1, 1, 11)
    static let versionTimeout: TimeInterval = 5
    static let timeout: TimeInterval = 20
    /// While the AI page is on screen a reading this old is asked again.
    static let freshness: TimeInterval = 60
    /// Otherwise `agy` starts at most this often.
    static let backgroundFreshness: TimeInterval = 5 * 60
    static let retryAfter: TimeInterval = 5 * 60
    static let settledRetry: TimeInterval = 30 * 60
    /// Antigravity 2 (cask `antigravity`), then Antigravity IDE (cask
    /// `antigravity-ide`, whose bundle id has a hyphen). Matched exactly, so
    /// an id missing here leaves the agent without its mark.
    static let appIdentifiers = ["com.google.antigravity", "com.google.antigravity-ide", "com.google.antigravity.ide"]

    private static let maximumVersionOutputBytes = 64 << 10
    private static let maximumUsageOutputBytes = 512 << 10

    private struct BinaryStamp: Equatable {
        let device: Int32
        let inode: UInt64
        let seconds: Int
        let nanoseconds: Int
    }

    private static let versionLock = NSLock()
    private static var verifiedVersions: [String: (stamp: BinaryStamp, supported: Bool)] = [:]

    static func interval(after failure: Failure?, repeated: Int = 1, pageVisible: Bool) -> TimeInterval {
        switch failure {
        case nil: return pageVisible ? freshness : backgroundFreshness
        case .unreachable?: return min(settledRetry, retryAfter * Double(1 << min(3, max(0, repeated - 1))))
        case .missing?, .needsSignIn?, .outdated?: return settledRetry
        }
    }

    static func candidates(apps: [URL] = installedApps(),
                           home: URL = FileManager.default.homeDirectoryForCurrentUser,
                           searchPath: String? = nil) -> [URL] {
        var urls: [URL] = []
        for app in apps {
            for relative in ["Contents/Resources/app/bin/agy", "Contents/Resources/bin/agy", "Contents/MacOS/agy"] {
                urls.append(app.appending(path: relative, directoryHint: .notDirectory))
            }
        }
        var folders: [String] = [
            home.appending(path: ".local/bin", directoryHint: .isDirectory).path,
            home.appending(path: ".antigravity/bin", directoryHint: .isDirectory).path,
            home.appending(path: ".gemini/antigravity-cli/bin", directoryHint: .isDirectory).path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        folders += (searchPath ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        folders += AgentClaudeServer.toolFolders(home: home)
        var seen = Set<String>()
        for folder in folders where seen.insert(folder).inserted {
            urls.append(URL(fileURLWithPath: folder, isDirectory: true).appending(path: "agy", directoryHint: .notDirectory))
        }
        return urls
    }

    static func executable(apps: [URL] = installedApps(),
                           home: URL = FileManager.default.homeDirectoryForCurrentUser,
                           searchPath: String? = nil) -> URL? {
        candidates(apps: apps, home: home, searchPath: searchPath).first { url in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
                && !directory.boolValue
                && FileManager.default.isExecutableFile(atPath: url.path)
        }
    }

    static func installedApps() -> [URL] {
        appIdentifiers.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    static func loginShellPath() -> String? {
        HomebrewEnvironment.loginShellExports(shellPath: HomebrewCommandBuilder.currentShellPath)["PATH"]
    }

    static func environment(for executable: URL,
                            searchPath: String? = nil,
                            home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = base
        let binDir = executable.deletingLastPathComponent().path
        let extra = (searchPath ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        let folders = [binDir] + extra + ["/opt/homebrew/bin", "/usr/local/bin"]
            + AgentClaudeServer.toolFolders(home: home)
            + [base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]
        var seen = Set<String>()
        environment["PATH"] = folders.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        return environment
    }

    // MARK: Version gate

    static func isSupportedVersion(_ version: (Int, Int, Int)) -> Bool {
        if version.0 != minimumVersion.0 { return version.0 > minimumVersion.0 }
        if version.1 != minimumVersion.1 { return version.1 > minimumVersion.1 }
        return version.2 >= minimumVersion.2
    }

    static func parseVersion(_ output: String) -> (Int, Int, Int)? {
        let bytes = Array(output.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        var index = 0
        while index < bytes.count {
            guard (0x30...0x39).contains(bytes[index]) else { index += 1; continue }
            var numbers: [Int] = []
            var cursor = index
            for component in 0..<3 {
                var value = 0
                var digits = 0
                while cursor < bytes.count, (0x30...0x39).contains(bytes[cursor]), digits < 5 {
                    value = value * 10 + Int(bytes[cursor] - 0x30)
                    digits += 1
                    cursor += 1
                }
                guard digits > 0 else { break }
                numbers.append(value)
                if component < 2 {
                    guard cursor < bytes.count, bytes[cursor] == 0x2E else { break }
                    cursor += 1
                }
            }
            if numbers.count == 3 {
                return (numbers[0], numbers[1], numbers[2])
            }
            index = max(index + 1, cursor)
        }
        return nil
    }

    private static func stamp(for url: URL) -> BinaryStamp? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return BinaryStamp(
            device: info.st_dev,
            inode: UInt64(info.st_ino),
            seconds: info.st_mtimespec.tv_sec,
            nanoseconds: info.st_mtimespec.tv_nsec
        )
    }

    // MARK: Quota parsing & freshness

    static func current(_ reading: AgentLimits?, now: Date) -> AgentLimits? {
        guard var reading else { return nil }
        let age = now.timeIntervalSince(reading.observedAt)
        reading.windows.removeAll { window in
            if let resets = window.resetsAt { return resets <= now }
            return age >= (window.kind == .session ? TimeInterval(window.minutes ?? 300) * 60 : 86_400)
        }
        return reading.windows.isEmpty ? nil : reading
    }

    static func parseUsage(_ data: Data, stderr: Data = Data(), exitStatus: Int32 = 0, now: Date) -> Result<AgentLimits, Failure> {
        let stderrText = String(decoding: stderr, as: UTF8.self)
        guard !data.isEmpty,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(looksSignedOut(stderrText) ? .needsSignIn : .unreachable)
        }
        let status = (json["status"] as? String ?? "").uppercased()
        guard status == "SUCCESS" else {
            let responseText = json["response"] as? String ?? ""
            let errorText = json["error"] as? String ?? ""
            if looksSignedOut(responseText + "\n" + errorText + "\n" + stderrText) {
                return .failure(.needsSignIn)
            }
            return .failure(.unreachable)
        }
        guard let command = json["command"] as? [String: Any],
              let commandData = command["data"] as? [String: Any],
              let groups = commandData["groups"] as? [[String: Any]] else {
            return .failure(.unreachable)
        }

        var windows: [AgentLimitWindow] = []
        for group in groups {
            let scope = normalizedScope(group["name"] as? String)
            guard let buckets = group["buckets"] as? [[String: Any]] else { continue }
            for bucket in buckets {
                guard let remainingNum = bucket["remaining_fraction"] as? NSNumber,
                      CFGetTypeID(remainingNum) != CFBooleanGetTypeID(),
                      remainingNum.doubleValue.isFinite else { continue }
                let remaining = min(1.0, max(0.0, remainingNum.doubleValue))
                let usedPercent = min(100.0, max(0.0, (1.0 - remaining) * 100.0))

                var resetsAt: Date?
                if let resetValue = bucket["reset_time"], !(resetValue is NSNull) {
                    guard let resetText = resetValue as? String,
                          let parsed = AgentTimestamp.parse(resetText) else { continue }
                    guard parsed > now else { continue }
                    resetsAt = parsed
                }

                let rawWindow = bucket["window"] as? String
                let rawID = (bucket["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let (kind, minutes) = parseWindow(rawWindow, id: rawID)
                let fallbackID = "\(scope?.lowercased() ?? "default").\(kind.rawValue)"
                let id = "antigravity." + (rawID.isEmpty ? fallbackID : rawID)
                windows.append(AgentLimitWindow(
                    id: id, kind: kind, minutes: minutes, scope: scope, usedPercent: usedPercent, resetsAt: resetsAt
                ))
            }
        }
        guard !windows.isEmpty else { return .failure(.unreachable) }
        return .success(AgentLimits(provider: .antigravity, windows: windows, observedAt: now, source: .account))
    }

    private static func normalizedScope(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if trimmed.caseInsensitiveCompare("Gemini Models") == .orderedSame
            || trimmed.caseInsensitiveCompare("Gemini") == .orderedSame {
            return "Gemini"
        }
        if trimmed.caseInsensitiveCompare("Claude and GPT models") == .orderedSame
            || trimmed.caseInsensitiveCompare("Claude & GPT") == .orderedSame
            || trimmed.caseInsensitiveCompare("Claude/GPT") == .orderedSame {
            return "Claude/GPT"
        }
        return AgentLogParser.native(trimmed)
    }

    static func parseWindow(_ raw: String?, id: String) -> (kind: AgentLimitWindow.Kind, minutes: Int?) {
        let lower = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "5h", "five_hour", "session":
            return (.session, 300)
        case "weekly", "week", "7d", "seven_day":
            return (.weekly, 10_080)
        default:
            if let last = lower.last, let count = Int(lower.dropLast()), count > 0 {
                let multiplier: Int?
                switch last {
                case "m": multiplier = 1
                case "h": multiplier = 60
                case "d": multiplier = 1440
                default: multiplier = nil
                }
                if let multiplier {
                    let (product, overflow) = count.multipliedReportingOverflow(by: multiplier)
                    if !overflow, (1...525_600).contains(product) {
                        return (AgentLogParser.kind(minutes: product), product)
                    }
                    return (.other, nil)
                }
            }
            let lowerID = id.lowercased()
            if lowerID.contains("5h") { return (.session, 300) }
            if lowerID.contains("week") { return (.weekly, 10_080) }
            return (.other, nil)
        }
    }

    private static func looksSignedOut(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("sign in") || lower.contains("logged out") || lower.contains("login")
            || lower.contains("unauthenticated") || lower.contains("not authenticated")
            || lower.contains("credentials") || lower.contains("unauthorized")
    }

    // MARK: Cancellable CLI execution

    final class Request {
        private let lock = NSLock()
        private var cancelled = false
        private var activeCancellation: BoundedProcessCancellation?

        func cancel() {
            let active = lock.withLock { () -> BoundedProcessCancellation? in
                cancelled = true
                return activeCancellation
            }
            active?.cancel()
        }

        func run(_ executable: URL,
                 environment: [String: String],
                 timeout: TimeInterval = AgentAntigravityServer.timeout) -> Result<AgentLimits, Failure> {
            guard !isCancelled else { return .failure(.unreachable) }
            switch verifyVersion(executable, environment: environment) {
            case .failure(let failure): return .failure(failure)
            case .success: break
            }
            guard !isCancelled else { return .failure(.unreachable) }
            let output = execute(executable,
                                 arguments: ["--output-format", "json", "--print", "/usage"],
                                 environment: environment,
                                 timeout: timeout,
                                 maxBytes: maximumUsageOutputBytes)
            guard !isCancelled, !output.timedOut else { return .failure(.unreachable) }
            return parseUsage(output.stdout, stderr: output.stderr, exitStatus: output.status, now: Date())
        }

        private var isCancelled: Bool { lock.withLock { cancelled } }

        private func verifyVersion(_ executable: URL, environment: [String: String]) -> Result<Void, Failure> {
            let currentStamp = stamp(for: executable)
            if let currentStamp,
               let cached = versionLock.withLock({ verifiedVersions[executable.path] }),
               cached.stamp == currentStamp {
                return cached.supported ? .success(()) : .failure(.outdated)
            }
            let result = execute(executable,
                                 arguments: ["--version"],
                                 environment: environment,
                                 timeout: versionTimeout,
                                 maxBytes: maximumVersionOutputBytes)
            guard !result.timedOut, result.status == 0,
                  let version = parseVersion(String(decoding: result.stdout, as: UTF8.self))
                    ?? parseVersion(String(decoding: result.stderr, as: UTF8.self)) else {
                return .failure(.unreachable)
            }
            let supported = isSupportedVersion(version)
            if let currentStamp {
                versionLock.withLock {
                    if verifiedVersions.count > 16 { verifiedVersions.removeAll() }
                    verifiedVersions[executable.path] = (currentStamp, supported)
                }
            }
            return supported ? .success(()) : .failure(.outdated)
        }

        private func execute(_ executable: URL,
                             arguments: [String],
                             environment: [String: String],
                             timeout: TimeInterval,
                             maxBytes: Int) -> (status: Int32, stdout: Data, stderr: Data, timedOut: Bool) {
            let cancellation = BoundedProcessCancellation()
            let accepted = lock.withLock { () -> Bool in
                guard !cancelled else { return false }
                activeCancellation = cancellation
                return true
            }
            defer { lock.withLock { if activeCancellation === cancellation { activeCancellation = nil } } }
            guard accepted else { return (-1, Data(), Data(), true) }

            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
            process.standardInput = FileHandle.nullDevice

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let outBuffer = PipeBuffer(limit: maxBytes)
            let errBuffer = PipeBuffer(limit: maxBytes)
            let outDrained = DispatchSemaphore(value: 0)
            let errDrained = DispatchSemaphore(value: 0)

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { outDrained.signal() } else { outBuffer.append(chunk) }
            }
            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { errDrained.signal() } else { errBuffer.append(chunk) }
            }

            let finished = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in finished.signal() }

            defer {
                cancellation.release(process)
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                try? stdoutPipe.fileHandleForReading.close()
                try? stderrPipe.fileHandleForReading.close()
            }

            do {
                try cancellation.launch(process)
            } catch {
                return (-1, Data(), Data(), false)
            }

            var didFinish = finished.wait(timeout: .now() + max(0, timeout)) == .success
            let timedOut = !didFinish
            if timedOut {
                cancellation.cancel()
                didFinish = finished.wait(timeout: .now() + 0.5) == .success
                if !didFinish, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                    _ = finished.wait(timeout: .now() + 0.5)
                }
            }
            _ = outDrained.wait(timeout: .now() + 0.2)
            _ = errDrained.wait(timeout: .now() + 0.2)
            return (timedOut ? -1 : process.terminationStatus, outBuffer.value(), errBuffer.value(), timedOut)
        }
    }

    private final class PipeBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var data = Data()

        init(limit: Int) { self.limit = max(0, limit) }

        func append(_ chunk: Data) {
            lock.withLock {
                let remaining = max(0, limit - data.count)
                if remaining > 0 { data.append(chunk.prefix(remaining)) }
            }
        }

        func value() -> Data { lock.withLock { data } }
    }
}
