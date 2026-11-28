//
//  ProgramResumeInfoView.swift
//  Tecolot
//
//  Read-only inspection view for active OSC 7577 records ("Show Program Resume Info...")
//  and management sheet for ResumeTrustStore rules.
//

import SwiftUI
import TecolotSessionDirectory
import TecolotSessionHost

struct ProgramResumeInfoView: View {
    let snapshot: ProgramResumeSnapshot
    let unavailableNote: String?
    let remoteDestination: String?
    let trustStore: ResumeTrustStore
    let onClear: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Program Resume (OSC 7577)")
                    .font(.headline)
                Spacer()
                Text(statusLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let unavailableNote {
                Text(unavailableNote)
                    .foregroundStyle(.secondary)
            } else if let record = snapshot.effectiveRecord {
                GroupBox("Active Resume Command") {
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("Command") {
                            Text(record.displayCommand)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        if let cwd = record.cwd {
                            LabeledContent("Directory") {
                                Text("\(cwd) (\(record.cwdSource.rawValue))")
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                        if let pid = snapshot.effectivePID {
                            LabeledContent("Owner PID") {
                                Text("\(pid)")
                                    .monospacedDigit()
                            }
                        }
                        LabeledContent("Reported") {
                            Text(record.reportedAt, format: .dateTime)
                        }
                        LabeledContent("Trust Status") {
                            if let rule = trustStore.matchingRule(for: record, remoteDestination: remoteDestination) {
                                Text("Trusted (\(rule.scope.displayName))")
                                    .foregroundStyle(.green)
                            } else if ResumeTrustStore.isDenylisted(record.argv.first ?? "") {
                                Text("Ask only (shell/interpreter)")
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Ask before resuming")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("No program has registered an OSC 7577 resume command in this pane.")
                    .foregroundStyle(.secondary)
            }

            if snapshot.entries.count > 1 {
                GroupBox("Tracked Process Hierarchy (\(snapshot.entries.count))") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(snapshot.entries, id: \.pid) { entry in
                            HStack {
                                Text("PID \(entry.pid) (depth \(entry.depth))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(entry.record.displayCommand)
                                    .font(.system(.caption, design: .monospaced))
                                    .lineLimit(1)
                                Spacer()
                                if entry.isInherited {
                                    Text("inherited")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            HStack {
                if snapshot.effectiveRecord != nil {
                    Button("Clear Record", role: .destructive, action: onClear)
                }
                Spacer()
                Button("Done", action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 480)
    }

    private var statusLabel: String {
        if !snapshot.isArmed {
            return "Inactive"
        }
        return "Armed (shell PID \(snapshot.shellPID))"
    }
}

struct ManageTrustedResumeProgramsView: View {
    let trustStore: ResumeTrustStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Trusted Resume Programs")
                .font(.headline)
            Text("Programs listed here resume automatically when Tecolot restores a session in \"Resume trusted programs automatically\" mode. A bare name matches only bare commands on PATH; an absolute path matches that exact path.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if trustStore.rules.isEmpty {
                ContentUnavailableView(
                    "No Trusted Programs",
                    systemImage: "arrow.clockwise.circle",
                    description: Text("Choose \"Always Resume\" on a pane banner to trust a program.")
                )
                .frame(height: 180)
            } else {
                List(trustStore.rules) { rule in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.value)
                                .font(.system(.body, design: .monospaced))
                            Text("\(rule.matchKind == .bareExecutableName ? "Bare name" : "Exact path") · \(rule.scope.displayName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove", role: .destructive) {
                            trustStore.remove(id: rule.id)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .frame(height: 220)
            }

            HStack {
                if !trustStore.rules.isEmpty {
                    Button("Remove All", role: .destructive) {
                        trustStore.removeAll()
                    }
                }
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 460)
    }
}
