import Foundation
import MCPPolicy
import SuiteTestSupport
import Testing

@Test("the sliding window admits N events per window and frees slots as they age out", .spec("MCP-35"))
func slidingWindow() {
    let clock = TestClock()
    let limiter = RateLimiter(limit: 3, per: .seconds(60), clock: clock)
    #expect(limiter.tryAcquire("a") && limiter.tryAcquire("a"))
    clock.advance(by: .seconds(30))
    #expect(limiter.tryAcquire("a"))
    #expect(!limiter.tryAcquire("a"))
    #expect(limiter.tryAcquire("b"))
    #expect(limiter.count(for: "a") == 3)
    clock.advance(by: .seconds(30))
    #expect(limiter.count(for: "a") == 1)
    #expect(limiter.tryAcquire("a") && limiter.tryAcquire("a"))
    #expect(!limiter.tryAcquire("a"))
    limiter.reset("a")
    #expect(limiter.count(for: "a") == 0)
    #expect(!RateLimiter(limit: -1, per: .seconds(1), clock: clock).tryAcquire("x"))
}

@Test("more than 5 denials in 60 s locks a client out for 5 minutes", .spec("MCP-24"))
func denialLockout() {
    let clock = TestClock()
    let lockout = DenialLockout(clock: clock)
    for _ in 0..<5 { #expect(!lockout.recordDenial("c")) }
    #expect(lockout.remaining(for: "c") == nil)
    #expect(lockout.recordDenial("c"))
    #expect(lockout.remaining(for: "c") == .seconds(300))
    clock.advance(by: .seconds(120))
    #expect(lockout.remaining(for: "c") == .seconds(180))
    clock.advance(by: .seconds(180))
    #expect(lockout.remaining(for: "c") == nil)
    #expect(lockout.remaining(for: "other") == nil)
}

@Test("denials spread over more than a minute never lock out; reset lifts a lockout")
func denialWindow() {
    let clock = TestClock()
    let lockout = DenialLockout(threshold: 2, window: .seconds(10), lockout: .seconds(60), clock: clock)
    for _ in 0..<5 {
        #expect(!lockout.recordDenial("c"))
        #expect(!lockout.recordDenial("c"))
        clock.advance(by: .seconds(11))
    }
    lockout.recordDenial("c")
    lockout.recordDenial("c")
    #expect(lockout.recordDenial("c"))
    for _ in 0..<2 { lockout.recordDenial("c") }
    // Denials while already locked out extend the lockout but don't report a new one.
    #expect(!lockout.recordDenial("c"))
    lockout.reset("c")
    #expect(lockout.remaining(for: "c") == nil)
}

private let cursor = Principal(clientName: "Cursor", transport: "http", credentialID: "t", sessionID: "s1")

@Test("timed grants expire on the injected clock", .spec("MCP-21"))
func timedGrants() {
    let clock = TestClock()
    let ledger = ApprovalLedger(clock: clock)
    #expect(!ledger.isGranted(cursor, scope: "write:c1"))
    ledger.record(.allowFor(.seconds(900)), principal: cursor, scope: "write:c1")
    #expect(ledger.isGranted(cursor, scope: "write:c1"))
    #expect(!ledger.isGranted(cursor, scope: "write:c2"))
    #expect(!ledger.isGranted(cursor, scope: nil))
    #expect(ledger.activeGrants.first?.remaining == .seconds(900))
    clock.advance(by: .seconds(899))
    #expect(ledger.isGranted(cursor, scope: "write:c1"))
    clock.advance(by: .seconds(1))
    #expect(ledger.activeGrants.isEmpty)
    #expect(!ledger.isGranted(cursor, scope: "write:c1"))
}

@Test("session grants hold for the principal's session only")
func sessionGrants() {
    let clock = TestClock()
    let ledger = ApprovalLedger(clock: clock)
    ledger.record(.allowForSession, principal: cursor, scope: "run:prod")
    ledger.record(.allowOnce, principal: cursor, scope: "other")
    ledger.record(.deny, principal: cursor, scope: "other")
    ledger.record(.allowForSession, principal: cursor, scope: nil)
    #expect(ledger.isGranted(cursor, scope: "run:prod"))
    var nextSession = cursor
    nextSession.sessionID = "s2"
    #expect(!ledger.isGranted(nextSession, scope: "run:prod"))
    #expect(ledger.activeGrants.map(\.scope) == ["run:prod"])
    #expect(ledger.activeGrants.first?.sessionID == "s1")
    ledger.endSession("s1")
    #expect(!ledger.isGranted(cursor, scope: "run:prod"))

    ledger.grant(cursor, scope: "a", for: .seconds(60))
    ledger.grantForSession(cursor, scope: "b")
    let claude = Principal(clientName: "Claude Code", transport: "http")
    ledger.grant(claude, scope: "a", for: .seconds(60))
    ledger.endSession("unrelated")
    #expect(ledger.activeGrants.count == 3)
    ledger.revoke(cursor)
    #expect(ledger.activeGrants.map(\.principalKey) == [claude.key])
    ledger.revokeAll()
    #expect(ledger.activeGrants.isEmpty)
}
