// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint

import CoreServices
import Foundation

/// Finds files by name in the folders the person named, through the index
/// macOS already keeps.
///
/// Nothing is indexed, watched or remembered here: an empty field does no
/// work, a query is asked of Spotlight once and its answer is thrown away when
/// the bar closes. No permission is asked for either, because what comes back
/// is filtered down to what the person can already see in Finder.
///
/// Two passes: word starts first, which Spotlight answers from its index in
/// milliseconds, then a substring pass only when the first found little.
/// The first answer is shown at once and the second refines it.
///
/// `MDQuery` rather than `NSMetadataQuery` for one reason: it can be told to
/// stop at a thousand names. A broad word has hundreds of thousands of answers
/// on a full disk, and the newer class has no way to say no to them.
///
/// Not part of the pure-function test harness (`./build.sh --test`): the rules
/// live in `CommandBarFileSearchSupport` and are tested there; what is left is
/// a timer and a call into Spotlight.
final class CommandBarFileSearch {
    /// How long the field has to sit still before Spotlight is asked. Typing
    /// is faster than this, which is the point: a query per keystroke would
    /// ask for eight searches to answer one.
    static let debounce: TimeInterval = 0.09

    /// Called on the main thread when results for some query become ready.
    var onResult: (() -> Void)?

    private var cache: [String: [String]] = [:]
    private var inFlight: Set<String> = []
    private var pendingWorkItem: DispatchWorkItem?
    private var generation = 0
    private var currentQuery: String?
    private let searchQueue = DispatchQueue(label: "com.vorssaint.commandbar.files",
                                            qos: .userInitiated)
    private let activeQueryLock = NSLock()
    private var cancellationGeneration = 0
    private var activeQuery: (generation: Int, query: MDQuery)?
    /// Touched only on `searchQueue`; cleared with the session.
    private var packageCache: [String: Bool] = [:]

    /// One opening of the bar owns its results. Clearing the session also
    /// stops a search started before it closed from publishing into the next.
    func reset() {
        generation &+= 1
        cancelPending()
        cache.removeAll()
        inFlight.removeAll()
        searchQueue.async { [weak self] in self?.packageCache.removeAll() }
    }

    func cancelPending() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        currentQuery = nil
        stopActiveQuery()
    }

    /// The bar is showing answers for `query`: anything waiting for another
    /// query stops, while the substring pass still filling in this one's
    /// answers keeps going and refreshes the list once more when it lands.
    func settle(on query: String) {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        currentQuery = query
        guard !inFlight.contains(query) else { return }
        stopActiveQuery()
    }

    /// The paths already found for exactly this query, or nil while nothing
    /// has been asked for it yet.
    func cachedPaths(for query: String) -> [String]? {
        cache[query]
    }

    /// Asks for this query once the field stops moving. A query already
    /// answered, or already being answered, is left alone.
    func schedule(query: String, scopes: [String], patterns: [String]) {
        currentQuery = query
        guard !scopes.isEmpty,
              CommandBarFileSearchSupport.expression(for: query) != nil,
              cache[query] == nil, !inFlight.contains(query)
        else { return }
        // The newest query is the only one worth waiting for: a search whose
        // text the person has already typed past must never land.
        pendingWorkItem?.cancel()
        stopActiveQuery()
        let runCancellationGeneration = activeQueryLock.withLock { cancellationGeneration }
        let workItem = DispatchWorkItem { [weak self] in
            self?.execute(query: query, scopes: scopes, patterns: patterns,
                          cancellationGeneration: runCancellationGeneration)
        }
        pendingWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounce, execute: workItem)
    }

    /// A search waits out its debounce or is going.
    var isAwaiting: Bool { pendingWorkItem != nil || !inFlight.isEmpty }

    private func execute(query: String, scopes: [String], patterns: [String],
                         cancellationGeneration runCancellationGeneration: Int) {
        guard let expression = CommandBarFileSearchSupport.expression(for: query),
              let prefixExpression = CommandBarFileSearchSupport.prefixExpression(for: query) else { return }
        pendingWorkItem = nil
        let runGeneration = generation
        inFlight.insert(query)
        searchQueue.async { [weak self] in
            guard let self else { return }
            // First pass: word starts, answered from Spotlight's index at once.
            let quick = self.search(expression: prefixExpression,
                                    scopes: scopes,
                                    cancellationGeneration: runCancellationGeneration)
            let quickPaths = self.filtered(quick, patterns: patterns)
            let sufficient = quickPaths.count >= CommandBarFileSearchSupport.prefixPassSufficient
            self.publish(quickPaths, for: query, generation: runGeneration,
                         cancellationGeneration: runCancellationGeneration, finished: sufficient)
            guard !sufficient else { return }
            guard self.isCurrent(runCancellationGeneration) else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == runGeneration else { return }
                    self.inFlight.remove(query)
                }
                return
            }
            // Second pass: anywhere in the name, for what word starts missed.
            let thorough = self.search(expression: expression,
                                       scopes: scopes,
                                       cancellationGeneration: runCancellationGeneration)
            var merged = CommandBarFileSearchSupport.merged(quickPaths, self.filtered(thorough, patterns: patterns))
            if merged.isEmpty, self.isCurrent(runCancellationGeneration),
               let fuzzy = CommandBarFileSearchSupport.fuzzyExpression(for: query) {
                let rescued = self.search(expression: fuzzy,
                                          scopes: scopes,
                                          cancellationGeneration: runCancellationGeneration)
                merged = self.filtered(rescued, patterns: patterns)
            }
            self.publish(Array(merged.prefix(CommandBarFileSearchSupport.resultLimit)), for: query,
                         generation: runGeneration, cancellationGeneration: runCancellationGeneration,
                         finished: true)
        }
    }

    private func isCurrent(_ runCancellationGeneration: Int) -> Bool {
        activeQueryLock.withLock { cancellationGeneration == runCancellationGeneration }
    }

    /// Runs on the search queue. Package answers are kept for the whole
    /// opening of the bar: the same folders come back on every keystroke.
    private func filtered(_ found: [String], patterns: [String]) -> [String] {
        CommandBarFileSearchSupport.offerable(
            paths: found,
            patterns: patterns,
            isPackage: { [weak self] path in
                if let known = self?.packageCache[path] { return known }
                let value = Self.isPackage(atPath: path)
                self?.packageCache[path] = value
                return value
            })
    }

    private func publish(_ paths: [String], for query: String, generation runGeneration: Int,
                         cancellationGeneration runCancellationGeneration: Int, finished: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == runGeneration else { return }
            if finished { self.inFlight.remove(query) }
            guard self.isCurrent(runCancellationGeneration) else {
                self.inFlight.remove(query)
                return
            }
            self.cache[query] = paths
            guard CommandBarFileSearchSupport.shouldPublishResult(
                for: query, currentQuery: self.currentQuery) else { return }
            self.onResult?()
        }
    }

    /// The Spotlight call itself, kept inside one synchronous function so the
    /// query object never outlives it.
    private func search(expression: String,
                        scopes: [String],
                        cancellationGeneration runGeneration: Int) -> [String] {
        let liveScopes = scopes.filter(Self.isSearchableDirectory)
        guard !liveScopes.isEmpty else { return [] }
        guard let query = MDQueryCreate(kCFAllocatorDefault, expression as CFString, nil, nil)
        else { return [] }
        let canStart = activeQueryLock.withLock {
            guard cancellationGeneration == runGeneration else { return false }
            activeQuery = (runGeneration, query)
            return true
        }
        guard canStart else { return [] }
        defer {
            activeQueryLock.withLock {
                if activeQuery?.generation == runGeneration { activeQuery = nil }
            }
        }
        MDQuerySetMaxCount(query, CFIndex(CommandBarFileSearchSupport.candidateLimit))
        MDQuerySetSearchScope(query, liveScopes as CFArray, 0)
        guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        let count = MDQueryGetResultCount(query)
        var paths: [String] = []
        paths.reserveCapacity(min(count, CommandBarFileSearchSupport.candidateLimit))
        for index in 0..<count {
            guard let raw = MDQueryGetResultAtIndex(query, index) else { continue }
            let item = unsafeBitCast(raw, to: MDItem.self)
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String else { continue }
            paths.append(path)
        }
        // A name a person recognizes first, then the path, so two Macs with
        // the same files answer in the same order. Names are compared once
        // each, not once per comparison.
        let keyed = paths.map { (name: ($0 as NSString).lastPathComponent, path: $0) }
        return keyed.sorted {
            let byName = $0.name.localizedCaseInsensitiveCompare($1.name)
            return byName == .orderedSame ? $0.path < $1.path : byName == .orderedAscending
        }.map(\.path)
    }

    /// Stops the synchronous Spotlight query itself, not merely its callback.
    /// The queue is serial, so a slow old query can never overlap the text the
    /// person is typing now or keep working after the bar closes.
    private func stopActiveQuery() {
        activeQueryLock.withLock {
            cancellationGeneration &+= 1
            if let activeQuery { MDQueryStop(activeQuery.query) }
            activeQuery = nil
        }
    }

    /// Finder package status comes from the filesystem, so document bundles
    /// and future package types are sealed without maintaining an extension list.
    private static func isPackage(atPath path: String) -> Bool {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }

    /// A restored preference can point at something that moved or became a
    /// file. Only live, ordinary directories become Spotlight scopes.
    static func isSearchableDirectory(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        return !isPackage(atPath: path)
    }
}
