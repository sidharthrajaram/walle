import Foundation

public func fmtBytes(_ b: Int64) -> String {
    let d = Double(b)
    if d >= 1e12 { return String(format: "%.1f TB", d / 1e12) }
    if d >= 1e9 { return String(format: "%.1f GB", d / 1e9) }
    if d >= 1e6 { return String(format: "%.0f MB", d / 1e6) }
    if d >= 1e3 { return String(format: "%.0f KB", d / 1e3) }
    return "\(b) B"
}

public enum Scanner {
    /// Rules find leads; then the engine (Claude Code / Codex) investigates, and walle guards
    /// whatever it proposes. `engine: false` (or analyst off / none installed) = rules only.
    public static func scan(deep: Bool = false, only: String? = nil, directive: Directive = .load(),
                            review: Bool = true, activity: @escaping (String) -> Void = { _ in },
                            progress: @escaping (String) -> Void = { _ in },
                            found: (ScanResult) -> Void = { _ in }) -> ScanResult {
        var (r, ctx) = rules(deep: deep, only: only, directive: directive, progress: progress)
        found(r)
        if review, ProcessInfo.processInfo.environment["WALLE_ENGINE"] == nil,
           let (agent, _) = Analyst.pick(directive, installed: ctx.footprint.installed) {
            progress("\(agent.label) is investigating")
            if let rev = Analyst.investigate(r, footprint: ctx.footprint, directive: directive, activity: activity) {
                if rev.error == nil { Analyst.merge(rev, into: &r, ctx: ctx) } else { r.review = rev }
            }
        }
        r.seconds = Date().timeIntervalSince(r.at.addingTimeInterval(-r.seconds))
        return r
    }

    public static func rules(deep: Bool = false, only: String? = nil, directive: Directive = .load(),
                             progress: @escaping (String) -> Void = { _ in }) -> (ScanResult, Context) {
        let t0 = Date()
        let disk = Ledger.sample()
        let ctx = Context(directive: directive, deep: deep, progress: progress)
        var all: [Candidate] = []
        var adv: [Advisory] = []
        for r in Rules.all {
            if let only, !r.id.hasPrefix(only), !only.hasPrefix(r.id) { continue }
            if r.deep && !deep && only == nil { continue }
            progress(r.summary)
            let t = Date()
            all += r.scan(ctx)
            adv += r.advise(ctx)
            if ProcessInfo.processInfo.environment["WALLE_DEBUG"] != nil {
                FileHandle.standardError.write(String(format: "  %@ %.1fs\n", r.id, Date().timeIntervalSince(t)).data(using: .utf8)!)
            }
        }
        // Protected paths never even show up as "held back" unless the rule itself flagged them.
        all = all.filter { c in c.action.touched.allSatisfy { directive.isProtected($0) == nil } || !c.cleared }
        // A path inside another candidate is already covered.
        // Same size, same path from two rules: keep the safer tier's account of it.
        all.sort { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.tier < $1.tier }
        var kept: [Candidate] = []
        // Only removals cover what's under them; a git prune or clone-merge of a folder doesn't.
        func removes(_ a: Action) -> [String] {
            switch a {
            case .remove(let p): return p
            case .empty(let d): return [d]
            case .many(let xs): return xs.flatMap(removes)
            default: return []
            }
        }
        for c in all where !kept.contains(where: { k in
            removes(k.action).contains { t in c.action.touched.allSatisfy { $0 == t || $0.hasPrefix(t + "/") } }
        }) { kept.append(c) }

        var ready = Scanner.group(kept.filter(\.cleared))
        var held = kept.filter { !$0.cleared }
        // What you skipped, and what your agent decided against your notes, still holds.
        Verdicts.apply(ready: &ready, held: &held, directive: directive)
        LastScan.save(ready + held)
        var r = ScanResult(at: Date(), disk: disk, forecast: Forecast.compute(now: disk),
                           candidates: ready.sorted { ($0.tier, -$0.bytes) < ($1.tier, -$1.bytes) },
                           heldBack: held, advisories: adv.sorted { $0.bytes > $1.bytes },
                           seconds: Date().timeIntervalSince(t0))
        r.workspaces = ctx.footprint.workspaces.count
        return (r, ctx)
    }
}

extension Scanner {
    /// Many small rows of the same kind read better as one: "9 small scratch dirs".
    static func group(_ cs: [Candidate]) -> [Candidate] {
        let small: Int64 = 500 * MB
        var out: [Candidate] = []
        var buckets: [String: [Candidate]] = [:]
        for c in cs {
            if c.bytes < small && ["agent.scratch", "git.unreachable", "git.garbage"].contains(c.rule) { buckets[c.rule, default: []].append(c) }
            else { out.append(c) }
        }
        let names = ["agent.scratch": "small agent scratch dirs", "git.unreachable": "repos with unreachable git objects",
                     "git.garbage": "repos with dead git temp files"]
        for (rule, g) in buckets {
            guard g.count >= 3 else { out += g; continue }
            let first = g[0]
            let paths = g.map(\.path)
            var common = (paths[0] as NSString).deletingLastPathComponent
            while !paths.allSatisfy({ $0.hasPrefix(common + "/") }) && common.count > 1 { common = (common as NSString).deletingLastPathComponent }
            if common.count <= 1 || common == home {
                let places = Set(paths.map { tilde(($0 as NSString).deletingLastPathComponent) })
                common = places.count == 1 ? places.first! : "\(places.count) places"
            }
            var c = Candidate(rule: rule, title: "\(g.count) \(names[rule]!)", path: common,
                              bytes: g.reduce(0) { $0 + $1.bytes }, tier: first.tier,
                              agent: Set(g.map(\.agent)).count == 1 ? first.agent : .unknown,
                              why: first.why + " · " + g.prefix(4).map { ($0.path as NSString).lastPathComponent }.joined(separator: ", ")
                                + (g.count > 4 ? ", …" : ""),
                              action: .many(g.map(\.action)),
                              proofs: first.proofs.map { Proof(true, $0.check, "all \(g.count) passed") },
                              newest: g.compactMap(\.newest).max())
            if let q = g.compactMap(\.newest).max() { c.proofs = c.proofs.map { $0.check == "quiet" ? Proof(true, "quiet", "newest file in any of them is \(age(q)) old") : $0 } }
            out.append(c)
        }
        return out
    }
}

/// The last scan's candidates, so `walle compact <id>` acts on exactly what you were shown.
public enum LastScan {
    static var file: String { Directive.dir + "/last-scan.json" }

    public static func save(_ cs: [Candidate]) {
        try? FileManager.default.createDirectory(atPath: Directive.dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try? enc.encode(cs).write(to: URL(fileURLWithPath: file), options: .atomic)
    }

    public static func load() -> [Candidate] {
        guard let d = FileManager.default.contents(atPath: file) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([Candidate].self, from: d)) ?? []
    }

    /// Forget items that were cleaned (or vanished), keeping the scan's timestamp.
    public static func drop(_ ids: Set<String>) {
        let when = mtime(file)
        let left = load().filter { !ids.contains($0.id) }
        save(left)
        if let when { try? FileManager.default.setAttributes([.modificationDate: when], ofItemAtPath: file) }
    }

    public static var age: TimeInterval? {
        mtime(file).map { Date().timeIntervalSince($0) }
    }
}
