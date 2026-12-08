import Foundation

/// How much it costs you if walle is wrong about a candidate.
/// Ordered from "nothing can be lost" to "only you can decide".
public enum Tier: String, Codable, CaseIterable, Comparable, Sendable {
    /// Nothing is lost at all (e.g. merging identical files into APFS clones).
    case lossless
    /// Rebuilt or re-downloaded on demand (caches, old tool versions).
    case regenerable
    /// Leftovers nothing points to anymore (failed git packs, dead scratch dirs).
    case orphan
    /// Might be someone's work. walle only ever proposes these.
    case judgment

    public static func < (a: Tier, b: Tier) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }

    public var blurb: String {
        switch self {
        case .lossless: return "nothing is lost"
        case .regenerable: return "rebuilds on demand"
        case .orphan: return "nothing points to it"
        case .judgment: return "your call"
        }
    }
}

/// Who most likely produced the exhaust.
public enum Agent: String, Codable, Sendable {
    case codex, claude, git, browser, packages, xcode, apps, you, unknown

    public var label: String {
        switch self {
        case .codex: return "codex"
        case .claude: return "claude"
        case .git: return "git"
        case .browser: return "browser"
        case .packages: return "pkg mgr"
        case .xcode: return "xcode"
        case .apps: return "app"
        case .you: return "you"
        case .unknown: return "?"
        }
    }
}

/// What compacting a candidate actually does.
public enum Action: Codable, Sendable, Equatable {
    /// Remove these paths (whole trees).
    case remove(paths: [String])
    /// Remove the *contents* of a directory, keep the directory itself.
    case empty(dir: String)
    /// For each set of identical files, replace every file after the first with an
    /// APFS clone of the first. Every path keeps existing. Frees space, loses nothing.
    case cloneMerge(sets: [[String]])
    /// `git prune --expire=<expire>` in a repository (drops unreachable loose objects).
    case gitPrune(repo: String, expire: String)
    /// Several small actions shown as one row.
    case many([Action])

    public var verb: String {
        switch self {
        case .remove: return "remove"
        case .empty: return "empty"
        case .cloneMerge: return "clone-merge"
        case .gitPrune: return "git prune"
        case .many: return "batch"
        }
    }

    /// Paths this action touches (for guards and the rescue manifest).
    public var touched: [String] {
        switch self {
        case .remove(let p): return p
        case .empty(let d): return [d]
        case .cloneMerge(let s): return s.flatMap { $0 }
        case .gitPrune(let r, _): return [r]
        case .many(let a): return a.flatMap(\.touched)
        }
    }

    /// Paths this action deletes with everything under them; a git prune or clone-merge doesn't.
    public var removes: [String] {
        switch self {
        case .remove(let p): return p
        case .empty(let d): return [d]
        case .many(let a): return a.flatMap(\.removes)
        case .cloneMerge, .gitPrune: return []
        }
    }
}

/// One proof point: a check walle ran, and whether it passed.
public struct Proof: Codable, Sendable {
    public var ok: Bool
    public var check: String   // short id: quiet, idle, unprotected, git, writable, ...
    public var detail: String  // human sentence with the actual measured value

    public init(_ ok: Bool, _ check: String, _ detail: String) {
        self.ok = ok; self.check = check; self.detail = detail
    }
}

/// Something walle thinks you can reclaim, plus everything it checked.
public struct Candidate: Codable, Sendable, Identifiable {
    public var id: String
    public var rule: String
    public var title: String
    public var path: String
    public var bytes: Int64
    public var tier: Tier
    public var agent: Agent
    public var why: String
    public var action: Action
    public var proofs: [Proof]
    /// Newest modification found anywhere inside (deep), if measured.
    public var newest: Date?
    public var newestPath: String?
    /// Read-only trees need an explicit OK before walle makes them writable.
    public var needsForce: Bool = false

    /// All guards passed.
    public var cleared: Bool { proofs.allSatisfy(\.ok) }

    public init(rule: String, title: String, path: String, bytes: Int64, tier: Tier,
                agent: Agent, why: String, action: Action, proofs: [Proof] = [],
                newest: Date? = nil, newestPath: String? = nil) {
        self.id = Candidate.makeID(rule: rule, path: path)
        self.rule = rule; self.title = title; self.path = path; self.bytes = bytes
        self.tier = tier; self.agent = agent; self.why = why; self.action = action
        self.proofs = proofs; self.newest = newest; self.newestPath = newestPath
    }

    /// Short, stable id so `walle compact 3fa9c1` works across scans.
    public static func makeID(rule: String, path: String) -> String {
        var h: UInt64 = 1469598103934665603
        for b in (rule + "|" + path).utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(String(h, radix: 16).suffix(6))
    }
}

/// Not something to delete: a leak at the source worth fixing.
public struct Advisory: Codable, Sendable {
    public var title: String
    public var detail: String
    public var fix: String
    public var bytes: Int64
    public var agent: Agent
}

public struct ScanResult: Codable, Sendable {
    public var at: Date
    public var disk: DiskStatus
    public var forecast: Forecast?
    public var candidates: [Candidate]
    public var heldBack: [Candidate]
    public var advisories: [Advisory]
    public var seconds: Double
    /// Claude Code / Codex's second opinion, when one ran.
    public var review: Review? = nil
    /// How many agent workspaces walle looked in.
    public var workspaces: Int = 0

    public var ready: [Candidate] { candidates.filter(\.cleared) }
    public var readyBytes: Int64 { ready.reduce(0) { $0 + $1.bytes } }
}
