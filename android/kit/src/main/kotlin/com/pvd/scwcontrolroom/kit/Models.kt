package com.pvd.scwcontrolroom.kit

import java.time.Duration
import java.time.Instant
import java.util.UUID
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.Serializable

/** Something listed by its ID, so several keys' lists can be merged. */
interface Identified {
    val id: String
}

/**
 * Every zone the Instance API serves. Listing runs against all of them,
 * because a key cannot tell us where its servers are.
 */
enum class Zone(val id: String) {
    FR_PAR_1("fr-par-1"), FR_PAR_2("fr-par-2"), FR_PAR_3("fr-par-3"),
    NL_AMS_1("nl-ams-1"), NL_AMS_2("nl-ams-2"), NL_AMS_3("nl-ams-3"),
    PL_WAW_1("pl-waw-1"), PL_WAW_2("pl-waw-2"), PL_WAW_3("pl-waw-3"),
    IT_MIL_1("it-mil-1");

    val region: Region get() = Region.of(id.substringBeforeLast("-"))!!

    companion object {
        fun of(id: String): Zone? = entries.firstOrNull { it.id == id }
    }
}

/** Regions of Serverless and Cockpit. */
enum class Region(val id: String) {
    FR_PAR("fr-par"), NL_AMS("nl-ams"), PL_WAW("pl-waw"), IT_MIL("it-mil");

    companion object {
        fun of(id: String): Region? = entries.firstOrNull { it.id == id }
    }
}

enum class ServerState(val apiValue: String) {
    RUNNING("running"), STARTING("starting"), STOPPING("stopping"), LOCKED("locked"),
    STOPPED_IN_PLACE("stopped in place"), STOPPED("stopped"), UNKNOWN("unknown");

    /** Starting or stopping: the app keeps checking until it settles. */
    val isBusy: Boolean get() = this == STARTING || this == STOPPING
    val isStopped: Boolean get() = this == STOPPED || this == STOPPED_IN_PLACE

    companion object {
        fun of(apiValue: String): ServerState = entries.firstOrNull { it.apiValue == apiValue } ?: UNKNOWN
    }
}

/**
 * `poweroff` stops the server and releases its hypervisor, which is what
 * stops the compute billing. `stop_in_place` keeps it reserved (and billed),
 * so the app does not offer it.
 */
enum class ServerAction(val apiValue: String) {
    POWERON("poweron"), POWEROFF("poweroff"), REBOOT("reboot")
}

data class Server(
    override val id: String,
    val name: String,
    val state: ServerState,
    val commercialType: String,
    val zone: Zone,
    val project: String,
    val tags: List<String> = emptyList(),
    val publicIPs: List<String> = emptyList(),
    val created: Instant? = null,
    /** Every field of its list item, for the "All fields" list. */
    val details: List<Detail> = emptyList(),
) : Identified

data class ServerlessApp(
    override val id: String,
    val name: String,
    val kind: Kind,
    val status: String,
    val region: Region,
    val projectID: String,
    val endpoint: String,
    val minScale: Int,
    val maxScale: Int,
    /** A job's cron schedule ("0 3 * * *") and its IANA time zone; empty for the others. */
    val cron: String = "",
    val timeZone: String = "",
    /** What Scaleway says went wrong, when it is in error. */
    val error: String = "",
    /** Every field of its list item, the kind's key fields first. */
    val details: List<Detail> = emptyList(),
) : Identified {
    enum class Kind(val id: String) {
        CONTAINER("container"), FUNCTION("function"), JOB("job");

        /** "Containers", "Functions", "Jobs". */
        val plural: String get() = id.replaceFirstChar { it.uppercase() } + "s"

        /** The fields its screen shows first, as [Product.keyFields] does. */
        val keyFields: List<String>
            get() = when (this) {
                CONTAINER -> listOf("registry_image", "cpu_limit", "memory_limit", "privacy", "port", "timeout", "updated_at")
                FUNCTION -> listOf("runtime", "handler", "cpu_limit", "memory_limit", "privacy", "timeout", "updated_at")
                JOB -> listOf("image_uri", "command", "cpu_limit", "memory_limit", "job_timeout", "updated_at")
            }
    }

    /** "0 3 * * * (Europe/Paris)". */
    val schedule: String get() = if (cron.isEmpty()) "" else "$cron ($timeZone)"

    /** Cockpit labels a job's logs with its definition; their resource_id is the run. */
    val cockpitTarget: CockpitTarget
        get() = CockpitTarget(projectID, region, id, if (kind == Kind.JOB) "job_definition_id" else "resource_id")
}

/**
 * Where Cockpit keeps a resource's logs and metrics. Scaleway labels its data
 * with the resource's ID (jobs: the job definition's), and the instance setup
 * guide adds the same label.
 */
data class CockpitTarget(
    val projectID: String,
    val region: Region,
    val resourceID: String,
    val label: String = "resource_id",
) {
    /** The Loki and Prometheus label selector for the resource. */
    val selector: String get() = "{$label=\"$resourceID\"}"
}

/** One run of a serverless job. */
data class JobRun(
    override val id: String,
    /** Scaleway's state: queued, running, succeeded, failed, interrupted, … */
    val state: String,
    val created: Instant? = null,
    val started: Instant? = null,
    val terminated: Instant? = null,
    val exitCode: Int? = null,
    val error: String = "",
    /** mVCPU and MB. */
    val cpuLimit: Int? = null,
    val memoryLimit: Int? = null,
    val attempts: Int? = null,
    /** The command it ran, empty for the image's own. */
    val command: String = "",
    /** Name → value, sorted by name. */
    val environment: List<Pair<String, String>> = emptyList(),
    /** Every field of it, for the "All fields" list. */
    val details: List<Detail> = emptyList(),
) : Identified {
    /** Not finished yet: it can be stopped, and the screens keep checking. */
    val isActive: Boolean
        get() = state in setOf("initialized", "validated", "queued", "running", "interrupting", "retrying")

    /** How long it ran, or has been running, in seconds. */
    fun duration(now: Instant = Instant.now()): Double? =
        started?.let { Duration.between(it, terminated ?: now).toMillis() / 1000.0 }

    /** The window its logs are in, with a minute's margin. */
    fun logWindow(now: Instant = Instant.now()): Pair<Instant, Instant> {
        val start = started ?: created ?: now
        return start.minusSeconds(60) to minOf(now, (terminated ?: now).plusSeconds(60))
    }

    /** Cockpit labels a run's logs with the run's ID. */
    fun cockpitTarget(job: ServerlessApp) = CockpitTarget(job.projectID, job.region, id)

    companion object {
        /** Reads a run as Scaleway lists it. */
        fun parse(item: JsonObject): JobRun? {
            val id = item.str("id") ?: return null
            return JobRun(
                id = id,
                state = item.str("state").orEmpty(),
                created = item.str("created_at")?.let(::parseScalewayDate),
                started = item.str("started_at")?.let(::parseScalewayDate),
                terminated = item.str("terminated_at")?.let(::parseScalewayDate),
                exitCode = item.num("exit_code")?.toInt(),
                error = item.str("error_message").orEmpty(),
                cpuLimit = item.num("cpu_limit")?.toInt(),
                memoryLimit = item.num("memory_limit")?.toInt(),
                attempts = item.num("attempts")?.toInt(),
                // v1alpha1 has `command`; newer runs also `startup_command` and `args`.
                command = item.str("command")
                    ?: (item.arr("startup_command").orEmpty() + item.arr("args").orEmpty())
                        .mapNotNull { (it as? JsonPrimitive)?.content }.joinToString(" "),
                environment = item["environment_variables"].obj.orEmpty()
                    .mapNotNull { (name, value) -> (value as? JsonPrimitive)?.content?.let { name to it } }
                    .sortedBy { it.first },
                details = Detail.all(item),
            )
        }
    }
}

/** A schedule that calls a serverless function. */
data class FunctionCron(val name: String, val schedule: String, val status: String)

/** Something done to a resource, from Audit Trail. */
data class AuditEvent(
    val time: Instant,
    /** "Server action: poweroff", "Update container". */
    val action: String,
    /** The user's email or the application's name, else its ID. */
    val who: String,
    val sourceIP: String = "",
    /** The key was not allowed to do it (403). */
    val denied: Boolean = false,
)

/** A backup of a Managed Database. */
data class DatabaseBackup(
    val name: String,
    /** The database it holds. */
    val database: String,
    val status: String,
    val created: Instant?,
    val expires: Instant? = null,
    val size: Long? = null,
)

/** An open incident on Scaleway's status page. */
data class Incident(
    val name: String,
    /** investigating, identified, monitoring. */
    val status: String,
    val url: String,
    /** Its components' names: zones ("nl-ams-1"), products. */
    val components: List<String>,
) {
    /** It names a zone or a region of [regions], in a component or its title. */
    fun affects(regions: Set<Region>): Boolean {
        val text = (components + name).joinToString(" ").lowercase()
        return regions.any { it.id in text }
    }
}

/** What a function answered when the app called its endpoint. */
data class EndpointResponse(val status: Int, val body: String, val seconds: Double)

/** How serious a log line is, as far as it says (see [logLevel]). */
enum class LogLevel {
    ERROR, WARNING, INFO, DEBUG, OTHER;

    val title: String get() = name.lowercase().replaceFirstChar { it.uppercase() }

    /** The words that name the level in a line or a label. */
    val words: List<String>
        get() = when (this) {
            ERROR -> listOf("error", "err", "fatal", "critical", "crit", "panic", "emerg", "emergency", "alert", "severe")
            WARNING -> listOf("warning", "warn")
            INFO -> listOf("info", "notice")
            DEBUG -> listOf("debug", "trace")
            OTHER -> emptyList()
        }

    companion object {
        fun of(word: String): LogLevel? = word.lowercase().let { w -> entries.firstOrNull { w in it.words } }
    }
}

data class LogLine(val time: Instant, val line: String, val level: LogLevel) {
    /** [labels] are the Loki stream's, which may name the level. */
    constructor(time: Instant, line: String, labels: Map<String, String> = emptyMap()) :
        this(time, line, logLevel(line, labels))
}

data class LogResult(
    /** How many log data sources the project has in that region. */
    val sources: Int,
    /** Newest first. */
    val lines: List<LogLine>,
)

data class MetricPoint(val time: Instant, val value: Double)

/** One line of a chart: a metric of one instance of the resource. */
data class MetricSeries(
    /** Cockpit's `resource_instance`; empty when the metric is for the resource as a whole. */
    val instance: String,
    val points: List<MetricPoint>,
)

data class MetricNames(
    /** How many metrics data sources the project has in that region. */
    val sources: Int,
    /** The metrics that have data for the resource, sorted. */
    val names: List<String>,
)

data class Consumption(val amount: Double, val category: String, val product: String, val project: String)

data class MonthlyCosts(val items: List<Consumption>, val discount: Double, val currency: String)

/** One of the organization's invoices, as the Costs screen lists it. */
data class Invoice(
    override val id: String,
    val number: String,
    /** YYYY-MM. */
    val period: String,
    val issued: Instant?,
    /** Including VAT. */
    val total: Double,
    val currency: String,
    val state: String,
) : Identified

/** An invoice's PDF. */
class InvoiceFile(val name: String, val bytes: ByteArray)

/**
 * A Scaleway API key as the user entered it. Only the secret key is sent to
 * the API, so the access key is not asked for. The demo key is a key like
 * any other, served by a fake client instead of the API.
 */
@Serializable
data class ApiKey(
    override val id: String = UUID.randomUUID().toString(),
    val label: String,
    val secretKey: String,
    val organizationID: String,
    val isDemo: Boolean = false,
) : Identified {
    companion object {
        val demo = ApiKey(id = "demo", label = "Demo", secretKey = "", organizationID = "demo-organization", isDemo = true)
    }
}

/**
 * What Scaleway answered to a request that failed, as it came: shown on
 * request (double-tap an error). The key, sent in a header, is not in it.
 */
data class ApiResponse(val method: String, val url: String, val status: Int, val body: String) {
    /** The body indented when it is JSON, else as it came. */
    val readableBody: String
        get() = runCatching {
            val json = kotlinx.serialization.json.Json { prettyPrint = true }
            json.encodeToString(kotlinx.serialization.json.JsonElement.serializer(), json.parseToJsonElement(body))
        }.getOrDefault(body)
}

/** An error as a screen shows it: a line to read and, when Scaleway answered, its raw answer. */
data class Problem(val text: String, val response: ApiResponse? = null) {
    companion object {
        fun of(error: Throwable, text: String? = null) =
            Problem(text ?: error.message ?: error.toString(), (error as? ApiException)?.response)
    }
}

class ApiException(val status: Int, override val message: String, val response: ApiResponse? = null) : Exception(message) {
    companion object {
        /**
         * What to say about a failed answer: Scaleway's message and the help of
         * its details when it sent JSON, else the start of a plain text body,
         * else the status.
         */
        fun message(status: Int, body: String): String {
            val json = runCatching { kotlinx.serialization.json.Json.parseToJsonElement(body) }.getOrNull().obj
            if (json != null) {
                val parts = listOfNotNull(json.str("message") ?: json.str("error")).toMutableList()
                for (detail in json.objects("details")) {
                    val help = detail.str("help_message")
                    val argument = detail.str("argument_name")
                    val reason = detail.str("reason")
                    if (help != null) parts += help else if (argument != null && reason != null) parts += "$argument: $reason"
                }
                if (parts.isNotEmpty()) return parts.joinToString(" ")
            }
            val text = body.take(300).trim()
            if (text.isNotEmpty() && !text.startsWith("<")) return "HTTP $status: ${text.lines().first()}"
            return if (status >= 500) "Scaleway did not answer (HTTP $status). Try again in a moment." else "HTTP $status"
        }
    }

    /** The key may not do this: try another key, or leave the feature out. */
    val isForbidden: Boolean get() = status == 401 || status == 403

    /**
     * Scaleway does not offer the product in this region or zone (it answers
     * "unknown service"): nothing to list there, and not worth a warning.
     */
    val isUnknownService: Boolean get() = message.lowercase().contains("unknown service")
}

interface ScalewayClient {
    suspend fun listServers(zone: Zone): List<Server>
    suspend fun act(zone: Zone, serverID: String, action: ServerAction)
    /** `period` is YYYY-MM. */
    suspend fun costs(period: String): MonthlyCosts
    /** The organization's latest invoices, newest first. */
    suspend fun invoices(): List<Invoice>
    /** An invoice as a PDF. */
    suspend fun invoicePdf(id: String): InvoiceFile
    /** Commercial type → price per hour. */
    suspend fun hourlyPrices(zone: Zone): Map<String, Double>
    suspend fun listServerless(region: Region): List<ServerlessApp>
    /** A job's latest runs, newest first. */
    suspend fun jobRuns(region: Region, jobID: String): List<JobRun>
    suspend fun jobRun(region: Region, id: String): JobRun
    /** Starts a run of the job definition. */
    suspend fun startJob(region: Region, jobID: String)
    suspend fun stopJobRun(region: Region, id: String)
    suspend fun functionCrons(region: Region, functionID: String): List<FunctionCron>
    /** What was done to a resource in the last 30 days, newest first. */
    suspend fun events(region: Region, resourceID: String): List<AuditEvent>
    /** A Managed Database's latest backups, newest first. */
    suspend fun databaseBackups(region: Region, instanceID: String): List<DatabaseBackup>
    /** A GET on a function's endpoint, without the API key: it is not Scaleway's to see. */
    suspend fun call(endpoint: String): EndpointResponse
    /** One product's resources in a region or zone (null: a global product). */
    suspend fun listResources(product: Product, place: String?): List<Resource>
    /** Project ID → name. */
    suspend fun projectNames(): Map<String, String>
    /**
     * The newest lines between [from] and [to], newest first. With [levels],
     * Loki is asked only for lines that may be at those levels ([logQuery]);
     * the caller keeps the ones that are.
     */
    suspend fun logs(target: CockpitTarget, from: Instant, to: Instant, levels: Set<LogLevel>): LogResult
    /** Which metrics Cockpit has for the resource between [from] and [to]. */
    suspend fun metricNames(target: CockpitTarget, from: Instant, to: Instant): MetricNames
    /** One metric between [from] and [to], oldest first (see [metricQuery]). One series per instance. */
    suspend fun metric(name: String, target: CockpitTarget, from: Instant, to: Instant): List<MetricSeries>
}

fun clientFor(key: ApiKey): ScalewayClient = if (key.isDemo) DemoClient() else ScalewayApi(key)
