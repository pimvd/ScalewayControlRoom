package com.pvd.scwcontrolroom.kit

import java.time.Instant
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class ScalewayApiTest {
    private val key = ApiKey("k", "Work", "secret", "org-1")

    @Test fun listsServersAndSendsTheSecretKey() = runTest {
        val transport = FakeTransport()
        transport.responses["/instance/v1/zones/nl-ams-1/servers"] = 200 to """
            {"servers": [{"id": "1", "name": "web", "state": "stopped in place", "commercial_type": "DEV1-S",
              "zone": "nl-ams-1", "project": "p", "tags": ["prod"], "public_ips": [{"address": "51.15.0.1"}],
              "creation_date": "2026-11-20T09:12:34.567890+00:00"}]}
            """
        val servers = ScalewayApi(key, transport).listServers(Zone.NL_AMS_1)
        assertEquals(listOf(Server("1", "web", ServerState.STOPPED_IN_PLACE, "DEV1-S", Zone.NL_AMS_1, "p", listOf("prod"),
                                   listOf("51.15.0.1"), Instant.ofEpochSecond(1_795_165_954))),
                     servers.map { it.copy(details = emptyList()) })
        // Every field for the "All fields" list.
        assertEquals(listOf("Commercial type", "Creation date", "Public IPs address", "Tags"), servers[0].details.map { it.label })
        assertEquals("secret", transport.requests.first().headers["X-Auth-Token"])
        assertEquals("100", transport.queries("/instance/v1/zones/nl-ams-1/servers").first()["per_page"])
    }

    @Test fun anErrorCarriesScalewaysMessage() = runTest {
        val transport = FakeTransport()
        transport.responses["/instance/v1/zones/fr-par-1/servers"] = 403 to """{"message": "insufficient permissions"}"""
        try {
            ScalewayApi(key, transport).listServers(Zone.FR_PAR_1)
            fail("expected an error")
        } catch (error: ApiException) {
            assertTrue(error.isForbidden)
            assertEquals("insufficient permissions", error.message)
        }
    }

    @Test fun aRegionWithoutTheProductIsRecognised() = runTest {
        val transport = FakeTransport()
        for (path in listOf("/containers/v1/regions/it-mil/namespaces", "/functions/v1beta1/regions/it-mil/namespaces",
                            "/serverless-jobs/v1alpha1/regions/it-mil/job-definitions")) {
            transport.responses[path] = 501 to """{"message": "unknown service"}"""
        }
        try {
            ScalewayApi(key, transport).listServerless(Region.IT_MIL)
            fail("expected an error")
        } catch (error: ApiException) {
            assertTrue(error.isUnknownService)
            assertFalse(error.isForbidden)
        }
    }

    @Test fun actionsPostTheAction() = runTest {
        val transport = FakeTransport()
        transport.responses["/instance/v1/zones/fr-par-1/servers/1/action"] = 202 to """{"task": {}}"""
        ScalewayApi(key, transport).act(Zone.FR_PAR_1, "1", ServerAction.POWEROFF)
        val request = transport.requests.first()
        assertEquals("POST", request.method)
        assertEquals("""{"action":"poweroff"}""", request.body)
    }

    @Test fun costsReadMoneyWhoseUnitsMayBeAString() = runTest {
        val transport = FakeTransport()
        transport.responses["/billing/v2beta1/consumptions"] = 200 to """
            {"consumptions": [
              {"value": {"currency_code": "EUR", "units": "12", "nanos": 500000000}, "category_name": "Compute",
               "product_name": "Instances", "project_name": "webshop", "project_id": "p1"},
              {"value": {"currency_code": "EUR", "units": 3, "nanos": 0}, "category_name": "Storage",
               "product_name": "Block", "project_name": "", "project_id": "p2"}],
             "total_discount_untaxed_value": -1.5}
            """
        val costs = ScalewayApi(key, transport).costs("2026-11")
        assertEquals(listOf(12.5, 3.0), costs.items.map { it.amount })
        assertEquals(listOf("webshop", "p2"), costs.items.map { it.project })
        assertEquals(1.5, costs.discount, 0.0)
        assertEquals(14.0, total(costs), 0.0)
        val query = transport.queries("/billing/v2beta1/consumptions").first()
        assertEquals("org-1", query["organization_id"])
        assertEquals("2026-11", query["billing_period"])
    }

    @Test fun invoicesAreTheNewestOfTheKeysOrganization() = runTest {
        val transport = FakeTransport()
        transport.responses["/billing/v2beta1/invoices"] = 200 to """
            {"invoices": [{"id": "i1", "number": 1234, "billing_period": "2026-10-01T00:00:00Z",
              "issued_date": "2026-11-01T09:00:00.123456Z", "state": "paid",
              "total_taxed": {"currency_code": "EUR", "units": "145", "nanos": 500000000}}], "total_count": 1}
            """
        val invoices = ScalewayApi(key, transport).invoices()
        assertEquals(listOf(Invoice("i1", "1234", "2026-10", Instant.parse("2026-11-01T09:00:00Z"), 145.5, "EUR", "paid")), invoices)
        val query = transport.queries("/billing/v2beta1/invoices").first()
        assertEquals("org-1", query["organization_id"])
        assertEquals("issued_date_desc", query["order_by"])
    }

    @Test fun anInvoiceDownloadsAsAPdf() = runTest {
        val transport = FakeTransport()
        val pdf = "%PDF-1.4 test".toByteArray()
        val content = java.util.Base64.getEncoder().encodeToString(pdf)
        transport.responses["/billing/v2beta1/invoices/i1/download"] = 200 to
            """{"name": "invoice-1234", "content_type": "application/pdf", "content": "$content"}"""
        val file = ScalewayApi(key, transport).invoicePdf("i1")
        assertEquals("invoice-1234.pdf", file.name)
        assertEquals(pdf.toList(), file.bytes.toList())
        assertEquals("pdf", transport.queries("/billing/v2beta1/invoices/i1/download").first()["file_type"])
    }

    @Test fun pricesComeFromTheProductCatalog() = runTest {
        val transport = FakeTransport()
        transport.responses["/product-catalog/v2alpha1/public-catalog/products"] = 200 to """
            {"products": [
              {"product": "DEV1-S", "price": {"retail_price": {"currency_code": "EUR", "units": 0, "nanos": 8976000}},
               "unit_of_measure": {"unit": "hour", "size": 1}},
              {"product": "POP2-32C-128G", "price": {"retail_price": {"currency_code": "EUR", "units": 1, "nanos": 180000000}},
               "unit_of_measure": {"unit": "hour", "size": 1}},
              {"product": "ARM64-128GB", "price": {"retail_price": {"currency_code": "EUR", "units": 0, "nanos": 0}},
               "unit_of_measure": {"unit": "hour", "size": 1}}
            ], "total_count": 3}
            """
        val prices = ScalewayApi(key, transport).hourlyPrices(Zone.FR_PAR_1)
        assertEquals(listOf("DEV1-S", "POP2-32C-128G"), prices.keys.sorted())
        assertEquals(0.008976, prices.getValue("DEV1-S"), 1e-9)
        assertEquals(1.18, prices.getValue("POP2-32C-128G"), 1e-9)
        val query = transport.queries("/product-catalog/v2alpha1/public-catalog/products").first()
        assertEquals("instance", query["product_types"])
        assertEquals("fr-par-1", query["zone"])
    }

    @Test fun serverlessTakesTheProjectFromTheNamespace() = runTest {
        val transport = FakeTransport()
        transport.responses["/containers/v1/regions/fr-par/namespaces"] = 200 to
            """{"namespaces": [{"id": "ns-c", "project_id": "p-c"}]}"""
        transport.responses["/containers/v1/regions/fr-par/containers"] = 200 to """
            {"containers": [{"id": "c1", "name": "api", "status": "ready", "namespace_id": "ns-c",
              "min_scale": 0, "max_scale": 5, "public_endpoint": "api.example"}]}
            """
        transport.responses["/functions/v1beta1/regions/fr-par/namespaces"] = 200 to
            """{"namespaces": [{"id": "ns-f", "project_id": "p-f"}]}"""
        transport.responses["/functions/v1beta1/regions/fr-par/functions"] = 200 to """
            {"functions": [{"id": "f1", "name": "hook", "status": "ready", "namespace_id": "ns-f",
              "min_scale": 0, "max_scale": 1, "domain_name": "hook.example"}]}
            """
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] = 200 to """
            {"job_definitions": [{"id": "j1", "name": "worker", "project_id": "p-j",
              "cron_schedule": {"schedule": "*/15 * * * *", "timezone": "Europe/Amsterdam"}}]}
            """
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-runs"] = 200 to
            """{"job_runs": [{"id": "r1", "job_definition_id": "j1", "state": "succeeded"}]}"""
        val apps = ScalewayApi(key, transport).listServerless(Region.FR_PAR)
        assertEquals(listOf("p-c", "p-f", "p-j"), apps.map { it.projectID })
        assertEquals(listOf(ServerlessApp.Kind.CONTAINER, ServerlessApp.Kind.FUNCTION, ServerlessApp.Kind.JOB), apps.map { it.kind })
        assertEquals(listOf("api.example", "hook.example", ""), apps.map { it.endpoint })
        // A job's status is its last run's.
        assertEquals("succeeded", apps[2].status)
        assertEquals("*/15 * * * * (Europe/Amsterdam)", apps[2].schedule)
        val runs = transport.queries("/serverless-jobs/v1alpha1/regions/fr-par/job-runs").first()
        assertEquals("j1", runs["job_definition_id"])
        assertEquals("created_at_desc", runs["order_by"])
        assertEquals("1", runs["page_size"])
        assertEquals("ns-f", transport.queries("/functions/v1beta1/regions/fr-par/functions").first()["namespace_id"])
    }

    @Test fun serverlessIsListedForTheKeysOrganization() = runTest {
        val transport = FakeTransport()
        for (path in listOf("/containers/v1/regions/fr-par/namespaces", "/functions/v1beta1/regions/fr-par/namespaces")) {
            transport.responses[path] = 200 to """{"namespaces": []}"""
        }
        transport.responses["/containers/v1/regions/fr-par/containers"] = 200 to """{"containers": []}"""
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] = 200 to """{"job_definitions": []}"""
        ScalewayApi(key, transport).listServerless(Region.FR_PAR)
        for (path in listOf("/containers/v1/regions/fr-par/namespaces", "/containers/v1/regions/fr-par/containers",
                            "/functions/v1beta1/regions/fr-par/namespaces", "/serverless-jobs/v1alpha1/regions/fr-par/job-definitions")) {
            assertEquals(path, "org-1", transport.queries(path).first()["organization_id"])
        }
    }

    @Test fun aKeyThatMaySeeOnlyContainersStillListsThem() = runTest {
        val transport = FakeTransport()
        transport.responses["/containers/v1/regions/fr-par/namespaces"] = 200 to
            """{"namespaces": [{"id": "ns-c", "project_id": "p-c"}]}"""
        transport.responses["/containers/v1/regions/fr-par/containers"] = 200 to
            """{"containers": [{"id": "c1", "name": "api", "status": "ready", "namespace_id": "ns-c"}]}"""
        transport.responses["/functions/v1beta1/regions/fr-par/namespaces"] = 403 to """{"message": "insufficient permissions"}"""
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] = 403 to """{"message": "insufficient permissions"}"""
        assertEquals(listOf("c1"), ScalewayApi(key, transport).listServerless(Region.FR_PAR).map { it.id })
    }

    @Test fun aRegionWithoutJobsStillListsContainers() = runTest {
        val transport = FakeTransport()
        transport.responses["/containers/v1/regions/fr-par/namespaces"] = 200 to
            """{"namespaces": [{"id": "ns-c", "project_id": "p-c"}]}"""
        transport.responses["/containers/v1/regions/fr-par/containers"] = 200 to
            """{"containers": [{"id": "c1", "name": "api", "status": "ready", "namespace_id": "ns-c"}]}"""
        transport.responses["/functions/v1beta1/regions/fr-par/namespaces"] = 200 to """{"namespaces": []}"""
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] = 501 to """{"message": "unknown service"}"""
        assertEquals(listOf("c1"), ScalewayApi(key, transport).listServerless(Region.FR_PAR).map { it.id })
    }

    @Test fun aKeyThatMaySeeNoneIsForbidden() = runTest {
        val transport = FakeTransport()
        for (path in listOf("/containers/v1/regions/fr-par/namespaces", "/containers/v1/regions/fr-par/containers",
                            "/functions/v1beta1/regions/fr-par/namespaces", "/serverless-jobs/v1alpha1/regions/fr-par/job-definitions")) {
            transport.responses[path] = 403 to """{"message": "insufficient permissions"}"""
        }
        try {
            ScalewayApi(key, transport).listServerless(Region.FR_PAR)
            fail("expected an error")
        } catch (error: ApiException) {
            assertTrue(error.isForbidden)
        }
    }

    @Test fun logsQueryEveryDataSourceByResourceIDNewestFirst() = runTest {
        val transport = FakeTransport()
        transport.responses["/cockpit/v1/regions/fr-par/data-sources"] = 200 to """
            {"data_sources": [{"url": "https://a.logs.cockpit.fr-par.scw.cloud"},
                              {"url": "https://b.logs.cockpit.fr-par.scw.cloud"}]}
            """
        // Both data sources answer on the same path; the fake does not tell hosts apart.
        transport.responses["/loki/api/v1/query_range"] = 200 to """
            {"data": {"result": [{"values": [["1700000000000000000", "a"], ["1700000002000000000", "c"]]},
                                 {"values": [["1700000001000000000", "b"]]}]}}
            """
        val result = ScalewayApi(key, transport).logs(CockpitTarget("p", Region.FR_PAR, "r1"),
            Instant.ofEpochSecond(1_699_996_400), Instant.ofEpochSecond(1_700_000_000), emptySet())
        assertEquals(2, result.sources)
        assertEquals(listOf("c", "c", "b"), result.lines.take(3).map { it.line })
        assertEquals(Instant.ofEpochSecond(1_700_000_002), result.lines.first().time)
        val query = transport.queries("/loki/api/v1/query_range").first()
        assertEquals("""{resource_id="r1"}""", query["query"])
        assertEquals("1699996400000000000", query["start"])
        assertEquals("1700000000000000000", query["end"])
        assertEquals("p", transport.queries("/cockpit/v1/regions/fr-par/data-sources").first()["project_id"])
    }

    @Test fun logLevelsComeFromTheStreamOrTheLineAndNarrowTheQuery() = runTest {
        val transport = FakeTransport()
        transport.responses["/cockpit/v1/regions/fr-par/data-sources"] = 200 to
            """{"data_sources": [{"url": "https://a.logs.cockpit.fr-par.scw.cloud"}]}"""
        transport.responses["/loki/api/v1/query_range"] = 200 to """
            {"data": {"result": [{"stream": {"resource_id": "r1", "detected_level": "warn"}, "values": [["1700000002000000000", "slow"]]},
                                 {"stream": {"resource_id": "r1"}, "values": [["1700000001000000000", "level=error msg=boom"]]}]}}
            """
        val result = ScalewayApi(key, transport).logs(CockpitTarget("p", Region.FR_PAR, "r1"),
            Instant.now().minusSeconds(3600), Instant.now(), setOf(LogLevel.WARNING))
        assertEquals(listOf(LogLevel.WARNING, LogLevel.ERROR), result.lines.map { it.level })
        assertEquals("{resource_id=\"r1\"} |~ `(?i)\\b(warning|warn)\\b`",
                     transport.queries("/loki/api/v1/query_range").first()["query"])
    }

    @Test fun jobRunsAreListedStartedAndStopped() = runTest {
        val transport = FakeTransport()
        val path = "/serverless-jobs/v1alpha1/regions/fr-par"
        transport.responses["$path/job-runs"] = 200 to """
            {"job_runs": [{"id": "r2", "state": "failed", "created_at": "2026-11-28T02:00:00Z",
                           "started_at": "2026-11-28T02:00:04Z", "terminated_at": "2026-11-28T02:00:35Z",
                           "exit_code": 1, "error_message": "timeout", "job_definition_id": "j1", "cpu_limit": 1000}],
             "total_count": 1}
            """
        transport.responses["$path/job-definitions/j1/start"] = 200 to """{"id": "r3", "state": "queued"}"""
        transport.responses["$path/job-runs/r2/stop"] = 200 to """{"id": "r2", "state": "interrupting"}"""
        val api = ScalewayApi(key, transport)

        val runs = api.jobRuns(Region.FR_PAR, "j1")
        assertEquals(listOf("failed"), runs.map { it.state })
        assertEquals(1, runs[0].exitCode)
        assertEquals("timeout", runs[0].error)
        assertEquals(31.0, runs[0].duration()!!, 0.001)
        assertFalse(runs[0].isActive)
        assertTrue(runs[0].details.any { it.label == "CPU limit" })
        assertEquals(1000, runs[0].cpuLimit)
        val query = transport.queries("$path/job-runs").first()
        assertEquals("j1", query["job_definition_id"])
        assertEquals("created_at_desc", query["order_by"])

        api.startJob(Region.FR_PAR, "j1")
        api.stopJobRun(Region.FR_PAR, "r2")
        assertEquals(listOf("$path/job-definitions/j1/start", "$path/job-runs/r2/stop"),
                     transport.requests.filter { it.method == "POST" }.map { it.path })
    }

    @Test fun functionCronsAndCallsDoNotSendTheKeyToTheFunction() = runTest {
        val transport = FakeTransport()
        transport.responses["/functions/v1beta1/regions/fr-par/crons"] = 200 to
            """{"crons": [{"id": "c1", "name": "morning", "schedule": "0 6 * * *", "status": "ready", "function_id": "f1"}]}"""
        transport.responses["/hello"] = 201 to "created"
        val api = ScalewayApi(key, transport)
        assertEquals(listOf(FunctionCron("morning", "0 6 * * *", "ready")), api.functionCrons(Region.FR_PAR, "f1"))
        assertEquals("f1", transport.queries("/functions/v1beta1/regions/fr-par/crons").first()["function_id"])

        val response = api.call("fn-1.functions.fnc.fr-par.scw.cloud/hello")
        assertEquals(201, response.status)
        assertEquals("created", response.body)
        val request = transport.requests.last()
        assertEquals("https://fn-1.functions.fnc.fr-par.scw.cloud/hello", request.url)
        assertFalse("X-Auth-Token" in request.headers)
    }

    @Test fun activityComesFromAuditTrailWithNames() = runTest {
        val transport = FakeTransport()
        transport.responses["/audit-trail/v1alpha1/regions/nl-ams/events"] = 200 to """
            {"events": [{"id": "e1", "recorded_at": "2026-11-30T08:00:00Z", "principal": {"id": "u1"},
                         "method_name": "ServerAction", "request_body": {"action": "poweroff"}, "status_code": 200,
                         "source_ip": "84.21.40.17"},
                        {"id": "e2", "recorded_at": "2026-11-29T08:00:00Z", "principal": {"id": "a1"},
                         "method_name": "UpdateServer", "status_code": 403},
                        {"id": "e3", "recorded_at": "2026-11-28T08:00:00Z", "principal": {"id": "x1"},
                         "method_name": "DeleteServer", "status_code": 200}]}
            """
        transport.responses["/iam/v1alpha1/users/u1"] = 200 to """{"id": "u1", "email": "alex@example.com"}"""
        transport.responses["/iam/v1alpha1/applications/a1"] = 200 to """{"id": "a1", "name": "terraform"}"""
        val events = ScalewayApi(key, transport).events(Region.NL_AMS, "s1")
        assertEquals(listOf("Server action: poweroff", "Update server", "Delete server"), events.map { it.action })
        assertEquals(listOf("alex@example.com", "terraform", "x1"), events.map { it.who })
        assertEquals(listOf(false, true, false), events.map { it.denied })
        val query = transport.queries("/audit-trail/v1alpha1/regions/nl-ams/events").first()
        assertEquals("s1", query["resource_id"])
        assertEquals("org-1", query["organization_id"])
        assertTrue("recorded_after" in query)
    }

    @Test fun databaseBackups() = runTest {
        val transport = FakeTransport()
        transport.responses["/rdb/v1/regions/fr-par/backups"] = 200 to """
            {"database_backups": [{"id": "b1", "name": "auto", "database_name": "orders", "status": "ready",
              "size": 1200000000, "created_at": "2026-11-30T01:00:00Z", "expires_at": "2026-12-07T01:00:00Z"}]}
            """
        val backups = ScalewayApi(key, transport).databaseBackups(Region.FR_PAR, "db1")
        assertEquals(listOf(DatabaseBackup("auto", "orders", "ready", parseScalewayDate("2026-11-30T01:00:00Z"),
                                           parseScalewayDate("2026-12-07T01:00:00Z"), 1_200_000_000L)), backups)
        val query = transport.queries("/rdb/v1/regions/fr-par/backups").first()
        assertEquals("db1", query["instance_id"])
        assertEquals("created_at_desc", query["order_by"])
    }

    @Test fun statusPageIncidentsAndTheRegionsTheyAffect() = runTest {
        val transport = FakeTransport()
        transport.responses["/api/v2/incidents/unresolved.json"] = 200 to """
            {"incidents": [{"name": "[Serverless Containers] - [nl-ams] - a few 5xx", "status": "monitoring",
                            "shortlink": "https://stspg.io/x", "components": [{"name": "nl-ams-1"}, {"name": "Serverless Container"}]},
                           {"name": "[GENERATIVE API] model downtime", "status": "investigating", "components": [{"name": "Generative API"}]}]}
            """
        val incidents = StatusPage(transport).incidents()
        assertEquals(listOf("https://stspg.io/x", "https://status.scaleway.com"), incidents.map { it.url })
        assertTrue(incidents[0].affects(setOf(Region.NL_AMS)))
        assertFalse(incidents[0].affects(setOf(Region.FR_PAR)))
        assertFalse(incidents[1].affects(setOf(Region.FR_PAR, Region.NL_AMS)))
        assertFalse("X-Auth-Token" in transport.requests.first().headers)
    }

    @Test fun serverlessAppsShowTheirKeyFieldsAndError() = runTest {
        val transport = FakeTransport()
        val path = "/containers/v1/regions/fr-par"
        transport.responses["$path/namespaces"] = 200 to """{"namespaces": [{"id": "n1", "project_id": "p1"}]}"""
        transport.responses["/functions/v1beta1/regions/fr-par/namespaces"] = 200 to """{"namespaces": []}"""
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] = 200 to """{"job_definitions": []}"""
        transport.responses["$path/containers"] = 200 to """
            {"containers": [{"id": "c1", "name": "api", "status": "error", "namespace_id": "n1",
                             "error_message": "image not found", "sandbox": "v2", "registry_image": "rg/api:1", "cpu_limit": 1000}]}
            """
        val app = ScalewayApi(key, transport).listServerless(Region.FR_PAR).first { it.kind == ServerlessApp.Kind.CONTAINER }
        assertEquals("image not found", app.error)
        assertEquals(listOf("Registry image", "CPU limit"), app.details.filter { it.key }.map { it.label })
    }

    @Test fun aFailingCockpitSourceIsLeftOutAndAFailedGatewayRetried() = runTest {
        // Two data sources: "bad" always fails, "good" fails once with 502.
        var goodCalls = 0
        val transport = HttpTransport { request ->
            val uri = java.net.URI(request.url)
            when {
                request.path.endsWith("/data-sources") ->
                    HttpResponse(200, """{"data_sources": [{"url": "https://bad.cockpit"}, {"url": "https://good.cockpit"}]}""")
                uri.host == "bad.cockpit" -> HttpResponse(500, "<html>oops</html>")
                ++goodCalls == 1 -> HttpResponse(502, "<html>bad gateway</html>")
                else -> HttpResponse(200, """{"status": "success", "data": ["requests_total"]}""")
            }
        }
        val names = ScalewayApi(key, transport).metricNames(CockpitTarget("p", Region.FR_PAR, "r1"), Instant.now().minusSeconds(3600), Instant.now())
        assertEquals(listOf("requests_total"), names.names)
        assertEquals(2, goodCalls)
        // Actions are never repeated: they may have happened.
        assertTrue(ScalewayApi.retried(502, "GET"))
        assertFalse(ScalewayApi.retried(502, "POST"))
        assertTrue(ScalewayApi.retried(429, "POST"))
    }

    @Test fun aFailedAnswerKeepsScalewaysMessageAndRawResponse() = runTest {
        val transport = FakeTransport()
        transport.responses["/instance/v1/zones/fr-par-1/servers/s1/action"] = 400 to """
            {"message": "Validation Error", "type": "invalid_arguments",
             "details": [{"argument_name": "action", "reason": "constraint", "help_message": "action must be one of poweron, poweroff"}]}
            """
        try {
            ScalewayApi(key, transport).act(Zone.FR_PAR_1, "s1", ServerAction.POWERON)
            fail("expected an error")
        } catch (error: ApiException) {
            assertEquals("Validation Error action must be one of poweron, poweroff", error.message)
            val response = error.response!!
            assertEquals("POST", response.method)
            assertEquals("https://api.scaleway.com/instance/v1/zones/fr-par-1/servers/s1/action", response.url)
            assertEquals(400, response.status)
            assertTrue("invalid_arguments" in response.body)
            assertFalse("secret" in response.body)
            assertTrue("\n" in response.readableBody)
            assertEquals(response, Problem.of(error).response)
        }
    }

    @Test fun failedAnswersAreSaidAsScalewaySaysThem() {
        assertEquals("insufficient permissions", ApiException.message(403, """{"message": "insufficient permissions"}"""))
        assertEquals("Validation Error page_size: constraint",
                     ApiException.message(400, """{"message": "Validation Error", "details": [{"argument_name": "page_size", "reason": "constraint"}]}"""))
        assertEquals("HTTP 502: upstream connect error or disconnect/reset before headers",
                     ApiException.message(502, "upstream connect error or disconnect/reset before headers\nreset reason: overflow"))
        assertEquals("Scaleway did not answer (HTTP 502). Try again in a moment.",
                     ApiException.message(502, "<html><body>Bad Gateway</body></html>"))
        assertEquals("HTTP 404", ApiException.message(404, ""))
    }

    @Test fun allCockpitSourcesFailingIsSaidPlainly() = runTest {
        val transport = FakeTransport()
        transport.responses["/cockpit/v1/regions/fr-par/data-sources"] = 200 to """{"data_sources": [{"url": "https://a.cockpit"}]}"""
        transport.responses["/loki/api/v1/query_range"] = 500 to "<html>oops</html>"
        try {
            ScalewayApi(key, transport).logs(CockpitTarget("p", Region.FR_PAR, "r1"), Instant.now().minusSeconds(3600), Instant.now(), emptySet())
            fail("expected an error")
        } catch (error: ApiException) {
            assertEquals("Scaleway did not answer (HTTP 500). Try again in a moment.", error.message)
        }
    }

    @Test fun jobLogsAreFoundByJobDefinition() = runTest {
        val transport = FakeTransport()
        transport.responses["/cockpit/v1/regions/fr-par/data-sources"] = 200 to
            """{"data_sources": [{"url": "https://a.logs.cockpit.fr-par.scw.cloud"}]}"""
        transport.responses["/loki/api/v1/query_range"] = 200 to """{"data": {"result": []}}"""
        val job = ServerlessApp("j1", "worker", ServerlessApp.Kind.JOB, "succeeded", Region.FR_PAR, "p", "", 0, 0)
        ScalewayApi(key, transport).logs(job.cockpitTarget, Instant.now().minusSeconds(3600), Instant.now(), emptySet())
        assertEquals("""{job_definition_id="j1"}""", transport.queries("/loki/api/v1/query_range").first()["query"])
    }

    @Test fun metricsAreFoundByResourceIDAndQueriedThroughPrometheus() = runTest {
        val transport = FakeTransport()
        transport.responses["/cockpit/v1/regions/fr-par/data-sources"] = 200 to
            """{"data_sources": [{"url": "https://m.metrics.cockpit.fr-par.scw.cloud"}]}"""
        transport.responses["/prometheus/api/v1/label/__name__/values"] = 200 to
            """{"status": "success", "data": ["requests_total", "cpu_usage_ratio"]}"""
        transport.responses["/prometheus/api/v1/query_range"] = 200 to """
            {"status": "success", "data": {"resultType": "matrix",
              "result": [{"metric": {"resource_instance": "app-b"}, "values": [[1700000000, "0.25"], [1700000060.5, "0.5"]]},
                         {"metric": {"resource_instance": "app-a"}, "values": [[1700000000, "1"]]}]}}
            """
        val api = ScalewayApi(key, transport)
        val target = CockpitTarget("p", Region.FR_PAR, "r1")

        val from = Instant.ofEpochSecond(1_700_000_000)
        val to = Instant.ofEpochSecond(1_700_003_600)
        val names = api.metricNames(target, from, to)
        assertEquals(listOf("cpu_usage_ratio", "requests_total"), names.names)
        assertEquals("""{resource_id="r1"}""", transport.queries("/prometheus/api/v1/label/__name__/values").first()["match[]"])
        assertEquals("metrics", transport.queries("/cockpit/v1/regions/fr-par/data-sources").first()["types"])

        val series = api.metric("requests_total", target, from, to)
        assertEquals(listOf("app-a", "app-b"), series.map { it.instance })
        assertEquals(listOf(0.25, 0.5), series[1].points.map { it.value })
        assertEquals(Instant.ofEpochMilli(1_700_000_060_500), series[1].points.last().time)
        val query = transport.queries("/prometheus/api/v1/query_range").first()
        assertEquals("""sum by (resource_instance) (rate(requests_total{resource_id="r1"}[5m]))""", query["query"])
        assertEquals("36", query["step"])
        assertEquals("1700000000", query["start"])
        assertEquals("1700003600", query["end"])
    }

    @Test fun listsFollowPagesUntilAShortOne() = runTest {
        val pages = mutableListOf<String>()
        val transport = HttpTransport { request ->
            val page = request.query.getValue("page")
            pages += page
            val count = if (page == "1") 100 else 3
            val servers = (0 until count).joinToString(",") {
                """{"id": "$page-$it", "name": "s", "state": "running", "commercial_type": "DEV1-S", "zone": "fr-par-1", "project": "p"}"""
            }
            HttpResponse(200, """{"servers": [$servers]}""")
        }
        assertEquals(103, ScalewayApi(key, transport).listServers(Zone.FR_PAR_1).size)
        assertEquals(listOf("1", "2"), pages)
    }
}
