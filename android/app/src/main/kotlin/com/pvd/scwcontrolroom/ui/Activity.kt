package com.pvd.scwcontrolroom.ui

import kotlinx.coroutines.CancellationException
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.pvd.scwcontrolroom.kit.ApiException
import com.pvd.scwcontrolroom.kit.Problem
import com.pvd.scwcontrolroom.kit.AuditEvent
import com.pvd.scwcontrolroom.kit.DatabaseBackup
import com.pvd.scwcontrolroom.kit.Detail
import com.pvd.scwcontrolroom.kit.LogKind
import com.pvd.scwcontrolroom.kit.Region
import java.time.ZoneId
import java.time.format.DateTimeFormatter

private val eventFormat = DateTimeFormatter.ofPattern("d MMM yyyy HH:mm", java.util.Locale.UK).withZone(ZoneId.systemDefault())
private val untilFormat = DateTimeFormatter.ofPattern("d MMM", java.util.Locale.UK).withZone(ZoneId.systemDefault())

/** What was done to a resource in the last 30 days, from Audit Trail: who started, stopped, deployed or changed it. */
@Composable
fun ActivityScreen(kind: LogKind, id: String) {
    val model = LocalModel.current
    val pro = LocalPro.current
    val audit = model.auditResource(kind, id)
    var events by remember { mutableStateOf<List<AuditEvent>?>(null) }
    var failure by remember { mutableStateOf<Problem?>(null) }

    suspend fun load() {
        val (region, keyIDs) = audit ?: return
        try {
            events = model.withKeys(keyIDs) { it.events(region, id) }
            failure = null
        } catch (error: ApiException) {
            failure = Problem.of(error, if (error.isForbidden) {
                "This key may not read Audit Trail. Give its application the AuditTrailReadOnly permission set, at organization level."
            } else null)
        } catch (error: Exception) {
            if (error is CancellationException) throw error
            failure = Problem.of(error)
        }
    }

    LaunchedEffect(id, audit != null) { load() }

    Screen("Activity") {
        when {
            !pro.isPro(model.keys) -> ProGate("Activity from Audit Trail is part of Pro.")
            audit == null -> Unavailable("This resource is no longer listed.")
            else -> RefreshList(onRefresh = { load() }) {
                failure?.let { item { ProblemBanner(it) } }
                val loaded = events
                if (loaded == null && failure == null) item { Loading() }
                items(loaded.orEmpty()) { event ->
                    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp)) {
                        Row {
                            Text(event.action, style = MaterialTheme.typography.titleMedium)
                            if (event.denied) {
                                Spacer(Modifier.width(8.dp))
                                Text("denied", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
                            }
                        }
                        Text(listOf(eventFormat.format(event.time), event.who, event.sourceIP).filter { it.isNotEmpty() }.joinToString(" · "),
                             style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    Divider()
                }
                if (loaded?.isEmpty() == true) {
                    item {
                        Footnote("Nothing in the last 30 days. Audit Trail records changes made through Scaleway's API and console, for the products it covers.")
                    }
                }
            }
        }
    }
}

/** A Managed Database's latest backups. */
@Composable
fun DatabaseBackups(region: Region, instanceID: String, keyIDs: List<String>) {
    val model = LocalModel.current
    var backups by remember { mutableStateOf<List<DatabaseBackup>?>(null) }
    var failure by remember { mutableStateOf<Problem?>(null) }
    LaunchedEffect(instanceID) {
        try {
            backups = model.withKeys(keyIDs) { it.databaseBackups(region, instanceID) }
        } catch (error: Exception) {
            if (error is CancellationException) throw error
            failure = Problem.of(error)
        }
    }
    SectionHeader("Backups")
    failure?.let { ProblemBanner(it) }
    val loaded = backups
    when {
        loaded == null -> if (failure == null) Loading()
        loaded.isEmpty() -> Footnote("No backups.")
        else -> loaded.forEach { backup ->
            Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp)) {
                Text(backup.created?.let(eventFormat::format) ?: backup.name, style = MaterialTheme.typography.bodyLarge)
                Text(details(backup), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

/** "orders · ready · 1.2 GB · until 7 Dec". */
private fun details(backup: DatabaseBackup): String {
    val parts = listOf(backup.database, backup.status).filter { it.isNotEmpty() }.toMutableList()
    backup.size?.let { parts += Detail.bytes(it) }
    backup.expires?.let { parts += "until " + untilFormat.format(it) }
    return parts.joinToString(" · ")
}
