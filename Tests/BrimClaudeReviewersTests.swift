// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import Foundation

/// The ✨ tab's code reviewers card (ClaudeReviewers): where glance.mjs and
/// its switch live, the commands Brim runs, how node is found, what each
/// glance.mjs answer reads as, the card's words, and the watcher end to end
/// on a fake glance.mjs in a temporary home: a flip from the card and a flip
/// from a terminal both reach it, without a timer.
///
/// One check runs the real glance.mjs when this Mac has the skill, always
/// with GLANCE_HOME in a temporary folder, so the real switch is never read
/// or written. It holds Brim to glance.mjs's JSON.
enum BrimClaudeReviewersTests {
    static func run(_ suite: TestSuite) {
        let scratch = BrimClaudeAccountsTests.Scratch()
        defer { scratch.remove() }
        suite.run("claude-reviewers paths and commands") { pathsAndCommands(suite) }
        suite.run("claude-reviewers node lookup") { nodeLookup(suite, scratch) }
        suite.run("claude-reviewers readings") { readings(suite) }
        suite.run("claude-reviewers words") { words(suite) }
        let node = ClaudeReviewers.node(in: ClaudeReviewers.nodeFolders(path: ProcessInfo.processInfo.environment["PATH"],
                                                                        toolFolders: []),
                                        isExecutable: FileManager.default.isExecutableFile(atPath:))
        guard let node else {
            suite.run("claude-reviewers runs (no node on this Mac)") { suite.expect(true, "skipped") }
            return
        }
        suite.run("claude-reviewers runs a script") { runs(suite, scratch, node: node) }
        suite.run("claude-reviewers watcher") { watcher(suite, scratch, node: node) }
        suite.run("claude-reviewers real glance.mjs") { realGlance(suite, scratch, node: node) }
    }

    // MARK: Fixtures

    private static func write(_ path: String, _ text: String) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try? Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private static func read(_ path: String) -> String {
        (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }

    /// A stand-in for glance.mjs with the same commands and file: `models`,
    /// `on <name>` and `off <name> --note <why>`, `--json`, models-off.json
    /// in GLANCE_HOME written to a temporary file and renamed in, and errors
    /// on stderr with exit 2. It counts its runs in GLANCE_HOME/runs.
    private static let fakeGlance = #"""
    import fs from 'node:fs'; import path from 'node:path';
    const MODELS={astra:'gpt-6.2-astra',sol:'gpt-6.2-sol'};
    const home=process.env.GLANCE_HOME; const file=path.join(home,'models-off.json');
    fs.mkdirSync(home,{recursive:true}); fs.appendFileSync(path.join(home,'runs'),'x');
    const read=()=>{try{return JSON.parse(fs.readFileSync(file,'utf8'));}catch(e){if(e.code==='ENOENT')return {};process.stderr.write(file+' is not a JSON object\n');process.exit(2);}};
    const list=off=>Object.entries(MODELS).map(([name,model])=>off[name]?{name,model,on:false,since:off[name].at,note:off[name].note??null}:{name,model,on:true});
    const [cmd,name]=process.argv.slice(2); const note=process.argv.includes('--note')?process.argv[process.argv.indexOf('--note')+1]:null;
    const off=read();
    if(cmd==='on'||cmd==='off'){
      if(!MODELS[name]){process.stderr.write('usage: glance.mjs '+cmd+' astra|sol\n');process.exit(2);}
      if(cmd==='on')delete off[name]; else off[name]={at:'2026-11-28T16:42:54.405Z',note};
      fs.writeFileSync(file+'.tmp',JSON.stringify(off)+'\n'); fs.renameSync(file+'.tmp',file);
    } else if(cmd!=='models'){process.stderr.write('unknown\n');process.exit(2);}
    process.stdout.write(JSON.stringify(list(off))+'\n');
    """#

    /// Waits up to `seconds` for `condition`, checking every 50 ms.
    private static func wait(_ seconds: Double, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            usleep(50_000)
        }
        return condition()
    }

    /// The readings a watcher delivered, in order, safe to read from the test thread.
    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [ClaudeReviewers.Reading] = []
        func append(_ reading: ClaudeReviewers.Reading) { lock.withLock { items.append(reading) } }
        var all: [ClaudeReviewers.Reading] { lock.withLock { items } }
    }

    private static func onStates(_ reading: ClaudeReviewers.Reading?) -> [String: Bool]? {
        guard case .reviewers(let list)? = reading else { return nil }
        return Dictionary(uniqueKeysWithValues: list.map { ($0.name, $0.on) })
    }

    // MARK: Checks

    private static func pathsAndCommands(_ suite: TestSuite) {
        let paths = ClaudeReviewers.Paths(home: "/Users/x", environment: [:])
        suite.expect(paths.script == "/Users/x/.claude/skills/glance-review/glance.mjs", "glance.mjs lives in the skill: \(paths.script)")
        suite.expect(paths.skillFolder == "/Users/x/.claude/skills/glance-review", "the skill folder is the script's")
        suite.expect(paths.glanceHome == "/Users/x/Library/Application Support/glance-review",
                     "the switch lives in glance.mjs's default home: \(paths.glanceHome)")
        suite.expect(ClaudeReviewers.Paths(home: "/Users/x", environment: ["GLANCE_HOME": "/tmp/g"]).glanceHome == "/tmp/g",
                     "GLANCE_HOME moves the home, as it does for glance.mjs")
        suite.expect(ClaudeReviewers.Paths(home: "/Users/x", environment: ["GLANCE_HOME": ""]).glanceHome
                     == "/Users/x/Library/Application Support/glance-review", "an empty GLANCE_HOME is no home")
        suite.expect(ClaudeReviewers.listArguments(script: "/s/glance.mjs") == ["/s/glance.mjs", "models", "--json"],
                     "the list is `models --json`")
        suite.expect(ClaudeReviewers.switchArguments(script: "/s/glance.mjs", name: "astra", on: false)
                     == ["/s/glance.mjs", "off", "astra", "--note", "switched off in Brim", "--json"],
                     "off records that Brim switched it off")
        suite.expect(ClaudeReviewers.switchArguments(script: "/s/glance.mjs", name: "astra", on: true)
                     == ["/s/glance.mjs", "on", "astra", "--json"], "on takes no note")
    }

    private static func nodeLookup(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch) {
        let folders = ClaudeReviewers.nodeFolders(path: "/usr/bin:/opt/homebrew/bin::/bin", toolFolders: ["/h/.volta/bin"])
        suite.expect(folders == ["/opt/homebrew/bin", "/usr/local/bin", "/h/.volta/bin", "/usr/bin", "/bin"],
                     "Homebrew first, then /usr/local, the version managers and the PATH, once each: \(folders)")
        suite.expect(ClaudeReviewers.nodeFolders(path: nil, toolFolders: []) == ["/opt/homebrew/bin", "/usr/local/bin"],
                     "a Finder-launched app without a PATH still looks in Homebrew's folders")
        let found = ClaudeReviewers.node(in: ["/a", "/b", "/c"]) { $0 == "/b/node" || $0 == "/c/node" }
        suite.expect(found == "/b/node", "the first folder holding an executable node wins: \(found ?? "nil")")
        suite.expect(ClaudeReviewers.node(in: ["/a"]) { _ in false } == nil, "no node, no run")
        let environment = ClaudeReviewers.environment(node: "/opt/homebrew/bin/node",
                                                      base: ["PATH": "/usr/bin:/bin", "GLANCE_HOME": "/tmp/g", "HOME": "/Users/x"])
        suite.expect(environment["PATH"] == "/opt/homebrew/bin:/usr/bin:/bin", "node's folder leads the PATH: \(environment["PATH"] ?? "")")
        suite.expect(environment["GLANCE_HOME"] == "/tmp/g" && environment["HOME"] == "/Users/x",
                     "GLANCE_HOME and HOME pass through, so the run and the watch share a home")
        suite.expect(ClaudeReviewers.environment(node: "/n/node", base: [:])["PATH"] == "/n:/usr/bin:/bin:/usr/sbin:/sbin",
                     "an empty environment still gets the system folders")
    }

    private static func readings(_ suite: TestSuite) {
        let json = #"[{"name":"astra","model":"gpt-6.2-astra","on":false,"since":"2026-11-28T16:42:54.405Z","note":"out of credits"},{"name":"sol","model":"gpt-6.2-sol","on":true}]"#
        let reading = ClaudeReviewers.reading(status: 0, output: Data((json + "\n").utf8), timedOut: false)
        let expected: [ClaudeReviewers.Reviewer] = [
            .init(name: "astra", model: "gpt-6.2-astra", on: false, since: "2026-11-28T16:42:54.405Z", note: "out of credits"),
            .init(name: "sol", model: "gpt-6.2-sol", on: true, since: nil, note: nil),
        ]
        suite.expect(reading == .reviewers(expected), "models --json reads as the reviewers: \(reading)")
        suite.expect(expected[0].title == "Astra" && expected[1].title == "Sol", "names read as titles")
        let noisy = ClaudeReviewers.reading(status: 0, output: Data(("warming up\n" + json + "\n").utf8), timedOut: false)
        suite.expect(noisy == .reviewers(expected), "a line before the array does not hide it")
        let nullNote = ClaudeReviewers.reading(status: 0, output: Data(#"[{"name":"astra","model":"m","on":false,"since":"2026-11-28T16:42:54.405Z","note":null}]"#.utf8), timedOut: false)
        suite.expect(nullNote == .reviewers([.init(name: "astra", model: "m", on: false, since: "2026-11-28T16:42:54.405Z", note: nil)]),
                     "off without a note reads")
        let usage = ClaudeReviewers.reading(status: 2, output: Data("usage: glance.mjs off astra|sol [--note why]\n".utf8), timedOut: false)
        suite.expect(usage == .failed("usage: glance.mjs off astra|sol [--note why]"), "a failure shows glance.mjs's own words: \(usage)")
        let broken = ClaudeReviewers.reading(status: 2, output: Data("x\n/h/models-off.json is not a JSON object; fix it or delete it\n\n".utf8),
                                             timedOut: false)
        suite.expect(broken == .failed("/h/models-off.json is not a JSON object; fix it or delete it"),
                     "the last line it printed is the message: \(broken)")
        suite.expect(ClaudeReviewers.reading(status: 1, output: Data(), timedOut: false) == .failed("glance.mjs stopped (exit 1)."),
                     "a silent failure says its exit")
        if case .failed(let message) = ClaudeReviewers.reading(status: 15, output: Data(), timedOut: true) {
            suite.expect(message.contains("15 seconds"), "a run that hangs is stopped and says so: \(message)")
        } else {
            suite.expect(false, "a timed-out run is a failure")
        }
        suite.expect(ClaudeReviewers.reading(status: 0, output: Data("[]\n".utf8), timedOut: false) == .failed("glance.mjs gave no reviewer list."),
                     "an empty list is not a reading")
        suite.expect(ClaudeReviewers.reading(status: 0, output: Data("ok\n".utf8), timedOut: false) == .failed("glance.mjs gave no reviewer list."),
                     "text without the array is not a reading")
        suite.expect(ClaudeReviewers.allOff([expected[0]]) && !ClaudeReviewers.allOff(expected) && !ClaudeReviewers.allOff([]),
                     "all off means every listed reviewer is off")
    }

    private static func words(_ suite: TestSuite) {
        let text = FeatureStrings.claudeAccounts(.enUS)
        suite.expect(text.reviewerOff(since: "Nov 28, 10:42", note: "out of credits") == "Off since Nov 28, 10:42: out of credits",
                     "off with a reason")
        suite.expect(text.reviewerOff(since: "Nov 28, 10:42", note: nil) == "Off since Nov 28, 10:42", "off without a reason")
        suite.expect(text.reviewerOff(since: "Nov 28, 10:42", note: "") == "Off since Nov 28, 10:42", "an empty reason is none")
        suite.expect(text.reviewerOff(since: nil, note: "x") == "Off", "off with no time")
        for value in [text.reviewersTitle, text.reviewersHelp, text.reviewersAllOff, text.reviewerSwitchOffHelp, text.reviewerSwitchOnHelp] {
            suite.expect(!value.isEmpty && !value.contains("%"), "card words are written out: \(value)")
        }
        let utc = TimeZone(identifier: "UTC")!
        let posix = Locale(identifier: "en_US_POSIX")
        let since = ClaudeReviewers.sinceText("2026-11-28T16:42:54.405Z", locale: posix, timeZone: utc)
        suite.expect(since.contains("Nov") && since.contains("28") && since.contains("42") && !since.contains("2026-"),
                     "glance.mjs's time reads as a short date: \(since)")
        suite.expect(ClaudeReviewers.sinceText("2026-11-28T16:42:54Z", locale: posix, timeZone: utc) == since,
                     "a time without fractions reads too")
        suite.expect(ClaudeReviewers.sinceText("yesterday", locale: posix, timeZone: utc) == "yesterday", "text that is no time shows as it is")
    }

    private static func runs(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch, node: String) {
        let script = scratch.folder("runs") + "/glance.mjs"
        write(script, fakeGlance)
        let home = scratch.root + "/runs-home"
        let environment = ClaudeReviewers.environment(node: node, base: ["GLANCE_HOME": home, "HOME": scratch.root])
        let off = ClaudeReviewers.run(node: node, arguments: ClaudeReviewers.switchArguments(script: script, name: "astra", on: false),
                                      environment: environment)
        suite.expect(onStates(off) == ["astra": false, "sol": true], "off astra reads back off: \(off)")
        if case .reviewers(let list) = off {
            suite.expect(list.first?.note == "switched off in Brim", "the note says Brim switched it off")
        }
        suite.expect(read(home + "/models-off.json").contains("\"astra\""), "the switch landed in GLANCE_HOME")
        let on = ClaudeReviewers.run(node: node, arguments: ClaudeReviewers.switchArguments(script: script, name: "astra", on: true),
                                     environment: environment)
        suite.expect(onStates(on) == ["astra": true, "sol": true], "on astra turns it back: \(on)")
        let bad = ClaudeReviewers.run(node: node, arguments: ClaudeReviewers.switchArguments(script: script, name: "nope", on: false),
                                      environment: environment)
        suite.expect(bad == .failed("usage: glance.mjs off astra|sol"), "a refused flip comes back as glance.mjs's message: \(bad)")
    }

    /// The watcher end to end: its first reading, a flip from the card, a
    /// flip made outside Brim (a terminal running glance.mjs), the skill going
    /// away, and no run without an event.
    private static func watcher(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch, node: String) {
        let home = scratch.root + "/watch-home"
        let fakeHome = scratch.folder("watch-user")
        let paths = ClaudeReviewers.Paths(home: fakeHome, environment: ["GLANCE_HOME": home])
        write(paths.script, fakeGlance)
        let nodeFolder = (node as NSString).deletingLastPathComponent
        let inbox = Inbox()
        let watcher = ClaudeReviewersWatcher(paths: paths, environment: ["GLANCE_HOME": home, "HOME": fakeHome, "PATH": nodeFolder],
                                             toolFolders: []) { inbox.append($0) }
        watcher.start()
        suite.expect(wait(10) { onStates(inbox.all.last) == ["astra": true, "sol": true] },
                     "the first reading lists both reviewers on: \(inbox.all)")

        let flipped = Inbox()
        watcher.set("astra", on: false) { flipped.append($0) }
        suite.expect(wait(10) { onStates(flipped.all.first) == ["astra": false, "sol": true] },
                     "a flip from the card reports glance.mjs's answer: \(flipped.all)")

        // A terminal flips it back: glance.mjs's temporary file renamed in.
        let before = inbox.all.count
        let terminal = Process()
        terminal.executableURL = URL(fileURLWithPath: node)
        terminal.arguments = [paths.script, "on", "astra", "--json"]
        terminal.environment = ["GLANCE_HOME": home]
        terminal.standardOutput = FileHandle.nullDevice
        try? terminal.run()
        terminal.waitUntilExit()
        suite.expect(terminal.terminationStatus == 0, "the terminal's glance.mjs ran")
        suite.expect(wait(10) { inbox.all.count > before && onStates(inbox.all.last) == ["astra": true, "sol": true] },
                     "a flip outside Brim reaches the card on its own: \(inbox.all)")

        // Quiet: with no event, nothing runs (no timer).
        _ = wait(1.0) { false }
        let runs = read(home + "/runs").count
        _ = wait(1.5) { false }
        suite.expect(read(home + "/runs").count == runs, "without an event the watcher runs nothing (runs \(runs) -> \(read(home + "/runs").count))")

        // The skill removed: the card hides.
        try? FileManager.default.removeItem(atPath: paths.skillFolder)
        suite.expect(wait(10) { inbox.all.last == .notInstalled }, "removing the skill hides the card: \(String(describing: inbox.all.last))")
        // And back.
        write(paths.script, fakeGlance)
        suite.expect(wait(10) { onStates(inbox.all.last) == ["astra": true, "sol": true] },
                     "installing it again shows the card: \(String(describing: inbox.all.last))")
        watcher.stop()
    }

    /// The real glance.mjs, when this Mac has the skill, on a temporary home.
    private static func realGlance(_ suite: TestSuite, _ scratch: BrimClaudeAccountsTests.Scratch, node: String) {
        let script = NSHomeDirectory() + "/.claude/skills/glance-review/glance.mjs"
        guard FileManager.default.isReadableFile(atPath: script) else {
            suite.expect(true, "no glance-review skill on this Mac")
            return
        }
        let home = scratch.root + "/real-glance-home"
        let realSwitch = NSHomeDirectory() + "/Library/Application Support/glance-review/models-off.json"
        let realBefore = read(realSwitch)
        let environment = ClaudeReviewers.environment(node: node, base: ["GLANCE_HOME": home, "HOME": NSHomeDirectory()])
        let list = ClaudeReviewers.run(node: node, arguments: ClaudeReviewers.listArguments(script: script), environment: environment)
        guard case .reviewers(let reviewers) = list else {
            suite.expect(false, "glance.mjs models --json reads as reviewers: \(list)")
            return
        }
        suite.expect(reviewers.allSatisfy(\.on) && !reviewers.isEmpty, "a fresh home has every reviewer on: \(reviewers)")
        guard let first = reviewers.first else { return }
        let off = ClaudeReviewers.run(node: node, arguments: ClaudeReviewers.switchArguments(script: script, name: first.name, on: false),
                                      environment: environment)
        if case .reviewers(let after) = off, let flipped = after.first(where: { $0.name == first.name }) {
            suite.expect(!flipped.on && flipped.note == ClaudeReviewers.offNote && flipped.since.map { ClaudeReviewers.sinceText($0) } != flipped.since,
                         "glance.mjs's off reads back off, with Brim's note and a readable time: \(flipped)")
        } else {
            suite.expect(false, "glance.mjs off reads as reviewers: \(off)")
        }
        let on = ClaudeReviewers.run(node: node, arguments: ClaudeReviewers.switchArguments(script: script, name: first.name, on: true),
                                     environment: environment)
        suite.expect(onStates(on)?[first.name] == true, "glance.mjs on turns it back: \(on)")
        suite.expect(read(realSwitch) == realBefore, "the real switch was never touched")
    }
}
