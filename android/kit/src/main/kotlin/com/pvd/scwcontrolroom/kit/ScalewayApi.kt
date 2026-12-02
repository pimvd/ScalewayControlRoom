package com.pvd.scwcontrolroom.kit

import java.net.HttpURLConnection
import java.net.URI
import java.net.URLDecoder
import java.net.URLEncoder
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull

data class HttpRequest(
    val url: String,
    val method: String = "GET",
    val headers: Map<String, String> = emptyMap(),
    val body: String? = null,
) {
    val path: String get() = URI(url).rawPath

    /** The query, decoded. */
    val query: Map<String, String>
        get() = URI(url).rawQuery.orEmpty().split("&").filter { it.isNotEmpty() }.associate { pair ->
            val (name, value) = (pair.split("=", limit = 2) + "").take(2)
            URLDecoder.decode(name, "UTF-8") to URLDecoder.decode(value, "UTF-8")
        }
}

data class HttpResponse(val status: Int, val body: String)

/** Sends a request. The app uses [UrlConnectionTransport]; tests use a fake. */
fun interface HttpTransport {
    suspend fun send(request: HttpRequest): HttpResponse
}

class UrlConnectionTransport : HttpTransport {
    override suspend fun send(request: HttpRequest): HttpResponse = withContext(Dispatchers.IO) {
        val connection = URI(request.url).toURL().openConnection() as HttpURLConnection
        try {
            connection.requestMethod = request.method
            connection.connectTimeout = 30_000
            connection.readTimeout = 60_000
            request.headers.forEach { (name, value) -> connection.setRequestProperty(name, value) }
            request.body?.let { body ->
                connection.doOutput = true
                connection.outputStream.use { it.write(body.toByteArray()) }
            }
            val status = connection.responseCode
            val stream = if (status >= 400) connection.errorStream else connection.inputStream
            HttpResponse(status, stream?.bufferedReader()?.use { it.readText() }.orEmpty())
        } finally {
            connection.disconnect()
        }
    }
}

/**
 * The real client. Every Scaleway endpoint, Cockpit's Loki included, takes
 * the IAM secret key in `X-Auth-Token`.
 */
class ScalewayApi(
    private val key: ApiKey,
    private val transport: HttpTransport = UrlConnectionTransport(),
) : ScalewayClient {
    companion object {
        const val BASE = "https://api.scaleway.com"
        const val PAGE_SIZE = 100
        const val LOG_LIMIT = 200
        const val INVOICE_COUNT = 12
        const val RUN_COUNT = 20
        /** How much of a failed answer is kept to show. */
        const val RAW_LIMIT = 20000
        const val EVENT_COUNT = 50
        const val BACKUP_COUNT = 10
        /** How much of a function's answer the app shows. */
        const val BODY_LIMIT = 4000

        fun retried(status: Int, method: String): Boolean = status == 429 || (method == "GET" && status in setOf(502, 503, 504))

        /** Loki's streams merged into one list, newest first. */
        fun logLines(responses: List<JsonElement>, limit: Int = LOG_LIMIT): List<LogLine> =
            responses
                .flatMap { response -> response.obj?.get("data").obj?.arr("result").orEmpty() }
                .flatMap { stream ->
                    val labels = stream.obj?.get("stream").obj.orEmpty()
                        .mapNotNull { (name, value) -> (value as? JsonPrimitive)?.content?.let { name to it } }.toMap()
                    stream.obj?.arr("values").orEmpty().mapNotNull { pair ->
                        val values = (pair as? JsonArray)?.mapNotNull { (it as? JsonPrimitive)?.content } ?: return@mapNotNull null
                        val ns = values.getOrNull(0)?.toBigIntegerOrNull() ?: return@mapNotNull null
                        if (values.size != 2) return@mapNotNull null
                        val seconds = ns.divide(1_000_000_000.toBigInteger())
                        val nanos = ns.mod(1_000_000_000.toBigInteger())
                        LogLine(Instant.ofEpochSecond(seconds.toLong(), nanos.toLong()), values[1], labels)
                    }
                }
                .sortedByDescending { it.time }
                .take(limit)
    }

    // Requests

    private suspend fun send(url: String, method: String = "GET", body: String? = null): JsonElement {
        val request = HttpRequest(url, method, mapOf("X-Auth-Token" to key.secretKey, "Content-Type" to "application/json"), body)
        var response = transport.send(request)
        // Too many requests at once, or a gateway that failed (Cockpit's answer
        // 502 now and then): wait a little, then try again. Only reads are
        // repeated; an action might have happened.
        for (attempt in 1..3) {
            if (!retried(response.status, method)) break
            delay(attempt * 1000L)
            response = transport.send(request)
        }
        val json = runCatching { Json.parseToJsonElement(response.body) }.getOrNull()
        if (response.status !in 200..299) {
            throw ApiException(response.status, ApiException.message(response.status, response.body),
                               ApiResponse(method, url, response.status, response.body.take(RAW_LIMIT)))
        }
        return json ?: throw ApiException(response.status, "Scaleway sent something that is not JSON.")
    }

    private fun url(path: String, query: Map<String, String> = emptyMap(), base: String = BASE): String {
        val encoded = query.toSortedMap().entries.joinToString("&") { (name, value) -> "${encode(name)}=${encode(value)}" }
        return base.trimEnd('/') + "/" + path + if (encoded.isEmpty()) "" else "?$encoded"
    }

    private fun encode(text: String) = URLEncoder.encode(text, "UTF-8").replace("+", "%20")

    /** Fetches every page of a list endpoint: a short page is the last one. */
    private suspend fun <T> allPages(pageSize: Int = PAGE_SIZE, fetch: suspend (Int) -> List<T>): List<T> {
        val all = mutableListOf<T>()
        var page = 1
        while (true) {
            val items = fetch(page)
            all += items
            if (items.size < pageSize) return all
            page += 1
        }
    }

    /** A list endpoint that pages with `page_size`; the Instance API uses `per_page`. */
    private suspend fun pages(path: String, query: Map<String, String>, field: String): List<JsonObject> =
        allPages { page ->
            val response = send(url(path, query + mapOf("page_size" to PAGE_SIZE.toString(), "page" to page.toString())))
            response.obj?.objects(field).orEmpty()
        }

    // ScalewayClient

    override suspend fun listServers(zone: Zone): List<Server> =
        allPages { page ->
            send(url("instance/v1/zones/${zone.id}/servers", mapOf("per_page" to PAGE_SIZE.toString(), "page" to page.toString())))
                .obj?.objects("servers").orEmpty()
        }.map { s ->
            Server(
                id = s.str("id").orEmpty(),
                name = s.str("name").orEmpty(),
                state = ServerState.of(s.str("state").orEmpty()),
                commercialType = s.str("commercial_type").orEmpty(),
                zone = Zone.of(s.str("zone").orEmpty()) ?: Zone.FR_PAR_1,
                project = s.str("project").orEmpty(),
                tags = s.arr("tags").orEmpty().mapNotNull { (it as? JsonPrimitive)?.content },
                publicIPs = s.objects("public_ips").mapNotNull { it.str("address") },
                created = s.str("creation_date")?.let(::parseScalewayDate),
                details = Detail.all(s),
            )
        }

    override suspend fun act(zone: Zone, serverID: String, action: ServerAction) {
        send(url("instance/v1/zones/${zone.id}/servers/$serverID/action"), "POST", """{"action":"${action.apiValue}"}""")
    }

    override suspend fun costs(period: String): MonthlyCosts {
        var discount = 0.0
        val items = allPages { page ->
            val response = send(url("billing/v2beta1/consumptions", mapOf(
                "organization_id" to key.organizationID, "billing_period" to period,
                "page_size" to PAGE_SIZE.toString(), "page" to page.toString(),
            ))).obj
            response?.num("total_discount_untaxed_value")?.let { discount = kotlin.math.abs(it) }
            response?.objects("consumptions").orEmpty()
        }
        return MonthlyCosts(
            items = items.map { c ->
                val project = c.str("project_name")
                Consumption(money(c["value"].obj), c.str("category_name").orEmpty(), c.str("product_name").orEmpty(),
                            if (project.isNullOrEmpty()) c.str("project_id").orEmpty() else project)
            },
            discount = discount,
            currency = items.firstOrNull()?.get("value").obj?.str("currency_code") ?: "EUR",
        )
    }

    /** google.type.Money: whole units (a number or a string) plus nanos. */
    private fun money(value: JsonObject?): Double = (value?.num("units") ?: 0.0) + (value?.num("nanos") ?: 0.0) / 1e9

    override suspend fun invoices(): List<Invoice> =
        send(url("billing/v2beta1/invoices", mapOf(
            "organization_id" to key.organizationID, "order_by" to "issued_date_desc",
            "page_size" to INVOICE_COUNT.toString(), "page" to "1",
        ))).obj?.objects("invoices").orEmpty().map { i ->
            val total = i["total_taxed"].obj
            Invoice(
                id = i.str("id").orEmpty(),
                number = i.int("number")?.toString().orEmpty(),
                period = (i.str("billing_period") ?: i.str("start_date")).orEmpty().take(7),
                issued = i.str("issued_date")?.let(::parseScalewayDate),
                total = money(total),
                currency = total?.str("currency_code") ?: "EUR",
                state = i.str("state").orEmpty(),
            )
        }

    /** Scaleway sends the file as JSON, its content base64 encoded. */
    override suspend fun invoicePdf(id: String): InvoiceFile {
        val file = send(url("billing/v2beta1/invoices/$id/download", mapOf("file_type" to "pdf"))).obj
        val bytes = runCatching { java.util.Base64.getDecoder().decode(file?.str("content").orEmpty()) }.getOrNull()
            ?: throw ApiException(0, "Scaleway sent an invoice that could not be read.")
        val name = file?.str("name") ?: "invoice-$id.pdf"
        return InvoiceFile(if (name.endsWith(".pdf")) name else "$name.pdf", bytes)
    }

    override suspend fun hourlyPrices(zone: Zone): Map<String, Double> {
        // The Instance API's own catalogue (`products/servers`) reports 0 for
        // every price; the public Product Catalog has them, keyed by the same
        // commercial type. Retired types carry 0 and are left out.
        val products = pages("product-catalog/v2alpha1/public-catalog/products",
                             mapOf("product_types" to "instance", "zone" to zone.id), "products")
        val prices = linkedMapOf<String, Double>()
        for (p in products) {
            val price = money(p["price"].obj?.get("retail_price").obj)
            val product = p.str("product") ?: continue
            if (p["unit_of_measure"].obj?.str("unit") == "hour" && price > 0) prices.putIfAbsent(product, price)
        }
        return prices
    }

    override suspend fun listServerless(region: Region): List<ServerlessApp> = coroutineScope {
        // Containers, functions and jobs are separate products with separate
        // permission sets, not all offered in every region: a key that may see
        // only some of them still lists those.
        val containers = async { attempt { serverlessApps(region, ServerlessApp.Kind.CONTAINER) } }
        val functions = async { attempt { serverlessApps(region, ServerlessApp.Kind.FUNCTION) } }
        val jobs = async { attempt { serverlessJobs(region) } }
        val results = listOf(containers.await(), functions.await(), jobs.await())
        val failures = results.mapNotNull { result ->
            result.exceptionOrNull()?.let { it as? ApiException ?: ApiException(0, it.message ?: it.toString()) }
        }
        val unknown = failures.filter { it.isUnknownService }
        val forbidden = failures.filter { it.isForbidden }
        // Anything else is a real problem; "unknown service" when the region
        // offers none of them, and "may not" when none it offers is allowed.
        failures.firstOrNull { !it.isUnknownService && !it.isForbidden }?.let { throw it }
        if (unknown.size == results.size) throw unknown[0]
        if (forbidden.isNotEmpty() && forbidden.size + unknown.size == results.size) throw forbidden[0]
        results.flatMap { it.getOrNull().orEmpty() }
    }

    /**
     * One product's apps in a region, across the key's organization. They
     * carry no project; their namespace does. Functions can only be listed
     * per namespace.
     */
    private suspend fun serverlessApps(region: Region, kind: ServerlessApp.Kind): List<ServerlessApp> {
        val base = if (kind == ServerlessApp.Kind.CONTAINER) "containers/v1" else "functions/v1beta1"
        val path = "$base/regions/${region.id}"
        val organization = mapOf("organization_id" to key.organizationID)
        val namespaces = pages("$path/namespaces", organization, "namespaces")
        val apps = if (kind == ServerlessApp.Kind.CONTAINER) {
            pages("$path/containers", organization, "containers")
        } else {
            namespaces.flatMap { pages("$path/functions", mapOf("namespace_id" to it.str("id").orEmpty()), "functions") }
        }
        val projectOf = namespaces.reversed().associate { it.str("id").orEmpty() to it.str("project_id").orEmpty() }
        return apps.map { a ->
            ServerlessApp(
                id = a.str("id").orEmpty(), name = a.str("name").orEmpty(), kind = kind, status = a.str("status").orEmpty(),
                region = region, projectID = projectOf[a.str("namespace_id")].orEmpty(),
                endpoint = a.str("public_endpoint") ?: a.str("domain_name") ?: "",
                minScale = a.int("min_scale") ?: 0, maxScale = a.int("max_scale") ?: 0,
                error = if (a.str("status") == "error") a.str("error_message").orEmpty() else "",
                details = Detail.all(a, kind.keyFields),
            )
        }
    }

    /**
     * The organization's job definitions in a region. A job has no state of
     * its own: its status is that of its last run.
     */
    private suspend fun serverlessJobs(region: Region): List<ServerlessApp> {
        val path = "serverless-jobs/v1alpha1/regions/${region.id}"
        val jobs = pages("$path/job-definitions", mapOf("organization_id" to key.organizationID), "job_definitions")
        return jobs.map { job ->
            val runs = send(url("$path/job-runs", mapOf(
                "job_definition_id" to job.str("id").orEmpty(), "order_by" to "created_at_desc", "page_size" to "1",
            ))).obj?.objects("job_runs").orEmpty()
            val cron = job["cron_schedule"].obj
            ServerlessApp(
                id = job.str("id").orEmpty(), name = job.str("name").orEmpty(), kind = ServerlessApp.Kind.JOB,
                status = runs.firstOrNull()?.str("state") ?: "not run yet", region = region,
                projectID = job.str("project_id").orEmpty(), endpoint = "", minScale = 0, maxScale = 0,
                cron = cron?.str("schedule").orEmpty(), timeZone = cron?.str("timezone").orEmpty(),
                details = Detail.all(job, ServerlessApp.Kind.JOB.keyFields),
            )
        }
    }

    private fun jobsPath(region: Region) = "serverless-jobs/v1alpha1/regions/${region.id}"

    override suspend fun jobRuns(region: Region, jobID: String): List<JobRun> =
        send(url("${jobsPath(region)}/job-runs", mapOf(
            "job_definition_id" to jobID, "order_by" to "created_at_desc", "page_size" to RUN_COUNT.toString(),
        ))).obj?.objects("job_runs").orEmpty().mapNotNull { JobRun.parse(it) }

    override suspend fun jobRun(region: Region, id: String): JobRun =
        send(url("${jobsPath(region)}/job-runs/$id")).obj?.let { JobRun.parse(it) }
            ?: throw ApiException(0, "Scaleway sent a run that could not be read.")

    override suspend fun startJob(region: Region, jobID: String) {
        send(url("${jobsPath(region)}/job-definitions/$jobID/start"), "POST", "{}")
    }

    override suspend fun stopJobRun(region: Region, id: String) {
        send(url("${jobsPath(region)}/job-runs/$id/stop"), "POST", "{}")
    }

    override suspend fun functionCrons(region: Region, functionID: String): List<FunctionCron> =
        pages("functions/v1beta1/regions/${region.id}/crons", mapOf("function_id" to functionID), "crons").map {
            FunctionCron(it.str("name").orEmpty(), it.str("schedule").orEmpty(), it.str("status").orEmpty())
        }

    override suspend fun events(region: Region, resourceID: String): List<AuditEvent> {
        val items = send(url("audit-trail/v1alpha1/regions/${region.id}/events", mapOf(
            "organization_id" to key.organizationID, "resource_id" to resourceID, "order_by" to "recorded_at_desc",
            "recorded_after" to Instant.now().minusSeconds(30 * 86400L).truncatedTo(java.time.temporal.ChronoUnit.SECONDS).toString(),
            "page_size" to EVENT_COUNT.toString(),
        ))).obj?.objects("events").orEmpty()
        // Who: a user's email or an application's name, where the key may read IAM.
        val names = items.mapNotNull { it["principal"].obj?.str("id") }.toSet().associateWith { principalName(it) }
        return items.mapNotNull { item ->
            val time = item.str("recorded_at")?.let(::parseScalewayDate) ?: return@mapNotNull null
            val principal = item["principal"].obj?.str("id").orEmpty()
            AuditEvent(
                time = time,
                action = auditAction(item.str("method_name").orEmpty(), item["request_body"].obj?.str("action")),
                who = names[principal] ?: principal.ifEmpty { "Scaleway" },
                sourceIP = item.str("source_ip").orEmpty(),
                denied = item.num("status_code") == 403.0,
            )
        }
    }

    private suspend fun principalName(id: String): String? {
        runCatching { send(url("iam/v1alpha1/users/$id")).obj }.getOrNull()?.let { return it.str("email") ?: it.str("username") }
        return runCatching { send(url("iam/v1alpha1/applications/$id")).obj?.str("name") }.getOrNull()
    }

    override suspend fun databaseBackups(region: Region, instanceID: String): List<DatabaseBackup> =
        send(url("rdb/v1/regions/${region.id}/backups", mapOf(
            "instance_id" to instanceID, "order_by" to "created_at_desc", "page_size" to BACKUP_COUNT.toString(),
        ))).obj?.objects("database_backups").orEmpty().map { b ->
            DatabaseBackup(
                name = b.str("name").orEmpty(), database = b.str("database_name").orEmpty(), status = b.str("status").orEmpty(),
                created = b.str("created_at")?.let(::parseScalewayDate), expires = b.str("expires_at")?.let(::parseScalewayDate),
                size = b.num("size")?.toLong(),
            )
        }

    override suspend fun call(endpoint: String): EndpointResponse {
        val url = if ("://" in endpoint) endpoint else "https://$endpoint"
        val start = System.nanoTime()
        val response = transport.send(HttpRequest(url))
        return EndpointResponse(response.status, response.body.take(BODY_LIMIT), (System.nanoTime() - start) / 1e9)
    }

    override suspend fun listResources(product: Product, place: String?): List<Resource> {
        val path = product.path(place)
        // The Instance API filters by `organization` and pages by at most 50
        // with `per_page`; the others say `organization_id` and `page_size`.
        val instanceApi = path.startsWith("instance/")
        val pageSize = 50
        val items = allPages(pageSize) { page ->
            val query = if (instanceApi) {
                mapOf("organization" to key.organizationID, "per_page" to "$pageSize", "page" to "$page")
            } else {
                mapOf("organization_id" to key.organizationID, "page_size" to "$pageSize", "page" to "$page")
            }
            send(url(path, query)).obj?.arr(product.field).orEmpty()
        }
        return items.mapNotNull { item -> item.obj?.let { Resource.parse(it, product, place) } }
    }

    override suspend fun projectNames(): Map<String, String> =
        pages("account/v3/projects", mapOf("organization_id" to key.organizationID), "projects")
            .reversed().associate { it.str("id").orEmpty() to it.str("name").orEmpty() }

    /**
     * The project's Cockpit data sources of one type in the region: Scaleway's
     * own and any custom one the user pushes to.
     */
    private suspend fun dataSources(target: CockpitTarget, type: String): List<String> =
        pages("cockpit/v1/regions/${target.region.id}/data-sources",
              mapOf("project_id" to target.projectID, "types" to type), "data_sources")
            .mapNotNull { it.str("url") }

    override suspend fun logs(target: CockpitTarget, from: Instant, to: Instant, levels: Set<LogLevel>): LogResult {
        val sources = dataSources(target, "logs")
        val responses = eachSource(sources) { base ->
            send(url("loki/api/v1/query_range", mapOf(
                "query" to logQuery(target.selector, levels),
                "start" to "${from.toEpochMilli()}000000",
                "end" to "${to.toEpochMilli()}000000",
                "limit" to LOG_LIMIT.toString(),
                "direction" to "backward",
            ), base))
        }
        return LogResult(sources.size, logLines(responses))
    }

    // Metrics data sources speak the Prometheus HTTP API under /prometheus.

    override suspend fun metricNames(target: CockpitTarget, from: Instant, to: Instant): MetricNames {
        val sources = dataSources(target, "metrics")
        val responses = eachSource(sources) { base ->
            send(url("prometheus/api/v1/label/__name__/values", mapOf(
                "match[]" to target.selector, "start" to "${from.epochSecond}", "end" to "${to.epochSecond}",
            ), base))
        }
        val names = responses.flatMap { response -> response.obj?.arr("data").orEmpty().mapNotNull { (it as? JsonPrimitive)?.content } }
        return MetricNames(sources.size, names.toSortedSet().toList())
    }

    /** Asks each Cockpit data source; one that fails (a custom source can) is left out while another answers. */
    private suspend fun <T> eachSource(sources: List<String>, ask: suspend (String) -> T): List<T> {
        val answers = mutableListOf<T>()
        var firstError: Exception? = null
        for (source in sources) {
            try {
                answers += ask(source)
            } catch (error: kotlinx.coroutines.CancellationException) {
                throw error
            } catch (error: Exception) {
                if (firstError == null) firstError = error
            }
        }
        if (answers.isEmpty()) firstError?.let { throw it }
        return answers
    }

    override suspend fun metric(name: String, target: CockpitTarget, from: Instant, to: Instant): List<MetricSeries> {
        val step = metricStep(to.epochSecond - from.epochSecond)
        var firstError: Exception? = null
        var answered = false
        for (base in dataSources(target, "metrics")) {
            val response = try {
                send(url("prometheus/api/v1/query_range", mapOf(
                    "query" to metricQuery(name, target.selector, step.toInt()),
                    "start" to "${from.epochSecond}", "end" to "${to.epochSecond}",
                    "step" to step.toString(),
                ), base))
            } catch (error: kotlinx.coroutines.CancellationException) {
                throw error
            } catch (error: Exception) {
                // Another source may have it.
                if (firstError == null) firstError = error
                continue
            }
            answered = true
            // The first source with data is the one that has the metric.
            val series = response.obj?.get("data").obj?.objects("result").orEmpty().mapNotNull { s ->
                val points = s.arr("values").orEmpty().mapNotNull { sample ->
                    val pair = sample as? JsonArray ?: return@mapNotNull null
                    val time = (pair.getOrNull(0) as? JsonPrimitive)?.doubleOrNull ?: return@mapNotNull null
                    val value = (pair.getOrNull(1) as? JsonPrimitive)?.content?.toDoubleOrNull() ?: Double.NaN
                    MetricPoint(Instant.ofEpochMilli(Math.round(time * 1000)), value)
                }
                if (points.isEmpty()) null else MetricSeries(s["metric"].obj?.str("resource_instance").orEmpty(), points)
            }
            if (series.isNotEmpty()) return series.sortedBy { it.instance }
        }
        if (!answered) firstError?.let { throw it }
        return emptyList()
    }
}

// JSON helpers: Scaleway's responses are read as plain JSON.

internal val JsonElement?.obj: JsonObject? get() = this as? JsonObject

/** A non-empty string field. */
internal fun JsonObject.str(name: String): String? =
    (this[name] as? JsonPrimitive)?.takeIf { it.isString && it.content.isNotEmpty() }?.content

/** A number field, also when Scaleway writes it as a string. */
internal fun JsonObject.num(name: String): Double? = (this[name] as? JsonPrimitive)?.doubleOrNull

internal fun JsonObject.int(name: String): Int? = (this[name] as? JsonPrimitive)?.intOrNull

internal fun JsonObject.arr(name: String): JsonArray? = this[name] as? JsonArray

internal fun JsonObject.objects(name: String): List<JsonObject> = arr(name).orEmpty().mapNotNull { it.obj }
