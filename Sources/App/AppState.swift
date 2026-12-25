import Foundation
import Observation

@Observable
@MainActor
final class AppState {
    static let shared = AppState()

    var instances: [Instance] = []
    var selectedInstance: Instance?
    var selectedInstanceSystems: [SystemRecord] = []
    var systemDetails: [String: SystemDetailsRecord] = [:]
    var containers: [String: [ContainerRecord]] = [:]
    var activeAlerts: [AlertRecord] = []
    var agentStats: [String: AgentStats] = [:]

    var statusCounts: StatusCounts? {
        guard !agentStats.isEmpty else { return nil }
        return agentStats.values.reduce(into: StatusCounts()) { c, s in
            c.working += s.working
            c.needsYou += s.needsYou
            c.yourTurn += s.yourTurn
            c.stale += s.stale
        }
    }

    /// Working sessions summed across systems, one mean per two-minute graph column, oldest first.
    var workHistory: [WorkScale.Column] = []
    private var workHistoryKey = ""
    /// Working sessions as a load average, per system. Kept across refreshes and carried on by the live feed.
    var workLoads: [String: WorkLoad] = [:]

    /// The 1-minute load of every system with agents, or nil before the first hub rows.
    var currentLoad: Double? {
        let loads = agentStats.keys.compactMap { workLoads[$0]?.one }
        return loads.isEmpty ? nil : loads.reduce(0, +)
    }
    var isLoading = false
    var errorMessage: String?
    var isConfigured = false

    private let storage = StorageManager()
    private let keychain = KeychainService.shared
    private var apiServices: [UUID: BeszelAPIService] = [:]
    private var loadTask: Task<Void, Never>?
    private var detailsTask: Task<Void, Never>?
    private var alertTask: Task<Void, Never>?
    private var containerTask: Task<Void, Never>?
    private var agentTask: Task<Void, Never>?

    private init() {
        loadInstances()
        isConfigured = !instances.isEmpty
        if selectedInstance != nil {
            loadSystems()
            loadSystemDetails()
            loadAlerts()
            loadContainers()
        }
    }

    func loadSystems() {
        guard let instance = selectedInstance else { return }

        loadTask?.cancel()
        loadTask = Task {
            isLoading = true
            errorMessage = nil

            defer { isLoading = false }

            do {
                let service = getOrCreateService(for: instance)
                let systems = try await service.fetchSystems()
                guard !Task.isCancelled else { return }
                selectedInstanceSystems = systems.sorted { $0.name < $1.name }
                loadAgentStats()
                startLiveMetrics()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    func loadSystemDetails() {
        guard let instance = selectedInstance else { return }

        detailsTask?.cancel()
        detailsTask = Task {
            do {
                let service = getOrCreateService(for: instance)
                let details = try await service.fetchSystemDetails()
                guard !Task.isCancelled else { return }

                var mapped: [String: SystemDetailsRecord] = [:]
                for detail in details {
                    mapped[detail.system] = detail
                }
                systemDetails = mapped
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
            }
        }
    }

    func loadAlerts() {
        guard let instance = selectedInstance else { return }

        alertTask?.cancel()
        alertTask = Task {
            do {
                let service = getOrCreateService(for: instance)
                // Beszel alerts have no on/off field: a rule exists or it does not.
                let alerts = try await service.fetchAlerts(filter: "triggered = true")
                guard !Task.isCancelled else { return }
                activeAlerts = alerts
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
            }
        }
    }

    func loadContainers() {
        guard let instance = selectedInstance else { return }

        containerTask?.cancel()
        containerTask = Task {
            do {
                let service = getOrCreateService(for: instance)
                let allContainers = try await service.fetchContainers()
                guard !Task.isCancelled else { return }

                var grouped: [String: [ContainerRecord]] = [:]
                for container in allContainers {
                    grouped[container.system, default: []].append(container)
                }
                containers = grouped
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
            }
        }
    }

    func startLiveMetrics() {
        guard let instance = selectedInstance else {
            LiveMetricsService.shared.stop()
            return
        }
        let ids = selectedInstanceSystems.filter { $0.status == "up" }.map(\.id)
        let service = getOrCreateService(for: instance)
        LiveMetricsService.shared.configure(baseURL: instance.url, systemIDs: ids) { refresh in
            try await service.validToken(refresh: refresh)
        }
        // Fill each new graph from the hub's last one-minute rows, so it never starts empty.
        let missing = LiveMetricsService.shared.unseeded(ids)
        guard !missing.isEmpty else { return }
        Task {
            for id in missing {
                guard let rows = try? await service.fetchSystemStats(systemID: id, limit: LiveMetricsService.seedMinutes, type: "1m"),
                      !rows.isEmpty else { continue }
                let custom = (try? await service.fetchCustomStatsHistory(systemID: id, limit: LiveMetricsService.seedMinutes)) ?? []
                var pressure: [String: Double] = [:]
                for row in custom {
                    if let level = row.stats[LivePoint.pressureKey] { pressure[String((row.created ?? "").prefix(16))] = level }
                }
                let minutes = rows.compactMap { row -> (created: String, cpu: Double, mem: Double)? in
                    guard let cpu = row.stats?.cpu, let mem = row.stats?.mp else { return nil }
                    return (row.created, cpu, mem)
                }
                LiveMetricsService.shared.seed(LivePoint.fromMinutes(minutes, pressure: pressure), for: id)
            }
        }
    }

    func loadAgentStats() {
        guard let instance = selectedInstance else { return }
        let systemIDs = selectedInstanceSystems.map(\.id)
        agentTask?.cancel()
        agentTask = Task {
            let service = getOrCreateService(for: instance)
            var mapped: [String: AgentStats] = [:]
            var latest: [String] = []
            for id in systemIDs {
                guard !Task.isCancelled else { return }
                if let record = try? await service.fetchLatestCustomStats(systemID: id),
                   let stats = AgentStats.parse(record.stats) {
                    mapped[id] = stats
                    latest.append(id + "@" + (record.created ?? ""))
                }
            }
            guard !Task.isCancelled else { return }
            if mapped != agentStats { agentStats = mapped }
            // Refetch the hour of history only when a new minute has been stored.
            let key = latest.sorted().joined(separator: ",")
            if key != workHistoryKey {
                var perMinute: [String: [Double]] = [:]
                var load: [Int: Double] = [:]
                for id in mapped.keys {
                    let rows = (try? await service.fetchCustomStatsHistory(
                        systemID: id, limit: Int(StatusImage.graphWidth) * WorkScale.minutesPerColumn)) ?? []
                    workLoads[id] = WorkLoad.extended(workLoads[id], by: rows)
                    load.merge(workLoads[id]?.history ?? [:], uniquingKeysWith: +)
                    for row in rows {
                        let minute = String((row.created ?? "").prefix(16))
                        let counts = AgentStats.workingByAgent(row.stats)
                        perMinute[minute] = perMinute[minute].map { zip($0, counts).map(+) } ?? counts
                    }
                }
                guard !Task.isCancelled else { return }
                workHistoryKey = key
                workHistory = WorkScale.columns(perMinute: perMinute, load: load)
            }
        }
    }

    func selectInstance(_ instance: Instance?) {
        selectedInstance = instance
        selectedInstanceSystems = []
        systemDetails = [:]
        containers = [:]
        activeAlerts = []
        agentStats = [:]
        LiveMetricsService.shared.stop()
        loadSystems()
        loadSystemDetails()
        loadAlerts()
        loadContainers()
        storage.saveSelectedInstanceID(instance?.id)
    }

    func addInstance(_ instance: Instance) {
        keychain.saveCredential(instance.credential, for: instance.id.uuidString)

        var storedInstance = instance
        storedInstance.credential = ""
        instances.append(storedInstance)
        saveInstances()

        if selectedInstance == nil {
            selectInstance(instance)
        }
        isConfigured = true
    }

    func removeInstance(_ instance: Instance) {
        keychain.deleteCredential(for: instance.id.uuidString)
        apiServices.removeValue(forKey: instance.id)
        instances.removeAll { $0.id == instance.id }
        saveInstances()

        if selectedInstance?.id == instance.id {
            selectedInstance = instances.first
            selectedInstanceSystems = []
            systemDetails = [:]
            containers = [:]
            activeAlerts = []
            agentStats = [:]
            LiveMetricsService.shared.stop()
            if selectedInstance != nil {
                loadSystems()
                loadSystemDetails()
                loadAlerts()
                loadContainers()
            }
        }
        isConfigured = !instances.isEmpty
    }

    func updateInstance(_ instance: Instance) {
        if !instance.credential.isEmpty {
            keychain.updateCredential(instance.credential, for: instance.id.uuidString)
        }

        apiServices.removeValue(forKey: instance.id)

        if let index = instances.firstIndex(where: { $0.id == instance.id }) {
            var storedInstance = instance
            storedInstance.credential = ""
            instances[index] = storedInstance
            saveInstances()
        }

        if selectedInstance?.id == instance.id {
            selectInstance(instance)
        }
    }

    func instanceWithCredential(_ instance: Instance) -> Instance {
        var fullInstance = instance
        fullInstance.credential = keychain.loadCredential(for: instance.id.uuidString) ?? ""
        return fullInstance
    }

    private func loadInstances() {
        instances = storage.loadInstances()

        if let savedID = storage.loadSelectedInstanceID(),
           let instance = instances.first(where: { $0.id == savedID }) {
            selectedInstance = instance
        } else {
            selectedInstance = instances.first
        }
    }

    private func saveInstances() {
        storage.saveInstances(instances)
    }

    private func getOrCreateService(for instance: Instance) -> BeszelAPIService {
        if let existing = apiServices[instance.id] {
            return existing
        }

        let fullInstance = instanceWithCredential(instance)
        let service = BeszelAPIService(instance: fullInstance)
        apiServices[instance.id] = service
        return service
    }
}

struct Instance: Identifiable, Codable, Equatable, Hashable {
    let id: UUID
    var name: String
    var url: String
    var email: String
    var credential: String

    init(id: UUID = UUID(), name: String, url: String, email: String, credential: String) {
        self.id = id
        self.name = name
        self.url = url
        self.email = email
        self.credential = credential
    }

    enum CodingKeys: String, CodingKey {
        case id, name, url, email
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        url = try container.decode(String.self, forKey: .url)
        email = try container.decode(String.self, forKey: .email)
        credential = ""
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(url, forKey: .url)
        try container.encode(email, forKey: .email)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: Instance, rhs: Instance) -> Bool {
        lhs.id == rhs.id
    }
}

final class StorageManager {
    private let defaults = UserDefaults.standard
    private let instancesKey = "com.nohitdev.BeszelBar.instances"
    private let selectedInstanceKey = "com.nohitdev.BeszelBar.selectedInstance"

    func saveInstances(_ instances: [Instance]) {
        guard let data = try? JSONEncoder().encode(instances) else { return }
        defaults.set(data, forKey: instancesKey)
    }

    func loadInstances() -> [Instance] {
        guard let data = defaults.data(forKey: instancesKey),
              let instances = try? JSONDecoder().decode([Instance].self, from: data) else {
            return []
        }
        return instances
    }

    func saveSelectedInstanceID(_ id: UUID?) {
        if let id = id {
            defaults.set(id.uuidString, forKey: selectedInstanceKey)
        } else {
            defaults.removeObject(forKey: selectedInstanceKey)
        }
    }

    func loadSelectedInstanceID() -> UUID? {
        guard let string = defaults.string(forKey: selectedInstanceKey) else { return nil }
        return UUID(uuidString: string)
    }
}
