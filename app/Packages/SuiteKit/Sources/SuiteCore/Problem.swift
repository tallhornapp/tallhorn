import Foundation

/// A user-presentable failure: what happened, why, and what to do about it.
///
/// Every error that reaches the UI is mapped to a `Problem` first, so that views never show
/// raw driver or system error strings. Technical details go in `details` and appear under a
/// disclosure, never as the headline.
public struct Problem: Error, Sendable, Hashable {
    /// Short, specific title. Never just "Error". Example: "Can't reach cluster0.mongodb.net".
    public var title: String
    /// One or two sentences explaining the cause in plain language.
    public var message: String
    /// An actionable next step, if one exists. Example: "Check your IP access list in Atlas."
    public var recoverySuggestion: String?
    /// Raw technical details (server message, error code). Shown only on request.
    public var details: String?

    public init(title: String, message: String, recoverySuggestion: String? = nil, details: String? = nil) {
        self.title = title
        self.message = message
        self.recoverySuggestion = recoverySuggestion
        self.details = details
    }
}

extension Problem {
    /// A generic fallback when a more specific mapping doesn't exist yet. Keeps the original
    /// error text in `details` so nothing is lost.
    public static func unexpected(_ error: any Error) -> Problem {
        if let problem = error as? Problem { return problem }
        return Problem(
            title: String(localized: "suite.problem.somethingWentWrong", defaultValue: "Something went wrong"),
            message: String(
                localized: "suite.problem.theOperationCouldntBe", defaultValue: "The operation couldn't be completed."),
            details: String(describing: error)
        )
    }
}
