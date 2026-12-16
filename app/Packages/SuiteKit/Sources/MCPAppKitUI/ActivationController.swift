import AppKit

/// The parts of `NSApplication` activation depends on. Tests pass a fake; the app uses
/// ``SystemApplication``.
public protocol ActivatableApplication: AnyObject {
    var isActive: Bool { get }
    var activationPolicy: NSApplication.ActivationPolicy { get }
    @discardableResult func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) -> Bool
    /// Cooperative activation (`NSApp.activate()`); the system may decline.
    func requestActivation()
    /// A second, still cooperative attempt through `NSRunningApplication`.
    func requestActivationFallback()
}

/// `NSApplication.shared` as an ``ActivatableApplication``.
public final class SystemApplication: ActivatableApplication {
    public init() {}

    public var isActive: Bool { NSApplication.shared.isActive }
    public var activationPolicy: NSApplication.ActivationPolicy { NSApplication.shared.activationPolicy() }

    @discardableResult
    public func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) -> Bool {
        NSApplication.shared.setActivationPolicy(policy)
    }

    public func requestActivation() {
        NSApplication.shared.activate()
    }

    public func requestActivationFallback() {
        NSRunningApplication.current.activate(from: NSWorkspace.shared.frontmostApplication ?? .current)
    }
}

/// How an activation request ended.
nonisolated public enum ActivationResult: Sendable, Hashable {
    /// The app is now active.
    case activated
    /// The app was already active.
    case alreadyActive
    /// The system declined; show a notification with a deep link instead.
    case declined
    /// Not attempted: the user is typing in the app.
    case suppressedWhileTyping
    /// Not attempted: an approval panel is on screen.
    case suppressedByApprovalPanel
    /// Not attempted: the app activated itself less than `minimumInterval` ago.
    case throttled

    /// Whether the app ended up frontmost (the `activated` flag tools report).
    public var isActive: Bool { self == .activated || self == .alreadyActive }
}

/// Brings the app forward on an agent's behalf, politely.
///
/// Activation has been cooperative since macOS 14, so it is best effort: the controller asks, waits
/// briefly, retries once, and reports whether it worked. It never activates while the user is typing
/// in the app or an approval panel is open, and at most once per `minimumInterval`.
///
/// Not generic over its clock: the optimizer in Swift 6.3 (Xcode 26.4) crashes specializing the implicit `deinit` of
/// this main-actor class when it's generic (`EarlyPerfInliner`, Release builds only).
public final class ActivationController {
    private let application: any ActivatableApplication
    /// Time since the controller was made, and a sleep, both on the injected clock.
    private let elapsed: () -> Duration
    private let sleep: (Duration) async throws -> Void
    private let minimumInterval: Duration
    private let settleDelay: Duration
    private let isUserTyping: () -> Bool
    private let isApprovalPanelOpen: () -> Bool
    /// When the last attempt started, as `elapsed()` then.
    private var lastAttempt: Duration?

    /// - Parameters:
    ///   - isUserTyping: whether a text field or editor in the app has keyboard focus.
    ///   - isApprovalPanelOpen: usually `ApprovalPanelPresenter.isShowingPanel`.
    ///   - settleDelay: how long to wait for the system before checking `isActive`.
    public init<C: Clock>(
        application: any ActivatableApplication = SystemApplication(), clock: C,
        minimumInterval: Duration = .seconds(3), settleDelay: Duration = .milliseconds(150),
        isUserTyping: @escaping () -> Bool, isApprovalPanelOpen: @escaping () -> Bool
    ) where C.Duration == Duration {
        self.application = application
        let origin = clock.now
        self.elapsed = { origin.duration(to: clock.now) }
        self.sleep = { try await clock.sleep(for: $0) }
        self.minimumInterval = minimumInterval
        self.settleDelay = settleDelay
        self.isUserTyping = isUserTyping
        self.isApprovalPanelOpen = isApprovalPanelOpen
    }

    /// Tries to bring the app forward. Promotes an `.accessory` app to `.regular` first, since
    /// accessory apps have no Dock icon and don't come forward reliably.
    public func activate() async -> ActivationResult {
        if application.isActive { return .alreadyActive }
        if isApprovalPanelOpen() { return .suppressedByApprovalPanel }
        if isUserTyping() { return .suppressedWhileTyping }
        let now = elapsed()
        if let lastAttempt, now - lastAttempt < minimumInterval { return .throttled }
        lastAttempt = now

        promoteToRegular()
        application.requestActivation()
        if await settled() { return .activated }
        application.requestActivationFallback()
        return await settled() ? .activated : .declined
    }

    /// Starts in the background (no Dock icon), for launches on an agent's behalf.
    @discardableResult
    public func enterBackground() -> Bool {
        application.setActivationPolicy(.accessory)
    }

    /// Becomes a regular app (Dock icon, menu bar), for example when the first window opens.
    @discardableResult
    public func promoteToRegular() -> Bool {
        guard application.activationPolicy != .regular else { return true }
        return application.setActivationPolicy(.regular)
    }

    private func settled() async -> Bool {
        do { try await sleep(settleDelay) } catch { return application.isActive }
        return application.isActive
    }
}
