import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Sends a request and returns the body and status code. The app uses
/// URLSession; tests use a fake.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

public struct URLSessionTransport: HTTPTransport {
    public init() {}

    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch let error as URLError where error.code == .cancelled {
            // The task that asked was cancelled (its screen reloaded or
            // closed): that is not a failure to show.
            throw CancellationError()
        }
    }
}

/// The real client. Every Scaleway endpoint, Cockpit's Loki included, takes
/// the IAM secret key in `X-Auth-Token`.
public struct ScalewayAPI: ScalewayClient {
    static let base = URL(string: "https://api.scaleway.com")!
    static let pageSize = 100
    static let logLimit = 200
    static let invoiceCount = 12
    static let runCount = 20
    /// How much of a failed answer is kept to show.
    static let rawLimit = 20000
    static let eventCount = 50
    static let backupCount = 10
    /// How much of a function's answer the app shows.
    static let bodyLimit = 4000

    let key: APIKey
    let transport: HTTPTransport

    public init(key: APIKey, transport: HTTPTransport = URLSessionTransport()) {
        self.key = key
        self.transport = transport
    }

    // MARK: Requests

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    private func send<T: Decodable>(_ url: URL, method: String = "GET", body: Data? = nil,
                                    decoder: JSONDecoder = ScalewayAPI.decoder) async throws -> T {
        try decoder.decode(T.self, from: try await data(url, method: method, body: body))
    }

    private func data(_ url: URL, method: String = "GET", body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(key.secretKey, forHTTPHeaderField: "X-Auth-Token")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var (data, status) = try await transport.send(request)
        // Too many requests at once, or a gateway that failed (Cockpit's
        // answer 502 now and then): wait a little, then try again. Only
        // reads are repeated; an action might have happened.
        for attempt in 1...3 where Self.retried(status, method: method) {
            try await Task.sleep(for: .seconds(attempt))
            (data, status) = try await transport.send(request)
        }
        guard (200..<300).contains(status) else {
            let response = APIResponse(method: method, url: url.absoluteString, status: status,
                                       body: String(decoding: data.prefix(Self.rawLimit), as: UTF8.self))
            throw APIError(status: status, message: APIError.message(status: status, body: data), response: response)
        }
        return data
    }

    static func retried(_ status: Int, method: String) -> Bool {
        status == 429 || (method == "GET" && [502, 503, 504].contains(status))
    }

    /// Asks each Cockpit data source; one that fails (a custom source can)
    /// is left out while another answers.
    private func eachSource<T>(_ sources: [URL], _ ask: (URL) async throws -> T) async throws -> [T] {
        var answers: [T] = []
        var firstError: Error?
        for source in sources {
            do { answers.append(try await ask(source)) } catch {
                if error is CancellationError { throw error }
                firstError = firstError ?? error
            }
        }
        if answers.isEmpty, let firstError { throw firstError }
        return answers
    }

    private func url(_ path: String, _ query: [String: String] = [:], base: URL = ScalewayAPI.base) -> URL {
        var components = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return components.url!
    }

    /// Fetches every page of a list endpoint: a short page is the last one.
    private func allPages<T>(pageSize: Int = ScalewayAPI.pageSize, _ fetch: (Int) async throws -> [T]) async throws -> [T] {
        var all: [T] = []
        var page = 1
        while true {
            let items = try await fetch(page)
            all += items
            if items.count < pageSize { return all }
            page += 1
        }
    }

    /// A list endpoint that pages with `page_size`; the Instance API uses `per_page`.
    private func pages<T: Decodable>(_ path: String, _ query: [String: String] = [:],
                                     _ field: KeyPath<ListResponse<T>, [T]?>) async throws -> [T] {
        try await allPages { page in
            var query = query
            query["page_size"] = String(Self.pageSize)
            query["page"] = String(page)
            let response: ListResponse<T> = try await send(url(path, query))
            return response[keyPath: field] ?? []
        }
    }

    /// `pages`, each item with every field of it for the "All fields" list.
    /// The typed decoder turns snake case into camel case, dictionary keys
    /// included, so the fields are read from the same page a second time.
    private func detailedPages<T: Decodable>(_ path: String, _ query: [String: String],
                                             _ field: KeyPath<ListResponse<T>, [T]?>, _ name: String,
                                             pageSizeName: String = "page_size",
                                             keyFields: [String] = []) async throws -> [(T, [Detail])] {
        try await allPages { page in
            var query = query
            query[pageSizeName] = String(Self.pageSize)
            query["page"] = String(page)
            let body = try await data(url(path, query))
            let items = try Self.decoder.decode(ListResponse<T>.self, from: body)[keyPath: field] ?? []
            let raw = try JSONDecoder().decode([String: JSONValue].self, from: body)[name]?.array ?? []
            return items.enumerated().map { index, item in
                (item, raw.indices.contains(index) ? Detail.all(in: raw[index].object ?? [:], keyFields: keyFields) : [])
            }
        }
    }

    // MARK: ScalewayClient

    public func listServers(zone: Zone) async throws -> [Server] {
        let servers: [(APIServer, [Detail])] = try await detailedPages(
            "instance/v1/zones/\(zone.rawValue)/servers", [:], \.servers, "servers", pageSizeName: "per_page")
        return servers.map { server, details in
            var server = server.server
            server.details = details
            return server
        }
    }

    public func act(zone: Zone, serverID: String, action: ServerAction) async throws {
        let body = try JSONEncoder().encode(["action": action.rawValue])
        let _: Ignored = try await send(url("instance/v1/zones/\(zone.rawValue)/servers/\(serverID)/action"),
                                        method: "POST", body: body)
    }

    public func costs(period: String) async throws -> MonthlyCosts {
        var discount = 0.0
        let items: [APIConsumption] = try await allPages { page in
            let response: ListResponse<APIConsumption> = try await send(url("billing/v2beta1/consumptions", [
                "organization_id": key.organizationID, "billing_period": period,
                "page_size": String(Self.pageSize), "page": String(page),
            ]))
            discount = abs(response.totalDiscountUntaxedValue ?? discount)
            return response.consumptions ?? []
        }
        return MonthlyCosts(
            items: items.map {
                Consumption(amount: $0.value.amount, category: $0.categoryName, product: $0.productName,
                            project: ($0.projectName ?? "").isEmpty ? $0.projectId : $0.projectName!)
            },
            discount: discount,
            currency: items.first?.value.currencyCode ?? "EUR")
    }

    public func invoices() async throws -> [Invoice] {
        let response: ListResponse<APIInvoice> = try await send(url("billing/v2beta1/invoices", [
            "organization_id": key.organizationID, "order_by": "issued_date_desc",
            "page_size": String(Self.invoiceCount), "page": "1",
        ]))
        return (response.invoices ?? []).map(\.invoice)
    }

    /// Scaleway sends the file as JSON, its content base64 encoded.
    public func invoicePDF(id: String) async throws -> InvoiceFile {
        let file: APIFile = try await send(url("billing/v2beta1/invoices/\(id)/download", ["file_type": "pdf"]))
        guard let data = Data(base64Encoded: file.content) else {
            throw APIError(status: 0, message: "Scaleway sent an invoice that could not be read.")
        }
        let name = (file.name ?? "").isEmpty ? "invoice-\(id).pdf" : file.name!
        return InvoiceFile(name: name.hasSuffix(".pdf") ? name : name + ".pdf", data: data)
    }

    public func hourlyPrices(zone: Zone) async throws -> [String: Double] {
        // The Instance API's own catalogue (`products/servers`) reports 0 for
        // every price; the public Product Catalog has them, keyed by the same
        // commercial type. Retired types carry 0 and are left out.
        let products: [CatalogProduct] = try await pages(
            "product-catalog/v2alpha1/public-catalog/products",
            ["product_types": "instance", "zone": zone.rawValue], \.products)
        let entries = products.filter { $0.unitOfMeasure?.unit == "hour" && $0.price.retailPrice.value > 0 }
            .map { ($0.product, $0.price.retailPrice.value) }
        return Dictionary(entries, uniquingKeysWith: { first, _ in first })
    }

    public func listServerless(region: Region) async throws -> [ServerlessApp] {
        // Containers, functions and jobs are separate products with separate
        // permission sets, not all offered in every region: a key that may see
        // only some of them still lists those.
        async let containers = attempt { try await serverlessApps(region, .container) }
        async let functions = attempt { try await serverlessApps(region, .function) }
        async let jobs = attempt { try await serverlessJobs(region) }
        let results = await [containers, functions, jobs]
        let failures = results.compactMap { result -> APIError? in
            if case .failure(let error) = result { return error as? APIError ?? APIError(status: 0, message: error.localizedDescription) }
            return nil
        }
        let unknown = failures.filter(\.isUnknownService)
        let forbidden = failures.filter(\.isForbidden)
        // Anything else is a real problem; "unknown service" when the region
        // offers none of them, and "may not" when none it offers is allowed.
        if let other = failures.first(where: { !$0.isUnknownService && !$0.isForbidden }) { throw other }
        if unknown.count == results.count { throw unknown[0] }
        if let first = forbidden.first, forbidden.count + unknown.count == results.count { throw first }
        return results.flatMap { (try? $0.get()) ?? [] }
    }

    /// One product's apps in a region, across the key's organization. They
    /// carry no project; their namespace does. Functions can only be listed
    /// per namespace.
    private func serverlessApps(_ region: Region, _ kind: ServerlessApp.Kind) async throws -> [ServerlessApp] {
        let base = kind == .container ? "containers/v1" : "functions/v1beta1"
        let path = "\(base)/regions/\(region.rawValue)"
        let organization = ["organization_id": key.organizationID]
        let namespaces: [APINamespace] = try await pages("\(path)/namespaces", organization, \.namespaces)
        var apps: [(APIServerless, [Detail])] = []
        if kind == .container {
            apps = try await detailedPages("\(path)/containers", organization, \.containers, "containers", keyFields: kind.keyFields)
        } else {
            for namespace in namespaces {
                apps += try await detailedPages("\(path)/functions", ["namespace_id": namespace.id], \.functions, "functions",
                                                keyFields: kind.keyFields)
            }
        }
        let projectOf = Dictionary(namespaces.map { ($0.id, $0.projectId) }, uniquingKeysWith: { first, _ in first })
        return apps.map { a, details in
            ServerlessApp(id: a.id, name: a.name, kind: kind, status: a.status, region: region,
                          projectID: projectOf[a.namespaceId] ?? "", endpoint: a.publicEndpoint ?? a.domainName ?? "",
                          minScale: a.minScale ?? 0, maxScale: a.maxScale ?? 0,
                          error: a.status == "error" ? a.errorMessage ?? "" : "", details: details)
        }
    }

    /// The organization's job definitions in a region. A job has no state of
    /// its own: its status is that of its last run.
    private func serverlessJobs(_ region: Region) async throws -> [ServerlessApp] {
        let path = "serverless-jobs/v1alpha1/regions/\(region.rawValue)"
        let jobs: [(APIJobDefinition, [Detail])] = try await detailedPages(
            "\(path)/job-definitions", ["organization_id": key.organizationID], \.jobDefinitions, "job_definitions",
            keyFields: ServerlessApp.Kind.job.keyFields)
        var apps: [ServerlessApp] = []
        for (job, details) in jobs {
            let runs: ListResponse<APIJobRun> = try await send(url("\(path)/job-runs", [
                "job_definition_id": job.id, "order_by": "created_at_desc", "page_size": "1",
            ]))
            apps.append(ServerlessApp(id: job.id, name: job.name, kind: .job, status: runs.jobRuns?.first?.state ?? "not run yet",
                                      region: region, projectID: job.projectId, endpoint: "", minScale: 0, maxScale: 0,
                                      cron: job.cronSchedule?.schedule ?? "", timeZone: job.cronSchedule?.timezone ?? "",
                                      details: details))
        }
        return apps
    }

    private func jobsPath(_ region: Region) -> String { "serverless-jobs/v1alpha1/regions/\(region.rawValue)" }

    public func jobRuns(region: Region, jobID: String) async throws -> [JobRun] {
        let response: [String: JSONValue] = try await send(url("\(jobsPath(region))/job-runs", [
            "job_definition_id": jobID, "order_by": "created_at_desc", "page_size": String(Self.runCount),
        ]), decoder: JSONDecoder())
        return (response["job_runs"]?.array ?? []).compactMap { $0.object.flatMap(JobRun.init) }
    }

    public func jobRun(region: Region, id: String) async throws -> JobRun {
        let item: [String: JSONValue] = try await send(url("\(jobsPath(region))/job-runs/\(id)"), decoder: JSONDecoder())
        guard let run = JobRun(item) else { throw APIError(status: 0, message: "Scaleway sent a run that could not be read.") }
        return run
    }

    public func startJob(region: Region, jobID: String) async throws {
        let _: Ignored = try await send(url("\(jobsPath(region))/job-definitions/\(jobID)/start"), method: "POST", body: Data("{}".utf8))
    }

    public func stopJobRun(region: Region, id: String) async throws {
        let _: Ignored = try await send(url("\(jobsPath(region))/job-runs/\(id)/stop"), method: "POST", body: Data("{}".utf8))
    }

    public func functionCrons(region: Region, functionID: String) async throws -> [FunctionCron] {
        let crons: [APICron] = try await pages("functions/v1beta1/regions/\(region.rawValue)/crons",
                                               ["function_id": functionID], \.crons)
        return crons.map { FunctionCron(name: $0.name ?? "", schedule: $0.schedule, status: $0.status ?? "") }
    }

    public func events(region: Region, resourceID: String) async throws -> [AuditEvent] {
        let format = ISO8601DateFormatter()
        let response: [String: JSONValue] = try await send(url("audit-trail/v1alpha1/regions/\(region.rawValue)/events", [
            "organization_id": key.organizationID, "resource_id": resourceID, "order_by": "recorded_at_desc",
            "recorded_after": format.string(from: Date().addingTimeInterval(-30 * 86400)), "page_size": String(Self.eventCount),
        ]), decoder: JSONDecoder())
        let items = (response["events"]?.array ?? []).compactMap(\.object)
        // Who: a user's email or an application's name, where the key may read IAM.
        var names: [String: String] = [:]
        for id in Set(items.compactMap { $0["principal"]?.object?["id"]?.string }) {
            names[id] = await principalName(id)
        }
        return items.compactMap { item in
            guard let time = item["recorded_at"]?.string.flatMap(parseScalewayDate) else { return nil }
            let principal = item["principal"]?.object?["id"]?.string ?? ""
            return AuditEvent(time: time,
                              action: auditAction(item["method_name"]?.string ?? "", body: item["request_body"]?.object ?? [:]),
                              who: names[principal] ?? (principal.isEmpty ? "Scaleway" : principal),
                              sourceIP: item["source_ip"]?.string ?? "",
                              denied: item["status_code"]?.number == 403)
        }
    }

    private func principalName(_ id: String) async -> String? {
        if let user: [String: JSONValue] = try? await send(url("iam/v1alpha1/users/\(id)"), decoder: JSONDecoder()) {
            return user["email"]?.string ?? user["username"]?.string
        }
        let application: [String: JSONValue]? = try? await send(url("iam/v1alpha1/applications/\(id)"), decoder: JSONDecoder())
        return application?["name"]?.string
    }

    public func databaseBackups(region: Region, instanceID: String) async throws -> [DatabaseBackup] {
        let response: [String: JSONValue] = try await send(url("rdb/v1/regions/\(region.rawValue)/backups", [
            "instance_id": instanceID, "order_by": "created_at_desc", "page_size": String(Self.backupCount),
        ]), decoder: JSONDecoder())
        return (response["database_backups"]?.array ?? []).compactMap(\.object).map { b in
            DatabaseBackup(name: b["name"]?.string ?? "", database: b["database_name"]?.string ?? "",
                           status: b["status"]?.string ?? "",
                           created: b["created_at"]?.string.flatMap(parseScalewayDate),
                           expires: b["expires_at"]?.string.flatMap(parseScalewayDate),
                           size: b["size"]?.number.map { Int64($0) })
        }
    }

    public func call(endpoint: String) async throws -> EndpointResponse {
        guard let url = URL(string: endpoint.contains("://") ? endpoint : "https://\(endpoint)") else {
            throw APIError(status: 0, message: "The endpoint is not a URL.")
        }
        let start = Date()
        let (data, status) = try await transport.send(URLRequest(url: url))
        let body = String(decoding: data.prefix(Self.bodyLimit), as: UTF8.self)
        return EndpointResponse(status: status, body: body, seconds: Date().timeIntervalSince(start))
    }

    public func listResources(_ product: Product, place: String?) async throws -> [Resource] {
        let path = product.path(at: place)
        // The Instance API filters by `organization` and pages by at most 50
        // with `per_page`; the others say `organization_id` and `page_size`.
        let instanceAPI = path.hasPrefix("instance/")
        let pageSize = 50
        let items: [JSONValue] = try await allPages(pageSize: pageSize) { page in
            let query = instanceAPI
                ? ["organization": key.organizationID, "per_page": String(pageSize), "page": String(page)]
                : ["organization_id": key.organizationID, "page_size": String(pageSize), "page": String(page)]
            let response: [String: JSONValue] = try await send(url(path, query), decoder: JSONDecoder())
            return response[product.field]?.array ?? []
        }
        return items.compactMap { $0.object.flatMap { Resource($0, product: product, place: place) } }
    }

    public func projectNames() async throws -> [String: String] {
        let projects: [APIProject] = try await pages("account/v3/projects", ["organization_id": key.organizationID], \.projects)
        return Dictionary(projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    private func attempt<T: Sendable>(_ work: () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    /// The project's Cockpit data sources of one type in the region: Scaleway's
    /// own and any custom one the user pushes to.
    private func dataSources(_ target: CockpitTarget, type: String) async throws -> [URL] {
        let sources: [APIDataSource] = try await pages(
            "cockpit/v1/regions/\(target.region.rawValue)/data-sources",
            ["project_id": target.projectID, "types": type], \.dataSources)
        return sources.compactMap { URL(string: $0.url) }
    }

    public func logs(target: CockpitTarget, from: Date, to: Date, levels: Set<LogLevel>) async throws -> LogResult {
        let sources = try await dataSources(target, type: "logs")
        func nanoseconds(_ date: Date) -> String { "\(Int64(date.timeIntervalSince1970 * 1000))000000" }
        let responses: [LokiResponse] = try await eachSource(sources) { base in
            try await send(url("loki/api/v1/query_range", [
                "query": logQuery(selector: target.selector, levels: levels),
                "start": nanoseconds(from),
                "end": nanoseconds(to),
                "limit": String(Self.logLimit),
                "direction": "backward",
            ], base: base), decoder: JSONDecoder())
        }
        return LogResult(sources: sources.count, lines: Self.logLines(responses))
    }

    // Metrics data sources speak the Prometheus HTTP API under /prometheus.

    public func metricNames(target: CockpitTarget, from: Date, to: Date) async throws -> MetricNames {
        let sources = try await dataSources(target, type: "metrics")
        let responses: [PrometheusNames] = try await eachSource(sources) { base in
            try await send(url("prometheus/api/v1/label/__name__/values", [
                "match[]": target.selector,
                "start": String(Int(from.timeIntervalSince1970)), "end": String(Int(to.timeIntervalSince1970)),
            ], base: base))
        }
        return MetricNames(sources: sources.count, names: Set(responses.flatMap(\.data)).sorted())
    }

    public func metric(_ name: String, target: CockpitTarget, from: Date, to: Date) async throws -> [MetricSeries] {
        let start = Int(from.timeIntervalSince1970), end = Int(to.timeIntervalSince1970)
        let step = metricStep(seconds: end - start)
        var firstError: Error?
        var answered = false
        for base in try await dataSources(target, type: "metrics") {
            let response: PrometheusMatrix
            do {
                response = try await send(url("prometheus/api/v1/query_range", [
                    "query": metricQuery(name, selector: target.selector, step: step),
                    "start": String(start), "end": String(end),
                    "step": String(step),
                ], base: base))
            } catch {
                // Another source may have it.
                if error is CancellationError { throw error }
                firstError = firstError ?? error
                continue
            }
            answered = true
            // The first source with data is the one that has the metric.
            let series = response.data.result.filter { !$0.values.isEmpty }.map { s in
                MetricSeries(instance: s.metric?["resource_instance"] ?? "",
                             points: s.values.map { MetricPoint(time: Date(timeIntervalSince1970: $0.time), value: $0.value) })
            }
            if !series.isEmpty { return series.sorted { $0.instance < $1.instance } }
        }
        if !answered, let firstError { throw firstError }
        return []
    }

    /// Loki's streams merged into one list, newest first.
    static func logLines(_ responses: [LokiResponse], limit: Int = logLimit) -> [LogLine] {
        responses
            .flatMap { $0.data.result }
            .flatMap { stream in
                stream.values.compactMap { pair -> LogLine? in
                    guard pair.count == 2, let ns = Double(pair[0]) else { return nil }
                    return LogLine(time: Date(timeIntervalSince1970: ns / 1e9), line: pair[1], labels: stream.stream ?? [:])
                }
            }
            .sorted { $0.time > $1.time }
            .prefix(limit)
            .map { $0 }
    }
}

// MARK: Wire formats

/// Any JSON object, ignored.
struct Ignored: Decodable {}

/// Every list response the client reads, by its list field.
struct ListResponse<T: Decodable>: Decodable {
    var servers: [T]?
    var consumptions: [T]?
    var namespaces: [T]?
    var containers: [T]?
    var functions: [T]?
    var jobDefinitions: [T]?
    var projects: [T]?
    var jobRuns: [T]?
    var dataSources: [T]?
    var products: [T]?
    var invoices: [T]?
    var crons: [T]?
    var totalDiscountUntaxedValue: Double?
}

struct APIServer: Decodable {
    struct IP: Decodable { var address: String }
    var id: String
    var name: String
    var state: String
    var commercialType: String
    var zone: String
    var project: String
    var tags: [String]?
    var publicIps: [IP]?
    var creationDate: String?

    var server: Server {
        Server(id: id, name: name, state: ServerState(apiValue: state), commercialType: commercialType,
               zone: Zone(rawValue: zone) ?? .frPar1, project: project, tags: tags ?? [],
               publicIPs: (publicIps ?? []).map(\.address), created: creationDate.flatMap(parseScalewayDate))
    }
}

/// google.type.Money: whole units (a number or a string) plus nanos.
struct Money: Decodable {
    var currencyCode: String?
    var amount: Double

    enum CodingKeys: String, CodingKey { case currencyCode, units, nanos }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        currencyCode = try c.decodeIfPresent(String.self, forKey: .currencyCode)
        let units: Double
        if let number = try? c.decodeIfPresent(Double.self, forKey: .units) {
            units = number
        } else {
            units = Double(try c.decodeIfPresent(String.self, forKey: .units) ?? "0") ?? 0
        }
        let nanos = try c.decodeIfPresent(Double.self, forKey: .nanos) ?? 0
        amount = units + nanos / 1e9
    }
}

struct APIConsumption: Decodable {
    var value: Money
    var categoryName: String
    var productName: String
    var projectName: String?
    var projectId: String
}

struct APIInvoice: Decodable {
    var id: String
    var number: Int?
    var billingPeriod: String?
    var startDate: String?
    var issuedDate: String?
    var totalTaxed: Money?
    var state: String?

    var invoice: Invoice {
        Invoice(id: id, number: number.map(String.init) ?? "", period: String((billingPeriod ?? startDate ?? "").prefix(7)),
                issued: issuedDate.flatMap(parseScalewayDate), total: totalTaxed?.amount ?? 0,
                currency: totalTaxed?.currencyCode ?? "EUR", state: state ?? "")
    }
}

struct APIFile: Decodable {
    var name: String?
    var content: String
}

struct CatalogProduct: Decodable {
    struct Price: Decodable {
        struct Amount: Decodable {
            var units: Double
            var nanos: Double
            var value: Double { units + nanos / 1e9 }
        }
        var retailPrice: Amount
    }
    struct Unit: Decodable { var unit: String }
    var product: String
    var price: Price
    var unitOfMeasure: Unit?
}

struct APINamespace: Decodable {
    var id: String
    var projectId: String
}

struct APIJobDefinition: Decodable {
    struct Cron: Decodable {
        var schedule: String
        var timezone: String
    }
    var id: String
    var name: String
    var projectId: String
    var cronSchedule: Cron?
}

struct APIJobRun: Decodable { var state: String }

struct APICron: Decodable {
    var name: String?
    var schedule: String
    var status: String?
}

struct APIProject: Decodable {
    var id: String
    var name: String
}

struct APIServerless: Decodable {
    var id: String
    var name: String
    var status: String
    var namespaceId: String
    var minScale: Int?
    var maxScale: Int?
    var publicEndpoint: String?  // containers
    var domainName: String?  // functions
    var errorMessage: String?
}

struct APIDataSource: Decodable {
    var url: String
}

struct PrometheusNames: Decodable {
    var data: [String]
}

struct PrometheusMatrix: Decodable {
    /// A sample is `[unix time, "value"]`.
    struct Sample: Decodable {
        var time: Double
        var value: Double

        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            time = try c.decode(Double.self)
            value = Double(try c.decode(String.self)) ?? .nan
        }
    }
    struct Series: Decodable {
        var metric: [String: String]?
        var values: [Sample]
    }
    struct Payload: Decodable { var result: [Series] }
    var data: Payload
}

struct LokiResponse: Decodable {
    struct Payload: Decodable { var result: [Stream] }
    struct Stream: Decodable {
        /// The stream's labels, read without the snake case decoder, which
        /// would rename them.
        var stream: [String: String]?
        var values: [[String]]
    }
    var data: Payload
}
