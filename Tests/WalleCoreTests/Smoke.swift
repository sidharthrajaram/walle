import XCTest
@testable import WalleCore

final class WalleCoreTests: XCTestCase {
    var tmp: String!

    override func setUp() {
        tmp = (NSTemporaryDirectory() as NSString).appendingPathComponent("walle-test-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        setenv("WALLE_HOME", tmp + "/home", 1)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tmp)
        unsetenv("WALLE_HOME")
    }

    func write(_ rel: String, _ bytes: Int = 4096, age: TimeInterval = 0) -> String {
        let p = tmp + "/" + rel
        try! FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: p, contents: Data((0..<bytes).map { UInt8($0 % 251) }))
        let d = Date().addingTimeInterval(-age)
        try! FileManager.default.setAttributes([.modificationDate: d], ofItemAtPath: p)
        return p
    }

    func testIDsAreStableAndShort() {
        XCTAssertEqual(Candidate.makeID(rule: "a", path: "b"), Candidate.makeID(rule: "a", path: "b"))
        XCTAssertEqual(Candidate.makeID(rule: "a", path: "b").count, 6)
    }

    /// The lesson from the Sept "project" folder: the folder's date lies, the newest file inside doesn't.
    func testNewestIsMeasuredDeepInside() {
        _ = write("proj/old.txt", age: 90 * 86400)
        let fresh = write("proj/deep/er/fresh.txt", age: 60)
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-90 * 86400)], ofItemAtPath: tmp + "/proj")
        let info = WalleCore.measure(tmp + "/proj")
        XCTAssertEqual(info.newestPath, fresh)
        XCTAssertLessThan(Date().timeIntervalSince(info.newest), 3600)
    }

    func testQuietGuard() {
        _ = write("stale/a", age: 3 * 86400)
        let ctx = Context(directive: Directive(), open: OpenFiles(load: false))
        XCTAssertTrue(Guard.quiet(WalleCore.measure(tmp + "/stale"), ctx).ok)
        _ = write("stale/b", age: 600)
        XCTAssertFalse(Guard.quiet(WalleCore.measure(tmp + "/stale"), ctx).ok)
    }

    func testProtectCoversParentsAndChildren() {
        var d = Directive()
        d.protect = [tmp + "/keep"]
        XCTAssertNotNil(d.isProtected(tmp + "/keep/x"))
        XCTAssertNotNil(d.isProtected(tmp), "removing a parent would remove the protected folder")
        XCTAssertNil(d.isProtected(tmp + "/keeper"))
        XCTAssertNotNil(d.isProtected(expand("~/Library/Messages/chat.db")))
    }

    func testCloneMergeIsLossless() throws {
        let a = write("twins/a.bin", 8 << 20, age: 7200)
        let b = write("twins/sub/b.bin", 8 << 20, age: 7200)
        let n = try Compactor.cloneMerge(keep: a, dups: [b])
        XCTAssertEqual(n, 1)
        XCTAssertEqual(sha256(a), sha256(b))
        XCTAssertEqual(physicalOffset(a), physicalOffset(b), "b should now share a's blocks")
        // editing one must not change the other
        let h = FileHandle(forWritingAtPath: b)!; h.write(Data([1, 2, 3])); try h.close()
        XCTAssertNotEqual(sha256(a), sha256(b))
    }

    func testHoldAndRescueRoundTrip() throws {
        let f = write("scratch/run-1/out.log", age: 3 * 86400)
        let dir = (f as NSString).deletingLastPathComponent
        var c = Candidate(rule: "agent.scratch", title: "run-1", path: dir, bytes: 4096, tier: .orphan, agent: .codex,
                          why: "test", action: .remove(paths: [dir]), proofs: [Proof(true, "quiet", "ok")])
        c.needsForce = false
        let o = Compactor.run(c, hold: true, directive: Directive(), open: OpenFiles(load: false))
        XCTAssertTrue(o.ok, o.note)
        XCTAssertTrue(o.held)
        XCTAssertFalse(exists(dir))
        _ = try Holding.rescue(c.id)
        XCTAssertTrue(exists(f))
    }

    func testRecheckRefusesFreshWrites() {
        let dir = tmp + "/scratch2"
        _ = write("scratch2/a", age: 3 * 86400)
        let c = Candidate(rule: "agent.scratch", title: "s", path: dir, bytes: 1, tier: .orphan, agent: .unknown,
                          why: "", action: .remove(paths: [dir]), proofs: [Proof(true, "quiet", "")])
        _ = write("scratch2/new", age: 5) // an agent wrote between scan and compact
        let o = Compactor.run(c, hold: false, directive: Directive(), open: OpenFiles(load: false))
        XCTAssertFalse(o.ok)
        XCTAssertTrue(exists(dir))
    }

    func testNudgeOnlyWhenWorthIt() {
        let disk = DiskStatus(total: 500_000_000_000, free: 100_000_000_000)
        func c(_ b: Int64) -> Candidate {
            Candidate(rule: "agent.scratch", title: "t", path: "/x", bytes: b, tier: .orphan, agent: .codex, why: "w",
                      action: .remove(paths: ["/x"]), proofs: [Proof(true, "quiet", "")])
        }
        XCTAssertNil(Nudge.check(disk: disk, forecast: nil, ready: [c(2_000_000_000)], directive: Directive()))
        let m = Nudge.check(disk: disk, forecast: nil, ready: [c(12_000_000_000)], directive: Directive())
        XCTAssertNotNil(m)
        Nudge.sent(ready: 12_000_000_000)
        XCTAssertNil(Nudge.check(disk: disk, forecast: nil, ready: [c(12_000_000_000)], directive: Directive()))
    }

    func testNotesProtectAndSkipsHold() {
        let keepDir = tmp + "/renders"
        try? FileManager.default.createDirectory(atPath: keepDir, withIntermediateDirectories: true)
        XCTAssertEqual(Prefs.keepPaths(in: "never touch \(keepDir) please").count, 1)
        XCTAssertEqual(Prefs.keepPaths(in: "clear \(keepDir) whenever").count, 0)

        let c = Candidate(rule: "agent.scratch", title: "s", path: "/x/y", bytes: 1_000_000, tier: .orphan, agent: .codex,
                          why: "", action: .remove(paths: ["/x/y"]), proofs: [Proof(true, "quiet", "")])
        Ledger.append(Event(.declined, rule: c.rule, path: c.path, bytes: c.bytes))
        var ready = [c], held: [Candidate] = []
        Verdicts.apply(ready: &ready, held: &held, directive: Directive())
        XCTAssertTrue(ready.isEmpty); XCTAssertEqual(held.count, 1)
        var big = c; big.bytes = 3_000_000
        ready = [big]; held = []
        Verdicts.apply(ready: &ready, held: &held, directive: Directive())
        XCTAssertEqual(ready.count, 1, "grew a lot: ask again")
    }

    /// Codex's turn-diff capture `git add`s the whole folder before each turn; when that dies it
    /// leaves a half-written tmp_pack behind. walle should say Codex did it, and say what stops it.
    func testCodexTurnSnapshotLeftoversAreAttributedToCodex() {
        func repo(_ name: String, codex: Bool) -> String {
            let g = tmp + "/\(name)/.git"
            if codex { _ = write("\(name)/.git/refs/codex/turn-diffs/checkpoints/a/b/1/c", 41) }
            _ = write("\(name)/.git/objects/pack/tmp_pack_old1", 6 << 20, age: 3 * 3600)
            _ = write("\(name)/.git/objects/pack/tmp_pack_old2", 6 << 20, age: 2 * 3600)
            _ = write("\(name)/.git/objects/pack/tmp_pack_live", 6 << 20, age: 300)
            return g
        }
        let codexRepo = repo("snap", codex: true), plainRepo = repo("plain", codex: false)
        let ctx = Context(directive: Directive(), open: OpenFiles(load: false))
        ctx.footprint = Footprint(workspaces: [], scratchRefs: [:], installed: [:])
        ctx.repos = [codexRepo, plainRepo]
        let rule = GitGarbageRule()

        let found = rule.scan(ctx)
        XCTAssertEqual(found.count, 2)
        let snap = found.first { $0.path.hasSuffix("/snap") }!, plain = found.first { $0.path.hasSuffix("/plain") }!
        XCTAssertEqual(snap.agent, .codex)
        XCTAssertEqual(plain.agent, .git)
        XCTAssertEqual(snap.action.touched.count, 2, "the pack written 5 min ago may still be live")
        XCTAssertFalse(snap.action.touched.contains { $0.hasSuffix("tmp_pack_live") })
        XCTAssertFalse(snap.needsForce)

        let advice = rule.advise(ctx)
        XCTAssertEqual(advice.first { $0.agent == .codex }?.title.contains("Codex"), true)
        XCTAssertEqual(advice.first { $0.agent == .git }?.fix.hasPrefix("Nothing for you to do"), true)

        // packed refs count too
        try! FileManager.default.removeItem(atPath: codexRepo + "/refs/codex")
        XCTAssertFalse(hasCodexSnapshots(codexRepo))
        FileManager.default.createFile(atPath: codexRepo + "/packed-refs",
                                       contents: "# pack-refs\n\(String(repeating: "0", count: 40)) refs/codex/turn-diffs/checkpoints/x\n".data(using: .utf8))
        XCTAssertTrue(hasCodexSnapshots(codexRepo))
    }
}

final class ClaudeWorktreeTests: XCTestCase {
    var tmp: String!

    override func setUp() {
        tmp = canonical((NSTemporaryDirectory() as NSString).appendingPathComponent("walle-wt-\(UUID().uuidString)"))
        setenv("WALLE_HOME", tmp + "/home", 1)
        git(["init", "-q", "repo"], in: tmp, mkdir: true)
        git(["commit", "-q", "--allow-empty", "-m", "init"], in: repo)
        git(["worktree", "add", "-q", ".claude/worktrees/feat", "-b", "feat"], in: repo)
        FileManager.default.createFile(atPath: worktree + "/big.bin", contents: Data(count: 21 << 20))
        git(["add", "big.bin"], in: worktree)
        git(["commit", "-q", "-m", "work"], in: worktree)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: tmp)
        unsetenv("WALLE_HOME")
    }

    var repo: String { tmp + "/repo" }
    var worktree: String { repo + "/.claude/worktrees/feat" }

    @discardableResult
    func git(_ args: [String], in dir: String, mkdir: Bool = false) -> String {
        if mkdir { try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        return WalleCore.run("/usr/bin/git", ["-c", "user.name=t", "-c", "user.email=t@t", "-C", dir] + args)
    }

    func ageAll(_ dir: String, days: Double) {
        let old = Date().addingTimeInterval(-days * 86400)
        let e = FileManager.default.enumerator(atPath: dir)!
        while let rel = e.nextObject() as? String {
            try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: dir + "/" + rel)
        }
    }

    func scan() -> [Candidate] {
        let ctx = Context(directive: Directive(), open: OpenFiles(load: false))
        ctx.footprint = Footprint(workspaces: [Workspace(path: repo, agents: [.claude], lastSeen: Date(), sessions: 1, broad: false)],
                                  scratchRefs: [:], installed: [:])
        return ClaudeWorktreeRule().scan(ctx)
    }

    func testFinishedWorktreeIsRemovedAndItsBranchFreed() {
        ageAll(worktree, days: 4)
        let c = scan()
        XCTAssertEqual(c.map(\.path), [worktree])
        XCTAssertTrue(c[0].cleared, c[0].proofs.filter { !$0.ok }.map(\.detail).joined(separator: "; "))

        let o = Compactor.run(c[0], hold: false, directive: Directive(), open: OpenFiles(load: false))
        XCTAssertTrue(o.ok, o.note)
        XCTAssertFalse(exists(worktree))
        XCTAssertFalse(git(["worktree", "list"], in: repo).contains("feat"))
        XCTAssertEqual(runStatus("/usr/bin/git", ["-C", repo, "checkout", "-q", "feat"]), 0, "the branch and its commits stay")
    }

    func testHeldWorktreeComesBackWorking() throws {
        ageAll(worktree, days: 4)
        let c = scan()[0]
        XCTAssertTrue(Compactor.run(c, hold: true, directive: Directive(), open: OpenFiles(load: false)).held)
        XCTAssertFalse(exists(worktree))
        _ = try Holding.rescue(c.id)
        XCTAssertEqual(git(["branch", "--show-current"], in: worktree), "feat\n")
    }

    func testUncommittedWorkHoldsItBack() {
        FileManager.default.createFile(atPath: worktree + "/notes.md", contents: Data("wip".utf8))
        ageAll(worktree, days: 4)
        let c = scan()
        XCTAssertEqual(c.count, 1)
        XCTAssertFalse(c[0].cleared)
        XCTAssertEqual(c[0].proofs.filter { !$0.ok }.map(\.check), ["git"])
    }

    func testCommitsOnlyThisWorktreeCanReachHoldItBack() {
        git(["checkout", "-q", "--detach"], in: worktree)
        git(["commit", "-q", "--allow-empty", "-m", "detached"], in: worktree)
        ageAll(worktree, days: 4)
        let c = scan()
        XCTAssertEqual(c.first?.proofs.filter { !$0.ok }.map(\.check), ["git"])
    }
}
