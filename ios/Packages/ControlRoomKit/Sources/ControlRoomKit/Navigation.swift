import Foundation

public enum AppTab: String, Hashable, Sendable {
    case instances, serverless, other, costs, settings
}

/// Which kind of resource a logs or metrics screen is for. A job run's ID
/// is "<job ID>/<run ID>" (`runID(job:run:)`).
public enum LogKind: String, Hashable, Sendable {
    case instance, serverless, resource, jobRun
}

/// The logs and metrics ID of a job run.
public func runID(job: String, run: String) -> String { "\(job)/\(run)" }

/// The job and run of a job run's logs and metrics ID.
public func jobAndRun(_ id: String) -> (job: String, run: String) {
    let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
    return (parts.first ?? "", parts.count > 1 ? parts[1] : "")
}

/// Screens pushed onto a tab's navigation stack.
public enum Destination: Hashable, Sendable {
    case instance(String)
    case serverless(String)
    case resource(String)
    case logs(LogKind, String)
    case metrics(LogKind, String)
    case metric(LogKind, String, name: String)
    /// A run of a serverless job.
    case jobRun(job: String, run: String)
    /// What was done to a resource, from Audit Trail.
    case activity(LogKind, String)
}

/// Where a screenshot route ("/costs", "/instance/demo-1",
/// "/logs?kind=serverless&id=demo-c1", "/jobrun?job=demo-j1&id=demo-run-0") leads: a tab and the screens on it.
/// The Screenshots workflow passes one per launch.
public func screenshotDestination(_ route: String) -> (tab: AppTab, path: [Destination]) {
    let components = URLComponents(string: route)
    let parts = (components?.path ?? route).split(separator: "/").map(String.init)
    let query = Dictionary((components?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                           uniquingKeysWith: { first, _ in first })
    switch parts.first {
    case "instance" where parts.count > 1:
        return (.instances, [.instance(parts[1])])
    case "serverless" where parts.count > 1:
        return (.serverless, [.serverless(parts[1])])
    case "serverless":
        return (.serverless, [])
    case "jobrun":
        let job = query["job"] ?? ""
        return (.serverless, [.serverless(job), .jobRun(job: job, run: query["id"] ?? "")])
    case "resource" where parts.count > 1:
        return (.other, [.resource(parts[1])])
    case "other":
        return (.other, [])
    case "costs":
        return (.costs, [])
    case "settings":
        return (.settings, [])
    case "logs", "metrics", "metric", "activity":
        let id = query["id"] ?? ""
        let kind = LogKind(rawValue: query["kind"] ?? "") ?? .instance
        let screen: [Destination] = switch parts[0] {
        case "logs": [.logs(kind, id)]
        case "metrics": [.metrics(kind, id)]
        case "activity": [.activity(kind, id)]
        default: [.metrics(kind, id), .metric(kind, id, name: query["name"] ?? "")]
        }
        let (job, run) = jobAndRun(id)
        return switch kind {
        case .instance: (.instances, [.instance(id)] + screen)
        case .serverless: (.serverless, [.serverless(id)] + screen)
        case .resource: (.other, [.resource(id)] + screen)
        case .jobRun: (.serverless, [.serverless(job), .jobRun(job: job, run: run)] + screen)
        }
    default:
        return (.instances, [])
    }
}

/// The subscriptions the app sells. AppStore/subscriptions.json configures the
/// same IDs in App Store Connect; scripts/validate_subscriptions.py checks both
/// lists match.
public enum ProProducts {
    public static let yearly = "com.pvd.scwcontrolroom.pro.yearly"
    public static let monthly = "com.pvd.scwcontrolroom.pro.monthly"
    public static let all = [yearly, monthly]

    /// Without Pro, one real key (the demo key does not count).
    public static let freeKeys = 1
}
