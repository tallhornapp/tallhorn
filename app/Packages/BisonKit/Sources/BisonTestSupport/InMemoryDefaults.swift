import Foundation

/// Preferences in memory, for a model that saves some: what's set is read back, and no file is made.
///
/// A suite of the test's own (`UserDefaults(suiteName:)`) isn't enough for that: once it has been written to, an empty
/// file stays in ~/Library/Preferences for good, even when every key is removed again. It covers what a model does with
/// its own keys; it posts no change notification, so it isn't for `@AppStorage`.
// Safe to share: `values` is only touched while `lock` is held.
public final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    /// The suite this stands in for. Nothing is ever saved there.
    public static let suiteName = "tallhorn.tests.in-memory"

    private let lock = NSLock()
    private nonisolated(unsafe) var values: [String: Any] = [:]

    public init() {
        // The suite is never read or written: everything below stays in `values`.
        super.init(suiteName: Self.suiteName)!
    }

    /// The keys that hold a value, sorted.
    public var savedKeys: [String] { lock.withLock { values.keys.sorted() } }

    public override func object(forKey defaultName: String) -> Any? { lock.withLock { values[defaultName] } }

    public override func bool(forKey defaultName: String) -> Bool { object(forKey: defaultName) as? Bool ?? false }

    public override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { values[defaultName] = value }
    }

    public override func set(_ value: Bool, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }

    public override func removeObject(forKey defaultName: String) { set(nil as Any?, forKey: defaultName) }
}
