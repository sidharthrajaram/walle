import Foundation

/// A rule knows one kind of agent exhaust: where it lives, why it's safe, and how to reclaim it.
public protocol Rule {
    var id: String { get }
    var summary: String { get }
    /// Deep rules walk whole work roots; they run on `scan --deep` and nightly in `watch`.
    var deep: Bool { get }
    var defaultOn: Bool { get }
    func scan(_ ctx: Context) -> [Candidate]
    func advise(_ ctx: Context) -> [Advisory]
}

public extension Rule {
    var deep: Bool { false }
    var defaultOn: Bool { true }
    func advise(_ ctx: Context) -> [Advisory] { [] }
}

public enum Rules {
    /// Only things Claude Code / Codex made. Nothing else on the disk is walle's business.
    public static let all: [Rule] = [
        ClaudeVersionsRule(), ClaudeTmpRule(), ScratchRule(),
        GitGarbageRule(), GitUnreachableRule(), CodexUndoStoreRule(), CodexWorktreeRule(),
        VersionStoreRule(), SessionStoreRule(), TranscriptRule(),
        DuplicateRule(), StaleWorkRule(), DockerImageRule(),
    ]
}

let MB: Int64 = 1 << 20
let GB: Int64 = 1 << 30

// MARK: - tool versions

func versionKey(_ s: String) -> [Int] { s.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) } }

/// Claude Code keeps every version it ever auto-updated to.
struct ClaudeVersionsRule: Rule {
    let id = "claude.versions"
    let summary = "old Claude Code versions (keeps newest 2 + any in use)"

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        let dir = expand("~/.local/share/claude/versions")
        let vs = children(dir).sorted { versionKey(($0 as NSString).lastPathComponent).lexicographicallyPrecedes(versionKey(($1 as NSString).lastPathComponent)) }
        guard vs.count > 2 else { return [] }
        let old = vs.dropLast(2).filter { v in
            ctx.open.holder(under: v) == nil && !ctx.procs.contains { $0.contains(v) }
        }
        guard !old.isEmpty else { return [] }
        let bytes = old.reduce(Int64(0)) { $0 + measure($1).bytes }
        let kept = vs.suffix(2).map { ($0 as NSString).lastPathComponent }
        let names = old.map { ($0 as NSString).lastPathComponent }
        return [Candidate(rule: id, title: "\(old.count) old Claude Code version\(old.count == 1 ? "" : "s") (\(names.first!)…\(names.last!))",
                          path: dir, bytes: bytes, tier: .regenerable, agent: .claude,
                          why: "keeps \(kept.joined(separator: ", ")) and anything a running session uses",
                          action: .remove(paths: Array(old)),
                          proofs: [Proof(true, "idle", "none of these are running or open"),
                                   Proof(true, "regenerable", "reinstallable; newest \(kept.count) kept"),
                                   Guard.unprotected(dir, ctx)])]
    }
}

/// User-configured version stores (`walle directive store versions <path> --keep N`).
struct VersionStoreRule: Rule {
    let id = "store.versions"
    let summary = "your configured tool version folders (keep newest N)"

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        var out: [Candidate] = []
        for store in ctx.directive.versionStores {
            let root = expand(store.path)
            // either root/<version> or root/<tool>/<version>
            let kids = children(root).filter(isDir)
            let groups: [[String]] = kids.allSatisfy({ children($0).filter(isDir).count > store.keep })
                ? kids.map { children($0).filter(isDir) } : [kids]
            for g in groups {
                let sorted = g.sorted { (mtime($0) ?? .distantPast) < (mtime($1) ?? .distantPast) }
                let old = sorted.dropLast(store.keep).filter { ctx.open.holder(under: $0) == nil }
                guard !old.isEmpty else { continue }
                var bytes: Int64 = 0, ro = 0
                for o in old { let i = measure(o); bytes += i.bytes; ro += i.readOnly }
                let parent = ((old.first! as NSString).deletingLastPathComponent)
                var proofs = [Proof(true, "idle", "none open by any process"),
                              Proof(true, "keep", "newest \(store.keep) kept"), Guard.unprotected(parent, ctx)]
                if ro > 0 {
                    proofs.append(store.allowReadOnly
                        ? Proof(true, "writable", "\(ro) read-only files; you allowed unlocking")
                        : Proof(false, "writable", "\(ro) files are write-protected, looks deliberate (allow with --force)"))
                }
                var c = Candidate(rule: id, title: "\(old.count) old tool versions", path: parent, bytes: bytes,
                                  tier: .regenerable, agent: .apps, why: "tool keeps every version it ever installed",
                                  action: .remove(paths: Array(old)), proofs: proofs)
                c.needsForce = ro > 0
                out.append(c)
            }
        }
        return out
    }
}

/// User-configured session folders (`walle directive store sessions <path> --older 24h`).
struct SessionStoreRule: Rule {
    let id = "store.sessions"
    let summary = "your configured per-run session folders older than N hours"

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        var out: [Candidate] = []
        for store in ctx.directive.sessionStores {
            let window = max(store.olderThanHours * 3600, ctx.directive.quiet)
            var stale: [String] = [], bytes: Int64 = 0, newest = Date.distantPast
            for d in children(expand(store.path)) {
                let i = measure(d)
                guard ctx.now.timeIntervalSince(i.newest) >= window, ctx.open.holder(under: d) == nil else { continue }
                stale.append(d); bytes += i.bytes; newest = max(newest, i.newest)
            }
            guard !stale.isEmpty, bytes > 10 * MB else { continue }
            let root = expand(store.path)
            out.append(Candidate(rule: id, title: "\(stale.count) stale sessions", path: root, bytes: bytes,
                                 tier: .orphan, agent: .apps, why: "finished runs nobody has touched in \(hours(window))",
                                 action: .remove(paths: stale),
                                 proofs: [Proof(true, "quiet", "newest file in any of them is \(age(newest, now: ctx.now)) old"),
                                          Proof(true, "idle", "none open by any process"), Guard.unprotected(root, ctx)]))
        }
        return out
    }
}

// MARK: - scratch

func guessAgent(_ name: String) -> Agent {
    let n = name.lowercased()
    if n.contains("codex") { return .codex }
    if n.contains("claude") { return .claude }
    if n.hasPrefix("tmp") || n.contains("repro") || n.contains("review") || n.contains("eval") || n.contains("-env") || n.contains("cache") { return .unknown }
    return .unknown
}

/// Top-level dirs agents leave in /tmp and $TMPDIR.
struct ScratchRule: Rule {
    let id = "agent.scratch"
    let summary = "scratch in /tmp and $TMPDIR that Claude Code or Codex made or used"

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        let skipPrefixes = ["com.apple", "launch", ".", "powerlog", "claude-\(getuid())", "walle", "TemporaryItems"]
        var out: [Candidate] = []
        let tmpdir = canonical((NSTemporaryDirectory() as NSString).standardizingPath)
        for root in ["/private/tmp", tmpdir] {
            for p in children(root) {
                let name = (p as NSString).lastPathComponent
                if skipPrefixes.contains(where: { name.hasPrefix($0) }) { continue }
                var st = stat()
                guard lstat(p, &st) == 0, st.st_uid == getuid() else { continue }
                // Not provably an agent's? Not walle's business.
                guard let who = Guard.agent(p, ctx) else { continue }
                let info = measure(p)
                guard info.bytes >= 10 * MB else { continue }
                let agent = ctx.footprint.scratchRefs[canonical(p)] ?? guessAgent(name)
                out.append(Candidate(rule: id, title: name, path: p, bytes: info.bytes, tier: .orphan, agent: agent,
                                     why: "agent scratch left in \(root == tmpdir ? "$TMPDIR" : "/tmp")",
                                     action: .remove(paths: [p]), proofs: [who] + Guard.standard(p, info, ctx, git: isDir(p)),
                                     newest: info.newest, newestPath: info.newestPath))
            }
        }
        return out
    }
}

/// Claude Code's per-session temp dirs (/tmp/claude-<uid>/<project>/<session>).
struct ClaudeTmpRule: Rule {
    let id = "claude.scratch"
    let summary = "Claude Code per-session temp dirs from finished sessions"

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        var stale: [String] = [], bytes: Int64 = 0
        let base = "/private/tmp/claude-\(getuid())"
        for proj in children(base) where isDir(proj) {
            for sess in children(proj) where isDir(sess) {
                let i = measure(sess)
                guard ctx.now.timeIntervalSince(i.newest) >= ctx.directive.quiet, ctx.open.holder(under: sess) == nil else { continue }
                stale.append(sess); bytes += i.bytes
            }
        }
        guard bytes >= 10 * MB else { return [] }
        return [Candidate(rule: id, title: "\(stale.count) finished Claude Code session temp dirs", path: base, bytes: bytes,
                          tier: .orphan, agent: .claude, why: "task output and scratchpads of sessions that ended",
                          action: .remove(paths: stale),
                          proofs: [Proof(true, "quiet", "each untouched for \(hours(ctx.directive.quiet))+"),
                                   Proof(true, "idle", "no process has anything inside open"), Guard.unprotected(base, ctx)])]
    }
}

// MARK: - git exhaust

func repoName(_ gitDir: String) -> String { tilde((gitDir as NSString).deletingLastPathComponent) }

/// Codex snapshots this repo every turn (refs/codex/*: turn-diff checkpoints, older undo checkpoints).
/// Cheap: no git calls, just the ref namespace, loose or packed.
func hasCodexSnapshots(_ gitDir: String) -> Bool {
    if isDir(gitDir + "/refs/codex") { return true }
    let packed = (try? String(contentsOfFile: gitDir + "/packed-refs", encoding: .utf8)) ?? ""
    return packed.contains(" refs/codex/")
}

/// tmp_pack_* / tmp_obj_* / tmp_idx_*: what git leaves when a pack or write dies (often: disk full).
/// In a repo Codex snapshots, these are almost always Codex's own: before each turn its turn-diff
/// capture `git add`s the whole folder, big untracked archives included, streams them into a new
/// pack, and leaves the half-written pack behind when that fails. Every message can leave another.
struct GitGarbageRule: Rule {
    let id = "git.garbage"
    let summary = "half-written git packs and objects left by crashed or out-of-space git runs (incl. Codex turn snapshots)"

    func files(_ gitDir: String) -> [String] {
        let objs = gitDir + "/objects"
        var out = children(objs + "/pack").filter { ($0 as NSString).lastPathComponent.hasPrefix("tmp_") }
        for d in children(objs) where (d as NSString).lastPathComponent.count == 2 {
            out += children(d).filter { ($0 as NSString).lastPathComponent.hasPrefix("tmp_obj_") }
        }
        return out
    }

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        return ctx.repos.compactMap { g in
            let all = files(g)
            // A pack being written right now is fresh and held open. 1h quiet + not open = dead.
            let dead = all.filter { f in
                ctx.open.paths[f] == nil && ctx.now.timeIntervalSince(mtime(f) ?? ctx.now) > 3600
            }
            let bytes = dead.reduce(Int64(0)) { $0 + measure($1).bytes }
            guard bytes >= 10 * MB else { return nil }
            let newest = dead.compactMap(mtime).max() ?? ctx.now
            let codex = hasCodexSnapshots(g)
            let n = "\(dead.count) dead \(codex ? "Codex snapshot" : "git temp") file\(dead.count == 1 ? "" : "s")"
            var proofs = [Guard.agent(g, ctx) ?? Proof(true, "agent", "repo in an agent workspace")]
            if codex { proofs.append(Proof(true, "codex", "Codex snapshots this repo every turn (refs/codex/)")) }
            proofs += [Proof(true, "quiet", "newest is \(age(newest, now: ctx.now)) old (live packs are written continuously)"),
                       Proof(true, "idle", "no process has any of them open"),
                       Guard.noWriter(repo: g, ctx), Guard.unprotected(g, ctx)]
            return Candidate(rule: id, title: n,
                             path: (g as NSString).deletingLastPathComponent, bytes: bytes, tier: .orphan,
                             agent: codex ? .codex : .git,
                             why: codex ? "Codex's per-turn snapshots that died partway; nothing references them"
                                        : "half-written packs from git runs that died, nothing references them",
                             action: .remove(paths: dead),
                             proofs: proofs,
                             newest: newest)
        }
    }

    func advise(_ ctx: Context) -> [Advisory] {
        ctx.repos.compactMap { g in
            let today = files(g).filter { ctx.now.timeIntervalSince(mtime($0) ?? .distantPast) < 86400 }
            guard today.count >= 3 else { return nil }
            let bytes = today.reduce(Int64(0)) { $0 + measure($1).bytes }
            if hasCodexSnapshots(g) {
                return Advisory(title: "Every Codex message re-copies big files in \(repoName(g))",
                                detail: "Before each turn Codex snapshots the whole folder into git, large archives and outputs included. When a snapshot can't finish it leaves its half-written copy behind: \(today.count) in the last day (\(fmtBytes(bytes))). Each new message can start another.",
                                fix: "Move big files (archives, datasets, run outputs) out of that folder, or add them to its .gitignore. walle clears the leftovers meanwhile, but only that stops them coming back.",
                                bytes: bytes, agent: .codex)
            }
            return Advisory(title: "Git keeps failing to tidy \(repoName(g))",
                            detail: "\(today.count) half-finished files in the last day (\(fmtBytes(bytes))). Each failure leaves one behind, which fills the disk, which makes the next one fail.",
                            fix: "Nothing for you to do. walle cleans the leftovers, and it stops once there's enough free space.",
                            bytes: bytes, agent: .git)
        }
    }
}

/// Loose objects no ref or reflog can reach. Agent checkpoint tools create lots of these.
struct GitUnreachableRule: Rule {
    let id = "git.unreachable"
    let summary = "loose git objects unreachable from any ref or reflog (git prune)"

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        let expire = "\(Int(ctx.directive.quietHours)).hours.ago"
        let repos = ctx.repos
        var results = [Candidate?](repeating: nil, count: repos.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: repos.count) { i in
            let c = one(repos[i], expire: expire, ctx)
            lock.lock(); results[i] = c; lock.unlock()
        }
        return results.compactMap { $0 }
    }

    func one(_ g: String, expire: String, _ ctx: Context) -> Candidate? {
        do {
            let objs = g + "/objects"
            // Cheap pre-filter: only repos with a lot of loose objects are worth a prune dry-run.
            let loose = children(objs).filter { ($0 as NSString).lastPathComponent.count == 2 }
            guard loose.count >= 64 else { return nil }
            let work = (g as NSString).deletingLastPathComponent
            ctx.progress("dry-running git prune in \(tilde(work))")
            let list = run("/usr/bin/git", ["-C", work, "prune", "-n", "--expire=\(expire)"], timeout: 180)
            let shas = list.split(separator: "\n").compactMap { $0.split(separator: " ").first.map(String.init) }
            guard !shas.isEmpty else { return nil }
            var bytes: Int64 = 0
            for s in shas where s.count >= 40 {
                var st = stat()
                if lstat(objs + "/" + s.prefix(2) + "/" + s.dropFirst(2), &st) == 0 { bytes += Int64(st.st_blocks) * 512 }
            }
            guard bytes >= 50 * MB else { return nil }
            return Candidate(rule: id, title: "\(shas.count) unreachable git objects", path: work, bytes: bytes,
                             tier: .orphan, agent: ctx.isCodex(g) ? .codex : .git,
                             why: "snapshots no branch, tag, checkpoint or reflog points to",
                             action: .gitPrune(repo: work, expire: expire),
                             proofs: [Guard.agent(g, ctx) ?? Proof(true, "agent", "repo in an agent workspace"),
                                      Proof(true, "unreachable", "git prune --dry-run lists them; every ref and reflog entry is kept"),
                                      Proof(true, "quiet", "only objects older than \(hours(ctx.directive.quiet))"),
                                      Guard.noWriter(repo: g, ctx), Guard.unprotected(g, ctx)])
        }
    }
}

/// A `.git` that exists only to hold Codex per-turn undo checkpoints: no commits,
/// nothing staged, every ref under refs/codex/.
func isCodexStore(_ gitDir: String) -> Bool {
    // cheap first: Codex keeps its checkpoints under refs/codex (loose or packed)
    let packed = (try? String(contentsOfFile: gitDir + "/packed-refs", encoding: .utf8)) ?? ""
    guard isDir(gitDir + "/refs/codex") || packed.contains("refs/codex/") else { return false }
    let work = (gitDir as NSString).deletingLastPathComponent
    guard runStatus("/usr/bin/git", ["-C", work, "rev-parse", "--verify", "-q", "HEAD"]) != 0 else { return false }
    let refs = run("/usr/bin/git", ["-C", work, "for-each-ref", "--format=%(refname)"], timeout: 30)
        .split(separator: "\n")
    guard !refs.isEmpty, refs.allSatisfy({ $0.hasPrefix("refs/codex/") }) else { return false }
    return run("/usr/bin/git", ["-C", work, "ls-files"], timeout: 30).isEmpty
}

struct CodexUndoStoreRule: Rule {
    let id = "codex.undo"
    let summary = "Codex undo-checkpoint repos for folders nobody's worked in lately"

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        let window = max(ctx.directive.quiet, 72 * 3600)
        return ctx.repos.compactMap { g in
            guard ctx.isCodex(g) else { return nil }
            let info = ctx.info(g)
            guard info.bytes >= 100 * MB, ctx.now.timeIntervalSince(info.newest) >= window else { return nil }
            return Candidate(rule: id, title: "Codex undo store (.git)", path: g, bytes: info.bytes,
                             tier: .judgment, agent: .codex,
                             why: "per-turn checkpoints only; no commits, nothing staged. You lose undo for those old turns",
                             action: .remove(paths: [g]),
                             proofs: [Proof(true, "codex-only", "no commits, nothing staged, every ref is refs/codex/*")]
                                + Guard.standard(g, info, ctx, window: window),
                             newest: info.newest, newestPath: info.newestPath)
        }
    }

    func advise(_ ctx: Context) -> [Advisory] {
        ctx.repos.compactMap { g in
            guard ctx.isCodex(g) else { return nil }
            let info = ctx.info(g)
            guard info.bytes >= 5 * GB, ctx.now.timeIntervalSince(info.newest) < 86400 else { return nil }
            return Advisory(title: "Codex keeps saving copies of \(repoName(g))",
                            detail: "To track and undo each turn's changes, Codex snapshots the whole folder every turn, big generated files included. Those copies are \(fmtBytes(info.bytes)) and growing.",
                            fix: "Move generated files (meshes, zips, run folders) out of that folder, or add them to its .gitignore.",
                            bytes: info.bytes, agent: .codex)
        }
    }
}

/// Codex runs tasks in its own git worktrees (~/.codex/worktrees/<task>/<repo>).
/// Finished ones keep a full checkout around.
struct CodexWorktreeRule: Rule {
    let id = "codex.worktrees"
    let summary = "Codex task worktrees nobody's touched lately (committed work stays in the repo)"

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        let window = max(ctx.directive.quiet, 72 * 3600)
        var out: [Candidate] = []
        for task in children(expand("~/.codex/worktrees")) where isDir(task) {
            for wt in children(task) where isDir(wt) && exists(wt + "/.git") {
                let i = measure(wt)
                guard i.bytes >= 20 * MB else { continue }
                var proofs = [Proof(true, "agent", "Codex task worktree (\((task as NSString).lastPathComponent))")]
                proofs += Guard.standard(wt, i, ctx, window: window, git: true)
                out.append(Candidate(rule: id, title: "Codex worktree \((task as NSString).lastPathComponent)/\((wt as NSString).lastPathComponent)",
                                     path: wt, bytes: i.bytes, tier: .judgment, agent: .codex,
                                     why: "a finished task's checkout; committed work lives on in the main repo",
                                     action: .remove(paths: [wt]), proofs: proofs, newest: i.newest, newestPath: i.newestPath))
            }
        }
        return out
    }
}

// MARK: - transcripts (held back by default)

struct TranscriptRule: Rule {
    let id = "agent.transcripts"
    let summary = "Codex/Claude session transcripts older than 30 days (off by default: they're context)"
    let defaultOn = false

    func scan(_ ctx: Context) -> [Candidate] {
        let on = ctx.directive.enabled(id, default: false)
        var out: [Candidate] = []
        let month: TimeInterval = 30 * 86400
        // ~/.codex/sessions/YYYY/MM
        for y in children(expand("~/.codex/sessions")) {
            for m in children(y) where isDir(m) {
                let i = measure(m)
                guard i.bytes > 50 * MB, ctx.now.timeIntervalSince(i.newest) > month else { continue }
                var proofs = Guard.standard(m, i, ctx, window: month)
                if !on { proofs.append(Proof(false, "opt-in", "transcripts are context for future sessions; enable with `walle directive rule agent.transcripts on`")) }
                out.append(Candidate(rule: id, title: "old Codex transcripts", path: m, bytes: i.bytes, tier: .judgment,
                                     agent: .codex, why: "old session logs", action: .remove(paths: [m]), proofs: proofs,
                                     newest: i.newest, newestPath: i.newestPath))
            }
        }
        return out
    }
}

// MARK: - duplicates (deep)

/// Identical big files (agents copy meshes, datasets, builds into every stage folder).
/// Merged into APFS clones: every path stays, contents shared until someone edits one.
struct DuplicateRule: Rule {
    let id = "dupes.clone"
    let summary = "identical big files merged into APFS clones (lossless)"
    let deep = true

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        let minBytes = Int64(ctx.directive.dupeMinMB * 1_048_576)
        var bySize: [Int64: [String]] = [:]
        let roots = ctx.footprint.deepWorkspaces.map(\.path).filter { isDir($0) && ctx.directive.isProtected($0) == nil }
        for r in roots {
            ctx.progress("looking for identical files in \(tilde(r))")
            walkFiles(r) { p, s in
                let size = Int64(s.st_size)
                if size >= minBytes, s.st_nlink == 1, ctx.directive.isProtected(p) == nil { bySize[size, default: []].append(p) }
            }
        }
        // group key = the folder two levels under its root, so proposals read like places
        var groups: [String: (sets: [[String]], bytes: Int64)] = [:]
        for (size, paths) in bySize where paths.count > 1 {
            var byHead: [String: [String]] = [:]
            for p in paths { if let h = sha256(p, limit: 1 << 20) { byHead[h, default: []].append(p) } }
            for (_, ps) in byHead where ps.count > 1 {
                var byFull: [String: [String]] = [:]
                for p in ps { if let h = sha256(p) { byFull[h, default: []].append(p) } }
                for (_, same) in byFull where same.count > 1 {
                    // drop ones that already share blocks with the keeper
                    let sorted = same.sorted { (mtime($0) ?? .distantPast) < (mtime($1) ?? .distantPast) }
                    let keepOff = physicalOffset(sorted[0])
                    let dups = sorted.dropFirst().filter { keepOff == nil || physicalOffset($0) != keepOff }
                    guard !dups.isEmpty else { continue }
                    let key = groupKey(sorted[0], roots: roots)
                    groups[key, default: ([], 0)].sets.append([sorted[0]] + dups)
                    groups[key, default: ([], 0)].bytes += size * Int64(dups.count)
                }
            }
        }
        return groups.compactMap { key, g in
            guard g.bytes >= 64 * MB else { return nil }
            let files = g.sets.reduce(0) { $0 + $1.count - 1 }
            let busy = g.sets.joined().first { ctx.open.paths[$0] != nil || ctx.now.timeIntervalSince(mtime($0) ?? ctx.now) < 3600 }
            return Candidate(rule: id, title: "\(files) duplicate file\(files == 1 ? "" : "s")", path: key, bytes: g.bytes,
                             tier: .lossless, agent: ctx.footprint.agentFor(key) ?? .unknown,
                             why: "\(g.sets.count) set\(g.sets.count == 1 ? "" : "s") of byte-identical files; every path stays, storage gets shared",
                             action: .cloneMerge(sets: g.sets),
                             proofs: [Guard.agent(key, ctx) ?? Proof(true, "agent", "agent workspace"),
                                      Proof(true, "identical", "SHA-256 match, full contents"),
                                      busy == nil ? Proof(true, "idle", "none open or written in the last hour")
                                                  : Proof(false, "idle", "\(tilde(busy!).suffixPath(40)) is open or just written"),
                                      Proof(true, "lossless", "APFS clone: editing one later won't change the other")])
        }
    }

    func groupKey(_ p: String, roots: [String]) -> String {
        guard let r = roots.first(where: { p.hasPrefix($0 + "/") }) else { return (p as NSString).deletingLastPathComponent }
        let rel = p.dropFirst(r.count + 1).split(separator: "/")
        return ([r] + rel.prefix(min(2, max(0, rel.count - 1))).map(String.init)).joined(separator: "/")
    }
}

func walkFiles(_ root: String, _ body: (String, stat) -> Void) {
    let skip: Set<String> = [".git", "node_modules", ".build", "Library", ".Trash"]
    let c = strdup(root); defer { free(c) }
    var argv: [UnsafeMutablePointer<CChar>?] = [c, nil]
    guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return }
    defer { fts_close(fts) }
    while let e = fts_read(fts) {
        let kind = Int32(e.pointee.fts_info)
        let name = String(cString: e.pointee.fts_name_ptr)
        if kind == FTS_D, skip.contains(name) { fts_set(fts, e, FTS_SKIP); continue }
        if kind == FTS_F, let s = e.pointee.fts_statp { body(String(cString: e.pointee.fts_path), s.pointee) }
    }
}

extension FTSENT {
    var fts_name_ptr: UnsafePointer<CChar> {
        withUnsafePointer(to: fts_name) { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }
    }
}

// MARK: - stale work (deep, judgment)

/// Big folders in your work roots nobody has touched for a week. Always your call.
struct StaleWorkRule: Rule {
    let id = "agent.stale-output"
    let summary = "big folders inside agent workspaces untouched for N days (always asks)"
    let deep = true

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id) else { return [] }
        let minBytes = Int64(ctx.directive.staleMinGB * Double(GB))
        let window = ctx.directive.staleDays * 86400
        var out: [Candidate] = []
        func visit(_ dir: String, _ depth: Int) {
            for c in children(dir) where isDir(c) && !(c as NSString).lastPathComponent.hasPrefix(".") {
                if ctx.directive.isProtected(c) != nil { continue }
                let i = measure(c)
                guard i.bytes >= minBytes else { continue }
                if ctx.now.timeIntervalSince(i.newest) >= window {
                    out.append(Candidate(rule: id, title: (c as NSString).lastPathComponent, path: c, bytes: i.bytes, tier: .judgment,
                                         agent: ctx.footprint.agentFor(c) ?? .unknown, why: "agent output nobody has touched in \(Int(ctx.directive.staleDays))+ days",
                                         action: .remove(paths: [c]),
                                         proofs: [Guard.agent(c, ctx) ?? Proof(true, "agent", "agent workspace")] + Guard.standard(c, i, ctx, window: window, git: true),
                                         newest: i.newest, newestPath: i.newestPath))
                } else if depth < 3 {
                    visit(c, depth + 1)
                }
            }
        }
        // Inside agent workspaces only, and never the workspace itself.
        for w in ctx.footprint.deepWorkspaces where isDir(w.path) && ctx.directive.isProtected(w.path) == nil {
            ctx.progress("measuring output in \(tilde(w.path))")
            visit(w.path, 1)
        }
        return out
    }
}

// MARK: - docker images

/// Images Claude Code or Codex built: docker's own build output in their transcript names the image ID.
struct DockerImageRule: Rule {
    let id = "docker.images"
    let summary = "Docker images Claude Code or Codex built that no container uses"
    let deep = true
    var sources = Footprints.transcripts

    static let docker = which("docker")
    /// What `docker build` prints just before the image ID: BuildKit with and without attestations,
    /// BuildKit on the classic image store, and the legacy builder (12-character ID).
    static let markers = ["exporting manifest list sha256:", "exporting manifest sha256:", "writing image sha256:", "Successfully built "]

    static func daemonUp() -> Bool {
        guard let docker else { return false }
        return !run(docker, ["info", "--format", "{{.ServerVersion}}"], timeout: 10).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    struct DiskUsage: Decodable { let Images: [Image] }
    struct Image: Decodable { let ID, Repository, Tag, CreatedAt, UniqueSize, Containers: String }

    /// Image ID (full, or the legacy builder's 12 characters) → the agent whose transcript shows the build.
    func built() -> [String: Agent] {
        var out: [String: Agent] = [:]
        Footprints.transcriptTokens(days: 60, after: Self.markers, allowed: Set("0123456789abcdef".utf8), sources: sources) { _, hex, agent in
            if hex.count == 64 || hex.count == 12 { out[hex] = out[hex] ?? agent }
        }
        return out
    }

    func scan(_ ctx: Context) -> [Candidate] {
        guard ctx.directive.enabled(id), let docker = Self.docker, Self.daemonUp() else { return [] }
        let built = built()
        guard !built.isEmpty,
              let df = try? JSONDecoder().decode(DiskUsage.self, from: Data(run(docker, ["system", "df", "-v", "--format", "json"], timeout: 120).utf8))
        else { return [] }
        return df.Images.compactMap { candidate($0, built, ctx) }
    }

    func candidate(_ img: Image, _ built: [String: Agent], _ ctx: Context) -> Candidate? {
        let hex = String(img.ID.dropFirst("sha256:".count))
        guard let agent = built[hex] ?? built[String(hex.prefix(12))] else { return nil }
        let bytes = Self.bytes(img.UniqueSize)
        guard bytes >= 10 * MB else { return nil }
        let short = String(hex.prefix(12))
        let tagged = img.Tag != "<none>"
        let created = Self.date(img.CreatedAt) ?? ctx.now
        let quiet = ctx.now.timeIntervalSince(created) >= ctx.directive.quiet
        let users = Int(img.Containers) ?? 1
        return Candidate(rule: id, title: tagged ? "image \(img.Repository):\(img.Tag)" : "untagged image \(short)",
                         path: "docker image \(short)", bytes: bytes, tier: tagged ? .judgment : .orphan, agent: agent,
                         why: tagged ? "an image \(agent.label) built; rebuilding it needs its Dockerfile"
                                     : "an untagged build: no tag or container points to it",
                         action: .removeDockerImage(id: img.ID),
                         proofs: [Proof(true, "agent", "a \(agent.label) transcript has docker's build output naming \(short)"),
                                  Proof(quiet, "quiet", "built \(age(created, now: ctx.now)) ago"),
                                  users == 0 ? Proof(true, "unused", "no container, running or stopped, uses it")
                                             : Proof(false, "unused", "\(users) container\(users == 1 ? "" : "s") use it")],
                         newest: created)
    }

    /// docker's sizes: "2.572kB", "1.2GB", "0B" (powers of 1000).
    static func bytes(_ s: String) -> Int64 {
        let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("kB", 1e3), ("B", 1)]
        guard let (u, m) = units.first(where: { s.hasSuffix($0.0) }), let v = Double(s.dropLast(u.count)) else { return 0 }
        return Int64(v * m)
    }

    static func date(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return f.date(from: String(s.prefix(25)))
    }
}
