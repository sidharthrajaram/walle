import Foundation
import WalleCore

let version = "0.1.6"

// MARK: - args

struct Args {
    var cmd: String
    var pos: [String] = []
    var flags: Set<String> = []
    var opts: [String: String] = [:]

    init(_ argv: [String]) {
        var rest = argv
        cmd = rest.first.map { $0.hasPrefix("-") ? "status" : $0 } ?? "status"
        if let f = rest.first, !f.hasPrefix("-") { rest.removeFirst() }
        var i = 0
        let valued: Set<String> = ["--hours", "--rule", "--keep", "--older", "--limit", "--model", "--analyst", "--protect", "--file", "--unlink", "--snapshot", "--cols", "--rows", "--at", "--act", "--gb", "--theme", "--day"]
        while i < rest.count {
            let a = rest[i]
            if valued.contains(a), i + 1 < rest.count { opts[a] = rest[i + 1]; i += 2; continue }
            if a.hasPrefix("--"), let eq = a.firstIndex(of: "=") { opts[String(a[..<eq])] = String(a[a.index(after: eq)...]) }
            else if a.hasPrefix("-") { flags.insert(a) }
            else { pos.append(a) }
            i += 1
        }
        if flags.contains("-h") || flags.contains("--help") { pos.insert(cmd, at: 0); cmd = "help" }
    }

    var json: Bool { flags.contains("--json") }
    func has(_ f: String...) -> Bool { f.contains { flags.contains($0) } }
}

func emit<V: Encodable>(_ v: V) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    enc.dateEncodingStrategy = .iso8601
    print(String(decoding: try! enc.encode(v), as: UTF8.self))
}

func fail(_ s: String) -> Never {
    FileHandle.standardError.write(("walle: " + s + "\n").data(using: .utf8)!)
    exit(1)
}

func parseHours(_ s: String) -> Double? {
    let v = s.lowercased()
    if v.hasSuffix("d"), let n = Double(v.dropLast()) { return n * 24 }
    if v.hasSuffix("h"), let n = Double(v.dropLast()) { return n }
    if v.hasSuffix("m"), let n = Double(v.dropLast()) { return n / 60 }
    return Double(v)
}

func parseGB(_ s: String) -> Double? {
    let v = s.lowercased().replacingOccurrences(of: "gb", with: "").replacingOccurrences(of: "g", with: "")
    return Double(v)
}

func ttf(_ f: Forecast?) -> String {
    guard let f else { return T.dim("burn rate: learning (needs ~1h of samples)") }
    guard let h = f.hoursToFull, f.bytesPerHour > 50e6 else { return T.green("not filling up") + T.dim(" over the last \(Int(f.window))h") }
    let when = h < 48 ? "~\(Int(h))h" : "~\(Int(h / 24))d"
    let s = "agents writing \(fmtBytes(Int64(f.perDay)))/day · full in \(when)"
    return h < 12 ? T.red(s) : h < 48 ? T.yellow(s) : T.dim(s)
}

// MARK: - status (no args)

func header(_ d: DiskStatus, directive: Directive, extra: [String] = []) {
    let mood = Mood.of(d, floorGB: directive.floorGB)
    let face = Mascot.face(free: d.free, total: d.total, floorGB: directive.floorGB)
    var text = [
        T.bold("walle") + T.dim(" · ") + mood.line,
        Art.gauge(d) + "  " + T.bold(fmtBytes(d.free)) + T.dim(" free of \(fmtBytes(d.total))"),
        ttf(Forecast.compute(now: d)),
    ]
    text += extra
    text.append(patrolLine())
    print()
    print(Art.beside(Art.big(face), text, width: 14))
    print()
}

func patrolLine() -> String {
    guard let p = PatrolState.last() else { return T.dim("patrol off · only runs when you ask · ") + "walle setup" + T.dim(" to turn it on") }
    let ago = Int(Date().timeIntervalSince(p.at) / 60)
    if ago > 30 { return T.yellow("patrol stopped") + T.dim(" · last ran \(ago / 60)h ago (\(p.by))") }
    return T.green("● ") + T.dim("patrolling every 10 min (\(p.by)) · last check \(ago)m ago")
}

extension Int { func clamped(_ a: Int, _ b: Int) -> Int { Swift.min(b, Swift.max(a, self)) } }

func cmdStatus(_ a: Args) {
    let d = Ledger.sample()
    let dir = Directive.load()
    if a.json {
        struct S: Encodable { let disk: DiskStatus; let forecast: Forecast?; let held: Int64 }
        emit(S(disk: d, forecast: Forecast.compute(now: d),
               held: Holding.list().reduce(0) { $0 + $1.hold.bytes })); return
    }
    var extra: [String] = []
    let last = LastScan.load().filter(\.cleared)
    if let age = LastScan.age, !last.isEmpty {
        let b = last.reduce(Int64(0)) { $0 + $1.bytes }
        extra.append(T.dim("last scan \(Int(age / 60))m ago: ") + T.bold(fmtBytes(b)) + T.dim(" ready → ") + "walle review")
    } else {
        extra.append(T.dim("run ") + "walle scan" + T.dim(" to find exhaust"))
    }
    let held = Holding.list()
    if !held.isEmpty {
        extra.append(T.dim("holding bay: \(held.count) item\(held.count == 1 ? "" : "s"), \(fmtBytes(held.reduce(0) { $0 + $1.hold.bytes }))"))
    }
    header(d, directive: dir, extra: extra)
}

// MARK: - scan

func runScan(_ a: Args, quiet: Bool = false) -> ScanResult {
    let d = Directive.load()
    let review = !a.has("--fast", "--no-agent") && d.analyst != "off"
    let who: String? = !review ? nil : d.analyst == "codex" ? "Your Codex" : d.analyst == "claude" ? "Your Claude" : "Your agent"
    let v = ScanView(engine: who)
    if !a.json && !quiet { v.start() }
    let r = Scanner.scan(deep: a.has("--deep"), only: a.opts["--rule"], review: review,
                         activity: { v.activity($0) }, progress: { v.progress($0) }, found: { v.rulesDone($0) })
    v.stop()
    return r
}

func proofLine(_ c: Candidate, full: Bool) -> [String] {
    if full {
        return c.proofs.map { p in (p.ok ? T.green("✓ ") : T.red("✗ ")) + T.dim(pad(p.check, 12)) + p.detail }
    }
    let analysts: Set<String> = ["claude", "codex"]
    let failing = c.proofs.filter { !$0.ok }
    if !failing.isEmpty { return failing.map { T.red("✗ ") + T.dim($0.check + "  ") + short($0.detail, T.width - 34) } }
    let mech = c.proofs.filter { !analysts.contains($0.check) }
    let badges = mech.map { T.green("✓") + T.dim($0.check) }.joined(separator: T.dim("  "))
    let q = mech.first { $0.check == "quiet" }.map { T.dim(" · ") + T.dim(short($0.detail, 44)) } ?? ""
    var lines = [badges + q]
    if let ag = mech.first(where: { $0.check == "agent" }) { lines.insert(T.blue("◆ ") + T.dim(short(ag.detail, T.width - 24)), at: 0) }
    for p in c.proofs where analysts.contains(p.check) {
        lines.append(T.rust("❝ ") + T.sand(p.check) + T.dim(": ") + short(p.detail, T.width - 32))
    }
    return lines
}

func printCandidate(_ c: Candidate, full: Bool) {
    let size = pad(T.bold(fmtBytes(c.bytes)), 8, right: true)
    print("  " + T.dim(c.id) + "  " + size + "  " + Art.tier(c.tier) + " " + T.blue(pad(c.agent.label, 7)) + " " + short(c.title, T.width - 40))
    let indent = String(repeating: " ", count: 20)
    print(indent + T.sand(short(tilde(c.path), T.width - 22)))
    print(indent + T.dim(short(c.why, T.width - 22)))
    for l in proofLine(c, full: full) { print(indent + l) }
}

func section(_ title: String, _ sub: String, _ bytes: Int64?) {
    let right = bytes.map { T.bold(fmtBytes($0)) } ?? ""
    let left = "  " + T.rust("▣ ") + T.bold(title) + T.dim("  " + sub)
    print(pad(left, T.width - vis(right) - 2) + right)
    print("  " + T.dim(String(repeating: "─", count: T.width - 4)))
}

func cmdScan(_ a: Args) {
    let r = runScan(a)
    if a.json { emit(r); return }
    if T.tty && isatty(STDIN_FILENO) != 0 && !a.has("--full", "--all", "-a", "--proof", "-p") { scanFlow(r, a); return }
    printFull(r, a)
}

/// The interactive path: a few lines, one question, then keep watching.
func scanFlow(_ r: ScanResult, _ a: Args) {
    let safe = r.candidates.filter { $0.tier != .judgment }
    let yours = r.candidates.filter { $0.tier == .judgment }
    let safeB = safe.reduce(Int64(0)) { $0 + $1.bytes }
    let sum = { (cs: [Candidate]) in fmtBytes(cs.reduce(Int64(0)) { $0 + $1.bytes }) }
    print()
    if let rev = r.review, rev.error == nil, !rev.summary.isEmpty {
        let first = rev.summary.split(separator: ".", maxSplits: 1).first.map { String($0) + "." } ?? rev.summary
        para("  " + T.rust("❝ "), first)
        print()
    } else if let e = r.review?.error {
        para("  " + T.yellow("! "), "engine failed (\(e)), used built-in rules", style: T.dim)
    }
    let row = { (mark: String, amt: String, what: String) in print("  " + mark + " " + pad(T.bold(amt), 10, right: true) + "  " + T.dim(what)) }
    if safe.isEmpty { row(T.dim("·"), "0 B", "nothing safe to delete right now") }
    else { row(T.green("✓"), fmtBytes(safeB), "safe to delete · \(safe.count) item\(safe.count == 1 ? "" : "s")") }
    if !yours.isEmpty { row(T.yellow("?"), sum(yours), "needs your ok · might be work") }
    if !r.heldBack.isEmpty { row(T.dim("·"), sum(r.heldBack), "not yet · in use or too new") }
    if !r.advisories.isEmpty { print("  " + T.yellow("⚠") + pad(T.bold("\(r.advisories.count)"), 11, right: true) + "  " + T.dim("reason\(r.advisories.count == 1 ? "" : "s") it keeps filling up")) }

    while true {
        var opts: [(String, String)] = []
        if !r.candidates.isEmpty { opts.append(("Review", "one at a time, y / n")) }
        if !safe.isEmpty { opts.append(("Clean all safe", fmtBytes(safeB) + ", rechecked first")) }
        if !r.advisories.isEmpty { opts.append(("Why it fills up", "")) }
        opts.append(("Watch", "live"))
        opts.append(("Done", ""))
        let pick = opts[choose("What now?", opts)].0
        switch pick {
        case "Review": review(r.candidates); print()
        case "Clean all safe": cmdCompact(Args(["compact", "--ready", "--yes"]))
        case "Why it fills up": showLeaks(r.advisories); continue
        case "Watch": cmdLive(Args(["live"]), sweepNow: false); return
        default: return
        }
        break
    }
    if choose("Keep watching?", [("Yes", "live, q to stop"), ("No", "")]) == 0 { cmdLive(Args(["live"]), sweepNow: false) }
}

func printFull(_ r: ScanResult, _ a: Args) {
    let dir = Directive.load()
    var extra = [T.dim("\(r.workspaces) agent workspaces · engine ") + T.sand(analystLabel(dir, r))]
    if let rev = r.review, let e = rev.error { extra.append(T.yellow("engine: ") + T.dim(e)) }
    header(r.disk, directive: dir, extra: extra)
    if let rev = r.review, rev.error == nil, !rev.summary.isEmpty {
        section("INVESTIGATION", "\(rev.analyst) · \(rev.steps) steps · \(Int(rev.seconds))s", nil)
        para("  " + T.rust("❝ "), rev.summary)
        print()
    }
    let full = a.has("--proof", "-p")
    let ready = r.candidates
    if ready.isEmpty {
        print("  " + T.dim("no exhaust that passes every check. ") + (a.has("--deep") ? "" : "try " + T.bold("walle scan --deep") + T.dim(" for duplicates and stale work.")))
    } else {
        let safe = ready.filter { $0.tier != .judgment }
        let yours = ready.filter { $0.tier == .judgment }
        if !safe.isEmpty {
            section("READY", "every check passed, nothing anyone needs", safe.reduce(0) { $0 + $1.bytes })
            safe.forEach { printCandidate($0, full: full); print() }
        }
        if !yours.isEmpty {
            section("YOUR CALL", "checks passed, but it might be work", yours.reduce(0) { $0 + $1.bytes })
            yours.forEach { printCandidate($0, full: full); print() }
        }
    }
    if !r.heldBack.isEmpty && (a.has("--all", "-a") || r.heldBack.count <= 6) {
        section("HELD BACK", "failed a check, walle won't touch these", nil)
        r.heldBack.prefix(a.has("--all", "-a") ? 999 : 6).forEach { printCandidate($0, full: full); print() }
    } else if !r.heldBack.isEmpty {
        print(T.dim("  \(r.heldBack.count) more held back (\(fmtBytes(r.heldBack.reduce(0) { $0 + $1.bytes }))) · walle scan --all\n"))
    }
    if !r.advisories.isEmpty {
        section("LEAKS", "fix these at the source", nil)
        for adv in r.advisories {
            para("  " + T.yellow("⚠ "), adv.title, style: T.bold)
            if !adv.detail.isEmpty { para("    ", adv.detail, style: T.dim) }
            para("    " + T.plant("→ "), adv.fix)
            print()
        }
    }
    let readyB = r.candidates.filter { $0.tier != .judgment }.reduce(Int64(0)) { $0 + $1.bytes }
    var tail = [String(format: "scanned in %.1fs", r.seconds)]
    if readyB > 0 { tail.append("walle clean frees up to \(fmtBytes(readyB))") }
    tail.append("walle review to go one by one")
    if !a.has("--deep") { tail.append("--deep adds twins + stale work") }
    para("  ", tail.joined(separator: " · "), style: T.dim)
    print()
}

func analystLabel(_ d: Directive, _ r: ScanResult) -> String {
    if let rev = r.review { return rev.analyst + (rev.model.map { " (\($0))" } ?? "") }
    if d.analyst == "off" { return "built-in rules" }
    return "rules only (--fast)"
}

/// Print text wrapped to the window, continuation lines aligned under the first word.
func para(_ prefix: String, _ text: String, style: (String) -> String = { $0 }) {
    let ind = String(repeating: " ", count: vis(prefix))
    for (i, line) in wrap(text, max(20, T.width - vis(prefix))).enumerated() {
        print((i == 0 ? prefix : ind) + style(line))
    }
}

func wrap(_ s: String, _ w: Int) -> [String] {
    var lines: [String] = [], cur = ""
    for word in s.split(separator: " ") {
        if cur.count + word.count + 1 > w { lines.append(cur); cur = "" }
        cur += (cur.isEmpty ? "" : " ") + word
    }
    if !cur.isEmpty { lines.append(cur) }
    return lines
}

// MARK: - compact

func cmdCompact(_ a: Args) {
    let dir = Directive.load()
    var pool: [Candidate]
    if let age = LastScan.age, age < 3600, !a.has("--rescan") {
        pool = LastScan.load()
    } else {
        if !a.json { print(T.dim("  scanning first (last scan is stale)…")) }
        let r = runScan(a, quiet: a.json)
        pool = r.candidates + r.heldBack
    }
    let force = a.has("--force")
    let yes = a.has("--yes", "-y")
    let hold = a.has("--hold")
    var picked: [Candidate] = []

    if !a.pos.isEmpty {
        for id in a.pos {
            guard let c = pool.first(where: { $0.id == id }) else { fail("no candidate \(id) in the last scan (run walle scan)") }
            if !c.cleared && !(force && c.proofs.filter { !$0.ok }.allSatisfy { $0.check == "writable" }) {
                fail("\(id) failed a check: " + c.proofs.filter { !$0.ok }.map(\.detail).joined(separator: "; "))
            }
            picked.append(c)
        }
    } else if a.has("--ready", "--safe") {
        picked = pool.filter { $0.cleared && $0.tier != .judgment && !$0.needsForce }
        if a.opts["--rule"] != nil { picked = picked.filter { $0.rule.hasPrefix(a.opts["--rule"]!) } }
    } else if T.tty && !a.json {
        review(pool); return
    } else {
        fail("say which: walle clean <id>…, or walle clean --ready")
    }
    guard !picked.isEmpty else { print(T.dim("  nothing to do.")); return }

    let total = picked.reduce(Int64(0)) { $0 + $1.bytes }
    if !yes && !a.pos.isEmpty == false && a.has("--ready", "--safe") && T.tty {
        print()
        picked.forEach { printCandidate($0, full: false) }
        print()
        let ans = T.ask("  clean these \(picked.count) (up to \(fmtBytes(total)))? " + T.dim("[y/N] "))
        guard ans == "y" || ans == "yes" else { print(T.dim("  ok, nothing touched.")); return }
    }
    if a.has("--dry-run", "-n") {
        if a.json { emit(picked); return }
        print(T.dim("  dry run, would clean:")); picked.forEach { printCandidate($0, full: true) }; return
    }
    // Explicit picks count as approvals: that's how walle learns what you trust.
    if !a.pos.isEmpty || a.has("--ready", "--safe") {
        for c in picked { Ledger.append(Event(.approved, rule: c.rule, path: c.path, bytes: c.bytes, agent: c.agent)) }
    }
    let before = DiskStatus.current().free
    let open = OpenFiles()
    var outs: [Outcome] = []
    if !a.json { print() }
    for c in picked {
        let o = a.json ? Compactor.run(c, hold: hold, force: force, directive: dir, open: open)
                       : Art.chug(c.title) { Compactor.run(c, hold: hold, force: force, directive: dir, open: open) }
        outs.append(o)
        if !a.json {
            let mark = o.ok ? (o.held ? T.sand("⇣") : T.green("▣")) : T.red("✗")
            let amt = o.ok ? (o.held ? T.dim("held ") + fmtBytes(c.bytes) : T.bold(fmtBytes(o.freed))) : T.red("skipped")
            print("  " + mark + " " + pad(amt, 14, right: true) + "  " + short(c.title, T.width - 24))
            if !o.note.isEmpty { print("                    " + T.dim(o.note)) }
        }
    }
    let after = DiskStatus.current()
    if a.json { emit(outs); return }
    let freed = max(0, after.free - before)
    print()
    print("  " + T.rust("▣▣▣ ") + T.bold("cleaned \(fmtBytes(freed))") + T.dim(" · now \(fmtBytes(after.free)) free"))
    if outs.contains(where: \.held) { print(T.dim("      held items free up after \(Int(dir.holdHours))h or when space gets tight · walle rescue")) }
    print()
}

/// One card at a time, the way you'd want a person to ask you.
func interactive(_ pool: [Candidate]) -> [Candidate] {
    var picked: [Candidate] = []
    let list = pool.sorted { ($0.tier, -$0.bytes) < ($1.tier, -$1.bytes) }
    guard !list.isEmpty else { return [] }
    print()
    print("  " + T.dim("one by one. ") + "y" + T.dim(" yes  ") + "n" + T.dim(" no  ") + "a" + T.dim(" yes to all remaining safe ones  ") + "q" + T.dim(" stop"))
    for (i, c) in list.enumerated() {
        print()
        print(T.dim("  \(i + 1)/\(list.count)"))
        printCandidate(c, full: true)
        if c.needsForce { print(T.yellow("                    write-protected: needs walle clean \(c.id) --force")); continue }
        let ans = T.ask("  " + T.rust("▣ ") + "compact? " + T.dim("[y/n/a/q] "))
        switch ans {
        case "y", "yes": picked.append(c); Ledger.append(Event(.approved, rule: c.rule, path: c.path, bytes: c.bytes, agent: c.agent))
        case "a", "all":
            for r in list[i...] where r.tier != .judgment && !r.needsForce {
                picked.append(r); Ledger.append(Event(.approved, rule: r.rule, path: r.path, bytes: r.bytes, agent: r.agent))
            }
            if c.tier == .judgment { picked.append(c) }
            return picked
        case "q", "quit": return picked
        default: Ledger.append(Event(.declined, rule: c.rule, path: c.path, bytes: c.bytes, agent: c.agent))
        }
    }
    return picked
}

// MARK: - top

func cmdTop(_ a: Args) {
    let hours = a.opts["--hours"].flatMap(parseHours) ?? 24
    let sp = Spinner()
    if !a.json { sp.start("sniffing what changed in the last \(Int(hours))h") }
    sp.update("reading Claude Code and Codex session records")
    let fp = Footprints.discover(directive: Directive.load())
    let rows = Top.eaters(hours: hours, limit: Int(a.opts["--limit"] ?? "") ?? 14, roots: Top.agentRoots(fp)) { sp.update($0) }
    sp.stop()
    if a.json { emit(rows); return }
    let total = rows.reduce(Int64(0)) { $0 + $1.bytes }
    print()
    section("WHAT AGENTS WROTE", "last \(Int(hours))h, in agent workspaces, homes and scratch", total)
    let maxB = rows.first?.bytes ?? 1
    for r in rows {
        let p = r.path.hasPrefix(home) ? tilde(r.path) : r.path
        print("  " + pad(T.bold(fmtBytes(r.bytes)), 8, right: true) + "  " + pad(Art.bar(r.bytes, of: maxB), 18) + "  "
              + short(p, T.width - 34) + T.dim("  \(r.files)"))
    }
    print()
    print(T.dim("  counts whole files: a big database touched once shows at full size. "))
    print()
}

// MARK: - why

func cmdWhy(_ a: Args) {
    guard let raw = a.pos.first else { fail("walle why <path>") }
    let p = (expand(raw) as NSString).standardizingPath
    let path = p.hasPrefix("/") ? p : FileManager.default.currentDirectoryPath + "/" + p
    guard exists(path) else { fail("no such path: \(raw)") }
    let dir = Directive.load()
    let sp = Spinner(); sp.start("measuring \(tilde(path))")
    let ctx = Context(directive: dir)
    let info = measure(path)
    let claim = LastScan.load().first { c in c.action.touched.contains { path == $0 || path.hasPrefix($0 + "/") } }
    // A rule that claims the path judged it with its own checks (git.garbage: 1h, read-only by design);
    // show those, not generic ones that would contradict the scan.
    var proofs = claim?.proofs ?? Guard.standard(path, info, ctx, git: true)
    if claim == nil, let w = Guard.writable(info, allowed: false) { proofs.append(w) }
    sp.stop()
    if a.json {
        struct W: Encodable { let path: String; let bytes: Int64; let files: Int; let newest: Date; let newestPath: String; let proofs: [Proof]; let claimedBy: Candidate? }
        emit(W(path: path, bytes: info.bytes, files: info.files, newest: info.newest, newestPath: info.newestPath, proofs: proofs, claimedBy: claim)); return
    }
    print()
    print("  " + T.bold(tilde(path)))
    print("  " + T.dim("\(fmtBytes(info.bytes)) in \(info.files) files · newest \(age(info.newest)) old"))
    print()
    for pr in proofs { print("  " + (pr.ok ? T.green("✓ ") : T.red("✗ ")) + T.dim(pad(pr.check, 12)) + pr.detail) }
    print()
    if let c = claim {
        print("  " + T.rust("▣ ") + "last scan: " + T.bold(c.id) + " " + c.title + T.dim(" (\(c.rule), \(c.tier.rawValue): \(c.tier.blurb))"))
    } else if proofs.allSatisfy(\.ok) {
        print("  " + T.dim("passes every check, but no rule claims it. It's yours to decide."))
    } else {
        print("  " + T.dim("walle would leave this alone."))
    }
    print()
}

// MARK: - directive

func cmdDirective(_ a: Args) {
    var d = Directive.load()
    let sub = a.pos.first ?? "show"
    let arg = a.pos.dropFirst().first
    func save() { do { try d.save() } catch { fail("couldn't save directive: \(error)") } }
    switch sub {
    case "show":
        if a.json { emit(d); return }
        print()
        section("DIRECTIVE", tilde(Directive.file), nil)
        let rows: [(String, String, String)] = [
            ("engine", (d.analyst == "off" ? "rules" : d.analyst) + (d.analystModel.map { " · \($0)" } ?? ""), "who runs the investigation: claude, codex, or built-in rules"),
            ("quiet", "\(Int(d.quietHours))h", "never touch anything written this recently"),
            ("floor", "\(Int(d.floorGB)) GB", "below this, walle calls it a crisis"),
            ("stale", "\(Int(d.staleDays))d ≥ \(d.staleMinGB) GB", "what counts as stale work"),
            ("twins", "≥ \(Int(d.dupeMinMB)) MB", "identical files this big get clone-merged"),
        ]
        for (k, v, why) in rows { print("  " + pad(T.sand(k), 8) + pad(T.bold(v), 18) + T.dim(why)) }
        print()
        let fp = Footprints.discover(directive: d)
        print("  " + T.sand("agents") + T.dim("   learned from Claude Code + Codex session records (last 60 days)"))
        // top-level workspaces only; nested ones roll up into their parent
        let tops = fp.workspaces.filter { w in !fp.workspaces.contains { $0.path != w.path && !$0.broad && w.path.hasPrefix($0.path + "/") } }
        for w in tops.prefix(14) {
            let nested = fp.workspaces.filter { $0.path.hasPrefix(w.path + "/") }
            let sessions = w.sessions + nested.reduce(0) { $0 + $1.sessions }
            let who = Set(([w] + nested).flatMap(\.agents)).map(\.label).sorted().joined(separator: "+")
            let extra = nested.isEmpty ? "" : " · +\(nested.count) nested"
            print("           " + pad(short(tilde(w.path), 44), 46) + T.dim("\(who) · \(sessions) sessions · \(age(w.lastSeen)) ago\(extra)" + (w.broad ? " · broad" : "")))
        }
        if tops.count > 14 { print(T.dim("           … \(tops.count - 14) more")) }
        if !d.roots.isEmpty { print("  " + T.sand("extra") + T.dim("    workspaces you added")); d.roots.forEach { print("           " + $0) } }
        print("  " + T.sand("protect") + T.dim("  never touched (plus Messages, Mail, Notes, Photos, keychains, iCloud)"))
        if d.protect.isEmpty { print(T.dim("           (none yet) walle directive protect <path>")) }
        d.protect.forEach { print("           " + $0) }
        if !d.versionStores.isEmpty || !d.sessionStores.isEmpty {
            print("  " + T.sand("stores"))
            d.versionStores.forEach { print("           versions  \($0.path) keep \($0.keep)\($0.allowReadOnly ? " (unlock ok)" : "")") }
            d.sessionStores.forEach { print("           sessions  \($0.path) older than \(Int($0.olderThanHours))h") }
        }
        print()
        print(T.dim("  walle directive rules · walle directive quiet 48h · walle directive protect ~/keep-out"))
        print()
    case "analyst", "engine":
        guard var v = arg, ["auto", "claude", "codex", "off", "rules"].contains(v) else { fail("engine claude|codex|rules [--model NAME]") }
        if v == "rules" { v = "off" }
        d.analyst = v
        if let m = a.opts["--model"] { d.analystModel = m.isEmpty ? nil : m }
        save(); print("  engine " + T.sand(v == "off" ? "built-in rules" : v) + (d.analystModel.map { T.dim(" · model \($0)") } ?? ""))
    case "quiet":
        guard let h = arg.flatMap(parseHours) else { fail("quiet <hours>, e.g. 24h or 2d") }
        d.quietHours = h; save(); print("  quiet window " + T.bold("\(Int(h))h"))
    case "floor":
        guard let g = arg.flatMap(parseGB) else { fail("floor <GB>") }
        d.floorGB = g; save(); print("  floor " + T.bold("\(Int(g)) GB"))
    case "hold":
        guard let h = arg.flatMap(parseHours) else { fail("hold <hours>") }
        d.holdHours = h; save(); print("  holding bay keeps things " + T.bold("\(Int(h))h"))
    case "stale":
        guard let h = arg.flatMap(parseHours) else { fail("stale <days>d") }
        d.staleDays = h / 24; save(); print("  stale after " + T.bold("\(Int(h / 24))d"))
    case "protect", "unprotect":
        guard let p = arg else { fail("\(sub) <path>") }
        let t = tilde((expand(p) as NSString).standardizingPath)
        if sub == "protect" { if !d.protect.contains(t) { d.protect.append(t) } } else { d.protect.removeAll { $0 == t } }
        save(); print("  " + (sub == "protect" ? "protected " : "unprotected ") + T.bold(t))
    case "root":
        guard let op = arg, let p = a.pos.dropFirst(2).first else { fail("root add|rm <path>") }
        let t = tilde((expand(p) as NSString).standardizingPath)
        if op == "add" { if !d.roots.contains(t) { d.roots.append(t) } } else { d.roots.removeAll { $0 == t } }
        save(); print("  roots: " + d.roots.joined(separator: ", "))
    case "rule":
        guard let id = arg, let v = a.pos.dropFirst(2).first, ["on", "off"].contains(v) else { fail("rule <id> on|off") }
        d.rules[id] = v == "on"; save(); print("  rule " + T.bold(id) + " " + (v == "on" ? T.green("on") : T.red("off")))
    case "store":
        guard let kind = arg, let p = a.pos.dropFirst(2).first else { fail("store versions|sessions <path> [--keep N | --older 24h]") }
        let t = tilde((expand(p) as NSString).standardizingPath)
        if kind == "versions" {
            d.versionStores.removeAll { $0.path == t }
            d.versionStores.append(VersionStore(path: t, keep: Int(a.opts["--keep"] ?? "5") ?? 5, allowReadOnly: a.has("--allow-readonly")))
        } else if kind == "sessions" {
            d.sessionStores.removeAll { $0.path == t }
            d.sessionStores.append(SessionStore(path: t, olderThanHours: a.opts["--older"].flatMap(parseHours) ?? 24))
        } else { fail("store versions|sessions") }
        save(); print("  watching " + kind + " in " + T.bold(t))
    case "rules":
        let votes = Ledger.approvals()
        if a.json {
            struct R: Encodable { let id: String; let summary: String; let on: Bool; let deep: Bool; let approved: Int }
            emit(Rules.all.map { rule in
                R(id: rule.id, summary: rule.summary, on: d.enabled(rule.id, default: rule.defaultOn), deep: rule.deep,
                  approved: votes.filter { $0.key.hasPrefix(rule.id) }.reduce(0) { $0 + $1.value.yes })
            }); return
        }
        print()
        section("RULES", "what walle knows how to reclaim", nil)
        for r in Rules.all {
            let on = d.enabled(r.id, default: r.defaultOn)
            let v = votes.filter { $0.key.hasPrefix(r.id) }.reduce((0, 0, 0)) { ($0.0 + $1.value.yes, $0.1 + $1.value.no, $0.2 + $1.value.rescued) }
            var tag = on ? T.green("on ") : T.red("off")
            if r.deep { tag += T.dim(" deep") } else { tag += "     " }
            let votesS = v.0 + v.1 > 0 ? T.dim("  you: \(v.0)✓ \(v.1)✗") : ""
            print("  " + tag + "  " + pad(T.bold(r.id), 18) + T.dim(r.summary) + votesS)
        }
        print()
    default:
        fail("directive show|quiet|floor|hold|stale|protect|unprotect|root|rule|store|rules")
    }
}

// MARK: - rescue

func cmdRescue(_ a: Args) {
    if a.has("--purge") {
        let f = Holding.purge(all: true)
        print("  " + T.rust("▣ ") + "holding bay emptied, freed " + T.bold(fmtBytes(f))); return
    }
    if let id = a.pos.first {
        do {
            let h = try Holding.rescue(id)
            print("  " + T.green("↺ ") + "put back " + T.bold(h.title))
            h.items.prefix(5).forEach { print("    " + T.dim(tilde($0.original))) }
        } catch { fail("\(error)") }
        return
    }
    let list = Holding.list()
    if a.json { emit(list.map(\.hold)); return }
    print()
    section("HOLDING BAY", "older walle versions parked things here", list.reduce(0) { $0 + $1.hold.bytes })
    if list.isEmpty { print(T.dim("  empty.")) }
    let dir = Directive.load()
    for (_, h) in list {
        let left = dir.holdHours * 3600 - Date().timeIntervalSince(h.at)
        print("  " + T.dim(h.id) + "  " + pad(T.bold(fmtBytes(h.bytes)), 8, right: true) + "  " + short(h.title, T.width - 40)
              + T.dim("  purges in \(left > 0 ? hours(left) : "now")"))
    }
    if !list.isEmpty { print(); print(T.dim("  walle rescue <id> to put back · walle rescue --purge to free it all now")) }
    print()
}

func hours(_ t: TimeInterval) -> String { t >= 172800 ? "\(Int(t / 86400))d" : "\(Int(t / 3600))h" }

// MARK: - report

func cmdReport(_ a: Args) {
    let ev = Ledger.all()
    let done = ev.filter { $0.kind == .compacted || $0.kind == .purged }
    let total = done.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) }
    var byAgent: [String: Int64] = [:], byRule: [String: Int64] = [:]
    for e in done { byAgent[e.agent?.label ?? "held", default: 0] += e.bytes ?? 0; byRule[e.rule ?? "?", default: 0] += e.bytes ?? 0 }
    // Apple charges ~$200 per extra 256 GB on a Mac at purchase: ~$0.78/GB.
    let dollars = Double(total) / 1e9 * 200 / 256
    let samples = ev.filter { $0.kind == .sample && $0.at > Date().addingTimeInterval(-7 * 86400) }
    if a.json {
        struct R: Encodable { let reclaimed: Int64; let dollars: Double; let byAgent: [String: Int64]; let byRule: [String: Int64]; let actions: Int; let rescues: Int }
        emit(R(reclaimed: total, dollars: dollars, byAgent: byAgent, byRule: byRule, actions: done.count, rescues: ev.filter { $0.kind == .rescued }.count)); return
    }
    let cubes = min(40, Int(Double(total) / 1e9))
    print()
    section("REPORT", "everything walle has cleaned", total)
    if total == 0 { print(T.dim("  nothing yet. walle scan → walle review")); print(); return }
    // a pile of cubes, one per GB
    let rows = stride(from: 0, to: cubes, by: 10).map { min(10, cubes - $0) }.reversed()
    for (i, n) in rows.enumerated() {
        let lead = String(repeating: " ", count: 4 + i % 2)
        print(lead + T.sand(String(repeating: "▣ ", count: n)))
    }
    print("  " + T.dim("(one cube = 1 GB)"))
    print()
    print("  " + T.bold(fmtBytes(total)) + T.dim(" reclaimed in \(done.count) cleanups ≈ ") + T.plant(String(format: "$%.0f", dollars))
          + T.dim(" of Apple storage upgrade"))
    print()
    for (k, v) in byAgent.sorted(by: { $0.value > $1.value }) {
        print("  " + pad(T.blue(k), 10) + pad(Art.bar(v, of: total, width: 24), 26) + T.bold(fmtBytes(v)))
    }
    print()
    for (k, v) in byRule.sorted(by: { $0.value > $1.value }).prefix(8) {
        print("  " + pad(T.dim(k), 20) + fmtBytes(v))
    }
    if samples.count > 8 {
        let frees = samples.compactMap { $0.free }.map { Double($0) / 1e9 }
        let step = max(1, frees.count / 48)
        let pts = stride(from: 0, to: frees.count, by: step).map { frees[$0] }
        print()
        print("  " + T.dim("free space, last 7 days  ") + T.sand(Art.sparkline(pts)) + T.dim(String(format: "  %.0f → %.0f GB", pts.first!, pts.last!)))
    }
    print()
}

// MARK: - watch (launchd tick)

func cmdWatch(_ a: Args) {
    let dir = Directive.load()
    let disk = Ledger.sample()
    PatrolState.mark("background")
    let purged = Holding.purge(directive: dir)
    let state = Directive.dir + "/watch-state.json"
    var st = (try? JSONDecoder().decode([String: Double].self, from: FileManager.default.contents(atPath: state) ?? Data())) ?? [:]
    let now = Date().timeIntervalSince1970
    let deep = now - (st["deep"] ?? 0) > 86400
    // Rules only. Your agent runs only when you start it (walle scan / review, or asking it):
    // a background agent run costs tokens and pokes through your folders unannounced.
    let r = Scanner.scan(deep: deep, directive: dir, review: false)
    if deep { st["deep"] = now }
    // walle never cleans on its own: it tells you when something is worth a look.
    let ready = r.candidates.filter { $0.cleared && $0.tier != .judgment && !$0.needsForce }
    let now0 = DiskStatus.current()
    if !a.has("--silent"), let m = Nudge.check(disk: now0, forecast: Forecast.compute(now: now0), ready: ready, directive: dir) {
        if notify(title: "walle · " + m.title, body: m.body) { Nudge.sent(ready: ready.reduce(0) { $0 + $1.bytes }) }
    }
    try? JSONEncoder().encode(st).write(to: URL(fileURLWithPath: state))
    if T.tty && !a.json {
        print("  sampled \(fmtBytes(disk.free)) free · \(fmtBytes(ready.reduce(0) { $0 + $1.bytes })) ready\(deep ? " · deep scan" : "")\(purged > 0 ? " · freed old holding bay" : "")")
    }
}

/// What walle should know: one-line notes, your own markdown files, or WALLE.md in a project.
func cmdNote(_ a: Args) {
    var d = Directive.load()
    if a.has("--edit", "-e") {
        if !exists(Prefs.contextFile) { Prefs.addNote("(write anything walle should know: what to keep, what your projects are)") }
        let ed = ProcessInfo.processInfo.environment["EDITOR"]
        if T.tty, let ed, !ed.isEmpty {
            let t = Process(); t.executableURL = URL(fileURLWithPath: "/bin/sh")
            t.arguments = ["-c", ed + " \"$0\"", Prefs.contextFile]
            try? t.run(); t.waitUntilExit()
        }
        else { run("/usr/bin/open", ["-t", Prefs.contextFile]) }
        print("  " + T.dim("your agent re-checks everything against it on the next patrol."))
        return
    }
    if let f = a.opts["--file"] {
        let path = tilde((expand(f) as NSString).standardizingPath)
        guard exists(expand(path)) else { fail("no file at \(f)") }
        if !d.contextFiles.contains(path) { d.contextFiles.append(path) }
        try? d.save()
        print("  " + T.green("✓ ") + "linked " + T.bold(path) + T.dim(" · read fresh on every review, so keep editing it"))
        return
    }
    if let f = a.opts["--unlink"] {
        let path = tilde((expand(f) as NSString).standardizingPath)
        d.contextFiles.removeAll { $0 == path }; try? d.save()
        print("  " + T.dim("unlinked \(path)")); return
    }
    let text = a.pos.joined(separator: " ")
    if text.isEmpty {
        let n = Prefs.notes()
        if a.json {
            struct N: Encodable { let file: String; let notes: [String]; let linked: [String] }
            emit(N(file: Prefs.contextFile, notes: n, linked: d.contextFiles)); return
        }
        print()
        print("  " + T.bold("what walle knows about your work") + T.dim("  · " + tilde(Prefs.contextFile)))
        if n.isEmpty && d.contextFiles.isEmpty {
            print(T.dim("  nothing yet."))
        }
        n.forEach { print("  · " + short($0, T.width - 6)) }
        d.contextFiles.forEach { print("  " + T.sand("↳ ") + $0 + T.dim("  (linked file)")) }
        print()
        print(T.dim("  walle note \"keep everything in ~/Documents/renders\"   add a line"))
        print(T.dim("  walle note --edit                                    write more"))
        print(T.dim("  walle note --file ~/notes/projects.md                link your own notes"))
        print(T.dim("  WALLE.md in a project folder                         notes for that project only"))
        print()
        return
    }
    Prefs.addNote(text)
    var added: [String] = []
    for p in Prefs.keepPaths(in: text) where d.isProtected(expand(p)) == nil { d.protect.append(p); added.append(p) }
    if !added.isEmpty { try? d.save() }
    print("  " + T.green("✓ ") + "noted.")
    for p in added { print("  " + T.green("✓ ") + "protected " + T.bold(p) + T.dim(" · walle won't propose anything in there")) }
    print("  " + T.dim("your agent re-checks everything against your notes on the next patrol (or now: walle scan)."))
}

@discardableResult
func notify(title: String, body: String) -> Bool {
    // If the menu bar app is running it owns notifications (with buttons). Otherwise, plain banner.
    if !run("/usr/bin/pgrep", ["-x", "WalleBar"], timeout: 5).isEmpty { return false }
    let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
    run("/usr/bin/osascript", ["-e", "display notification \"\(esc(body))\" with title \"\(esc(title))\""], timeout: 10)
    return true
}

// MARK: - statusline (for Claude Code / shells; never enters the model's context)

func cmdStatusline(_ a: Args) {
    let d = DiskStatus.current()
    let dir = Directive.load()
    let mood = Mood.of(d, floorGB: dir.floorGB)
    let f = Forecast.compute(now: d)
    var s = "▣ \(fmtBytes(d.free)) free"
    if let h = f?.hoursToFull, (f?.bytesPerHour ?? 0) > 50e6, h < 72 { s += " · full ~\(Int(h))h" }
    let color: (String) -> String = mood == .panic ? T.red : mood == .worried ? T.yellow : T.dim
    print(a.has("--plain") ? s : (T.color || a.has("--color") ? color(s) : s))
}

// MARK: - install

func cmdInstall(_ a: Args) {
    let label = "ai.walle.watch"
    let plist = expand("~/Library/LaunchAgents/\(label).plist")
    let exe = (CommandLine.arguments[0] as NSString).standardizingPath
    let bin = exe.hasPrefix("/") ? exe : FileManager.default.currentDirectoryPath + "/" + exe
    if a.cmd == "uninstall" {
        run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
        try? FileManager.default.removeItem(atPath: plist)
        print("  " + T.dim("watch stopped and removed. ~/.walle (ledger, directive, holding bay) left in place."))
        return
    }
    let interval = Int(a.opts["--every"].flatMap(parseHours).map { $0 * 3600 } ?? 600)
    let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>Label</key><string>\(label)</string>
      <key>ProgramArguments</key><array><string>\(bin)</string><string>watch</string></array>
      <key>StartInterval</key><integer>\(interval)</integer>
      <key>RunAtLoad</key><true/>
      <key>LowPriorityIO</key><true/>
      <key>ProcessType</key><string>Background</string>
      <key>Nice</key><integer>10</integer>
      <key>StandardErrorPath</key><string>\(Directive.dir)/watch.log</string>
    </dict></plist>
    """
    try? FileManager.default.createDirectory(atPath: Directive.dir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: expand("~/Library/LaunchAgents"), withIntermediateDirectories: true)
    do { try xml.write(toFile: plist, atomically: true, encoding: .utf8) } catch { fail("couldn't write \(plist)") }
    run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
    run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plist])
    print("  " + T.rust("▣ ") + "walle is on patrol: checks every \(interval / 60) min, tells you when something's worth cleaning")
    print(T.dim("    \(tilde(plist)) · walle uninstall to stop"))
}

// MARK: - help

func cmdHelp(_ a: Args) {
    let d = DiskStatus.current()
    print()
    print(Art.beside(Art.big(.happy), [
        T.bold("walle") + T.dim(" \(version)"),
        T.dim("I clean up after your coding agents."),
        "",
        T.dim("disk: ") + fmtBytes(d.free) + T.dim(" free"),
    ], width: 14, top: 1))
    print()
    let cmds: [(String, String)] = [
        ("walle", "how's the disk"),
        ("walle scan", "your agent looks for exhaust, then you decide"),
        ("walle review", "go through what's ready, one at a time"),
        ("walle clean", "clean everything that's safe, after one confirm"),
        ("walle cozy", "leave walle running and watch the exhaust live"),
        ("walle note", "tell walle what to keep, or link your project notes"),
        ("walle theme", "colors: " + Theme.all.map(\.0).joined(separator: ", ")),
        ("walle setup", "redo first-run setup"),
    ]
    for (c, h) in cmds { print("  " + pad(T.sand(c), 16) + T.dim(h)) }
    if a.has("--all", "-a") {
        print()
        print("  " + T.dim("for agents and power users (all take --json)"))
        let more: [(String, String)] = [
            ("walle clean <id>…", "clean specific items from the last scan"),
            ("walle scan --fast", "built-in rules only, no agent"),
            ("walle why <path>", "would walle touch this, and why"),
            ("walle top", "what agents wrote in the last 24h"),
            ("walle note \"…\"", "a rule in your words; the engine follows it"),
            ("walle directive", "protected folders, engine, rules"),
            ("walle report", "what's been cleaned so far"),
            ("walle live", "plain live view with keys"),
            ("walle statusline", "one line for your prompt or Claude Code"),
        ]
        for (c, h) in more { print("  " + pad(T.sand(c), 22) + T.dim(h)) }
    } else {
        print()
        print("  " + T.dim("more: ") + "walle help --all")
    }
    print()
}

// MARK: - main

let args = Args(Array(CommandLine.arguments.dropFirst()))
signal(SIGINT) { _ in
    if var t = savedTermios {
        tcsetattr(STDIN_FILENO, TCSANOW, &t)
        T.write("\u{1B}[0m\u{1B}[?7h\u{1B}[?1049l")   // full-screen views: colours, wrapping, normal screen back
    }
    T.write("\r\u{1B}[J"); T.showCursor(); print(""); exit(130)
}

requireSetup(args)

switch args.cmd {
case "setup", "init": cmdSetup(args)
case "status": cmdStatus(args)
case "scan": cmdScan(args)
case "compact": cmdCompact(args)
case "clean": cmdCompact(args.pos.isEmpty && !args.has("--ready", "--safe") ? Args(["compact", "--ready"] + Array(CommandLine.arguments.dropFirst(2))) : args)
case "theme", "themes": cmdTheme(args)
case "cozy": cmdCozy(args)
case "review": review(LastScan.load())
case "note", "context", "notes": cmdNote(args)
case "top", "eaters": cmdTop(args)
case "why": cmdWhy(args)
case "directive", "config": cmdDirective(args)
case "rescue": cmdRescue(args)
case "report": cmdReport(args)
case "watch": cmdWatch(args)
case "live": cmdLive(args)
case "statusline": cmdStatusline(args)
case "install", "uninstall": cmdInstall(args)
case "version", "--version": print("walle \(version)")
case "help": cmdHelp(args)
default: fail("unknown command \(args.cmd). try walle help")
}
