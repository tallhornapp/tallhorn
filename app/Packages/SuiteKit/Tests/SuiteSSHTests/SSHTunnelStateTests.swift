import Foundation
import SuiteTestSupport
import Testing

@testable import SuiteSSH

private let key = SSHHostKey(blob: Data([0, 0, 0, 1, 0x61]))

private let allStates: [SSHTunnelState] = [
    .idle, .connecting, .authenticating(hostKey: key), .ready(localPort: 1, hostKey: key), .failed(.cancelled),
    .closed,
]

@Test(
    "the state machine only allows forward steps and ends in failed or closed", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func stateTransitions() {
    let legal: Set<String> = [
        "idle>connecting", "idle>closed", "connecting>authenticating", "connecting>failed", "connecting>closed",
        "authenticating>ready", "authenticating>failed", "authenticating>closed", "ready>failed", "ready>closed",
    ]
    func name(_ state: SSHTunnelState) -> String {
        switch state {
        case .idle: "idle"
        case .connecting: "connecting"
        case .authenticating: "authenticating"
        case .ready: "ready"
        case .failed: "failed"
        case .closed: "closed"
        }
    }
    for from in allStates {
        for to in allStates {
            #expect(from.canTransition(to: to) == legal.contains("\(name(from))>\(name(to))"), "\(from) → \(to)")
        }
    }
    #expect(allStates.filter(\.isTerminal).count == 2)
    #expect(SSHTunnelState.ready(localPort: 4242, hostKey: key).localPort == 4242)
    #expect(SSHTunnelState.connecting.localPort == nil)
}

@Test(
    "the broadcaster replays the current state, orders updates and finishes on a terminal state",
    .timeLimit(.minutes(1)))
func broadcasterStreams() async {
    let broadcaster = SSHStateBroadcaster()
    let first = broadcaster.stream()
    #expect(broadcaster.update(.connecting))
    #expect(!broadcaster.update(.ready(localPort: 1, hostKey: key)))  // skipping authenticating is illegal
    let second = broadcaster.stream()
    #expect(broadcaster.update(.authenticating(hostKey: key)))
    #expect(broadcaster.update(.ready(localPort: 7, hostKey: key)))
    #expect(broadcaster.update(.closed))
    #expect(!broadcaster.update(.connecting))
    #expect(broadcaster.state == .closed)

    var seenFirst: [SSHTunnelState] = []
    for await state in first { seenFirst.append(state) }
    #expect(
        seenFirst == [
            .idle, .connecting, .authenticating(hostKey: key), .ready(localPort: 7, hostKey: key), .closed,
        ])
    var seenSecond: [SSHTunnelState] = []
    for await state in second { seenSecond.append(state) }
    #expect(seenSecond == [.connecting, .authenticating(hostKey: key), .ready(localPort: 7, hostKey: key), .closed])

    var late: [SSHTunnelState] = []
    for await state in broadcaster.stream() { late.append(state) }
    #expect(late == [.closed])
}

@Test("a subscriber that stops listening is dropped", .timeLimit(.minutes(1)))
func broadcasterDropsCancelledSubscribers() async {
    let broadcaster = SSHStateBroadcaster()
    let task = Task {
        for await state in broadcaster.stream() where state == .connecting { return true }
        return false
    }
    // Give the subscriber a state it is waiting for, then more updates after it has gone away.
    broadcaster.update(.connecting)
    #expect(await task.value)
    broadcaster.update(.failed(.cancelled))
    #expect(broadcaster.state == .failed(.cancelled))
}

@Test("waiting for the end returns once a terminal state arrives, or at once after one", .timeLimit(.minutes(1)))
func broadcasterWaitsForTheEnd() async {
    let broadcaster = SSHStateBroadcaster()
    broadcaster.update(.connecting)
    let waiter = Task {
        await broadcaster.waitUntilTerminal()
        return broadcaster.state
    }
    broadcaster.update(.authenticating(hostKey: key))
    broadcaster.update(.failed(.cancelled))
    #expect(await waiter.value == .failed(.cancelled))
    await broadcaster.waitUntilTerminal()
    #expect(broadcaster.state == .failed(.cancelled))
}

@Test("the byte buffer keeps FIFO order across partial reads, writes and compaction", .timeLimit(.minutes(1)))
func byteBufferFIFO() {
    var buffer = ByteBuffer(capacity: 8)
    #expect(buffer.isEmpty)
    #expect(buffer.hasSpace)
    let filled = buffer.fill { raw in
        for index in 0..<6 { raw[index] = UInt8(index) }
        return 6
    }
    #expect(filled == 6)
    #expect(buffer.count == 6)
    var drained: [UInt8] = []
    #expect(
        buffer.drain { raw in
            drained += raw.prefix(4)
            return 4
        } == 4)
    #expect(drained == [0, 1, 2, 3])
    // Only 2 bytes remain at the end; filling compacts them to the front and offers 6 free bytes.
    var offered = 0
    let appended = buffer.fill { raw in
        offered = raw.count
        raw[0] = 9
        return 1
    }
    #expect(appended == 1)
    #expect(offered == 6)
    #expect(buffer.count == 3)
    #expect(buffer.fill { _ in 0 } == 0)  // EOF passes through untouched
    #expect(buffer.fill { _ in -1 } == -1)  // errors too
    #expect(buffer.drain { _ in -37 } == -37)
    drained = []
    #expect(
        buffer.drain { raw in
            drained += raw
            return raw.count
        } == 3)
    #expect(drained == [4, 5, 9])
    #expect(buffer.isEmpty)
    #expect(buffer.fill { raw in raw.count } == 8)
    #expect(!buffer.hasSpace)
}
