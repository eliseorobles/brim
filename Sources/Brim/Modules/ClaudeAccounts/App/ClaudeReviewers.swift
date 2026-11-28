// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import Foundation

/// The code reviewers' off switch, from the glance-review skill
/// (~/.claude/skills/glance-review). A big change gets one adversarial
/// review from a Codex model, the reviewers taking turns, and one of them can
/// be switched off when its credits run out: the others then take every
/// change. glance.mjs owns the switch. `models --json` lists the reviewers and
/// which are off, `off <name> --note <why>` and `on <name>` flip one, and its
/// file (models-off.json in the glance home) holds for every repo, project
/// wrapper and Claude account on the Mac.
///
/// Brim only runs those commands, so the file keeps one reader and one
/// writer, and a reviewer glance.mjs adds shows up here without a change to
/// Brim. A Mac without the skill shows nothing.
enum ClaudeReviewers {
    struct Reviewer: Equatable, Decodable, Identifiable {
        /// glance.mjs's name for it ("astra"), the one `on` and `off` take.
        let name: String
        /// The Codex model it runs ("gpt-6.2-astra").
        let model: String
        let on: Bool
        /// When it was switched off (ISO 8601) and why, while it is off.
        let since: String?
        let note: String?

        var id: String { name }
        /// "Astra".
        var title: String { name.prefix(1).uppercased() + name.dropFirst() }
    }

    /// What a run of glance.mjs found.
    enum Reading: Equatable {
        /// No glance.mjs on this Mac: the card stays hidden.
        case notInstalled
        case reviewers([Reviewer])
        /// The run failed; the message is glance.mjs's own, or Brim's when
        /// it could not start one.
        case failed(String)
    }

    /// The note `off` records, so the switch says later where it was flipped.
    static let offNote = "switched off in Brim"
    /// `models`, `on` and `off` only read and write a small file.
    static let timeout: TimeInterval = 15
    static let maxOutputBytes = 64 << 10

    struct Paths: Equatable {
        let script: String
        /// glance.mjs's home: GLANCE_HOME, else
        /// ~/Library/Application Support/glance-review (glance.mjs's `home()`).
        /// It holds models-off.json.
        let glanceHome: String

        var skillFolder: String { (script as NSString).deletingLastPathComponent }

        init(home: String, environment: [String: String]) {
            script = home + "/.claude/skills/glance-review/glance.mjs"
            if let custom = environment["GLANCE_HOME"], !custom.isEmpty {
                glanceHome = custom
            } else {
                glanceHome = home + "/Library/Application Support/glance-review"
            }
        }
    }

    // MARK: Commands

    static func listArguments(script: String) -> [String] {
        [script, "models", "--json"]
    }

    static func switchArguments(script: String, name: String, on: Bool) -> [String] {
        on ? [script, "on", name, "--json"] : [script, "off", name, "--note", offNote, "--json"]
    }

    /// Where `node` is looked for, in order: Homebrew's and /usr/local's
    /// folders (an app opened from the Finder has neither on its PATH), the
    /// version managers' folders, then the PATH.
    static func nodeFolders(path: String?, toolFolders: [String]) -> [String] {
        let fromPath = (path ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
        var seen = Set<String>()
        return (["/opt/homebrew/bin", "/usr/local/bin"] + toolFolders + fromPath).filter { seen.insert($0).inserted }
    }

    static func node(in folders: [String], isExecutable: (String) -> Bool) -> String? {
        folders.lazy.map { $0 + "/node" }.first(where: isExecutable)
    }

    /// The app's environment with node's folder first on the PATH.
    /// GLANCE_HOME passes through, so the run and the watch use one home.
    static func environment(node: String, base: [String: String]) -> [String: String] {
        var environment = base
        let folder = (node as NSString).deletingLastPathComponent
        environment["PATH"] = [folder, base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
        return environment
    }

    /// Runs glance.mjs once, bounded, with no terminal input.
    static func run(node: String, arguments: [String], environment: [String: String]) -> Reading {
        let result = BoundedProcessRunner.run(node, arguments, timeout: timeout, maxOutputBytes: maxOutputBytes,
                                              environment: environment, input: FileHandle.nullDevice)
        return reading(status: result.status, output: result.output, timedOut: result.timedOut)
    }

    /// glance.mjs prints the reviewers as one JSON array on stdout and its
    /// errors on stderr; the runner hands both back as one stream.
    static func reading(status: Int32, output: Data, timedOut: Bool) -> Reading {
        let text = String(decoding: output, as: UTF8.self)
        if timedOut { return .failed("glance.mjs did not answer within \(Int(timeout)) seconds.") }
        guard status == 0 else {
            let message = text.split(whereSeparator: \.isNewline).map(String.init).last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            return .failed(message.map { String($0.prefix(300)) } ?? "glance.mjs stopped (exit \(status)).")
        }
        // The array is the last line it prints.
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("[") else { continue }
            if let reviewers = try? JSONDecoder().decode([Reviewer].self, from: Data(trimmed.utf8)), !reviewers.isEmpty {
                return .reviewers(reviewers)
            }
        }
        return .failed("glance.mjs gave no reviewer list.")
    }

    // MARK: Words

    /// "Nov 28, 10:42" for the time glance.mjs recorded, the text itself when
    /// it does not read as one.
    static func sinceText(_ iso: String, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        guard let date = parser.date(from: iso) ?? plain.date(from: iso) else { return iso }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.setLocalizedDateFormatFromTemplate("MMMd jj:mm")
        return formatter.string(from: date)
    }

    /// Whether every reviewer is off (reviews then go to a Claude agent).
    static func allOff(_ reviewers: [Reviewer]) -> Bool {
        !reviewers.isEmpty && reviewers.allSatisfy { !$0.on }
    }
}

/// Keeps the reviewers' switches current on events, never a timer (code
/// rule 1). glance.mjs writes models-off.json to a temporary file and renames
/// it in, so every flip, from Brim or from a terminal, changes the glance
/// home's entries: a kqueue watch on them (FolderEntriesWatch) fires, and one
/// `models --json` run reads the switch again. Appends to the ledger and
/// report writes in reports/ do not change those entries. A second watch on
/// the skill's folder catches the skill being installed, updated or removed.
/// Both keep working while their folder does not exist yet. Every run of
/// glance.mjs happens on the watcher's own queue, off the main thread.
final class ClaudeReviewersWatcher {
    private let queue = DispatchQueue(label: "brim.claude-reviewers", qos: .utility)
    private let paths: ClaudeReviewers.Paths
    private let environment: [String: String]
    private let toolFolders: [String]
    private let deliver: (ClaudeReviewers.Reading) -> Void
    /// Confined to `queue`.
    private var watches: [FolderEntriesWatch] = []

    init(paths: ClaudeReviewers.Paths, environment: [String: String], toolFolders: [String],
         deliver: @escaping (ClaudeReviewers.Reading) -> Void) {
        self.paths = paths
        self.environment = environment
        self.toolFolders = toolFolders
        self.deliver = deliver
    }

    func start() {
        queue.async { [self] in
            guard watches.isEmpty else { return }
            watches = [paths.glanceHome, paths.skillFolder].map { folder in
                FolderEntriesWatch(path: folder, queue: queue) { [weak self] in self?.read() }
            }
            for watch in watches { watch.start() }
            read()
        }
    }

    func stop() {
        queue.async { [self] in
            for watch in watches { watch.cancel() }
            watches = []
        }
    }

    /// Flips one reviewer; `done` gets what glance.mjs said, on `queue`.
    func set(_ name: String, on: Bool, done: @escaping (ClaudeReviewers.Reading) -> Void) {
        queue.async { [self] in
            done(run(ClaudeReviewers.switchArguments(script: paths.script, name: name, on: on)))
        }
    }

    /// On `queue`.
    private func read() {
        deliver(run(ClaudeReviewers.listArguments(script: paths.script)))
    }

    /// On `queue`.
    private func run(_ arguments: [String]) -> ClaudeReviewers.Reading {
        guard FileManager.default.isReadableFile(atPath: paths.script) else { return .notInstalled }
        let folders = ClaudeReviewers.nodeFolders(path: environment["PATH"], toolFolders: toolFolders)
        guard let node = ClaudeReviewers.node(in: folders, isExecutable: FileManager.default.isExecutableFile(atPath:)) else {
            return .failed("Brim can't find Node.js, which glance.mjs needs. Install it with Homebrew (brew install node).")
        }
        return ClaudeReviewers.run(node: node, arguments: arguments,
                                   environment: ClaudeReviewers.environment(node: node, base: environment))
    }
}
