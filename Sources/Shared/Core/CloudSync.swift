#if os(macOS)
import AppKit
#endif
import CryptoKit
import Foundation
import Observation

/// The Cloud folder: a folder on this Mac kept in two-way sync with a folder
/// on the server, like OneDrive.
///
/// How it stays incremental: after every file it copies, it records what
/// both sides looked like (size, modification times) in its state file. A
/// pass only moves files whose size or time differs from that record —
/// everything else is left alone, however many times it runs.
///
/// Safety rules (nothing is ever lost):
///   * a delete only spreads for an item that was synced before;
///   * deleted here → the server's Trash (restorable for 30 days);
///     deleted on the server → this Mac's Trash;
///   * a changed file replaces the other copy — the server keeps the old
///     version in its Trash;
///   * changed on both sides → both kept ("name (conflict … from this Mac)");
///   * many deletions at once (more than 20 and over a quarter of the
///     folder) wait for you to confirm;
///   * a server listing that was cut short spreads no deletions at all.
///
/// v3.7, for slow or unsteady links (1 Mbit/s upload, sleep, Tailscale
/// blinking): transfers resume where they stopped instead of starting over,
/// progress is saved after every file, a file that keeps failing waits
/// longer before the next try, and both sides skip exactly the same names.
@MainActor
@Observable
final class CloudSync {
    struct Config: Codable, Equatable {
        var enabled = false
        var localPath = ""
        var remotePath = ""
    }

    /// What one item looked like on both sides after it last synced.
    struct Rec: Codable {
        var dir: Bool
        var size: Int64
        var lm: Double          // local modification time
        var rm: Double          // server modification time
    }

    /// An upload the server has part of (its upload id), to resume.
    struct PendingUp: Codable { var id: String; var size: Int64; var lm: Double }
    /// A download with part of it on disk, to resume.
    struct PendingDown: Codable { var size: Int64; var rm: Double }

    struct Saved: Codable {
        var items: [String: Rec] = [:]
        var uploads: [String: PendingUp] = [:]
        var downloads: [String: PendingDown] = [:]
    }

    struct Item: Sendable { var dir: Bool; var size: Int64; var mtime: Double; var busy = false }

    struct Failure { var count: Int; var until: Date; var message: String }

    var storedConfig: Config
    var config: Config {
        get { storedConfig }
        set { storedConfig = newValue; saveConfig() }
    }
    var status = "Off"
    var detail = ""
    var lastSync: Date?
    var running = false
    var busy = false
    var log: [String] = []
    var pendingDeletes: (local: [String], remote: [String])?
    var deferredRemoteDeletes = 0
    var errors: [String] = []
    /// Files that can't go to the server as named (e.g. a backslash).
    var unsupported: [String] = []
    var syncedCount = 0
    /// The file moving right now and how far along it is.
    var current: (name: String, done: Int64, total: Int64)?

    @ObservationIgnored private var saved = Saved()
    @ObservationIgnored private var lastSave = Date.distantPast
    @ObservationIgnored private var failures: [String: Failure] = [:]
    @ObservationIgnored private var remoteVersion: String?
    @ObservationIgnored private var remoteCache: [String: Item] = [:]
    @ObservationIgnored private var remoteAbs = ""
    @ObservationIgnored private var lastLocalSig = 0
    @ObservationIgnored private var lastRemoteCheck = Date.distantPast
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var poke = false
    @ObservationIgnored private var approvedDeletes = false
    @ObservationIgnored weak var api: APIClient?

    #if os(macOS)
    static let defaultLocal = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Home Server").path
    #else
    /// iPhone/iPad: "On My iPhone › Home Server › Cloud" in the Files app.
    /// Always under Documents (the app's folder moves between installs, so
    /// a saved absolute path would go stale).
    nonisolated static var defaultLocal: String { documents.appendingPathComponent("Cloud", isDirectory: true).path }
    nonisolated static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    #endif
    static let chunk: Int64 = 4 * 1024 * 1024

    init() {
        if let d = UserDefaults.standard.data(forKey: "cloud-config"),
           let c = try? JSONDecoder().decode(Config.self, from: d) {
            storedConfig = c
        } else {
            storedConfig = Config()
        }
        loadState()
        syncedCount = saved.items.count
    }

    var localURL: URL {
        #if os(macOS)
        URL(fileURLWithPath: config.localPath.isEmpty ? Self.defaultLocal : config.localPath)
        #else
        URL(fileURLWithPath: Self.defaultLocal)
        #endif
    }

    /// Deleted on the server → the Mac's Trash; on iPhone, a "Deleted from
    /// the server" folder next to the Cloud folder (outside the sync).
    nonisolated static func moveToLocalTrash(_ url: URL) throws {
        #if os(macOS)
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        #else
        let bin = documents.appendingPathComponent("Deleted from the server", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        var dest = bin.appendingPathComponent(url.lastPathComponent)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = bin.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent) \(n)")
                .appendingPathExtension(url.pathExtension)
            n += 1
        }
        try FileManager.default.moveItem(at: url, to: dest)
        #endif
    }

    // ------------------------------------------------------------------ names (the same rule on both sides)

    enum NameRule { case sync, skip, unsupported(String) }

    /// Skipped on BOTH sides: hidden files, editors' temporary files, and
    /// what the server keeps to itself. Unsupported: names the server would
    /// change on upload (it would then look like a different file).
    nonisolated static func rule(_ name: String) -> NameRule {
        if name.hasPrefix(".") || name.hasPrefix("~$") || name.hasPrefix(".hs-") { return .skip }
        if ["Icon\r", "desktop.ini", "Thumbs.db", "lost+found"].contains(name) { return .skip }
        let lower = name.lowercased()
        if lower.hasSuffix(".tmp") || lower.hasSuffix(".part") || lower.hasSuffix(".upload-part")
            || lower.hasSuffix(".crdownload") || lower.hasSuffix(".download") { return .skip }
        if name.contains("\\") { return .unsupported("has a backslash (\\)") }
        if name.unicodeScalars.contains(where: { $0.value < 0x20 }) { return .unsupported("has a control character") }
        if name != name.trimmingCharacters(in: .whitespaces) { return .unsupported("starts or ends with a space") }
        if name.hasSuffix(".") { return .unsupported("ends with a dot") }
        if name.count > 180 { return .unsupported("is longer than 180 characters") }
        return .sync
    }

    nonisolated static func pathRule(_ rel: String) -> NameRule {
        for part in rel.split(separator: "/") {
            switch rule(String(part)) {
            case .sync: continue
            case let other: return other
            }
        }
        return .sync
    }

    // ------------------------------------------------------------------ control

    func start(api: APIClient) {
        self.api = api
        guard config.enabled, loop == nil else { return }
        running = true
        status = "Starting…"
        loop = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.config.enabled {
                await self.syncOnce()
                for _ in 0..<15 {                       // ~15 s, or sooner when poked
                    if Task.isCancelled || self.poke { break }
                    try? await Task.sleep(for: .seconds(1))
                }
                self.poke = false
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        running = false
        status = config.enabled ? "Paused" : "Off"
        saveState(force: true)
    }

    func syncNow() {
        lastRemoteCheck = .distantPast
        failures = failures.filter { $0.value.count >= 4 }     // "Sync now" retries the recent failures
        poke = true
        if loop == nil, let api { start(api: api) }
    }

    /// Turn on with a local folder and a server folder.
    func enable(local: String, remote: String, api: APIClient) {
        if config.localPath != local || config.remotePath != remote {
            saved = Saved()                              // a different pair: start from scratch (no deletes)
            saveState(force: true)
            remoteVersion = nil
            remoteCache = [:]
        }
        config = Config(enabled: true, localPath: local, remotePath: remote)
        start(api: api)
    }

    func disable() {
        config.enabled = false
        stop()
    }

    /// "Yes, delete them" for the mass-delete guard.
    func approveDeletes() {
        approvedDeletes = true
        pendingDeletes = nil
        syncNow()
    }

    /// "No, bring them back": forget that those items were synced, so the
    /// side that still has them copies them back.
    func restoreDeletes() {
        if let p = pendingDeletes {
            for r in p.local + p.remote { forget(r) }
            saveState(force: true)
        }
        pendingDeletes = nil
        syncNow()
    }

    private func forget(_ rel: String) {
        saved.items = saved.items.filter { $0.key != rel && !$0.key.hasPrefix(rel + "/") }
    }

    // ------------------------------------------------------------------ one pass

    func syncOnce() async {
        guard let api, config.enabled, !busy else { return }
        busy = true
        defer { busy = false; current = nil; saveState(force: true) }
        errors = []
        do {
            try ensureLocalFolder()
            let scanned = try await Task.detached(priority: .utility) { [root = localURL] in
                try CloudSync.scan(root)
            }.value
            unsupported = scanned.unsupported
            let local = scanned.items
            let sig = Self.signature(local)
            let localChanged = sig != lastLocalSig
            if !localChanged && remoteVersion != nil && Date().timeIntervalSince(lastRemoteCheck) < 30 {
                status = pendingDeletes == nil ? "Up to date" : "Waiting for you"
                return
            }
            let (remote, truncated) = try await fetchRemote(api)
            lastRemoteCheck = Date()
            try await reconcile(local: local, remote: remote, truncated: truncated, api: api)
            let after = try await Task.detached(priority: .utility) { [root = localURL] in try CloudSync.scan(root) }.value
            lastLocalSig = Self.signature(after.items)
            lastSync = Date()
            syncedCount = saved.items.count
            let waiting = failures.filter { $0.value.until > Date() }.count
            status = pendingDeletes != nil ? "Waiting for you"
                : deferredRemoteDeletes > 0 ? "Up to date · \(deferredRemoteDeletes) deletion(s) wait for home/Tailscale"
                : waiting > 0 ? "Up to date · \(waiting) file(s) will retry"
                : errors.isEmpty ? "Up to date" : "Up to date, with \(errors.count) problem(s)"
            detail = "\(saved.items.count) items in sync"
        } catch {
            status = "Waiting for the connection"
            detail = error.localizedDescription
        }
    }

    nonisolated private static func signature(_ items: [String: Item]) -> Int {
        items.reduce(0) { $0 ^ $1.key.hashValue ^ Int($1.value.size) &* 31 ^ Int($1.value.mtime * 1000) }
    }

    private func ensureLocalFolder() throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: localURL.path, isDirectory: &isDir) {
            try fm.createDirectory(at: localURL, withIntermediateDirectories: true)
            #if os(macOS)
            if let icon = NSImage(named: NSImage.applicationIconName) {
                NSWorkspace.shared.setIcon(icon, forFile: localURL.path, options: [])
            }
            #endif
        } else if !isDir.boolValue {
            throw AppError.message("\(localURL.path) is a file, not a folder.")
        }
    }

    private func fetchRemote(_ api: APIClient) async throws -> ([String: Item], Bool) {
        if remoteAbs.isEmpty {
            // First look this run: make sure the server folder exists.
            let parts = config.remotePath.split(separator: "/").map(String.init)
            guard let name = parts.last else { throw AppError.message("Choose a server folder.") }
            try await api.action("POST", "/files/mkdir", json: ["root": "cloud", "path": parts.dropLast().joined(separator: "/"),
                                                                 "name": name, "exist_ok": true])
        }
        var q = ["root": "cloud", "path": config.remotePath]
        if let v = remoteVersion, !remoteCache.isEmpty, !remoteAbs.isEmpty { q["if_not"] = v }
        let j = try await api.request("GET", "/files/tree", query: q)
        if j["unchanged"].isTrue { return (remoteCache, false) }
        guard j["writable"].isTrue else { throw AppError.message("You can't write to \(config.remotePath) on the server.") }
        var out: [String: Item] = [:]
        for e in j["entries"].array {
            let rel = e["path"].text
            guard case .sync = Self.pathRule(rel) else { continue }        // the same rule as this Mac
            out[rel] = Item(dir: e["dir"].isTrue, size: Int64(e["size"].double ?? 0), mtime: e["mtime"].double ?? 0)
        }
        remoteAbs = j["abs"].text
        let truncated = j["truncated"].isTrue
        if !truncated { remoteVersion = j["version"].string; remoteCache = out }
        return (out, truncated)
    }

    /// Everything under `root` that syncs, keyed by path relative to it, and
    /// the names that can't (for the window).
    nonisolated static func scan(_ root: URL) throws -> (items: [String: Item], unsupported: [String]) {
        let fm = FileManager.default
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                                      .contentModificationDateKey]
        guard let en = fm.enumerator(at: URL(fileURLWithPath: base), includingPropertiesForKeys: keys,
                                     options: []) else { return ([:], []) }
        var out: [String: Item] = [:], bad: [String] = []
        let now = Date().timeIntervalSince1970
        for case let url as URL in en {
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(base + "/") else { continue }
            let rel = String(full.dropFirst(base.count + 1))
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isSymbolicLink != true else { continue }
            switch rule(url.lastPathComponent) {
            case .skip:
                if v.isDirectory == true { en.skipDescendants() }
                continue
            case .unsupported(let why):
                bad.append("\(rel) — \(why)")
                if v.isDirectory == true { en.skipDescendants() }
                continue
            case .sync:
                break
            }
            if v.isDirectory == true {
                out[rel] = Item(dir: true, size: 0, mtime: 0)
            } else if v.isRegularFile == true {
                let m = v.contentModificationDate?.timeIntervalSince1970 ?? 0
                // Still being written: present, but left alone until it settles.
                out[rel] = Item(dir: false, size: Int64(v.fileSize ?? 0), mtime: m, busy: now - m < 3)
            }
        }
        return (out, bad)
    }

    // ------------------------------------------------------------------ the decisions

    private func reconcile(local: [String: Item], remote: [String: Item], truncated: Bool, api: APIClient) async throws {
        var mkLocal: [String] = [], mkRemote: [String] = [], up: [String] = [], down: [String] = []
        var conflicts: [String] = [], delLocal: [String] = [], delRemote: [String] = []
        var adopt: [(String, Item, Item)] = []

        func changed(_ a: Item, _ size: Int64, _ m: Double) -> Bool { a.size != size || abs(a.mtime - m) > 1.0 }

        let all = Set(local.keys).union(remote.keys).union(saved.items.keys)
        for rel in all.sorted() {
            let l = local[rel], r = remote[rel], b = saved.items[rel]
            if l?.busy == true { continue }
            switch (l, r) {
            case let (l?, r?):
                if l.dir != r.dir { conflicts.append(rel); continue }
                if l.dir { if b == nil { saved.items[rel] = Rec(dir: true, size: 0, lm: 0, rm: 0) }; continue }
                guard let b else {
                    if l.size == r.size { adopt.append((rel, l, r)) } else { conflicts.append(rel) }
                    continue
                }
                let lc = changed(l, b.size, b.lm), rc = changed(r, b.size, b.rm)
                if lc && rc {
                    if l.size == r.size && abs(l.mtime - r.mtime) < 2 { adopt.append((rel, l, r)) } else { conflicts.append(rel) }
                } else if lc { up.append(rel) } else if rc { down.append(rel) }
            case let (l?, nil):
                if let b, !truncated {
                    // Synced before, gone from the server: deleted there — unless changed here since.
                    if l.dir || !changed(l, b.size, b.lm) { delLocal.append(rel) } else { up.append(rel) }
                } else if b == nil {
                    if l.dir { mkRemote.append(rel) } else { up.append(rel) }
                }
            case let (nil, r?):
                if let b {
                    if r.dir || !changed(r, b.size, b.rm) { delRemote.append(rel) } else { down.append(rel) }
                } else {
                    if r.dir { mkLocal.append(rel) } else { down.append(rel) }
                }
            case (nil, nil):
                saved.items.removeValue(forKey: rel)          // gone from both sides
            }
        }

        // Files that failed recently wait for their next try.
        let now = Date()
        let resting = Set(failures.filter { $0.value.until > now }.map(\.key))
        up.removeAll { resting.contains($0) }
        down.removeAll { resting.contains($0) }

        // A folder is only deleted when nothing new or changed is inside it.
        let keep = Set(up + down + mkLocal + mkRemote + conflicts + Array(resting)
                       + local.filter { $0.value.busy }.map(\.key))
        func safeTop(_ list: [String]) -> [String] {
            let set = Set(list)
            return list.filter { rel in
                !keep.contains(where: { $0.hasPrefix(rel + "/") })
                && !set.contains(where: { rel.hasPrefix($0 + "/") })          // the parent goes, this goes with it
            }
        }
        delLocal = safeTop(delLocal)
        delRemote = safeTop(delRemote)

        // Mass-delete guard.
        let dels = delLocal.count + delRemote.count
        if dels > 20 && Double(dels) > Double(max(saved.items.count, 1)) * 0.25 && !approvedDeletes {
            pendingDeletes = (delLocal, delRemote)
            delLocal = []
            delRemote = []
        } else {
            approvedDeletes = false
        }

        for (rel, l, r) in adopt { saved.items[rel] = Rec(dir: false, size: l.size, lm: l.mtime, rm: r.mtime) }
        if !adopt.isEmpty { saveState() }

        let total = mkLocal.count + mkRemote.count + up.count + down.count + conflicts.count + delLocal.count + delRemote.count
        var done = 0
        func step(_ what: String) {
            done += 1
            status = "Syncing \(done) of \(total)…"
            detail = what
        }

        for rel in mkLocal.sorted(by: { $0.count < $1.count }) {
            step(rel)
            await attempt(rel) {
                try FileManager.default.createDirectory(at: self.localURL.appendingPathComponent(rel), withIntermediateDirectories: true)
                self.saved.items[rel] = Rec(dir: true, size: 0, lm: 0, rm: 0)
            }
        }
        for rel in mkRemote.sorted(by: { $0.count < $1.count }) {
            step(rel)
            await attempt(rel) {
                let (parent, name) = Self.split(self.config.remotePath + "/" + rel)
                try await api.action("POST", "/files/mkdir", json: ["root": "cloud", "path": parent, "name": name, "exist_ok": true])
                self.saved.items[rel] = Rec(dir: true, size: 0, lm: 0, rm: 0)
            }
        }
        for rel in conflicts {
            step("conflict: \(rel)")
            await attempt(rel) { try await self.resolveConflict(rel) }
        }
        // Small files first: a big video doesn't hold up a hundred documents.
        for rel in down.sorted(by: { (remote[$0]?.size ?? 0) < (remote[$1]?.size ?? 0) }) {
            step("↓ \(rel)")
            await attempt(rel) { try await self.download(rel, remote: remote[rel]!, api: api) }
        }
        for rel in up.sorted(by: { (local[$0]?.size ?? 0) < (local[$1]?.size ?? 0) }) {
            step("↑ \(rel)")
            await attempt(rel) { try await self.upload(rel, api: api) }
        }
        for rel in delLocal {
            step("🗑 \(rel)")
            await attempt(rel) {
                let url = self.localURL.appendingPathComponent(rel)
                if FileManager.default.fileExists(atPath: url.path) {
                    try CloudSync.moveToLocalTrash(url)
                }
                self.forget(rel)
                self.note("Moved to this \(Platform.noun)'s Trash: \(rel) (deleted on the server)")
            }
        }
        deferredRemoteDeletes = 0
        if !delRemote.isEmpty {
            step("🗑 \(delRemote.count) on the server")
            do {
                let j = try await api.request("POST", "/files/trash", json: ["root": "cloud",
                                              "paths": delRemote.map { config.remotePath + "/" + $0 }],
                                              askApproval: false)
                for rel in delRemote { forget(rel) }
                for e in j["errors"].array { errors.append(e.text) }
                note("Moved to the server's Trash: \(delRemote.count) item(s) deleted on this \(Platform.noun)")
            } catch let e as AppError where e.code == "admin_approval_required" || e.code == "http_401" {
                deferredRemoteDeletes = delRemote.count     // users outside: deletes need the admin; try at home
            }
        }
    }

    /// Run one step. Success clears its failure record and saves progress;
    /// a failure waits 1, 5, 30, then 120 minutes before the next try.
    private func attempt(_ rel: String, _ work: () async throws -> Void) async {
        do {
            try await work()
            failures.removeValue(forKey: rel)
            saveState()
        } catch {
            // The connection dropped (sleep, Tailscale, Wi-Fi): not the file's
            // fault. No back-off; the next pass resumes it where it stopped.
            var network = error is URLError
            if let e = error as? AppError, case .unreachable = e { network = true }
            if network {
                errors.append("\(rel): paused — connection dropped; it resumes on its own")
                saveState()
                return
            }
            let n = (failures[rel]?.count ?? 0) + 1
            let wait = [60.0, 300, 1800, 7200][min(n - 1, 3)]
            failures[rel] = Failure(count: n, until: Date().addingTimeInterval(wait), message: error.localizedDescription)
            errors.append("\(rel): \(error.localizedDescription) — next try in \(Int(wait / 60)) min")
            saveState()
        }
    }

    private static func split(_ path: String) -> (String, String) {
        var parts = path.split(separator: "/").map(String.init)
        let name = parts.popLast() ?? ""
        return (parts.joined(separator: "/"), name)
    }

    // ------------------------------------------------------------------ transfers

    /// Downloads in 4 MB pieces into a hidden partial file next to the
    /// destination, so a dropped connection resumes from the last piece.
    private func download(_ rel: String, remote r: Item, api: APIClient) async throws {
        let fm = FileManager.default
        let dest = localURL.appendingPathComponent(rel)
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tag = SHA256.hash(data: Data(rel.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let part = dest.deletingLastPathComponent().appendingPathComponent(".hs-part-\(tag)")
        // A partial file only counts if the server file is still the same one.
        if let p = saved.downloads[rel], p.size != r.size || abs(p.rm - r.mtime) > 1 {
            try? fm.removeItem(at: part)
        }
        if !fm.fileExists(atPath: part.path) {
            fm.createFile(atPath: part.path, contents: nil)
            saved.downloads[rel] = PendingDown(size: r.size, rm: r.mtime)
            saveState(force: true)
        }
        let fh = try FileHandle(forWritingTo: part)
        defer { try? fh.close() }
        var have = Int64(try fh.seekToEnd())
        if have > r.size { try fh.truncate(atOffset: 0); have = 0 }
        let q = ["root": "cloud", "path": config.remotePath + "/" + rel]
        current = (rel, have, r.size)
        while have < r.size {
            let end = min(have + Self.chunk, r.size) - 1
            let piece = try await api.data("/files/download", query: q, headers: ["Range": "bytes=\(have)-\(end)"])
            guard !piece.isEmpty else { throw AppError.message("The server sent nothing for \(rel).") }
            // A server that ignores Range sends the whole file: take it as-is.
            if have == 0 && Int64(piece.count) == r.size {
                try fh.truncate(atOffset: 0)
                try fh.write(contentsOf: piece)
                have = r.size
                break
            }
            try fh.write(contentsOf: piece)
            have += Int64(piece.count)
            current = (rel, have, r.size)
        }
        try fh.close()
        let size = (try? fm.attributesOfItem(atPath: part.path)[.size] as? Int64) ?? -1
        guard size == r.size else {
            try? fm.removeItem(at: part)
            saved.downloads.removeValue(forKey: rel)
            throw AppError.message("\(rel) came down the wrong size; it will be fetched again.")
        }
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: r.mtime)], ofItemAtPath: part.path)
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: part)
            try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: r.mtime)], ofItemAtPath: dest.path)
        } else {
            try fm.moveItem(at: part, to: dest)
        }
        let lm = (try? dest.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? r.mtime
        saved.downloads.removeValue(forKey: rel)
        saved.items[rel] = Rec(dir: false, size: r.size, lm: lm, rm: r.mtime)
        note("↓ \(rel)")
    }

    /// Uploads through the server's resumable upload; the upload id is kept
    /// so a dropped connection continues from what the server already has.
    private func upload(_ rel: String, api: APIClient) async throws {
        let url = localURL.appendingPathComponent(rel)
        let v = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(v.fileSize ?? 0), lm = v.contentModificationDate?.timeIntervalSince1970 ?? 0
        guard !remoteAbs.isEmpty else { throw AppError.message("The server didn't say where the folder is.") }
        let parentRel = (rel as NSString).deletingLastPathComponent
        let target = parentRel.isEmpty ? remoteAbs : remoteAbs + "/" + parentRel
        // Resume only the very same file (same size and time) into the same place.
        var resume: String?
        if let p = saved.uploads[rel], p.size == size, abs(p.lm - lm) < 1 { resume = p.id }
        current = (rel, 0, size)
        let fin = try await Uploader.upload(file: url, size: size, target: target, replace: true, api: api,
                                            resumeID: resume,
                                            onBegin: { id in
                                                self.saved.uploads[rel] = PendingUp(id: id, size: size, lm: lm)
                                                self.saveState(force: true)
                                            },
                                            progress: { sent in self.current = (rel, sent, size) })
        saved.uploads.removeValue(forKey: rel)
        saved.items[rel] = Rec(dir: false, size: size, lm: lm, rm: fin["mtime"].double ?? Date().timeIntervalSince1970)
        note("↑ \(rel)")
    }

    private func resolveConflict(_ rel: String) async throws {
        let url = localURL.appendingPathComponent(rel)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HHmm"
        let ext = url.pathExtension, stem = url.deletingPathExtension().lastPathComponent
        let host = Platform.deviceName
        let newName = "\(stem) (conflict \(f.string(from: Date())) from \(host))" + (ext.isEmpty ? "" : ".\(ext)")
        let moved = url.deletingLastPathComponent().appendingPathComponent(newName)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.moveItem(at: url, to: moved)   // uploaded as a new file next pass
        }
        forget(rel)
        note("Conflict: kept both — \(newName)")
        poke = true
    }

    private func note(_ s: String) {
        log.insert("\(Date().formatted(date: .omitted, time: .shortened))  \(s)", at: 0)
        if log.count > 200 { log.removeLast(log.count - 200) }
    }

    /// Recent failures, for the window.
    var failureList: [(String, String, Date)] {
        failures.map { ($0.key, $0.value.message, $0.value.until) }.sorted { $0.0 < $1.0 }
    }

    // ------------------------------------------------------------------ persistence

    private var stateURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HomeServer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("cloud-state.json")
    }

    private func loadState() {
        guard let d = try? Data(contentsOf: stateURL) else { return }
        if let s = try? JSONDecoder().decode(Saved.self, from: d) {
            saved = s
        } else if let old = try? JSONDecoder().decode([String: Rec].self, from: d) {
            saved = Saved(items: old)                           // the v3.6 format
        }
    }

    /// Saved after every file (at most every 2 s, and always at the end of a
    /// pass), so quitting, sleeping or a crash never loses finished work.
    private func saveState(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastSave) > 2 else { return }
        lastSave = Date()
        if let d = try? JSONEncoder().encode(saved) { try? d.write(to: stateURL, options: .atomic) }
    }

    private func saveConfig() {
        if let d = try? JSONEncoder().encode(storedConfig) { UserDefaults.standard.set(d, forKey: "cloud-config") }
    }

    /// Forget everything about the last sync (used when unpairing).
    func reset() {
        stop()
        config = Config()
        saved = Saved()
        saveState(force: true)
        remoteCache = [:]
        remoteVersion = nil
        remoteAbs = ""
        failures = [:]
        log = []
    }
}

/// The server's resumable upload (begin → chunks → finish), shared by the
/// Files upload queue and the Cloud folder.
enum Uploader {
    @MainActor
    static func upload(file url: URL, size: Int64, target: String, replace: Bool, api: APIClient,
                       resumeID: String? = nil, onBegin: ((String) -> Void)? = nil,
                       progress: ((Int64) -> Void)?) async throws -> JSON {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var id = "", chunk = Int64(8 * 1024 * 1024), offset: Int64 = 0
        // Pick up an upload the server already has part of.
        if let r = resumeID,
           let s = try? await api.request("GET", "/files/upload/status", query: ["upload_id": r]),
           s["ok"].isTrue, Int64(s["size"].int ?? -1) == size {
            id = r
            offset = Int64(s["offset"].int ?? 0)
        }
        if id.isEmpty {
            let b = try await api.action("POST", "/files/upload/begin",
                                         json: ["target": target, "filename": url.lastPathComponent, "size": size, "replace": replace])
            id = b["upload_id"].text
            chunk = Int64(b["chunk_bytes"].int ?? Int(chunk))
            offset = Int64(b["offset"].int ?? 0)
            onBegin?(id)
        }
        progress?(offset)
        var tries = 0
        while offset < size {
            try fh.seek(toOffset: UInt64(offset))
            let data = fh.readData(ofLength: Int(min(chunk, size - offset)))
            do {
                let r = try await api.request("POST", "/files/upload/chunk", form: ["upload_id": id, "offset": String(offset)],
                                              files: [FilePart(field: "chunk", filename: "chunk", data: data)])
                offset = Int64(r["offset"].int ?? Int(offset) + data.count)
                tries = 0
            } catch {
                if let e = error as? AppError, case .api(409, _, _, let body) = e, let o = body["offset"].int {
                    offset = Int64(o)
                    continue
                }
                tries += 1
                if tries > 5 { throw error }        // keep the server's part: the next try resumes it
                try await Task.sleep(for: .seconds(Double(2 * tries)))
                if let s = try? await api.request("GET", "/files/upload/status", query: ["upload_id": id]),
                   let o = s["offset"].int { offset = Int64(o) }
            }
            progress?(offset)
        }
        return try await api.action("POST", "/files/upload/finish", form: ["upload_id": id])
    }
}
