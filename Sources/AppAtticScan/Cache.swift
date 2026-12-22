import Foundation

/// Max age before a fingerprint-matching cache is treated as stale (24 hours).
public let scanCacheMaxAge: TimeInterval = 24 * 3600

/// Ceiling on the snapshot file, checked before it is read. The snapshot is a
/// whole-inventory JSON, so its size scales with the number of leftovers and
/// software rows: a home in the tens of thousands of rows is a few megabytes,
/// and a few hundred thousand is still well inside this. Nothing a scan writes
/// reaches it. A file past the ceiling is not a snapshot (a truncated write, a
/// full disk, something else parked at that path), and reading it would pull
/// the whole thing into memory before the decoder could reject it.
public let scanCacheMaxBytes: Int = 256 * 1024 * 1024

/// How many entries of one root the fingerprint stamp walks nested before it
/// gives up and stamps names and each entry's own mtime instead. The walk is
/// `probeActivityMtime`, which bounds itself at 0.2s and 80 entries per call,
/// so a root of this many entries can cost this many times that. The stamp
/// exists to avoid a scan, so a stamp that costs more than the scan it replaces
/// has lost; the ceiling is on the count rather than on a clock so the same
/// machine is stamped the same way on every run.
let rootStampProbeEntries = 128

public struct ScanCacheFile: Codable, Sendable {
    public var fingerprint: String
    public var includeSystem: Bool
    public var data: ScanData
    /// Measured folder sizes by path, so the next scan re-measures only
    /// folders that changed. Absent in files from older versions.
    public var sizes: [String: SizeMemoEntry]?

    public init(fingerprint: String, includeSystem: Bool, data: ScanData, sizes: [String: SizeMemoEntry]? = nil) {
        self.fingerprint = fingerprint
        self.includeSystem = includeSystem
        self.data = data
        self.sizes = sizes
    }
}

/// Where the scan cache lives: `last-scan.json` beside `settings.json`, under
/// the XDG data directory on Linux and Application Support on macOS. Every
/// cache function defaults to this path, so a caller only passes a URL when it
/// keeps its own cache somewhere else.
public func defaultScanCacheURL() -> URL {
    let fm = FileManager.default
    let base: URL
    if PlatformOverride.isLinux {
        let xdg = xdgDataHome()
        base = URL(fileURLWithPath: xdg).appendingPathComponent("appattic", isDirectory: true)
    } else {
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        base = support.appendingPathComponent("AppAttic", isDirectory: true)
    }
    return base.appendingPathComponent("last-scan.json")
}

/// Swallow read/decode errors, and delete a file that decodes to nothing: it is
/// read in full and rejected on every launch until a scan overwrites it, and a
/// machine whose scans keep failing leaves it on disk holding the account's
/// own paths. A missing or unreadable file is not corrupt, so it stays.
/// Prefer `readScanCache` when the caller must report which it hit.
public func loadScanCache(from url: URL = defaultScanCacheURL()) -> ScanCacheFile? {
    do {
        return try readScanCache(from: url)
    } catch AppAtticIOError.decodeFailed {
        clearScanCache(at: url)
        return nil
    } catch {
        return nil
    }
}

public func readScanCache(
    from url: URL = defaultScanCacheURL(),
    maxBytes: Int = scanCacheMaxBytes
) throws -> ScanCacheFile {
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    if let size = (attrs?[.size] as? Int), size > maxBytes {
        throw AppAtticIOError.readFailed(
            path: url.path,
            message: "cache file is \(size) bytes, past the \(maxBytes) byte bound"
        )
    }
    let raw: Data
    do {
        raw = try Data(contentsOf: url)
    } catch {
        throw AppAtticIOError.readFailed(path: url.path, message: error.localizedDescription)
    }
    // JSONSerialization first, the way `readSettings` reads the settings file.
    // The Swift `JSONDecoder` some Foundation versions ship unwraps every
    // string with `try!` — "Failing to unwrap a string here is impossible, as
    // scanning already guarantees that dictionary keys are strings" — while the
    // scanner leaves two checks to that unwrap: an unescaped control character
    // in a string, and a string region that is not valid UTF-8. A string
    // holding either one aborts the process instead of throwing, and the cache
    // is a file anything running as the account can write. The serialization
    // reports malformed input as an error, and the scan below reports the
    // control character wherever it sits in a string, key or value, so the
    // decoder only ever sees a document whose failures it can throw.
    do {
        _ = try JSONSerialization.jsonObject(with: raw)
    } catch {
        throw AppAtticIOError.decodeFailed(path: url.path, message: "not valid JSON")
    }
    guard jsonHasNoControlCharacterInString(raw) else {
        throw AppAtticIOError.decodeFailed(
            path: url.path, message: "not valid JSON: control character in a string"
        )
    }
    do {
        return try JSONDecoder().decode(ScanCacheFile.self, from: raw)
    } catch {
        throw AppAtticIOError.decodeFailed(path: url.path, message: error.localizedDescription)
    }
}

/// Write the cache, creating its directory and restricting the file to the
/// account. The write is atomic and `from_cache` is forced to false, so what
/// lands on disk is a live snapshot whatever the caller had set. Throws
/// `AppAtticIOError` for every failure; a cache that is never written is a
/// rescan, not a wrong answer.
public func writeScanCache(_ cache: ScanCacheFile, to url: URL = defaultScanCacheURL()) throws {
    let dir = url.deletingLastPathComponent()
    do {
        try prepareStateDirectory(dir)
    } catch {
        throw AppAtticIOError.createDirectoryFailed(path: dir.path, message: error.localizedDescription)
    }
    var copy = cache
    copy.data.from_cache = false
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let raw: Data
    do {
        raw = try encoder.encode(copy)
    } catch {
        throw AppAtticIOError.encodeFailed(message: error.localizedDescription)
    }
    do {
        // cordis-boundary: emission. The scan cache is the app's own state file
        // and the sole writer, so an atomic overwrite is the commit; there is no
        // inverse to hold (a stale cache only costs a rescan).
        //
        // `writeOwnerOnlyFile`, not `write(to:options:.atomic)` plus a chmod
        // after it: the snapshot is every app path and every leftover path
        // under the home directory, and the atomic rename publishes the file at
        // the umask default before the mode is narrowed. That window is closed
        // by `prepareStateDirectory` only for the app's own state directory, and
        // a caller-supplied `to:` can name any parent. mkstemp creates at
        // `0600`, so there is no window at any destination.
        try writeOwnerOnlyFile(raw, to: url)
    } catch {
        throw AppAtticIOError.writeFailed(path: url.path, message: error.localizedDescription)
    }
}

/// True when the snapshot carries no usable timestamp, a timestamp in the
/// future, or one older than `maxAge`. Age alone, so a caller that cannot pay
/// for an inventory stamp still enforces the same bound.
public func isScanCacheExpired(
    _ cache: ScanCacheFile,
    now: Date = Date(),
    maxAge: TimeInterval = scanCacheMaxAge
) -> Bool {
    guard let when = parseISODate(cache.data.scanned_at) else { return true }
    let age = now.timeIntervalSince(when)
    return age < 0 || age > maxAge
}

/// True when the cached scan is marked incomplete, or when includeSystem,
/// fingerprint, or age (default 24h) no longer match.
public func isScanCacheStale(
    _ cache: ScanCacheFile,
    includeSystem: Bool,
    fingerprint: String,
    now: Date = Date(),
    maxAge: TimeInterval = scanCacheMaxAge
) -> Bool {
    if cache.data.incomplete == true { return true }
    if cache.includeSystem != includeSystem { return true }
    if cache.fingerprint != fingerprint { return true }
    return isScanCacheExpired(cache, now: now, maxAge: maxAge)
}

/// Remove the stored snapshot, and say whether there is nothing left at `url`.
///
/// "Nothing is there" is the state every caller of a purge acts on, and it
/// covers both cases that matter: a file that was taken, and a file that was
/// already absent. It used to answer "a file was there and is now gone", which
/// put those two on opposite sides of one `Bool`: a caller holding `false` on
/// a machine with no snapshot warned that a stale inventory might survive when
/// there was never one, and the launch purge read that `false` as "the snapshot
/// is still on disk" over a removal that never had a file to take.
///
/// The failure that does have to be visible is still visible: a removal that
/// did not land leaves the snapshot holding the account's own paths, so this
/// returns false for it, and a caller reporting from this value names a
/// removal that failed rather than a snapshot that was never there.
@discardableResult
public func clearScanCache(at url: URL = defaultScanCacheURL()) -> Bool {
    // Both of `eraseScanCache`'s returns mean the wanted state, and only the
    // one it throws for does not: it returns true for a file it took and false
    // for a file that was not there, so the value is dropped and the absence
    // of a throw is the answer.
    do {
        _ = try eraseScanCache(at: url)
        return true
    } catch {
        return false
    }
}

/// Delete the stored snapshot on request, whatever its age, and report whether
/// a file was there to delete.
///
/// Age already drops a snapshot past `scanCacheMaxAge`, and a run that changes
/// the machine drops it after it acts. Neither is a deletion the user asked
/// for: this is the one that takes the account's own paths off the disk now,
/// so it does not read the snapshot first (reading it is what would put the
/// paths back in memory to decide whether they may go) and it treats absent as
/// the wanted state. A removal that fails throws, because a snapshot that
/// survived the erase is not an erased snapshot.
///
/// False covers "there was none" and "the removal did not land", which are
/// different states a caller has to tell apart. `clearScanCache` is the
/// "nothing is left" view of the same removal; this stays the "was there" one
/// for the callers that print `removed` against `no scan snapshot at`.
@discardableResult
public func eraseScanCache(at url: URL = defaultScanCacheURL()) throws -> Bool {
    guard FileManager.default.fileExists(atPath: url.path) else { return false }
    do {
        try FileManager.default.removeItem(at: url)
    } catch {
        throw AppAtticIOError.writeFailed(path: url.path, message: error.localizedDescription)
    }
    return true
}

/// What an erase did, as the `--json` payload: the snapshot's own path, and
/// whether one was there to delete. `erased: false` is a snapshot that was
/// already gone, not a failure.
public struct EraseResult: Codable, Sendable {
    public let path: String
    public let erased: Bool

    public init(path: String, erased: Bool) {
        self.path = path
        self.erased = erased
    }
}

/// Delete a snapshot past the retention bound, and report whether nothing is
/// left at `url`.
///
/// The file is a full inventory of the account: every app path, every leftover
/// path under the home directory. Past `maxAge` no run serves it, so leaving it
/// on disk keeps the account's own paths around for a snapshot that is never
/// read again. Only age is a reason: a snapshot whose fingerprint no longer
/// matches is one rescan from usable, and it is the only copy left when a scan
/// races an install and `commitScanCache` refuses to write over it.
///
/// False covers both "not expired" and "the removal did not land"; either way
/// the snapshot is still on disk, which is what a caller has to know. Past the
/// bound the answer is this one's: a file taken or a file that was never there
/// both leave nothing at `url`, and only a removal that did not land is false.
@discardableResult
public func deleteExpiredScanCache(
    _ cache: ScanCacheFile,
    now: Date = Date(),
    maxAge: TimeInterval = scanCacheMaxAge,
    at url: URL = defaultScanCacheURL()
) -> Bool {
    guard isScanCacheExpired(cache, now: now, maxAge: maxAge) else { return false }
    return clearScanCache(at: url)
}

/// Save only when the inventory stamp is unchanged across the scan and the
/// result is complete. Otherwise a later hit would serve a mixed snapshot.
/// `false` means the scan was dropped on purpose; a write that failed throws,
/// because a scan that never reached disk is not the same as one that was
/// deliberately not kept.
@discardableResult
public func commitScanCache(
    includeSystem: Bool,
    data: ScanData,
    before: String,
    after: String,
    sizes: [String: SizeMemoEntry]? = nil,
    to url: URL = defaultScanCacheURL()
) throws -> Bool {
    if data.incomplete == true { return false }
    guard before == after else { return false }
    try writeScanCache(
        ScanCacheFile(fingerprint: after, includeSystem: includeSystem, data: data, sizes: sizes),
        to: url
    )
    return true
}

/// Inventory stamp for cache invalidation: apps, brew lists, leftover roots, and package-manager state.
/// Changing evaluator version (`eval:`) or packages collector version (`packages:`) also busts the cache.
///
/// The default `which` resolves through the search-directory list cached in
/// `Process.swift`, and that list is only rebuilt by `performScan` and by
/// `resetWhichSearchDirectories`. A fingerprint is not a scan, so the first
/// stamp of a long-lived process (the macOS window computes one at launch, and
/// one again before every rescan) read a list built by an earlier scan: a
/// toolchain directory installed since, including a new nvm version, was not
/// in it, so `which` answered from a machine that no longer exists. The reset
/// here makes every stamp a statement about the machine as it is now, which is
/// the only way two stamps of the same machine can be compared.
public func scanFingerprint(
    which: WhichFn = whichCommand,
    run: CommandRun = runCommand,
    fileStamps: (() -> [String])? = nil,
    clock: MonotonicFn = monotonicSeconds
) -> String {
    resetWhichSearchDirectories()
    var lines: [String] = ["ver:\(appAtticVersion)", "eval:20", "packages:2"]
    lines.append(contentsOf: fileStamps?() ?? fingerprintFileStamps(which: which, clock: clock))
    if let brew = which("brew") {
        let (_, formulas, _) = run([brew, "list", "--formula", "--versions"], 30)
        let (_, casks, _) = run([brew, "list", "--cask", "--versions"], 30)
        lines.append("brew-f:\(stampEscape(formulas.trimmingCharacters(in: .whitespacesAndNewlines)))")
        lines.append("brew-c:\(stampEscape(casks.trimmingCharacters(in: .whitespacesAndNewlines)))")
    }
    if which("wine") != nil { lines.append("path:wine") }
    if which("docker") != nil { lines.append("path:docker") }
    lines.append(contentsOf: containerEngineStamps(which: which, run: run))
    if let mas = which("mas") {
        let (_, out, _) = run([mas, "list"], 30)
        lines.append("mas:\(stampEscape(out.trimmingCharacters(in: .whitespacesAndNewlines)))")
    }
    return lines.joined(separator: "\n")
}

private func fingerprintFileStamps(which: WhichFn, clock: MonotonicFn) -> [String] {
    var lines: [String] = []
    if PlatformOverride.isLinux {
        for dir in linuxDesktopDirs() {
            let desktops = directoryEntryNames(dir).filter { $0.hasSuffix(".desktop") }
            if !desktops.isEmpty {
                lines.append("desk:\(stampEscape(dir)):\(stampJoin(desktops.map { inventoryEntryStamp(dir: dir, name: $0, clock: clock) }))")
            }
        }
    } else {
        let homeApps = (FileManager.default.homeDirectoryForCurrentUser.path as NSString)
            .appendingPathComponent("Applications")
        for root in ["/Applications", homeApps] {
            let names = iterApps(in: root).map {
                inventoryEntryStamp(
                    dir: URL(fileURLWithPath: $0).deletingLastPathComponent().path,
                    name: URL(fileURLWithPath: $0).lastPathComponent,
                    clock: clock
                )
            }.sorted()
            lines.append("apps:\(stampEscape(root)):\(stampJoin(names))")
        }
    }
    let steam = steamManifestStamp()
    if !steam.isEmpty {
        lines.append(steam)
    }
    let cx = crossoverBottleStamp()
    if !cx.isEmpty {
        lines.append(cx)
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    var toolDirs: [(String, String)] = [
        ("localbin", (home as NSString).appendingPathComponent(".local/bin")),
        ("homebin", (home as NSString).appendingPathComponent("bin")),
        ("usrlocalbin", "/usr/local/bin"),
        ("homebrewbin", "/opt/homebrew/bin"),
        ("linuxbrewbin", "/home/linuxbrew/.linuxbrew/bin"),
        ("launchagents", ((home as NSString).appendingPathComponent("Library") as NSString).appendingPathComponent("LaunchAgents")),
    ]
    if let brew = which("brew") {
        let brewBin = URL(fileURLWithPath: brew).deletingLastPathComponent().path
        if !toolDirs.contains(where: { $0.1 == brewBin }) {
            toolDirs.append(("brewbin", brewBin))
        }
    }
    lines.append(contentsOf: userToolDirStamps(toolDirs))
    let android = androidSdkStamp()
    if !android.isEmpty {
        lines.append(android)
    }
    for (label, path, _) in scanRootsForPlatform() {
        lines.append(rootInventoryStamp(label, path, clock: clock))
    }
    for (path, _) in homeDataLeaves() {
        let name = URL(fileURLWithPath: path).lastPathComponent
        lines.append(rootInventoryStamp("home-\(name)", path, clock: clock))
    }
    if PlatformOverride.isDarwin {
        lines.append(rootInventoryStamp("launchagents-system", "/Library/LaunchAgents", clock: clock))
    }
    let homeShare = FileManager.default.homeDirectoryForCurrentUser.path
    for (label, path) in linuxPkgStampPaths(home: homeShare) {
        let line = pathMtimeStamp(label, path)
        if !line.isEmpty { lines.append(line) }
    }
    return lines
}

public func linuxPkgStampPaths(
    home: String,
    env: [String: String] = ProcessInfo.processInfo.environment
) -> [(String, String)] {
    let data = xdgDataHome(home: home, env: env)
    return [
        ("flatpak-user", (data as NSString).appendingPathComponent("flatpak")),
        ("flatpak-system", "/var/lib/flatpak"),
        ("snap", "/var/lib/snapd"),
        ("dpkg", "/var/lib/dpkg/status"),
        ("pacman", "/var/lib/pacman/local"),
        ("dnf", "/var/lib/dnf"),
        ("rpm", "/var/lib/rpm"),
        ("zypp", "/var/lib/zypp"),
    ]
}

func stampEscape(_ s: String) -> String {
    // Runs of ordinary characters are appended as slices; only the handful of
    // separators are paid for individually. Appending every Character in turn
    // rebuilt the string once per input character, over every formula and cask
    // line of a `brew list` stamp.
    var out = ""
    out.reserveCapacity(s.count)
    var runStart = s.startIndex
    var i = s.startIndex
    while i < s.endIndex {
        let escaped: String
        switch s[i] {
        case "\\": escaped = "\\\\"
        case ",": escaped = "\\,"
        case "\n": escaped = "\\n"
        case "\r": escaped = "\\r"
        // The separator `inventoryEntryStamp` puts between an entry's own
        // mtime and its nested activity mtime. Escaped like the others so a
        // name that carries one cannot be read as a stamp with two mtimes.
        case "!": escaped = "\\!"
        default:
            i = s.index(after: i)
            continue
        }
        if runStart < i { out += s[runStart..<i] }
        out += escaped
        i = s.index(after: i)
        runStart = i
    }
    if runStart < s.endIndex { out += s[runStart...] }
    return out
}

func stampJoin(_ names: [String]) -> String {
    names.map(stampEscape).joined(separator: ",")
}

func rootInventoryStamp(
    _ label: String,
    _ path: String,
    clock: MonotonicFn = monotonicSeconds
) -> String {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
        return "root:\(stampEscape(label)):missing"
    }
    // Name *and* mtime day (`MtimePrecision.day`), plus the nested activity
    // day for a directory entry. The entry's own mtime is not
    // enough: `applyRecentActivity` decides orphaned-vs-active from
    // `probeActivityMtime`, which walks two levels down, so a write to
    // `~/Library/Caches/Foo/inner/file` flips the status to active without
    // touching `Foo`'s own mtime. Stamping the value the scan actually reads
    // (`probeActivityMtime`, the same bounded walk) is what makes the snapshot
    // move when the status it reports can move. The `!` separator keeps the two
    // components out of the name's `@mtime` and comma-escaped spelling, and the
    // nested part is dropped for a root the scan never probes nested
    // (`skipNestedRoots`), so those keep the stamp they had.
    let nested = !skipNestedRoots.contains(label)
    // A ceiling for the whole root, not one per entry: `probeActivityMtime`
    // bounds each call at 0.2s and 80 entries, and a root like
    // `~/Library/Application Support` holds hundreds of entries, so per-entry
    // walk budgets would let the stamp cost more than the scan it exists to
    // avoid.
    //
    // The decision is on the entry *count*, not on the clock, so the same root
    // on the same machine is always stamped the same way. A wall-clock deadline
    // would make the set of probed entries depend on how loaded the machine was,
    // and the two fingerprints `commitScanCache` compares could then disagree
    // about a machine that did not change, dropping a snapshot that is still
    // current on every run of a large home. A root over the count is stamped
    // `partial:` so a stamp that did not walk cannot be read as one that did.
    //
    // `directoryEntryNames` reads `d_name` as raw bytes, so an entry whose name
    // is not UTF-8 leaves the stamp instead of entering it as U+FFFD: the
    // U+FFFD spelling names a different file on each run for a name that is
    // not even text, and two such files would share one stamp.
    let visible = directoryEntryNames(path)
    let probeAll = nested && visible.count <= rootStampProbeEntries
    let ents = stampJoin(visible.map { name in
        inventoryEntryStamp(dir: path, name: name, includeNestedActivity: probeAll, precision: .day, clock: clock)
    })
    if nested && !probeAll {
        return "root:\(stampEscape(label)):partial:\(ents)"
    }
    return "root:\(stampEscape(label)):\(ents)"
}

func dirNameStamp(_ label: String, _ dir: String) -> String {
    let ents = stampJoin(directoryEntryNames(dir).map { stampName(dir: dir, name: $0) })
    if ents.isEmpty { return "" }
    return "\(stampEscape(label)):\(ents)"
}

func stampName(dir: String, name: String) -> String {
    let path = (dir as NSString).appendingPathComponent(name)
    guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return name }
    let resolved = dest.hasPrefix("/") ? dest : (dir as NSString).appendingPathComponent(dest)
    if FileManager.default.fileExists(atPath: resolved) { return name }
    return name + "?"
}

/// How finely an inventory stamp records an mtime.
enum MtimePrecision {
    /// Every mtime the filesystem can report: an app bundle or `.desktop`
    /// file rewritten in place is a different install.
    case exact
    /// The UTC day. A leftover's mtime reaches the scan result only as its
    /// shown date and as an age against `activeDays`, both whole days, so a
    /// running app writing into its own `Application Support` folder during
    /// a scan must not change the stamp and drop the snapshot.
    case day
}

private let secondsPerDay: Double = 86_400

private func mtimeStamp(_ date: Date, _ precision: MtimePrecision) -> String {
    switch precision {
    case .exact: return "\(date.timeIntervalSince1970.bitPattern)"
    case .day: return "d\(Int((date.timeIntervalSince1970 / secondsPerDay).rounded(.down)))"
    }
}

func inventoryEntryStamp(
    dir: String,
    name: String,
    includeNestedActivity: Bool = false,
    precision: MtimePrecision = .exact,
    clock: MonotonicFn = monotonicSeconds
) -> String {
    let path = (dir as NSString).appendingPathComponent(name)
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let mtime = attrs[.modificationDate] as? Date
    else { return name }
    let own = mtimeStamp(mtime, precision)
    var stamp = "\(name.replacingOccurrences(of: "@", with: "\\@"))@\(own)"
    // The nested activity mtime, the value `applyRecentActivity` compares
    // against `activeDays`, carried for a directory so a write below the entry
    // moves the fingerprint. `probeActivityMtime` is the scan's own walk, to
    // the same depth and with the same per-call bounds, so the stamp moves
    // where the status it reports can move. The walk starts at the entry
    // itself, so a directory whose own mtime is already the newest thing in
    // it needs no second component and is stamped as it was.
    if includeNestedActivity,
       (attrs[.type] as? FileAttributeType) == .typeDirectory,
       let nested = probeActivityMtime(path, clock: clock),
       nested > mtime,
       mtimeStamp(nested, precision) != own {
        stamp += "!\(mtimeStamp(nested, precision))"
    }
    return stamp
}

func pathMtimeStamp(_ label: String, _ path: String) -> String {
    // One `attributesOfItem` for the existence check and the mtime: a
    // `fileExists` first stat'ed every stamped path twice.
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
          let mtime = attrs[.modificationDate] as? Date
    else { return "" }
    // bitPattern, like inventoryEntryStamp: the stamp is the fingerprint, so it
    // has to separate every mtime the filesystem can report. Truncating to whole
    // seconds gives two rewrites inside the same second the same stamp, and the
    // fingerprint misses a manager that changed a manifest mid-scan, or a
    // package tree touched twice inside one second, which a `flatpak install`
    // of a small app does, keeping the stamp it had before the change and
    // serving the pre-change package list from cache. Truncation is also toward
    // zero, so distinct pre-1970 mtimes collapse onto each other.
    return "\(label):\(mtime.timeIntervalSince1970.bitPattern)"
}

func userToolDirStamps(_ dirs: [(String, String)]) -> [String] {
    dirs.compactMap { label, dir in
        let line = dirNameStamp(label, dir)
        return line.isEmpty ? nil : line
    }
}

/// Cache stamp for an installed Android SDK. Presence only, by design: the
/// stamp says the SDK is there, not which version, so a cached scan of a
/// machine that later gains an SDK still has to be re-run for the apps in it.
func androidSdkStamp(sdkDirs: [String]? = nil) -> String {
    for sdk in sdkDirs ?? defaultAndroidSdkDirs() where androidSdkLooksReal(sdk) {
        return "android-sdk"
    }
    return ""
}

public struct ResolvedScan: Sendable {
    public var data: ScanData
    public var fromCache: Bool
    /// Why the live scan could not be saved, or nil when it was. The scan
    /// itself stands; the next run has no cache to start from.
    public var cacheWriteFailure: String?

    public init(data: ScanData, fromCache: Bool, cacheWriteFailure: String? = nil) {
        self.data = data
        self.fromCache = fromCache
        self.cacheWriteFailure = cacheWriteFailure
    }
}

/// Return the last scan if it is still current, otherwise scan live and save the cache.
/// `fresh` ignores the cache. `forceLive` always scans (CLI `update`).
///
/// The live scan goes through `runFullScan` unless `liveScan` replaces it, so
/// the one-scan-at-a-time rule there applies here too. The default
/// `fingerprintFn` shells out to the package managers twice per call, once
/// before the scan and once after, which is what makes a mid-scan change to
/// the inventory drop the snapshot instead of caching a mixture. `clock` is
/// the walk budget's elapsed-time source, used by the fingerprint's nested
/// activity probes and by the live scan: the two stamps have to be cut from
/// the same clock, or a large home is probed further on the second stamp than
/// on the first and `commitScanCache` drops a snapshot of a machine that did
/// not change.
public func resolveScan(
    includeSystem: Bool,
    fresh: Bool,
    forceLive: Bool,
    cacheURL: URL = defaultScanCacheURL(),
    now: Date = Date(),
    clock: @escaping MonotonicFn = monotonicSeconds,
    fingerprintFn: () -> String = { scanFingerprint() },
    liveScan: ((Bool, SizeMemo) -> ScanData)? = nil
) -> ResolvedScan {
    let before = fingerprintFn()
    // `fresh` re-measures every folder; anything else reuses the sizes of
    // folders that did not change, even from a snapshot too stale to serve.
    let cache = fresh ? nil : loadScanCache(from: cacheURL)
    if !forceLive, let cache {
        if !isScanCacheStale(cache, includeSystem: includeSystem, fingerprint: before, now: now) {
            var data = cache.data
            data.from_cache = true
            return ResolvedScan(data: data, fromCache: true)
        }
        deleteExpiredScanCache(cache, now: now, at: cacheURL)
    }
    let memo = SizeMemo(previous: cache?.sizes ?? [:], now: now)
    let data = (liveScan ?? { includeSystem, memo in
        runFullScan(includeSystem: includeSystem, now: now, clock: clock, sizeMemo: memo)
    })(includeSystem, memo)
    let after = fingerprintFn()
    var cacheWriteFailure: String?
    do {
        let committed = try commitScanCache(
            includeSystem: includeSystem,
            data: data,
            before: before,
            after: after,
            sizes: memo.entries,
            to: cacheURL
        )
        if !committed, data.incomplete != true {
            cacheWriteFailure = "installed software changed while the scan was running"
        }
    } catch {
        cacheWriteFailure = error.localizedDescription
    }
    var out = data
    out.from_cache = false
    return ResolvedScan(data: out, fromCache: false, cacheWriteFailure: cacheWriteFailure)
}
