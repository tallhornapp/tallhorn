import Darwin
import Foundation
import SuiteTestSupport
import Testing

@testable import SuiteSSH

// The forward loop's decisions, without a server: which libssh2 call may run while a packet is half-sent, when the
// watchdog gives up on one, how long `poll` may sleep, and what it watches.

@Test(
    "a call whose repeat finished its packet stops blocking the others, even while it waits to read", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func finishedRepeatReleasesTheSession() {
    var halfSent = HalfSentCall()
    // A's read sent its window adjustment only in part: until that's finished, only the read may run.
    halfSent.noteReturned(.read(fd: 7), packetHalfSent: true)
    #expect(halfSent.mayCall(.read(fd: 7), due: false))
    #expect(!halfSent.mayCall(.write(fd: 8), due: true) && !halfSent.mayCall(.keepAlive, due: true))
    // The repeat finished it, then found nothing to read (EAGAIN): B's upload and A's next request go on.
    halfSent.noteReturned(.read(fd: 7), packetHalfSent: false)
    #expect(halfSent.call == nil)
    #expect(halfSent.mayCall(.write(fd: 8), due: true) && halfSent.mayCall(.write(fd: 7), due: true))
    #expect(!halfSent.mayCall(.read(fd: 7), due: false))
}

@Test(
    "a call that leaves part of a packet queued is the only one that may run, whatever it returned", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func halfSentCallOwnsTheSession() {
    var halfSent = HalfSentCall()
    halfSent.noteReturned(.write(fd: 3), packetHalfSent: false)
    #expect(halfSent.call == nil)
    // A read that returned data but half-sent a reply to the server on the way still owns libssh2's output buffer.
    halfSent.noteReturned(.read(fd: 3), packetHalfSent: true)
    #expect(halfSent.call == .read(fd: 3))
    // Another call finishing doesn't release it; a repeat that sends more, but not all, keeps it.
    halfSent.noteReturned(.write(fd: 4), packetHalfSent: false)
    halfSent.noteReturned(.read(fd: 3), packetHalfSent: true)
    #expect(halfSent.call == .read(fd: 3))
}

@Test(
    "the watchdog gives up only on a half-sent call that sends nothing with room on the socket", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func stalledRepeatsAreNoticed() {
    var halfSent = HalfSentCall()
    let grace = Duration.seconds(1)
    halfSent.noteReturned(.write(fd: 5), packetHalfSent: true)
    // The server isn't reading: no room, nothing sent. That's waiting, not stuck.
    halfSent.notePass(repeated: .write(fd: 5), hadRoom: false, sentAnything: false, now: .seconds(10))
    #expect(!halfSent.hasStalled(now: .seconds(30), grace: grace))
    // Room, and the repeat sent more of the packet: progress.
    halfSent.notePass(repeated: .write(fd: 5), hadRoom: true, sentAnything: true, now: .seconds(31))
    #expect(!halfSent.hasStalled(now: .seconds(40), grace: grace))
    // Room, and nothing sent: the repeat doesn't reach the packet. A second of that is enough.
    halfSent.notePass(repeated: .write(fd: 5), hadRoom: true, sentAnything: false, now: .seconds(41))
    halfSent.notePass(repeated: .write(fd: 5), hadRoom: true, sentAnything: false, now: .milliseconds(41_500))
    #expect(!halfSent.hasStalled(now: .milliseconds(41_999), grace: grace))
    #expect(halfSent.hasStalled(now: .seconds(42), grace: grace))
    // Progress starts over, and so does the call finishing.
    halfSent.notePass(repeated: .write(fd: 5), hadRoom: true, sentAnything: true, now: .seconds(43))
    #expect(!halfSent.hasStalled(now: .seconds(50), grace: grace))
    halfSent.notePass(repeated: .write(fd: 5), hadRoom: true, sentAnything: false, now: .seconds(51))
    halfSent.noteReturned(.write(fd: 5), packetHalfSent: false)
    halfSent.notePass(repeated: .write(fd: 5), hadRoom: true, sentAnything: false, now: .seconds(52))
    #expect(!halfSent.hasStalled(now: .seconds(60), grace: grace))

    // A packet left by a call that's done and never repeated (an open that got its channel while half-sending a
    // reply to the server) can't be finished at all.
    var orphan = HalfSentCall()
    orphan.noteReturned(.open(fd: 9), packetHalfSent: true)
    orphan.notePass(repeated: .open(fd: 9), hadRoom: true, sentAnything: false, now: .seconds(1))
    orphan.notePass(repeated: .open(fd: 9), hadRoom: true, sentAnything: false, now: .seconds(2))
    #expect(orphan.hasStalled(now: .seconds(2), grace: grace))
}

@Test(
    "poll sleeps until the next keep-alive, at most a second when asked to, and never past a stop", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func pollTimeouts() {
    func timeout(_ keepAlives: Bool, _ seconds: Int32, everySecond: Bool = false, stop: Duration? = nil) -> Int32 {
        SSHTunnelEngine.pollTimeout(
            keepAlives: keepAlives, secondsToNextKeepAlive: seconds, everySecond: everySecond, untilStopDeadline: stop)
    }
    #expect(timeout(true, 15) == 15_000)
    #expect(timeout(true, 0) == 1_000)
    #expect(timeout(false, 0) == -1)
    #expect(timeout(false, 0, everySecond: true) == 1_000)
    #expect(timeout(true, 15, everySecond: true) == 1_000)
    #expect(timeout(false, 0, stop: .milliseconds(250)) == 251)
    #expect(timeout(true, 15, stop: .milliseconds(-5)) == 1)
    // libssh2 counts from the wall clock: one set back weeks makes the next keep-alive look that far away.
    #expect(timeout(true, 3_000_000) == .max)
    #expect(timeout(true, .max) == .max)
}

@Test(
    "poll watches what a forward is waiting for, and nothing once its socket failed", .spec("CONN-16"),
    .timeLimit(.minutes(1)))
func pollEntries() {
    var forward = Forward(fd: 42, sourcePort: 1)
    func events(halfSent: PendingCall? = nil, stopping: Bool = false) -> Int16 {
        SSHTunnelEngine.pollEntry(for: forward, halfSent: halfSent, isStopping: stopping).events
    }
    #expect(SSHTunnelEngine.pollEntry(for: forward, halfSent: nil, isStopping: false).fd == 42)
    #expect(events() == Int16(POLLIN))
    // Bytes for the client: wait for room on its socket, unless a read on this forward is half-done.
    _ = forward.toClient.fill { raw in
        raw[0] = 1
        return 1
    }
    #expect(events() == Int16(POLLIN | POLLOUT))
    #expect(events(halfSent: .read(fd: 42)) == Int16(POLLIN))
    #expect(events(halfSent: .write(fd: 42)) == Int16(POLLOUT))
    #expect(events(halfSent: .read(fd: 41)) == Int16(POLLIN | POLLOUT))
    #expect(events(stopping: true) == Int16(POLLOUT))
    // A failed forward's dead socket would report itself ready on every call: it isn't watched at all.
    forward.failed = true
    let failed = SSHTunnelEngine.pollEntry(for: forward, halfSent: nil, isStopping: false)
    #expect(failed.fd == -1 && failed.events == 0)
}
