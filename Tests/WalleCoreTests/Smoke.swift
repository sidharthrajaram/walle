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

    /// A repo with tracked source in src/ and git-ignored output in src/node_modules/ and build/.
    func makeRepo() -> String {
        let repo = tmp + "/repo"
        for f in ["src/main.ts", "src/node_modules/dep/index.js", "build/out.js"] { _ = write("repo/" + f, age: 30 * 86400) }
        try! "node_modules/\nbuild/\n".write(toFile: repo + "/.gitignore", atomically: true, encoding: .utf8)
        WalleCore.run("/usr/bin/git", ["-C", repo, "init", "-q"])
        WalleCore.run("/usr/bin/git", ["-C", repo, "add", "-A"])  // ls-files reads the index: no commit needed
        return repo
    }

    func testUntrackedGuard() {
        let repo = makeRepo()
        XCTAssertEqual(Guard.untracked(repo + "/src")?.ok, false, "tracked source inside a repo")
        XCTAssertEqual(Guard.untracked(repo + "/src/main.ts")?.ok, false)
        XCTAssertNil(Guard.untracked(repo + "/build"), "ignored output stays a candidate")
        XCTAssertNil(Guard.untracked(repo + "/src/node_modules"))
        XCTAssertNil(Guard.untracked(repo), "the repo itself: gitSafe checks it")
        XCTAssertNil(Guard.untracked(write("loose/file")), "outside any work tree")
        try! FileManager.default.createSymbolicLink(atPath: tmp + "/link", withDestinationPath: repo + "/src")
        XCTAssertEqual(Guard.untracked(tmp + "/link")?.ok, false, "a symlink to tracked source")
        XCTAssertEqual(Guard.untracked(tmp + "/link/main.ts")?.ok, false, "through a symlinked parent")
        if exists(repo + "/SRC") {  // case-insensitive volume
            rename(repo + "/src", repo + "/Src")
            XCTAssertEqual(Guard.untracked(repo + "/Src")?.ok, false, "renamed on disk, the index still says src")
            rename(repo + "/Src", repo + "/src")
        }
        WalleCore.run("/usr/bin/git", ["init", "--bare", "-q", repo + "/fix.git"])
        WalleCore.run("/usr/bin/git", ["-C", repo, "add", "fix.git"])
        XCTAssertEqual(Guard.untracked(repo + "/fix.git/config")?.ok, false, "a tracked bare repo: the checkout answers")
        let ctx = Context(directive: Directive(), open: OpenFiles(load: false))
        let proofs = Guard.standard(repo + "/src", WalleCore.measure(repo + "/src"), ctx)
        XCTAssertTrue(proofs.contains { !$0.ok && $0.check == "git" }, "held back at scan")
        try! "broken".write(toFile: repo + "/.git/index", atomically: true, encoding: .utf8)
        XCTAssertEqual(Guard.untracked(repo + "/build")?.ok, false, "git can't answer: hold back")
    }

    func testRecheckRefusesTrackedFiles() {
        let repo = makeRepo()
        func clean(_ a: Action) -> Bool {
            let c = Candidate(rule: "agent.stale-output", title: "t", path: repo, bytes: 1, tier: .judgment, agent: .claude,
                              why: "", action: a, proofs: [Proof(true, "quiet", "")])
            return Compactor.run(c, hold: false, directive: Directive(), open: OpenFiles(load: false)).ok
        }
        XCTAssertFalse(clean(.remove(paths: [repo + "/src"])))
        XCTAssertFalse(clean(.many([.remove(paths: [repo + "/build"]), .empty(dir: repo + "/src")])), "inside a batch too")
        XCTAssertTrue(exists(repo + "/src/main.ts") && exists(repo + "/build"))
        XCTAssertTrue(clean(.remove(paths: [repo + "/build"])), "ignored output still goes")
        XCTAssertFalse(exists(repo + "/build"))
    }
}
