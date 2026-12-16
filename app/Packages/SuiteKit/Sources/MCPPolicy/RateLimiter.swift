import Foundation
import Synchronization

/// A sliding-window limit: at most `limit` events per `window` for each key.
public final class RateLimiter<C: Clock>: Sendable where C.Duration == Duration {
    public let limit: Int
    public let window: Duration
    private let clock: C
    private let events = Mutex<[String: [C.Instant]]>([:])

    public init(limit: Int, per window: Duration, clock: C) {
        self.limit = max(0, limit)
        self.window = window
        self.clock = clock
    }

    /// Records an event for `key` if it fits in the window. Returns whether it was allowed.
    public func tryAcquire(_ key: String) -> Bool {
        let now = clock.now
        return events.withLock { events in
            var recent = Self.prune(events[key] ?? [], now: now, window: window)
            defer { events[key] = recent.isEmpty ? nil : recent }
            guard recent.count < limit else { return false }
            recent.append(now)
            return true
        }
    }

    /// Events for `key` still inside the window.
    public func count(for key: String) -> Int {
        let now = clock.now
        return events.withLock { Self.prune($0[key] ?? [], now: now, window: window).count }
    }

    /// Forgets `key`.
    public func reset(_ key: String) {
        _ = events.withLock { $0.removeValue(forKey: key) }
    }

    static func prune(_ instants: [C.Instant], now: C.Instant, window: Duration) -> [C.Instant] {
        instants.filter { $0.duration(to: now) < window }
    }
}

/// Auto-denies a key for `lockout` once it collects more than `threshold` denials within
/// `window` (for example more than 5 denials in 60 s → denied for 5 minutes).
public final class DenialLockout<C: Clock>: Sendable where C.Duration == Duration {
    public let threshold: Int
    public let window: Duration
    public let lockout: Duration
    private let clock: C

    private struct State {
        var denials: [String: [C.Instant]] = [:]
        var lockedUntil: [String: C.Instant] = [:]
    }

    private let state = Mutex(State())

    public init(
        threshold: Int = 5, window: Duration = .seconds(60), lockout: Duration = .seconds(300), clock: C
    ) {
        self.threshold = threshold
        self.window = window
        self.lockout = lockout
        self.clock = clock
    }

    /// Records a denial. Returns `true` when this denial started a lockout.
    @discardableResult
    public func recordDenial(_ key: String) -> Bool {
        let now = clock.now
        return state.withLock { state in
            var recent = RateLimiter<C>.prune(state.denials[key] ?? [], now: now, window: window)
            recent.append(now)
            guard recent.count > threshold else {
                state.denials[key] = recent
                return false
            }
            state.denials[key] = nil
            let alreadyLocked = state.lockedUntil[key].map { now < $0 } ?? false
            state.lockedUntil[key] = now.advanced(by: lockout)
            return !alreadyLocked
        }
    }

    /// Time left on `key`'s lockout, or `nil` when it isn't locked out.
    public func remaining(for key: String) -> Duration? {
        let now = clock.now
        return state.withLock { state in
            guard let until = state.lockedUntil[key] else { return nil }
            guard now < until else {
                state.lockedUntil[key] = nil
                return nil
            }
            return now.duration(to: until)
        }
    }

    /// Lifts a lockout and forgets past denials (the user chose to trust the client again).
    public func reset(_ key: String) {
        state.withLock { state in
            state.denials[key] = nil
            state.lockedUntil[key] = nil
        }
    }
}
