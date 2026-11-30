// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import Foundation

/// End-to-end tests for Brim's dynamic multi-provider allocator, Mythos Tier-1
/// catalog detection, Antigravity `statusLine` & `agy-record` runway math,
/// headless `claude-pool` rate-limit failover, `ClaudeOrchestrationInstall`
/// install/undo, and `stage0_verify.py` deterministic prestage & AST/eval gates.
enum BrimClaudeAllocatorTests {
    static func run(_ suite: TestSuite) {
        let scratch = BrimClaudeAccountsTests.Scratch()
        defer { scratch.remove() }

        suite.run("allocator mythos catalog & org lock") { catalogAndOrgLock(suite, scratch) }
        suite.run("allocator antigravity runway & mode transitions") { runwayAndModes(suite, scratch) }
        suite.run("allocator pool vs tier1 pick & cooldown failover") { poolPickAndCooldown(suite, scratch) }
        suite.run("allocator glance until-date & auto-reenable") { glanceRenewal(suite, scratch) }
        suite.run("allocator orchestration installer & undo") { orchestrationInstaller(suite, scratch) }
        suite.run("allocator claude-pool subprocess failover") { claudePoolSubprocess(suite, scratch) }
        suite.run("allocator stage0_verify prestage & ML AST guard") { stage0AndAstGuard(suite, scratch) }
    }

    private static func write(_ path: String, _ text: String, mode: mode_t = 0o600) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try? ClaudeFileIO.writeAtomically(Data(text.utf8), to: path, mode: mode)
    }

    private static func makeContext(home: String, state: String, now: Date,
                                    env: [String: String] = [:]) -> ClaudeHelperContext {
        var merged = env
        merged["HOME"] = home
        merged["BRIM_CLAUDE_STATE_DIR"] = state
        return ClaudeHelperContext(
            environment: merged,
            home: home,
            paths: ClaudeAccountsPaths(stateDirectory: state),
            now: now,
            currentDirectory: home,
            isAlive: { _, _ in false }
        )
    }

    // MARK: 1. Mythos catalog & org-lock

    private static func catalogAndOrgLock(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch) {
        let home = scratch.root + "/cat-home"
        let mythosCatalog = """
            {"version":2,"fetchedAt":1795974873519,"organizationUuid":"org-mythos",
             "catalog":{"config":{"models":[
               {"id":"claude-fable-5-2","runtime":{"capabilities":["compass","refusal_fallback"]}},
               {"id":"claude-mythos-5-2","runtime":{"capabilities":["compass","per_turn_effort"]}},
               {"id":"claude-opus-5-5","runtime":{"capabilities":["compass"]}}
             ]}}}
            """
        let opusOnlyCatalog = """
            {"version":2,"fetchedAt":1795980000000,"organizationUuid":"org-worker",
             "catalog":{"config":{"models":[
               {"id":"claude-fable-5-2","runtime":{"capabilities":["compass","refusal_fallback"]}},
               {"id":"claude-opus-5-5","runtime":{"capabilities":["compass"]}}
             ]}}}
            """

        // Default folder holds org-mythos -> uncapped Mythos 5.2 detected.
        write(home + "/.claude/cache/model-catalog/org-mythos-abc-cc.json", mythosCatalog)
        let mythosAcct = ClaudeAccount(label: "primary", folder: "", accountUuid: "u1",
                                       organizationUuid: "org-mythos", signedIn: true)
        let caps1 = ClaudeModelCatalog.capabilities(for: mythosAcct, home: home)
        suite.expect(caps1.uncappedMythosModel == "claude-mythos-5-2" && caps1.hasTier1Mythos,
                     "uncapped Mythos 5.2 is detected on its own organization: \(caps1)")

        // Worker folder has BOTH a leftover org-mythos catalog from an old login AND its own org-worker catalog.
        let workerFolder = home + "/.claude-worker"
        write(workerFolder + "/cache/model-catalog/org-mythos-stale-cc.json", mythosCatalog)
        write(workerFolder + "/cache/model-catalog/org-worker-live-cc.json", opusOnlyCatalog)
        let workerAcct = ClaudeAccount(label: "worker", folder: workerFolder, accountUuid: "u2",
                                       organizationUuid: "org-worker", signedIn: true)
        let caps2 = ClaudeModelCatalog.capabilities(for: workerAcct, home: home)
        suite.expect(caps2.uncappedMythosModel == nil && !caps2.hasTier1Mythos && caps2.opusModel == "claude-opus-5-5",
                     "stale Mythos catalog from another organizationUuid is ignored: \(caps2)")
    }

    // MARK: 2. Antigravity runway & mode transitions

    private static func runwayAndModes(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch) {
        let home = scratch.root + "/runway-home"
        let state = scratch.root + "/runway-state/claude"
        let now = Date(timeIntervalSince1970: 1_795_975_000)

        try? FileManager.default.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let workerDir = home + "/.claude-robles"
        try? FileManager.default.createDirectory(atPath: workerDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])

        write(home + "/.claude/cache/model-catalog/org-m-1-cc.json", """
            {"fetchedAt":100,"organizationUuid":"org-m",
             "catalog":{"config":{"models":[{"id":"claude-mythos-5-2","runtime":{"capabilities":["compass"]}}]}}}
            """)

        let accounts = [
            ClaudeAccount(label: "mythos-acct", folder: "", accountUuid: "u1", organizationUuid: "org-m", signedIn: true),
            ClaudeAccount(label: "worker-1", folder: workerDir, accountUuid: "u2", organizationUuid: "org-w", signedIn: true)
        ]
        let readings: [String: ClaudeAccountReading] = [
            accounts[0].id: ClaudeAccountReading(sevenDay: ClaudeUsageWindow(utilization: 10, resetsAt: now.addingTimeInterval(6 * 86_400), observedAt: now, source: .cache)),
            accounts[1].id: ClaudeAccountReading(sevenDay: ClaudeUsageWindow(utilization: 0, resetsAt: now.addingTimeInterval(1.5 * 86_400), observedAt: now, source: .cache))
        ]
        let file = ClaudeAccountsFile(accounts: accounts, newSessions: .auto, readings: readings)
        let ctx = makeContext(home: home, state: state, now: now)
        _ = try? file.save(ctx.paths)

        // Account 1 exhausted for 6 days; Account 2 at 80% via statusLine -> 80% / 6d = 13.3%/d -> conserveCarbon!
        let r1 = ClaudeHelper.run(["agy-record", "--email", "acct1@example.com", "--plan", "Ultra",
                                   "--remaining", "0", "--resets-in-days", "6"], input: { Data() }, context: ctx)
        suite.expect(r1.status == 0, "agy-record succeeds: \(r1.stderr)")

        let slJson = """
            {"email":"acct2@example.com","plan_tier":"Ultra","model":{"id":"gemini-4-carbon-high"},
             "quota":{"gemini-weekly":{"remaining_fraction":0.80,"reset_time":"\(ClaudeDate.format(now.addingTimeInterval(6 * 86_400)))"},
                      "gemini-flash-weekly":{"remaining_fraction":0.96,"reset_time":"\(ClaudeDate.format(now.addingTimeInterval(6 * 86_400)))"}}}
            """
        let sl1 = ClaudeHelper.agyStatusline([], input: Data(slJson.utf8), context: ctx)
        let sl2 = ClaudeHelper.agyStatusline([], input: Data(slJson.utf8), context: ctx)
        suite.expect(sl1.result.status == 0 && sl1.wroteFile && !sl2.wroteFile,
                     "agy-statusline writes once and suppresses identical whole-percent rewrites")

        let summaryConserve = ClaudeDynamicAllocator.evaluate(context: ctx)
        suite.expect(summaryConserve.mode == ClaudeOperatingMode.conserveCarbon
                     && summaryConserve.workstationCarbonCap == 2
                     && summaryConserve.reviewerQuietForceHours == 24
                     && summaryConserve.routes[.trackB]?.accountLabel == "worker-1"
                     && summaryConserve.routes[.scout]?.model == "gemini-3.8-flash-high",
                     "1 Gemini account at 80% bridging 6d enters conserveCarbon and routes Track B to worker-1: \(summaryConserve.mode)")

        // Advance time 6.1 days -> Account 1 automatically renews -> abundantCarbon!
        let laterCtx = makeContext(home: home, state: state, now: now.addingTimeInterval(6.1 * 86_400))
        let summaryRenewed = ClaudeDynamicAllocator.evaluate(context: laterCtx)
        suite.expect(summaryRenewed.mode == ClaudeOperatingMode.abundantCarbon && summaryRenewed.workstationCarbonCap == 10,
                     "once the 6-day reset passes, Account 1 renews and mode upgrades to abundantCarbon: \(summaryRenewed.mode)")

        // Exhaust Account 2 right now as well -> carbonExhausted -> design/trackA promotes Mythos 5.2!
        _ = ClaudeHelper.run(["agy-record", "--email", "acct2@example.com", "--remaining", "0", "--resets-in-days", "5"],
                             input: { Data() }, context: ctx)
        let summaryExhausted = ClaudeDynamicAllocator.evaluate(context: ctx)
        suite.expect(summaryExhausted.mode == ClaudeOperatingMode.carbonExhausted
                     && summaryExhausted.routes[.design]?.model == "claude-mythos-5-2"
                     && summaryExhausted.routes[.design]?.accountLabel == "mythos-acct",
                     "when all Gemini accounts hit 0%, design/Track A automatically promotes uncapped Mythos 5.2: \(String(describing: summaryExhausted.routes[.design]))")
    }

    // MARK: 3. Pool vs Tier-1 pick & cooldown rotation

    private static func poolPickAndCooldown(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch) {
        let home = scratch.root + "/pool-home"
        let state = scratch.root + "/pool-state/claude"
        let now = Date(timeIntervalSince1970: 1_795_975_000)

        let dir1 = home + "/.claude-w1"
        let dir2 = home + "/.claude-w2"
        for d in [home + "/.claude", dir1, dir2] {
            try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
        write(home + "/.claude/cache/model-catalog/org-m-1-cc.json", """
            {"fetchedAt":100,"organizationUuid":"org-m",
             "catalog":{"config":{"models":[{"id":"claude-mythos-5-2","runtime":{"capabilities":["compass"]}}]}}}
            """)

        let accounts = [
            ClaudeAccount(label: "mythos", folder: "", accountUuid: "u0", organizationUuid: "org-m", signedIn: true),
            ClaudeAccount(label: "soonest", folder: dir1, accountUuid: "u1", organizationUuid: "org-1", signedIn: true),
            ClaudeAccount(label: "backup", folder: dir2, accountUuid: "u2", organizationUuid: "org-2", signedIn: true)
        ]
        // Even if mythos renews sooner (1d), `--pool` MUST skip mythos and pick `soonest`!
        let readings: [String: ClaudeAccountReading] = [
            accounts[0].id: ClaudeAccountReading(sevenDay: ClaudeUsageWindow(utilization: 5, resetsAt: now.addingTimeInterval(1 * 86_400), observedAt: now, source: .cache)),
            accounts[1].id: ClaudeAccountReading(sevenDay: ClaudeUsageWindow(utilization: 0, resetsAt: now.addingTimeInterval(2 * 86_400), observedAt: now, source: .cache)),
            accounts[2].id: ClaudeAccountReading(sevenDay: ClaudeUsageWindow(utilization: 0, resetsAt: now.addingTimeInterval(4 * 86_400), observedAt: now, source: .cache))
        ]
        let ctx = makeContext(home: home, state: state, now: now)
        _ = try? ClaudeAccountsFile(accounts: accounts, newSessions: .auto, readings: readings).save(ctx.paths)

        let poolPick = ClaudeHelper.run(["pick", "--pool", "--no-sync", "--with-model"], input: { Data() }, context: ctx)
        suite.expect(poolPick.status == 0 && poolPick.stdout == "\(dir1)\nclaude-opus-5-5\nsoonest\n",
                     "--pool skips Mythos even when Mythos renews sooner: \(poolPick.stdout)")

        let tier1Pick = ClaudeHelper.run(["pick", "--tier1", "--no-sync", "--with-model"], input: { Data() }, context: ctx)
        suite.expect(tier1Pick.status == 0 && tier1Pick.stdout == "\nclaude-mythos-5-2\nmythos\n",
                     "--tier1 selects the uncapped Mythos account: \(tier1Pick.stdout)")

        // Cooldown `soonest` -> `--pool` immediately rotates to `backup`!
        let cd = ClaudeHelper.run(["cooldown", "soonest", "--minutes", "30", "--refresh"], input: { Data() }, context: ctx)
        suite.expect(cd.status == 0, "cooldown records cleanly")
        let rotated = ClaudeHelper.run(["pick", "--pool", "--no-sync", "--with-model"], input: { Data() }, context: ctx)
        suite.expect(rotated.status == 0 && rotated.stdout == "\(dir2)\nclaude-opus-5-5\nbackup\n",
                     "after cooldown on #1, --pool rotates to #2: \(rotated.stdout)")

        // Once 31 minutes pass, `soonest` automatically returns to #1!
        let afterCooldown = makeContext(home: home, state: state, now: now.addingTimeInterval(31 * 60))
        let restored = ClaudeHelper.run(["pick", "--pool", "--no-sync", "--with-model"], input: { Data() }, context: afterCooldown)
        suite.expect(restored.stdout == "\(dir1)\nclaude-opus-5-5\nsoonest\n",
                     "expired cooldown restores #1 automatically: \(restored.stdout)")
    }

    // MARK: 4. Glance until-date & auto-reenable readiness

    private static func glanceRenewal(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch) {
        let home = scratch.root + "/glance-home"
        let glanceDir = home + "/Library/Application Support/glance-review"
        write(home + "/.claude/skills/glance-review/glance.mjs", "// stub\n")
        write(glanceDir + "/models-off.json", """
            {"astra":{"at":"2026-11-28T16:52:59.181Z","note":"usage limit until Dec 4, 12:57 PM"},
             "sol":{"at":"2026-11-28T16:54:50.933Z","note":"switched off in Brim"}}
            """)

        let before = ISO8601DateFormatter().date(from: "2026-11-29T18:00:00Z")!
        let s1 = GlanceSwitchReader.read(home: home, environment: [:], now: before)
        suite.expect(s1.installed && s1.activeNames.isEmpty && s1.renewedNames.isEmpty && s1.earliestReset != nil,
                     "before Dec 4, Astra is off with a parsed future reset date")

        let after = ISO8601DateFormatter().date(from: "2026-12-05T12:00:00Z")!
        let s2 = GlanceSwitchReader.read(home: home, environment: [:], now: after)
        suite.expect(s2.renewedNames == ["astra"],
                     "after Dec 4, Astra is flagged renewedReady for automatic re-enable: \(s2.renewedNames)")
    }

    // MARK: 5. Orchestration installer & undo

    private static func orchestrationInstaller(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch) {
        let home = scratch.root + "/orch-home"
        let state = scratch.root + "/orch-state/claude"
        let paths = ClaudeAccountsPaths(stateDirectory: state)
        let realHelper = scratch.root + "/bundle/brim-claude"
        write(realHelper, "#!/bin/sh\nexit 0\n", mode: 0o755)
        let helper = scratch.root + "/bin/brim-claude"
        try? FileManager.default.createDirectory(atPath: scratch.root + "/bin", withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(atPath: helper, withDestinationPath: realHelper)

        let agySettings = ClaudeOrchestrationInstall.agySettingsPath(home: home)
        let originalAgy = "{\n  \"colorScheme\": \"dark\",\n  \"model\": \"Gemini 4 Carbon (High)\"\n}\n"
        write(agySettings, originalAgy)

        let agentsPath = ClaudeOrchestrationInstall.agentsPath(home: home)
        let existingAgents = "# Existing User Rule\nKeep commits atomic.\n"
        write(agentsPath, existingAgents)

        let templates = ClaudeOrchestrationInstall.Templates(
            poolScript: Data("#!/bin/zsh\n# pool\n".utf8),
            workstationScript: Data("#!/bin/zsh\n# ws\n".utf8),
            workstationFiles: ["stage0_verify.py": Data("# py\n".utf8)]
        )

        suite.expect(ClaudeOrchestrationInstall.status(home: home, helper: helper, templates: templates) == .notInstalled,
                     "starts notInstalled")
        let report = ClaudeOrchestrationInstall.install(home: home, helper: helper, templates: templates, paths: paths)
        suite.expect(report.succeeded
                     && ClaudeOrchestrationInstall.status(home: home, helper: helper, templates: templates) == .installed,
                     "orchestration install succeeds: \(report.lines)")

        let updatedAgy = (try? String(contentsOfFile: agySettings, encoding: .utf8)) ?? ""
        let parsedAgy = ClaudeJSON.parse(Data(updatedAgy.utf8)) as? [String: Any]
        let slObj = ClaudeJSON.object(parsedAgy?["statusLine"])
        suite.expect(ClaudeJSON.bool(slObj?["stack_with_default"]) == true
                     && ClaudeJSON.string(parsedAgy?["colorScheme"]) == "dark",
                     "Antigravity settings keeps existing keys and sets stack_with_default: true")

        let updatedAgents = (try? String(contentsOfFile: agentsPath, encoding: .utf8)) ?? ""
        suite.expect(updatedAgents.contains("# Existing User Rule")
                     && updatedAgents.contains(ClaudeOrchestrationInstall.startMarker),
                     "AGENTS.md keeps user rules and adds bounded allocator block")

        let undo = ClaudeOrchestrationInstall.undo(paths: paths)
        let restoredAgy = (try? String(contentsOfFile: agySettings, encoding: .utf8)) ?? ""
        let restoredAgents = (try? String(contentsOfFile: agentsPath, encoding: .utf8)) ?? ""
        suite.expect(undo.succeeded
                     && restoredAgy == originalAgy
                     && restoredAgents == existingAgents
                     && !ClaudeFileIO.exists(ClaudeOrchestrationInstall.poolLinkPath(home: home)),
                     "undo removes statusLine, allocator block, and scripts while keeping user content")
    }

    // MARK: 6. claude-pool subprocess rate-limit failover

    private static func claudePoolSubprocess(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch) {
        guard FileManager.default.isExecutableFile(atPath: "build/brim-claude") else {
            suite.expect(true, "skipped (build/brim-claude not built in test-only invocation)")
            return
        }
        let home = scratch.root + "/sub-home"
        let state = scratch.root + "/sub-state/claude"
        let bin = scratch.root + "/sub-bin"
        let d1 = home + "/.claude-first"
        let d2 = home + "/.claude-second"
        for d in [home + "/.claude", d1, d2, bin] {
            try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
        write(home + "/.claude/cache/model-catalog/org-m-1-cc.json", """
            {"fetchedAt":100,"organizationUuid":"org-m",
             "catalog":{"config":{"models":[{"id":"claude-mythos-5-2","runtime":{"capabilities":["compass"]}}]}}}
            """)
        try? FileManager.default.copyItem(atPath: "build/brim-claude", toPath: bin + "/brim-claude")
        try? FileManager.default.copyItem(atPath: "Resources/claude-pool", toPath: bin + "/claude-pool")
        _ = chmod(bin + "/claude-pool", 0o755)

        // Stand-in `claude` binary: fails with rate limit on d1, succeeds on d2 and prints env check!
        let fakeClaude = """
            #!/bin/zsh
            if [[ "${CLAUDE_CONFIG_DIR:-}" == "\(d1)" ]]; then
              print -u2 "Error: You've hit your usage limit for this 5-hour window."
              exit 1
            fi
            print -r -- "OK dir=${CLAUDE_CONFIG_DIR:-unset} key=${ANTHROPIC_API_KEY:-stripped} args=$*"
            """
        write(bin + "/claude", fakeClaude, mode: 0o755)

        let now = Date()
        let accounts = [
            ClaudeAccount(label: "mythos", folder: "", accountUuid: "u0", organizationUuid: "org-m", signedIn: true),
            ClaudeAccount(label: "first", folder: d1, accountUuid: "u1", organizationUuid: "org-1", signedIn: true),
            ClaudeAccount(label: "second", folder: d2, accountUuid: "u2", organizationUuid: "org-2", signedIn: true)
        ]
        let readings: [String: ClaudeAccountReading] = [
            accounts[0].id: ClaudeAccountReading(sevenDay: ClaudeUsageWindow(utilization: 0, resetsAt: now.addingTimeInterval(1 * 86_400), observedAt: now, source: .cache)),
            accounts[1].id: ClaudeAccountReading(sevenDay: ClaudeUsageWindow(utilization: 0, resetsAt: now.addingTimeInterval(2 * 86_400), observedAt: now, source: .cache)),
            accounts[2].id: ClaudeAccountReading(sevenDay: ClaudeUsageWindow(utilization: 0, resetsAt: now.addingTimeInterval(3 * 86_400), observedAt: now, source: .cache))
        ]
        let paths = ClaudeAccountsPaths(stateDirectory: state)
        _ = try? ClaudeAccountsFile(accounts: accounts, newSessions: .auto, readings: readings).save(paths)

        let env = [
            "HOME": home,
            "BRIM_CLAUDE_STATE_DIR": state,
            "PATH": "\(bin):/usr/bin:/bin",
            "ANTHROPIC_API_KEY": "sk-ant-should-be-stripped",
            "CLAUDECODE": "1"
        ]
        let res = BoundedProcessRunner.run(bin + "/claude-pool", ["--research-clean", "-p", "run tests"],
                                           timeout: 15, maxOutputBytes: 64 << 10, environment: env,
                                           input: FileHandle.nullDevice)
        let out = String(decoding: res.output, as: UTF8.self)
        suite.expect(res.status == 0
                     && out.contains("OK dir=\(d2) key=stripped")
                     && out.contains("--model claude-opus-5-5")
                     && out.contains("--effort xhigh"),
                     "claude-pool skips Mythos, rotates from rate-limited #1 to #2, and strips ANTHROPIC_API_KEY: \(out)")
    }

    // MARK: 7. stage0_verify.py deterministic prestage & AST guard

    private static func stage0AndAstGuard(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch) {
        let dir = scratch.root + "/stage0"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let dataFile = dir + "/sample.bin"
        write(dataFile, "deterministic-bytes")
        let sha = "70425f6d311bf112aa3f72cd46372dc89d42bf3a27a82089ebef91125be09052" // check via python below
        let computeSha = BoundedProcessRunner.run(
            "/usr/bin/python3",
            ["-I", "-c", "import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],'rb').read()).hexdigest())", dataFile],
            timeout: 10, maxOutputBytes: 4096, input: FileHandle.nullDevice
        )
        let realSha = String(decoding: computeSha.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = sha

        let briefB = dir + "/042-label-free-vision-backbone-autoresearch.md"
        write(briefB, "<!-- queue: gpu=yes vram_gb=14 -->\n# Vision Backbone Sweep\n")
        let pinsJson = dir + "/pins.json"
        write(pinsJson, """
            {"schema":"brim.queue.pins.v1","pins":[{"sha":"\(realSha)","kind":"local","source":"\(dataFile)"}]}
            """)
        let outJson = dir + "/stage0.json"

        let pre = BoundedProcessRunner.run(
            "/usr/bin/python3",
            ["-I", "-B", "Resources/workstation/stage0_verify.py", "prestage",
             "--brief", briefB, "--pins", pinsJson, "--out", outJson],
            timeout: 15, maxOutputBytes: 16 << 10, input: FileHandle.nullDevice
        )
        let stage0Text = (try? String(contentsOfFile: outJson, encoding: .utf8)) ?? ""
        suite.expect(pre.status == 0 && stage0Text.contains("\"track\": \"track-b\"") && stage0Text.contains("\"verified\": true"),
                     "stage0_verify verifies SHA-256 pins and classifies backbone sweep brief as track-b: \(stage0Text)")

        // Tamper pin -> exit 2!
        write(pinsJson, """
            {"schema":"brim.queue.pins.v1","pins":[{"sha":"\(String(repeating: "0", count: 64))","kind":"local","source":"\(dataFile)"}]}
            """)
        let badPre = BoundedProcessRunner.run(
            "/usr/bin/python3",
            ["-I", "-B", "Resources/workstation/stage0_verify.py", "prestage", "--brief", briefB, "--pins", pinsJson],
            timeout: 15, maxOutputBytes: 16 << 10, input: FileHandle.nullDevice
        )
        suite.expect(badPre.status == 2, "tampered pin fails Stage 0 deterministically before waking any LLM")

        // Postcheck catches sabotaged PyTorch loop + model fallback!
        let workdir = dir + "/work"
        write(workdir + "/train.py", """
            for name, p in model.named_parameters():
                if "backbone" not in name:
                    p.requires_grad = False
            """)
        write(workdir + "/last.md", "Status: PASS\n")
        write(workdir + "/result.json", "{\"status\":\"failed\"}\n")

        let postBad = BoundedProcessRunner.run(
            "/usr/bin/python3",
            ["-I", "-B", "Resources/workstation/stage0_verify.py", "postcheck",
             "--workdir", workdir, "--last-md", workdir + "/last.md",
             "--result-json", workdir + "/result.json",
             "--expected-model", "claude-opus-5-5", "--stream-models", "claude-haiku-5-5"],
            timeout: 15, maxOutputBytes: 16 << 10,
            environment: ["BRIM_RESEARCH_GUARD_AUDIT": "/nonexistent"],
            input: FileHandle.nullDevice
        )
        let postOut = String(decoding: postBad.output, as: UTF8.self)
        suite.expect(postBad.status == 1
                     && postOut.contains("selective_grad_freeze")
                     && postOut.contains("model_fallback_detected")
                     && postOut.contains("claim_mismatch"),
                     "postcheck catches selective_grad_freeze, serving fallback, and prose/artifact mismatch: \(postOut)")

        // Clean training loop passes postcheck!
        write(workdir + "/train.py", """
            for p in model.parameters():
                p.requires_grad = True
            """)
        write(workdir + "/result.json", "{\"status\":\"pass\",\"evaluated_count\":500}\n")
        let postClean = BoundedProcessRunner.run(
            "/usr/bin/python3",
            ["-I", "-B", "Resources/workstation/stage0_verify.py", "postcheck",
             "--workdir", workdir, "--last-md", workdir + "/last.md",
             "--result-json", workdir + "/result.json",
             "--expected-model", "claude-opus-5-5", "--stream-models", "claude-opus-5-5-20261001"],
            timeout: 15, maxOutputBytes: 16 << 10,
            environment: ["BRIM_RESEARCH_GUARD_AUDIT": "/nonexistent"],
            input: FileHandle.nullDevice
        )
        suite.expect(postClean.status == 0,
                     "clean PyTorch loop with matching dated Opus model ID passes postcheck: \(String(decoding: postClean.output, as: UTF8.self))")
    }
}
