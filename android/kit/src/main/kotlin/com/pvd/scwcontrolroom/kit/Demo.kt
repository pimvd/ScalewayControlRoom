package com.pvd.scwcontrolroom.kit

import java.time.Instant
import kotlin.math.max
import kotlin.math.sin
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject

/**
 * The demo lets reviewers, screenshots and curious users try the app
 * without a Scaleway account. Everything here is made up. State is shared,
 * so a server stopped on one screen is stopped on all of them.
 */
class DemoClient(private val latency: Long = 300, private val settle: Long = 3000) : ScalewayClient {
    override suspend fun listServers(zone: Zone): List<Server> {
        delay(latency)
        return DemoState.servers().filter { it.zone == zone }
    }

    override suspend fun act(zone: Zone, serverID: String, action: ServerAction) {
        delay(latency)
        val busy = if (action == ServerAction.POWEROFF) ServerState.STOPPING else ServerState.STARTING
        val done = if (action == ServerAction.POWEROFF) ServerState.STOPPED else ServerState.RUNNING
        DemoState.set(serverID, busy)
        DemoState.scope.launch {
            delay(settle)
            DemoState.set(serverID, done)
        }
    }

    override suspend fun costs(period: String): MonthlyCosts {
        delay(latency)
        return Demo.monthCosts(period)
    }

    /** The three months before this one, billed for their costs plus 21% VAT. */
    override suspend fun invoices(): List<Invoice> {
        delay(latency)
        val periods = recentPeriods(Instant.now(), 4)
        return (1 until periods.size).map { i ->
            Invoice("demo-invoice-$i", (10483 - i).toString(), periods[i], parseScalewayDate("${periods[i - 1]}-01T09:00:00Z"),
                    Math.round(total(Demo.monthCosts(periods[i])) * 1.21 * 100) / 100.0, "EUR", "paid")
        }
    }

    override suspend fun invoicePdf(id: String): InvoiceFile {
        delay(latency)
        return InvoiceFile("controlroom-demo-invoice.pdf", Demo.invoicePdf)
    }

    override suspend fun hourlyPrices(zone: Zone): Map<String, Double> = Demo.prices

    override suspend fun listServerless(region: Region): List<ServerlessApp> {
        delay(latency)
        return Demo.apps.filter { it.region == region }
    }

    /** No latency: the Other tab asks this some 170 times. */
    override suspend fun listResources(product: Product, place: String?): List<Resource> =
        Demo.resources.filter { it.type == product.type && (it.location == place || place == null) }

    override suspend fun projectNames(): Map<String, String> =
        mapOf("webshop" to "Webshop", "tooling" to "Tooling", "ml" to "Machine learning")

    override suspend fun jobRuns(region: Region, jobID: String): List<JobRun> {
        delay(latency)
        return if (jobID == Demo.BACKUP_JOB) DemoState.runs() else emptyList()
    }

    override suspend fun jobRun(region: Region, id: String): JobRun {
        delay(latency)
        return DemoState.runs().firstOrNull { it.id == id } ?: throw ApiException(404, "Job run not found")
    }

    override suspend fun startJob(region: Region, jobID: String) {
        delay(latency)
        val id = "demo-run-" + java.util.UUID.randomUUID().toString().take(8)
        val now = Instant.now()
        DemoState.add(Demo.run(id, "running", now, now))
        DemoState.scope.launch {
            delay(settle)
            DemoState.finish(id, "succeeded")
        }
    }

    override suspend fun stopJobRun(region: Region, id: String) {
        delay(latency)
        DemoState.finish(id, "interrupted")
    }

    override suspend fun functionCrons(region: Region, functionID: String): List<FunctionCron> {
        delay(latency)
        return if (functionID == "demo-f2") listOf(FunctionCron("every-morning", "0 6 * * *", "ready")) else emptyList()
    }

    override suspend fun events(region: Region, resourceID: String): List<AuditEvent> {
        delay(latency)
        return Demo.events(resourceID, Instant.now())
    }

    override suspend fun databaseBackups(region: Region, instanceID: String): List<DatabaseBackup> {
        delay(latency)
        return if (Demo.resources.any { it.id == instanceID && it.type == "Managed Database" }) Demo.backups(Instant.now()) else emptyList()
    }

    override suspend fun call(endpoint: String): EndpointResponse {
        delay(latency)
        return EndpointResponse(200, """{"status": "ok", "handled_at": "${Instant.now().truncatedTo(java.time.temporal.ChronoUnit.SECONDS)}"}""", 0.142)
    }

    override suspend fun logs(target: CockpitTarget, from: Instant, to: Instant, levels: Set<LogLevel>): LogResult {
        delay(latency)
        return LogResult(1, Demo.logs(target.resourceID, minOf(to, Instant.now())).filter { it.time >= from })
    }

    override suspend fun metricNames(target: CockpitTarget, from: Instant, to: Instant): MetricNames {
        delay(latency)
        if (target.resourceID.startsWith("demo-run-")) return MetricNames(1, Demo.runMetricNames)
        val hasMetrics = Demo.apps.any { it.id == target.resourceID }
        return MetricNames(1, if (hasMetrics) Demo.metricNames else emptyList())
    }

    override suspend fun metric(name: String, target: CockpitTarget, from: Instant, to: Instant): List<MetricSeries> {
        delay(latency)
        val points = Demo.metric(name, from, minOf(to, Instant.now()))
        // The instance count is for the app as a whole, a run is one; the rest per instance.
        if (name == "instances" || target.resourceID.startsWith("demo-run-")) return listOf(MetricSeries("", points))
        return listOf("deployment-7f9c-k2x8p" to 1.0, "deployment-7f9c-q4m1z" to 0.7).map { (instance, share) ->
            MetricSeries(instance, points.map { it.copy(value = it.value * share) })
        }
    }
}

object DemoState {
    internal val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var servers = Demo.servers
    /** The backup job's runs, newest first. */
    private var runs = Demo.jobRuns(Instant.now())

    @Synchronized
    fun servers(): List<Server> = servers

    @Synchronized
    fun runs(): List<JobRun> = runs

    @Synchronized
    fun set(id: String, state: ServerState) {
        servers = servers.map { if (it.id == id) it.copy(state = state) else it }
    }

    @Synchronized
    fun add(run: JobRun) {
        runs = listOf(run) + runs
    }

    /** Ends a run that is still going, with [state]. */
    @Synchronized
    fun finish(id: String, state: String) {
        runs = runs.map {
            if (it.id == id && it.isActive) Demo.run(it.id, state, it.created!!, it.started, Instant.now()) else it
        }
    }

    /** For tests: start from the initial demo state again. */
    @Synchronized
    fun reset() {
        servers = Demo.servers
        runs = Demo.jobRuns(Instant.now())
    }
}

object Demo {
    val servers = listOf(
        server(Server("demo-1", "web-prod-1", ServerState.RUNNING, "PRO2-S", Zone.FR_PAR_1, "webshop", listOf("prod")),
               "Ubuntu 24.04 Noble Numbat", 50),
        server(Server("demo-2", "web-prod-2", ServerState.RUNNING, "PRO2-S", Zone.FR_PAR_2, "webshop", listOf("prod")),
               "Ubuntu 24.04 Noble Numbat", 50),
        server(Server("demo-3", "staging", ServerState.RUNNING, "DEV1-M", Zone.FR_PAR_1, "webshop", listOf("dev")),
               "Ubuntu 24.04 Noble Numbat", 40),
        server(Server("demo-4", "ci-runner", ServerState.RUNNING, "GP1-XS", Zone.NL_AMS_1, "tooling", listOf("dev")),
               "Debian 12 Bookworm", 150),
        server(Server("demo-5", "gpu-training", ServerState.STOPPED, "L4-1-24G", Zone.FR_PAR_2, "ml", listOf("dev")),
               "Ubuntu Jammy GPU OS 12", 125),
        server(Server("demo-6", "old-wordpress", ServerState.STOPPED, "DEV1-S", Zone.NL_AMS_1, "tooling"), "WordPress", 20),
    )

    /** The fields of a list item like Scaleway's, for the "All fields" list. */
    private fun details(json: String, keyFields: List<String> = emptyList()): List<Detail> =
        Detail.all(Json.parseToJsonElement(json).jsonObject, keyFields)

    private fun server(server: Server, image: String, disk: Int): Server {
        val tags = server.tags.joinToString(", ") { "\"$it\"" }
        return server.copy(details = details("""
            {"commercial_type": "${server.commercialType}", "hostname": "${server.name}", "tags": [$tags],
             "arch": "x86_64", "image": {"name": "$image", "arch": "x86_64"}, "boot_type": "local",
             "volumes": {"0": {"name": "${server.name}-root", "volume_type": "sbs_volume", "size": ${disk}000000000}},
             "security_group": {"name": "Default security group"}, "routed_ip_enabled": true, "enable_ipv6": false,
             "protected": false, "allowed_actions": ["poweroff", "terminate", "reboot", "backup"],
             "creation_date": "2026-02-10T08:00:00Z", "modification_date": "2026-11-02T14:21:00Z"}
            """))
    }

    /** Older months a little different, so the history does not look copied. */
    fun monthCosts(period: String): MonthlyCosts {
        val month = period.takeLast(2).toIntOrNull() ?: 1
        val factor = 1 - (month % 3) * 0.08
        return MonthlyCosts(costs.map { it.copy(amount = Math.round(it.amount * factor * 100) / 100.0) }, 0.0, "EUR")
    }

    /**
     * A one-page PDF that says it is made up. Built rather than stored: a
     * PDF's cross-reference table holds byte offsets and trailing spaces.
     */
    val invoicePdf: ByteArray by lazy {
        val text = "BT /F1 20 Tf 72 760 Td (ControlRoom demo invoice) Tj 0 -30 Td /F1 12 Tf (Made-up data. This is not a real invoice.) Tj ET"
        val objects = listOf(
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>",
            "<< /Length ${text.length} >>\nstream\n$text\nendstream",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        )
        val pdf = StringBuilder("%PDF-1.4\n")
        val offsets = objects.mapIndexed { index, body ->
            val offset = pdf.length
            pdf.append("${index + 1} 0 obj\n$body\nendobj\n")
            offset
        }
        val xref = pdf.length
        pdf.append("xref\n0 ${objects.size + 1}\n0000000000 65535 f \n")
        offsets.forEach { pdf.append(String.format(java.util.Locale.ROOT, "%010d 00000 n \n", it)) }
        pdf.append("trailer\n<< /Size ${objects.size + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n")
        pdf.toString().toByteArray(Charsets.US_ASCII)
    }

    val prices = mapOf("DEV1-S" to 0.0109, "DEV1-M" to 0.0219, "GP1-XS" to 0.091, "PRO2-S" to 0.219, "L4-1-24G" to 0.75)

    val costs = listOf(
        Consumption(112.4, "Compute", "Instances PRO2-S", "webshop"),
        Consumption(11.8, "Compute", "Instances DEV1-M", "webshop"),
        Consumption(49.1, "Compute", "Instances GP1-XS", "tooling"),
        Consumption(36.0, "Compute", "Instances L4-1-24G", "ml"),
        Consumption(8.6, "Storage", "Block Storage", "webshop"),
        Consumption(2.3, "Storage", "Object Storage", "tooling"),
        Consumption(2.9, "Network", "Flexible IP", "webshop"),
        Consumption(1.2, "Observability", "Cockpit", "webshop"),
    )

    /**
     * Read from list items like Scaleway's, as real resources are, so the
     * detail screen has its fields.
     */
    val resources: List<Resource> = listOf(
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
        resource("DNS zone", null, """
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
    )

    private fun resource(type: String, place: String?, json: String): Resource {
        val product = Products.all.first { it.type == type }
        return Resource.parse(Json.parseToJsonElement(json).jsonObject, product, place)!!
    }

    val apps = listOf(
        app("demo-c1", "checkout-api", ServerlessApp.Kind.CONTAINER, "webshop", 5),
        app("demo-c2", "image-resizer", ServerlessApp.Kind.CONTAINER, "webshop", 10),
        app("demo-f1", "stripe-webhook", ServerlessApp.Kind.FUNCTION, "webshop", 3),
        app("demo-f2", "nightly-report", ServerlessApp.Kind.FUNCTION, "tooling", 1),
        ServerlessApp("demo-j1", "db-backup", ServerlessApp.Kind.JOB, "succeeded", Region.FR_PAR, "tooling", "", 0, 0,
                      cron = "0 3 * * *", timeZone = "Europe/Paris", details = details("""
                          {"image_uri": "rg.fr-par.scw.cloud/tooling/pg-backup:16", "command": "/usr/local/bin/backup.sh",
                           "cpu_limit": 1000, "memory_limit": 1024, "local_storage_capacity": 5000, "job_timeout": "3600s",
                           "cron_schedule": {"schedule": "0 3 * * *", "timezone": "Europe/Paris"},
                           "created_at": "2026-04-02T10:15:00Z", "updated_at": "2026-10-12T08:40:00Z"}
                          """, ServerlessApp.Kind.JOB.keyFields)),
    )

    private fun app(id: String, name: String, kind: ServerlessApp.Kind, project: String, maxScale: Int): ServerlessApp {
        val endpoint = "$name-demo.functions.fnc.fr-par.scw.cloud"
        val code = if (kind == ServerlessApp.Kind.CONTAINER) {
            "\"registry_image\": \"rg.fr-par.scw.cloud/$project/$name:1.8.2\", \"port\": 8080, \"cpu_limit\": 1000, \"memory_limit\": 2048"
        } else {
            "\"runtime\": \"node22\", \"handler\": \"handler.handle\", \"cpu_limit\": 140, \"memory_limit\": 256"
        }
        return ServerlessApp(id, name, kind, "ready", Region.FR_PAR, project, endpoint, 0, maxScale, details = details("""
            {$code, "min_scale": 0, "max_scale": $maxScale, "privacy": "public",
             "timeout": "300s", "http_option": "redirected", "sandbox": "v2",
             "domain_name": "$endpoint", "created_at": "2026-03-02T09:30:00Z",
             "updated_at": "2026-11-27T16:05:00Z"}
            """, kind.keyFields))
    }

    private val logLines = listOf(
        "INFO GET /api/cart 200 18ms",
        "INFO POST /api/checkout 201 142ms",
        "DEBUG cart 7731 has 3 items",
        "INFO payment confirmed for order 10482",
        "INFO GET /healthz 200 1ms",
        "ERROR POST /api/checkout 402 96ms: card declined",
        "INFO GET /api/products?page=2 200 31ms",
        "WARN cache miss for product 8812, loading from database",
    )

    val metricNames = listOf("cpu_usage_ratio", "http_requests_total", "instances", "memory_usage_bytes")
    /** Scaleway's recording rules for job runs. */
    val runMetricNames = listOf("serverless_job_run:cpu_usage_seconds_total:rate30s", "serverless_job_run:memory_usage_bytes",
                                "serverless_job_run:state_succeeded")

    /** A plausible day of traffic: a slow wave with some wobble. */
    fun metric(name: String, from: Instant, to: Instant): List<MetricPoint> {
        val (base, swing) = when {
            name == "cpu_usage_ratio" -> 0.35 to 0.2
            name == "http_requests_total" -> 40.0 to 25.0
            name == "instances" -> 2.0 to 1.0
            "cpu_usage_seconds" in name -> 0.4 to 0.15
            else -> 180_000_000.0 to 60_000_000.0
        }
        val seconds = maxOf(0L, to.epochSecond - from.epochSecond)
        val step = metricStep(seconds)
        val count = seconds / step
        return (0..count).map { i ->
            val time = to.minusSeconds((count - i) * step)
            val phase = time.epochSecond / 3600.0
            var value = base + swing * sin(phase / 2) + swing * 0.3 * sin(phase * 7)
            if (name == "instances") value = Math.rint(value)
            MetricPoint(time, max(0.0, value))
        }
    }

    /** A few days of changes: who started, stopped, deployed or edited it. */
    fun events(resourceID: String, now: Instant): List<AuditEvent> {
        fun ago(hours: Long) = now.minusSeconds(hours * 3600)
        if (servers.any { it.id == resourceID }) {
            return listOf(
                AuditEvent(ago(2), "Server action: poweron", "alex@example.com", "84.21.40.17"),
                AuditEvent(ago(14), "Server action: poweroff", "alex@example.com", "84.21.40.17"),
                AuditEvent(ago(76), "Update server", "terraform", "51.158.20.4"),
            )
        }
        apps.firstOrNull { it.id == resourceID && it.kind != ServerlessApp.Kind.JOB }?.let { app ->
            val kind = app.kind.id
            return listOf(
                AuditEvent(ago(3), "Deploy $kind", "github-deploy", "140.82.112.3"),
                AuditEvent(ago(27), "Update $kind", "sam@example.com", "84.21.40.17"),
                AuditEvent(ago(28), "Delete $kind", "sam@example.com", "84.21.40.17", denied = true),
            )
        }
        return listOf(
            AuditEvent(ago(50), "Update", "terraform", "51.158.20.4"),
            AuditEvent(ago(410), "Create", "terraform", "51.158.20.4"),
        )
    }

    /** A week of nightly backups. */
    fun backups(now: Instant): List<DatabaseBackup> {
        val day = 86400L
        val night = now.epochSecond / day * day + 3600
        return (0 until 7).map { i ->
            val created = Instant.ofEpochSecond(night - i * day)
            DatabaseBackup("auto-$i", "orders", "ready", created, created.plusSeconds(7 * day), 1_200_000_000L + i * 4_000_000L)
        }
    }

    const val BACKUP_JOB = "demo-j1"
    /** The run that failed, among the backup job's last ten. */
    const val FAILED_RUN = "demo-run-3"

    /** The backup job's last ten nightly runs, at 02:00 UTC, one of them failed. */
    fun jobRuns(now: Instant): List<JobRun> {
        val day = 86400L
        var night = now.epochSecond / day * day + 7200
        if (night > now.epochSecond) night -= day
        return (0 until 10).map { i ->
            val created = Instant.ofEpochSecond(night - i * day)
            val started = created.plusSeconds(4)
            val failed = "demo-run-$i" == FAILED_RUN
            run("demo-run-$i", if (failed) "failed" else "succeeded", created, started,
                started.plusSeconds(if (failed) 31L else 240L + i * 37 % 90),
                if (failed) 1 else 0,
                if (failed) "pg_dump: error: connection to server failed: timeout expired" else "")
        }
    }

    /** A run read from JSON like Scaleway's, so it has its fields. */
    fun run(id: String, state: String, created: Instant, started: Instant?, terminated: Instant? = null,
            exitCode: Int? = null, error: String = ""): JobRun {
        fun date(name: String, value: Instant?) = value?.let { "\"$name\": \"$it\", " }.orEmpty()
        val duration = if (started != null && terminated != null) "\"run_duration\": \"${terminated.epochSecond - started.epochSecond}s\", " else ""
        val json = """
            {"id": "$id", "state": "$state", ${date("created_at", created)}${date("started_at", started)}${date("terminated_at", terminated)}$duration
             ${exitCode?.let { "\"exit_code\": $it, " }.orEmpty()}${if (error.isEmpty()) "" else "\"error_message\": \"$error\", "}
             "job_definition_id": "$BACKUP_JOB", "cpu_limit": 1000, "memory_limit": 1024, "command": "/usr/local/bin/backup.sh", "attempts": 1,
             "environment_variables": {"PGHOST": "orders-db.internal", "PGDATABASE": "orders", "BACKUP_BUCKET": "backups"}}
            """
        return JobRun.parse(Json.parseToJsonElement(json).jsonObject)!!
    }

    private val runLogLines = listOf(
        "INFO starting pg_dump of orders",
        "INFO dumped 1.2 GB in 212 s",
        "INFO uploading to s3://backups/orders/",
        "INFO backup complete",
    )

    private val failedRunLogLines = listOf(
        "INFO starting pg_dump of orders",
        "ERROR pg_dump: error: connection to server failed: timeout expired",
        "ERROR backup failed, exit code 1",
    )

    /** What the demo's other resources log, by product. */
    private val resourceLogLines = mapOf(
        "Managed Database" to listOf(
            "LOG:  connection authorized: user=shop database=orders SSL enabled",
            "LOG:  duration: 1532.118 ms  statement: SELECT * FROM orders WHERE status = 'open'",
            "LOG:  checkpoint complete: wrote 412 buffers (2.5%)",
            "ERROR:  duplicate key value violates unique constraint \"orders_pkey\"",
            "LOG:  automatic vacuum of table \"orders.public.cart_items\": index scans: 1",
            "WARNING:  there is no transaction in progress",
        ),
        "Redis" to listOf(
            "* Background saving started by pid 412",
            "* DB saved on disk",
            "# WARNING Memory overcommit must be enabled",
            "* Background saving terminated with success",
        ),
        "Load Balancer" to listOf(
            "info: backend server web-2 (10.12.0.7:8080) is up again",
            "warning: backend server web-2 (10.12.0.7:8080) is down: layer 4 timeout",
            "info: frontend https: certificate for shop.example.com expires in 21 days",
            "info: backend server web-1 (10.12.0.6:8080) passed its health check",
        ),
        "Secret" to listOf(
            "info: version 3 accessed by application checkout-api",
            "info: version 3 accessed by application checkout-api",
            "warning: access denied to version 1 (disabled) for application legacy-cron",
        ),
    )

    /**
     * Serverless apps and the resources whose product logs do; the demo
     * instances do not, so their logs screen shows how to set that up.
     */
    fun logs(resourceID: String, end: Instant): List<LogLine> {
        if (resourceID.startsWith("demo-run-")) {
            // A run's few lines, oldest first, the last one as it ends.
            val lines = if (resourceID == FAILED_RUN) failedRunLogLines else runLogLines
            return lines.reversed().mapIndexed { i, line -> LogLine(end.minusSeconds(60L + 20L * i), line) }
        }
        val lines = if (apps.any { it.id == resourceID }) {
            logLines
        } else {
            resources.firstOrNull { it.id == resourceID && it.hasLogs }?.let { resourceLogLines[it.type] } ?: return emptyList()
        }
        return (0 until 40).map { LogLine(end.minusSeconds(47L * it), lines[it % lines.size]) }
    }
}
