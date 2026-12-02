package com.pvd.scwcontrolroom.kit

import java.math.BigDecimal
import java.math.RoundingMode
import java.text.NumberFormat
import java.time.Instant
import java.time.OffsetDateTime
import java.time.YearMonth
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.util.Currency
import java.util.Locale

/**
 * A resource as the app lists it, with the keys that can see it. Two keys
 * for the same organization see the same resources; each is shown once.
 */
data class Listed<T : Identified>(val item: T, val keyIDs: List<String>) : Identified {
    override val id: String get() = item.id
}

fun <T : Identified> mergeByID(results: List<Pair<String, List<T>>>): List<Listed<T>> {
    val byID = linkedMapOf<String, Listed<T>>()
    for ((keyID, items) in results) {
        for (item in items) {
            val seen = byID[item.id]
            byID[item.id] = if (seen != null) seen.copy(keyIDs = seen.keyIDs + keyID) else Listed(item, listOf(keyID))
        }
    }
    return byID.values.toList()
}

/** Names as people sort them: case does not matter, and "web-10" comes after "web-9". */
val naturalOrder: Comparator<String> = Comparator { a, b ->
    val chunk = Regex("\\d+|\\D+")
    val x = chunk.findAll(a.lowercase()).map { it.value }.toList()
    val y = chunk.findAll(b.lowercase()).map { it.value }.toList()
    for (i in 0 until minOf(x.size, y.size)) {
        val (p, q) = x[i] to y[i]
        val result = if (p[0].isDigit() && q[0].isDigit()) p.toBigInteger().compareTo(q.toBigInteger()) else p.compareTo(q)
        if (result != 0) return@Comparator result
    }
    x.size.compareTo(y.size)
}

/** What is costing money comes first, then by name. */
fun sortServers(list: List<Listed<Server>>): List<Listed<Server>> {
    val rank = listOf(ServerState.RUNNING, ServerState.STARTING, ServerState.STOPPING, ServerState.LOCKED,
                      ServerState.UNKNOWN, ServerState.STOPPED_IN_PLACE, ServerState.STOPPED)
    return list.sortedWith(compareBy<Listed<Server>> { rank.indexOf(it.item.state) }.thenBy(naturalOrder) { it.item.name })
}

enum class StateFilter(val label: String) { ALL("All"), RUNNING("Running"), STOPPED("Stopped") }

fun filterServers(list: List<Listed<Server>>, query: String, state: StateFilter): List<Listed<Server>> {
    val q = query.trim().lowercase()
    return list.filter { listed ->
        val server = listed.item
        when {
            state == StateFilter.RUNNING && server.state.isStopped -> false
            state == StateFilter.STOPPED && !server.state.isStopped -> false
            q.isEmpty() -> true
            else -> server.name.lowercase().contains(q) || server.tags.any { it.lowercase().contains(q) }
        }
    }
}

/**
 * Billing is per organization, so several keys for one organization must
 * not count its costs more than once.
 */
fun uniqueOrganizations(keys: List<ApiKey>): List<ApiKey> = keys.distinctBy { it.organizationID }

/** Totals per category or project, largest first. */
fun sum(items: List<Consumption>, by: (Consumption) -> String): List<Pair<String, Double>> =
    items.groupBy(by).map { (name, group) -> name to group.sumOf { it.amount } }.sortedByDescending { it.second }

fun total(costs: MonthlyCosts): Double = costs.items.sumOf { it.amount } - costs.discount

/** YYYY-MM of this month and the months before it, newest first. */
fun recentPeriods(now: Instant, count: Int): List<String> {
    val month = YearMonth.from(now.atOffset(ZoneOffset.UTC))
    return (0 until count).map { month.minusMonths(it.toLong()).toString() }
}

/** "November 2026" for "2026-11". */
fun formatPeriod(period: String): String =
    runCatching { YearMonth.parse(period).format(DateTimeFormatter.ofPattern("MMMM yyyy", Locale.UK)) }.getOrDefault(period)

fun formatMoney(amount: Double, currency: String = "EUR"): String {
    val format = NumberFormat.getCurrencyInstance(Locale.Builder().setLanguage("en").setRegion("IE").build())
    runCatching { format.currency = Currency.getInstance(currency) }
    format.minimumFractionDigits = 2
    format.maximumFractionDigits = if (amount != 0.0 && kotlin.math.abs(amount) < 0.1) 4 else 2
    return format.format(amount)
}

/**
 * [value] with [digits] decimals, rounded as C's printf (and Swift's
 * String(format:)) do: on the exact binary value, halves to even.
 */
fun fixed(value: Double, digits: Int): String =
    if (value.isNaN() || value.isInfinite()) value.toString()
    else BigDecimal(value).setScale(digits, RoundingMode.HALF_EVEN).toPlainString()

// Instance logs and metrics

/**
 * Scaleway's dates, such as "2026-11-20T09:12:34.567890+00:00". The
 * fraction is dropped, as the iPhone app does.
 */
fun parseScalewayDate(text: String): Instant? =
    runCatching { OffsetDateTime.parse(text.replace(Regex("\\.\\d+"), "")).toInstant() }.getOrNull()

/** Why an instance may have nothing in Cockpit for a period. */
enum class InstanceQuiet {
    /** Stopped or stopping: it sends nothing now, but may have before. */
    STOPPED,
    /** Booting: its agent starts with it. */
    STARTING,
    /** Created within the hour: no agent has been set up yet, or only just. */
    NEW,
    /** Running: no agent, or one that sends nothing yet. */
    RUNNING,
}

fun instanceQuiet(server: Server, now: Instant = Instant.now()): InstanceQuiet = when (server.state) {
    ServerState.STOPPED, ServerState.STOPPED_IN_PLACE, ServerState.STOPPING -> InstanceQuiet.STOPPED
    ServerState.STARTING -> InstanceQuiet.STARTING
    else -> {
        val created = server.created
        if (created != null && now.epochSecond - created.epochSecond < 3600) InstanceQuiet.NEW else InstanceQuiet.RUNNING
    }
}

// Metrics

/**
 * Scaleway's `serverless_container_instances_total` counts running
 * instances. It has no samples while the app is scaled to zero.
 */
fun isInstanceCount(name: String): Boolean = name.endsWith("instances_total")

/**
 * Counters only ever go up; what matters is how fast. Cockpit does not say
 * which metrics are counters, so the name tells, except for the instance count.
 */
fun isCounter(name: String): Boolean =
    !isInstanceCount(name) && (name.endsWith("_total") || name.endsWith("_count") || name.endsWith("_sum"))

/**
 * An Audit Trail method as people read it: "UpdateContainer" → "Update
 * container"; an instance action says which ("Server action: poweroff").
 */
fun auditAction(method: String, action: String? = null): String {
    val words = mutableListOf<StringBuilder>()
    for (character in method) {
        if (character.isUpperCase() || words.isEmpty()) words += StringBuilder().append(character) else words.last().append(character)
    }
    val text = words.mapIndexed { i, word -> if (i == 0) word.toString() else word.toString().lowercase() }.joinToString(" ")
    return if (action != null) "$text: $action" else text
}

/**
 * The next time a 5-field cron schedule fires after [after], in [timeZone]
 * (IANA; UTC when unknown). Supports `*`, lists, ranges and steps; as in
 * Vixie cron, when both day fields are restricted either may match. Null
 * when it cannot be read or does not fire within a year.
 */
fun nextRun(cron: String, timeZone: String, after: Instant): Instant? {
    val fields = cron.split(" ").filter { it.isNotEmpty() }
    val ranges = listOf(0..59, 0..23, 1..31, 1..12, 0..7)
    if (fields.size != 5) return null
    val sets = fields.zip(ranges).map { (field, range) -> cronValues(field, range) ?: return null }
    val (minutes, hours, days, months) = sets
    val weekdays = sets[4].map { it % 7 }.toSet() // 7 is Sunday too
    val anyDay = fields[2] == "*"
    val anyWeekday = fields[4] == "*"
    val zone = runCatching { java.time.ZoneId.of(timeZone) }.getOrDefault(java.time.ZoneOffset.UTC)
    // A day at a time until the day matches, then the first matching hour and minute in it.
    var day = after.atZone(zone).toLocalDate()
    repeat(366) {
        val dayMatches = day.dayOfMonth in days
        val weekdayMatches = day.dayOfWeek.value % 7 in weekdays
        val matches = when {
            anyDay && anyWeekday -> true
            anyDay -> weekdayMatches
            anyWeekday -> dayMatches
            else -> dayMatches || weekdayMatches
        }
        if (day.monthValue in months && matches) {
            for (hour in hours.sorted()) for (minute in minutes.sorted()) {
                val time = day.atTime(hour, minute).atZone(zone).toInstant()
                if (time > after) return time
            }
        }
        day = day.plusDays(1)
    }
    return null
}

private fun cronValues(field: String, range: IntRange): Set<Int>? {
    val values = mutableSetOf<Int>()
    for (part in field.split(",")) {
        val pieces = part.split("/")
        if (pieces.size > 2) return null
        val step = if (pieces.size == 2) pieces[1].toIntOrNull() ?: return null else 1
        if (step <= 0) return null
        var low = range.first
        var high = range.last
        if (pieces[0] != "*") {
            val bounds = pieces[0].split("-").map { it.toIntOrNull() ?: return null }
            if (bounds.size !in 1..2) return null
            low = bounds[0]
            high = if (bounds.size == 2) bounds[1] else if (pieces.size == 2) range.last else bounds[0]
        }
        if (low !in range || high !in range || low > high) return null
        values += (low..high step step)
    }
    return values
}

/** "18 of 20 succeeded · typically 4 min 12 s": how a job's latest runs went. */
fun runSummary(runs: List<JobRun>): String? {
    val finished = runs.filter { !it.isActive }
    if (finished.isEmpty()) return null
    val succeeded = finished.filter { it.state == "succeeded" }
    var text = "${succeeded.size} of ${finished.size} succeeded"
    val durations = succeeded.mapNotNull { it.duration() }.sorted()
    if (durations.isNotEmpty()) text += " · typically " + formatDuration(durations[durations.size / 2])
    return text
}

/** A run's length: "45 s", "4 min 12 s", "1 h 5 min". */
fun formatDuration(seconds: Double): String {
    val s = maxOf(0L, Math.round(seconds))
    if (s < 60) return "$s s"
    if (s < 3600) return "${s / 60} min" + if (s % 60 > 0) " ${s % 60} s" else ""
    return "${s / 3600} h" + if (s % 3600 / 60 > 0) " ${s % 3600 / 60} min" else ""
}

/** Fields that hold a line's level: "level=warn", `"severity":"ERROR"`. */
private val levelFields = setOf("level", "lvl", "severity", "loglevel", "log_level")

/**
 * A log line's level: a `level`, `severity` or `detected_level` label of its
 * stream, else a level field in the line, else the first level word in it,
 * else [LogLevel.OTHER]. Words are letters, digits and underscores, as `\b`
 * in LogQL sees them.
 */
fun logLevel(line: String, labels: Map<String, String> = emptyMap()): LogLevel {
    for (name in listOf("level", "severity", "detected_level")) {
        labels[name]?.let(LogLevel::of)?.let { return it }
    }
    val words = line.lowercase().split(Regex("[^\\p{L}\\p{N}_]+")).filter { it.isNotEmpty() }
    for ((word, next) in words.zipWithNext()) {
        if (word in levelFields) LogLevel.of(next)?.let { return it }
    }
    return words.firstNotNullOfOrNull(LogLevel::of) ?: LogLevel.OTHER
}

/**
 * LogQL for a resource's lines. With levels, only lines that contain one of
 * their words, so Loki's line limit goes to those; [logLevel] then decides.
 * "Other" lines contain none, so asking for them narrows nothing.
 */
fun logQuery(selector: String, levels: Set<LogLevel>): String {
    if (levels.isEmpty() || LogLevel.OTHER in levels) return selector
    val words = LogLevel.entries.filter { it in levels }.flatMap { it.words }
    return selector + " |~ `(?i)\\b(" + words.joinToString("|") + ")\\b`"
}

/**
 * PromQL for one metric of one resource, one series per instance: the rate
 * per second for a counter, the average for anything else. The instance
 * count is one series, 0 where there are no samples (scaled to zero) so the
 * chart does not bridge those gaps. A counter's rate spans at least one
 * [step] (seconds between points), so a long period skips no samples.
 */
fun metricQuery(name: String, selector: String, step: Int = 15): String {
    val s = name + selector
    if (isInstanceCount(name)) return "sum($s) or vector(0)"
    val window = if (step > 300) "${step}s" else "5m"
    return if (isCounter(name)) "sum by (resource_instance) (rate($s[$window]))" else "avg by (resource_instance) ($s)"
}

/**
 * Metrics worth a chart: `_info` metrics, and Scaleway's serverless
 * `_status`, carry their meaning in labels and are always 1.
 */
fun isChartable(name: String): Boolean =
    !name.endsWith("_info") && !(name.startsWith("serverless_") && name.endsWith("_status")) && ":state_" !in name

/**
 * A readable title: "serverless_container_cpu_usage_ratio" → "CPU usage".
 * The value already shows the unit, so "bytes" goes where enough is left.
 * A recording rule ("serverless_job_run:memory_usage_bytes",
 * "…:cpu_usage_seconds_total:rate30s") is titled by its middle part.
 */
fun metricTitle(name: String): String {
    val parts = name.split(":")
    val metric = if (parts.size > 1) parts[1] else name
    val words = metric.replace(Regex("^serverless_(container|function|job)_"), "").split("_").toMutableList()
    if (words.size > 1 && words.last() in listOf("total", "ratio")) words.removeAt(words.lastIndex)
    if (words.size > 2 && words.last() == "bytes") words.removeAt(words.lastIndex)
    val title = words.joinToString(" ") { if (it in listOf("cpu", "http")) it.uppercase() else it }
    return title.replaceFirstChar { it.uppercase() }
}

/** Instances are named after their deployment; the last part tells them apart. */
fun instanceLabel(instance: String): String = instance.split("-").lastOrNull { it.isNotEmpty() } ?: instance

/** About a hundred points over the period, never closer than 15 seconds. */
fun metricStep(seconds: Long): Long = maxOf(15L, seconds / 100)

/**
 * The period of a logs or metrics screen: the last [minutes] up to now, or
 * custom dates (`minutes == CUSTOM`).
 */
data class Period(val minutes: Int, val from: Instant, val to: Instant) {
    constructor(minutes: Int = 60, now: Instant = Instant.now()) : this(minutes, now.minusSeconds(minutes * 60L), now)
    constructor(from: Instant, to: Instant) : this(CUSTOM, from, to)

    val isCustom: Boolean get() = minutes == CUSTOM

    /** What to ask Cockpit for: the custom dates, or the last [minutes]. */
    fun window(now: Instant = Instant.now()): Pair<Instant, Instant> =
        if (isCustom) from to to else now.minusSeconds(minutes * 60L) to now

    /** Beyond a day, a time alone does not say which day. */
    val spansDays: Boolean
        get() = window().let { (from, to) -> to.epochSecond - from.epochSecond > 86400 }

    /** Picks a preset or custom; custom dates start as the period they replace. */
    fun select(minutes: Int, now: Instant = Instant.now()): Period =
        if (minutes == CUSTOM && !isCustom) window(now).let { (from, to) -> Period(CUSTOM, from, to) } else copy(minutes = minutes)

    companion object {
        const val CUSTOM = 0
        /** From 15 minutes to 30 days. What a long period shows depends on how long Cockpit keeps the data. */
        val presets = listOf(15 to "15m", 60 to "1h", 1440 to "24h", 10080 to "7d", 43200 to "30d")
    }
}

/** A value in the unit its name suggests, per second for counters. */
fun formatMetric(value: Double, name: String): String {
    // A counter is shown as its rate; a recording rule may be a rate already.
    val perSecond = if (isCounter(name) || ":rate" in name) "/s" else ""
    if (value == 0.0) return "0$perSecond"
    if (isInstanceCount(name)) return fixed(value, 0)
    if (name.contains("bytes")) {
        var amount = value
        var unit = 0
        val units = listOf("B", "KB", "MB", "GB", "TB")
        while (kotlin.math.abs(amount) >= 1000 && unit < units.size - 1) {
            amount /= 1000
            unit += 1
        }
        return fixed(amount, if (unit == 0) 0 else 1) + " " + units[unit] + perSecond
    }
    // Scaleway's serverless CPU "ratio" is a percentage already.
    if (name.startsWith("serverless_") && name.endsWith("cpu_usage_ratio")) return fixed(value, 1) + "%"
    if (name.endsWith("_ratio")) return fixed(value * 100, 1) + "%"
    if (name.contains("percent")) return fixed(value, 1) + "%"
    val digits = if (kotlin.math.abs(value) >= 100) 0 else if (kotlin.math.abs(value) >= 1) 1 else 3
    return fixed(value, digits) + perSecond
}

private val uuid = Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")

/** Returns what is wrong with an entered key, or null when it looks right. */
fun validateKey(label: String, secretKey: String, organizationID: String): String? = when {
    label.isBlank() -> "Give the key a name."
    !uuid.matches(secretKey.trim()) -> "The secret key is a UUID, like 1a2b3c4d-…."
    !uuid.matches(organizationID.trim()) -> "The organization ID is a UUID, like 1a2b3c4d-…."
    else -> null
}

/**
 * The app asks for a rating after a server was started or stopped
 * successfully: the moment it has just been useful. Google Play limits how
 * often the prompt shows whatever we ask, so a few milestones are enough.
 */
fun shouldAskForReview(successfulActions: Int): Boolean = successfulActions in listOf(3, 20, 60)

/**
 * Runs [block] and keeps its failure as a value, so one failing region or
 * product does not end a listing. Cancellation still cancels.
 */
suspend fun <T> attempt(block: suspend () -> T): Result<T> =
    try {
        Result.success(block())
    } catch (cancelled: kotlinx.coroutines.CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        Result.failure(error)
    }
