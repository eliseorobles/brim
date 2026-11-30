// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import Foundation

/// One row of "All memory": where a share of "used" goes.
struct MemoryBreakdownRow: Identifiable, Equatable {
    enum Kind: Equatable {
        /// A regular app with every process it is responsible for.
        case app
        /// A Claude Code or Codex CLI session with everything it started.
        case agent(MemoryRules.Agent)
        /// The person's other processes, by executable name.
        case process
        /// Apps and processes each below `smallRowLimit`, together.
        case smaller
        /// Other users' processes (root's daemons, WindowServer).
        case system
        /// Wired memory: the kernel, drivers and GPU.
        case kernel
        /// Tag-storage pages holding memory tags.
        case tags
        /// What no process reports: shared memory, the compressor's RAM,
        /// processes that could not be read.
        case unattributed
    }

    var id: String
    var name: String
    var kind: Kind
    var bytes: UInt64
    /// Processes in the row (0 for the kernel, tags and unattributed rows).
    var processes: Int
}

/// "All memory" (T-58): every byte of "used", so the panel's lists add up.
/// Process sizes are footprints, as Activity Monitor's Memory column, which
/// count a process's compressed pages too; the RAM the compressor itself
/// occupies is in the unattributed row.
enum MemoryBreakdown {
    /// Apps and processes under this size share one row, so the list is
    /// the dozen things that matter, not 500 names.
    static let smallRowLimit: UInt64 = 200 << 20

    struct App: Equatable {
        var pid: pid_t
        var name: String
    }

    /// `owner` is a process's responsible process (an app's helpers and the
    /// shells it opened answer the app's pid). Rows are sorted by size, the
    /// kernel, tags and unattributed rows among them; empty rows are left
    /// out. Nil `parts` (no reading yet) gives the process rows only.
    static func rows(records: [ProcessRecord], apps: [App], uid: uid_t, owner: (pid_t) -> pid_t,
                     parts: MemoryUsedParts?, used: UInt64?) -> [MemoryBreakdownRow] {
        let appNames = Dictionary(apps.map { ($0.pid, $0.name) }, uniquingKeysWith: { first, _ in first })
        let byPID = Dictionary(records.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var rows: [String: MemoryBreakdownRow] = [:]

        func add(_ id: String, _ name: String, _ kind: MemoryBreakdownRow.Kind, _ bytes: UInt64) {
            rows[id, default: MemoryBreakdownRow(id: id, name: name, kind: kind, bytes: 0, processes: 0)].bytes &+= bytes
            rows[id]?.processes += 1
        }

        for record in records {
            if record.restricted {
                // Coalition totals are carried by one member, so each counts once.
                guard let bytes = record.memory.bytes else { continue }
                add("system", "", .system, bytes)
                continue
            }
            guard record.uid == uid, let bytes = record.footprint else { continue }
            if let agent = MemoryRules.agentKind(record)
                ?? MemoryHolders.agentSession(of: record, byPID: byPID).flatMap(MemoryRules.agentKind) {
                add("agent:\(agent.rawValue)", "", .agent(agent), bytes)
            } else {
                let responsible = appNames[record.pid] != nil ? record.pid : owner(record.pid)
                if let name = appNames[responsible] {
                    add("app:\(responsible)", name, .app, bytes)
                } else {
                    add("process:\(record.executableName)", record.executableName, .process, bytes)
                }
            }
        }

        var result: [MemoryBreakdownRow] = []
        var smaller = MemoryBreakdownRow(id: "smaller", name: "", kind: .smaller, bytes: 0, processes: 0)
        for row in rows.values {
            let foldable = row.kind == .app || row.kind == .process
            if foldable, row.bytes < smallRowLimit {
                smaller.bytes &+= row.bytes
                smaller.processes += row.processes
            } else {
                result.append(row)
            }
        }
        result.append(smaller)
        if let parts, let used {
            result.append(MemoryBreakdownRow(id: "kernel", name: "", kind: .kernel, bytes: parts.wired, processes: 0))
            result.append(MemoryBreakdownRow(id: "tags", name: "", kind: .tags, bytes: parts.tagStorage, processes: 0))
            let counted = result.reduce(UInt64(0)) { $0 &+ $1.bytes }
            if used > counted {
                result.append(MemoryBreakdownRow(id: "unattributed", name: "", kind: .unattributed,
                                                 bytes: used - counted, processes: 0))
            }
        }
        return result.filter { $0.bytes > 0 }.sorted { left, right in
            left.bytes != right.bytes ? left.bytes > right.bytes : left.id < right.id
        }
    }
}
