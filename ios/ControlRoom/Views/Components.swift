import ControlRoomKit
import SwiftUI
import UIKit

struct StateDot: View {
    var state: ServerState

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
    }

    private var color: Color {
        switch state {
        case .running: .green
        case .starting, .stopping: .orange
        case .locked: .red
        default: .gray
        }
    }
}

/// A warning about one key, shown above a list.
struct ProblemBanner: View {
    var text: String
    /// Scaleway's raw answer, shown on a double tap.
    var response: APIResponse?
    @State private var showing = false

    init(text: String, response: APIResponse? = nil) {
        self.text = text
        self.response = response
    }

    init(_ problem: Problem) {
        self.init(text: problem.text, response: problem.response)
    }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.footnote)
            .foregroundStyle(.orange)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { showing = response != nil }
            .accessibilityAction(named: "Show Scaleway's answer") { showing = response != nil }
            .sheet(isPresented: $showing) {
                if let response { ResponseView(response: response) }
            }
    }
}

/// Scaleway's raw answer to a request that failed: the request, the status
/// and the body, to read or copy.
struct ResponseView: View {
    @Environment(\.dismiss) private var dismiss
    var response: APIResponse

    private var all: String { "\(response.method) \(response.url)\nHTTP \(response.status)\n\n\(response.body)" }

    var body: some View {
        NavigationStack {
            List {
                Section("Request") {
                    Text("\(response.method) \(response.url)").font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                }
                Section("Status") { Text("HTTP \(response.status)") }
                Section("Body") {
                    Text(response.body.isEmpty ? "Empty" : response.readableBody)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(response.body.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Scaleway's answer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) { Button("Copy") { UIPasteboard.general.string = all } }
            }
        }
    }
}

/// Scaleway's open incidents in the regions of what the keys see; each opens
/// its page on the status site.
struct IncidentBanners: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ForEach(model.incidents, id: \.self) { incident in
            Link(destination: URL(string: incident.url) ?? StatusPage.page) {
                Label("Scaleway: \(incident.name) (\(incident.status))", systemImage: "exclamationmark.octagon")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        }
    }
}

/// A block of shell commands with a Copy button. On a Mac with the same Apple
/// account, the copied text can be pasted straight into Terminal.
struct CommandBlock: View {
    var title: String
    var command: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button(copied ? "Copied" : "Copy") {
                    UIPasteboard.general.string = command
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                }
                .font(.footnote.weight(.semibold))
            }
            Text(command)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }
}

/// The period of a logs or metrics screen: a preset from 15 minutes to 30
/// days, or (the calendar segment) dates of one's own.
struct PeriodPicker: View {
    @Binding var period: Period

    var body: some View {
        Picker("Period", selection: Binding(get: { period.minutes }, set: { period.select($0) })) {
            ForEach(Period.presets, id: \.minutes) { Text($0.label).tag($0.minutes) }
            Image(systemName: "calendar").accessibilityLabel("Custom").tag(Period.custom)
        }
        .pickerStyle(.segmented)
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
        if period.isCustom {
            DatePicker("From", selection: $period.from, in: ...period.to)
            DatePicker("To", selection: $period.to, in: period.from...max(period.from, Date()))
        }
    }
}

/// Every field of an item's list entry, collapsed: what Scaleway says about it
/// beyond the summary above.
struct AllFieldsSection: View {
    var details: [Detail]
    @State private var expanded = false

    var body: some View {
        if !details.isEmpty {
            Section {
                DisclosureGroup("All fields (\(details.count))", isExpanded: $expanded) {
                    ForEach(details, id: \.self) { DetailRow(detail: $0) }
                }
            }
        }
    }
}

struct DetailRow: View {
    var detail: Detail

    var body: some View {
        LabeledContent(detail.label) {
            Text(detail.value).textSelection(.enabled).multilineTextAlignment(.trailing)
        }
    }
}

/// What to tell the user when Cockpit refuses or fails.
func cockpitFailure(_ error: Error) -> String {
    if let error = error as? APIError, error.isForbidden {
        return "This key may not read Cockpit. Give its application the ObservabilityReadOnly permission set."
    }
    return error.localizedDescription
}

/// Shown in place of a Pro feature: what it is, and the way to get it.
struct ProGate: View {
    var text: String
    @State private var showPro = false

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "star.circle").font(.system(size: 44)).foregroundStyle(.tint)
            Text(text).multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Get Pro") { showPro = true }
                .buttonStyle(.borderedProminent)
        }
        .padding()
        .sheet(isPresented: $showPro) { ProView() }
    }
}
