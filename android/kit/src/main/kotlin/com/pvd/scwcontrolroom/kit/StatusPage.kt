package com.pvd.scwcontrolroom.kit

import kotlinx.serialization.json.Json

/** Scaleway's public status page (a Statuspage): its open incidents. Not Scaleway's API, so no key goes with the request. */
class StatusPage(private val transport: HttpTransport = UrlConnectionTransport()) {
    companion object {
        const val URL = "https://status.scaleway.com/api/v2/incidents/unresolved.json"
        /** Where the app sends people for the details. */
        const val PAGE = "https://status.scaleway.com"
    }

    suspend fun incidents(): List<Incident> {
        val response = transport.send(HttpRequest(URL))
        if (response.status !in 200..299) throw ApiException(response.status, "HTTP ${response.status}")
        return Json.parseToJsonElement(response.body).obj?.objects("incidents").orEmpty().map { item ->
            Incident(
                name = item.str("name").orEmpty(), status = item.str("status").orEmpty(),
                url = item.str("shortlink") ?: PAGE,
                components = item.objects("components").mapNotNull { it.str("name") },
            )
        }
    }
}
