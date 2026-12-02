import Foundation

/// Every zone the Instance API serves. Listing runs against all of them,
/// because a key cannot tell us where its servers are.
public enum Zone: String, CaseIterable, Sendable, Codable, Hashable {
    case frPar1 = "fr-par-1", frPar2 = "fr-par-2", frPar3 = "fr-par-3"
    case nlAms1 = "nl-ams-1", nlAms2 = "nl-ams-2", nlAms3 = "nl-ams-3"
    case plWaw1 = "pl-waw-1", plWaw2 = "pl-waw-2", plWaw3 = "pl-waw-3"
    case itMil1 = "it-mil-1"

    public var region: Region {
        Region(rawValue: String(rawValue[..<rawValue.lastIndex(of: "-")!]))!
    }
}

/// Regions of Serverless and Cockpit.
public enum Region: String, CaseIterable, Sendable, Codable, Hashable {
    case frPar = "fr-par", nlAms = "nl-ams", plWaw = "pl-waw", itMil = "it-mil"
}

public enum ServerState: String, Sendable, Hashable {
    case running, starting, stopping, locked
    case stoppedInPlace = "stopped in place"
    case stopped
    case unknown

    public init(apiValue: String) {
        self = ServerState(rawValue: apiValue) ?? .unknown
    }

    /// Starting or stopping: the app keeps checking until it settles.
    public var isBusy: Bool { self == .starting || self == .stopping }
    public var isStopped: Bool { self == .stopped || self == .stoppedInPlace }
}

/// `poweroff` stops the server and releases its hypervisor, which is what
/// stops the compute billing. `stop_in_place` keeps it reserved (and billed),
/// so the app does not offer it.
public enum ServerAction: String, Sendable {
    case poweron, poweroff, reboot
}

public struct Server: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var state: ServerState
    public var commercialType: String
    public var zone: Zone
    public var project: String
    public var tags: [String]
    public var publicIPs: [String]
    public var created: Date?
    /// Every field of its list item, for the "All fields" list.
    public var details: [Detail]

    public init(id: String, name: String, state: ServerState, commercialType: String, zone: Zone,
                project: String, tags: [String] = [], publicIPs: [String] = [], created: Date? = nil,
                details: [Detail] = []) {
        self.id = id
        self.name = name
        self.state = state
        self.commercialType = commercialType
        self.zone = zone
        self.project = project
        self.tags = tags
        self.publicIPs = publicIPs
        self.created = created
        self.details = details
    }
}

public struct ServerlessApp: Identifiable, Hashable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case container, function, job

        /// "Containers", "Functions", "Jobs".
        public var plural: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() + "s" }

        /// The fields its screen shows first, as `Product.keyFields` does.
        public var keyFields: [String] {
            switch self {
            case .container: ["registry_image", "cpu_limit", "memory_limit", "privacy", "port", "timeout", "updated_at"]
            case .function: ["runtime", "handler", "cpu_limit", "memory_limit", "privacy", "timeout", "updated_at"]
            case .job: ["image_uri", "command", "cpu_limit", "memory_limit", "job_timeout", "updated_at"]
            }
        }
    }

    public var id: String
    public var name: String
    public var kind: Kind
    public var status: String
    public var region: Region
    public var projectID: String
    public var endpoint: String
    public var minScale: Int
    public var maxScale: Int
    /// A job's cron schedule ("0 3 * * *") and its IANA time zone; empty
    /// for the others.
    public var cron: String
    public var timeZone: String
    /// What Scaleway says went wrong, when it is in error.
    public var error: String
    /// Every field of its list item, the kind's key fields first.
    public var details: [Detail]

    public init(id: String, name: String, kind: Kind, status: String, region: Region, projectID: String,
                endpoint: String, minScale: Int, maxScale: Int, cron: String = "", timeZone: String = "",
                error: String = "", details: [Detail] = []) {
        self.id = id
        self.name = name
        self.kind = kind
        self.status = status
        self.region = region
        self.projectID = projectID
        self.endpoint = endpoint
        self.minScale = minScale
        self.maxScale = maxScale
        self.cron = cron
        self.timeZone = timeZone
        self.error = error
        self.details = details
    }

    /// "0 3 * * * (Europe/Paris)".
    public var schedule: String { cron.isEmpty ? "" : "\(cron) (\(timeZone))" }

    /// Cockpit labels a job's logs with its definition; their resource_id is
    /// the run.
    public var cockpitTarget: CockpitTarget {
        CockpitTarget(projectID: projectID, region: region, resourceID: id,
                      label: kind == .job ? "job_definition_id" : "resource_id")
    }
}

/// One run of a serverless job.
public struct JobRun: Identifiable, Hashable, Sendable {
    public var id: String
    /// Scaleway's state: queued, running, succeeded, failed, interrupted, …
    public var state: String
    public var created: Date?
    public var started: Date?
    public var terminated: Date?
    public var exitCode: Int?
    public var error: String
    /// mVCPU and MB.
    public var cpuLimit: Int?
    public var memoryLimit: Int?
    public var attempts: Int?
    /// The command it ran, empty for the image's own.
    public var command: String
    /// Name → value, sorted by name.
    public var environment: [(name: String, value: String)]
    /// Every field of it, for the "All fields" list.
    public var details: [Detail]

    public init(id: String, state: String, created: Date? = nil, started: Date? = nil, terminated: Date? = nil,
                exitCode: Int? = nil, error: String = "", cpuLimit: Int? = nil, memoryLimit: Int? = nil,
                attempts: Int? = nil, command: String = "", environment: [(name: String, value: String)] = [],
                details: [Detail] = []) {
        self.id = id
        self.state = state
        self.created = created
        self.started = started
        self.terminated = terminated
        self.exitCode = exitCode
        self.error = error
        self.cpuLimit = cpuLimit
        self.memoryLimit = memoryLimit
        self.attempts = attempts
        self.command = command
        self.environment = environment
        self.details = details
    }

    public static func == (a: JobRun, b: JobRun) -> Bool {
        a.id == b.id && a.state == b.state && a.terminated == b.terminated && a.details == b.details
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(state)
    }

    /// Not finished yet: it can be stopped, and the screens keep checking.
    public var isActive: Bool {
        ["initialized", "validated", "queued", "running", "interrupting", "retrying"].contains(state)
    }

    /// How long it ran, or has been running.
    public func duration(now: Date = Date()) -> TimeInterval? {
        started.map { (terminated ?? now).timeIntervalSince($0) }
    }

    /// The window its logs are in, with a minute's margin.
    public func logWindow(now: Date = Date()) -> (from: Date, to: Date) {
        let start = started ?? created ?? now
        return (start.addingTimeInterval(-60), min(now, (terminated ?? now).addingTimeInterval(60)))
    }

    /// Cockpit labels a run's logs with the run's ID.
    public func cockpitTarget(of job: ServerlessApp) -> CockpitTarget {
        CockpitTarget(projectID: job.projectID, region: job.region, resourceID: id)
    }

    /// Reads a run as Scaleway lists it.
    init?(_ item: [String: JSONValue]) {
        guard let id = item["id"]?.string else { return nil }
        self.init(id: id, state: item["state"]?.string ?? "",
                  created: item["created_at"]?.string.flatMap(parseScalewayDate),
                  started: item["started_at"]?.string.flatMap(parseScalewayDate),
                  terminated: item["terminated_at"]?.string.flatMap(parseScalewayDate),
                  exitCode: item["exit_code"]?.number.map { Int($0) },
                  error: item["error_message"]?.string ?? "",
                  cpuLimit: item["cpu_limit"]?.number.map { Int($0) },
                  memoryLimit: item["memory_limit"]?.number.map { Int($0) },
                  attempts: item["attempts"]?.number.map { Int($0) },
                  // v1alpha1 has `command`; newer runs also `startup_command` and `args`.
                  command: item["command"]?.string
                      ?? ((item["startup_command"]?.array ?? []) + (item["args"]?.array ?? [])).compactMap(\.string).joined(separator: " "),
                  environment: (item["environment_variables"]?.object ?? [:])
                      .compactMap { name, value in value.string.map { (name, $0) } }
                      .sorted { $0.name < $1.name },
                  details: Detail.all(in: item))
    }
}

/// A schedule that calls a serverless function.
public struct FunctionCron: Hashable, Sendable {
    public var name: String
    public var schedule: String
    public var status: String

    public init(name: String, schedule: String, status: String) {
        self.name = name
        self.schedule = schedule
        self.status = status
    }
}

/// Something done to a resource, from Audit Trail.
public struct AuditEvent: Hashable, Sendable {
    public var time: Date
    /// "Server action: poweroff", "Update container".
    public var action: String
    /// The user's email or the application's name, else its ID.
    public var who: String
    public var sourceIP: String
    /// The key was not allowed to do it (403).
    public var denied: Bool

    public init(time: Date, action: String, who: String, sourceIP: String = "", denied: Bool = false) {
        self.time = time
        self.action = action
        self.who = who
        self.sourceIP = sourceIP
        self.denied = denied
    }
}

/// A backup of a Managed Database.
public struct DatabaseBackup: Hashable, Sendable {
    public var name: String
    /// The database it holds.
    public var database: String
    public var status: String
    public var created: Date?
    public var expires: Date?
    public var size: Int64?

    public init(name: String, database: String, status: String, created: Date?, expires: Date? = nil, size: Int64? = nil) {
        self.name = name
        self.database = database
        self.status = status
        self.created = created
        self.expires = expires
        self.size = size
    }
}

/// An open incident on Scaleway's status page.
public struct Incident: Hashable, Sendable {
    public var name: String
    /// investigating, identified, monitoring.
    public var status: String
    public var url: String
    /// Its components' names: zones ("nl-ams-1"), products.
    public var components: [String]

    public init(name: String, status: String, url: String, components: [String]) {
        self.name = name
        self.status = status
        self.url = url
        self.components = components
    }

    /// It names a zone or a region of `regions`, in a component or its title.
    public func affects(_ regions: Set<Region>) -> Bool {
        let text = (components + [name]).joined(separator: " ").lowercased()
        return regions.contains { text.contains($0.rawValue) }
    }
}

/// What a function answered when the app called its endpoint.
public struct EndpointResponse: Hashable, Sendable {
    public var status: Int
    public var body: String
    public var seconds: Double

    public init(status: Int, body: String, seconds: Double) {
        self.status = status
        self.body = body
        self.seconds = seconds
    }
}

/// Where Cockpit keeps a resource's logs and metrics. Scaleway labels its data
/// with the resource's ID (jobs: the job definition's), and the instance setup
/// guide adds the same label.
public struct CockpitTarget: Hashable, Sendable {
    public var projectID: String
    public var region: Region
    public var resourceID: String
    public var label: String

    public init(projectID: String, region: Region, resourceID: String, label: String = "resource_id") {
        self.projectID = projectID
        self.region = region
        self.resourceID = resourceID
        self.label = label
    }

    /// The Loki and Prometheus label selector for the resource.
    public var selector: String { "{\(label)=\"\(resourceID)\"}" }
}

/// How serious a log line is, as far as it says (see `logLevel`).
public enum LogLevel: String, CaseIterable, Sendable, Hashable {
    case error, warning, info, debug, other

    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// The words that name the level in a line or a label.
    public var words: [String] {
        switch self {
        case .error: ["error", "err", "fatal", "critical", "crit", "panic", "emerg", "emergency", "alert", "severe"]
        case .warning: ["warning", "warn"]
        case .info: ["info", "notice"]
        case .debug: ["debug", "trace"]
        case .other: []
        }
    }

    public init?(word: String) {
        let word = word.lowercased()
        guard let level = LogLevel.allCases.first(where: { $0.words.contains(word) }) else { return nil }
        self = level
    }
}

public struct LogLine: Hashable, Sendable {
    public var time: Date
    public var line: String
    public var level: LogLevel

    /// `labels` are the Loki stream's, which may name the level.
    public init(time: Date, line: String, labels: [String: String] = [:]) {
        self.time = time
        self.line = line
        self.level = logLevel(of: line, labels: labels)
    }
}

public struct LogResult: Sendable {
    /// How many log data sources the project has in that region.
    public var sources: Int
    /// Newest first.
    public var lines: [LogLine]

    public init(sources: Int, lines: [LogLine]) {
        self.sources = sources
        self.lines = lines
    }
}

public struct MetricPoint: Hashable, Sendable {
    public var time: Date
    public var value: Double

    public init(time: Date, value: Double) {
        self.time = time
        self.value = value
    }
}

/// One line of a chart: a metric of one instance of the resource.
public struct MetricSeries: Hashable, Sendable {
    /// Cockpit's `resource_instance`; empty when the metric is for the
    /// resource as a whole.
    public var instance: String
    public var points: [MetricPoint]

    public init(instance: String, points: [MetricPoint]) {
        self.instance = instance
        self.points = points
    }
}

public struct MetricNames: Sendable {
    /// How many metrics data sources the project has in that region.
    public var sources: Int
    /// The metrics that have data for the resource, sorted.
    public var names: [String]

    public init(sources: Int, names: [String]) {
        self.sources = sources
        self.names = names
    }
}

public struct Consumption: Hashable, Sendable {
    public var amount: Double
    public var category: String
    public var product: String
    public var project: String

    public init(amount: Double, category: String, product: String, project: String) {
        self.amount = amount
        self.category = category
        self.product = product
        self.project = project
    }
}

public struct MonthlyCosts: Sendable {
    public var items: [Consumption]
    public var discount: Double
    public var currency: String

    public init(items: [Consumption], discount: Double, currency: String) {
        self.items = items
        self.discount = discount
        self.currency = currency
    }
}

/// One of the organization's invoices, as the Costs screen lists it.
public struct Invoice: Identifiable, Hashable, Sendable {
    public var id: String
    public var number: String
    /// YYYY-MM.
    public var period: String
    public var issued: Date?
    /// Including VAT.
    public var total: Double
    public var currency: String
    public var state: String

    public init(id: String, number: String, period: String, issued: Date?, total: Double, currency: String, state: String) {
        self.id = id
        self.number = number
        self.period = period
        self.issued = issued
        self.total = total
        self.currency = currency
        self.state = state
    }
}

/// An invoice's PDF.
public struct InvoiceFile: Sendable {
    public var name: String
    public var data: Data

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }
}

/// A Scaleway API key as the user entered it. Only the secret key is sent to
/// the API, so the access key is not asked for. The demo key is a key like
/// any other, served by a fake client instead of the API.
public struct APIKey: Identifiable, Hashable, Codable, Sendable {
    public var id: String
    public var label: String
    public var secretKey: String
    public var organizationID: String
    public var isDemo: Bool

    public init(id: String = UUID().uuidString, label: String, secretKey: String, organizationID: String,
                isDemo: Bool = false) {
        self.id = id
        self.label = label
        self.secretKey = secretKey
        self.organizationID = organizationID
        self.isDemo = isDemo
    }

    public static let demo = APIKey(id: "demo", label: "Demo", secretKey: "", organizationID: "demo-organization",
                                    isDemo: true)
}

/// What Scaleway answered to a request that failed, as it came: shown on
/// request (double-tap an error). The key, sent in a header, is not in it.
public struct APIResponse: Hashable, Sendable, Identifiable {
    public var id: Self { self }
    public var method: String
    public var url: String
    public var status: Int
    public var body: String

    public init(method: String, url: String, status: Int, body: String) {
        self.method = method
        self.url = url
        self.status = status
        self.body = body
    }

    /// The body indented when it is JSON, else as it came.
    public var readableBody: String {
        guard let data = body.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) else { return body }
        return String(decoding: pretty, as: UTF8.self)
    }
}

/// An error as a screen shows it: a line to read and, when Scaleway
/// answered, its raw answer.
public struct Problem: Hashable, Sendable {
    public var text: String
    public var response: APIResponse?

    public init(text: String, response: APIResponse? = nil) {
        self.text = text
        self.response = response
    }

    public init(_ error: Error, text: String? = nil) {
        self.init(text: text ?? error.localizedDescription, response: (error as? APIError)?.response)
    }
}

public struct APIError: Error, LocalizedError, Sendable {
    public var status: Int
    public var message: String
    public var response: APIResponse?

    public init(status: Int, message: String, response: APIResponse? = nil) {
        self.status = status
        self.message = message
        self.response = response
    }

    /// What to say about a failed answer: Scaleway's message and the help of
    /// its details when it sent JSON, else the start of a plain text body,
    /// else the status.
    public static func message(status: Int, body: Data) -> String {
        if let json = try? JSONDecoder().decode([String: JSONValue].self, from: body) {
            var parts = [json["message"]?.string ?? json["error"]?.string].compactMap { $0 }
            for detail in (json["details"]?.array ?? []).compactMap(\.object) {
                if let help = detail["help_message"]?.string {
                    parts.append(help)
                } else if let argument = detail["argument_name"]?.string, let reason = detail["reason"]?.string {
                    parts.append("\(argument): \(reason)")
                }
            }
            if !parts.isEmpty { return parts.joined(separator: " ") }
        }
        let text = String(decoding: body.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if let line = text.split(separator: "\n").first, !text.hasPrefix("<") {
            return "HTTP \(status): \(line)"
        }
        return status >= 500 ? "Scaleway did not answer (HTTP \(status)). Try again in a moment." : "HTTP \(status)"
    }

    /// The key may not do this: try another key, or leave the feature out.
    public var isForbidden: Bool { status == 401 || status == 403 }
    /// Scaleway does not offer the product in this region or zone (it answers
    /// "unknown service"): nothing to list there, and not worth a warning.
    public var isUnknownService: Bool { message.lowercased().contains("unknown service") }
    public var errorDescription: String? { message }
}

public protocol ScalewayClient: Sendable {
    func listServers(zone: Zone) async throws -> [Server]
    func act(zone: Zone, serverID: String, action: ServerAction) async throws
    /// `period` is YYYY-MM.
    func costs(period: String) async throws -> MonthlyCosts
    /// The organization's latest invoices, newest first.
    func invoices() async throws -> [Invoice]
    /// An invoice as a PDF.
    func invoicePDF(id: String) async throws -> InvoiceFile
    /// Commercial type → price per hour.
    func hourlyPrices(zone: Zone) async throws -> [String: Double]
    func listServerless(region: Region) async throws -> [ServerlessApp]
    /// A job's latest runs, newest first.
    func jobRuns(region: Region, jobID: String) async throws -> [JobRun]
    func jobRun(region: Region, id: String) async throws -> JobRun
    /// Starts a run of the job definition.
    func startJob(region: Region, jobID: String) async throws
    func stopJobRun(region: Region, id: String) async throws
    func functionCrons(region: Region, functionID: String) async throws -> [FunctionCron]
    /// What was done to a resource in the last 30 days, newest first.
    func events(region: Region, resourceID: String) async throws -> [AuditEvent]
    /// A Managed Database's latest backups, newest first.
    func databaseBackups(region: Region, instanceID: String) async throws -> [DatabaseBackup]
    /// A GET on a function's endpoint, without the API key: it is not
    /// Scaleway's to see.
    func call(endpoint: String) async throws -> EndpointResponse
    /// One product's resources in a region or zone (nil: a global product).
    func listResources(_ product: Product, place: String?) async throws -> [Resource]
    /// Project ID → name.
    func projectNames() async throws -> [String: String]
    /// The newest lines between `from` and `to`, newest first. With `levels`,
    /// Loki is asked only for lines that may be at those levels (`logQuery`);
    /// the caller keeps the ones that are.
    func logs(target: CockpitTarget, from: Date, to: Date, levels: Set<LogLevel>) async throws -> LogResult
    /// Which metrics Cockpit has for the resource between `from` and `to`.
    func metricNames(target: CockpitTarget, from: Date, to: Date) async throws -> MetricNames
    /// One metric over the last `minutes`, oldest first (see `metricQuery`).
    /// One series per instance.
    func metric(_ name: String, target: CockpitTarget, from: Date, to: Date) async throws -> [MetricSeries]
}

public func client(for key: APIKey) -> ScalewayClient {
    key.isDemo ? DemoClient() : ScalewayAPI(key: key)
}
