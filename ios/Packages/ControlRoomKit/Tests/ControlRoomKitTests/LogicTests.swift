import XCTest
@testable import ControlRoomKit

final class LogicTests: XCTestCase {
    func server(_ id: String, _ name: String, _ state: ServerState, tags: [String] = []) -> Server {
        Server(id: id, name: name, state: state, commercialType: "DEV1-S", zone: .frPar1, project: "p", tags: tags)
    }

    func testZonesKnowTheirRegion() {
        XCTAssertEqual(Zone.frPar2.region, .frPar)
        XCTAssertEqual(Zone.itMil1.region, .itMil)
        XCTAssertEqual(Set(Zone.allCases.map(\.region)), Set(Region.allCases))
    }

    func testAServerTwoKeysSeeIsListedOnceWithBothKeys() {
        let shared = server("1", "web", .running)
        let merged = mergeByID([(keyID: "a", items: [shared]), (keyID: "b", items: [shared, server("2", "db", .running)])])
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged.first { $0.id == "1" }?.keyIDs, ["a", "b"])
    }

    func testRunningServersComeFirstThenByName() {
        let sorted = sortServers(mergeByID([(keyID: "a", items: [
            server("1", "b", .stopped), server("2", "z", .running), server("3", "a", .running),
        ])]))
        XCTAssertEqual(sorted.map(\.item.name), ["a", "z", "b"])
    }

    func testFilters() {
        let list = mergeByID([(keyID: "a", items: [
            server("1", "web-prod", .running, tags: ["prod"]), server("2", "staging", .stopped, tags: ["dev"]),
        ])])
        XCTAssertEqual(filterServers(list, query: "", state: .running).map(\.id), ["1"])
        XCTAssertEqual(filterServers(list, query: "", state: .stopped).map(\.id), ["2"])
        XCTAssertEqual(filterServers(list, query: "WEB", state: .all).map(\.id), ["1"])
        XCTAssertEqual(filterServers(list, query: "dev", state: .all).map(\.id), ["2"])
    }

    func testEachOrganizationIsCountedOnce() {
        let keys = [APIKey(id: "a", label: "a", secretKey: "s", organizationID: "o1"),
                    APIKey(id: "b", label: "b", secretKey: "s", organizationID: "o1"),
                    APIKey(id: "c", label: "c", secretKey: "s", organizationID: "o2")]
        XCTAssertEqual(uniqueOrganizations(keys).map(\.id), ["a", "c"])
    }

    func testCostsSumLargestFirstAndSubtractDiscounts() {
        let costs = MonthlyCosts(items: [
            Consumption(amount: 1, category: "Storage", product: "x", project: "p"),
            Consumption(amount: 5, category: "Compute", product: "y", project: "p"),
            Consumption(amount: 2, category: "Storage", product: "z", project: "q"),
        ], discount: 1.5, currency: "EUR")
        let byCategory = sum(costs.items, by: \.category)
        XCTAssertEqual(byCategory.map(\.name), ["Compute", "Storage"])
        XCTAssertEqual(byCategory.map(\.amount), [5, 3])
        XCTAssertEqual(total(costs), 6.5)
    }

    func testPeriodsAreThisMonthAndTheMonthsBefore() {
        let date = ISO8601DateFormatter().date(from: "2026-02-15T12:00:00Z")!
        XCTAssertEqual(recentPeriods(now: date, count: 3), ["2026-02", "2026-01", "2025-12"])
        XCTAssertEqual(formatPeriod("2026-11"), "November 2026")
    }

    func testKeyValidation() {
        let uuid = "1a2b3c4d-1a2b-1a2b-1a2b-1a2b3c4d5e6f"
        XCTAssertNil(validateKey(label: "Work", secretKey: uuid, organizationID: uuid))
        XCTAssertNotNil(validateKey(label: "", secretKey: uuid, organizationID: uuid))
        XCTAssertNotNil(validateKey(label: "Work", secretKey: "SCW123", organizationID: uuid))
    }

    func testReviewIsAskedAtAFewMilestonesOnly() {
        XCTAssertEqual([1, 2, 3, 4, 20, 21, 60].map { shouldAskForReview(successfulActions: $0) },
                       [false, false, true, false, true, false, true])
    }

    func testSetupCommands() {
        // One scope type per rule: project-level sets in rule 0, billing in rule 1.
        for (index, set) in Commands.projectPermissionSets.enumerated() {
            XCTAssertTrue(Commands.keySetup.contains("rules.0.permission-set-names.\(index)=\(set)"))
        }
        XCTAssertTrue(Commands.keySetup.contains("rules.1.permission-set-names.0=BillingReadOnly"))
        XCTAssertTrue(Commands.keySetup.contains("rules.0.organization-id=$ORG"))
        XCTAssertTrue(Commands.keySetup.contains("rules.1.organization-id=$ORG"))
        // The policy command continues over its lines, and the key is only
        // created when the policy was.
        let policy = Commands.keySetup.components(separatedBy: "\n").filter { $0.contains("rules.") || $0.contains("policy create") }
        XCTAssertTrue(policy.dropLast().allSatisfy { $0.hasSuffix("\\") })
        XCTAssertTrue(policy.last!.hasSuffix("&&"))
        XCTAssertTrue(Commands.cockpitSources(for: Server(id: "i", name: "web", state: .running, commercialType: "DEV1-S",
                                                          zone: .frPar1, project: "p")).contains("rules.0.project-ids.0=p"))
        let s = Server(id: "11111111-2222", name: "web", state: .running, commercialType: "DEV1-S", zone: .nlAms2, project: "p")
        XCTAssertTrue(Commands.cockpitSources(for: s).contains("type=logs project-id=p region=nl-ams"))
        XCTAssertTrue(Commands.cockpitSources(for: s).contains("type=metrics project-id=p region=nl-ams"))
        XCTAssertTrue(Commands.alloyConfig(for: s).contains(#"resource_id   = "11111111-2222""#))
        XCTAssertTrue(Commands.alloyConfig(for: s).contains(#""${LOGS_URL}/loki/api/v1/push""#))
        XCTAssertTrue(Commands.alloyConfig(for: s).contains(#""${METRICS_URL}/api/v1/push""#))
        // Both writers carry the label the app queries by.
        XCTAssertEqual(Commands.alloyConfig(for: s).components(separatedBy: "resource_id   = ").count, 3)
        // Grafana's package leaves Alloy disabled: without this it is gone after a reboot.
        XCTAssertTrue(Commands.alloyConfig(for: s).contains("sudo systemctl enable alloy"))
        XCTAssertTrue(Commands.alloyConfig(for: s).contains("sudo chmod 640 /etc/alloy/config.alloy"))
    }

    func testNextRun() {
        let after = parseScalewayDate("2026-12-01T12:00:00Z")!  // a Tuesday
        // 03:00 in Paris is 02:00 UTC in winter.
        XCTAssertEqual(nextRun(cron: "0 3 * * *", timeZone: "Europe/Paris", after: after), parseScalewayDate("2026-12-02T02:00:00Z"))
        XCTAssertEqual(nextRun(cron: "*/15 * * * *", timeZone: "UTC", after: after), parseScalewayDate("2026-12-01T12:15:00Z"))
        XCTAssertEqual(nextRun(cron: "30 9 * * 1-5", timeZone: "UTC", after: parseScalewayDate("2026-12-04T10:00:00Z")!),
                       parseScalewayDate("2026-12-07T09:30:00Z"))  // Friday after 09:30 → Monday
        XCTAssertEqual(nextRun(cron: "0 0 1 1 *", timeZone: "UTC", after: after), parseScalewayDate("2027-01-01T00:00:00Z"))
        XCTAssertEqual(nextRun(cron: "0 8 * * 0", timeZone: "UTC", after: after), parseScalewayDate("2026-12-06T08:00:00Z"))
        XCTAssertEqual(nextRun(cron: "0 8 * * 7", timeZone: "UTC", after: after), parseScalewayDate("2026-12-06T08:00:00Z"))
        XCTAssertNil(nextRun(cron: "61 * * * *", timeZone: "UTC", after: after))
        XCTAssertNil(nextRun(cron: "@daily", timeZone: "UTC", after: after))
        XCTAssertNil(nextRun(cron: "0 0 31 2 *", timeZone: "UTC", after: after))
    }

    func testRunSummaryAndAuditActions() {
        let start = Date(timeIntervalSince1970: 0)
        let runs = [JobRun(id: "1", state: "running", started: start),
                    JobRun(id: "2", state: "succeeded", started: start, terminated: start.addingTimeInterval(240)),
                    JobRun(id: "3", state: "failed", started: start, terminated: start.addingTimeInterval(30)),
                    JobRun(id: "4", state: "succeeded", started: start, terminated: start.addingTimeInterval(300))]
        XCTAssertEqual(runSummary(runs), "2 of 3 succeeded · typically 5 min")
        XCTAssertNil(runSummary([JobRun(id: "1", state: "queued")]))
        XCTAssertEqual(auditAction("UpdateContainer"), "Update container")
        XCTAssertEqual(auditAction("ServerAction", body: ["action": .string("reboot")]), "Server action: reboot")
    }

    func testPeriods() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var period = Period(minutes: 60, now: now)
        XCTAssertEqual(period.window(now: now).from, now.addingTimeInterval(-3600))
        XCTAssertFalse(period.spansDays)
        // Custom dates start as the period they replace.
        period.select(Period.custom, now: now)
        XCTAssertTrue(period.isCustom)
        XCTAssertEqual(period.window(now: now.addingTimeInterval(500)).to, now)
        period.select(10080, now: now)
        XCTAssertTrue(period.spansDays)
        let run = Period(from: now, to: now.addingTimeInterval(90))
        XCTAssertEqual(run.window().to, now.addingTimeInterval(90))
    }

    func testScreenshotRoutes() {
        XCTAssertEqual(screenshotDestination("/activity?kind=instance&id=demo-1").path, [.instance("demo-1"), .activity(.instance, "demo-1")])
        XCTAssertEqual(screenshotDestination("/logs?kind=jobRun&id=demo-j1/demo-run-3").path,
                       [.serverless("demo-j1"), .jobRun(job: "demo-j1", run: "demo-run-3"), .logs(.jobRun, "demo-j1/demo-run-3")])
        XCTAssertEqual(screenshotDestination("/jobrun?job=demo-j1&id=demo-run-0").path,
                       [.serverless("demo-j1"), .jobRun(job: "demo-j1", run: "demo-run-0")])
        XCTAssertEqual(screenshotDestination("/").tab, .instances)
        XCTAssertEqual(screenshotDestination("/costs").tab, .costs)
        XCTAssertEqual(screenshotDestination("/instance/demo-1").path, [.instance("demo-1")])
        let logs = screenshotDestination("/logs?kind=serverless&id=demo-c1")
        XCTAssertEqual(logs.tab, .serverless)
        XCTAssertEqual(logs.path, [.serverless("demo-c1"), .logs(.serverless, "demo-c1")])
        let metric = screenshotDestination("/metric?kind=serverless&id=demo-c1&name=cpu_usage_ratio")
        XCTAssertEqual(metric.path, [.serverless("demo-c1"), .metrics(.serverless, "demo-c1"),
                                     .metric(.serverless, "demo-c1", name: "cpu_usage_ratio")])
        XCTAssertEqual(screenshotDestination("/metrics?kind=instance&id=demo-3").path,
                       [.instance("demo-3"), .metrics(.instance, "demo-3")])
    }

    func testMetricQueriesRateCountersAndAverageTheRest() {
        XCTAssertEqual(metricQuery("http_requests_total", selector: #"{resource_id="r"}"#),
                       #"sum by (resource_instance) (rate(http_requests_total{resource_id="r"}[5m]))"#)
        XCTAssertEqual(metricQuery("memory_usage_bytes", selector: #"{resource_id="r"}"#),
                       #"avg by (resource_instance) (memory_usage_bytes{resource_id="r"})"#)
        // Scaleway's instance count ends in _total but is no counter.
        XCTAssertFalse(isCounter("serverless_container_instances_total"))
        // Scaled to zero there are no samples: count those as 0.
        XCTAssertEqual(metricQuery("serverless_container_instances_total", selector: #"{resource_id="r"}"#),
                       #"sum(serverless_container_instances_total{resource_id="r"}) or vector(0)"#)
        XCTAssertEqual(formatMetric(2, name: "serverless_container_instances_total"), "2")
        XCTAssertTrue(isCounter("serverless_container_receive_bytes_total"))
        XCTAssertEqual(metricStep(seconds: 900), 15)
        XCTAssertEqual(metricStep(seconds: 86400), 864)
        // Over 30 days the points are hours apart: the rate covers each gap.
        XCTAssertEqual(metricQuery("http_requests_total", selector: #"{resource_id="r"}"#, step: metricStep(seconds: 2_592_000)),
                       #"sum by (resource_instance) (rate(http_requests_total{resource_id="r"}[25920s]))"#)
    }

    func testServerlessKindsHaveTabLabels() {
        XCTAssertEqual(ServerlessApp.Kind.allCases.map(\.plural), ["Containers", "Functions", "Jobs"])
    }

    func testMetricTitlesAndInstanceLabels() {
        XCTAssertEqual(metricTitle("serverless_container_cpu_usage_ratio"), "CPU usage")
        XCTAssertEqual(metricTitle("serverless_container_receive_bytes_total"), "Receive bytes")
        XCTAssertEqual(metricTitle("serverless_container_instances_total"), "Instances")
        // Job runs: Scaleway's recording rules.
        XCTAssertEqual(metricTitle("serverless_job_run:memory_usage_bytes"), "Memory usage")
        XCTAssertEqual(metricTitle("serverless_job_run:cpu_usage_seconds_total:rate30s"), "CPU usage seconds")
        XCTAssertEqual(formatMetric(0.25, name: "serverless_job_run:cpu_usage_seconds_total:rate30s"), "0.250/s")
        XCTAssertFalse(isCounter("serverless_job_run:cpu_usage_seconds_total:rate30s"))
        XCTAssertFalse(isChartable("serverless_job_run:state_failed"))
        XCTAssertTrue(isChartable("serverless_job_run:memory_usage_bytes"))
        XCTAssertEqual(metricTitle("node_load1"), "Node load1")
        XCTAssertEqual(metricTitle("serverless_container_memory_usage_bytes"), "Memory usage")
        XCTAssertEqual(metricTitle("http_requests_total"), "HTTP requests")
        XCTAssertFalse(isChartable("serverless_container_info"))
        XCTAssertFalse(isChartable("serverless_container_status"))
        XCTAssertTrue(isChartable("serverless_container_memory_usage_bytes"))
        XCTAssertEqual(instanceLabel("fqprdcb358d0e-app-00020-deployment-fbc974dc5-8q8c6"), "8q8c6")
    }

    func testMetricValuesUseTheUnitTheirNameSuggests() {
        XCTAssertEqual(formatMetric(183_400_000, name: "memory_usage_bytes"), "183.4 MB")
        XCTAssertEqual(formatMetric(512, name: "network_receive_bytes_total"), "512 B/s")
        XCTAssertEqual(formatMetric(0.354, name: "cpu_usage_ratio"), "35.4%")
        XCTAssertEqual(formatMetric(8.15, name: "serverless_container_cpu_usage_ratio"), "8.2%")
        XCTAssertEqual(formatMetric(42.25, name: "http_requests_total"), "42.2/s")
        XCTAssertEqual(formatMetric(2, name: "instances"), "2.0")
        XCTAssertEqual(formatMetric(0, name: "http_requests_total"), "0/s")
    }
}

final class DemoTests: XCTestCase {
    func testDurations() {
        XCTAssertEqual(formatDuration(45), "45 s")
        XCTAssertEqual(formatDuration(252), "4 min 12 s")
        XCTAssertEqual(formatDuration(240), "4 min")
        XCTAssertEqual(formatDuration(3900), "1 h 5 min")
    }

    func testTheDemoJobRunsAndCanBeStartedAndStopped() async throws {
        await DemoState.shared.reset()
        let demo = DemoClient(latency: .zero, settle: .milliseconds(50))
        var runs = try await demo.jobRuns(region: .frPar, jobID: "demo-j1")
        XCTAssertEqual(runs.count, 10)
        XCTAssertEqual(runs.filter { $0.state == "failed" }.map(\.id), ["demo-run-3"])
        let failed = runs.first { $0.id == "demo-run-3" }!
        let window = failed.logWindow()
        let logs = try await demo.logs(target: CockpitTarget(projectID: "tooling", region: .frPar, resourceID: failed.id),
                                       from: window.from, to: window.to, levels: [])
        XCTAssertTrue(logs.lines.contains { $0.level == .error })
        XCTAssertEqual(failed.environment.map(\.name), ["BACKUP_BUCKET", "PGDATABASE", "PGHOST"])
        XCTAssertEqual(failed.attempts, 1)
        XCTAssertEqual(failed.command, "/usr/local/bin/backup.sh")
        let runTarget = CockpitTarget(projectID: "tooling", region: .frPar, resourceID: failed.id)
        let names = try await demo.metricNames(target: runTarget, from: window.from, to: window.to)
        XCTAssertFalse(names.names.filter(isChartable).isEmpty)
        let memory = try await demo.metric(names.names[1], target: runTarget, from: window.from, to: window.to)
        XCTAssertEqual(memory.count, 1)
        XCTAssertGreaterThan(memory[0].points.count, 3)
        let otherJob = try await demo.jobRuns(region: .frPar, jobID: "demo-f1")
        XCTAssertTrue(otherJob.isEmpty)

        try await demo.startJob(region: .frPar, jobID: "demo-j1")
        runs = try await demo.jobRuns(region: .frPar, jobID: "demo-j1")
        XCTAssertEqual(runs.count, 11)
        XCTAssertEqual(runs[0].state, "running")
        try await Task.sleep(for: .milliseconds(300))
        let settled = try await demo.jobRun(region: .frPar, id: runs[0].id)
        XCTAssertEqual(settled.state, "succeeded")

        try await demo.startJob(region: .frPar, jobID: "demo-j1")
        let running = try await demo.jobRuns(region: .frPar, jobID: "demo-j1")[0]
        try await demo.stopJobRun(region: .frPar, id: running.id)
        let stopped = try await demo.jobRun(region: .frPar, id: running.id)
        XCTAssertEqual(stopped.state, "interrupted")
        XCTAssertNotNil(stopped.terminated)
        await DemoState.shared.reset()
    }

    func testStoppingADemoServerSettlesOnStopped() async throws {
        await DemoState.shared.reset()
        let demo = DemoClient(latency: .zero, settle: .milliseconds(50))
        try await demo.act(zone: .frPar1, serverID: "demo-1", action: .poweroff)
        var state = try await demo.listServers(zone: .frPar1).first { $0.id == "demo-1" }?.state
        XCTAssertEqual(state, .stopping)
        try await Task.sleep(for: .milliseconds(300))
        state = try await demo.listServers(zone: .frPar1).first { $0.id == "demo-1" }?.state
        XCTAssertEqual(state, .stopped)
        await DemoState.shared.reset()
    }

    func testServerlessAppsHaveMetricsAndInstancesDoNot() async throws {
        let demo = DemoClient(latency: .zero)
        let hourAgo = Date().addingTimeInterval(-3600)
        let app = try await demo.metricNames(target: CockpitTarget(projectID: "webshop", region: .frPar, resourceID: "demo-c1"), from: hourAgo, to: Date())
        let instance = try await demo.metricNames(target: CockpitTarget(projectID: "webshop", region: .frPar, resourceID: "demo-3"), from: hourAgo, to: Date())
        XCTAssertFalse(app.names.isEmpty)
        XCTAssertTrue(instance.names.isEmpty)
        let points = try await demo.metric("cpu_usage_ratio", target: CockpitTarget(projectID: "webshop", region: .frPar, resourceID: "demo-c1"), from: hourAgo, to: Date())
        XCTAssertGreaterThan(points.first?.points.count ?? 0, 50)
    }

    func testServerlessAppsHaveLogsAndInstancesDoNot() async throws {
        let demo = DemoClient(latency: .zero)
        let hourAgo = Date().addingTimeInterval(-3600)
        let app = try await demo.logs(target: CockpitTarget(projectID: "webshop", region: .frPar, resourceID: "demo-c1"),
                                      from: hourAgo, to: Date(), levels: [])
        let instance = try await demo.logs(target: CockpitTarget(projectID: "webshop", region: .frPar, resourceID: "demo-3"),
                                           from: hourAgo, to: Date(), levels: [])
        XCTAssertFalse(app.lines.isEmpty)
        XCTAssertTrue(instance.lines.isEmpty)
        XCTAssertEqual(Set(app.lines.map(\.level)), [.error, .warning, .info, .debug])
        // A window that ended before the demo's lines has none of them.
        let earlier = try await demo.logs(target: CockpitTarget(projectID: "webshop", region: .frPar, resourceID: "demo-c1"),
                                          from: hourAgo.addingTimeInterval(-3600), to: hourAgo, levels: [])
        XCTAssertEqual(earlier.lines.count, 40)
        XCTAssertTrue(earlier.lines.allSatisfy { $0.time <= hourAgo })
    }

    func testTheDemoHasActivityBackupsAndUnusedResources() async throws {
        let demo = DemoClient(latency: .zero)
        let activity = try await demo.events(region: .frPar, resourceID: "demo-1")
        XCTAssertEqual(activity.first?.action, "Server action: poweron")
        let backups = try await demo.databaseBackups(region: .frPar, instanceID: "demo-r1")
        XCTAssertEqual(backups.count, 7)
        let none = try await demo.databaseBackups(region: .frPar, instanceID: "demo-r3")
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(Demo.resources.filter { !$0.unused.isEmpty }.map(\.id), ["demo-r10", "demo-r11", "demo-r12"])
        XCTAssertNotNil(nextRun(cron: Demo.apps.last!.cron, timeZone: Demo.apps.last!.timeZone, after: Date()))
        XCTAssertTrue(Demo.apps.allSatisfy { $0.details.contains(where: \.key) })
    }

    func testDemoInstancesAndAppsHaveAllTheirFields() {
        XCTAssertTrue(Demo.servers.allSatisfy { $0.details.contains { $0.label == "Image name" } })
        XCTAssertTrue(Demo.apps.allSatisfy { !$0.details.isEmpty })
    }

    func testLogLevel() {
        XCTAssertEqual(logLevel(of: "ERROR POST /api 500"), .error)
        XCTAssertEqual(logLevel(of: "2026-11-29 [warn] disk almost full"), .warning)
        XCTAssertEqual(logLevel(of: #"{"severity":"DEBUG","message":"no error here"}"#), .debug)
        XCTAssertEqual(logLevel(of: "level=info msg=\"retrying after error\""), .info)
        XCTAssertEqual(logLevel(of: "INFO request failed with a fatal error"), .info)
        XCTAssertEqual(logLevel(of: "panic: runtime error"), .error)
        XCTAssertEqual(logLevel(of: "error_count=0 GET /healthz"), .other)
        XCTAssertEqual(logLevel(of: "GET /healthz 200"), .other)
        XCTAssertEqual(logLevel(of: "GET /healthz 200", labels: ["level": "WARNING"]), .warning)
        XCTAssertEqual(logLevel(of: "error", labels: ["detected_level": "unknown"]), .error)
    }

    func testLogQuery() {
        let selector = #"{resource_id="r"}"#
        XCTAssertEqual(logQuery(selector: selector, levels: []), selector)
        XCTAssertEqual(logQuery(selector: selector, levels: [.error, .other]), selector)
        XCTAssertEqual(logQuery(selector: selector, levels: [.debug, .warning]),
                       #"{resource_id="r"} |~ `(?i)\b(warning|warn|debug|trace)\b`"#)
    }

    func testDemoInvoicesComeWithAReadablePDF() async throws {
        let demo = DemoClient(latency: .zero)
        let invoices = try await demo.invoices()
        XCTAssertEqual(invoices.count, 3)
        XCTAssertTrue(invoices.allSatisfy { $0.total > 0 })
        let file = try await demo.invoicePDF(id: invoices[0].id)
        let text = String(decoding: file.data, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("%PDF-1.4"))
        // The cross-reference table points where it says.
        let xref = text.components(separatedBy: "startxref\n")[1].split(separator: "\n")[0]
        XCTAssertEqual(String(decoding: file.data[Int(xref)!..<Int(xref)! + 4], as: UTF8.self), "xref")
    }

    func testAQuietInstanceIsExplainedByItsState() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var s = Server(id: "1", name: "web", state: .stopped, commercialType: "DEV1-S", zone: .frPar1, project: "p")
        XCTAssertEqual(instanceQuiet(s, now: now), .stopped)
        s.state = .stopping
        XCTAssertEqual(instanceQuiet(s, now: now), .stopped)
        s.state = .starting
        XCTAssertEqual(instanceQuiet(s, now: now), .starting)
        s.state = .running
        XCTAssertEqual(instanceQuiet(s, now: now), .running)
        s.created = now.addingTimeInterval(-600)
        XCTAssertEqual(instanceQuiet(s, now: now), .new)
        s.created = now.addingTimeInterval(-7200)
        XCTAssertEqual(instanceQuiet(s, now: now), .running)
    }

    func testScalewayDatesParseWithTheirFraction() {
        XCTAssertEqual(parseScalewayDate("1970-01-01T00:01:40.123456+00:00"), Date(timeIntervalSince1970: 100))
        XCTAssertEqual(parseScalewayDate("1970-01-01T00:01:40Z"), Date(timeIntervalSince1970: 100))
        XCTAssertNil(parseScalewayDate("yesterday"))
    }
}
