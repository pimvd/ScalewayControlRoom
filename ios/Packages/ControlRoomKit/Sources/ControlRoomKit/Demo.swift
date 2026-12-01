import Foundation

/// The demo lets App Review, screenshots and curious users try the app
/// without a Scaleway account. Everything here is made up. State is shared,
/// so a server stopped on one screen is stopped on all of them.
public struct DemoClient: ScalewayClient {
    let latency: Duration
    let settle: Duration

    public init(latency: Duration = .milliseconds(300), settle: Duration = .seconds(3)) {
        self.latency = latency
        self.settle = settle
    }

    public func listServers(zone: Zone) async throws -> [Server] {
        try await Task.sleep(for: latency)
        return await DemoState.shared.servers.filter { $0.zone == zone }
    }

    public func act(zone: Zone, serverID: String, action: ServerAction) async throws {
        try await Task.sleep(for: latency)
        let busy: ServerState = action == .poweroff ? .stopping : .starting
        let done: ServerState = action == .poweroff ? .stopped : .running
        await DemoState.shared.set(serverID, busy)
        let settle = self.settle
        Task {
            try? await Task.sleep(for: settle)
            await DemoState.shared.set(serverID, done)
        }
    }

    public func costs(period: String) async throws -> MonthlyCosts {
        try await Task.sleep(for: latency)
        return Demo.monthCosts(period: period)
    }

    /// The three months before this one, billed for their costs plus 21% VAT.
    public func invoices() async throws -> [Invoice] {
        try await Task.sleep(for: latency)
        let periods = recentPeriods(now: Date(), count: 4)
        return (1..<periods.count).map { i in
            Invoice(id: "demo-invoice-\(i)", number: String(10483 - i), period: periods[i],
                    issued: parseScalewayDate("\(periods[i - 1])-01T09:00:00Z"),
                    total: (total(Demo.monthCosts(period: periods[i])) * 1.21 * 100).rounded() / 100, currency: "EUR", state: "paid")
        }
    }

    public func invoicePDF(id: String) async throws -> InvoiceFile {
        try await Task.sleep(for: latency)
        return InvoiceFile(name: "controlroom-demo-invoice.pdf", data: Demo.invoicePDF)
    }

    public func hourlyPrices(zone: Zone) async throws -> [String: Double] {
        Demo.prices
    }

    public func listServerless(region: Region) async throws -> [ServerlessApp] {
        try await Task.sleep(for: latency)
        return Demo.apps.filter { $0.region == region }
    }

    /// No latency: the Other tab asks this some 170 times.
    public func listResources(_ product: Product, place: String?) async throws -> [Resource] {
        Demo.resources.filter { $0.type == product.type && ($0.location == place || place == nil) }
    }

    public func projectNames() async throws -> [String: String] {
        ["webshop": "Webshop", "tooling": "Tooling", "ml": "Machine learning"]
    }

    public func jobRuns(region: Region, jobID: String) async throws -> [JobRun] {
        try await Task.sleep(for: latency)
        return jobID == Demo.backupJob ? await DemoState.shared.runs : []
    }

    public func jobRun(region: Region, id: String) async throws -> JobRun {
        try await Task.sleep(for: latency)
        guard let run = await DemoState.shared.runs.first(where: { $0.id == id }) else {
            throw APIError(status: 404, message: "Job run not found")
        }
        return run
    }

    public func startJob(region: Region, jobID: String) async throws {
        try await Task.sleep(for: latency)
        let id = "demo-run-\(UUID().uuidString.prefix(8).lowercased())"
        let now = Date()
        await DemoState.shared.add(Demo.run(id: id, state: "running", created: now, started: now))
        let settle = self.settle
        Task {
            try? await Task.sleep(for: settle)
            await DemoState.shared.finish(id, "succeeded")
        }
    }

    public func stopJobRun(region: Region, id: String) async throws {
        try await Task.sleep(for: latency)
        await DemoState.shared.finish(id, "interrupted")
    }

    public func functionCrons(region: Region, functionID: String) async throws -> [FunctionCron] {
        try await Task.sleep(for: latency)
        return functionID == "demo-f2" ? [FunctionCron(name: "every-morning", schedule: "0 6 * * *", status: "ready")] : []
    }

    public func events(region: Region, resourceID: String) async throws -> [AuditEvent] {
        try await Task.sleep(for: latency)
        return Demo.events(for: resourceID, now: Date())
    }

    public func databaseBackups(region: Region, instanceID: String) async throws -> [DatabaseBackup] {
        try await Task.sleep(for: latency)
        return Demo.resources.contains { $0.id == instanceID && $0.type == "Managed Database" } ? Demo.backups(now: Date()) : []
    }

    public func call(endpoint: String) async throws -> EndpointResponse {
        try await Task.sleep(for: latency)
        let time = ISO8601DateFormatter().string(from: Date())
        return EndpointResponse(status: 200, body: #"{"status": "ok", "handled_at": "\#(time)"}"#, seconds: 0.142)
    }

    public func logs(target: CockpitTarget, from: Date, to: Date, levels: Set<LogLevel>) async throws -> LogResult {
        try await Task.sleep(for: latency)
        return LogResult(sources: 1, lines: Demo.logs(for: target.resourceID, end: min(to, Date())).filter { $0.time >= from })
    }

    public func metricNames(target: CockpitTarget, from: Date, to: Date) async throws -> MetricNames {
        try await Task.sleep(for: latency)
        if target.resourceID.hasPrefix("demo-run-") { return MetricNames(sources: 1, names: Demo.runMetricNames) }
        let hasMetrics = Demo.apps.contains { $0.id == target.resourceID }
        return MetricNames(sources: 1, names: hasMetrics ? Demo.metricNames : [])
    }

    public func metric(_ name: String, target: CockpitTarget, from: Date, to: Date) async throws -> [MetricSeries] {
        try await Task.sleep(for: latency)
        let points = Demo.metric(name, from: from, to: min(to, Date()))
        // The instance count is for the app as a whole, a run is one; the
        // rest per instance.
        if name == "instances" || target.resourceID.hasPrefix("demo-run-") {
            return [MetricSeries(instance: "", points: points)]
        }
        return [("deployment-7f9c-k2x8p", 1.0), ("deployment-7f9c-q4m1z", 0.7)].map { instance, share in
            MetricSeries(instance: instance, points: points.map { MetricPoint(time: $0.time, value: $0.value * share) })
        }
    }
}

actor DemoState {
    static let shared = DemoState()
    var servers = Demo.servers
    /// The backup job's runs, newest first.
    var runs = Demo.jobRuns(now: Date())

    func set(_ id: String, _ state: ServerState) {
        if let index = servers.firstIndex(where: { $0.id == id }) { servers[index].state = state }
    }

    func add(_ run: JobRun) { runs.insert(run, at: 0) }

    /// Ends a run that is still going, with `state`.
    func finish(_ id: String, _ state: String) {
        guard let index = runs.firstIndex(where: { $0.id == id }), runs[index].isActive else { return }
        let run = runs[index]
        runs[index] = Demo.run(id: run.id, state: state, created: run.created!, started: run.started, terminated: Date())
    }

    /// For tests: start from the initial demo state again.
    func reset() {
        servers = Demo.servers
        runs = Demo.jobRuns(now: Date())
    }
}

public enum Demo {
    static let servers: [Server] = [
        server(Server(id: "demo-1", name: "web-prod-1", state: .running, commercialType: "PRO2-S", zone: .frPar1,
                      project: "webshop", tags: ["prod"]), image: "Ubuntu 24.04 Noble Numbat", disk: 50),
        server(Server(id: "demo-2", name: "web-prod-2", state: .running, commercialType: "PRO2-S", zone: .frPar2,
                      project: "webshop", tags: ["prod"]), image: "Ubuntu 24.04 Noble Numbat", disk: 50),
        server(Server(id: "demo-3", name: "staging", state: .running, commercialType: "DEV1-M", zone: .frPar1,
                      project: "webshop", tags: ["dev"]), image: "Ubuntu 24.04 Noble Numbat", disk: 40),
        server(Server(id: "demo-4", name: "ci-runner", state: .running, commercialType: "GP1-XS", zone: .nlAms1,
                      project: "tooling", tags: ["dev"]), image: "Debian 12 Bookworm", disk: 150),
        server(Server(id: "demo-5", name: "gpu-training", state: .stopped, commercialType: "L4-1-24G", zone: .frPar2,
                      project: "ml", tags: ["dev"]), image: "Ubuntu Jammy GPU OS 12", disk: 125),
        server(Server(id: "demo-6", name: "old-wordpress", state: .stopped, commercialType: "DEV1-S", zone: .nlAms1,
                      project: "tooling"), image: "WordPress", disk: 20),
    ]

    /// The fields of a list item like Scaleway's, for the "All fields" list.
    private static func details(_ json: String, keyFields: [String] = []) -> [Detail] {
        Detail.all(in: try! JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8)), keyFields: keyFields)
    }

    private static func server(_ server: Server, image: String, disk: Int) -> Server {
        var server = server
        let tags = server.tags.map { "\"\($0)\"" }.joined(separator: ", ")
        server.details = details("""
            {"commercial_type": "\(server.commercialType)", "hostname": "\(server.name)", "tags": [\(tags)],
             "arch": "x86_64", "image": {"name": "\(image)", "arch": "x86_64"}, "boot_type": "local",
             "volumes": {"0": {"name": "\(server.name)-root", "volume_type": "sbs_volume", "size": \(disk)000000000}},
             "security_group": {"name": "Default security group"}, "routed_ip_enabled": true, "enable_ipv6": false,
             "protected": false, "allowed_actions": ["poweroff", "terminate", "reboot", "backup"],
             "creation_date": "2026-02-10T08:00:00Z", "modification_date": "2026-11-02T14:21:00Z"}
            """)
        return server
    }

    /// Older months a little different, so the history does not look copied.
    static func monthCosts(period: String) -> MonthlyCosts {
        let month = Int(period.suffix(2)) ?? 1
        let factor = 1 - Double(month % 3) * 0.08
        return MonthlyCosts(
            items: costs.map {
                Consumption(amount: ($0.amount * factor * 100).rounded() / 100, category: $0.category,
                            product: $0.product, project: $0.project)
            },
            discount: 0, currency: "EUR")
    }

    /// A one-page PDF that says it is made up. Built rather than stored: a
    /// PDF's cross-reference table holds byte offsets and trailing spaces.
    static let invoicePDF: Data = {
        let text = "BT /F1 20 Tf 72 760 Td (ControlRoom demo invoice) Tj 0 -30 Td /F1 12 Tf (Made-up data. This is not a real invoice.) Tj ET"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>",
            "<< /Length \(text.utf8.count) >>\nstream\n\(text)\nendstream",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]
        var pdf = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(pdf.utf8.count)
            pdf += "\(index + 1) 0 obj\n\(object)\nendobj\n"
        }
        let xref = pdf.utf8.count
        pdf += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        pdf += offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        pdf += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(pdf.utf8)
    }()

    static let prices: [String: Double] = [
        "DEV1-S": 0.0109, "DEV1-M": 0.0219, "GP1-XS": 0.091, "PRO2-S": 0.219, "L4-1-24G": 0.75,
    ]

    static let costs: [Consumption] = [
        Consumption(amount: 112.4, category: "Compute", product: "Instances PRO2-S", project: "webshop"),
        Consumption(amount: 11.8, category: "Compute", product: "Instances DEV1-M", project: "webshop"),
        Consumption(amount: 49.1, category: "Compute", product: "Instances GP1-XS", project: "tooling"),
        Consumption(amount: 36.0, category: "Compute", product: "Instances L4-1-24G", project: "ml"),
        Consumption(amount: 8.6, category: "Storage", product: "Block Storage", project: "webshop"),
        Consumption(amount: 2.3, category: "Storage", product: "Object Storage", project: "tooling"),
        Consumption(amount: 2.9, category: "Network", product: "Flexible IP", project: "webshop"),
        Consumption(amount: 1.2, category: "Observability", product: "Cockpit", project: "webshop"),
    ]

    /// Read from list items like Scaleway's, as real resources are, so the
    /// detail screen has its fields.
    static let resources: [Resource] = [
        resource("Managed Database", "fr-par", """
            {"id": "demo-r1", "name": "orders-db", "status": "ready", "region": "fr-par", "project_id": "webshop",
             "engine": "PostgreSQL-16", "node_type": "db-gp-s", "is_ha_cluster": true, "tags": ["prd"],
             "volume": {"type": "sbs_5k", "size": 50000000000}, "endpoint": {"ip": "51.159.24.110", "port": 5432},
             "backup_schedule": {"frequency": 24, "retention": 7, "disabled": false},
             "settings": [{"name": "max_connections", "value": "200"}], "created_at": "2026-03-02T09:12:00Z"}
            """),
        resource("Redis", "fr-par-1", """
            {"id": "demo-r2", "name": "sessions", "status": "ready", "zone": "fr-par-1", "project_id": "webshop",
             "version": "7.2.5", "node_type": "RED1-S", "cluster_size": 1, "tls_enabled": true,
             "endpoints": [{"ips": ["10.12.0.4"], "port": 6379}], "created_at": "2026-03-02T09:20:00Z"}
            """),
        resource("Block volume", "fr-par-1", """
            {"id": "demo-r3", "name": "uploads", "status": "in_use", "zone": "fr-par-1", "project_id": "webshop",
             "type": "sbs_15k", "size": 200000000000, "specs": {"perf_iops": 15000, "class": "sbs"},
             "created_at": "2026-04-11T14:03:00Z"}
            """),
        resource("Flexible IP", "fr-par-1", """
            {"id": "demo-r4", "address": "51.15.10.20", "state": "attached", "zone": "fr-par-1", "project": "webshop",
             "reverse": "shop.example.com", "type": "routed_ipv4", "server": {"id": "demo-s1", "name": "web-1"}}
            """),
        resource("Load Balancer", "fr-par-1", """
            {"id": "demo-r5", "name": "web-lb", "status": "ready", "zone": "fr-par-1", "project_id": "webshop",
             "type": "lb-s", "ip": [{"ip_address": "51.159.30.40", "reverse": "lb.example.com"}],
             "frontend_count": 2, "backend_count": 1, "ssl_compatibility_level": "ssl_compatibility_level_intermediate"}
            """),
        resource("Transactional Email", "fr-par", """
            {"id": "demo-r6", "name": "mail.example.com", "status": "checked", "region": "fr-par", "project_id": "webshop",
             "reputation": {"status": "excellent", "score": 98}, "statistics": {"sent_count": 1284, "failed_count": 3},
             "spf_config": "include:_spf.tem.scaleway.com", "last_valid_at": "2026-11-21T03:40:00Z"}
            """),
        resource("Secret", "fr-par", """
            {"id": "demo-r7", "name": "stripe-api-key", "status": "ready", "region": "fr-par", "project_id": "webshop",
             "description": "Live key for the checkout API", "type": "opaque", "version_count": 3, "path": "/checkout",
             "protected": false, "tags": ["prd"], "updated_at": "2026-10-30T16:45:00Z"}
            """),
        resource("DNS zone", nil, """
            {"domain": "example.com", "subdomain": "", "status": "active", "project_id": "webshop",
             "ns": ["ns0.dom.scw.cloud", "ns1.dom.scw.cloud"], "linked_products": [], "updated_at": "2026-09-14T08:00:00Z"}
            """),
        resource("Managed Database", "fr-par", """
            {"id": "demo-r9", "name": "metabase-db", "status": "ready", "region": "fr-par", "project_id": "tooling",
             "engine": "PostgreSQL-16", "node_type": "db-dev-s", "is_ha_cluster": false,
             "volume": {"type": "sbs_5k", "size": 10000000000}, "endpoint": {"ip": "51.159.24.120", "port": 18342},
             "backup_schedule": {"frequency": 24, "retention": 7, "disabled": false}, "created_at": "2026-05-20T10:00:00Z"}
            """),
        // Billed for nothing.
        resource("Block volume", "fr-par-1", """
            {"id": "demo-r10", "name": "old-uploads", "status": "available", "zone": "fr-par-1", "project_id": "webshop",
             "type": "sbs_5k", "size": 100000000000, "references": [], "created_at": "2026-02-03T11:00:00Z"}
            """),
        resource("Flexible IP", "fr-par-1", """
            {"id": "demo-r11", "address": "51.15.10.99", "state": "detached", "zone": "fr-par-1", "project": "webshop",
             "type": "routed_ipv4", "server": null}
            """),
        resource("Block snapshot", "fr-par-1", """
            {"id": "demo-r12", "name": "before-migration", "status": "available", "zone": "fr-par-1", "project_id": "webshop",
             "size": 50000000000, "parent_volume": {"name": "uploads"}, "created_at": "2026-03-14T18:20:00Z"}
            """),
    ]

    private static func resource(_ type: String, _ place: String?, _ json: String) -> Resource {
        let product = Products.all.first { $0.type == type }!
        let item = try! JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
        return Resource(item, product: product, place: place)!
    }

    static let apps: [ServerlessApp] = [
        app("demo-c1", "checkout-api", .container, "webshop", 5),
        app("demo-c2", "image-resizer", .container, "webshop", 10),
        app("demo-f1", "stripe-webhook", .function, "webshop", 3),
        app("demo-f2", "nightly-report", .function, "tooling", 1),
        ServerlessApp(id: "demo-j1", name: "db-backup", kind: .job, status: "succeeded", region: .frPar,
                      projectID: "tooling", endpoint: "", minScale: 0, maxScale: 0, cron: "0 3 * * *", timeZone: "Europe/Paris",
                      details: details("""
                          {"image_uri": "rg.fr-par.scw.cloud/tooling/pg-backup:16", "command": "/usr/local/bin/backup.sh",
                           "cpu_limit": 1000, "memory_limit": 1024, "local_storage_capacity": 5000, "job_timeout": "3600s",
                           "cron_schedule": {"schedule": "0 3 * * *", "timezone": "Europe/Paris"},
                           "created_at": "2026-04-02T10:15:00Z", "updated_at": "2026-10-12T08:40:00Z"}
                          """, keyFields: ServerlessApp.Kind.job.keyFields)),
    ]

    private static func app(_ id: String, _ name: String, _ kind: ServerlessApp.Kind, _ project: String,
                            _ maxScale: Int) -> ServerlessApp {
        let endpoint = "\(name)-demo.functions.fnc.fr-par.scw.cloud"
        let code = kind == .container
            ? "\"registry_image\": \"rg.fr-par.scw.cloud/\(project)/\(name):1.8.2\", \"port\": 8080, \"cpu_limit\": 1000, \"memory_limit\": 2048"
            : "\"runtime\": \"node22\", \"handler\": \"handler.handle\", \"cpu_limit\": 140, \"memory_limit\": 256"
        return ServerlessApp(id: id, name: name, kind: kind, status: "ready", region: .frPar, projectID: project,
                             endpoint: endpoint, minScale: 0, maxScale: maxScale, details: details("""
                                 {\(code), "min_scale": 0, "max_scale": \(maxScale), "privacy": "public",
                                  "timeout": "300s", "http_option": "redirected", "sandbox": "v2",
                                  "domain_name": "\(endpoint)", "created_at": "2026-03-02T09:30:00Z",
                                  "updated_at": "2026-11-27T16:05:00Z"}
                                 """, keyFields: kind.keyFields))
    }

    private static let logLines = [
        "INFO GET /api/cart 200 18ms",
        "INFO POST /api/checkout 201 142ms",
        "DEBUG cart 7731 has 3 items",
        "INFO payment confirmed for order 10482",
        "INFO GET /healthz 200 1ms",
        "ERROR POST /api/checkout 402 96ms: card declined",
        "INFO GET /api/products?page=2 200 31ms",
        "WARN cache miss for product 8812, loading from database",
    ]

    static let metricNames = ["cpu_usage_ratio", "http_requests_total", "instances", "memory_usage_bytes"]
    /// Scaleway's recording rules for job runs.
    static let runMetricNames = ["serverless_job_run:cpu_usage_seconds_total:rate30s", "serverless_job_run:memory_usage_bytes",
                                 "serverless_job_run:state_succeeded"]

    /// A plausible day of traffic: a slow wave with some wobble.
    static func metric(_ name: String, from: Date, to: Date) -> [MetricPoint] {
        let (base, swing): (Double, Double) = switch name {
        case "cpu_usage_ratio": (0.35, 0.2)
        case "http_requests_total": (40, 25)
        case "instances": (2, 1)
        case _ where name.contains("cpu_usage_seconds"): (0.4, 0.15)
        default: (180_000_000, 60_000_000)
        }
        let seconds = max(0, Int(to.timeIntervalSince(from)))
        let step = Double(metricStep(seconds: seconds))
        let count = seconds / Int(step)
        return (0...count).map { i in
            let time = to.addingTimeInterval(-Double(count - i) * step)
            let phase = time.timeIntervalSince1970 / 3600
            var value = base + swing * sin(phase / 2) + swing * 0.3 * sin(phase * 7)
            if name == "instances" { value = value.rounded() }
            return MetricPoint(time: time, value: max(0, value))
        }
    }

    /// A few days of changes: who started, stopped, deployed or edited it.
    static func events(for resourceID: String, now: Date) -> [AuditEvent] {
        func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }
        if servers.contains(where: { $0.id == resourceID }) {
            return [AuditEvent(time: ago(2), action: "Server action: poweron", who: "alex@example.com", sourceIP: "84.21.40.17"),
                    AuditEvent(time: ago(14), action: "Server action: poweroff", who: "alex@example.com", sourceIP: "84.21.40.17"),
                    AuditEvent(time: ago(76), action: "Update server", who: "terraform", sourceIP: "51.158.20.4")]
        }
        if apps.contains(where: { $0.id == resourceID && $0.kind != .job }) {
            let kind = apps.first { $0.id == resourceID }!.kind.rawValue
            return [AuditEvent(time: ago(3), action: "Deploy \(kind)", who: "github-deploy", sourceIP: "140.82.112.3"),
                    AuditEvent(time: ago(27), action: "Update \(kind)", who: "sam@example.com", sourceIP: "84.21.40.17"),
                    AuditEvent(time: ago(28), action: "Delete \(kind)", who: "sam@example.com", sourceIP: "84.21.40.17", denied: true)]
        }
        return [AuditEvent(time: ago(50), action: "Update", who: "terraform", sourceIP: "51.158.20.4"),
                AuditEvent(time: ago(410), action: "Create", who: "terraform", sourceIP: "51.158.20.4")]
    }

    /// A week of nightly backups.
    static func backups(now: Date) -> [DatabaseBackup] {
        let day = 86400.0
        let night = (now.timeIntervalSince1970 / day).rounded(.down) * day + 3600
        return (0..<7).map { i in
            let created = Date(timeIntervalSince1970: night - Double(i) * day)
            return DatabaseBackup(name: "auto-\(i)", database: "orders", status: "ready", created: created,
                                  expires: created.addingTimeInterval(7 * day), size: 1_200_000_000 + Int64(i) * 4_000_000)
        }
    }

    static let backupJob = "demo-j1"
    /// The run that failed, among the backup job's last ten.
    static let failedRun = "demo-run-3"

    /// The backup job's last ten nightly runs, at 02:00 UTC, one of them failed.
    static func jobRuns(now: Date) -> [JobRun] {
        let day = 86400.0
        var night = (now.timeIntervalSince1970 / day).rounded(.down) * day + 7200
        if night > now.timeIntervalSince1970 { night -= day }
        return (0..<10).map { i in
            let created = Date(timeIntervalSince1970: night - Double(i) * day)
            let started = created.addingTimeInterval(4)
            let failed = "demo-run-\(i)" == failedRun
            return run(id: "demo-run-\(i)", state: failed ? "failed" : "succeeded", created: created, started: started,
                       terminated: started.addingTimeInterval(failed ? 31 : Double(240 + i * 37 % 90)),
                       exitCode: failed ? 1 : 0,
                       error: failed ? "pg_dump: error: connection to server failed: timeout expired" : "")
        }
    }

    /// A run read from JSON like Scaleway's, so it has its fields.
    static func run(id: String, state: String, created: Date, started: Date?, terminated: Date? = nil,
                    exitCode: Int? = nil, error: String = "") -> JobRun {
        let format = ISO8601DateFormatter()
        func date(_ name: String, _ value: Date?) -> String { value.map { #""\#(name)": "\#(format.string(from: $0))", "# } ?? "" }
        let duration = started.flatMap { start in terminated.map { "\"run_duration\": \"\(Int($0.timeIntervalSince(start)))s\", " } } ?? ""
        let json = """
            {"id": "\(id)", "state": "\(state)", \(date("created_at", created))\(date("started_at", started))\(date("terminated_at", terminated))\(duration)
             \(exitCode.map { "\"exit_code\": \($0), " } ?? "")\(error.isEmpty ? "" : "\"error_message\": \"\(error)\", ")
             "job_definition_id": "\(backupJob)", "cpu_limit": 1000, "memory_limit": 1024, "command": "/usr/local/bin/backup.sh", "attempts": 1,
             "environment_variables": {"PGHOST": "orders-db.internal", "PGDATABASE": "orders", "BACKUP_BUCKET": "backups"}}
            """
        return JobRun(try! JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8)))!
    }

    private static let runLogLines = [
        "INFO starting pg_dump of orders",
        "INFO dumped 1.2 GB in 212 s",
        "INFO uploading to s3://backups/orders/",
        "INFO backup complete",
    ]

    private static let failedRunLogLines = [
        "INFO starting pg_dump of orders",
        "ERROR pg_dump: error: connection to server failed: timeout expired",
        "ERROR backup failed, exit code 1",
    ]

    /// What the demo's other resources log, by product.
    private static let resourceLogLines: [String: [String]] = [
        "Managed Database": [
            "LOG:  connection authorized: user=shop database=orders SSL enabled",
            "LOG:  duration: 1532.118 ms  statement: SELECT * FROM orders WHERE status = 'open'",
            "LOG:  checkpoint complete: wrote 412 buffers (2.5%)",
            "ERROR:  duplicate key value violates unique constraint \"orders_pkey\"",
            "LOG:  automatic vacuum of table \"orders.public.cart_items\": index scans: 1",
            "WARNING:  there is no transaction in progress",
        ],
        "Redis": [
            "* Background saving started by pid 412",
            "* DB saved on disk",
            "# WARNING Memory overcommit must be enabled",
            "* Background saving terminated with success",
        ],
        "Load Balancer": [
            "info: backend server web-2 (10.12.0.7:8080) is up again",
            "warning: backend server web-2 (10.12.0.7:8080) is down: layer 4 timeout",
            "info: frontend https: certificate for shop.example.com expires in 21 days",
            "info: backend server web-1 (10.12.0.6:8080) passed its health check",
        ],
        "Secret": [
            "info: version 3 accessed by application checkout-api",
            "info: version 3 accessed by application checkout-api",
            "warning: access denied to version 1 (disabled) for application legacy-cron",
        ],
    ]

    /// Serverless apps and the resources whose product logs do; the demo
    /// instances do not, so their logs screen shows how to set that up.
    static func logs(for resourceID: String, end: Date) -> [LogLine] {
        if resourceID.hasPrefix("demo-run-") {
            // A run's few lines, oldest first, the last one as it ends.
            let lines = resourceID == failedRun ? failedRunLogLines : runLogLines
            return lines.reversed().enumerated().map { LogLine(time: end.addingTimeInterval(-60 - 20 * Double($0)), line: $1) }
        }
        let lines: [String]
        if apps.contains(where: { $0.id == resourceID }) {
            lines = logLines
        } else if let resource = resources.first(where: { $0.id == resourceID && $0.hasLogs }),
                  let logged = resourceLogLines[resource.type] {
            lines = logged
        } else {
            return []
        }
        return (0..<40).map { LogLine(time: end.addingTimeInterval(-47 * Double($0)), line: lines[$0 % lines.count]) }
    }
}
