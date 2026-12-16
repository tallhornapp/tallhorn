import Foundation

/// Who started connecting (CONN-16). Only the user, working in Bison's own windows, may be asked to trust an SSH
/// server's host key no one trusted before. Every other connect (an agent's request, a link any app on the Mac can
/// open, a dashboard refreshing on its own) fails at once instead, so the question never shows up unasked for, and
/// never again after the user declined it.
public enum ConnectInitiator: Hashable, Sendable {
    /// The user, in the main window: the sidebar, the Query Builder, a dashboard they opened or refreshed.
    case user
    /// The user, in a sheet over the main window (the widget builder, by its id): the question shows in that sheet,
    /// since the window can't show another one over it.
    case userInSheet(UUID)
    /// Bison on its own: a dashboard's interval refresh.
    case background
    /// An AI agent's request: every MCP tool and app-control action.
    case agent
    /// A `tallhorn://open` link.
    case link

    /// Whether this connect may ask the user to trust a new SSH host key.
    public var mayAskUser: Bool {
        switch self {
        case .user, .userInSheet: true
        case .background, .agent, .link: false
        }
    }

    /// Who's behind the work the current task does, for what that work sets off without saying so: the widgets of a
    /// dashboard an agent opened, say, or a view's reaction to a selection an agent made. Agents' requests, links
    /// and Bison's own refreshes set it; work the user starts in Bison's windows leaves it at `.user`.
    @TaskLocal public static var current: ConnectInitiator = .user

    /// Runs `operation` on behalf of `initiator`: it's `current` there, and in every task started there. Unlike
    /// `$current.withValue`, which rethrows any error as `any Error`, it keeps `operation`'s error type.
    public static func run<Success, Failure: Error>(
        as initiator: ConnectInitiator, _ operation: () async throws(Failure) -> Success
    ) async throws(Failure) -> Success {
        let result: Result<Success, Failure> = await $current.withValue(initiator) {
            do throws(Failure) {
                return .success(try await operation())
            } catch {
                return .failure(error)
            }
        }
        return try result.get()
    }
}
