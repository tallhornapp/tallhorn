import BisonDomain
import BisonFeatures
import Foundation
import SuiteCore
import Synchronization

/// A `ConnectionFileAccess` for feature-model tests: bookmarks are the path's bytes, files can be "moved" or made to
/// fail, and every grant opened and released is counted.
public final class FakeConnectionFileAccess: ConnectionFileAccess {
    public struct Calls: Sendable, Equatable {
        /// Files bookmarked, by path.
        public var bookmarked: [String] = []
        /// The URI of each profile opened, in order.
        public var opened: [String] = []
        /// The SSH files (key, config) of each profile opened, in order (CONN-16).
        public var openedSSHFiles: [[String]] = []
        public var released = 0
        /// Grants opened and not released yet.
        public var held: Int { opened.count - released }
    }

    private struct State {
        var calls = Calls()
        var openError: (any Error)?
        var bookmarkError: (any Error)?
        var moves: [String: String] = [:]
        var holdOpen = false
        var openGate: CheckedContinuation<Void, Never>?
        var releaseWaiters: [(count: Int, waiter: ResumeOnce)] = []
    }

    private let state = Mutex(State())

    public init() {}

    public var calls: Calls { state.withLock { $0.calls } }

    /// Waits until at least `count` grants have been released in all (resumed as they are, or when the waiting test
    /// is cancelled; never spinning).
    public func waitUntilReleased(_ count: Int) async {
        let waiter = ResumeOnce()
        let released = state.withLock { state -> Bool in
            if state.calls.released >= count { return true }
            state.releaseWaiters.append((count, waiter))
            return false
        }
        if !released { await waiter.suspend() }
    }

    private func released() {
        let ready = state.withLock { state -> [ResumeOnce] in
            state.calls.released += 1
            let released = state.calls.released
            defer { state.releaseWaiters.removeAll { $0.count <= released } }
            return state.releaseWaiters.filter { $0.count <= released }.map(\.waiter)
        }
        for waiter in ready { waiter.resume() }
    }

    /// Makes the next `open` wait for `releaseOpen()`.
    public func holdNextOpen() { state.withLock { $0.holdOpen = true } }
    public var isHoldingOpen: Bool { state.withLock { $0.openGate != nil } }
    public func releaseOpen() {
        let gate = state.withLock { state -> CheckedContinuation<Void, Never>? in
            defer { state.openGate = nil }
            return state.openGate
        }
        gate?.resume()
    }

    /// Makes `open` (nil: stop) throw `error`.
    public func failOpening(with error: (any Error)?) { state.withLock { $0.openError = error } }
    public func failBookmarking(with error: (any Error)?) { state.withLock { $0.bookmarkError = error } }
    /// Makes the file at `path` resolve to `newPath`, as if it had been moved since it was bookmarked.
    public func move(_ path: String, to newPath: String) { state.withLock { $0.moves[path] = newPath } }

    /// The fake bookmark for a path.
    public static func bookmark(_ path: String) -> Data { Data(path.utf8) }

    public func bookmark(for url: URL) async throws -> Data {
        try state.withLock { state in
            if let error = state.bookmarkError { throw error }
            state.calls.bookmarked.append(url.path)
        }
        return Self.bookmark(url.path)
    }

    public func open(_ profile: ConnectionProfile) async throws -> ConnectionFileGrant {
        let hold = state.withLock { state -> Bool in
            state.calls.opened.append(profile.uri)
            state.calls.openedSSHFiles.append(profile.ssh?.filePaths ?? [])
            defer { state.holdOpen = false }
            return state.holdOpen
        }
        if hold {
            await withCheckedContinuation { continuation in state.withLock { $0.openGate = continuation } }
        }
        let (error, moves) = state.withLock { ($0.openError, $0.moves) }
        if let error {
            released()  // nothing stays open after a failure
            throw error
        }
        var uri = (try? MongoURI(parsing: profile.uri)) ?? MongoURI()
        var moved: [String: String] = [:]
        var refreshed: [String: Data] = [:]
        for file in ConnectionFile.allCases {
            guard let path = uri.path(of: file), profile.fileBookmarks[path] != nil, let newPath = moves[path] else {
                continue
            }
            uri.setPath(newPath, of: file)
            moved[path] = newPath
            refreshed[newPath] = Self.bookmark(newPath)
        }
        // The SSH key and config files (CONN-16) aren't in the URI: only their paths move.
        for path in profile.ssh?.filePaths ?? [] {
            guard profile.fileBookmarks[path] != nil, let newPath = moves[path] else { continue }
            moved[path] = newPath
            refreshed[newPath] = Self.bookmark(newPath)
        }
        return ConnectionFileGrant(
            uri: moved.isEmpty ? profile.uri : uri.string, movedPaths: moved, refreshedBookmarks: refreshed,
            release: { self.released() })
    }
}
