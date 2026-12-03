import ControlRoomKit
import SwiftUI

/// A job's latest runs and a button to start one. Keeps checking while a run
/// is not finished.
struct JobRunsSection: View {
    @Environment(AppModel.self) private var model
    var listed: Listed<ServerlessApp>
    @State private var runs: [JobRun]?
    @State private var failure: Problem?
    @State private var confirming = false
    @State private var starting = false
    @State private var reloads = 0

    var body: some View {
        let job = listed.item
        Section {
            Button {
                confirming = true
            } label: {
                HStack {
                    Text("Run now")
                    if starting { Spacer(); ProgressView() }
                }
            }
            .disabled(starting)
        }
        .confirmationDialog("Start a run of \(job.name)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Run") { start() }
        } message: {
            Text("It runs the job's command once, and is billed as any run.")
        }
        Section("Runs") {
            if let failure { ProblemBanner(failure) }
            if let summary = runs.flatMap(runSummary) { Text(summary).foregroundStyle(.secondary) }
            if let runs {
                ForEach(runs) { run in
                    NavigationLink(value: Destination.jobRun(job: job.id, run: run.id)) { JobRunRow(run: run) }
                }
                if runs.isEmpty { Text("This job has not run yet.").foregroundStyle(.secondary) }
            } else if failure == nil {
                ProgressView()
            }
        }
        .task(id: reloads) {
            while !Task.isCancelled {
                await load()
                guard runs?.contains(where: \.isActive) == true else { break }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func load() async {
        let job = listed.item
        do {
            let runs = try await model.withKeys(listed.keyIDs) { try await $0.jobRuns(region: job.region, jobID: job.id) }
            model.remember(runs)
            self.runs = runs
            failure = nil
        } catch {
            if error is CancellationError { return }
            failure = Problem(error)
        }
    }

    private func start() {
        let job = listed.item
        starting = true
        Task {
            defer { starting = false }
            do {
                try await model.withKeys(listed.keyIDs) { try await $0.startJob(region: job.region, jobID: job.id) }
                reloads += 1
            } catch {
                if error is CancellationError { return }
                failure = Problem(error)
            }
        }
    }
}

/// When a run started, how it ended and how long it took.
struct JobRunRow: View {
    var run: JobRun

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(run.color).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text((run.started ?? run.created ?? Date()).formatted(date: .abbreviated, time: .shortened))
                Text(run.summary).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

extension JobRun {
    /// "succeeded · 4 min 12 s", "failed · exit code 1 · 31 s".
    var summary: String {
        var parts = [state]
        if let exitCode, exitCode != 0 { parts.append("exit code \(exitCode)") }
        if let duration = duration() { parts.append(formatDuration(duration)) }
        return parts.joined(separator: " · ")
    }

    var color: Color {
        if isActive { return .orange }
        return state == "succeeded" ? .green : .red
    }
}

/// One run, as the console's run information shows it, with its logs and
/// metrics, and Stop while it is going.
struct JobRunView: View {
    @Environment(AppModel.self) private var model
    var jobID: String
    var runID: String
    @State private var run: JobRun?
    @State private var failure: Problem?
    @State private var confirmingStop = false
    @State private var stopping = false

    private var listed: Listed<ServerlessApp>? { model.serverless.first { $0.id == jobID } }

    var body: some View {
        Group {
            if let listed {
                list(listed)
            } else {
                ContentUnavailableView("This job is no longer listed.", systemImage: "bolt")
            }
        }
        .navigationTitle("Run")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func list(_ listed: Listed<ServerlessApp>) -> some View {
        List {
            if let failure { ProblemBanner(failure) }
            if let run {
                Section {
                    LabeledContent("State") {
                        HStack { Circle().fill(run.color).frame(width: 10, height: 10); Text(run.state) }
                    }
                    if let started = run.started {
                        LabeledContent("Started", value: started.formatted(date: .abbreviated, time: .standard))
                    }
                    if let terminated = run.terminated {
                        LabeledContent("Ended", value: terminated.formatted(date: .abbreviated, time: .standard))
                    }
                    if let duration = run.duration() { LabeledContent("Duration", value: formatDuration(duration)) }
                    if let exitCode = run.exitCode { LabeledContent("Exit code", value: String(exitCode)) }
                    if !run.error.isEmpty {
                        LabeledContent("Error") { Text(run.error).textSelection(.enabled).multilineTextAlignment(.trailing) }
                    }
                    if let attempts = run.attempts { LabeledContent("Attempts", value: String(attempts)) }
                    if let cpu = run.cpuLimit { LabeledContent("mVCPU", value: String(cpu)) }
                    if let memory = run.memoryLimit { LabeledContent("Memory", value: "\(memory) MB") }
                    if !run.command.isEmpty {
                        LabeledContent("Command") {
                            Text(run.command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    LabeledContent("ID") { Text(run.id).textSelection(.enabled) }
                }
                Section {
                    NavigationLink("Metrics", value: Destination.metrics(.jobRun, ControlRoomKit.runID(job: jobID, run: runID)))
                    NavigationLink("Logs", value: Destination.logs(.jobRun, ControlRoomKit.runID(job: jobID, run: runID)))
                }
                if run.isActive {
                    Section {
                        Button(role: .destructive) { confirmingStop = true } label: {
                            HStack {
                                Text("Stop")
                                if stopping { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(stopping)
                    }
                }
                if !run.environment.isEmpty {
                    Section("Environment variables") {
                        ForEach(run.environment, id: \.name) { variable in
                            LabeledContent(variable.name) {
                                Text(variable.value).textSelection(.enabled).multilineTextAlignment(.trailing)
                            }
                        }
                    }
                }
                AllFieldsSection(details: run.details)
            } else if failure == nil {
                ProgressView()
            }
        }
        .refreshable { await load(listed) }
        .task {
            while !Task.isCancelled {
                await load(listed)
                guard run?.isActive == true else { break }
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .confirmationDialog("Stop this run?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { stop(listed) }
        }
    }

    private func load(_ listed: Listed<ServerlessApp>) async {
        let job = listed.item
        let runID = self.runID
        do {
            let run = try await model.withKeys(listed.keyIDs) { try await $0.jobRun(region: job.region, id: runID) }
            model.remember([run])
            self.run = run
            failure = nil
        } catch {
            if error is CancellationError { return }
            failure = Problem(error)
        }
    }

    private func stop(_ listed: Listed<ServerlessApp>) {
        let job = listed.item
        let runID = self.runID
        stopping = true
        Task {
            defer { stopping = false }
            do {
                try await model.withKeys(listed.keyIDs) { try await $0.stopJobRun(region: job.region, id: runID) }
                await load(listed)
            } catch {
                if error is CancellationError { return }
                failure = Problem(error)
            }
        }
    }
}

/// A function's schedules, and a button that calls its endpoint and shows
/// the answer: Scaleway keeps no history of a function's calls.
struct FunctionRunSection: View {
    @Environment(AppModel.self) private var model
    var listed: Listed<ServerlessApp>
    @State private var crons: [FunctionCron] = []
    @State private var response: EndpointResponse?
    @State private var failure: Problem?
    @State private var confirming = false
    @State private var calling = false

    var body: some View {
        let function = listed.item
        if !crons.isEmpty {
            Section("Schedules") {
                ForEach(crons, id: \.self) { cron in
                    LabeledContent(cron.name.isEmpty ? "Schedule" : cron.name, value: cron.schedule)
                }
            }
        }
        Section {
            if !function.endpoint.isEmpty {
                Button {
                    confirming = true
                } label: {
                    HStack {
                        Text("Run now")
                        if calling { Spacer(); ProgressView() }
                    }
                }
                .disabled(calling)
            }
            if let failure { ProblemBanner(failure) }
            if let response {
                LabeledContent("Answer", value: "HTTP \(response.status) in \(Int((response.seconds * 1000).rounded())) ms")
                if !response.body.isEmpty {
                    Text(response.body).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                }
            }
        } footer: {
            Text("Run now sends a GET request to the endpoint, as a browser would. A private function answers 401 or 403.")
        }
        .confirmationDialog("Call \(function.name)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Call") { call() }
        } message: {
            Text("The app sends a GET request to \(function.endpoint).")
        }
        .task {
            crons = (try? await model.withKeys(listed.keyIDs) {
                try await $0.functionCrons(region: function.region, functionID: function.id)
            }) ?? []
        }
    }

    private func call() {
        let endpoint = listed.item.endpoint
        let keyIDs = listed.keyIDs
        calling = true
        Task {
            defer { calling = false }
            do {
                // Through a key's client, so the demo answers for its own functions.
                response = try await model.withKeys(keyIDs) { try await $0.call(endpoint: endpoint) }
                failure = nil
            } catch {
                if error is CancellationError { return }
                failure = Problem(error)
            }
        }
    }
}
