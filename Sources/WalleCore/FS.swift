import Foundation
import CryptoKit

public let home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? FileManager.default.homeDirectoryForCurrentUser.path

public func expand(_ p: String) -> String {
    if p == "~" { return home }
    if p.hasPrefix("~/") { return home + String(p.dropFirst(1)) }
    return p
}

public func tilde(_ p: String) -> String {
    p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p
}

// MARK: - Disk

public struct DiskStatus: Codable, Sendable {
    public var total: Int64
    public var free: Int64
    public var used: Int64 { total - free }
    public var fraction: Double { total > 0 ? Double(used) / Double(total) : 0 }

    /// The data volume that holds the home folder. Same numbers `df` shows.
    public static func current(path: String = home) -> DiskStatus {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return DiskStatus(total: 0, free: 0) }
        let bs = Int64(s.f_bsize)
        return DiskStatus(total: Int64(s.f_blocks) * bs, free: Int64(s.f_bavail) * bs)
    }
}

// MARK: - Tree measurement

public struct TreeInfo: Sendable {
    public var bytes: Int64 = 0
    public var files: Int = 0
    public var newest: Date = .distantPast
    public var newestPath: String = ""
    public var readOnly: Int = 0
    public var exists: Bool = true
}

/// Walks a file or directory: allocated size, file count, newest mtime anywhere inside.
/// Checking the newest file *inside* (not the folder's own date) is the whole point:
/// a folder dated September can hold a file written an hour ago.
public func measure(_ path: String, ignoring: (String) -> Bool = { _ in false }) -> TreeInfo {
    var info = TreeInfo()
    var st = stat()
    guard lstat(path, &st) == 0 else { info.exists = false; return info }
    func note(_ p: String, _ s: stat) {
        let m = Date(timeIntervalSince1970: Double(s.st_mtimespec.tv_sec))
        if m > info.newest, !ignoring(p) { info.newest = m; info.newestPath = p }
    }
    if (st.st_mode & S_IFMT) != S_IFDIR {
        info.bytes = Int64(st.st_blocks) * 512; info.files = 1; note(path, st)
        if st.st_mode & S_IWUSR == 0 { info.readOnly = 1 }
        return info
    }
    // Only *files* count as activity. Folder dates move whenever anything is added or
    // removed (including by cleanups), so they'd make dead folders look alive.
    // fts is far faster than FileManager for big agent trees.
    let cpath = strdup(path)
    defer { free(cpath) }
    var argv: [UnsafeMutablePointer<CChar>?] = [cpath, nil]
    guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return info }
    defer { fts_close(fts) }
    while let ent = fts_read(fts) {
        let info_ = Int32(ent.pointee.fts_info)
        guard let sp = ent.pointee.fts_statp else { continue }
        let s = sp.pointee
        switch info_ {
        case FTS_F, FTS_SL, FTS_DEFAULT:
            info.bytes += Int64(s.st_blocks) * 512
            info.files += 1
            if s.st_mode & S_IWUSR == 0 { info.readOnly += 1 }
            note(String(cString: ent.pointee.fts_path), s)
        default: break
        }
    }
    // Empty tree: fall back to the folder's own date.
    if info.files == 0 { info.newest = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec)); info.newestPath = path }
    return info
}

public func children(_ dir: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted().map { dir + "/" + $0 }
}

public func isDir(_ p: String) -> Bool {
    var d: ObjCBool = false
    return FileManager.default.fileExists(atPath: p, isDirectory: &d) && d.boolValue
}

public func exists(_ p: String) -> Bool { FileManager.default.fileExists(atPath: p) }

public func mtime(_ p: String) -> Date? {
    var st = stat()
    guard lstat(p, &st) == 0 else { return nil }
    return Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec))
}

// MARK: - Who has what open

/// One `lsof` pass, then prefix lookups. Catches open files *and* process working dirs.
public final class OpenFiles: @unchecked Sendable {
    public private(set) var paths: [String: String] = [:]   // path -> process name
    private var sorted: [String] = []

    public init(load: Bool = true) {
        guard load else { return }
        let out = run("/usr/sbin/lsof", ["-n", "-P", "-w", "-F", "cn", "-u", String(getuid())], timeout: 45)
        var cmd = "?"
        for line in out.split(separator: "\n") {
            guard let f = line.first else { continue }
            if f == "c" { cmd = String(line.dropFirst()) }
            else if f == "n", line.dropFirst().first == "/" { paths[String(line.dropFirst())] = cmd }
        }
        sorted = paths.keys.sorted()
    }

    /// First process holding something at or under `prefix`.
    public func holder(under prefix: String) -> (String, String)? {
        if let p = paths[prefix] { return (p, prefix) }
        let pre = prefix.hasSuffix("/") ? prefix : prefix + "/"
        // binary search to first key >= pre
        var lo = 0, hi = sorted.count
        while lo < hi { let mid = (lo + hi) / 2; if sorted[mid] < pre { lo = mid + 1 } else { hi = mid } }
        if lo < sorted.count, sorted[lo].hasPrefix(pre) { return (paths[sorted[lo]]!, sorted[lo]) }
        return nil
    }
}

// MARK: - Processes

@discardableResult
public func run(_ exe: String, _ args: [String], cwd: String? = nil, timeout: Double = 120) -> String {
    runWithStatus(exe, args, cwd: cwd, timeout: timeout).out
}

/// run(), plus the exit status: -1 if it didn't start, non-zero if it failed or timed out.
public func runWithStatus(_ exe: String, _ args: [String], cwd: String? = nil,
                          timeout: Double = 120) -> (out: String, status: Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return ("", -1) }
    var data = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        data = pipe.fileHandleForReading.readDataToEndOfFile(); group.leave()
    }
    if group.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); group.wait() }
    p.waitUntilExit()
    return (String(decoding: data, as: UTF8.self), p.terminationStatus)
}

@discardableResult
public func runStatus(_ exe: String, _ args: [String], cwd: String? = nil) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

public func processList() -> [String] {
    run("/bin/ps", ["-axo", "command="], timeout: 10).split(separator: "\n").map(String.init)
}

// MARK: - Identical files & APFS clones

public func sha256(_ path: String, limit: Int? = nil) -> String? {
    guard let h = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? h.close() }
    var hasher = SHA256()
    var left = limit ?? Int.max
    while left > 0 {
        let chunk = (try? h.read(upToCount: min(8 << 20, left))) ?? nil
        guard let chunk, !chunk.isEmpty else { break }
        hasher.update(data: chunk); left -= chunk.count
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Physical device offset of a file's first block. Two files that report the same
/// offset already share storage (an APFS clone), so merging them would free nothing.
public func physicalOffset(_ path: String) -> Int64? {
    let fd = open(path, O_RDONLY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var l2p = log2phys()
    l2p.l2p_contigbytes = 1
    l2p.l2p_devoffset = 0
    guard fcntl(fd, F_LOG2PHYS_EXT, &l2p) != -1 else { return nil }
    return l2p.l2p_devoffset
}

/// Like run(), but hands each stdout line to `onLine` as it arrives.
@discardableResult
public func runStreaming(_ exe: String, _ args: [String], cwd: String? = nil, timeout: Double = 600,
                         env: [String: String] = [:], onLine: @escaping (String) -> Void) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    var e = ProcessInfo.processInfo.environment
    e["WALLE_ENGINE"] = "1"
    for (k, v) in env { e[k] = v }
    p.environment = e
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = FileHandle.nullDevice
    p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return -1 }
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
    var buf = Data()
    let h = pipe.fileHandleForReading
    while true {
        let chunk = h.availableData
        if chunk.isEmpty { break }
        buf.append(chunk)
        while let nl = buf.firstIndex(of: 0x0A) {
            let line = String(decoding: buf[buf.startIndex..<nl], as: UTF8.self)
            buf.removeSubrange(buf.startIndex...nl)
            onLine(line)
        }
    }
    if !buf.isEmpty { onLine(String(decoding: buf, as: UTF8.self)) }
    p.waitUntilExit()
    killer.cancel()
    return p.terminationStatus
}
