import Foundation

/// A resource as the app lists it, with the keys that can see it. Two keys
/// for the same organization see the same resources; each is shown once.
public struct Listed<Item: Identifiable & Hashable & Sendable>: Identifiable, Hashable, Sendable where Item.ID == String {
    public var item: Item
    public var keyIDs: [String]
    public var id: String { item.id }

    public init(item: Item, keyIDs: [String]) {
        self.item = item
        self.keyIDs = keyIDs
    }
}

public func mergeByID<Item>(_ results: [(keyID: String, items: [Item])]) -> [Listed<Item>] {
    var order: [String] = []
    var byID: [String: Listed<Item>] = [:]
    for (keyID, items) in results {
        for item in items {
            if byID[item.id] != nil {
                byID[item.id]!.keyIDs.append(keyID)
            } else {
                byID[item.id] = Listed(item: item, keyIDs: [keyID])
                order.append(item.id)
            }
        }
    }
    return order.map { byID[$0]! }
}

/// What is costing money comes first, then by name.
public func sortServers(_ list: [Listed<Server>]) -> [Listed<Server>] {
    let rank: [ServerState: Int] = [.running: 0, .starting: 1, .stopping: 2, .locked: 3, .unknown: 4,
                                    .stoppedInPlace: 5, .stopped: 6]
    return list.sorted {
        let (a, b) = (rank[$0.item.state]!, rank[$1.item.state]!)
        return a != b ? a < b : $0.item.name.localizedStandardCompare($1.item.name) == .orderedAscending
    }
}

public enum StateFilter: String, CaseIterable, Sendable {
    case all, running, stopped
}

public func filterServers(_ list: [Listed<Server>], query: String, state: StateFilter) -> [Listed<Server>] {
    let q = query.trimmingCharacters(in: .whitespaces).lowercased()
    return list.filter { listed in
        let server = listed.item
        if state == .running && server.state.isStopped { return false }
        if state == .stopped && !server.state.isStopped { return false }
        if q.isEmpty { return true }
        return server.name.lowercased().contains(q) || server.tags.contains { $0.lowercased().contains(q) }
    }
}

/// Billing is per organization, so several keys for one organization must
/// not count its costs more than once.
public func uniqueOrganizations(_ keys: [APIKey]) -> [APIKey] {
    var seen = Set<String>()
    return keys.filter { seen.insert($0.organizationID).inserted }
}

/// Totals per category or project, largest first.
public func sum(_ items: [Consumption], by field: KeyPath<Consumption, String>) -> [(name: String, amount: Double)] {
    var totals: [String: Double] = [:]
    for item in items { totals[item[keyPath: field], default: 0] += item.amount }
    return totals.map { (name: $0.key, amount: $0.value) }.sorted { $0.amount > $1.amount }
}

public func total(_ costs: MonthlyCosts) -> Double {
    costs.items.reduce(0) { $0 + $1.amount } - costs.discount
}

private let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}()

/// YYYY-MM of this month and the months before it, newest first.
public func recentPeriods(now: Date, count: Int) -> [String] {
    let start = utc.date(from: utc.dateComponents([.year, .month], from: now))!
    return (0..<count).map { i in
        let date = utc.date(byAdding: .month, value: -i, to: start)!
        let parts = utc.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year!, parts.month!)
    }
}

/// "November 2026" for "2026-11".
public func formatPeriod(_ period: String) -> String {
    let parts = period.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 2, let date = utc.date(from: DateComponents(year: parts[0], month: parts[1])) else { return period }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_GB")
    formatter.timeZone = utc.timeZone
    formatter.dateFormat = "MMMM yyyy"
    return formatter.string(from: date)
}

public func formatMoney(_ amount: Double, currency: String = "EUR") -> String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .currency
    formatter.locale = Locale(identifier: "en_IE")
    formatter.currencyCode = currency
    formatter.maximumFractionDigits = amount != 0 && abs(amount) < 0.1 ? 4 : 2
    return formatter.string(from: NSNumber(value: amount)) ?? "\(amount)"
}

// MARK: Instance logs and metrics

/// Scaleway's dates, such as "2026-11-20T09:12:34.567890+00:00". The
/// fraction is dropped: the system parser does not take six digits everywhere.
public func parseScalewayDate(_ text: String) -> Date? {
    let whole = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    return ISO8601DateFormatter().date(from: whole)
}

/// Why an instance may have nothing in Cockpit for a period.
public enum InstanceQuiet: Equatable, Sendable {
    /// Stopped or stopping: it sends nothing now, but may have before.
    case stopped
    /// Booting: its agent starts with it.
    case starting
    /// Created within the hour: no agent has been set up yet, or only just.
    case new
    /// Running: no agent, or one that sends nothing yet.
    case running
}

public func instanceQuiet(_ server: Server, now: Date = Date()) -> InstanceQuiet {
    switch server.state {
    case .stopped, .stoppedInPlace, .stopping: return .stopped
    case .starting: return .starting
    default:
        if let created = server.created, now.timeIntervalSince(created) < 3600 { return .new }
        return .running
    }
}

// MARK: Metrics

/// Scaleway's `serverless_container_instances_total` counts running
/// instances. It has no samples while the app is scaled to zero.
public func isInstanceCount(_ name: String) -> Bool { name.hasSuffix("instances_total") }

/// Counters only ever go up; what matters is how fast. Cockpit does not say
/// which metrics are counters, so the name tells, except for the instance count.
public func isCounter(_ name: String) -> Bool {
    guard !isInstanceCount(name) else { return false }
    return name.hasSuffix("_total") || name.hasSuffix("_count") || name.hasSuffix("_sum")
}

/// PromQL for one metric of one resource, one series per instance: the rate
/// per second for a counter, the average for anything else. The instance
/// count is one series, 0 where there are no samples (scaled to zero) so the
/// chart does not bridge those gaps. A counter's rate spans at least one
/// `step` (seconds between points), so a long period skips no samples.
public func metricQuery(_ name: String, selector: String, step: Int = 15) -> String {
    let selector = name + selector
    if isInstanceCount(name) { return "sum(\(selector)) or vector(0)" }
    let window = step > 300 ? "\(step)s" : "5m"
    return isCounter(name) ? "sum by (resource_instance) (rate(\(selector)[\(window)]))" : "avg by (resource_instance) (\(selector))"
}

/// Metrics worth a chart: `_info` metrics, and Scaleway's serverless
/// `_status`, carry their meaning in labels and are always 1.
public func isChartable(_ name: String) -> Bool {
    !name.hasSuffix("_info") && !(name.hasPrefix("serverless_") && name.hasSuffix("_status")) && !name.contains(":state_")
}

/// A readable title: "serverless_container_cpu_usage_ratio" → "CPU usage".
/// The value already shows the unit, so "bytes" goes where enough is left.
/// A recording rule ("serverless_job_run:memory_usage_bytes",
/// "…:cpu_usage_seconds_total:rate30s") is titled by its middle part.
public func metricTitle(_ name: String) -> String {
    let parts = name.split(separator: ":")
    let metric = parts.count > 1 ? String(parts[1]) : name
    var words = metric.replacing(#/^serverless_(container|function|job)_/#, with: "").split(separator: "_").map(String.init)
    if words.count > 1, ["total", "ratio"].contains(words.last) { words.removeLast() }
    if words.count > 2, words.last == "bytes" { words.removeLast() }
    let title = words.map { ["cpu", "http"].contains($0) ? $0.uppercased() : $0 }.joined(separator: " ")
    return title.prefix(1).uppercased() + title.dropFirst()
}

/// Instances are named after their deployment; the last part tells them apart.
public func instanceLabel(_ instance: String) -> String {
    instance.split(separator: "-").last.map(String.init) ?? instance
}

/// Fields that hold a line's level: "level=warn", `"severity":"ERROR"`.
private let levelFields: Set = ["level", "lvl", "severity", "loglevel", "log_level"]

/// A log line's level: a `level`, `severity` or `detected_level` label of its
/// stream, else a level field in the line, else the first level word in it,
/// else `.other`. Words are letters, digits and underscores, as `\b` in
/// LogQL sees them.
public func logLevel(of line: String, labels: [String: String] = [:]) -> LogLevel {
    for name in ["level", "severity", "detected_level"] {
        if let value = labels[name], let level = LogLevel(word: value) { return level }
    }
    let words = line.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "_") }.map(String.init)
    for (word, next) in zip(words, words.dropFirst()) where levelFields.contains(word) {
        if let level = LogLevel(word: next) { return level }
    }
    return words.lazy.compactMap { LogLevel(word: $0) }.first ?? .other
}

/// LogQL for a resource's lines. With levels, only lines that contain one of
/// their words, so Loki's line limit goes to those; `logLevel` then decides.
/// "Other" lines contain none, so asking for them narrows nothing.
public func logQuery(selector: String, levels: Set<LogLevel>) -> String {
    guard !levels.isEmpty, !levels.contains(.other) else { return selector }
    let words = LogLevel.allCases.filter(levels.contains).flatMap(\.words)
    return selector + " |~ `(?i)\\b(" + words.joined(separator: "|") + ")\\b`"
}

/// About a hundred points over a period of `seconds`, never closer than 15 seconds.
public func metricStep(seconds: Int) -> Int {
    max(15, seconds / 100)
}

/// The period of a logs or metrics screen: the last `minutes` up to now, or
/// custom dates (`minutes == Period.custom`).
public struct Period: Hashable, Sendable {
    public static let custom = 0
    /// From 15 minutes to 30 days. What a long period shows depends on how
    /// long Cockpit keeps the data.
    public static let presets = [(label: "15m", minutes: 15), (label: "1h", minutes: 60), (label: "24h", minutes: 1440),
                                 (label: "7d", minutes: 10080), (label: "30d", minutes: 43200)]

    public var minutes: Int
    /// The custom dates.
    public var from: Date
    public var to: Date

    public init(minutes: Int = 60, now: Date = Date()) {
        self.minutes = minutes
        from = now.addingTimeInterval(-Double(minutes) * 60)
        to = now
    }

    public init(from: Date, to: Date) {
        minutes = Period.custom
        self.from = from
        self.to = to
    }

    public var isCustom: Bool { minutes == Period.custom }

    /// What to ask Cockpit for: the custom dates, or the last `minutes`.
    public func window(now: Date = Date()) -> (from: Date, to: Date) {
        isCustom ? (from, to) : (now.addingTimeInterval(-Double(minutes) * 60), now)
    }

    /// Beyond a day, a time alone does not say which day.
    public var spansDays: Bool {
        let window = window()
        return window.to.timeIntervalSince(window.from) > 86400
    }

    /// Picks a preset or custom; custom dates start as the period they replace.
    public mutating func select(_ minutes: Int, now: Date = Date()) {
        if minutes == Period.custom && !isCustom { (from, to) = window(now: now) }
        self.minutes = minutes
    }
}

/// A value in the unit its name suggests, per second for counters.
public func formatMetric(_ value: Double, name: String) -> String {
    // A counter is shown as its rate; a recording rule may be a rate already.
    let perSecond = isCounter(name) || name.contains(":rate") ? "/s" : ""
    if value == 0 { return "0" + perSecond }
    if isInstanceCount(name) { return String(format: "%.0f", value) }
    if name.contains("bytes") {
        var amount = value
        var unit = 0
        let units = ["B", "KB", "MB", "GB", "TB"]
        while abs(amount) >= 1000 && unit < units.count - 1 {
            amount /= 1000
            unit += 1
        }
        return String(format: unit == 0 ? "%.0f" : "%.1f", amount) + " " + units[unit] + perSecond
    }
    // Scaleway's serverless CPU "ratio" is a percentage already.
    if name.hasPrefix("serverless_") && name.hasSuffix("cpu_usage_ratio") { return String(format: "%.1f%%", value) }
    if name.hasSuffix("_ratio") { return String(format: "%.1f%%", value * 100) }
    if name.contains("percent") { return String(format: "%.1f%%", value) }
    let digits = abs(value) >= 100 ? 0 : abs(value) >= 1 ? 1 : 3
    return String(format: "%.\(digits)f", value) + perSecond
}

/// An Audit Trail method as people read it: "UpdateContainer" → "Update
/// container"; an instance action says which ("Server action: poweroff").
public func auditAction(_ method: String, body: [String: JSONValue] = [:]) -> String {
    var words: [String] = []
    for character in method {
        if character.isUppercase || words.isEmpty { words.append(String(character)) } else { words[words.count - 1].append(character) }
    }
    let text = words.enumerated().map { $0.offset == 0 ? $0.element : $0.element.lowercased() }.joined(separator: " ")
    if let action = body["action"]?.string { return "\(text): \(action)" }
    return text
}

/// The next time a 5-field cron schedule fires after `after`, in `timeZone`
/// (IANA; UTC when unknown). Supports `*`, lists, ranges and steps; as in
/// Vixie cron, when both day fields are restricted either may match. Nil
/// when it cannot be read or does not fire within a year.
public func nextRun(cron: String, timeZone: String, after: Date) -> Date? {
    let fields = cron.split(separator: " ").map(String.init)
    let ranges = [0...59, 0...23, 1...31, 1...12, 0...7]
    guard fields.count == 5 else { return nil }
    var sets: [Set<Int>] = []
    for (field, range) in zip(fields, ranges) {
        guard let set = cronValues(field, range) else { return nil }
        sets.append(set)
    }
    let (minutes, hours, days, months) = (sets[0], sets[1], sets[2], sets[3])
    let weekdays = Set(sets[4].map { $0 % 7 })  // 7 is Sunday too
    let anyDay = fields[2] == "*", anyWeekday = fields[4] == "*"
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: timeZone) ?? TimeZone(identifier: "UTC")!
    // From the next whole minute, a day at a time until the day matches,
    // then the first matching hour and minute in it.
    var day = calendar.startOfDay(for: after)
    for _ in 0..<366 {
        let parts = calendar.dateComponents([.day, .month, .weekday], from: day)
        let dayMatches = days.contains(parts.day!), weekdayMatches = weekdays.contains(parts.weekday! - 1)
        let matches = anyDay && anyWeekday ? true
            : anyDay ? weekdayMatches : anyWeekday ? dayMatches : dayMatches || weekdayMatches
        if months.contains(parts.month!) && matches {
            for hour in hours.sorted() {
                for minute in minutes.sorted() {
                    if let time = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day), time > after {
                        return time
                    }
                }
            }
        }
        guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
        day = next
    }
    return nil
}

private func cronValues(_ field: String, _ range: ClosedRange<Int>) -> Set<Int>? {
    var values = Set<Int>()
    for part in field.split(separator: ",") {
        let pieces = part.split(separator: "/")
        guard pieces.count <= 2, let step = pieces.count == 2 ? Int(pieces[1]) : 1, step > 0 else { return nil }
        var low = range.lowerBound, high = range.upperBound
        if pieces[0] != "*" {
            let bounds = pieces[0].split(separator: "-").compactMap { Int($0) }
            guard bounds.count == pieces[0].split(separator: "-").count, (1...2).contains(bounds.count) else { return nil }
            low = bounds[0]
            high = bounds.count == 2 ? bounds[1] : (pieces.count == 2 ? range.upperBound : bounds[0])
        }
        guard range.contains(low), range.contains(high), low <= high else { return nil }
        values.formUnion(stride(from: low, through: high, by: step))
    }
    return values
}

/// "18 of 20 succeeded · typically 4 min 12 s": how a job's latest runs went.
public func runSummary(_ runs: [JobRun]) -> String? {
    let finished = runs.filter { !$0.isActive }
    guard !finished.isEmpty else { return nil }
    let succeeded = finished.filter { $0.state == "succeeded" }
    var text = "\(succeeded.count) of \(finished.count) succeeded"
    let durations = succeeded.compactMap { $0.duration() }.sorted()
    if !durations.isEmpty { text += " · typically " + formatDuration(durations[durations.count / 2]) }
    return text
}

/// A run's length: "45 s", "4 min 12 s", "1 h 5 min".
public func formatDuration(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds.rounded()))
    if s < 60 { return "\(s) s" }
    if s < 3600 { return "\(s / 60) min" + (s % 60 > 0 ? " \(s % 60) s" : "") }
    return "\(s / 3600) h" + (s % 3600 / 60 > 0 ? " \(s % 3600 / 60) min" : "")
}

/// Returns what is wrong with an entered key, or nil when it looks right.
public func validateKey(label: String, secretKey: String, organizationID: String) -> String? {
    let uuid = #/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/#
    if label.trimmingCharacters(in: .whitespaces).isEmpty { return "Give the key a name." }
    if (try? uuid.wholeMatch(in: secretKey.trimmingCharacters(in: .whitespaces))) == nil {
        return "The secret key is a UUID, like 1a2b3c4d-…."
    }
    if (try? uuid.wholeMatch(in: organizationID.trimmingCharacters(in: .whitespaces))) == nil {
        return "The organization ID is a UUID, like 1a2b3c4d-…."
    }
    return nil
}

/// The app asks for a rating after a server was started or stopped
/// successfully: the moment it has just been useful. Apple shows the prompt
/// at most three times a year whatever we ask, so a few milestones are enough.
public func shouldAskForReview(successfulActions: Int) -> Bool {
    [3, 20, 60].contains(successfulActions)
}
