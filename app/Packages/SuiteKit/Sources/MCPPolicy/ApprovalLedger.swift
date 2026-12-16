import Foundation
import Synchronization

/// Standing approvals: "allow this client for 15 minutes" or "for this session", per scope.
///
/// Grants belong to a principal (`Principal.key`) and a scope string chosen by the policy (for example
/// `write:<connection>`), and within the principal to one client: its session, or for stateless clients, which have
/// no session, the client's self-reported name and version. Every client holding a credential shares
/// `Principal.key`, so a grant one of them earned never covers the others. Session grants end with the session; a
/// stateless client's "session" grant lasts `sessionlessGrantDuration`, never until relaunch.
public final class ApprovalLedger<C: Clock>: Sendable where C.Duration == Duration {
    /// A grant as shown in settings.
    public struct Grant: Sendable, Hashable {
        public var principalKey: String
        public var scope: String
        /// `nil` for session grants.
        public var remaining: Duration?
        public var sessionID: String?
    }

    /// How long a stateless client's "for this session" grant lasts.
    public static var defaultSessionlessGrantDuration: Duration { .seconds(15 * 60) }

    private struct Key: Hashable {
        var principal: String
        var scope: String
        /// The client within the principal: `session:<id>` or `client:<name>|<version>`.
        var holder: String
    }

    private enum Expiry {
        case at(C.Instant)
        case session(String)
    }

    private let clock: C
    public let sessionlessGrantDuration: Duration
    private let grants = Mutex<[Key: Expiry]>([:])

    public init(clock: C, sessionlessGrantDuration: Duration = defaultSessionlessGrantDuration) {
        self.clock = clock
        self.sessionlessGrantDuration = sessionlessGrantDuration
    }

    /// Allows `principal`'s client in `scope` for `duration`.
    public func grant(_ principal: Principal, scope: String, for duration: Duration) {
        let expiry = clock.now.advanced(by: duration)
        grants.withLock { $0[Self.key(principal, scope)] = .at(expiry) }
    }

    /// Allows `principal`'s client in `scope` until its session ends, or for `sessionlessGrantDuration` when it has
    /// no session.
    public func grantForSession(_ principal: Principal, scope: String) {
        guard let sessionID = principal.sessionID else {
            return grant(principal, scope: scope, for: sessionlessGrantDuration)
        }
        grants.withLock { $0[Self.key(principal, scope)] = .session(sessionID) }
    }

    /// Records the standing part of an answer, if any.
    public func record(_ answer: ConfirmationAnswer, principal: Principal, scope: String?) {
        guard let scope else { return }
        switch answer {
        case .allowFor(let duration): grant(principal, scope: scope, for: duration)
        case .allowForSession: grantForSession(principal, scope: scope)
        case .allowOnce, .deny: break
        }
    }

    /// Whether a live grant covers `principal`'s client in `scope`.
    public func isGranted(_ principal: Principal, scope: String?) -> Bool {
        guard let scope else { return false }
        let now = clock.now
        return grants.withLock { grants in
            let key = Self.key(principal, scope)
            switch grants[key] {
            case .at(let expiry):
                if now < expiry { return true }
                grants[key] = nil
                return false
            case .session(let sessionID):
                return sessionID == principal.sessionID
            case nil:
                return false
            }
        }
    }

    /// Drops every grant of `principal`.
    public func revoke(_ principal: Principal) {
        grants.withLock { grants in grants = grants.filter { $0.key.principal != principal.key } }
    }

    /// Drops session grants tied to `sessionID` (the session ended).
    public func endSession(_ sessionID: String) {
        grants.withLock { grants in
            grants = grants.filter { entry in
                if case .session(let id) = entry.value, id == sessionID { return false }
                return true
            }
        }
    }

    /// Drops every grant (the user revoked all agent approvals, or replaced the credential clients use).
    public func revokeAll() {
        grants.withLock { $0.removeAll() }
    }

    /// Live grants, sorted by principal and scope.
    public var activeGrants: [Grant] {
        let now = clock.now
        return grants.withLock { grants in
            grants.compactMap { key, expiry -> Grant? in
                switch expiry {
                case .at(let instant):
                    guard now < instant else { return nil }
                    return Grant(principalKey: key.principal, scope: key.scope, remaining: now.duration(to: instant))
                case .session(let id):
                    return Grant(principalKey: key.principal, scope: key.scope, sessionID: id)
                }
            }
        }
        .sorted { ($0.principalKey, $0.scope) < ($1.principalKey, $1.scope) }
    }

    private static func key(_ principal: Principal, _ scope: String) -> Key {
        // Stateless clients are told apart only by what they say they are. That's no proof (a client can claim
        // another's name, and share its grant until it expires), but an honest one is asked for itself instead of
        // riding on whatever another client sharing the token was allowed.
        let holder =
            principal.sessionID.map { "session:\($0)" }
            ?? "client:\(principal.clientName)|\(principal.clientVersion ?? "")"
        return Key(principal: principal.key, scope: scope, holder: holder)
    }
}
