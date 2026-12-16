import BisonDomain
import MongoCore

/// Connection string options the driver would ignore (QA F-M2-8: `retryWrite=true` was accepted without a word, and
/// did nothing).
public enum ConnectionStringCheck {
    public struct IgnoredOption: Hashable, Sendable {
        public var name: String
        /// The documented option it most likely misspells.
        public var suggestion: String?
    }

    /// The options in `uri` that libmongoc doesn't read, in order.
    public static func ignoredOptions(in uri: MongoURI) -> [IgnoredOption] {
        uri.options.compactMap { option in
            URIOptions.isSupported(option.key)
                ? nil : IgnoredOption(name: option.key, suggestion: URIOptions.suggestion(for: option.key))
        }
    }
}
