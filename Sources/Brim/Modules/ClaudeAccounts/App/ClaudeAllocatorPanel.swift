// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import Foundation
import SwiftUI

/// Keeps Brim's dynamic multi-provider allocator card current on events, never
/// a timer (code rule 1). Every write to `accounts.json`, `cooldowns.json`,
/// `workstation.json`, `antigravity/*.json`, `live/*.json` or `models-off.json`
/// is an atomic rename, which changes its folder's entries and fires one
/// `FolderEntriesWatch` kqueue read off the main thread.
final class ClaudeAllocatorWatcher {
    private let queue = DispatchQueue(label: "brim.claude-allocator", qos: .utility)
    private let home: String
    private let environment: [String: String]
    private let paths: ClaudeAccountsPaths
    private let deliver: (ClaudeAllocationSummary) -> Void
    private var watches: [FolderEntriesWatch] = []

    init(home: String, environment: [String: String], paths: ClaudeAccountsPaths,
         deliver: @escaping (ClaudeAllocationSummary) -> Void) {
        self.home = home
        self.environment = environment
        self.paths = paths
        self.deliver = deliver
    }

    func start() {
        queue.async { [self] in
            guard watches.isEmpty else { return }
            let glanceHome = ClaudeReviewers.Paths(home: home, environment: environment).glanceHome
            let folders = [paths.stateDirectory, paths.antigravityDirectory, paths.liveDirectory, glanceHome]
            watches = folders.map { folder in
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

    func refreshNow() {
        queue.async { [self] in read() }
    }

    private func read() {
        let context = ClaudeHelperContext(
            environment: environment,
            home: home,
            paths: paths,
            now: Date(),
            currentDirectory: home,
            isAlive: ClaudeSessionIndex.processIsAlive
        )
        deliver(ClaudeDynamicAllocator.evaluate(context: context))
    }
}

/// Live allocator state for the ✨ menu panel. Runs alongside `ClaudeAccountsService`
/// while the AI agents feature is available.
@MainActor
final class ClaudeAllocatorModel: ObservableObject {
    static let shared = ClaudeAllocatorModel()

    @Published private(set) var summary: ClaudeAllocationSummary?

    private var watcher: ClaudeAllocatorWatcher?

    func start() {
        guard watcher == nil else { return }
        let home = NSHomeDirectory()
        let environment = ProcessInfo.processInfo.environment
        let paths = ClaudeAccountsPaths(environment: environment, home: home)
        let watcher = ClaudeAllocatorWatcher(home: home, environment: environment, paths: paths) { next in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { ClaudeAllocatorModel.shared.apply(next) }
            }
        }
        self.watcher = watcher
        watcher.start()
    }

    func stop() {
        watcher?.stop()
        watcher = nil
        summary = nil
    }

    func refresh() {
        watcher?.refreshNow()
    }

    private func apply(_ next: ClaudeAllocationSummary) {
        guard watcher != nil else { return }
        summary = next
    }
}

/// The dynamic allocator & Antigravity/5090 card in the ✨ menu panel.
/// Shows only when multi-provider state exists (recorded Antigravity quota,
/// an uncapped Tier-1 Mythos account, or a workstation snapshot), so single-
/// account Claude users see no extra clutter.
struct ClaudeAllocatorCard: View {
    let text: ClaudeAccountsStrings
    @ObservedObject private var model = ClaudeAllocatorModel.shared

    private var shouldShow: Bool {
        guard let summary = model.summary else { return false }
        return !summary.geminiAccounts.isEmpty
            || !summary.tier1MythosAccounts.isEmpty
            || summary.workstation != nil
    }

    var body: some View {
        if shouldShow, let summary = model.summary {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(text.allocatorTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    modeBadge(summary.mode)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(summary.modeReason)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !summary.geminiAccounts.isEmpty {
                        Divider()
                        ForEach(summary.geminiAccounts) { acct in
                            geminiRow(acct)
                        }
                    }
                    if !summary.tier1MythosAccounts.isEmpty || !summary.opusPoolAccounts.isEmpty {
                        Divider()
                        routingRows(summary)
                    }
                    if let ws = summary.workstation {
                        Divider()
                        workstationRow(ws, cap: summary.workstationCarbonCap)
                    }
                }
                .padding(.vertical, 7)
                .padding(.horizontal, 10)
                .panelCard(padded: false)
            }
        }
    }

    private func modeBadge(_ mode: ClaudeOperatingMode) -> some View {
        let tint: Color = switch mode {
        case .abundantCarbon: .green
        case .balanced: .blue
        case .conserveCarbon: .orange
        case .carbonExhausted: .red
        }
        return Text(mode.title)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.14)))
    }

    private func geminiRow(_ acct: AntigravityAccountState) -> some View {
        let usedFraction = max(0, min(1, (100.0 - acct.carbonRemainingPercent) / 100.0))
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text("Gemini · " + acct.file.displayLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(text.left(AgentFormat.percent(acct.carbonRemainingPercent / 100.0)))
                    .font(.system(size: 10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(acct.isUsableForCarbon ? Color.primary : Color.red)
            }
            UsageBar(fraction: usedFraction, tint: acct.isUsableForCarbon ? nil : .red)
            if let resets = acct.carbonResetsAt {
                (Text(acct.carbonEstimatedRenewal ? text.renewedEstimate + " · " : "")
                    + Text(text.resets + " ")
                    + Text(resets, style: .relative))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func routingRows(_ summary: ClaudeAllocationSummary) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let mythos = summary.tier1MythosAccounts.first {
                let modelId = mythos.capabilities.uncappedMythosModel ?? "claude-mythos-5-2"
                HStack(spacing: 4) {
                    Text("Tier-1 reserve:")
                        .foregroundStyle(.secondary)
                    Text("\(mythos.rank.account.label) (\(modelId))")
                        .fontWeight(.medium)
                }
                .font(.system(size: 10))
            }
            if let mule = summary.routes[.mule], let label = mule.accountLabel {
                HStack(spacing: 4) {
                    Text("Pool / Track B:")
                        .foregroundStyle(.secondary)
                    Text("\(label) (\(mule.model))")
                        .fontWeight(.medium)
                }
                .font(.system(size: 10))
            }
        }
    }

    private func workstationRow(_ ws: WorkstationPoolSnapshot, cap: Int) -> some View {
        let gpuText = ws.gpuUtilizationPercent.map { "GPU \($0)% · " } ?? ""
        return HStack(spacing: 6) {
            Image(systemName: "server.rack")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text("\(ws.host): \(gpuText)\(ws.runningJobs) running, \(ws.pendingJobs) pending · Carbon cap \(cap)")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}
