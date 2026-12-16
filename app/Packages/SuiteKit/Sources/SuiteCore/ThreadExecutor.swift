import Foundation

/// A `SerialExecutor` that runs every job on one dedicated thread, for thread-affine C libraries.
///
/// Give an actor one of these as its `unownedExecutor` (and keep a strong reference to it) and all its
/// synchronous code runs on that thread, in order. The thread lives exactly as long as the executor: jobs only
/// come from actors that retain it, so none can arrive after the thread exits.
public final class ThreadExecutor: SerialExecutor, @unchecked Sendable {
    /// Queue state shared with the thread. The thread captures this, never the executor, so dropping the last
    /// reference to the executor still shuts the thread down.
    private final class Queue: @unchecked Sendable {
        let condition = NSCondition()
        var jobs: [UnownedJob] = []  // guarded by `condition`
        var isShutDown = false  // guarded by `condition`
    }

    private let queue = Queue()
    private let thread: Thread
    public let name: String

    public init(name: String) {
        self.name = name
        let queue = self.queue
        let unowned = UnownedExecutorBox()
        thread = Thread {
            while true {
                queue.condition.lock()
                while queue.jobs.isEmpty && !queue.isShutDown { queue.condition.wait() }
                if queue.jobs.isEmpty {
                    queue.condition.unlock()
                    return
                }
                let job = queue.jobs.removeFirst()
                queue.condition.unlock()
                job.runSynchronously(on: unowned.executor!)
            }
        }
        thread.name = name
        thread.qualityOfService = .userInitiated
        unowned.executor = asUnownedSerialExecutor()
        thread.start()
    }

    /// Ends the thread once the jobs already queued have run.
    deinit {
        queue.condition.lock()
        queue.isShutDown = true
        queue.condition.signal()
        queue.condition.unlock()
    }

    public func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.condition.lock()
        queue.jobs.append(job)
        queue.condition.signal()
        queue.condition.unlock()
    }

    public func asUnownedSerialExecutor() -> UnownedSerialExecutor {
        UnownedSerialExecutor(ordinary: self)
    }

    /// Whether the caller is on this executor's thread.
    public var isCurrent: Bool { Thread.current == thread }

    public func checkIsolated() {
        precondition(isCurrent, "Expected to run on the \(name) thread")
    }

    public func isIsolatingCurrentContext() -> Bool? { isCurrent }
}

/// Carries the executor reference into the thread body, which is created before `self` is fully initialized.
private final class UnownedExecutorBox: @unchecked Sendable {
    var executor: UnownedSerialExecutor?  // written once, before the thread starts
}

/// Runs one piece of blocking work (a C call that may wait on DNS, disk or thread joins) on a fresh thread,
/// keeping it off both the main thread and Swift's cooperative pool.
public enum DedicatedThread {
    public static func run<T: Sendable>(
        name: String, _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread { continuation.resume(with: Result { try body() }) }
            thread.name = name
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }
}
