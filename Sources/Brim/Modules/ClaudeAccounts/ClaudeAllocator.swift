// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import CryptoKit
import Foundation

// Brim's dynamic multi-provider quota & runway allocator.
//
// Foundation-only (compiled into both Brim and the fast `brim-claude` helper).
// Never reads or writes a credential, never opens the Keychain, never spawns a
// subprocess and never uses the network: every decision comes from local state
// files updated on events (Claude Code's status line & .claude.json, Antigravity
// CLI's statusLine JSON pipe, glance.mjs's switch file, and headless cooldown
// markers).

// MARK: - Model catalog capabilities (Mythos Tier-1 detection)

/// Capabilities read from a Claude Code config folder's cached model catalog
/// (`<configDir>/cache/model-catalog/<orgUuid>-*-cc.json`).
///
/// Standard Fable releases carry `"refusal_fallback"` in `runtime.capabilities`,
/// which can silently route frontier ML/kernel prompts to fallback models.
/// Uncapped `claude-mythos-*` entries without `"refusal_fallback"` are
/// Tier-1 frontier brains and are reserved out of mechanical grunt
/// pools so boilerplate loops never drain them.
struct ClaudeCatalogCapabilities: Equatable, Codable {
    var uncappedMythosModel: String?
    var opusModel: String
    var sonnetModel: String

    static let standard = ClaudeCatalogCapabilities(
        uncappedMythosModel: nil,
        opusModel: "claude-opus-5-5",
        sonnetModel: "claude-sonnet-5-5"
    )

    var hasTier1Mythos: Bool { uncappedMythosModel != nil }
}

enum ClaudeModelCatalog {
    static let maxCatalogBytes = 2 << 20

    /// Reads the newest cached catalog matching `account.organizationUuid` in
    /// the account's config folder. When `organizationUuid` is known, catalogs
    /// belonging to an earlier sign-in's organization in the same folder are
    /// ignored.
    static func capabilities(for account: ClaudeAccount, home: String) -> ClaudeCatalogCapabilities {
        let dir = account.configDirectory(home: home) + "/cache/model-catalog"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else {
            return .standard
        }
        let expectedOrg = account.organizationUuid?.lowercased()
        var bestFetchedAt: Int64 = -1
        var bestModels: [[String: Any]]?

        for name in names where name.hasSuffix("-cc.json") && !name.hasSuffix(".badges.json") && !name.hasPrefix(".") {
            if let expectedOrg, !name.hasPrefix("tok-"), !name.lowercased().hasPrefix(expectedOrg + "-") {
                continue
            }
            guard let data = ClaudeFileIO.read(dir + "/" + name, limit: maxCatalogBytes),
                  let root = ClaudeJSON.parse(data) as? [String: Any] else { continue }
            let fileOrg = ClaudeJSON.string(root["organizationUuid"])?.lowercased()
            if let expectedOrg {
                // Only accept a catalog proven to belong to this account's org.
                guard fileOrg == expectedOrg else { continue }
            }
            guard let catalog = ClaudeJSON.object(root["catalog"]),
                  let config = ClaudeJSON.object(catalog["config"]),
                  let rawModels = ClaudeJSON.array(config["models"]) else { continue }
            let models = rawModels.compactMap { $0 as? [String: Any] }
            guard !models.isEmpty else { continue }
            let fetched = Int64(ClaudeJSON.number(root["fetchedAt"]) ?? 0)
            if fetched >= bestFetchedAt {
                bestFetchedAt = fetched
                bestModels = models
            }
        }
        guard let models = bestModels else { return .standard }
        return parse(models: models)
    }

    static func parse(models: [[String: Any]]) -> ClaudeCatalogCapabilities {
        var uncappedMythos: [(version: [Int], id: String)] = []
        var opusCandidates: [(version: [Int], id: String)] = []
        var sonnetCandidates: [(version: [Int], id: String)] = []

        for entry in models {
            guard let id = ClaudeJSON.string(entry["id"]), !id.isEmpty else { continue }
            let runtime = ClaudeJSON.object(entry["runtime"])
            let capabilities = Set((ClaudeJSON.array(runtime?["capabilities"]) ?? []).compactMap(ClaudeJSON.string))
            let hasRefusalFallback = capabilities.contains("refusal_fallback")
            let lower = id.lowercased()

            if lower.hasPrefix("claude-mythos-"), !hasRefusalFallback {
                uncappedMythos.append((versionNumbers(after: "claude-mythos-", in: lower), id))
            } else if lower.hasPrefix("claude-opus-"), !hasRefusalFallback {
                opusCandidates.append((versionNumbers(after: "claude-opus-", in: lower), id))
            } else if lower.hasPrefix("claude-sonnet-"), !hasRefusalFallback {
                sonnetCandidates.append((versionNumbers(after: "claude-sonnet-", in: lower), id))
            }
        }

        let newestId = { (items: [(version: [Int], id: String)]) -> String? in
            items.sorted { lhs, rhs in
                if lhs.version != rhs.version {
                    return rhs.version.lexicographicallyPrecedes(lhs.version)
                }
                return lhs.id > rhs.id
            }.first?.id
        }

        return ClaudeCatalogCapabilities(
            uncappedMythosModel: newestId(uncappedMythos),
            opusModel: newestId(opusCandidates) ?? ClaudeCatalogCapabilities.standard.opusModel,
            sonnetModel: newestId(sonnetCandidates) ?? ClaudeCatalogCapabilities.standard.sonnetModel
        )
    }

    private static func versionNumbers(after prefix: String, in text: String) -> [Int] {
        let suffix = text.dropFirst(prefix.count)
        return suffix.split(separator: "-").compactMap { Int($0) }
    }
}

// MARK: - Headless rate-limit cooldowns

/// Short-lived cooldowns written when a non-interactive `claude -p` worker hits
/// a 5-hour or rate-limit cap before `Brim.app`'s background `get_usage` check
/// finishes. Expired cooldowns drop out automatically at `now`.
struct ClaudeAccountCooldown: Codable, Equatable {
    var until: Date
    var reason: String
    var recordedAt: Date
}

enum ClaudeAccountCooldowns {
    static let defaultDuration: TimeInterval = 30 * 60

    static func load(_ paths: ClaudeAccountsPaths, now: Date) -> [String: ClaudeAccountCooldown] {
        guard let data = ClaudeFileIO.read(paths.cooldownsFile, limit: 256 << 10),
              let decoded = try? ClaudeJSON.decoder().decode([String: ClaudeAccountCooldown].self, from: data) else {
            return [:]
        }
        return decoded.filter { $0.value.until > now }
    }

    @discardableResult
    static func record(key: String, until: Date, reason: String, paths: ClaudeAccountsPaths, now: Date) -> Bool {
        var active = load(paths, now: now)
        active[key] = ClaudeAccountCooldown(until: until, reason: reason, recordedAt: now)
        return save(active, paths: paths)
    }

    @discardableResult
    static func clear(key: String, paths: ClaudeAccountsPaths, now: Date) -> Bool {
        var active = load(paths, now: now)
        active.removeValue(forKey: key)
        return save(active, paths: paths)
    }

    private static func save(_ map: [String: ClaudeAccountCooldown], paths: ClaudeAccountsPaths) -> Bool {
        do {
            try paths.ensureDirectory(paths.stateDirectory)
            let data = try ClaudeJSON.encoder().encode(map)
            try ClaudeFileIO.writeAtomically(data, to: paths.cooldownsFile)
            return true
        } catch {
            return false
        }
    }

    /// overlays active cooldowns onto ranked accounts, moving any cooled-down
    /// usable account behind usable accounts until `cooldown.until`.
    static func apply(_ cooldowns: [String: ClaudeAccountCooldown], to ranked: [ClaudeAccountRank],
                      now: Date) -> [ClaudeAccountRank] {
        guard !cooldowns.isEmpty else { return ranked }
        let adjusted = ranked.enumerated().map { index, rank -> (Int, ClaudeAccountRank) in
            var copy = rank
            let hit = rank.folders.compactMap { cooldowns[$0.id] }.filter { $0.until > now }.map(\.until).max()
            if let hit {
                switch copy.status {
                case .usable, .unknown:
                    copy.status = .limited(until: hit)
                case .limited(let existing):
                    copy.status = .limited(until: [existing, hit].compactMap { $0 }.max())
                case .signedOut:
                    break
                }
            }
            return (index, copy)
        }
        return adjusted.sorted { left, right in
            let (a, b) = (left.1, right.1)
            if a.status.order != b.status.order { return a.status.order < b.status.order }
            if case let (.limited(untilA), .limited(untilB)) = (a.status, b.status),
               let aDate = untilA, let bDate = untilB, aDate != bDate {
                return aDate < bDate
            }
            return left.0 < right.0
        }.map(\.1)
    }
}

// MARK: - Antigravity (Gemini) live quota store

/// One Antigravity quota bucket as persisted by `brim-claude agy-statusline` or
/// `brim-claude agy-record`.
struct AntigravityQuotaBucket: Codable, Equatable {
    var id: String
    /// Remaining fraction in `0...1` (`1.0` = 100% remaining).
    var remainingFraction: Double
    var resetsAt: Date?
    var disabled: Bool

    var usedPercentage: Double { max(0, min(100, (1.0 - remainingFraction) * 100.0)) }
    var remainingPercentage: Double { max(0, min(100, remainingFraction * 100.0)) }
}

/// Persisted snapshot for one Google / Antigravity account.
struct AntigravityAccountFile: Codable, Equatable {
    var key: String
    var email: String?
    var planTier: String?
    var activeModelId: String?
    var observedAt: Date
    var source: String
    var buckets: [AntigravityQuotaBucket]

    /// Label shown in CLI and UI without exposing raw hashes.
    var displayLabel: String {
        if let email, !email.isEmpty {
            if let at = email.firstIndex(of: "@") {
                let user = String(email[..<at])
                let domain = String(email[email.index(after: at)...])
                return domain == "gmail.com" ? user : email
            }
            return email
        }
        return key
    }

    func differsMeaningfully(from other: AntigravityAccountFile?) -> Bool {
        guard let other else { return true }
        if email != other.email || planTier != other.planTier || activeModelId != other.activeModelId {
            return true
        }
        if buckets.count != other.buckets.count { return true }
        for (lhs, rhs) in zip(buckets, other.buckets) {
            if lhs.id != rhs.id || lhs.disabled != rhs.disabled { return true }
            if Int((lhs.remainingFraction * 100).rounded()) != Int((rhs.remainingFraction * 100).rounded()) {
                return true
            }
            switch (lhs.resetsAt, rhs.resetsAt) {
            case (nil, nil): break
            case let (a?, b?):
                if abs(a.timeIntervalSince(b)) > 60 { return true }
            default:
                return true
            }
        }
        return false
    }
}

/// Evaluated state of one Antigravity account at `now` (applying automatic
/// renewal once `resetsAt <= now`).
struct AntigravityAccountState: Equatable, Identifiable {
    var id: String { file.key }
    var file: AntigravityAccountFile
    /// Remaining Carbon / Gemini Pro % at `now` (0...100).
    var carbonRemainingPercent: Double
    var carbonResetsAt: Date?
    var carbonEstimatedRenewal: Bool
    /// Remaining Flash % at `now` (defaults to `carbonRemainingPercent` when no
    /// separate flash bucket was reported).
    var flashRemainingPercent: Double
    var isUsableForCarbon: Bool
    var isUsableForFlash: Bool
}

enum AntigravityUsageStore {
    static let usableFloorPercent: Double = 3.0
    static let flashFloorPercent: Double = 5.0
    static let weekPeriod: TimeInterval = 7 * 86_400

    static func key(forIdentifier identifier: String?) -> String {
        let trimmed = (identifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "default" }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return ClaudeHex.string(digest.prefix(6))
    }

    /// Parses Antigravity CLI's documented `statusLine` JSON payload.
    static func parseStatusLine(_ data: Data, now: Date) -> AntigravityAccountFile? {
        guard let json = ClaudeJSON.parse(data) as? [String: Any] else { return nil }
        let email = ClaudeJSON.string(json["email"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        let planTier = ClaudeJSON.string(json["plan_tier"])
        let modelObj = ClaudeJSON.object(json["model"])
        let modelId = ClaudeJSON.string(modelObj?["id"]) ?? ClaudeJSON.string(modelObj?["display_name"])
        guard let quotaObj = ClaudeJSON.object(json["quota"]), !quotaObj.isEmpty else {
            // Before the first model turn `quota` may be omitted; nothing to overwrite.
            return nil
        }
        var buckets: [AntigravityQuotaBucket] = []
        for bucketId in quotaObj.keys.sorted() {
            guard let raw = ClaudeJSON.object(quotaObj[bucketId]) else { continue }
            let disabled = ClaudeJSON.bool(raw["disabled"]) ?? false
            let fraction: Double
            if let f = ClaudeJSON.number(raw["remaining_fraction"]) {
                fraction = max(0.0, min(1.0, f))
            } else if disabled {
                fraction = 0.0
            } else {
                continue
            }
            var resetsAt = ClaudeJSON.string(raw["reset_time"]).flatMap(ClaudeDate.parse)
            if resetsAt == nil, let seconds = ClaudeJSON.number(raw["reset_in_seconds"]), seconds > 0 {
                resetsAt = now.addingTimeInterval(seconds)
            }
            buckets.append(AntigravityQuotaBucket(id: bucketId, remainingFraction: fraction,
                                                  resetsAt: resetsAt, disabled: disabled))
        }
        guard !buckets.isEmpty else { return nil }
        let cleanEmail = (email?.isEmpty == false) ? email : nil
        return AntigravityAccountFile(
            key: key(forIdentifier: cleanEmail),
            email: cleanEmail,
            planTier: planTier,
            activeModelId: modelId,
            observedAt: now,
            source: "statusline",
            buckets: buckets
        )
    }

    /// Saves `file` under `antigravity/<key>.json` using `.stableLocked` only
    /// when a meaningful value changed (preventing `fseventsd` table churn).
    @discardableResult
    static func save(_ file: AntigravityAccountFile, paths: ClaudeAccountsPaths) -> Bool {
        let path = paths.antigravityFile(key: file.key)
        let previous = loadFile(path)
        // If `email` just arrived after an earlier anonymous "default" file,
        // keep only the named account when they match the same machine state.
        guard file.differsMeaningfully(from: previous) else { return false }
        guard let data = try? ClaudeJSON.encoder().encode(file) else { return false }
        do {
            try paths.ensureDirectory(paths.antigravityDirectory)
            try ClaudeHelper.writeStatusLineFile(data, to: path)
            return true
        } catch {
            return false
        }
    }

    static func loadFile(_ path: String) -> AntigravityAccountFile? {
        guard let data = ClaudeFileIO.read(path, limit: 512 << 10) else { return nil }
        return try? ClaudeJSON.decoder().decode(AntigravityAccountFile.self, from: data)
    }

    static func loadAll(_ paths: ClaudeAccountsPaths) -> [AntigravityAccountFile] {
        let dir = paths.antigravityDirectory
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted()
        var files: [AntigravityAccountFile] = []
        for name in names where name.hasSuffix(".json") && !name.hasPrefix(".") {
            if let file = loadFile(dir + "/" + name) {
                files.append(file)
            }
        }
        // If both an anonymous "default" snapshot and named email snapshots
        // exist, prefer named accounts unless "default" is newer by >5 min.
        if files.contains(where: { $0.email != nil }) {
            let newestNamed = files.filter { $0.email != nil }.map(\.observedAt).max() ?? .distantPast
            files.removeAll { $0.email == nil && $0.observedAt <= newestNamed.addingTimeInterval(300) }
        }
        return files
    }

    /// Evaluates one saved Antigravity account at `now`, automatically renewing
    /// buckets whose `resetsAt` has passed.
    static func assess(_ file: AntigravityAccountFile, now: Date) -> AntigravityAccountState {
        func evaluate(_ bucket: AntigravityQuotaBucket) -> (remaining: Double, resetsAt: Date?, estimated: Bool) {
            if let resets = bucket.resetsAt, resets <= now {
                let isWeekly = bucket.id.lowercased().contains("week")
                let nextReset: Date?
                if isWeekly {
                    let periods = (now.timeIntervalSince(resets) / weekPeriod).rounded(.down) + 1
                    nextReset = resets.addingTimeInterval(periods * weekPeriod)
                } else {
                    nextReset = nil
                }
                return (100.0, nextReset, true)
            }
            if bucket.disabled {
                return (0.0, bucket.resetsAt, false)
            }
            return (bucket.remainingPercentage, bucket.resetsAt, false)
        }

        let carbonCandidates = file.buckets.filter { bucket in
            let lower = bucket.id.lowercased()
            return !lower.contains("flash") && !lower.contains("claude") && !lower.contains("gpt")
        }
        let chosenCarbon = (carbonCandidates.isEmpty ? file.buckets : carbonCandidates).map(evaluate)
        // The most constraining applying Gemini Pro/Carbon window (e.g. 5h vs weekly) binds.
        let bindingCarbon = chosenCarbon.min { $0.remaining < $1.remaining } ?? (100.0, nil, false)

        let flashCandidates = file.buckets.filter { $0.id.lowercased().contains("flash") }.map(evaluate)
        let bindingFlash = flashCandidates.min { $0.remaining < $1.remaining } ?? bindingCarbon

        return AntigravityAccountState(
            file: file,
            carbonRemainingPercent: bindingCarbon.remaining,
            carbonResetsAt: bindingCarbon.resetsAt,
            carbonEstimatedRenewal: bindingCarbon.estimated,
            flashRemainingPercent: bindingFlash.remaining,
            isUsableForCarbon: bindingCarbon.remaining >= usableFloorPercent,
            isUsableForFlash: bindingFlash.remaining >= flashFloorPercent
        )
    }
}

// MARK: - Glance / Codex reviewer state (pure Foundation reader)

struct GlanceSwitchSummary: Equatable {
    struct Entry: Equatable {
        var name: String
        var on: Bool
        var since: String?
        var note: String?
        var resetsAt: Date?
        var renewedReady: Bool
    }

    var installed: Bool
    var entries: [Entry]

    var activeNames: [String] { entries.filter(\.on).map(\.name) }
    var renewedNames: [String] { entries.filter { !$0.on && $0.renewedReady }.map(\.name) }
    var earliestReset: Date? { entries.filter { !$0.on && !$0.renewedReady }.compactMap(\.resetsAt).min() }
    var anyAvailableNow: Bool { !activeNames.isEmpty || !renewedNames.isEmpty }
}

enum GlanceSwitchReader {
    static let knownReviewers = ["astra", "sol"]

    static func read(home: String, environment: [String: String], now: Date) -> GlanceSwitchSummary {
        let script = home + "/.claude/skills/glance-review/glance.mjs"
        let installed = ClaudeFileIO.isRegularFile(script)
        let glanceHome: String
        if let custom = environment["GLANCE_HOME"], !custom.isEmpty {
            glanceHome = custom
        } else {
            glanceHome = home + "/Library/Application Support/glance-review"
        }
        guard installed else { return GlanceSwitchSummary(installed: false, entries: []) }

        let offObject: [String: Any]
        if let data = ClaudeFileIO.read(glanceHome + "/models-off.json", limit: 64 << 10),
           let parsed = ClaudeJSON.parse(data) as? [String: Any] {
            offObject = parsed
        } else {
            offObject = [:]
        }

        let entries = knownReviewers.map { name -> GlanceSwitchSummary.Entry in
            guard let raw = ClaudeJSON.object(offObject[name]) else {
                return GlanceSwitchSummary.Entry(name: name, on: true, since: nil, note: nil,
                                                 resetsAt: nil, renewedReady: false)
            }
            let since = ClaudeJSON.string(raw["at"])
            let note = ClaudeJSON.string(raw["note"])
            let explicitReset = ClaudeJSON.string(raw["resets_at"]).flatMap(ClaudeDate.parse)
            let referenceDate = since.flatMap(ClaudeDate.parse) ?? now
            let resetsAt = explicitReset ?? note.flatMap { parseUntilDate(in: $0, reference: referenceDate) }
            let renewed = resetsAt.map { $0 <= now } ?? false
            return GlanceSwitchSummary.Entry(name: name, on: false, since: since, note: note,
                                             resetsAt: resetsAt, renewedReady: renewed)
        }
        return GlanceSwitchSummary(installed: true, entries: entries)
    }

    /// Parses human notes such as `"usage limit until Dec 4, 12:57 PM"` or ISO
    /// dates inside `models-off.json` notes.
    static func parseUntilDate(in note: String, reference: Date) -> Date? {
        if let isoMatch = note.range(of: #"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2})?(\.\d+)?Z"#, options: .regularExpression) {
            return ClaudeDate.parse(String(note[isoMatch]))
        }
        let lower = note.lowercased()
        guard let untilRange = lower.range(of: "until ") else { return nil }
        let tail = String(note[untilRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !tail.isEmpty else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let refYear = calendar.component(.year, from: reference)

        let formats = ["MMM d, h:mm a yyyy", "MMM d h:mm a yyyy", "MMMM d, h:mm a yyyy", "MMM d yyyy"]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current

        for format in formats {
            formatter.dateFormat = format
            if let parsed = formatter.date(from: tail + " \(refYear)") {
                if parsed < reference.addingTimeInterval(-30 * 86_400),
                   let nextYear = formatter.date(from: tail + " \(refYear + 1)") {
                    return nextYear
                }
                return parsed
            }
        }
        return nil
    }
}

// MARK: - Workstation snapshot (optional 5090 state synced on demand)

struct WorkstationPoolSnapshot: Codable, Equatable {
    struct Slot: Codable, Equatable {
        var name: String
        var provider: String
        var tier: String
        var usable: Bool
        var cooldownUntil: Date?
        var note: String?
    }

    var host: String
    var updatedAt: Date
    var runningJobs: Int
    var pendingJobs: Int
    var gpuUtilizationPercent: Int?
    var conserveCap: Int?
    var slots: [Slot]

    static func load(_ paths: ClaudeAccountsPaths) -> WorkstationPoolSnapshot? {
        guard let data = ClaudeFileIO.read(paths.workstationFile, limit: 256 << 10) else { return nil }
        return try? ClaudeJSON.decoder().decode(WorkstationPoolSnapshot.self, from: data)
    }
}

// MARK: - Dynamic Allocator

enum ClaudeOperatingMode: String, Codable, Equatable {
    /// >= 2 usable Gemini accounts or >= 28%/day Carbon runway.
    case abundantCarbon = "abundant_carbon"
    /// Gemini Carbon usable with healthy >= 18%/day runway.
    case balanced = "balanced"
    /// Single Gemini account stretching across multiple days (< 18%/day runway).
    case conserveCarbon = "conserve_carbon"
    /// All known Gemini Carbon accounts at 0% — Tier-1 falls over to Mythos 5.2 / Astra.
    case carbonExhausted = "carbon_exhausted"

    var title: String {
        switch self {
        case .abundantCarbon: return "Abundant Carbon"
        case .balanced: return "Balanced"
        case .conserveCarbon: return "Conserve Carbon"
        case .carbonExhausted: return "Mythos / Fallback Lead"
        }
    }
}

enum ClaudeTaskKind: String, CaseIterable, Codable, Equatable {
    /// Architecture, novel CV/math solvers, R&D Lead (`000-plan`, Track A).
    case design = "design"
    /// Alias for 5090 Track A frontier briefs.
    case trackA = "track-a"
    /// Structured autoresearch, backbone training, and ablation sweeps (`claude-research-guard` gated).
    case trackB = "track-b"
    /// Adversarial diff & math review (`glance.mjs` / cross-family).
    case review = "review"
    /// Read-only repo scouts & `/teamwork` watchdogs.
    case scout = "scout"
    /// Test runners, compiler-fix loops, log digests, mechanical plumbing.
    case mule = "mule"
}

struct ClaudeTaskRoute: Codable, Equatable {
    var task: String
    var provider: String
    var model: String
    var effort: String
    var command: String
    var accountLabel: String?
    var accountFolder: String?
    var reason: String
}

struct ClaudeAllocationSummary: Equatable {
    struct ClaudePoolAccount: Equatable {
        var rank: ClaudeAccountRank
        var capabilities: ClaudeCatalogCapabilities
        var isTier1Mythos: Bool { capabilities.hasTier1Mythos }
    }

    var now: Date
    var mode: ClaudeOperatingMode
    var modeReason: String
    var geminiAccounts: [AntigravityAccountState]
    var geminiDailyBudgetPercent: Double?
    var tier1MythosAccounts: [ClaudePoolAccount]
    var opusPoolAccounts: [ClaudePoolAccount]
    var glance: GlanceSwitchSummary
    var workstation: WorkstationPoolSnapshot?
    var workstationCarbonCap: Int
    var reviewerQuietForceHours: Int
    var routes: [ClaudeTaskKind: ClaudeTaskRoute]
}

enum ClaudeDynamicAllocator {
    static let conserveDailyThreshold: Double = 18.0
    static let abundantDailyThreshold: Double = 28.0

    static func evaluate(context: ClaudeHelperContext, exclude: Set<String> = []) -> ClaudeAllocationSummary {
        let now = context.now
        let file = ClaudeAccountsFile.load(context.paths)
        let live = ClaudeLiveFile.loadAll(context.paths)
        let readings = file.map { ClaudeAccountRanking.readings($0, live: live) } ?? [:]
        let cooldowns = ClaudeAccountCooldowns.load(context.paths, now: now)
        let isLaunchable = ClaudeAccountsDiscovery.launchable(home: context.home)

        // Rank all launchable Claude accounts for Opus (general pool) and for Mythos (Tier-1).
        let baseRanked = ClaudeAccountCooldowns.apply(
            cooldowns,
            to: ClaudeAccountRanking.rank(file?.accounts ?? [], readings: readings, model: "opus",
                                          now: now, launchable: isLaunchable)
                .filter { isLaunchable($0.account) },
            now: now
        )

        let annotated: [ClaudeAllocationSummary.ClaudePoolAccount] = baseRanked.compactMap { rank in
            if isExcluded(rank, exclude: exclude, home: context.home) { return nil }
            let caps = ClaudeModelCatalog.capabilities(for: rank.account, home: context.home)
            if caps.hasTier1Mythos, let mythosModel = caps.uncappedMythosModel, let file {
                // Re-assess this account specifically against any Mythos/Fable scoped window!
                var mythosRank = ClaudeAccountRanking.assess(
                    rank.account,
                    reading: ClaudeAccountRanking.reading(rank.folders, readings),
                    model: mythosModel,
                    now: now
                )
                mythosRank.folders = rank.folders
                if let hit = rank.folders.compactMap({ cooldowns[$0.id] }).filter({ $0.until > now }).map(\.until).max(),
                   mythosRank.isUsable {
                    mythosRank.status = .limited(until: hit)
                }
                _ = file
                return ClaudeAllocationSummary.ClaudePoolAccount(rank: mythosRank, capabilities: caps)
            }
            return ClaudeAllocationSummary.ClaudePoolAccount(rank: rank, capabilities: caps)
        }

        let tier1Mythos = annotated.filter(\.isTier1Mythos)
        let opusPool = annotated.filter { !$0.isTier1Mythos }

        // Evaluate Antigravity (Gemini) accounts.
        let geminiStates = AntigravityUsageStore.loadAll(context.paths)
            .map { AntigravityUsageStore.assess($0, now: now) }
            .sorted { lhs, rhs in
                if lhs.isUsableForCarbon != rhs.isUsableForCarbon { return lhs.isUsableForCarbon }
                return lhs.carbonRemainingPercent > rhs.carbonRemainingPercent
            }

        let glance = GlanceSwitchReader.read(home: context.home, environment: context.environment, now: now)
        let workstation = WorkstationPoolSnapshot.load(context.paths)

        let (mode, modeReason, dailyBudget) = computeMode(gemini: geminiStates, now: now)
        let workstationCap: Int
        let reviewerHours: Int
        switch mode {
        case .abundantCarbon:
            workstationCap = 10
            reviewerHours = 6
        case .balanced:
            workstationCap = 5
            reviewerHours = 6
        case .conserveCarbon:
            workstationCap = 2
            reviewerHours = 24
        case .carbonExhausted:
            workstationCap = 0
            reviewerHours = 24
        }

        var routes: [ClaudeTaskKind: ClaudeTaskRoute] = [:]
        for kind in ClaudeTaskKind.allCases {
            routes[kind] = route(for: kind, mode: mode, gemini: geminiStates,
                                 mythos: tier1Mythos, opusPool: opusPool, glance: glance)
        }

        return ClaudeAllocationSummary(
            now: now,
            mode: mode,
            modeReason: modeReason,
            geminiAccounts: geminiStates,
            geminiDailyBudgetPercent: dailyBudget,
            tier1MythosAccounts: tier1Mythos,
            opusPoolAccounts: opusPool,
            glance: glance,
            workstation: workstation,
            workstationCarbonCap: workstationCap,
            reviewerQuietForceHours: reviewerHours,
            routes: routes
        )
    }

    static func isExcluded(_ rank: ClaudeAccountRank, exclude: Set<String>, home: String) -> Bool {
        guard !exclude.isEmpty else { return false }
        let lowered = Set(exclude.map { $0.lowercased() })
        for member in rank.folders {
            if lowered.contains(member.id.lowercased())
                || lowered.contains(member.label.lowercased())
                || lowered.contains(member.folder.lowercased())
                || lowered.contains(member.configDirectory(home: home).lowercased()) {
                return true
            }
            if member.isDefault && (lowered.contains("default") || lowered.contains("")) {
                return true
            }
        }
        return false
    }

    private static func computeMode(gemini: [AntigravityAccountState],
                                    now: Date) -> (ClaudeOperatingMode, String, Double?) {
        guard !gemini.isEmpty else {
            return (.balanced, "No Antigravity statusline reading yet; defaulting to Balanced until first turn.", nil)
        }
        let usable = gemini.filter(\.isUsableForCarbon)
        let exhausted = gemini.filter { !$0.isUsableForCarbon }
        guard !usable.isEmpty else {
            let resetNote = exhausted.compactMap(\.carbonResetsAt).min().map {
                "next Gemini reset " + shortRelative($0, now: now)
            } ?? "no reset time recorded"
            return (.carbonExhausted, "All \(gemini.count) Gemini Carbon account(s) exhausted (\(resetNote)).", 0.0)
        }

        let totalRemaining = usable.reduce(0.0) { $0 + $1.carbonRemainingPercent }
        // Runway window: time until the soonest exhausted account renews (bringing
        // fresh capacity back), or else the active account's own reset window.
        let bridgeTarget = exhausted.compactMap(\.carbonResetsAt).filter { $0 > now }.min()
            ?? usable.compactMap(\.carbonResetsAt).filter { $0 > now }.min()
        let daysLeft = max(0.25, (bridgeTarget?.timeIntervalSince(now) ?? (5 * 86_400)) / 86_400.0)
        let dailyBudget = totalRemaining / daysLeft

        if usable.count >= 2 && dailyBudget >= conserveDailyThreshold {
            return (.abundantCarbon,
                    "\(usable.count) usable Gemini accounts (\(Int(totalRemaining.rounded()))% combined, ~\(Int(dailyBudget.rounded()))%/day).",
                    dailyBudget)
        }
        if dailyBudget < conserveDailyThreshold || (!exhausted.isEmpty && usable.count == 1 && totalRemaining < 95) {
            let posix = Locale(identifier: "en_US_POSIX")
            let daysStr = String(format: "%.1f", locale: posix, daysLeft)
            let budgetStr = String(format: "%.1f", locale: posix, dailyBudget)
            return (.conserveCarbon,
                    "1 usable Gemini account (\(Int(totalRemaining.rounded()))% left over \(daysStr)d = ~\(budgetStr)%/day budget).",
                    dailyBudget)
        }
        if dailyBudget >= abundantDailyThreshold {
            return (.abundantCarbon,
                    "Healthy Gemini Carbon runway (~\(Int(dailyBudget.rounded()))%/day).",
                    dailyBudget)
        }
        return (.balanced,
                "\(usable.count) usable Gemini account (\(Int(totalRemaining.rounded()))% left, ~\(Int(dailyBudget.rounded()))%/day).",
                dailyBudget)
    }

    private static func route(for kind: ClaudeTaskKind, mode: ClaudeOperatingMode,
                              gemini: [AntigravityAccountState],
                              mythos: [ClaudeAllocationSummary.ClaudePoolAccount],
                              opusPool: [ClaudeAllocationSummary.ClaudePoolAccount],
                              glance: GlanceSwitchSummary) -> ClaudeTaskRoute {
        let usableGemini = gemini.first(where: \.isUsableForCarbon)
        let usableFlash = gemini.first(where: \.isUsableForFlash)
        let usableMythos = mythos.first(where: \.rank.isUsable)
        let usableOpus = opusPool.first(where: \.rank.isUsable) ?? mythos.first(where: \.rank.isUsable)

        switch kind {
        case .design, .trackA:
            if mode != .carbonExhausted, gemini.isEmpty || usableGemini != nil {
                let acct = usableGemini?.file.displayLabel
                return ClaudeTaskRoute(
                    task: kind.rawValue, provider: "antigravity",
                    model: "gemini-4-carbon-high", effort: "high",
                    command: "agy --model gemini-4-carbon-high --effort high",
                    accountLabel: acct, accountFolder: nil,
                    reason: mode == .conserveCarbon
                        ? "Reserved strictly for novel math/CV architecture & diff sign-off"
                        : "Primary Tier-1 frontier brain"
                )
            }
            if let m = usableMythos, let modelId = m.capabilities.uncappedMythosModel {
                return ClaudeTaskRoute(
                    task: kind.rawValue, provider: "claude",
                    model: modelId, effort: "xhigh",
                    command: "claude-pool --tier1 -p",
                    accountLabel: m.rank.account.label, accountFolder: m.rank.account.folder,
                    reason: "Gemini Carbon exhausted; uncapped Mythos Tier-1 brain active (no refusal_fallback)"
                )
            }
            if glance.anyAvailableNow {
                return ClaudeTaskRoute(
                    task: kind.rawValue, provider: "codex",
                    model: "gpt-6.2-astra", effort: "ultra",
                    command: "codex --model gpt-6.2-astra",
                    accountLabel: "codex", accountFolder: nil,
                    reason: "Gemini & Mythos unavailable; Astra 6.2 available"
                )
            }
            return opusFallbackRoute(kind: kind, opus: usableOpus,
                                     reason: "All Tier-1 pools cooling down; guarded Opus 5.5 fallback")

        case .trackB:
            if mode == .abundantCarbon, let g = usableGemini, usableOpus == nil {
                return ClaudeTaskRoute(
                    task: kind.rawValue, provider: "antigravity",
                    model: "gemini-4-carbon-high", effort: "high",
                    command: "agy --model gemini-4-carbon-high --effort high",
                    accountLabel: g.file.displayLabel, accountFolder: nil,
                    reason: "Abundant Carbon runway"
                )
            }
            return opusFallbackRoute(
                kind: kind, opus: usableOpus,
                reason: "Structured autoresearch/sweep routed to AST-guarded Opus 5.5 pool (0 Carbon burn, soonest reset first)",
                researchClean: true
            )

        case .review:
            if let active = glance.activeNames.first {
                let model = active == "astra" ? "gpt-6.2-astra" : "gpt-6.2-sol"
                return ClaudeTaskRoute(
                    task: kind.rawValue, provider: "codex",
                    model: model, effort: "low",
                    command: "node ~/.claude/skills/glance-review/glance.mjs review",
                    accountLabel: active, accountFolder: nil,
                    reason: "\(active.capitalized) reviewer switch is ON"
                )
            }
            if let renewed = glance.renewedNames.first {
                let model = renewed == "astra" ? "gpt-6.2-astra" : "gpt-6.2-sol"
                return ClaudeTaskRoute(
                    task: kind.rawValue, provider: "codex",
                    model: model, effort: "low",
                    command: "claude-pool --glance-auto-reenable && node ~/.claude/skills/glance-review/glance.mjs review",
                    accountLabel: renewed, accountFolder: nil,
                    reason: "\(renewed.capitalized) cooldown window passed — ready to auto-reenable"
                )
            }
            return opusFallbackRoute(
                kind: kind, opus: usableOpus,
                reason: "Astra & Sol switched off until reset; routed to Claude adversarial review pool"
            )

        case .scout:
            if gemini.isEmpty || usableFlash != nil {
                return ClaudeTaskRoute(
                    task: kind.rawValue, provider: "antigravity",
                    model: "gemini-3.8-flash-high", effort: "high",
                    command: "invoke_subagent(Model: \"flash\")",
                    accountLabel: usableFlash?.file.displayLabel, accountFolder: nil,
                    reason: "Uses separate Gemini Flash quota bucket (0 Carbon High burn)"
                )
            }
            return opusFallbackRoute(kind: kind, opus: usableOpus,
                                     reason: "Gemini Flash unavailable; routed to Claude pool")

        case .mule:
            return opusFallbackRoute(
                kind: kind, opus: usableOpus,
                reason: "Mechanical test/build/log/plumbing loop routed to soonest-resetting non-Mythos Claude account"
            )
        }
    }

    private static func opusFallbackRoute(kind: ClaudeTaskKind,
                                          opus: ClaudeAllocationSummary.ClaudePoolAccount?,
                                          reason: String,
                                          researchClean: Bool = false) -> ClaudeTaskRoute {
        let model = opus?.capabilities.opusModel ?? "claude-opus-5-5"
        let flag = researchClean ? " --research-clean" : ""
        return ClaudeTaskRoute(
            task: kind.rawValue,
            provider: "claude",
            model: model,
            effort: "xhigh",
            command: "claude-pool\(flag) -p",
            accountLabel: opus?.rank.account.label,
            accountFolder: opus?.rank.account.folder,
            reason: reason
        )
    }

    static func shortRelative(_ date: Date, now: Date) -> String {
        let delta = date.timeIntervalSince(now)
        if delta <= 0 { return "now" }
        let posix = Locale(identifier: "en_US_POSIX")
        if delta >= 86_400 {
            return String(format: "%.1fd", locale: posix, delta / 86_400)
        }
        if delta >= 3_600 {
            return String(format: "%.1fh", locale: posix, delta / 3_600)
        }
        return "\(max(1, Int((delta / 60).rounded())))m"
    }

    // MARK: Formatting (CLI & JSON)

    static func formatText(_ summary: ClaudeAllocationSummary) -> String {
        var lines: [String] = []
        lines.append("mode: \(summary.mode.rawValue) (\(summary.mode.title))")
        lines.append("why:  \(summary.modeReason)")
        lines.append("workstation carbon concurrency cap: \(summary.workstationCarbonCap) | reviewer quiet interval: \(summary.reviewerQuietForceHours)h")

        lines.append("")
        lines.append("gemini / antigravity accounts:")
        if summary.geminiAccounts.isEmpty {
            lines.append("  (none recorded yet — runs automatically on next Antigravity statusLine render)")
        } else {
            for state in summary.geminiAccounts {
                let reset = state.carbonResetsAt.map { "resets in " + shortRelative($0, now: summary.now) } ?? "no reset time"
                let est = state.carbonEstimatedRenewal ? " (renewed, estimated)" : ""
                let plan = state.file.planTier.map { " [\($0)]" } ?? ""
                lines.append("  - \(state.file.displayLabel)\(plan): carbon \(Int(state.carbonRemainingPercent.rounded()))% left\(est), flash \(Int(state.flashRemainingPercent.rounded()))% left (\(reset))")
            }
        }

        lines.append("")
        lines.append("claude tier-1 brain (reserved out of mechanical pool):")
        if summary.tier1MythosAccounts.isEmpty {
            lines.append("  (no uncapped claude-mythos-* catalog detected)")
        } else {
            for acct in summary.tier1MythosAccounts {
                let headroom = acct.rank.bindingHeadroom.map { "\(Int($0.rounded()))% left" } ?? "unknown"
                let model = acct.capabilities.uncappedMythosModel ?? "claude-mythos-5-2"
                lines.append("  - \(acct.rank.account.label) (\(model)): \(acct.rank.isUsable ? "usable" : "limited"), \(headroom)")
            }
        }

        lines.append("")
        lines.append("claude opus 5.5 worker & track-b pool (soonest reset first):")
        if summary.opusPoolAccounts.isEmpty {
            lines.append("  (none)")
        } else {
            for (idx, acct) in summary.opusPoolAccounts.enumerated() {
                let headroom = acct.rank.bindingHeadroom.map { "\(Int($0.rounded()))% left" } ?? "unknown"
                let reset = acct.rank.weeklyResetsAt.map { "resets in " + shortRelative($0, now: summary.now) } ?? "no reset"
                lines.append("  \(idx + 1). \(acct.rank.account.label): \(acct.rank.isUsable ? "usable" : "limited"), \(headroom) (\(reset))")
            }
        }

        lines.append("")
        lines.append("codex / glance reviewers:")
        if !summary.glance.installed {
            lines.append("  (glance.mjs not installed)")
        } else {
            for entry in summary.glance.entries {
                if entry.on {
                    lines.append("  - \(entry.name): ON")
                } else if entry.renewedReady {
                    lines.append("  - \(entry.name): READY TO AUTO-REENABLE (cooldown window passed)")
                } else {
                    let wait = entry.resetsAt.map { "resets in " + shortRelative($0, now: summary.now) } ?? (entry.note ?? "switched off")
                    lines.append("  - \(entry.name): OFF (\(wait))")
                }
            }
        }

        lines.append("")
        lines.append("active task routing:")
        for kind in [ClaudeTaskKind.design, .trackB, .review, .scout, .mule] {
            if let r = summary.routes[kind] {
                let who = r.accountLabel.map { " [\($0)]" } ?? ""
                lines.append("  \(kind.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0)) -> \(r.provider):\(r.model) (\(r.effort))\(who) — \(r.reason)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func formatJSON(_ summary: ClaudeAllocationSummary, onlyTask: ClaudeTaskKind? = nil) -> String {
        if let onlyTask, let route = summary.routes[onlyTask],
           let data = try? ClaudeJSON.encoder().encode(route) {
            return String(decoding: data, as: UTF8.self)
        }
        let routesDict = Dictionary(uniqueKeysWithValues: summary.routes.map { ($0.key.rawValue, [
            "provider": $0.value.provider,
            "model": $0.value.model,
            "effort": $0.value.effort,
            "command": $0.value.command,
            "account_label": $0.value.accountLabel as Any,
            "account_folder": $0.value.accountFolder as Any,
            "reason": $0.value.reason
        ]) })
        let payload: [String: Any] = [
            "mode": summary.mode.rawValue,
            "mode_title": summary.mode.title,
            "why": summary.modeReason,
            "workstation_carbon_cap": summary.workstationCarbonCap,
            "reviewer_quiet_force_hours": summary.reviewerQuietForceHours,
            "gemini_daily_budget_percent": summary.geminiDailyBudgetPercent as Any,
            "gemini_accounts": summary.geminiAccounts.map { state in
                [
                    "label": state.file.displayLabel,
                    "email": state.file.email as Any,
                    "plan_tier": state.file.planTier as Any,
                    "carbon_remaining_percent": state.carbonRemainingPercent,
                    "flash_remaining_percent": state.flashRemainingPercent,
                    "carbon_usable": state.isUsableForCarbon,
                    "carbon_estimated_renewal": state.carbonEstimatedRenewal,
                    "carbon_resets_at": state.carbonResetsAt.map(ClaudeDate.format) as Any
                ]
            },
            "tier1_mythos_accounts": summary.tier1MythosAccounts.map { acct in
                [
                    "label": acct.rank.account.label,
                    "folder": acct.rank.account.folder,
                    "model": acct.capabilities.uncappedMythosModel as Any,
                    "usable": acct.rank.isUsable,
                    "headroom_percent": acct.rank.bindingHeadroom as Any
                ]
            },
            "opus_pool_accounts": summary.opusPoolAccounts.map { acct in
                [
                    "label": acct.rank.account.label,
                    "folder": acct.rank.account.folder,
                    "model": acct.capabilities.opusModel,
                    "usable": acct.rank.isUsable,
                    "headroom_percent": acct.rank.bindingHeadroom as Any,
                    "weekly_resets_at": acct.rank.weeklyResetsAt.map(ClaudeDate.format) as Any
                ]
            },
            "glance": [
                "installed": summary.glance.installed,
                "active": summary.glance.activeNames,
                "renewed_ready": summary.glance.renewedNames,
                "earliest_reset": summary.glance.earliestReset.map(ClaudeDate.format) as Any
            ],
            "routes": routesDict
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
