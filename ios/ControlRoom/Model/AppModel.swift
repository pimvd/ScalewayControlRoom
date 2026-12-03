import ControlRoomKit
import Foundation

struct KeyProblem: Identifiable, Hashable {
    enum Area { case instances, serverless, other }
    var keyID: String
    var area: Area
    var message: String
    /// Scaleway's raw answer, when it is the reason.
    var response: APIResponse?
    var id: String { "\(keyID)-\(area)" }

    init(keyID: String, area: Area, problem: Problem) {
        self.keyID = keyID
        self.area = area
        message = problem.text
        response = problem.response
    }
}

/// The app's state: the keys, what they can see, and the actions on it.
@MainActor
@Observable
final class AppModel {
    private(set) var keys: [APIKey] = []
    private(set) var loaded = false
    private(set) var servers: [Listed<Server>] = []
    private(set) var serverless: [Listed<ServerlessApp>] = []
    /// Everything else, loaded when the Other tab asks for it.
    private(set) var resources: [Listed<Resource>] = []
    private(set) var projectNames: [String: String] = [:]
    private(set) var loadingResources = false
    private(set) var problems: [KeyProblem] = []
    /// "zone/commercialType" → price per hour.
    private(set) var prices: [String: Double] = [:]
    private(set) var refreshing = false
    /// The job runs the screens have loaded, by run ID: a run's logs and
    /// metrics screens start on its window.
    private(set) var jobRuns: [String: JobRun] = [:]
    /// Scaleway's open incidents in the regions of what the keys see.
    private(set) var incidents: [Incident] = []

    private let store = KeyStore()
    private var pricedZones = Set<Zone>()
    private var poll: Task<Void, Never>?

    func label(of keyID: String) -> String {
        keys.first { $0.id == keyID }?.label ?? ""
    }

    func price(of server: Server) -> Double? {
        prices["\(server.zone.rawValue)/\(server.commercialType)"]
    }

    /// Where a resource's logs and metrics are, which keys see it, and the
    /// server when it is an instance (for the setup guide).
    struct CockpitResource {
        var target: CockpitTarget
        var keyIDs: [String]
        var server: Server?
    }

    func remember(_ runs: [JobRun]) {
        for run in runs { jobRuns[run.id] = run }
    }

    /// The period a logs or metrics screen starts on: a job run's own window,
    /// else the last hour.
    func startPeriod(_ kind: LogKind, _ id: String) -> Period {
        guard kind == .jobRun, let run = jobRuns[jobAndRun(id).run] else { return Period() }
        let window = run.logWindow()
        return Period(from: window.from, to: window.to)
    }

    func cockpitResource(_ kind: LogKind, _ id: String) -> CockpitResource? {
        switch kind {
        case .instance:
            guard let listed = servers.first(where: { $0.id == id }) else { return nil }
            let server = listed.item
            return CockpitResource(target: CockpitTarget(projectID: server.project, region: server.zone.region, resourceID: id),
                                   keyIDs: listed.keyIDs, server: server)
        case .serverless:
            guard let listed = serverless.first(where: { $0.id == id }) else { return nil }
            return CockpitResource(target: listed.item.cockpitTarget, keyIDs: listed.keyIDs, server: nil)
        case .resource:
            guard let listed = resources.first(where: { $0.id == id }), let target = listed.item.cockpitTarget else { return nil }
            return CockpitResource(target: target, keyIDs: listed.keyIDs, server: nil)
        case .jobRun:
            // Cockpit labels a run's logs and metrics with the run's ID.
            let (job, run) = jobAndRun(id)
            guard let listed = serverless.first(where: { $0.id == job }) else { return nil }
            let app = listed.item
            return CockpitResource(target: CockpitTarget(projectID: app.projectID, region: app.region, resourceID: run),
                                   keyIDs: listed.keyIDs, server: nil)
        }
    }

    /// The keys the resources were last listed for.
    private var resourcesListedFor: [String]?

    /// Lists every other resource the first time the Other tab is shown, and
    /// again when the keys change; pulling the list refreshes it.
    func loadResourcesIfNeeded() async {
        if resourcesListedFor != keys.map(\.id) { await refreshResources() }
    }

    /// Lists every other resource of every key: some 170 requests per key,
    /// so not with every refresh. In a task of its own: opening a resource or
    /// leaving the tab cancels the view's task, and a cancelled listing would
    /// replace the list with the part that had loaded.
    func refreshResources() async {
        await Task { await listAllResources() }.value
    }

    private func listAllResources() async {
        guard !loadingResources else { return }
        loadingResources = true
        defer { loadingResources = false }
        let current = keys
        let results = await withTaskGroup(of: (keyID: String, resources: [Resource], problem: Problem?, names: [String: String]).self) { group in
            for key in current {
                group.addTask {
                    let api = client(for: key)
                    async let names = (try? await api.projectNames()) ?? [:]
                    let listed = await listResources(api)
                    return (key.id, listed.resources, listed.problem, await names)
                }
            }
            var all: [String: (keyID: String, resources: [Resource], problem: Problem?, names: [String: String])] = [:]
            for await result in group { all[result.keyID] = result }
            return current.compactMap { all[$0.id] }
        }
        resources = mergeByID(results.map { (keyID: $0.keyID, items: $0.resources) })
        resourcesListedFor = current.map(\.id)
        projectNames = results.reduce(into: [:]) { names, result in names.merge(result.names) { first, _ in first } }
        problems = problems.filter { $0.area != .other }
            + results.compactMap { result in result.problem.map { KeyProblem(keyID: result.keyID, area: .other, problem: $0) } }
    }

    // MARK: Keys

    func load() {
        keys = (try? store.load()) ?? []
        loaded = true
    }

    func add(_ key: APIKey) async throws {
        let next = keys.filter { $0.id != key.id } + [key]
        try store.save(next)
        keys = next
        await refresh()
    }

    func remove(_ key: APIKey) async {
        let next = keys.filter { $0.id != key.id }
        try? store.save(next, removed: [key])
        keys = next
        await refresh()
    }

    // MARK: Listing

    private struct Listing: Sendable {
        var keyID: String
        var servers: [Server]
        var serversProblem: Problem?
        var apps: [ServerlessApp]
        var appsProblem: Problem?
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let current = keys
        let listings = await withTaskGroup(of: Listing.self) { group in
            for key in current { group.addTask { await Self.list(key) } }
            var all: [String: Listing] = [:]
            for await listing in group { all[listing.keyID] = listing }
            return current.compactMap { all[$0.id] }
        }
        servers = sortServers(mergeByID(listings.map { (keyID: $0.keyID, items: $0.servers) }))
        serverless = mergeByID(listings.map { (keyID: $0.keyID, items: $0.apps) })
            .sorted { $0.item.name.localizedStandardCompare($1.item.name) == .orderedAscending }
        // The Other tab's problems come from its own loading; keep them.
        problems = listings.flatMap { listing in
            [listing.serversProblem.map { KeyProblem(keyID: listing.keyID, area: .instances, problem: $0) },
             listing.appsProblem.map { KeyProblem(keyID: listing.keyID, area: .serverless, problem: $0) }]
                .compactMap { $0 }
        } + problems.filter { $0.area == .other && current.map(\.id).contains($0.keyID) }
        loadPrices()
        pollWhileBusy()
        await loadIncidents()
    }

    /// The regions of everything listed.
    private var regions: Set<Region> {
        Set(servers.map(\.item.zone.region) + serverless.map(\.item.region) + resources.compactMap(\.item.region))
    }

    /// Reads Scaleway's status page. Not for the demo alone: its pictures
    /// would show whatever is going on that day.
    private func loadIncidents() async {
        guard keys.contains(where: { !$0.isDemo }) else { return incidents = [] }
        guard let all = try? await StatusPage().incidents() else { return }
        let regions = self.regions
        incidents = all.filter { $0.affects(regions) }
    }

    /// Where Audit Trail keeps a resource's events, and the keys that see it.
    func auditResource(_ kind: LogKind, _ id: String) -> (region: Region, keyIDs: [String])? {
        switch kind {
        case .instance: servers.first { $0.id == id }.map { ($0.item.zone.region, $0.keyIDs) }
        case .serverless: serverless.first { $0.id == id }.map { ($0.item.region, $0.keyIDs) }
        // Global products' events are kept in Paris.
        case .resource: resources.first { $0.id == id }.map { ($0.item.region ?? .frPar, $0.keyIDs) }
        case .jobRun: nil
        }
    }

    /// Resources billed for nothing (`Resource.unused`).
    var unusedResources: [Listed<Resource>] { resources.filter { !$0.item.unused.isEmpty } }

    private nonisolated static func list(_ key: APIKey) async -> Listing {
        let api = client(for: key)
        async let instances = listAll(Zone.allCases, quietForbidden: false) { try await api.listServers(zone: $0) }
        // A key that may not see serverless has none; say why only when it may
        // not anywhere, rather than leave an unexplained empty list.
        async let apps = listAll(Region.allCases, quietForbidden: true,
                                 forbiddenEverywhere: "This key may not list serverless apps. Add AllProductsReadOnly to its policy.") {
            try await api.listServerless(region: $0)
        }
        let (i, a) = await (instances, apps)
        return Listing(keyID: key.id, servers: i.items, serversProblem: i.problem, apps: a.items, appsProblem: a.problem)
    }

    /// Lists every place in parallel. Places that fail are named in the problem.
    private nonisolated static func listAll<Place: RawRepresentable & Sendable, Item: Sendable>(
        _ places: [Place], quietForbidden: Bool, forbiddenEverywhere: String? = nil,
        _ list: @escaping @Sendable (Place) async throws -> [Item]
    ) async -> (items: [Item], problem: Problem?) where Place.RawValue == String {
        let results = await withTaskGroup(of: (Int, Result<[Item], Error>).self) { group in
            for (index, place) in places.enumerated() {
                group.addTask {
                    do { return (index, .success(try await list(place))) } catch { return (index, .failure(error)) }
                }
            }
            var all = [Result<[Item], Error>?](repeating: nil, count: places.count)
            for await (index, result) in group { all[index] = result }
            return all.compactMap { $0 }
        }
        var items: [Item] = []
        var failed: [(place: Place, error: Error)] = []
        var forbidden = 0
        var offered = places.count
        for (place, result) in zip(places, results) {
            switch result {
            case .success(let found): items += found
            case .failure(let error):
                // Cancelled with the refresh that asked: nothing went wrong.
                if error is CancellationError { continue }
                let apiError = error as? APIError
                // A region without the product, or a key that may not see it
                // (where asked), is simply empty.
                if apiError?.isUnknownService == true {
                    offered -= 1
                    continue
                }
                if quietForbidden && apiError?.isForbidden == true {
                    forbidden += 1
                    continue
                }
                failed.append((place, error))
            }
        }
        // Every place that offers the product said "may not".
        if let forbiddenEverywhere, forbidden > 0, forbidden == offered { return (items, Problem(text: forbiddenEverywhere)) }
        guard let first = failed.first else { return (items, nil) }
        let message = first.error.localizedDescription
        if failed.count == places.count { return (items, Problem(first.error)) }
        return (items, Problem(first.error, text: "Could not load \(failed.map(\.place.rawValue).joined(separator: ", ")): \(message)"))
    }

    /// Prices never change while the app runs: fetch each zone once.
    private func loadPrices() {
        for listed in servers where !pricedZones.contains(listed.item.zone) {
            let zone = listed.item.zone
            pricedZones.insert(zone)
            Task {
                if let zonePrices = try? await withKeys(listed.keyIDs, { try await $0.hourlyPrices(zone: zone) }) {
                    for (type, price) in zonePrices { prices["\(zone.rawValue)/\(type)"] = price }
                } else {
                    pricedZones.remove(zone)
                }
            }
        }
    }

    /// While a server is starting or stopping, keep checking until it settles.
    private func pollWhileBusy() {
        poll?.cancel()
        guard servers.contains(where: { $0.item.state.isBusy }) else { return }
        poll = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { await refresh() }
        }
    }

    // MARK: Actions

    /// Runs `call` with the first of `keyIDs` that is allowed to: a read-only
    /// key next to a full one for the same resource is not a reason to fail.
    func withKeys<T: Sendable>(_ keyIDs: [String], _ call: @Sendable (ScalewayClient) async throws -> T) async throws -> T {
        var lastError: Error = APIError(status: 0, message: "No key can reach this resource.")
        for id in keyIDs {
            guard let key = keys.first(where: { $0.id == id }) else { continue }
            do {
                return try await call(client(for: key))
            } catch {
                lastError = error
                if (error as? APIError)?.isForbidden != true { break }
            }
        }
        throw lastError
    }

    func act(_ listed: Listed<Server>, _ action: ServerAction) async throws {
        let server = listed.item
        try await withKeys(listed.keyIDs) { try await $0.act(zone: server.zone, serverID: server.id, action: action) }
        if action != .reboot, let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index].item.state = action == .poweroff ? .stopping : .starting
        }
        await refresh()
    }
}
