package com.pvd.scwcontrolroom.kit

import java.time.Instant
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LogicTest {
    private fun server(id: String, name: String, state: ServerState, tags: List<String> = emptyList()) =
        Server(id, name, state, "DEV1-S", Zone.FR_PAR_1, "p", tags)

    @Test fun zonesKnowTheirRegion() {
        assertEquals(Region.FR_PAR, Zone.FR_PAR_2.region)
        assertEquals(Region.IT_MIL, Zone.IT_MIL_1.region)
        assertEquals(Region.entries.toSet(), Zone.entries.map { it.region }.toSet())
    }

    @Test fun aServerTwoKeysSeeIsListedOnceWithBothKeys() {
        val shared = server("1", "web", ServerState.RUNNING)
        val merged = mergeByID(listOf("a" to listOf(shared), "b" to listOf(shared, server("2", "db", ServerState.RUNNING))))
        assertEquals(2, merged.size)
        assertEquals(listOf("a", "b"), merged.first { it.id == "1" }.keyIDs)
    }

    @Test fun runningServersComeFirstThenByName() {
        val sorted = sortServers(mergeByID(listOf("a" to listOf(
            server("1", "b", ServerState.STOPPED), server("2", "z", ServerState.RUNNING), server("3", "a", ServerState.RUNNING),
        ))))
        assertEquals(listOf("a", "z", "b"), sorted.map { it.item.name })
    }

    @Test fun namesSortAsPeopleExpect() {
        assertEquals(listOf("web-2", "Web-9", "web-10"), listOf("web-10", "web-2", "Web-9").sortedWith(naturalOrder))
    }

    @Test fun filters() {
        val list = mergeByID(listOf("a" to listOf(
            server("1", "web-prod", ServerState.RUNNING, listOf("prod")), server("2", "staging", ServerState.STOPPED, listOf("dev")),
        )))
        assertEquals(listOf("1"), filterServers(list, "", StateFilter.RUNNING).map { it.id })
        assertEquals(listOf("2"), filterServers(list, "", StateFilter.STOPPED).map { it.id })
        assertEquals(listOf("1"), filterServers(list, "WEB", StateFilter.ALL).map { it.id })
        assertEquals(listOf("2"), filterServers(list, "dev", StateFilter.ALL).map { it.id })
    }

    @Test fun eachOrganizationIsCountedOnce() {
        val keys = listOf(ApiKey("a", "a", "s", "o1"), ApiKey("b", "b", "s", "o1"), ApiKey("c", "c", "s", "o2"))
        assertEquals(listOf("a", "c"), uniqueOrganizations(keys).map { it.id })
    }

    @Test fun costsSumLargestFirstAndSubtractDiscounts() {
        val costs = MonthlyCosts(listOf(
            Consumption(1.0, "Storage", "x", "p"),
            Consumption(5.0, "Compute", "y", "p"),
            Consumption(2.0, "Storage", "z", "q"),
        ), 1.5, "EUR")
        val byCategory = sum(costs.items) { it.category }
        assertEquals(listOf("Compute", "Storage"), byCategory.map { it.first })
        assertEquals(listOf(5.0, 3.0), byCategory.map { it.second })
        assertEquals(6.5, total(costs), 0.0)
    }

    @Test fun periodsAreThisMonthAndTheMonthsBefore() {
        assertEquals(listOf("2026-02", "2026-01", "2025-12"), recentPeriods(Instant.parse("2026-02-15T12:00:00Z"), 3))
        assertEquals("November 2026", formatPeriod("2026-11"))
    }

    @Test fun moneyIsInEurosWithMoreDigitsForSmallAmounts() {
        assertEquals("€1,234.50", formatMoney(1234.5))
        assertEquals("€0.0219", formatMoney(0.0219))
        assertEquals("€0.00", formatMoney(0.0))
    }

    @Test fun keyValidation() {
        val uuid = "1a2b3c4d-1a2b-1a2b-1a2b-1a2b3c4d5e6f"
        assertNull(validateKey("Work", uuid, uuid))
        assertNotNull(validateKey("", uuid, uuid))
        assertNotNull(validateKey("Work", "SCW123", uuid))
    }

    @Test fun reviewIsAskedAtAFewMilestonesOnly() {
        assertEquals(listOf(false, false, true, false, true, false, true),
                     listOf(1, 2, 3, 4, 20, 21, 60).map { shouldAskForReview(it) })
    }

    @Test fun setupCommands() {
        // One scope type per rule: project-level sets in rule 0, billing in rule 1.
        Commands.projectPermissionSets.forEachIndexed { index, set ->
            assertTrue(Commands.keySetup.contains("rules.0.permission-set-names.$index=$set"))
        }
        assertTrue(Commands.keySetup.contains("rules.1.permission-set-names.0=BillingReadOnly"))
        assertTrue(Commands.keySetup.contains("rules.0.organization-id=\$ORG"))
        assertTrue(Commands.keySetup.contains("rules.1.organization-id=\$ORG"))
        // The policy command continues over its lines, and the key is only
        // created when the policy was.
        val policy = Commands.keySetup.lines().filter { it.contains("rules.") || it.contains("policy create") }
        assertTrue(policy.dropLast(1).all { it.endsWith("\\") })
        assertTrue(policy.last().endsWith("&&"))
        assertTrue(Commands.cockpitSources(server("i", "web", ServerState.RUNNING)).contains("rules.0.project-ids.0=p"))
        val s = Server("11111111-2222", "web", ServerState.RUNNING, "DEV1-S", Zone.NL_AMS_2, "p")
        assertTrue(Commands.cockpitSources(s).contains("type=logs project-id=p region=nl-ams"))
        assertTrue(Commands.cockpitSources(s).contains("type=metrics project-id=p region=nl-ams"))
        val config = Commands.alloyConfig(s)
        assertTrue(config.contains("""resource_id   = "11111111-2222""""))
        assertTrue(config.contains("\"\${LOGS_URL}/loki/api/v1/push\""))
        assertTrue(config.contains("\"\${METRICS_URL}/api/v1/push\""))
        // Both writers carry the label the app queries by.
        assertEquals(3, config.split("resource_id   = ").size)
        // Grafana's package leaves Alloy disabled: without this it is gone after a reboot.
        assertTrue(config.contains("sudo systemctl enable alloy"))
        assertTrue(config.contains("sudo chmod 640 /etc/alloy/config.alloy"))
        // Same commands as the iPhone app shows, but for the IAM application's description.
        assertTrue(Commands.keySetup.lines()[2].startsWith("scw iam policy create name=controlroom application-id=\$APP \\"))
        assertTrue(config.lines().contains("  external_labels = {"))
    }

    @Test fun nextRun() {
        val after = parseScalewayDate("2026-12-01T12:00:00Z")!! // a Tuesday
        // 03:00 in Paris is 02:00 UTC in winter.
        assertEquals(parseScalewayDate("2026-12-02T02:00:00Z"), nextRun("0 3 * * *", "Europe/Paris", after))
        assertEquals(parseScalewayDate("2026-12-01T12:15:00Z"), nextRun("*/15 * * * *", "UTC", after))
        assertEquals(parseScalewayDate("2026-12-07T09:30:00Z"), nextRun("30 9 * * 1-5", "UTC", parseScalewayDate("2026-12-04T10:00:00Z")!!))
        assertEquals(parseScalewayDate("2027-01-01T00:00:00Z"), nextRun("0 0 1 1 *", "UTC", after))
        assertEquals(parseScalewayDate("2026-12-06T08:00:00Z"), nextRun("0 8 * * 0", "UTC", after))
        assertEquals(parseScalewayDate("2026-12-06T08:00:00Z"), nextRun("0 8 * * 7", "UTC", after))
        assertNull(nextRun("61 * * * *", "UTC", after))
        assertNull(nextRun("@daily", "UTC", after))
        assertNull(nextRun("0 0 31 2 *", "UTC", after))
    }

    @Test fun runSummaryAndAuditActions() {
        val start = Instant.ofEpochSecond(0)
        val runs = listOf(
            JobRun("1", "running", started = start),
            JobRun("2", "succeeded", started = start, terminated = start.plusSeconds(240)),
            JobRun("3", "failed", started = start, terminated = start.plusSeconds(30)),
            JobRun("4", "succeeded", started = start, terminated = start.plusSeconds(300)),
        )
        assertEquals("2 of 3 succeeded · typically 5 min", runSummary(runs))
        assertNull(runSummary(listOf(JobRun("1", "queued"))))
        assertEquals("Update container", auditAction("UpdateContainer"))
        assertEquals("Server action: reboot", auditAction("ServerAction", "reboot"))
    }

    @Test fun periods() {
        val now = Instant.ofEpochSecond(1_000_000)
        var period = Period(60, now)
        assertEquals(now.minusSeconds(3600), period.window(now).first)
        assertFalse(period.spansDays)
        // Custom dates start as the period they replace.
        period = period.select(Period.CUSTOM, now)
        assertTrue(period.isCustom)
        assertEquals(now, period.window(now.plusSeconds(500)).second)
        period = period.select(10080, now)
        assertTrue(period.spansDays)
        assertEquals(now.plusSeconds(90), Period(now, now.plusSeconds(90)).window().second)
    }

    @Test fun screenshotRoutes() {
        assertEquals(listOf(Destination.Instance("demo-1"), Destination.Activity(LogKind.INSTANCE, "demo-1")),
                     screenshotDestination("/activity?kind=instance&id=demo-1").second)
        assertEquals(listOf(Destination.Serverless("demo-j1"), Destination.JobRun("demo-j1", "demo-run-3"),
                            Destination.Logs(LogKind.JOB_RUN, "demo-j1/demo-run-3")),
                     screenshotDestination("/logs?kind=jobRun&id=demo-j1/demo-run-3").second)
        assertEquals(listOf(Destination.Serverless("demo-j1"), Destination.JobRun("demo-j1", "demo-run-0")),
                     screenshotDestination("/jobrun?job=demo-j1&id=demo-run-0").second)
        assertEquals(AppTab.INSTANCES, screenshotDestination("/").first)
        assertEquals(AppTab.COSTS, screenshotDestination("/costs").first)
        assertEquals(listOf(Destination.Instance("demo-1")), screenshotDestination("/instance/demo-1").second)
        val logs = screenshotDestination("/logs?kind=serverless&id=demo-c1")
        assertEquals(AppTab.SERVERLESS, logs.first)
        assertEquals(listOf(Destination.Serverless("demo-c1"), Destination.Logs(LogKind.SERVERLESS, "demo-c1")), logs.second)
        val metric = screenshotDestination("/metric?kind=serverless&id=demo-c1&name=cpu_usage_ratio")
        assertEquals(listOf(Destination.Serverless("demo-c1"), Destination.Metrics(LogKind.SERVERLESS, "demo-c1"),
                            Destination.Metric(LogKind.SERVERLESS, "demo-c1", "cpu_usage_ratio")), metric.second)
        assertEquals(listOf(Destination.Instance("demo-3"), Destination.Metrics(LogKind.INSTANCE, "demo-3")),
                     screenshotDestination("/metrics?kind=instance&id=demo-3").second)
    }

    @Test fun metricQueriesRateCountersAndAverageTheRest() {
        val selector = """{resource_id="r"}"""
        assertEquals("""sum by (resource_instance) (rate(http_requests_total{resource_id="r"}[5m]))""",
                     metricQuery("http_requests_total", selector))
        assertEquals("""avg by (resource_instance) (memory_usage_bytes{resource_id="r"})""", metricQuery("memory_usage_bytes", selector))
        // Scaleway's instance count ends in _total but is no counter.
        assertFalse(isCounter("serverless_container_instances_total"))
        // Scaled to zero there are no samples: count those as 0.
        assertEquals("""sum(serverless_container_instances_total{resource_id="r"}) or vector(0)""",
                     metricQuery("serverless_container_instances_total", selector))
        assertEquals("2", formatMetric(2.0, "serverless_container_instances_total"))
        assertTrue(isCounter("serverless_container_receive_bytes_total"))
        assertEquals(15L, metricStep(900))
        assertEquals(864L, metricStep(86400))
        // Over 30 days the points are hours apart: the rate covers each gap.
        assertEquals("""sum by (resource_instance) (rate(http_requests_total{resource_id="r"}[25920s]))""",
                     metricQuery("http_requests_total", selector, metricStep(2_592_000).toInt()))
    }

    @Test fun serverlessKindsHaveTabLabels() {
        assertEquals(listOf("Containers", "Functions", "Jobs"), ServerlessApp.Kind.entries.map { it.plural })
    }

    @Test fun metricTitlesAndInstanceLabels() {
        assertEquals("CPU usage", metricTitle("serverless_container_cpu_usage_ratio"))
        assertEquals("Receive bytes", metricTitle("serverless_container_receive_bytes_total"))
        assertEquals("Instances", metricTitle("serverless_container_instances_total"))
        // Job runs: Scaleway's recording rules.
        assertEquals("Memory usage", metricTitle("serverless_job_run:memory_usage_bytes"))
        assertEquals("CPU usage seconds", metricTitle("serverless_job_run:cpu_usage_seconds_total:rate30s"))
        assertEquals("0.250/s", formatMetric(0.25, "serverless_job_run:cpu_usage_seconds_total:rate30s"))
        assertFalse(isCounter("serverless_job_run:cpu_usage_seconds_total:rate30s"))
        assertFalse(isChartable("serverless_job_run:state_failed"))
        assertTrue(isChartable("serverless_job_run:memory_usage_bytes"))
        assertEquals("Node load1", metricTitle("node_load1"))
        assertEquals("Memory usage", metricTitle("serverless_container_memory_usage_bytes"))
        assertEquals("HTTP requests", metricTitle("http_requests_total"))
        assertFalse(isChartable("serverless_container_info"))
        assertFalse(isChartable("serverless_container_status"))
        assertTrue(isChartable("serverless_container_memory_usage_bytes"))
        assertEquals("8q8c6", instanceLabel("fqprdcb358d0e-app-00020-deployment-fbc974dc5-8q8c6"))
    }

    @Test fun metricValuesUseTheUnitTheirNameSuggests() {
        assertEquals("183.4 MB", formatMetric(183_400_000.0, "memory_usage_bytes"))
        assertEquals("512 B/s", formatMetric(512.0, "network_receive_bytes_total"))
        assertEquals("35.4%", formatMetric(0.354, "cpu_usage_ratio"))
        assertEquals("8.2%", formatMetric(8.15, "serverless_container_cpu_usage_ratio"))
        assertEquals("42.2/s", formatMetric(42.25, "http_requests_total"))
        assertEquals("2.0", formatMetric(2.0, "instances"))
        assertEquals("0/s", formatMetric(0.0, "http_requests_total"))
    }
}

class DemoTest {
    @Test fun durations() {
        assertEquals("45 s", formatDuration(45.0))
        assertEquals("4 min 12 s", formatDuration(252.0))
        assertEquals("4 min", formatDuration(240.0))
        assertEquals("1 h 5 min", formatDuration(3900.0))
    }

    @Test fun theDemoJobRunsAndCanBeStartedAndStopped() = runBlocking {
        DemoState.reset()
        val demo = DemoClient(latency = 0, settle = 50)
        var runs = demo.jobRuns(Region.FR_PAR, "demo-j1")
        assertEquals(10, runs.size)
        assertEquals(listOf("demo-run-3"), runs.filter { it.state == "failed" }.map { it.id })
        val failed = runs.first { it.id == "demo-run-3" }
        val (from, to) = failed.logWindow()
        val logs = demo.logs(CockpitTarget("tooling", Region.FR_PAR, failed.id), from, to, emptySet())
        assertTrue(logs.lines.any { it.level == LogLevel.ERROR })
        assertEquals(listOf("BACKUP_BUCKET", "PGDATABASE", "PGHOST"), failed.environment.map { it.first })
        assertEquals(1, failed.attempts)
        assertEquals("/usr/local/bin/backup.sh", failed.command)
        val runTarget = CockpitTarget("tooling", Region.FR_PAR, failed.id)
        val names = demo.metricNames(runTarget, from, to)
        assertTrue(names.names.any { isChartable(it) })
        val memory = demo.metric(names.names[1], runTarget, from, to)
        assertEquals(1, memory.size)
        assertTrue(memory[0].points.size > 3)
        assertTrue(demo.jobRuns(Region.FR_PAR, "demo-f1").isEmpty())

        demo.startJob(Region.FR_PAR, "demo-j1")
        runs = demo.jobRuns(Region.FR_PAR, "demo-j1")
        assertEquals(11, runs.size)
        assertEquals("running", runs[0].state)
        delay(300)
        assertEquals("succeeded", demo.jobRun(Region.FR_PAR, runs[0].id).state)

        demo.startJob(Region.FR_PAR, "demo-j1")
        val running = demo.jobRuns(Region.FR_PAR, "demo-j1")[0]
        demo.stopJobRun(Region.FR_PAR, running.id)
        val stopped = demo.jobRun(Region.FR_PAR, running.id)
        assertEquals("interrupted", stopped.state)
        assertNotNull(stopped.terminated)
        DemoState.reset()
    }

    @Test fun stoppingADemoServerSettlesOnStopped() = runBlocking {
        DemoState.reset()
        val demo = DemoClient(latency = 0, settle = 50)
        demo.act(Zone.FR_PAR_1, "demo-1", ServerAction.POWEROFF)
        assertEquals(ServerState.STOPPING, demo.listServers(Zone.FR_PAR_1).first { it.id == "demo-1" }.state)
        delay(300)
        assertEquals(ServerState.STOPPED, demo.listServers(Zone.FR_PAR_1).first { it.id == "demo-1" }.state)
        DemoState.reset()
    }

    @Test fun serverlessAppsHaveMetricsAndInstancesDoNot() = runTest {
        val demo = DemoClient(latency = 0)
        val hourAgo = Instant.now().minusSeconds(3600)
        assertFalse(demo.metricNames(CockpitTarget("webshop", Region.FR_PAR, "demo-c1"), hourAgo, Instant.now()).names.isEmpty())
        assertTrue(demo.metricNames(CockpitTarget("webshop", Region.FR_PAR, "demo-3"), hourAgo, Instant.now()).names.isEmpty())
        val series = demo.metric("cpu_usage_ratio", CockpitTarget("webshop", Region.FR_PAR, "demo-c1"), hourAgo, Instant.now())
        assertTrue(series.first().points.size > 50)
    }

    @Test fun serverlessAppsHaveLogsAndInstancesDoNot() = runTest {
        val demo = DemoClient(latency = 0)
        val hourAgo = Instant.now().minusSeconds(3600)
        val app = demo.logs(CockpitTarget("webshop", Region.FR_PAR, "demo-c1"), hourAgo, Instant.now(), emptySet())
        assertFalse(app.lines.isEmpty())
        assertTrue(demo.logs(CockpitTarget("webshop", Region.FR_PAR, "demo-3"), hourAgo, Instant.now(), emptySet()).lines.isEmpty())
        assertEquals(setOf(LogLevel.ERROR, LogLevel.WARNING, LogLevel.INFO, LogLevel.DEBUG), app.lines.map { it.level }.toSet())
        // A window that ended before the demo's lines has none of them.
        val earlier = demo.logs(CockpitTarget("webshop", Region.FR_PAR, "demo-c1"), hourAgo.minusSeconds(3600), hourAgo, emptySet())
        assertEquals(40, earlier.lines.size)
        assertTrue(earlier.lines.all { it.time <= hourAgo })
    }

    @Test fun theDemoHasActivityBackupsAndUnusedResources() = runTest {
        val demo = DemoClient(latency = 0)
        assertEquals("Server action: poweron", demo.events(Region.FR_PAR, "demo-1").first().action)
        assertEquals(7, demo.databaseBackups(Region.FR_PAR, "demo-r1").size)
        assertTrue(demo.databaseBackups(Region.FR_PAR, "demo-r3").isEmpty())
        assertEquals(listOf("demo-r10", "demo-r11", "demo-r12"), Demo.resources.filter { it.unused.isNotEmpty() }.map { it.id })
        assertNotNull(nextRun(Demo.apps.last().cron, Demo.apps.last().timeZone, Instant.now()))
        assertTrue(Demo.apps.all { app -> app.details.any { it.key } })
    }

    @Test fun demoInstancesAndAppsHaveAllTheirFields() {
        assertTrue(Demo.servers.all { s -> s.details.any { it.label == "Image name" } })
        assertTrue(Demo.apps.all { it.details.isNotEmpty() })
    }

    @Test fun logLevel() {
        assertEquals(LogLevel.ERROR, logLevel("ERROR POST /api 500"))
        assertEquals(LogLevel.WARNING, logLevel("2026-11-29 [warn] disk almost full"))
        assertEquals(LogLevel.DEBUG, logLevel("""{"severity":"DEBUG","message":"no error here"}"""))
        assertEquals(LogLevel.INFO, logLevel("level=info msg=\"retrying after error\""))
        assertEquals(LogLevel.INFO, logLevel("INFO request failed with a fatal error"))
        assertEquals(LogLevel.ERROR, logLevel("panic: runtime error"))
        assertEquals(LogLevel.OTHER, logLevel("error_count=0 GET /healthz"))
        assertEquals(LogLevel.OTHER, logLevel("GET /healthz 200"))
        assertEquals(LogLevel.WARNING, logLevel("GET /healthz 200", mapOf("level" to "WARNING")))
        assertEquals(LogLevel.ERROR, logLevel("error", mapOf("detected_level" to "unknown")))
    }

    @Test fun logQuery() {
        val selector = """{resource_id="r"}"""
        assertEquals(selector, logQuery(selector, emptySet()))
        assertEquals(selector, logQuery(selector, setOf(LogLevel.ERROR, LogLevel.OTHER)))
        assertEquals("{resource_id=\"r\"} |~ `(?i)\\b(warning|warn|debug|trace)\\b`",
                     logQuery(selector, setOf(LogLevel.DEBUG, LogLevel.WARNING)))
    }

    @Test fun demoInvoicesComeWithAReadablePdf() = runTest {
        val demo = DemoClient(latency = 0)
        val invoices = demo.invoices()
        assertEquals(3, invoices.size)
        assertTrue(invoices.all { it.total > 0 })
        val text = String(demo.invoicePdf(invoices[0].id).bytes, Charsets.US_ASCII)
        assertTrue(text.startsWith("%PDF-1.4"))
        // The cross-reference table points where it says.
        val xref = text.substringAfter("startxref\n").substringBefore("\n").toInt()
        assertEquals("xref", text.substring(xref, xref + 4))
    }

    @Test fun aQuietInstanceIsExplainedByItsState() {
        val now = Instant.ofEpochSecond(1_000_000)
        var s = Server("1", "web", ServerState.STOPPED, "DEV1-S", Zone.FR_PAR_1, "p")
        assertEquals(InstanceQuiet.STOPPED, instanceQuiet(s, now))
        s = s.copy(state = ServerState.STOPPING)
        assertEquals(InstanceQuiet.STOPPED, instanceQuiet(s, now))
        s = s.copy(state = ServerState.STARTING)
        assertEquals(InstanceQuiet.STARTING, instanceQuiet(s, now))
        s = s.copy(state = ServerState.RUNNING)
        assertEquals(InstanceQuiet.RUNNING, instanceQuiet(s, now))
        s = s.copy(created = now.minusSeconds(600))
        assertEquals(InstanceQuiet.NEW, instanceQuiet(s, now))
        s = s.copy(created = now.minusSeconds(7200))
        assertEquals(InstanceQuiet.RUNNING, instanceQuiet(s, now))
    }

    @Test fun scalewayDatesParseWithTheirFraction() {
        assertEquals(Instant.ofEpochSecond(100), parseScalewayDate("1970-01-01T00:01:40.123456+00:00"))
        assertEquals(Instant.ofEpochSecond(100), parseScalewayDate("1970-01-01T00:01:40Z"))
        assertNull(parseScalewayDate("yesterday"))
    }
}
