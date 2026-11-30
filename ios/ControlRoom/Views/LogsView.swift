import ControlRoomKit
import SwiftUI

struct LogsView: View {
    @Environment(AppModel.self) private var model
    @Environment(ProStore.self) private var pro
    var kind: LogKind
    var id: String
    @State private var minutes = 60
    @State private var from = Date().addingTimeInterval(-3600)
    @State private var to = Date()
    /// Empty: every line.
    @State private var levels: Set<LogLevel> = []
    @State private var result: LogResult?
    @State private var failure: String?
    @State private var loading = false

    private var resource: AppModel.CockpitResource? { model.cockpitResource(kind, id) }
    private var isCustom: Bool { minutes == PeriodPicker.custom }
    private var lines: [LogLine] { (result?.lines ?? []).filter { levels.isEmpty || levels.contains($0.level) } }

    var body: some View {
        Group {
            if !pro.isPro(keys: model.keys) {
                ProGate(text: "Logs from Cockpit are part of Pro.")
            } else if resource == nil {
                ContentUnavailableView("This resource is no longer listed.", systemImage: "doc.text")
            } else {
                list
            }
        }
        .navigationTitle("Logs")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(minutes)-\(isCustom ? "\(from)-\(to)" : "")-\(levels.map(\.rawValue).sorted())-\(resource != nil)") {
            await load()
        }
    }

    private var list: some View {
        List {
            PeriodPicker(minutes: $minutes, custom: true)
            if isCustom {
                DatePicker("From", selection: $from, in: ...to)
                DatePicker("To", selection: $to, in: from...Date())
            }
            levelFilter

            if let failure { ProblemBanner(text: failure) }
            if loading && result == nil { ProgressView() }

            // Beyond a day, the time alone does not say which day.
            let showDay = window.to.timeIntervalSince(window.from) > 86400
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                LogLineRow(line: line, showDay: showDay)
            }

            if result != nil, lines.isEmpty {
                if !levels.isEmpty {
                    Text("No lines at the chosen levels in this period.").foregroundStyle(.secondary)
                } else if let server = resource?.server {
                    InstanceCockpitSetupView(server: server, what: "logs")
                } else {
                    Text(kind == .resource
                         ? "No logs in this period. Scaleway sends this product's logs to Cockpit by itself; some, like Load Balancer access logs, have to be turned on first."
                         : "No logs in this period. Everything the app writes to standard output and standard error shows up here, as Scaleway sends serverless logs to Cockpit by itself.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .refreshable { await load() }
        // Custom dates start as the period they replace.
        .onChange(of: minutes) { old, new in
            guard new == PeriodPicker.custom else { return }
            to = Date()
            from = to.addingTimeInterval(-Double(old) * 60)
        }
    }

    /// One toggle per level; none on shows every line.
    private var levelFilter: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(LogLevel.allCases, id: \.self) { level in
                    Toggle(level.title, isOn: Binding(
                        get: { levels.contains(level) },
                        set: { on in if on { levels.insert(level) } else { levels.remove(level) } }))
                        .toggleStyle(.button)
                        .buttonStyle(.bordered)
                        .tint(level.color)
                }
            }
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
    }

    /// The custom dates, or the last `minutes` up to now.
    private var window: (from: Date, to: Date) {
        isCustom ? (from, to) : (Date().addingTimeInterval(-Double(minutes) * 60), Date())
    }

    private func load() async {
        guard let resource else { return }
        let target = resource.target
        loading = true
        defer { loading = false }
        failure = nil
        let (from, to) = window
        let levels = self.levels
        do {
            result = try await model.withKeys(resource.keyIDs) {
                try await $0.logs(target: target, from: from, to: to, levels: levels)
            }
        } catch {
            failure = cockpitFailure(error)
        }
    }
}

/// A log line with its time, and its level as a coloured bar: most lines say
/// it in words already.
struct LogLineRow: View {
    var line: LogLine
    var showDay = false

    var body: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(line.level == .other ? Color.clear : line.level.color)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 2) {
                Text(line.time, format: showDay ? .dateTime.day().month().hour().minute().second()
                                                : .dateTime.hour().minute().second())
                    .font(.caption).foregroundStyle(.secondary)
                Text(line.line).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(line.level == .other ? "" : line.level.title)
    }
}

extension LogLevel {
    var color: Color {
        switch self {
        case .error: .red
        case .warning: .orange
        case .info: .blue
        case .debug, .other: .secondary
        }
    }
}
