import BisonScript
import Foundation
import Synchronization

/// Collects console lines from a script's thread; the model copies them onto the main actor in batches. Keeps the
/// newest lines (the end of a run matters most) and stops listing database calls after a while, so a loop that
/// queries thousands of times can't bury what the script printed.
nonisolated final class ConsoleBuffer: Sendable {
    /// Lines kept; older ones are dropped, with a note saying how many.
    static let limit = 5_000
    /// Database calls listed per run before they're summarized.
    static let callLimit = 200

    private struct State {
        var entries: [ConsoleEntry] = []
        var nextID = 1
        var flushScheduled = false
        var dropped = 0
        var calls = 0
        var callsHidden = false
    }

    private let state = Mutex(State())

    /// Adds a line; returns true when the caller should schedule a flush (one isn't already pending).
    @discardableResult
    func add(_ kind: ConsoleEntry.Kind, _ text: String) -> Bool {
        state.withLock { state in
            if kind == .call {
                state.calls += 1
                if state.calls > Self.callLimit {
                    guard !state.callsHidden else { return false }
                    state.callsHidden = true
                    Self.append(
                        .call,
                        String(
                            localized: "queryBuilder.callsHidden",
                            defaultValue: "Further database calls aren't listed; what the script prints still is."),
                        to: &state)
                    return Self.schedule(&state)
                }
            }
            Self.append(kind, Self.truncated(text), to: &state)
            if state.entries.count > Self.limit {
                let excess = state.entries.count - Self.limit
                state.entries.removeFirst(excess)
                state.dropped += excess
            }
            return Self.schedule(&state)
        }
    }

    /// Keeps one line readable and the console's memory bounded (a printed 16 MB document stays 10,000 characters).
    static func truncated(_ text: String, limit: Int = 10_000) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit))
            + String(
                localized: "queryBuilder.lineTruncated", defaultValue: "… (\(text.count - limit) more characters)")
    }

    private static func append(_ kind: ConsoleEntry.Kind, _ text: String, to state: inout State) {
        state.entries.append(ConsoleEntry(id: state.nextID, kind: kind, text: text))
        state.nextID += 1
    }

    private static func schedule(_ state: inout State) -> Bool {
        defer { state.flushScheduled = true }
        return !state.flushScheduled
    }

    /// The lines so far, led by a note when older ones were dropped; the next `add` schedules a new flush.
    var entries: [ConsoleEntry] {
        state.withLock { state in
            state.flushScheduled = false
            guard state.dropped > 0 else { return state.entries }
            let note = ConsoleEntry(
                id: 0, kind: .warning,
                text: String(
                    localized: "queryBuilder.earlierLinesHidden",
                    defaultValue: "\(state.dropped) earlier lines aren't shown."))
            return [note] + state.entries
        }
    }

    func reset() {
        state.withLock { $0 = State() }
    }
}
