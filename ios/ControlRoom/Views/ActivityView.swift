import ControlRoomKit
import SwiftUI

/// What was done to a resource in the last 30 days, from Audit Trail: who
/// started, stopped, deployed or changed it.
struct ActivityView: View {
    @Environment(AppModel.self) private var model
    @Environment(ProStore.self) private var pro
    var kind: LogKind
    var id: String
    @State private var events: [AuditEvent]?
    @State private var failure: Problem?

    var body: some View {
        Group {
            if !pro.isPro(keys: model.keys) {
                ProGate(text: "Activity from Audit Trail is part of Pro.")
            } else if model.auditResource(kind, id) == nil {
                ContentUnavailableView("This resource is no longer listed.", systemImage: "clock.arrow.circlepath")
            } else {
                List {
                    if let failure { ProblemBanner(failure) }
                    if let events {
                        ForEach(events, id: \.self) { event in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(event.action).font(.headline)
                                    if event.denied { Text("denied").font(.footnote).foregroundStyle(.red) }
                                }
                                Text(([event.time.formatted(date: .abbreviated, time: .shortened), event.who] + [event.sourceIP])
                                    .filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        if events.isEmpty {
                            Text("Nothing in the last 30 days. Audit Trail records changes made through Scaleway's API and console, for the products it covers.")
                                .foregroundStyle(.secondary)
                        }
                    } else if failure == nil {
                        ProgressView()
                    }
                }
                .refreshable { await load() }
            }
        }
        .navigationTitle("Activity")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func load() async {
        guard let (region, keyIDs) = model.auditResource(kind, id) else { return }
        let resourceID = id
        do {
            events = try await model.withKeys(keyIDs) { try await $0.events(region: region, resourceID: resourceID) }
            failure = nil
        } catch let error as APIError where error.isForbidden {
            failure = Problem(error, text: "This key may not read Audit Trail. Give its application the AuditTrailReadOnly permission set, at organization level.")
        } catch {
            if error is CancellationError { return }
            failure = Problem(error)
        }
    }
}

/// A Managed Database's latest backups.
struct DatabaseBackupsSection: View {
    @Environment(AppModel.self) private var model
    var region: Region
    var instanceID: String
    var keyIDs: [String]
    @State private var backups: [DatabaseBackup]?
    @State private var failure: Problem?

    var body: some View {
        Section("Backups") {
            if let failure { ProblemBanner(failure) }
            if let backups {
                ForEach(backups, id: \.self) { backup in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(backup.created?.formatted(date: .abbreviated, time: .shortened) ?? backup.name)
                        Text(details(backup)).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if backups.isEmpty { Text("No backups.").foregroundStyle(.secondary) }
            } else if failure == nil {
                ProgressView()
            }
        }
        .task {
            let (region, instanceID) = (region, instanceID)
            do {
                backups = try await model.withKeys(keyIDs) { try await $0.databaseBackups(region: region, instanceID: instanceID) }
            } catch {
                if error is CancellationError { return }
                failure = Problem(error)
            }
        }
    }

    /// "orders · ready · 1.2 GB · until 7 Dec".
    private func details(_ backup: DatabaseBackup) -> String {
        var parts = [backup.database, backup.status].filter { !$0.isEmpty }
        if let size = backup.size { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .decimal)) }
        if let expires = backup.expires { parts.append("until " + expires.formatted(.dateTime.day().month())) }
        return parts.joined(separator: " · ")
    }
}
