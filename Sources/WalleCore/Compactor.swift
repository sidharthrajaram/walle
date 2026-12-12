import Foundation

public struct Outcome: Codable, Sendable {
    public var id: String
    public var title: String
    public var ok: Bool
    public var freed: Int64        // measured with statfs before/after
    public var held: Bool          // went to holding bay (not freed yet)
    public var note: String
}

public enum CompactError: Error, CustomStringConvertible {
    case guardFailed(String), notFound(String), io(String)
    public var description: String {
        switch self {
        case .guardFailed(let s): return "guard failed: \(s)"
        case .notFound: return "already gone"
        case .io(let s): return s
        }
    }
}

public enum Compactor {
    /// Re-checks guards right before acting, then does it.
    /// - hold: move removals to the holding bay instead of deleting (auto mode).
    /// - force: unlock write-protected trees the candidate flagged.
    public static func run(_ c: Candidate, hold: Bool, force: Bool = false, directive: Directive = .load(),
                           open: OpenFiles? = nil) -> Outcome {
        let before = DiskStatus.current().free
        var note = ""
        var held = false
        do {
            try recheck(c, directive: directive, open: open ?? OpenFiles(), force: force)
            try perform(c.action, c, hold: hold, force: force, directive: directive, note: &note, held: &held)
        } catch {
            if case CompactError.notFound = error { LastScan.drop([c.id]) }
            return Outcome(id: c.id, title: c.title, ok: false, freed: 0, held: false, note: "\(error)")
        }
        let freed = max(0, DiskStatus.current().free - before)
        Ledger.append(Event(held ? .held : .compacted, rule: c.rule, path: c.path, bytes: held ? c.bytes : freed,
                            agent: c.agent))
        if !held && freed < c.bytes / 3 && c.bytes > 100 * MB {
            note = note.isEmpty ? "freed less than its size: some blocks are shared with other files (APFS clones/snapshots)" : note
        }
        LastScan.drop([c.id])
        return Outcome(id: c.id, title: c.title, ok: true, freed: freed, held: held, note: note)
    }

    static func perform(_ action: Action, _ c: Candidate, hold: Bool, force: Bool, directive: Directive,
                        note: inout String, held: inout Bool) throws {
            switch action {
            case .many(let actions):
                for a in actions { try perform(a, c, hold: hold, force: force, directive: directive, note: &note, held: &held) }
            case .remove(let paths):
                let holdThis = hold && c.tier != .regenerable && c.tier != .lossless
                if holdThis {
                    try Holding.hold(c, paths: paths.filter(exists))
                    held = true
                    note = "in holding bay for \(Int(directive.holdHours))h, `walle rescue \(c.id)` to undo"
                } else {
                    for p in paths where exists(p) { try remove(p, force: force || c.needsForce && force) }
                }
            case .empty(let dir):
                for p in children(dir) { try remove(p, force: force) }
            case .cloneMerge(let sets):
                var n = 0
                for s in sets { n += try cloneMerge(keep: s[0], dups: Array(s.dropFirst())) }
                note = "\(n) files now share storage"
            case .removeDockerImage(let id):
                if hold { throw CompactError.guardFailed("Docker images can't go to the holding bay") }
                guard let docker = DockerImageRule.docker, runStatus(docker, ["image", "rm", id]) == 0 else {
                    throw CompactError.io("docker refused to remove \(id.prefix(19))")
                }
                note = "the space comes back inside Docker's VM disk"
            case .gitPrune(let repo, let expire):
                let st = runStatus("/usr/bin/git", ["-C", repo, "prune", "--expire=\(expire)"])
                if st != 0 { throw CompactError.io("git prune exited \(st)") }
            }
    }

    /// The real git dir of a work tree (a worktree's .git is a file pointing elsewhere).
    static func gitDir(_ work: String) -> String {
        let g = work + "/.git"
        if let txt = try? String(contentsOfFile: g, encoding: .utf8), txt.hasPrefix("gitdir:") {
            let d = txt.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
            return d.hasPrefix("/") ? d : (work as NSString).appendingPathComponent(d)
        }
        return g
    }

    static func recheck(_ c: Candidate, directive: Directive, open: OpenFiles, force: Bool) throws {
        if case .removeDockerImage(let id) = c.action {
            guard let docker = DockerImageRule.docker, runStatus(docker, ["image", "inspect", id]) == 0 else { throw CompactError.notFound(id) }
            if !WalleCore.run(docker, ["ps", "-aq", "--filter", "ancestor=\(id)"], timeout: 30).isEmpty {
                throw CompactError.guardFailed("a container uses \(id.prefix(19)) now")
            }
            return
        }
        let touched = c.action.touched
        guard touched.contains(where: exists) else { throw CompactError.notFound(c.path) }
        for p in touched {
            if let r = directive.isProtected(p) { throw CompactError.guardFailed("\(tilde(p)) is protected (\(r))") }
            // A git prune only touches unreachable objects: what matters is the object store, not
            // someone working (or sitting with a shell) in the checkout.
            var scope = p
            if case .gitPrune = c.action { scope = gitDir(p) + "/objects" }
            if let (proc, f) = open.holder(under: scope) { throw CompactError.guardFailed("\(proc) has \(tilde(f)) open") }
        }
        if c.needsForce && !force { throw CompactError.guardFailed("write-protected; rerun with --force if you mean it") }
        // Quiet window again: something may have been written since the scan.
        let quietRules: Set<String> = ["agent.scratch", "agent.stale-output", "codex.undo", "codex.worktrees", "agent.transcripts", "analyst.find"]
        if quietRules.contains(c.rule) {
            let window = c.rule == "agent.stale-output" ? directive.staleDays * 86400 : directive.quiet
            for p in touched {
                let i = measure(p)
                if Date().timeIntervalSince(i.newest) < window {
                    throw CompactError.guardFailed("\(tilde(i.newestPath)) was written \(age(i.newest)) ago")
                }
            }
        }
    }

    static func remove(_ p: String, force: Bool) throws {
        do { try FileManager.default.removeItem(atPath: p) }
        catch {
            guard force else { throw CompactError.io("\(tilde(p)): \(error.localizedDescription)") }
            runStatus("/bin/chmod", ["-R", "u+w", p])
            do { try FileManager.default.removeItem(atPath: p) }
            catch { throw CompactError.io("\(tilde(p)): \(error.localizedDescription)") }
        }
    }

    /// Replace each dup with an APFS clone of keep, after re-verifying contents.
    /// clonefile → copy mode/dates → atomic rename over the dup.
    static func cloneMerge(keep: String, dups: [String]) throws -> Int {
        guard let want = sha256(keep) else { throw CompactError.notFound(keep) }
        var n = 0
        for d in dups {
            guard sha256(d) == want else { continue } // changed since scan: leave it
            let tmp = d + ".walle-clone"
            unlink(tmp)
            guard clonefile(keep, tmp, 0) == 0 else { throw CompactError.io("clonefile failed for \(tilde(d)): errno \(errno)") }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: d) {
                let keepAttrs: [FileAttributeKey: Any] = attrs.filter {
                    [.posixPermissions, .modificationDate, .creationDate].contains($0.key)
                }
                try? FileManager.default.setAttributes(keepAttrs, ofItemAtPath: tmp)
            }
            guard rename(tmp, d) == 0 else { unlink(tmp); throw CompactError.io("rename failed for \(tilde(d))") }
            n += 1
        }
        return n
    }
}

// MARK: - Holding bay

/// Auto-mode removals wait here so `walle rescue` can put them back.
/// Same volume, so moving in is instant. Space comes back when the bay is purged:
/// after holdHours, or sooner, oldest first, when free space drops under the floor.
public struct Hold: Codable, Sendable {
    public var id: String
    public var rule: String
    public var title: String
    public var bytes: Int64
    public var at: Date
    public var items: [Item]
    public struct Item: Codable, Sendable { public var original: String; public var stored: String }
}

public enum Holding {
    public static var dir: String { Directive.dir + "/holding" }

    static func hold(_ c: Candidate, paths: [String]) throws {
        let bay = dir + "/\(Int(Date().timeIntervalSince1970))-\(c.id)"
        try FileManager.default.createDirectory(atPath: bay, withIntermediateDirectories: true)
        var items: [Hold.Item] = []
        for (i, p) in paths.enumerated() where exists(p) {
            let dest = bay + "/\(i)-" + (p as NSString).lastPathComponent
            if rename(p, dest) != 0 {
                throw CompactError.io("can't move \(tilde(p)) to holding bay (errno \(errno)); not on the same volume?")
            }
            items.append(.init(original: p, stored: dest))
        }
        let h = Hold(id: c.id, rule: c.rule, title: c.title, bytes: c.bytes, at: Date(), items: items)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = .prettyPrinted
        try enc.encode(h).write(to: URL(fileURLWithPath: bay + "/manifest.json"))
    }

    public static func list() -> [(bay: String, hold: Hold)] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return children(dir).compactMap { bay in
            guard let d = FileManager.default.contents(atPath: bay + "/manifest.json"),
                  let h = try? dec.decode(Hold.self, from: d) else { return nil }
            return (bay, h)
        }.sorted { $0.hold.at < $1.hold.at }
    }

    public static func rescue(_ id: String) throws -> Hold {
        let bays = list().filter { $0.hold.id == id || $0.bay.hasSuffix(id) }
        guard var merged = bays.first?.hold else {
            throw CompactError.notFound("nothing with id \(id) in the holding bay")
        }
        merged.items = bays.flatMap(\.hold.items)
        for (bay, h) in bays { try restore(bay, h) }
        return merged
    }

    static func restore(_ bay: String, _ h: Hold) throws {
        for it in h.items {
            if exists(it.original) { throw CompactError.io("\(tilde(it.original)) exists again; not overwriting") }
            try FileManager.default.createDirectory(atPath: (it.original as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            guard rename(it.stored, it.original) == 0 else { throw CompactError.io("couldn't restore \(tilde(it.original))") }
        }
        try? FileManager.default.removeItem(atPath: bay)
        Ledger.append(Event(.rescued, rule: h.rule, path: h.items.first?.original, bytes: h.bytes))
    }

    /// Purge expired holds, and (under pressure) the oldest ones until above the floor.
    @discardableResult
    public static func purge(directive: Directive = .load(), all: Bool = false) -> Int64 {
        var freedTotal: Int64 = 0
        let floor = Int64(directive.floorGB * 1e9)
        for (bay, h) in list() {
            let expired = Date().timeIntervalSince(h.at) > directive.holdHours * 3600
            let pressure = DiskStatus.current().free < floor
            guard all || expired || pressure else { continue }
            let before = DiskStatus.current().free
            runStatus("/bin/chmod", ["-R", "u+w", bay])
            try? FileManager.default.removeItem(atPath: bay)
            let freed = max(0, DiskStatus.current().free - before)
            freedTotal += freed
            Ledger.append(Event(.purged, rule: h.rule, path: h.items.first?.original, bytes: freed))
        }
        return freedTotal
    }
}

