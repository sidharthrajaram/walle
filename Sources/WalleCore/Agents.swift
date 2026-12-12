import Foundation

/// Where coding agents have been. walle only ever looks inside this footprint:
/// - workspaces: every folder Claude Code or Codex ran in (from their own session records)
/// - agent homes: ~/.claude, ~/.codex, ~/.local/share/claude
/// - scratch: /tmp and $TMPDIR entries an agent created or used (named for it, or
///   referenced in a recent transcript)
public struct Workspace: Codable, Sendable, Hashable {
    public var path: String
    public var agents: Set<Agent>
    public var lastSeen: Date
    public var sessions: Int
    /// Home, ~/Desktop, ~/Documents… An agent ran there, but most of what's inside isn't its output.
    public var broad: Bool
    /// Earliest agent session record for this folder that still exists. Anything created before it
    /// can't be shown to be an agent's.
    public var firstSeen: Date = .distantFuture
}

public struct Footprint: Sendable {
    public var workspaces: [Workspace]
    /// canonical tmp path → which agent touched it, and where it was mentioned
    public var scratchRefs: [String: Agent]
    public var installed: [Agent: String]

    public static let homes: [(String, Agent)] = [("~/.claude", .claude), ("~/.local/share/claude", .claude), ("~/.codex", .codex)]

    /// Folders worth searching for repos / twins / stale output (not the broad ones).
    public var deepWorkspaces: [Workspace] { workspaces.filter { !$0.broad } }

    public func agentFor(_ path: String) -> Agent? {
        let p = canonical(path)
        if let a = scratchRefs[p] { return a }
        for (h, a) in Footprint.homes where p.hasPrefix(expand(h) + "/") { return a }
        guard let ws = workspace(for: p) else { return nil }
        // most specific agent: prefer codex/claude over "you" (an extra root you added)
        return ws.agents.sorted { $0.rawValue < $1.rawValue }.first { $0 != .you } ?? ws.agents.first
    }

    public func workspace(for path: String) -> Workspace? {
        workspaces.filter { path == $0.path || path.hasPrefix($0.path + "/") }.max { $0.path.count < $1.path.count }
    }
}

/// /tmp → /private/tmp, /private/var → /var: one spelling per place.
public func canonical(_ p: String) -> String {
    if p.hasPrefix("/tmp/") || p == "/tmp" { return "/private" + p }
    if p.hasPrefix("/private/var/") { return String(p.dropFirst("/private".count)) }
    return p
}

public func which(_ name: String) -> String? {
    let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
    let dirs = path.split(separator: ":").map(String.init) + [expand("~/.local/bin"), "/opt/homebrew/bin", "/usr/local/bin", expand("~/.npm-global/bin"), expand("~/.bun/bin")]
    for d in dirs {
        let p = d + "/" + name
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    return nil
}

public enum Footprints {
    /// Read the agents' own records. Cheap: first lines of session files only.
    public static func discover(days: Double = 60, scratchDays: Double = 10, directive: Directive) -> Footprint {
        var ws: [String: Workspace] = [:]
        let since = Date().addingTimeInterval(-days * 86400)
        func add(_ raw: String, _ agent: Agent, _ at: Date, since first: Date = .distantFuture) {
            let p = (raw as NSString).standardizingPath
            guard p.hasPrefix("/"), isDir(p), directive.isProtected(p) == nil else { return }
            // agent homes and scratch are handled separately
            if Footprint.homes.contains(where: { p == expand($0.0) || p.hasPrefix(expand($0.0) + "/") }) { return }
            if p.hasPrefix("/private/tmp") || p.hasPrefix("/tmp") || p.hasPrefix("/var/folders") || p.hasPrefix("/private/var") { return }
            var w = ws[p] ?? Workspace(path: p, agents: [], lastSeen: .distantPast, sessions: 0, broad: isBroad(p))
            w.agents.insert(agent); w.lastSeen = max(w.lastSeen, at); w.sessions += 1
            if agent != .you { w.firstSeen = min(w.firstSeen, first) }
            ws[p] = w
        }

        // Claude Code: ~/.claude/projects/<encoded cwd>/<session>.jsonl, each line carries "cwd"
        for proj in children(expand("~/.claude/projects")) where isDir(proj) {
            let files = children(proj).filter { $0.hasSuffix(".jsonl") }
            guard let newest = files.max(by: { (mtime($0) ?? .distantPast) < (mtime($1) ?? .distantPast) }),
                  let m = mtime(newest), m >= since else { continue }
            let recent = files.filter { (mtime($0) ?? .distantPast) >= since }.count
            let first = files.compactMap(birthtime).min() ?? m
            for cwd in grepFirst(newest, key: "\"cwd\":\"", limit: 64 * 1024) {
                add(cwd, .claude, m, since: first)
                ws[(cwd as NSString).standardizingPath]?.sessions += max(0, recent - 1)
            }
        }

        // Codex: ~/.codex/sessions/YYYY/MM/DD/*.jsonl, first line is session_meta with cwd + workspace roots
        let codexRoot = expand("~/.codex/sessions")
        let fm = FileManager.default
        if let e = fm.enumerator(atPath: codexRoot) {
            while let rel = e.nextObject() as? String {
                guard rel.hasSuffix(".jsonl") else { continue }
                let f = codexRoot + "/" + rel
                guard let m = mtime(f), m >= since else { continue }
                let head = firstLine(f, limit: 32 * 1024)
                let first = birthtime(f) ?? m
                if let cwd = jsonString(head, key: "\"cwd\":\"") { add(cwd, .codex, m, since: first) }
                if let r = head.range(of: "\"runtime_workspace_roots\":[") {
                    let rest = head[r.upperBound...]
                    if let end = rest.firstIndex(of: "]") {
                        for part in rest[..<end].split(separator: ",") {
                            add(part.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")), .codex, m, since: first)
                        }
                    }
                }
            }
        }

        // Live agent processes: their working dirs count even before a session file exists.
        for cmd in processList() {
            let agent: Agent? = cmd.contains("codex") ? .codex : cmd.contains("claude") ? .claude : nil
            guard let agent, let r = cmd.range(of: "--working-dir ") else { continue }
            let tail = cmd[r.upperBound...]
            add(String(tail.split(separator: " ").first ?? ""), agent, Date())
        }

        for extra in directive.roots { add(expand(extra), .you, Date()) }

        var installed: [Agent: String] = [:]
        if let c = which("claude") { installed[.claude] = c }
        if let c = which("codex") ?? (exists("/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
                                      ? "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex" : nil) {
            installed[.codex] = c
        }

        return Footprint(workspaces: ws.values.sorted { $0.lastSeen > $1.lastSeen },
                         scratchRefs: scratchRefs(days: scratchDays), installed: installed)
    }

    static func isBroad(_ p: String) -> Bool {
        let broad = ["~", "~/Desktop", "~/Documents", "~/Downloads", "~/Developer", "~/code", "~/src", "~/projects",
                     "~/Library", "/", "/Users", "/Applications"].map(expand)
        return broad.contains(p) || p.count <= home.count
    }

    /// /tmp and $TMPDIR entries that recent agent transcripts mention, i.e. ones an agent made or used.
    /// memmem over the raw bytes: gigabytes of session logs in a couple of seconds.
    static func scratchRefs(days: Double) -> [String: Agent] {
        var refs: [String: Agent] = [:]
        let since = Date().addingTimeInterval(-days * 86400)
        let needles = ["/tmp/", "/T/"]
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._@+-".utf8)
        let tmpdir = canonical((NSTemporaryDirectory() as NSString).standardizingPath)
        let sources: [(String, Agent)] = [(expand("~/.claude/projects"), .claude), (expand("~/.codex/sessions"), .codex)]
        for (dir, agent) in sources where isDir(dir) {
            guard let e = FileManager.default.enumerator(atPath: dir) else { continue }
            while let rel = e.nextObject() as? String {
                guard rel.hasSuffix(".jsonl") else { continue }
                let f = dir + "/" + rel
                guard let m = mtime(f), m >= since,
                      let data = FileManager.default.contents(atPath: f) else { continue }
                data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                    guard let base = buf.baseAddress else { return }
                    let n = buf.count
                    for needle in needles {
                        let nb = Array(needle.utf8)
                        var off = 0
                        while off < n, let hit = memmem(base + off, n - off, nb, nb.count) {
                            let start = base.distance(to: UnsafeRawPointer(hit))
                            var end = start + nb.count
                            let p = base.assumingMemoryBound(to: UInt8.self)
                            while end < n, allowed.contains(p[end]) { end += 1 }
                            if end > start + nb.count {
                                let name = String(decoding: UnsafeRawBufferPointer(start: base + start + nb.count, count: end - start - nb.count), as: UTF8.self)
                                if needle == "/tmp/" {
                                    refs["/private/tmp/" + name] = refs["/private/tmp/" + name] ?? agent
                                } else {
                                    refs[tmpdir + "/" + name] = refs[tmpdir + "/" + name] ?? agent
                                }
                            }
                            off = end
                        }
                    }
                }
            }
        }
        // Only names that exist right now, and not app-owned temp (a transcript *mentioning*
        // Fusion's or an app's temp folder doesn't make it agent output).
        return refs.filter { exists($0.key) && !appOwned(($0.key as NSString).lastPathComponent) }
    }

    /// Reverse-DNS names (com.apple.foo, com.openai.sky…) and known app temp dirs belong to apps.
    static func appOwned(_ name: String) -> Bool {
        let parts = name.split(separator: ".")
        if parts.count >= 3, ["com", "org", "net", "io", "ai", "dev", "app"].contains(parts[0].lowercased()) { return true }
        let apps: Set<String> = ["Neutron", "Autodesk", "TemporaryItems", "Cleanup At Startup", "itunescloudd", "powerlog",
                                 "AlTauten", "msoclip", "ExmanProcessMutex", "WebKit", "CrashReporter"]
        return apps.contains(name)
    }

    // MARK: tiny readers

    static func firstLine(_ path: String, limit: Int) -> String {
        guard let h = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? h.close() }
        let d = (try? h.read(upToCount: limit)) ?? Data()
        let s = String(decoding: d ?? Data(), as: UTF8.self)
        return s.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? s
    }

    static func grepFirst(_ path: String, key: String, limit: Int) -> [String] {
        guard let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? h.close() }
        let s = String(decoding: ((try? h.read(upToCount: limit)) ?? Data()) ?? Data(), as: UTF8.self)
        var out = Set<String>()
        var rest = s[...]
        while let r = rest.range(of: key) {
            let after = rest[r.upperBound...]
            if let end = after.firstIndex(of: "\"") { out.insert(String(after[..<end])) }
            rest = after
        }
        return Array(out)
    }

    static func jsonString(_ s: String, key: String) -> String? {
        guard let r = s.range(of: key) else { return nil }
        let after = s[r.upperBound...]
        guard let end = after.firstIndex(of: "\"") else { return nil }
        return String(after[..<end])
    }
}
