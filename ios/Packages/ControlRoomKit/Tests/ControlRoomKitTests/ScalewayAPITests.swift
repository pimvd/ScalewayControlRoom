import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import ControlRoomKit

/// Answers requests from canned JSON by path, and records what was asked.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    var responses: [String: (Int, String)] = [:]
    var requests: [URLRequest] = []
    private let lock = NSLock()

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (status, body) = lock.withLock {
            requests.append(request)
            return responses[request.url!.path] ?? (404, #"{"message":"not found"}"#)
        }
        return (Data(body.utf8), status)
    }

    func queries(for path: String) -> [[String: String]] {
        lock.withLock { requests }.filter { $0.url!.path == path }.map { request in
            Dictionary((URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems ?? [])
                .map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        }
    }
}

final class ScalewayAPITests: XCTestCase {
    let key = APIKey(id: "k", label: "Work", secretKey: "secret", organizationID: "org-1")

    func testListsServersAndSendsTheSecretKey() async throws {
        let transport = FakeTransport()
        transport.responses["/instance/v1/zones/nl-ams-1/servers"] = (200, """
            {"servers": [{"id": "1", "name": "web", "state": "stopped in place", "commercial_type": "DEV1-S",
              "zone": "nl-ams-1", "project": "p", "tags": ["prod"], "public_ips": [{"address": "51.15.0.1"}],
              "creation_date": "2026-11-20T09:12:34.567890+00:00"}]}
            """)
        let servers = try await ScalewayAPI(key: key, transport: transport).listServers(zone: .nlAms1)
        XCTAssertEqual(servers.map { var s = $0; s.details = []; return s },
                       [Server(id: "1", name: "web", state: .stoppedInPlace, commercialType: "DEV1-S",
                               zone: .nlAms1, project: "p", tags: ["prod"], publicIPs: ["51.15.0.1"],
                               created: Date(timeIntervalSince1970: 1_795_165_954))])
        // Every field for the "All fields" list, by its Scaleway name, not the decoder's.
        XCTAssertEqual(servers[0].details.map(\.label), ["Commercial type", "Creation date", "Public IPs address", "Tags"])
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "X-Auth-Token"), "secret")
        XCTAssertEqual(transport.queries(for: "/instance/v1/zones/nl-ams-1/servers").first?["per_page"], "100")
    }

    func testAnErrorCarriesScalewaysMessage() async {
        let transport = FakeTransport()
        transport.responses["/instance/v1/zones/fr-par-1/servers"] = (403, #"{"message": "insufficient permissions"}"#)
        do {
            _ = try await ScalewayAPI(key: key, transport: transport).listServers(zone: .frPar1)
            XCTFail("expected an error")
        } catch let error as APIError {
            XCTAssertTrue(error.isForbidden)
            XCTAssertEqual(error.message, "insufficient permissions")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testARegionWithoutTheProductIsRecognised() async {
        let transport = FakeTransport()
        for path in ["/containers/v1/regions/it-mil/namespaces", "/functions/v1beta1/regions/it-mil/namespaces",
                     "/serverless-jobs/v1alpha1/regions/it-mil/job-definitions"] {
            transport.responses[path] = (501, #"{"message": "unknown service"}"#)
        }
        do {
            _ = try await ScalewayAPI(key: key, transport: transport).listServerless(region: .itMil)
            XCTFail("expected an error")
        } catch let error as APIError {
            XCTAssertTrue(error.isUnknownService)
            XCTAssertFalse(error.isForbidden)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testActionsPostTheAction() async throws {
        let transport = FakeTransport()
        transport.responses["/instance/v1/zones/fr-par-1/servers/1/action"] = (202, #"{"task": {}}"#)
        try await ScalewayAPI(key: key, transport: transport).act(zone: .frPar1, serverID: "1", action: .poweroff)
        let request = transport.requests.first!
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(String(data: request.httpBody!, encoding: .utf8), #"{"action":"poweroff"}"#)
    }

    func testCostsReadMoneyWhoseUnitsMayBeAString() async throws {
        let transport = FakeTransport()
        transport.responses["/billing/v2beta1/consumptions"] = (200, """
            {"consumptions": [
              {"value": {"currency_code": "EUR", "units": "12", "nanos": 500000000}, "category_name": "Compute",
               "product_name": "Instances", "project_name": "webshop", "project_id": "p1"},
              {"value": {"currency_code": "EUR", "units": 3, "nanos": 0}, "category_name": "Storage",
               "product_name": "Block", "project_name": "", "project_id": "p2"}],
             "total_discount_untaxed_value": -1.5}
            """)
        let costs = try await ScalewayAPI(key: key, transport: transport).costs(period: "2026-11")
        XCTAssertEqual(costs.items.map(\.amount), [12.5, 3])
        XCTAssertEqual(costs.items.map(\.project), ["webshop", "p2"])
        XCTAssertEqual(costs.discount, 1.5)
        XCTAssertEqual(total(costs), 14)
        let query = transport.queries(for: "/billing/v2beta1/consumptions").first!
        XCTAssertEqual(query["organization_id"], "org-1")
        XCTAssertEqual(query["billing_period"], "2026-11")
    }

    func testInvoicesAreTheNewestOfTheKeysOrganization() async throws {
        let transport = FakeTransport()
        transport.responses["/billing/v2beta1/invoices"] = (200, """
            {"invoices": [{"id": "i1", "number": 1234, "billing_period": "2026-10-01T00:00:00Z",
              "issued_date": "2026-11-01T09:00:00.123456Z", "state": "paid",
              "total_taxed": {"currency_code": "EUR", "units": "145", "nanos": 500000000}}], "total_count": 1}
            """)
        let invoices = try await ScalewayAPI(key: key, transport: transport).invoices()
        XCTAssertEqual(invoices, [Invoice(id: "i1", number: "1234", period: "2026-10", issued: parseScalewayDate("2026-11-01T09:00:00Z"),
                                          total: 145.5, currency: "EUR", state: "paid")])
        let query = transport.queries(for: "/billing/v2beta1/invoices").first!
        XCTAssertEqual(query["organization_id"], "org-1")
        XCTAssertEqual(query["order_by"], "issued_date_desc")
    }

    func testAnInvoiceDownloadsAsAPDF() async throws {
        let transport = FakeTransport()
        let pdf = Data("%PDF-1.4 test".utf8)
        transport.responses["/billing/v2beta1/invoices/i1/download"] = (200,
            #"{"name": "invoice-1234", "content_type": "application/pdf", "content": "\#(pdf.base64EncodedString())"}"#)
        let file = try await ScalewayAPI(key: key, transport: transport).invoicePDF(id: "i1")
        XCTAssertEqual(file.name, "invoice-1234.pdf")
        XCTAssertEqual(file.data, pdf)
        XCTAssertEqual(transport.queries(for: "/billing/v2beta1/invoices/i1/download").first?["file_type"], "pdf")
    }

    func testPricesComeFromTheProductCatalog() async throws {
        let transport = FakeTransport()
        transport.responses["/product-catalog/v2alpha1/public-catalog/products"] = (200, """
            {"products": [
              {"product": "DEV1-S", "price": {"retail_price": {"currency_code": "EUR", "units": 0, "nanos": 8976000}},
               "unit_of_measure": {"unit": "hour", "size": 1}},
              {"product": "POP2-32C-128G", "price": {"retail_price": {"currency_code": "EUR", "units": 1, "nanos": 180000000}},
               "unit_of_measure": {"unit": "hour", "size": 1}},
              {"product": "ARM64-128GB", "price": {"retail_price": {"currency_code": "EUR", "units": 0, "nanos": 0}},
               "unit_of_measure": {"unit": "hour", "size": 1}}
            ], "total_count": 3}
            """)
        let prices = try await ScalewayAPI(key: key, transport: transport).hourlyPrices(zone: .frPar1)
        XCTAssertEqual(prices.keys.sorted(), ["DEV1-S", "POP2-32C-128G"])
        XCTAssertEqual(prices["DEV1-S"]!, 0.008976, accuracy: 1e-9)
        XCTAssertEqual(prices["POP2-32C-128G"]!, 1.18, accuracy: 1e-9)
        let query = transport.queries(for: "/product-catalog/v2alpha1/public-catalog/products").first!
        XCTAssertEqual(query["product_types"], "instance")
        XCTAssertEqual(query["zone"], "fr-par-1")
    }

    func testServerlessTakesTheProjectFromTheNamespace() async throws {
        let transport = FakeTransport()
        transport.responses["/containers/v1/regions/fr-par/namespaces"] = (200,
            #"{"namespaces": [{"id": "ns-c", "project_id": "p-c"}]}"#)
        transport.responses["/containers/v1/regions/fr-par/containers"] = (200, """
            {"containers": [{"id": "c1", "name": "api", "status": "ready", "namespace_id": "ns-c",
              "min_scale": 0, "max_scale": 5, "public_endpoint": "api.example"}]}
            """)
        transport.responses["/functions/v1beta1/regions/fr-par/namespaces"] = (200,
            #"{"namespaces": [{"id": "ns-f", "project_id": "p-f"}]}"#)
        transport.responses["/functions/v1beta1/regions/fr-par/functions"] = (200, """
            {"functions": [{"id": "f1", "name": "hook", "status": "ready", "namespace_id": "ns-f",
              "min_scale": 0, "max_scale": 1, "domain_name": "hook.example"}]}
            """)
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] = (200, """
            {"job_definitions": [{"id": "j1", "name": "worker", "project_id": "p-j",
              "cron_schedule": {"schedule": "*/15 * * * *", "timezone": "Europe/Amsterdam"}}]}
            """)
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-runs"] = (200,
            #"{"job_runs": [{"id": "r1", "job_definition_id": "j1", "state": "succeeded"}]}"#)
        let apps = try await ScalewayAPI(key: key, transport: transport).listServerless(region: .frPar)
        XCTAssertEqual(apps.map(\.projectID), ["p-c", "p-f", "p-j"])
        XCTAssertEqual(apps.map(\.kind), [.container, .function, .job])
        XCTAssertEqual(apps.map(\.endpoint), ["api.example", "hook.example", ""])
        // A job's status is its last run's.
        XCTAssertEqual(apps[2].status, "succeeded")
        XCTAssertEqual(apps[2].schedule, "*/15 * * * * (Europe/Amsterdam)")
        let runs = transport.queries(for: "/serverless-jobs/v1alpha1/regions/fr-par/job-runs").first
        XCTAssertEqual(runs?["job_definition_id"], "j1")
        XCTAssertEqual(runs?["order_by"], "created_at_desc")
        XCTAssertEqual(runs?["page_size"], "1")
        XCTAssertEqual(transport.queries(for: "/functions/v1beta1/regions/fr-par/functions").first?["namespace_id"], "ns-f")
    }

    func testServerlessIsListedForTheKeysOrganization() async throws {
        let transport = FakeTransport()
        for path in ["/containers/v1/regions/fr-par/namespaces", "/functions/v1beta1/regions/fr-par/namespaces"] {
            transport.responses[path] = (200, #"{"namespaces": []}"#)
        }
        transport.responses["/containers/v1/regions/fr-par/containers"] = (200, #"{"containers": []}"#)
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] = (200, #"{"job_definitions": []}"#)
        _ = try await ScalewayAPI(key: key, transport: transport).listServerless(region: .frPar)
        for path in ["/containers/v1/regions/fr-par/namespaces", "/containers/v1/regions/fr-par/containers",
                     "/functions/v1beta1/regions/fr-par/namespaces", "/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] {
            XCTAssertEqual(transport.queries(for: path).first?["organization_id"], "org-1", path)
        }
    }

    func testAKeyThatMaySeeOnlyContainersStillListsThem() async throws {
        let transport = FakeTransport()
        transport.responses["/containers/v1/regions/fr-par/namespaces"] = (200,
            #"{"namespaces": [{"id": "ns-c", "project_id": "p-c"}]}"#)
        transport.responses["/containers/v1/regions/fr-par/containers"] = (200,
            #"{"containers": [{"id": "c1", "name": "api", "status": "ready", "namespace_id": "ns-c"}]}"#)
        transport.responses["/functions/v1beta1/regions/fr-par/namespaces"] = (403, #"{"message": "insufficient permissions"}"#)
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] = (403, #"{"message": "insufficient permissions"}"#)
        let apps = try await ScalewayAPI(key: key, transport: transport).listServerless(region: .frPar)
        XCTAssertEqual(apps.map(\.id), ["c1"])
    }

    func testARegionWithoutJobsStillListsContainers() async throws {
        let transport = FakeTransport()
        transport.responses["/containers/v1/regions/fr-par/namespaces"] = (200,
            #"{"namespaces": [{"id": "ns-c", "project_id": "p-c"}]}"#)
        transport.responses["/containers/v1/regions/fr-par/containers"] = (200,
            #"{"containers": [{"id": "c1", "name": "api", "status": "ready", "namespace_id": "ns-c"}]}"#)
        transport.responses["/functions/v1beta1/regions/fr-par/namespaces"] = (200, #"{"namespaces": []}"#)
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] = (501, #"{"message": "unknown service"}"#)
        let apps = try await ScalewayAPI(key: key, transport: transport).listServerless(region: .frPar)
        XCTAssertEqual(apps.map(\.id), ["c1"])
    }

    func testAKeyThatMaySeeNoneIsForbidden() async {
        let transport = FakeTransport()
        for path in ["/containers/v1/regions/fr-par/namespaces", "/containers/v1/regions/fr-par/containers",
                     "/functions/v1beta1/regions/fr-par/namespaces", "/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] {
            transport.responses[path] = (403, #"{"message": "insufficient permissions"}"#)
        }
        do {
            _ = try await ScalewayAPI(key: key, transport: transport).listServerless(region: .frPar)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual((error as? APIError)?.isForbidden, true)
        }
    }

    func testLogsQueryEveryDataSourceByResourceIDNewestFirst() async throws {
        let transport = FakeTransport()
        transport.responses["/cockpit/v1/regions/fr-par/data-sources"] = (200, """
            {"data_sources": [{"url": "https://a.logs.cockpit.fr-par.scw.cloud"},
                              {"url": "https://b.logs.cockpit.fr-par.scw.cloud"}]}
            """)
        // Both data sources answer on the same path; the fake does not tell hosts apart.
        transport.responses["/loki/api/v1/query_range"] = (200, """
            {"data": {"result": [{"values": [["1700000000000000000", "a"], ["1700000002000000000", "c"]]},
                                 {"values": [["1700000001000000000", "b"]]}]}}
            """)
        let result = try await ScalewayAPI(key: key, transport: transport)
            .logs(target: CockpitTarget(projectID: "p", region: .frPar, resourceID: "r1"),
                  from: Date(timeIntervalSince1970: 1_699_996_400), to: Date(timeIntervalSince1970: 1_700_000_000), levels: [])
        XCTAssertEqual(result.sources, 2)
        XCTAssertEqual(result.lines.prefix(3).map(\.line), ["c", "c", "b"])
        XCTAssertEqual(result.lines.first?.time, Date(timeIntervalSince1970: 1_700_000_002))
        let query = transport.queries(for: "/loki/api/v1/query_range").first!
        XCTAssertEqual(query["query"], #"{resource_id="r1"}"#)
        XCTAssertEqual(query["start"], "1699996400000000000")
        XCTAssertEqual(query["end"], "1700000000000000000")
        XCTAssertEqual(transport.queries(for: "/cockpit/v1/regions/fr-par/data-sources").first?["project_id"], "p")
    }

    func testLogLevelsComeFromTheStreamOrTheLineAndNarrowTheQuery() async throws {
        let transport = FakeTransport()
        transport.responses["/cockpit/v1/regions/fr-par/data-sources"] = (200,
            #"{"data_sources": [{"url": "https://a.logs.cockpit.fr-par.scw.cloud"}]}"#)
        transport.responses["/loki/api/v1/query_range"] = (200, """
            {"data": {"result": [{"stream": {"resource_id": "r1", "detected_level": "warn"}, "values": [["1700000002000000000", "slow"]]},
                                 {"stream": {"resource_id": "r1"}, "values": [["1700000001000000000", "level=error msg=boom"]]}]}}
            """)
        let result = try await ScalewayAPI(key: key, transport: transport)
            .logs(target: CockpitTarget(projectID: "p", region: .frPar, resourceID: "r1"),
                  from: Date().addingTimeInterval(-3600), to: Date(), levels: [.warning])
        XCTAssertEqual(result.lines.map(\.level), [.warning, .error])
        XCTAssertEqual(transport.queries(for: "/loki/api/v1/query_range").first?["query"],
                       #"{resource_id="r1"} |~ `(?i)\b(warning|warn)\b`"#)
    }

    func testJobRunsAreListedStartedAndStopped() async throws {
        let transport = FakeTransport()
        let path = "/serverless-jobs/v1alpha1/regions/fr-par"
        transport.responses["\(path)/job-runs"] = (200, """
            {"job_runs": [{"id": "r2", "state": "failed", "created_at": "2026-11-28T02:00:00Z",
                           "started_at": "2026-11-28T02:00:04Z", "terminated_at": "2026-11-28T02:00:35Z",
                           "exit_code": 1, "error_message": "timeout", "job_definition_id": "j1", "cpu_limit": 1000}],
             "total_count": 1}
            """)
        transport.responses["\(path)/job-definitions/j1/start"] = (200, #"{"id": "r3", "state": "queued"}"#)
        transport.responses["\(path)/job-runs/r2/stop"] = (200, #"{"id": "r2", "state": "interrupting"}"#)
        let api = ScalewayAPI(key: key, transport: transport)

        let runs = try await api.jobRuns(region: .frPar, jobID: "j1")
        XCTAssertEqual(runs.map(\.state), ["failed"])
        XCTAssertEqual(runs[0].exitCode, 1)
        XCTAssertEqual(runs[0].error, "timeout")
        XCTAssertEqual(runs[0].duration(), 31)
        XCTAssertFalse(runs[0].isActive)
        XCTAssertTrue(runs[0].details.contains { $0.label == "CPU limit" })
        XCTAssertEqual(runs[0].cpuLimit, 1000)
        let query = transport.queries(for: "\(path)/job-runs").first!
        XCTAssertEqual(query["job_definition_id"], "j1")
        XCTAssertEqual(query["order_by"], "created_at_desc")

        try await api.startJob(region: .frPar, jobID: "j1")
        try await api.stopJobRun(region: .frPar, id: "r2")
        let posts = transport.requests.filter { $0.httpMethod == "POST" }.map(\.url!.path)
        XCTAssertEqual(posts, ["\(path)/job-definitions/j1/start", "\(path)/job-runs/r2/stop"])
    }

    func testFunctionCronsAndCallsDoNotSendTheKeyToTheFunction() async throws {
        let transport = FakeTransport()
        transport.responses["/functions/v1beta1/regions/fr-par/crons"] = (200,
            #"{"crons": [{"id": "c1", "name": "morning", "schedule": "0 6 * * *", "status": "ready", "function_id": "f1"}]}"#)
        transport.responses["/hello"] = (201, "created")
        let api = ScalewayAPI(key: key, transport: transport)
        let crons = try await api.functionCrons(region: .frPar, functionID: "f1")
        XCTAssertEqual(crons, [FunctionCron(name: "morning", schedule: "0 6 * * *", status: "ready")])
        XCTAssertEqual(transport.queries(for: "/functions/v1beta1/regions/fr-par/crons").first?["function_id"], "f1")

        let response = try await api.call(endpoint: "fn-1.functions.fnc.fr-par.scw.cloud/hello")
        XCTAssertEqual(response.status, 201)
        XCTAssertEqual(response.body, "created")
        let request = transport.requests.last!
        XCTAssertEqual(request.url?.absoluteString, "https://fn-1.functions.fnc.fr-par.scw.cloud/hello")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Auth-Token"))
    }

    func testActivityComesFromAuditTrailWithNames() async throws {
        let transport = FakeTransport()
        transport.responses["/audit-trail/v1alpha1/regions/nl-ams/events"] = (200, """
            {"events": [{"id": "e1", "recorded_at": "2026-11-30T08:00:00Z", "principal": {"id": "u1"},
                         "method_name": "ServerAction", "request_body": {"action": "poweroff"}, "status_code": 200,
                         "source_ip": "84.21.40.17"},
                        {"id": "e2", "recorded_at": "2026-11-29T08:00:00Z", "principal": {"id": "a1"},
                         "method_name": "UpdateServer", "status_code": 403},
                        {"id": "e3", "recorded_at": "2026-11-28T08:00:00Z", "principal": {"id": "x1"},
                         "method_name": "DeleteServer", "status_code": 200}]}
            """)
        transport.responses["/iam/v1alpha1/users/u1"] = (200, #"{"id": "u1", "email": "alex@example.com"}"#)
        transport.responses["/iam/v1alpha1/applications/a1"] = (200, #"{"id": "a1", "name": "terraform"}"#)
        let events = try await ScalewayAPI(key: key, transport: transport).events(region: .nlAms, resourceID: "s1")
        XCTAssertEqual(events.map(\.action), ["Server action: poweroff", "Update server", "Delete server"])
        XCTAssertEqual(events.map(\.who), ["alex@example.com", "terraform", "x1"])
        XCTAssertEqual(events.map(\.denied), [false, true, false])
        let query = transport.queries(for: "/audit-trail/v1alpha1/regions/nl-ams/events").first!
        XCTAssertEqual(query["resource_id"], "s1")
        XCTAssertEqual(query["organization_id"], "org-1")
        XCTAssertNotNil(query["recorded_after"])
    }

    func testDatabaseBackups() async throws {
        let transport = FakeTransport()
        transport.responses["/rdb/v1/regions/fr-par/backups"] = (200, """
            {"database_backups": [{"id": "b1", "name": "auto", "database_name": "orders", "status": "ready",
              "size": 1200000000, "created_at": "2026-11-30T01:00:00Z", "expires_at": "2026-12-07T01:00:00Z"}]}
            """)
        let backups = try await ScalewayAPI(key: key, transport: transport).databaseBackups(region: .frPar, instanceID: "db1")
        XCTAssertEqual(backups, [DatabaseBackup(name: "auto", database: "orders", status: "ready",
                                                created: parseScalewayDate("2026-11-30T01:00:00Z"),
                                                expires: parseScalewayDate("2026-12-07T01:00:00Z"), size: 1_200_000_000)])
        let query = transport.queries(for: "/rdb/v1/regions/fr-par/backups").first!
        XCTAssertEqual(query["instance_id"], "db1")
        XCTAssertEqual(query["order_by"], "created_at_desc")
    }

    func testStatusPageIncidentsAndTheRegionsTheyAffect() async throws {
        let transport = FakeTransport()
        transport.responses["/api/v2/incidents/unresolved.json"] = (200, """
            {"incidents": [{"name": "[Serverless Containers] - [nl-ams] - a few 5xx", "status": "monitoring",
                            "shortlink": "https://stspg.io/x", "components": [{"name": "nl-ams-1"}, {"name": "Serverless Container"}]},
                           {"name": "[GENERATIVE API] model downtime", "status": "investigating", "components": [{"name": "Generative API"}]}]}
            """)
        let incidents = try await StatusPage(transport: transport).incidents()
        XCTAssertEqual(incidents.map(\.url), ["https://stspg.io/x", "https://status.scaleway.com"])
        XCTAssertTrue(incidents[0].affects([.nlAms]))
        XCTAssertFalse(incidents[0].affects([.frPar]))
        XCTAssertFalse(incidents[1].affects([.frPar, .nlAms]))
        XCTAssertNil(transport.requests.first?.value(forHTTPHeaderField: "X-Auth-Token"))
    }

    func testServerlessAppsShowTheirKeyFieldsAndError() async throws {
        let transport = FakeTransport()
        let path = "/containers/v1/regions/fr-par"
        transport.responses["\(path)/namespaces"] = (200, #"{"namespaces": [{"id": "n1", "project_id": "p1"}]}"#)
        transport.responses["/functions/v1beta1/regions/fr-par/namespaces"] = (200, #"{"namespaces": []}"#)
        transport.responses["/serverless-jobs/v1alpha1/regions/fr-par/job-definitions"] = (200, #"{"job_definitions": []}"#)
        transport.responses["\(path)/containers"] = (200, """
            {"containers": [{"id": "c1", "name": "api", "status": "error", "namespace_id": "n1",
                             "error_message": "image not found", "sandbox": "v2", "registry_image": "rg/api:1", "cpu_limit": 1000}]}
            """)
        let apps = try await ScalewayAPI(key: key, transport: transport).listServerless(region: .frPar)
        let app = apps.first { $0.kind == .container }!
        XCTAssertEqual(app.error, "image not found")
        XCTAssertEqual(app.details.filter(\.key).map(\.label), ["Registry image", "CPU limit"])
    }

    func testAFailingCockpitSourceIsLeftOutAndAFailedGatewayRetried() async throws {
        /// Two data sources: "bad" always fails, "good" fails once with 502.
        final class Sources: HTTPTransport, @unchecked Sendable {
            var goodCalls = 0
            func send(_ request: URLRequest) async throws -> (Data, Int) {
                let url = request.url!
                if url.path.hasSuffix("/data-sources") {
                    return (Data(#"{"data_sources": [{"url": "https://bad.cockpit"}, {"url": "https://good.cockpit"}]}"#.utf8), 200)
                }
                if url.host == "bad.cockpit" { return (Data("<html>oops</html>".utf8), 500) }
                goodCalls += 1
                if goodCalls == 1 { return (Data("<html>bad gateway</html>".utf8), 502) }
                return (Data(#"{"status": "success", "data": ["requests_total"]}"#.utf8), 200)
            }
        }
        let transport = Sources()
        let names = try await ScalewayAPI(key: key, transport: transport)
            .metricNames(target: CockpitTarget(projectID: "p", region: .frPar, resourceID: "r1"), from: Date().addingTimeInterval(-3600), to: Date())
        XCTAssertEqual(names.names, ["requests_total"])
        XCTAssertEqual(transport.goodCalls, 2)
        // Actions are never repeated: they may have happened.
        XCTAssertTrue(ScalewayAPI.retried(502, method: "GET"))
        XCTAssertFalse(ScalewayAPI.retried(502, method: "POST"))
        XCTAssertTrue(ScalewayAPI.retried(429, method: "POST"))
    }

    func testAFailedAnswerKeepsScalewaysMessageAndRawResponse() async throws {
        let transport = FakeTransport()
        transport.responses["/instance/v1/zones/fr-par-1/servers/s1/action"] = (400, """
            {"message": "Validation Error", "type": "invalid_arguments",
             "details": [{"argument_name": "action", "reason": "constraint", "help_message": "action must be one of poweron, poweroff"}]}
            """)
        do {
            try await ScalewayAPI(key: key, transport: transport).act(zone: .frPar1, serverID: "s1", action: .poweron)
            XCTFail("expected an error")
        } catch let error as APIError {
            XCTAssertEqual(error.message, "Validation Error action must be one of poweron, poweroff")
            let response = try XCTUnwrap(error.response)
            XCTAssertEqual(response.method, "POST")
            XCTAssertEqual(response.url, "https://api.scaleway.com/instance/v1/zones/fr-par-1/servers/s1/action")
            XCTAssertEqual(response.status, 400)
            XCTAssertTrue(response.body.contains("invalid_arguments"))
            XCTAssertFalse(response.body.contains("secret"))
            XCTAssertTrue(response.readableBody.contains("\n"))
            XCTAssertEqual(Problem(error).response, response)
        }
    }

    func testFailedAnswersAreSaidAsScalewaySaysThem() {
        func message(_ status: Int, _ body: String) -> String { APIError.message(status: status, body: Data(body.utf8)) }
        XCTAssertEqual(message(403, #"{"message": "insufficient permissions"}"#), "insufficient permissions")
        XCTAssertEqual(message(400, #"{"message": "Validation Error", "details": [{"argument_name": "page_size", "reason": "constraint"}]}"#),
                       "Validation Error page_size: constraint")
        XCTAssertEqual(message(502, "upstream connect error or disconnect/reset before headers\nreset reason: overflow"),
                       "HTTP 502: upstream connect error or disconnect/reset before headers")
        XCTAssertEqual(message(502, "<html><body>Bad Gateway</body></html>"), "Scaleway did not answer (HTTP 502). Try again in a moment.")
        XCTAssertEqual(message(404, ""), "HTTP 404")
    }

    func testAllCockpitSourcesFailingIsSaidPlainly() async throws {
        let transport = FakeTransport()
        transport.responses["/cockpit/v1/regions/fr-par/data-sources"] = (200, #"{"data_sources": [{"url": "https://a.cockpit"}]}"#)
        transport.responses["/loki/api/v1/query_range"] = (500, "<html>oops</html>")
        do {
            _ = try await ScalewayAPI(key: key, transport: transport)
                .logs(target: CockpitTarget(projectID: "p", region: .frPar, resourceID: "r1"), from: Date().addingTimeInterval(-3600), to: Date(), levels: [])
            XCTFail("expected an error")
        } catch let error as APIError {
            XCTAssertEqual(error.message, "Scaleway did not answer (HTTP 500). Try again in a moment.")
        }
    }

    func testJobLogsAreFoundByJobDefinition() async throws {
        let transport = FakeTransport()
        transport.responses["/cockpit/v1/regions/fr-par/data-sources"] = (200,
            #"{"data_sources": [{"url": "https://a.logs.cockpit.fr-par.scw.cloud"}]}"#)
        transport.responses["/loki/api/v1/query_range"] = (200, #"{"data": {"result": []}}"#)
        let job = ServerlessApp(id: "j1", name: "worker", kind: .job, status: "succeeded", region: .frPar,
                                projectID: "p", endpoint: "", minScale: 0, maxScale: 0)
        _ = try await ScalewayAPI(key: key, transport: transport)
            .logs(target: job.cockpitTarget, from: Date().addingTimeInterval(-3600), to: Date(), levels: [])
        XCTAssertEqual(transport.queries(for: "/loki/api/v1/query_range").first?["query"], #"{job_definition_id="j1"}"#)
    }

    func testMetricsAreFoundByResourceIDAndQueriedThroughPrometheus() async throws {
        let transport = FakeTransport()
        transport.responses["/cockpit/v1/regions/fr-par/data-sources"] = (200,
            #"{"data_sources": [{"url": "https://m.metrics.cockpit.fr-par.scw.cloud"}]}"#)
        transport.responses["/prometheus/api/v1/label/__name__/values"] = (200,
            #"{"status": "success", "data": ["requests_total", "cpu_usage_ratio"]}"#)
        transport.responses["/prometheus/api/v1/query_range"] = (200, """
            {"status": "success", "data": {"resultType": "matrix",
              "result": [{"metric": {"resource_instance": "app-b"}, "values": [[1700000000, "0.25"], [1700000060.5, "0.5"]]},
                         {"metric": {"resource_instance": "app-a"}, "values": [[1700000000, "1"]]}]}}
            """)
        let api = ScalewayAPI(key: key, transport: transport)
        let target = CockpitTarget(projectID: "p", region: .frPar, resourceID: "r1")

        let to = Date(timeIntervalSince1970: 1_700_003_600), from = Date(timeIntervalSince1970: 1_700_000_000)
        let names = try await api.metricNames(target: target, from: from, to: to)
        XCTAssertEqual(names.names, ["cpu_usage_ratio", "requests_total"])
        XCTAssertEqual(transport.queries(for: "/prometheus/api/v1/label/__name__/values").first?["match[]"], #"{resource_id="r1"}"#)
        XCTAssertEqual(transport.queries(for: "/cockpit/v1/regions/fr-par/data-sources").first?["types"], "metrics")

        let series = try await api.metric("requests_total", target: target, from: from, to: to)
        XCTAssertEqual(series.map(\.instance), ["app-a", "app-b"])
        XCTAssertEqual(series[1].points.map(\.value), [0.25, 0.5])
        XCTAssertEqual(series[1].points.last?.time, Date(timeIntervalSince1970: 1_700_000_060.5))
        let query = transport.queries(for: "/prometheus/api/v1/query_range").first!
        XCTAssertEqual(query["query"], #"sum by (resource_instance) (rate(requests_total{resource_id="r1"}[5m]))"#)
        XCTAssertEqual(query["step"], "36")
        XCTAssertEqual(query["start"], "1700000000")
        XCTAssertEqual(query["end"], "1700003600")
    }

    func testListsFollowPagesUntilAShortOne() async throws {
        final class Paged: HTTPTransport, @unchecked Sendable {
            var pages: [String] = []
            func send(_ request: URLRequest) async throws -> (Data, Int) {
                let page = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
                    .queryItems!.first { $0.name == "page" }!.value!
                pages.append(page)
                let count = page == "1" ? 100 : 3
                let servers = (0..<count).map { #"{"id": "\#(page)-\#($0)", "name": "s", "state": "running", "commercial_type": "DEV1-S", "zone": "fr-par-1", "project": "p"}"# }
                return (Data(#"{"servers": [\#(servers.joined(separator: ","))]}"#.utf8), 200)
            }
        }
        let transport = Paged()
        let servers = try await ScalewayAPI(key: key, transport: transport).listServers(zone: .frPar1)
        XCTAssertEqual(servers.count, 103)
        XCTAssertEqual(transport.pages, ["1", "2"])
    }
}
