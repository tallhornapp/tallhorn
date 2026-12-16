/// The lifecycle of anything a view waits for. Feature models expose `Loadable` values and
/// views render every case — empty, loading, loaded and failed states are all designed.
public enum Loadable<Value> {
    case idle
    /// `progress` is `nil` for indeterminate work, or a fraction in `0...1`.
    case loading(progress: Double?)
    case loaded(Value)
    case failed(Problem)

    public var value: Value? {
        if case .loaded(let value) = self { return value }
        return nil
    }

    public var problem: Problem? {
        if case .failed(let problem) = self { return problem }
        return nil
    }

    public var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    /// Transforms the loaded value, keeping every other state as is.
    public func map<T>(_ transform: (Value) throws -> T) rethrows -> Loadable<T> {
        switch self {
        case .idle: .idle
        case .loading(let progress): .loading(progress: progress)
        case .loaded(let value): .loaded(try transform(value))
        case .failed(let problem): .failed(problem)
        }
    }
}

extension Loadable: Sendable where Value: Sendable {}
extension Loadable: Equatable where Value: Equatable {}
extension Loadable: Hashable where Value: Hashable {}
