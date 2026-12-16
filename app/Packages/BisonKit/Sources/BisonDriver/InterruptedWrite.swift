import Foundation
import MongoCore
import SuiteCore

/// A write as the user started it, for saying what an interruption may have left behind (EDT-05, EDT-06, AGG-03).
struct WriteKind: Sendable, Hashable {
    enum Operation: Sendable, Hashable {
        case insert
        case update
        case delete
        /// A pipeline ending in `$out` or `$merge`.
        case aggregate
    }

    var operation: Operation
    /// Can change more than one document: `multi`, several documents to insert, a write stage.
    var affectsMany: Bool
}

/// A write that reached the server and stopped before it said what it did: cancelled after it was sent, stopped at
/// its time limit, cut off by the server or the network. Part of it may have been applied, so it says so plainly:
/// "The update was cancelled" alone would have the user run an `updateMany({}, {$inc: …})` again and apply it twice.
/// (A write cancelled before it was sent throws `CancellationError`: nothing happened.)
enum InterruptedWrite {
    enum Cause: Sendable, Hashable {
        case cancelled
        case timeLimit
        case connectionLost
        case interrupted
    }

    /// How `error` stopped a write that had been sent, or nil when its outcome is known (it failed before running,
    /// or its reply said what happened). `cancelled`: the calling task was cancelled, so a kill is what interrupted it.
    static func cause(of error: MongoError, cancelled: Bool) -> Cause? {
        switch error.interruption {
        case nil: nil
        case .interrupted?: cancelled ? .cancelled : .interrupted
        case .timeLimit?: .timeLimit
        case .connectionLost?: .connectionLost
        }
    }

    /// The problem for `kind` stopped by `cause`. For an insert of several batches, `insertedAtLeast` is how many the
    /// server confirmed before the batch whose outcome isn't known.
    static func problem(
        _ kind: WriteKind, cause: Cause, details: String?, insertedAtLeast: (count: Int64, total: Int)? = nil
    ) -> Problem {
        let effect: String
        if let inserted = insertedAtLeast, inserted.count > 0 {
            effect = atLeastInserted(inserted.count, of: inserted.total)
        } else if kind.affectsMany {
            effect = manyEffect(kind.operation)
        } else {
            effect = String(
                localized: "interruptedWrite.mayOrMayNotHaveBeenApplied",
                defaultValue: "The change may or may not have been applied.")
        }
        return Problem(
            title: title(kind.operation), message: [explanation(cause), effect].joined(separator: " "),
            recoverySuggestion: recovery(affectsMany: kind.affectsMany || insertedAtLeast != nil), details: details)
    }

    /// An insert of several batches cancelled between two of them: what went in is known exactly.
    static func cancelledBetweenBatches(inserted: Int64, of total: Int) -> Problem {
        Problem(
            title: title(.insert),
            message: String(
                localized: "interruptedWrite.insertedBeforeCancel",
                defaultValue: "\(inserted) of \(total) documents were inserted before it was cancelled."),
            recoverySuggestion: recovery(affectsMany: true))
    }

    /// "At least N of M documents were inserted, and more may have been."
    static func atLeastInserted(_ inserted: Int64, of total: Int) -> String {
        String(
            localized: "interruptedWrite.atLeastInserted",
            defaultValue: "At least \(inserted) of \(total) documents were inserted, and more may have been.")
    }

    private static func title(_ operation: WriteKind.Operation) -> String {
        switch operation {
        case .insert:
            String(localized: "interruptedWrite.insertInterrupted", defaultValue: "The insert was interrupted")
        case .update:
            String(localized: "interruptedWrite.updateInterrupted", defaultValue: "The update was interrupted")
        case .delete:
            String(localized: "interruptedWrite.deleteInterrupted", defaultValue: "The delete was interrupted")
        case .aggregate:
            String(localized: "interruptedWrite.pipelineInterrupted", defaultValue: "The pipeline was interrupted")
        }
    }

    private static func explanation(_ cause: Cause) -> String {
        switch cause {
        case .cancelled:
            String(
                localized: "interruptedWrite.cancelledAfterSending",
                defaultValue: "It was cancelled after it reached the server.")
        case .timeLimit:
            String(
                localized: "interruptedWrite.stoppedAtTimeLimit",
                defaultValue: "The server stopped it when it reached the time limit.")
        case .connectionLost:
            String(
                localized: "interruptedWrite.connectionLost",
                defaultValue: "The connection to the server was lost before it answered.")
        case .interrupted:
            String(
                localized: "interruptedWrite.serverStoppedIt",
                defaultValue: "The server stopped it before it finished.")
        }
    }

    private static func manyEffect(_ operation: WriteKind.Operation) -> String {
        switch operation {
        case .insert:
            String(
                localized: "interruptedWrite.someMayBeInserted",
                defaultValue: "Some documents may already have been inserted.")
        case .update:
            String(
                localized: "interruptedWrite.someMayBeChanged",
                defaultValue: "Some documents may already have been changed.")
        case .delete:
            String(
                localized: "interruptedWrite.someMayBeDeleted",
                defaultValue: "Some documents may already have been deleted.")
        case .aggregate:
            String(
                localized: "interruptedWrite.someMayBeWritten",
                defaultValue: "Some documents may already have been written to its output collection.")
        }
    }

    private static func recovery(affectsMany: Bool) -> String {
        affectsMany
            ? String(
                localized: "interruptedWrite.checkCollection",
                defaultValue: "Check the collection before running it again.")
            : String(
                localized: "interruptedWrite.checkDocument", defaultValue: "Check the document before trying again.")
    }
}
