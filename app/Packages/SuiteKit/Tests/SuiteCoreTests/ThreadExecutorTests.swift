import Foundation
import Testing

@testable import SuiteCore

/// Only `isExecuting`/`isFinished` are read across threads, and Thread documents those as thread-safe.
private final class ThreadBox: @unchecked Sendable {
    let thread: Thread
    init(thread: Thread) { self.thread = thread }
}

private actor Pinned {
    let executor: ThreadExecutor
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }
    private(set) var order: [Int] = []

    init(executor: ThreadExecutor) { self.executor = executor }

    func record(_ value: Int) -> Bool {
        order.append(value)
        executor.checkIsolated()
        return executor.isCurrent && Thread.current.name == executor.name
    }

    func thread() -> ThreadBox { ThreadBox(thread: Thread.current) }
}

@Test("an actor on a ThreadExecutor always runs on that one thread, in order")
func pinnedActor() async {
    let executor = ThreadExecutor(name: "test.pinned")
    let actor = Pinned(executor: executor)
    for value in 0..<50 { #expect(await actor.record(value)) }
    #expect(await actor.order == Array(0..<50))
    #expect(!executor.isCurrent)
    #expect(executor.isIsolatingCurrentContext() == false)
}

@Test("concurrent callers are serialized onto the executor's thread")
func concurrentCallers() async {
    let actor = Pinned(executor: ThreadExecutor(name: "test.concurrent"))
    let allPinned = await withTaskGroup(of: Bool.self) { group in
        for value in 0..<200 { group.addTask { await actor.record(value) } }
        return await group.reduce(true) { $0 && $1 }
    }
    #expect(allPinned)
    #expect(await actor.order.sorted() == Array(0..<200))
}

@Test("the thread ends once the executor is released")
func releasesThread() async {
    var actor: Pinned? = Pinned(executor: ThreadExecutor(name: "test.release"))
    let thread = await actor!.thread().thread
    #expect(thread.isExecuting)
    actor = nil
    // The thread exits asynchronously after its last job; yield (no sleeping) until it has, with a deadline.
    let deadline = ContinuousClock.now + .seconds(5)
    while !thread.isFinished, ContinuousClock.now < deadline { await Task.yield() }
    #expect(thread.isFinished)
}

private struct Refused: Error {}

@Test("blocking work runs on its own named thread and returns its result or error")
func dedicatedThread() async throws {
    let name = try await DedicatedThread.run(name: "test.dedicated") { Thread.current.name ?? "" }
    #expect(name == "test.dedicated")
    await #expect(throws: Refused.self) { try await DedicatedThread.run(name: "test.fail") { throw Refused() } }
}
