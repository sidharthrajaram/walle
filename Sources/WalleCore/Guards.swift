import Foundation

/// Everything a rule needs to judge a path, gathered once per scan.
public final class Context: @unchecked Sendable {
    public let directive: Directive
    public let open: OpenFiles
    public let procs: [String]
    public let now = Date()
    public let deep: Bool
    public var progress: (String) -> Void

    public init(directive: Directive = .load(), deep: Bool = false, open: OpenFiles? = nil,
                progress: @escaping (String) -> Void = { _ in }) {
        self.directive = directive
        self.deep = deep
        self.progress = progress
        progress("checking which files are open")
        let t = Date()
        self.open = open ?? OpenFiles()
        if ProcessInfo.processInfo.environment["WALLE_DEBUG"] != nil {
            FileHandle.standardError.write(String(format: "  lsof %.1fs\n", Date().timeIntervalSince(t)).data(using: .utf8)!)
        }
        self.procs = processList()
    }

    private var measured: [String: TreeInfo] = [:]
    private var codexStores: [String: Bool] = [:]
    private let lock = NSLock()

    /// measure(), memoized for this scan.
    public func info(_ path: String) -> TreeInfo {
        lock.lock(); if let v = measured[path] { lock.unlock(); return v }; lock.unlock()
        let v = measure(path)
        lock.lock(); measured[path] = v; lock.unlock()
        return v
    }

    public func isCodex(_ gitDir: String) -> Bool {
        lock.lock(); if let v = codexStores[gitDir] { lock.unlock(); return v }; lock.unlock()
        let v = isCodexStore(gitDir)
        lock.lock(); codexStores[gitDir] = v; lock.unlock()
        return v
    }

    /// Where Claude Code and Codex have worked, from their own records.
    public lazy var footprint: Footprint = {
        progress("reading Claude Code and Codex session records")
        return Footprints.discover(directive: directive)
    }()

    /// Git repos inside agent workspaces (cached per scan). Broad workspaces like ~/Desktop
    /// only count if the folder itself is a repo.
    public lazy var repos: [String] = {
        progress("finding repos agents worked in")
        let fp = footprint
        var dirs = Set(findGitDirs(roots: fp.deepWorkspaces.map(\.path), maxDepth: 3))
        for w in fp.workspaces where w.broad && isDir(w.path + "/.git") { dirs.insert(w.path + "/.git") }
        return dirs.filter { directive.isProtected($0) == nil }.sorted()
    }()
}

public func age(_ d: Date, now: Date = Date()) -> String {
    let s = now.timeIntervalSince(d)
    if s < 0 { return "just now" }
    if s < 3600 { return "\(Int(s / 60))m" }
    if s < 86400 * 2 { return "\(Int(s / 3600))h" }
    return "\(Int(s / 86400))d"
}

/// The checks the user asked for before every delete, as proof points.
public enum Guard {
    /// Nothing anywhere inside was modified inside the quiet window.
    public static func quiet(_ info: TreeInfo, _ ctx: Context, window: TimeInterval? = nil) -> Proof {
        let w = window ?? ctx.directive.quiet
        let a = ctx.now.timeIntervalSince(info.newest)
        let newest = info.newestPath.isEmpty ? "" : " (\(tilde(info.newestPath).suffixPath(48)))"
        if a >= w {
            return Proof(true, "quiet", "newest file inside is \(age(info.newest, now: ctx.now)) old\(newest)")
        }
        return Proof(false, "quiet", "written \(age(info.newest, now: ctx.now)) ago\(newest), inside the \(hours(w)) quiet window")
    }

    /// No process has a file open inside, and no process is sitting in it.
    public static func idle(_ path: String, _ ctx: Context) -> Proof {
        if let (proc, file) = ctx.open.holder(under: path) {
            return Proof(false, "idle", "\(proc) has \(tilde(file).suffixPath(40)) open")
        }
        return Proof(true, "idle", "no process has anything inside open")
    }

    public static func unprotected(_ path: String, _ ctx: Context) -> Proof {
        if let p = ctx.directive.isProtected(path) {
            return Proof(false, "protected", "covered by protect rule \(p)")
        }
        return Proof(true, "unprotected", "not on your protect list")
    }

    /// Inside a git work tree, git tracks nothing at or under the path: tracked files are
    /// someone's source, not agent output. nil outside any work tree (no git process starts)
    /// and when git tracks nothing there; fails when git can't answer.
    public static func untracked(_ path: String) -> Proof? {
        guard let real = realpath(path, nil) else { return nil }
        let full = String(cString: real)
        free(real)
        guard !(full + "/").contains("/.git/") else { return nil }
        var top = (full as NSString).deletingLastPathComponent
        while !exists(top + "/.git") {
            let up = (top as NSString).deletingLastPathComponent
            if up == top { return nil }
            top = up
        }
        // Ask from `top`, not the parent: inside a bare repo nested in the checkout, git would read its empty index.
        // icase: after a case-only rename the disk says `Src` while the index still says `src`.
        let spec = ":(literal,icase)" + full.dropFirst(top.count).drop { $0 == "/" }
        let (out, status) = runWithStatus("/usr/bin/git", ["--no-optional-locks", "-C", top, "ls-files", "--", spec], timeout: 30)
        guard status == 0 else { return Proof(false, "git", "inside \(tilde(top)), but git can't say what it tracks here") }
        let n = out.split(separator: "\n").count
        if n == 0 { return nil }
        return Proof(false, "git", "git tracks \(n) file\(n == 1 ? "" : "s") here: source, not agent output")
    }

    /// For anything containing a git work tree: no uncommitted or unpushed work.
    public static func gitSafe(_ path: String) -> Proof? {
        let trees = findGitDirs(roots: [path], maxDepth: 4).map { ($0 as NSString).deletingLastPathComponent }
        guard !trees.isEmpty else { return nil }
        var dirty = 0, unpushed = 0
        for t in trees {
            let st = run("/usr/bin/git", ["--no-optional-locks", "-C", t, "status", "--porcelain"], timeout: 30)
            dirty += st.split(separator: "\n").count
            let up = run("/usr/bin/git", ["-C", t, "log", "--branches", "--not", "--remotes", "--oneline"], timeout: 30)
            unpushed += up.split(separator: "\n").count
        }
        if dirty == 0 && unpushed == 0 {
            return Proof(true, "git", "\(trees.count) git checkout\(trees.count == 1 ? "" : "s") inside, all committed and pushed")
        }
        return Proof(false, "git", "\(dirty) uncommitted and \(unpushed) unpushed change\(dirty + unpushed == 1 ? "" : "s") inside, salvage first")
    }

    public static func writable(_ info: TreeInfo, allowed: Bool) -> Proof? {
        guard info.readOnly > 0 else { return nil }
        if allowed { return Proof(true, "writable", "\(info.readOnly) read-only files; you allowed walle to unlock them") }
        return Proof(false, "writable", "\(info.readOnly) files are write-protected, looks deliberate (allow with --force)")
    }

    public static func noWriter(repo: String, _ ctx: Context) -> Proof {
        // Conservative: any git pack/gc process anywhere counts (their cwd isn't in ps).
        let verbs = ["pack-objects", "index-pack", "repack", " gc", "git-gc", " prune", "multi-pack-index", "maintenance"]
        let busy = ctx.procs.first { cmd in
            let exe = cmd.split(separator: " ").first.map(String.init) ?? ""
            return (exe.hasSuffix("/git") || exe == "git" || exe.contains("git-")) && verbs.contains { cmd.contains($0) }
        }
        if let busy { return Proof(false, "writer", "git is busy: \(busy.prefix(60))") }
        return Proof(true, "writer", "no git pack/gc process running")
    }

    /// Why walle believes an agent made this. No attribution, no candidate.
    public static func agent(_ path: String, _ ctx: Context) -> Proof? {
        let fp = ctx.footprint
        let p = canonical(path)
        if let a = fp.scratchRefs[p] { return Proof(true, "agent", "a \(a.label) transcript from the last 10 days uses it") }
        for (h, a) in Footprint.homes where p.hasPrefix(expand(h) + "/") {
            return Proof(true, "agent", "inside \(a.label)'s own folder (\(h))")
        }
        if let w = fp.workspace(for: p) {
            let who = w.agents.filter { $0 != .you }.map(\.label).sorted().joined(separator: " + ")
            if who.isEmpty { return Proof(true, "agent", "inside a workspace you registered") }
            return Proof(true, "agent", "made by \(who): it works in \(tilde(w.path)) (\(w.sessions) session\(w.sessions == 1 ? "" : "s"), latest \(age(w.lastSeen)) ago)")
        }
        let name = (p as NSString).lastPathComponent.lowercased()
        if name.contains("codex") { return Proof(true, "agent", "named for codex") }
        if name.contains("claude") { return Proof(true, "agent", "named for claude") }
        return nil
    }

    /// The standard set for a removable tree.
    public static func standard(_ path: String, _ info: TreeInfo, _ ctx: Context,
                                quiet: Bool = true, window: TimeInterval? = nil, git: Bool = false) -> [Proof] {
        var p: [Proof] = []
        if quiet { p.append(Guard.quiet(info, ctx, window: window)) }
        p.append(Guard.idle(path, ctx))
        p.append(Guard.unprotected(path, ctx))
        if let u = Guard.untracked(path) { p.append(u) }
        if git, let g = Guard.gitSafe(path) { p.append(g) }
        return p
    }
}

func hours(_ t: TimeInterval) -> String {
    t >= 86400 * 2 ? "\(Int(t / 86400))d" : "\(Int(t / 3600))h"
}

extension String {
    func suffixPath(_ n: Int) -> String { count <= n ? self : "…" + suffix(n - 1) }
}

/// `.git` directories under roots, without descending into heavy dirs.
public func findGitDirs(roots: [String], maxDepth: Int) -> [String] {
    let skip: Set<String> = ["node_modules", ".build", "Library", ".Trash", "DerivedData", ".venv",
                             "venv", "__pycache__", "target", "dist", ".next", "Pods"]
    var out: [String] = []
    func walk(_ dir: String, _ depth: Int) {
        guard depth <= maxDepth else { return }
        let gd = dir + "/.git"
        if exists(gd) { out.append(gd) }   // a dir, or a worktree's gitdir file
        guard let kids = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
        for k in kids where !k.hasPrefix(".") && !skip.contains(k) {
            let p = dir + "/" + k
            var st = stat()
            if lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR { walk(p, depth + 1) }
        }
    }
    for r in roots where isDir(r) { walk(r, 0) }
    return out
}
