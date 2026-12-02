import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Scaleway's public status page (a Statuspage): its open incidents. Not
/// Scaleway's API, so no key goes with the request.
public struct StatusPage: Sendable {
    static let url = URL(string: "https://status.scaleway.com/api/v2/incidents/unresolved.json")!
    /// Where the app sends people for the details.
    public static let page = URL(string: "https://status.scaleway.com")!
    let transport: HTTPTransport

    public init(transport: HTTPTransport = URLSessionTransport()) {
        self.transport = transport
    }

    public func incidents() async throws -> [Incident] {
        let (data, status) = try await transport.send(URLRequest(url: Self.url))
        guard (200..<300).contains(status) else { throw APIError(status: status, message: "HTTP \(status)") }
        let response = try JSONDecoder().decode([String: JSONValue].self, from: data)
        return (response["incidents"]?.array ?? []).compactMap(\.object).map { item in
            Incident(name: item["name"]?.string ?? "", status: item["status"]?.string ?? "",
                     url: item["shortlink"]?.string ?? Self.page.absoluteString,
                     components: (item["components"]?.array ?? []).compactMap { $0.object?["name"]?.string })
        }
    }
}
