//
//  ResumeTrustStore.swift
//  Tecolot
//
//  Stores user trust rules for OSC 7577 program resume in resume-trust.json.
//  A trusted program runs with the arguments that it reported. Same-user
//  processes inside the PTY already hold user rights, and OSC7577_TOKEN
//  blocks untrusted output streams.
//

import Foundation
import Observation
import TecolotSessionDirectory

nonisolated struct ResumeTrustRule: Identifiable, Codable, Hashable, Sendable {
    enum MatchKind: String, Codable, Hashable, Sendable {
        /// Matches ONLY when `argv[0]` is a bare command name (contains no `/`).
        /// Never matches an absolute path like `/tmp/x/nvim`.
        case bareExecutableName
        /// Matches ONLY when `argv[0]` equals this exact absolute path.
        case absolutePath
    }

    enum Scope: Codable, Hashable, Sendable {
        case localOnly
        case remoteHost(String)

        var displayName: String {
            switch self {
            case .localOnly:
                return "This Mac"
            case .remoteHost(let host):
                return host
            }
        }
    }

    var id: UUID
    var matchKind: MatchKind
    var value: String
    var scope: Scope
    var addedAt: Date

    init(
        id: UUID = UUID(),
        matchKind: MatchKind,
        value: String,
        scope: Scope,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.matchKind = matchKind
        self.value = value
        self.scope = scope
        self.addedAt = addedAt
    }

    func matches(record: ProgramResumeRecord, remoteDestination: String?) -> Bool {
        guard let first = record.argv.first, !first.isEmpty else {
            return false
        }
        switch scope {
        case .localOnly:
            guard remoteDestination == nil else { return false }
        case .remoteHost(let destination):
            guard remoteDestination == destination else { return false }
        }
        switch matchKind {
        case .bareExecutableName:
            // Strict bare-name match: `/tmp/x/nvim` MUST NOT match a `nvim` rule.
            return record.isBareExecutable && first == value
        case .absolutePath:
            return !record.isBareExecutable && first == value
        }
    }
}

nonisolated struct ResumeTrustDocument: Codable, Hashable, Sendable {
    var version = ResumeTrustMigrator.version
    var rules: [ResumeTrustRule] = []
}

nonisolated struct ResumeTrustMigrator: VersionedDocumentMigrator {
    static let version = 1
    let currentVersion = ResumeTrustMigrator.version

    func sourceVersion(in data: Data) throws -> Int {
        try PersistenceVersionProbe.optionalVersion(in: data) ?? 0
    }

    func decode(_ data: Data, from sourceVersion: Int) throws -> ResumeTrustDocument {
        switch sourceVersion {
        case 1:
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(ResumeTrustDocument.self, from: data)
        default:
            throw VersionedPersistenceError.invalidDocument("Unsupported resume-trust schema.")
        }
    }

    func validate(_ document: ResumeTrustDocument) throws {}

    func encodeCurrent(_ document: ResumeTrustDocument) throws -> Data {
        var copy = document
        copy.version = currentVersion
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(copy)
    }
}

@Observable
@MainActor
final class ResumeTrustStore {
    static let shared = ResumeTrustStore(
        fileURL: RestoreStore.applicationSupport.appendingPathComponent("resume-trust.json"),
        persists: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    )

    /// Shells, wrappers, and interpreters blocked from one-click "Always Resume"
    /// and bare-name auto-trust rules.
    nonisolated static let denylistedExecutables: Set<String> = [
        // Shells
        "sh", "bash", "zsh", "dash", "fish", "nu", "elvish", "tcsh", "csh", "ksh",
        // Wrappers and launchers
        "env", "sudo", "su", "doas", "xargs", "osascript", "open", "eval", "exec",
        // Interpreters and script/fetch runners
        "python", "python2", "python3", "node", "deno", "bun",
        "perl", "ruby", "php", "lua", "awk", "gawk", "sed", "curl", "wget"
    ]

    nonisolated static func isDenylisted(_ argv0: String) -> Bool {
        guard !argv0.isEmpty else { return true }
        let base = URL(fileURLWithPath: argv0).lastPathComponent.lowercased()
        if denylistedExecutables.contains(base) {
            return true
        }
        // Catch versioned interpreters like python3.12 or perl5.34.
        for prefix in ["python", "perl", "ruby", "php", "lua"] where base.hasPrefix(prefix) {
            let suffix = base.dropFirst(prefix.count)
            if !suffix.isEmpty, suffix.allSatisfy({ $0.isNumber || $0 == "." }) {
                return true
            }
        }
        return false
    }

    private(set) var rules: [ResumeTrustRule] = []
    private let fileURL: URL
    private let persists: Bool
    private let saveQueue = DispatchQueue(label: "tecolot.resume-trust.save", qos: .utility)

    init(fileURL: URL, persists: Bool = true) {
        self.fileURL = fileURL
        self.persists = persists
        if persists {
            load()
        }
    }

    func isTrusted(_ record: ProgramResumeRecord, remoteDestination: String?) -> Bool {
        guard let first = record.argv.first, !first.isEmpty else {
            return false
        }
        if record.isBareExecutable && Self.isDenylisted(first) {
            return false
        }
        return rules.contains { $0.matches(record: record, remoteDestination: remoteDestination) }
    }

    func matchingRule(for record: ProgramResumeRecord, remoteDestination: String?) -> ResumeTrustRule? {
        rules.first { $0.matches(record: record, remoteDestination: remoteDestination) }
    }

    /// Adds a trust rule for `record` unless `argv[0]` is denylisted.
    @discardableResult
    func trust(record: ProgramResumeRecord, remoteDestination: String?) -> Bool {
        guard let first = record.argv.first, !first.isEmpty, !Self.isDenylisted(first) else {
            return false
        }
        let kind: ResumeTrustRule.MatchKind = record.isBareExecutable ? .bareExecutableName : .absolutePath
        let scope: ResumeTrustRule.Scope = remoteDestination.map { .remoteHost($0) } ?? .localOnly
        if rules.contains(where: { $0.matchKind == kind && $0.value == first && $0.scope == scope }) {
            return true
        }
        rules.append(ResumeTrustRule(matchKind: kind, value: first, scope: scope))
        save()
        return true
    }

    func remove(id: UUID) {
        rules.removeAll { $0.id == id }
        save()
    }

    func removeAll() {
        rules.removeAll()
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else {
            return
        }
        let migrator = ResumeTrustMigrator()
        guard let version = try? migrator.sourceVersion(in: data),
              let doc = try? migrator.decode(data, from: version) else {
            return
        }
        rules = doc.rules
    }

    private func save() {
        guard persists else { return }
        let url = fileURL
        let doc = ResumeTrustDocument(rules: rules)
        saveQueue.async {
            do {
                try DurableStateDirectory.makePrivateDirectory(url.deletingLastPathComponent())
                let data = try ResumeTrustMigrator().encodeCurrent(doc)
                try DurableStateDirectory.writePrivate(data, to: url)
            } catch {
                // Keep the updated rules in memory if the disk write fails.
            }
        }
    }
}
