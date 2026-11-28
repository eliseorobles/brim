// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import Foundation
import SwiftUI

/// The reviewers the ✨ tab shows. Runs while the AI agents feature is
/// installed, with ClaudeAccountsService.
@MainActor
final class ClaudeReviewersModel: ObservableObject {
    static let shared = ClaudeReviewersModel()

    /// glance.mjs is on this Mac.
    @Published private(set) var installed = false
    @Published private(set) var reviewers: [ClaudeReviewers.Reviewer] = []
    /// The last run's failure, until a run works again.
    @Published private(set) var problem: String?
    /// A flip is running: the switches wait for it.
    @Published private(set) var busy = false

    private var watcher: ClaudeReviewersWatcher?

    func start() {
        guard watcher == nil else { return }
        let home = NSHomeDirectory()
        let environment = ProcessInfo.processInfo.environment
        let watcher = ClaudeReviewersWatcher(
            paths: ClaudeReviewers.Paths(home: home, environment: environment), environment: environment,
            toolFolders: AgentClaudeServer.toolFolders(home: URL(fileURLWithPath: home, isDirectory: true))) { reading in
            DispatchQueue.main.async { MainActor.assumeIsolated { ClaudeReviewersModel.shared.apply(reading) } }
        }
        self.watcher = watcher
        watcher.start()
    }

    func stop() {
        watcher?.stop()
        watcher = nil
        installed = false
        reviewers = []
        problem = nil
        busy = false
    }

    func set(_ reviewer: ClaudeReviewers.Reviewer, on: Bool) {
        guard let watcher, !busy, reviewer.on != on else { return }
        busy = true
        watcher.set(reviewer.name, on: on) { reading in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let model = ClaudeReviewersModel.shared
                    model.busy = false
                    model.apply(reading)
                }
            }
        }
    }

    private func apply(_ reading: ClaudeReviewers.Reading) {
        // A reading that lands after the feature stopped is dropped.
        guard watcher != nil else { return }
        switch reading {
        case .notInstalled:
            installed = false
            reviewers = []
            problem = nil
        case .reviewers(let list):
            installed = true
            reviewers = list
            problem = nil
        case .failed(let message):
            // The switches keep their last known state beside the problem.
            installed = true
            problem = message
        }
    }
}

/// The card at the bottom of the ✨ tab: one switch per code reviewer.
struct ClaudeReviewersCard: View {
    let text: ClaudeAccountsStrings
    @ObservedObject private var model = ClaudeReviewersModel.shared

    var body: some View {
        if model.installed {
            VStack(alignment: .leading, spacing: 6) {
                Text(text.reviewersTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                if !model.reviewers.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(model.reviewers.enumerated()), id: \.element.id) { index, reviewer in
                            if index > 0 { Divider() }
                            row(reviewer)
                        }
                    }
                    .panelCard(padded: false)
                }
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(ClaudeReviewers.allOff(model.reviewers) ? text.reviewersAllOff : text.reviewersHelp)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ reviewer: ClaudeReviewers.Reviewer) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(reviewer.title)
                    .font(.system(size: 11.5, weight: .medium))
                Text(detail(reviewer))
                    .font(.system(size: 10))
                    .foregroundStyle(reviewer.on ? Color.secondary : Color.orange)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(reviewer.title, isOn: Binding(get: { reviewer.on }, set: { model.set(reviewer, on: $0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(model.busy)
                .help(reviewer.on ? text.reviewerSwitchOffHelp : text.reviewerSwitchOnHelp)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
    }

    /// "gpt-6.2-astra" while on; "Off since Nov 28, 10:42: out of credits" while off.
    private func detail(_ reviewer: ClaudeReviewers.Reviewer) -> String {
        guard !reviewer.on else { return reviewer.model }
        let since = reviewer.since.map { ClaudeReviewers.sinceText($0) }
        return text.reviewerOff(since: since, note: reviewer.note)
    }
}
