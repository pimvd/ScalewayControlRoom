package com.pvd.scwcontrolroom.ui

import android.app.DatePickerDialog
import android.app.TimePickerDialog
import android.content.Context
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.pvd.scwcontrolroom.kit.LogKind
import com.pvd.scwcontrolroom.kit.LogLevel
import com.pvd.scwcontrolroom.kit.LogResult
import java.time.Instant
import java.time.ZoneId
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter

private val timeFormat = DateTimeFormatter.ofPattern("HH:mm:ss").withZone(ZoneId.systemDefault())
/** Beyond a day, the time alone does not say which day. */
private val dayTimeFormat = DateTimeFormatter.ofPattern("d MMM HH:mm:ss", java.util.Locale.UK).withZone(ZoneId.systemDefault())
private val pickedFormat = DateTimeFormatter.ofPattern("d MMM yyyy HH:mm", java.util.Locale.UK).withZone(ZoneId.systemDefault())

@Composable
fun LogsScreen(kind: LogKind, id: String) {
    val model = LocalModel.current
    val pro = LocalPro.current
    val resource = model.cockpitResource(kind, id)
    var minutes by rememberSaveable { mutableStateOf(60) }
    var from by rememberSaveable { mutableStateOf(Instant.now().minusSeconds(3600).toEpochMilli()) }
    var to by rememberSaveable { mutableStateOf(Instant.now().toEpochMilli()) }
    /** Empty: every line. */
    var levels by remember { mutableStateOf(emptySet<LogLevel>()) }
    var result by remember { mutableStateOf<LogResult?>(null) }
    var failure by remember { mutableStateOf<String?>(null) }
    var loading by remember { mutableStateOf(false) }
    val custom = minutes == CUSTOM_PERIOD
    val lines = result?.lines.orEmpty().filter { levels.isEmpty() || it.level in levels }

    /** The custom dates, or the last [minutes] up to now. */
    fun window(): Pair<Instant, Instant> =
        if (custom) Instant.ofEpochMilli(from) to Instant.ofEpochMilli(to)
        else Instant.now().minusSeconds(minutes * 60L) to Instant.now()

    suspend fun load() {
        val target = resource?.target ?: return
        loading = true
        failure = null
        val (start, end) = window()
        try {
            result = model.withKeys(resource.keyIDs) { it.logs(target, start, end, levels) }
        } catch (error: Exception) {
            failure = cockpitFailure(error)
        } finally {
            loading = false
        }
    }

    LaunchedEffect(minutes, if (custom) from to to else null, levels, resource != null) { load() }

    Screen("Logs") {
        when {
            !pro.isPro(model.keys) -> ProGate("Logs from Cockpit are part of Pro.")
            resource == null -> Unavailable("This resource is no longer listed.")
            else -> RefreshList(onRefresh = { load() }) {
                item {
                    PeriodPicker(minutes, custom = true) { new ->
                        // Custom dates start as the period they replace.
                        if (new == CUSTOM_PERIOD) {
                            to = Instant.now().toEpochMilli()
                            from = to - minutes * 60_000L
                        }
                        minutes = new
                    }
                }
                if (custom) {
                    item {
                        val context = LocalContext.current
                        LinkRow("From", trailing = pickedFormat.format(Instant.ofEpochMilli(from))) {
                            pickDateTime(context, from, max = to) { from = it }
                        }
                        LinkRow("To", trailing = pickedFormat.format(Instant.ofEpochMilli(to))) {
                            pickDateTime(context, to, min = from) { to = it }
                        }
                    }
                }
                item { LevelFilter(levels) { levels = it } }
                failure?.let { item { ProblemBanner(it) } }
                if (loading && result == null) item { Loading() }
                val (start, end) = window()
                val showDay = end.epochSecond - start.epochSecond > 86400
                itemsIndexed(lines) { _, line ->
                    // The level as a coloured bar: most lines say it in words already.
                    Row(
                        Modifier.fillMaxWidth().height(IntrinsicSize.Min).padding(horizontal = 16.dp, vertical = 6.dp)
                            .semantics(mergeDescendants = true) { if (line.level != LogLevel.OTHER) stateDescription = line.level.title },
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Box(Modifier.width(3.dp).fillMaxHeight().background(
                            if (line.level == LogLevel.OTHER) Color.Transparent else levelColor(line.level), RoundedCornerShape(1.5.dp)))
                        Column {
                            Text((if (showDay) dayTimeFormat else timeFormat).format(line.time), style = MaterialTheme.typography.labelSmall,
                                 color = MaterialTheme.colorScheme.onSurfaceVariant)
                            SelectionContainer {
                                Text(line.line, fontFamily = FontFamily.Monospace, fontSize = 13.sp, lineHeight = 17.sp)
                            }
                        }
                    }
                    Divider()
                }
                if (result != null && lines.isEmpty()) {
                    item {
                        val server = resource.server
                        when {
                            levels.isNotEmpty() -> Footnote("No lines at the chosen levels in this period.")
                            server != null -> InstanceCockpitSetup(server, "logs")
                            else -> Footnote(
                                if (kind == LogKind.RESOURCE) "No logs in this period. Scaleway sends this product's logs to Cockpit by itself; some, like Load Balancer access logs, have to be turned on first."
                                else "No logs in this period. Everything the app writes to standard output and standard error shows up here, as Scaleway sends serverless logs to Cockpit by itself.",
                            )
                        }
                    }
                }
            }
        }
    }
}

/** One chip per level; none on shows every line. */
@Composable
private fun LevelFilter(levels: Set<LogLevel>, onChange: (Set<LogLevel>) -> Unit) {
    Row(
        Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        LogLevel.entries.forEach { level ->
            FilterChip(
                selected = level in levels,
                onClick = { onChange(if (level in levels) levels - level else levels + level) },
                label = { Text(level.title) },
            )
        }
    }
}

@Composable
private fun levelColor(level: LogLevel): Color = when (level) {
    LogLevel.ERROR -> MaterialTheme.colorScheme.error
    LogLevel.WARNING -> Color(0xFFE67E00)
    LogLevel.INFO -> Color(0xFF1E88E5)
    LogLevel.DEBUG, LogLevel.OTHER -> MaterialTheme.colorScheme.onSurfaceVariant
}

/** A date, then a time, in the phone's time zone, between [min] and [max] (now at most). */
private fun pickDateTime(context: Context, millis: Long, min: Long = 0, max: Long = System.currentTimeMillis(),
                         onPick: (Long) -> Unit) {
    val start = ZonedDateTime.ofInstant(Instant.ofEpochMilli(millis), ZoneId.systemDefault())
    val latest = minOf(max, System.currentTimeMillis())
    DatePickerDialog(context, { _, year, month, day ->
        TimePickerDialog(context, { _, hour, minute ->
            val picked = start.withYear(year).withMonth(month + 1).withDayOfMonth(day).withHour(hour).withMinute(minute)
                .withSecond(0).withNano(0).toInstant().toEpochMilli()
            onPick(picked.coerceIn(min, latest))
        }, start.hour, start.minute, android.text.format.DateFormat.is24HourFormat(context)).show()
    }, start.year, start.monthValue - 1, start.dayOfMonth).apply {
        datePicker.maxDate = latest
        if (min > 0) datePicker.minDate = min
    }.show()
}
