package com.pvd.scwcontrolroom.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.pvd.scwcontrolroom.kit.Destination
import com.pvd.scwcontrolroom.kit.Problem
import com.pvd.scwcontrolroom.kit.EndpointResponse
import com.pvd.scwcontrolroom.kit.FunctionCron
import com.pvd.scwcontrolroom.kit.JobRun
import com.pvd.scwcontrolroom.kit.Listed
import com.pvd.scwcontrolroom.kit.LogKind
import com.pvd.scwcontrolroom.kit.ServerlessApp
import com.pvd.scwcontrolroom.kit.formatDuration
import com.pvd.scwcontrolroom.kit.runID
import com.pvd.scwcontrolroom.kit.runSummary
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private val runTimeFormat = DateTimeFormatter.ofPattern("d MMM yyyy HH:mm", java.util.Locale.UK).withZone(ZoneId.systemDefault())
private val runSecondsFormat = DateTimeFormatter.ofPattern("d MMM yyyy HH:mm:ss", java.util.Locale.UK).withZone(ZoneId.systemDefault())

/** A job's latest runs and a button to start one. Keeps checking while a run is not finished. */
@Composable
fun JobRuns(listed: Listed<ServerlessApp>) {
    val model = LocalModel.current
    val navigator = LocalNavigator.current
    val scope = rememberCoroutineScope()
    val job = listed.item
    var runs by remember { mutableStateOf<List<JobRun>?>(null) }
    var failure by remember { mutableStateOf<Problem?>(null) }
    var confirming by remember { mutableStateOf(false) }
    var starting by remember { mutableStateOf(false) }
    var reloads by remember { mutableIntStateOf(0) }

    LaunchedEffect(reloads) {
        while (true) {
            try {
                val loaded = model.withKeys(listed.keyIDs) { it.jobRuns(job.region, job.id) }
                model.remember(loaded)
                runs = loaded
                failure = null
            } catch (error: Exception) {
                if (error is CancellationException) throw error
                failure = Problem.of(error)
            }
            if (runs?.any { it.isActive } != true) break
            delay(5000)
        }
    }

    Divider()
    RunButton("Run now", busy = starting) { confirming = true }
    SectionHeader("Runs")
    failure?.let { ProblemBanner(it) }
    runs?.let(::runSummary)?.let { Footnote(it) }
    when {
        runs == null && failure == null -> Loading()
        runs?.isEmpty() == true -> Footnote("This job has not run yet.")
        else -> runs.orEmpty().forEach { run ->
            LinkRow(
                (run.started ?: run.created)?.let(runTimeFormat::format).orEmpty(), subtitle = run.summary,
                leading = { StateCircle(run.color) },
            ) { navigator.push(Destination.JobRun(job.id, run.id)) }
        }
    }

    if (confirming) {
        AlertDialog(
            onDismissRequest = { confirming = false },
            title = { Text("Start a run of ${job.name}?") },
            text = { Text("It runs the job's command once, and is billed as any run.") },
            confirmButton = {
                TextButton(onClick = {
                    confirming = false
                    starting = true
                    scope.launch {
                        try {
                            model.withKeys(listed.keyIDs) { it.startJob(job.region, job.id) }
                            reloads += 1
                        } catch (error: Exception) {
                            if (error is CancellationException) throw error
                            failure = Problem.of(error)
                        } finally {
                            starting = false
                        }
                    }
                }) { Text("Run") }
            },
            dismissButton = { TextButton(onClick = { confirming = false }) { Text("Cancel") } },
        )
    }
}

/** "succeeded · 4 min 12 s", "failed · exit code 1 · 31 s". */
private val JobRun.summary: String
    get() = listOfNotNull(
        state,
        exitCode?.takeIf { it != 0 }?.let { "exit code $it" },
        duration()?.let(::formatDuration),
    ).joinToString(" · ")

private val JobRun.color: Color
    get() = when {
        isActive -> Color(0xFFE67E00)
        state == "succeeded" -> Color(0xFF2E9E5B)
        else -> Color(0xFFD32F2F)
    }

@Composable
private fun StateCircle(color: Color) = Box(Modifier.size(10.dp).background(color, CircleShape))

@Composable
private fun RunButton(title: String, busy: Boolean, destructive: Boolean = false, onClick: () -> Unit) {
    OutlinedButton(onClick = onClick, enabled = !busy, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
        Text(title, color = if (destructive && !busy) MaterialTheme.colorScheme.error else Color.Unspecified)
        if (busy) {
            Spacer(Modifier.width(8.dp))
            CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
        }
    }
}

/** One run, as the console's run information shows it, with its logs and metrics, and Stop while it is going. */
@Composable
fun JobRunScreen(jobID: String, runID: String) {
    val model = LocalModel.current
    val navigator = LocalNavigator.current
    val scope = rememberCoroutineScope()
    val listed = model.serverless.firstOrNull { it.id == jobID }
    var run by remember { mutableStateOf<JobRun?>(null) }
    var failure by remember { mutableStateOf<Problem?>(null) }
    var confirmingStop by remember { mutableStateOf(false) }
    var stopping by remember { mutableStateOf(false) }
    if (listed == null) {
        Screen("Run") { Unavailable("This job is no longer listed.") }
        return
    }
    val job = listed.item

    suspend fun load() {
        try {
            val loaded = model.withKeys(listed.keyIDs) { it.jobRun(job.region, runID) }
            model.remember(listOf(loaded))
            run = loaded
            failure = null
        } catch (error: Exception) {
            if (error is CancellationException) throw error
            failure = Problem.of(error)
        }
    }

    LaunchedEffect(runID) {
        while (true) {
            load()
            if (run?.isActive != true) break
            delay(5000)
        }
    }

    Screen("Run") {
        Column(Modifier.verticalScroll(rememberScrollState())) {
            failure?.let { ProblemBanner(it) }
            val current = run
            if (current == null) {
                if (failure == null) Loading()
                return@Column
            }
            LabeledRow("State", current.state, leading = { StateCircle(current.color) })
            current.started?.let { LabeledRow("Started", runSecondsFormat.format(it)) }
            current.terminated?.let { LabeledRow("Ended", runSecondsFormat.format(it)) }
            current.duration()?.let { LabeledRow("Duration", formatDuration(it)) }
            current.exitCode?.let { LabeledRow("Exit code", it.toString()) }
            if (current.error.isNotEmpty()) LabeledRow("Error", current.error, selectable = true)
            current.attempts?.let { LabeledRow("Attempts", it.toString()) }
            current.cpuLimit?.let { LabeledRow("mVCPU", it.toString()) }
            current.memoryLimit?.let { LabeledRow("Memory", "$it MB") }
            if (current.command.isNotEmpty()) LabeledRow("Command", current.command, selectable = true)
            LabeledRow("ID", current.id, selectable = true)
            Divider()
            val id = runID(jobID, runID)
            LinkRow("Metrics") { navigator.push(Destination.Metrics(LogKind.JOB_RUN, id)) }
            LinkRow("Logs") { navigator.push(Destination.Logs(LogKind.JOB_RUN, id)) }
            if (current.isActive) RunButton("Stop", busy = stopping, destructive = true) { confirmingStop = true }
            if (current.environment.isNotEmpty()) {
                SectionHeader("Environment variables")
                current.environment.forEach { (name, value) -> LabeledRow(name, value, selectable = true) }
            }
            AllFields(current.details)
        }
    }

    if (confirmingStop) {
        AlertDialog(
            onDismissRequest = { confirmingStop = false },
            title = { Text("Stop this run?") },
            confirmButton = {
                TextButton(onClick = {
                    confirmingStop = false
                    stopping = true
                    scope.launch {
                        try {
                            model.withKeys(listed.keyIDs) { it.stopJobRun(job.region, runID) }
                            load()
                        } catch (error: Exception) {
                            if (error is CancellationException) throw error
                            failure = Problem.of(error)
                        } finally {
                            stopping = false
                        }
                    }
                }) { Text("Stop", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(onClick = { confirmingStop = false }) { Text("Cancel") } },
        )
    }
}

/**
 * A function's schedules, and a button that calls its endpoint and shows the
 * answer: Scaleway keeps no history of a function's calls.
 */
@Composable
fun FunctionRun(listed: Listed<ServerlessApp>) {
    val model = LocalModel.current
    val scope = rememberCoroutineScope()
    val function = listed.item
    var crons by remember { mutableStateOf<List<FunctionCron>>(emptyList()) }
    var response by remember { mutableStateOf<EndpointResponse?>(null) }
    var failure by remember { mutableStateOf<Problem?>(null) }
    var confirming by remember { mutableStateOf(false) }
    var calling by remember { mutableStateOf(false) }

    LaunchedEffect(function.id) {
        crons = runCatching { model.withKeys(listed.keyIDs) { it.functionCrons(function.region, function.id) } }.getOrDefault(emptyList())
    }

    if (crons.isNotEmpty()) {
        SectionHeader("Schedules")
        crons.forEach { LabeledRow(it.name.ifEmpty { "Schedule" }, it.schedule) }
    }
    Divider()
    if (function.endpoint.isNotEmpty()) RunButton("Run now", busy = calling) { confirming = true }
    failure?.let { ProblemBanner(it) }
    response?.let { answer ->
        LabeledRow("Answer", "HTTP ${answer.status} in ${Math.round(answer.seconds * 1000)} ms")
        if (answer.body.isNotEmpty()) {
            SelectionContainer {
                Text(answer.body, fontFamily = FontFamily.Monospace, fontSize = 13.sp, lineHeight = 17.sp,
                     modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp))
            }
        }
    }
    Footnote("Run now sends a GET request to the endpoint, as a browser would. A private function answers 401 or 403.")

    if (confirming) {
        AlertDialog(
            onDismissRequest = { confirming = false },
            title = { Text("Call ${function.name}?") },
            text = { Text("The app sends a GET request to ${function.endpoint}.") },
            confirmButton = {
                TextButton(onClick = {
                    confirming = false
                    calling = true
                    scope.launch {
                        try {
                            // Through a key's client, so the demo answers for its own functions.
                            response = model.withKeys(listed.keyIDs) { it.call(function.endpoint) }
                            failure = null
                        } catch (error: Exception) {
                            if (error is CancellationException) throw error
                            failure = Problem.of(error)
                        } finally {
                            calling = false
                        }
                    }
                }) { Text("Call") }
            },
            dismissButton = { TextButton(onClick = { confirming = false }) { Text("Cancel") } },
        )
    }
}
