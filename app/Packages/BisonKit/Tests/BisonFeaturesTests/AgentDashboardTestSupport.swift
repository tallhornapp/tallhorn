import BisonDomain
import BisonMCP
import Foundation
import Synchronization
import Testing

@testable import BisonFeatures

/// A dashboard store with hooks: what a git pull, or the user, does while an agent's call is in flight, between its
/// policy's read and its tool's. Read and save hooks run before the store does; a create hook runs after the file was
/// created. Each gets the dashboard's id and how many reads (saves, creates) of it there have been.
final class HookedDashboards: DashboardStore {
    typealias Hook = @MainActor @Sendable (_ id: String, _ count: Int) async -> Void

    private struct State {
        var read: Hook?
        var save: Hook?
        var create: Hook?
        var reads: [String: Int] = [:]
        var saves: [String: Int] = [:]
    }

    let base: any DashboardStore
    private let state = Mutex(State())

    init(_ dashboards: [String: Dashboard]) { base = InMemoryDashboards(dashboards) }
    init(wrapping base: any DashboardStore) { self.base = base }

    func onRead(_ hook: @escaping Hook) { state.withLock { $0.read = hook } }
    func onSave(_ hook: @escaping Hook) { state.withLock { $0.save = hook } }
    func onCreate(_ hook: @escaping Hook) { state.withLock { $0.create = hook } }
    /// How many times dashboard `id` has been read.
    func reads(of id: String) -> Int { state.withLock { $0.reads[id, default: 0] } }

    func list() async throws -> [DashboardSummary] { try await base.list() }
    func read(_ id: String) async throws -> (dashboard: Dashboard, revision: DashboardRevision) {
        let (count, hook) = state.withLock { state in
            state.reads[id, default: 0] += 1
            return (state.reads[id, default: 0], state.read)
        }
        await hook?(id, count)
        return try await base.read(id)
    }
    func save(_ dashboard: Dashboard, id: String, replacing expected: DashboardRevision?) async throws
        -> DashboardRevision
    {
        let (count, hook) = state.withLock { state in
            state.saves[id, default: 0] += 1
            return (state.saves[id, default: 0], state.save)
        }
        await hook?(id, count)
        return try await base.save(dashboard, id: id, replacing: expected)
    }
    func create(_ dashboard: Dashboard) async throws -> String {
        let id = try await base.create(dashboard)
        await state.withLock { $0.create }?(id, 1)
        return id
    }
    func delete(_ id: String) async throws { try await base.delete(id) }
}

/// Dashboard `id` as the policy reads (and checks) it before an agent's call acts on it.
func checkedDashboard(_ id: String, in controller: WorkspaceAppController) async throws -> AppDashboard {
    try #require(await controller.dashboards().first { $0.id == id })
}
