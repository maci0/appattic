import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AppAtticScan

/// Set once `main` knows whether this process should write JSON on stdout.
var cliJSONStdout = false

@main
enum AppAtticCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let opts = parseCLIArguments(args)
        C.noColorFlag = opts.noColor
        if opts.help {
            print(cliHelpText)
            return
        }
        // `--version` is checked with `--help`, before the usage error: the two
        // ask a question and exit, so neither should be swallowed by a bad
        // token elsewhere on the line.
        if opts.version {
            print("appattic \(appAtticVersion)")
            return
        }
        cliJSONStdout = cliOutputIsJSON(flag: opts.output, stdoutIsTTY: isatty(STDOUT_FILENO) != 0)
        if opts.command == "schema" {
            if let err = opts.error { failUsage(err) }
            do {
                var data = try cliSpecJSON(
                    path: opts.schemaPath,
                    pretty: isatty(STDOUT_FILENO) != 0
                )
                if data.last != 0x0A { data.append(0x0A) }
                try FileHandle.standardOutput.write(contentsOf: data)
            } catch let error as CLISpecError {
                failUsage(error.description)
            } catch {
                failUsage(String(describing: error))
            }
            return
        }
        if let err = opts.error {
            failUsage(err)
        }
        if opts.command == "disk" {
            runDiskCommand(opts)
            return
        }
        // Before the settings load, which can exit 2: erasing what the last
        // scan stored and putting the settings backup back are the two things
        // a user must still be able to do on a machine whose settings.json no
        // longer parses. A restore that read the settings first could not run
        // on exactly the machine it exists for.
        if opts.command == "erase" {
            runEraseCommand(opts)
            return
        }
        if opts.command == "restore" {
            runRestoreCommand(opts)
            return
        }
        let settings: AppAtticSettings
        do {
            settings = try loadSettings()
        } catch {
            let message = redactHomePaths(error.localizedDescription)
            fputs("error: \(terminalSafe(message))\n", stderr)
            if cliJSONStdout {
                fputs(cliErrorEnvelope(kind: "parse", message: message, hint: nil), stderr)
            }
            Foundation.exit(2)
        }
        let includeSystem = effectiveIncludeSystem(cliFlag: opts.includeSystem, settings: settings)
        if opts.command == "config" {
            runConfigCommand(opts, settings: settings)
            return
        }
        let now = Date()
        // One clock for the fingerprint stamps and for the scan between them:
        // the two stamps have to be cut from the same elapsed-time source, or a
        // large home is walked further on the second than on the first and the
        // snapshot is dropped for a machine that did not change.
        let clock = monotonicSeconds
        let resolved = resolveScan(
            includeSystem: includeSystem,
            fresh: opts.fresh,
            forceLive: opts.command == "update",
            now: now,
            clock: clock,
            fingerprintFn: { scanFingerprint(clock: clock) },
            liveScan: { includeSystem, memo in
                runFullScan(includeSystem: includeSystem, now: now, clock: clock, sizeMemo: memo) { msg in
                    fputs(msg + "\n", stderr)
                    fflush(stderr)
                }
            }
        )
        if resolved.fromCache {
            // In the reader's own zone, like every other timestamp the CLI
            // prints: the cache file holds the instant as UTC, so the raw
            // string showed a wall time hours away from the one the rest of
            // the report uses.
            let when = parseISODate(resolved.data.scanned_at)
                .map { TimestampFormat.string(from: $0) } ?? resolved.data.scanned_at
            fputs("using cached scan from \(terminalSafe(when)) (pass --fresh to scan now)\n", stderr)
        }
        if let cacheFailure = resolved.cacheWriteFailure {
            fputs("warning: scan not cached: \(terminalSafe(redactHomePaths(cacheFailure))); the next run rescans\n", stderr)
        }
        if resolved.data.incomplete == true {
            fputs("warning: a check failed; the outdated and unused-package lists are incomplete and the scan is not cached\n", stderr)
        }
        let ignored = Set(settings.ignoredLeftoverPaths)
        let result = scanResult(from: resolved.data, ignoringLeftovers: ignored, now: now)
        let exported = exportedScanData(
            from: resolved.data,
            ignoringLeftovers: ignored,
            fromCache: resolved.fromCache,
            now: now
        )
        publishJSON(exported, file: opts.json)
        if opts.dryRun {
            let script = dryRunScript(
                command: opts.command,
                result: result,
                category: opts.category,
                top: opts.top,
                leftoversOnly: opts.leftoversOnly,
                staleOnly: opts.staleOnly
            )
            if cliJSONStdout {
                fputs(script, stderr)
            } else {
                print(script, terminator: "")
            }
            return
        }
        if opts.command == "update" {
            let script = updateScript(result.outdated)
            let updating = result.outdated.filter(\.updatable)
            let n = updating.count
            if n == 0 {
                let line = "Nothing to update. \(outdatedSkippedManagersNote)"
                if cliJSONStdout {
                    fputs(line + "\n", stderr)
                } else {
                    print(line)
                }
                return
            }
            if !confirmUpdate(entries: updating, assumeYes: opts.yes, jsonMode: cliJSONStdout) {
                fputs("Update cancelled.\n", stderr)
                if cliJSONStdout {
                    fputs(cliErrorEnvelope(kind: "failure", message: "Update cancelled.", hint: nil), stderr)
                }
                Foundation.exit(1)
            }
            fputs("Updating \(localeCount(n)) package(s)…\n", stderr)
            let run = runShellScript(script)
            // The update changed package state, so the snapshot no longer
            // describes the machine. `clearScanCache` reports whether anything
            // is left at that path; a snapshot that survived is a stale one the
            // next run would serve rows from, so it is named rather than
            // dropped. A machine with no snapshot at all left nothing, so the
            // warning is not printed for it either.
            let cacheCleared = clearScanCache()
            let cacheNote = cacheCleared
                ? ""
                : "warning: the scan snapshot at \(redactHomePaths(defaultScanCacheURL().path)) "
                    + "could not be removed, so a later run may list packages this update already replaced.\n"
            if run.status != 0 {
                fputs(cacheNote, stderr)
                fputs("error: \(terminalSafe(commandFailureMessage(status: run.status, stderr: run.stderr)))\n", stderr)
                fputs("Commands before the failure may already have run. Rescan before trying the rest again.\n", stderr)
                if cliJSONStdout {
                    fputs(
                        cliErrorEnvelope(
                            kind: "failure",
                            message: "update failed",
                            hint: "Commands before the failure may already have run."
                        ),
                        stderr
                    )
                }
                Foundation.exit(1)
            }
            fputs(cacheNote, stderr)
            return
        }
        if cliJSONStdout { return }
        switch opts.command {
        case "leftovers":
            printLeftovers(result, limit: opts.top, category: opts.category)
        case "stale":
            printStale(result, includeSystem: includeSystem)
        case "outdated":
            printOutdated(result)
        case "packages":
            printPackages(result)
        default:
            if !opts.staleOnly {
                printLeftovers(result, limit: opts.top, category: opts.category)
            }
            if !opts.leftoversOnly {
                printStale(result, includeSystem: includeSystem)
            }
            if !opts.staleOnly && !opts.leftoversOnly {
                printOutdated(result)
                printPackages(result)
            }
        }
    }
}

/// Print the configuration this run resolves: the settings file and its
/// values, the flag that overrides them, and the paths the XDG variables
/// resolved to. Nothing is scanned, so it is safe to run anywhere.
func runConfigCommand(_ opts: CLIOptions, settings: AppAtticSettings) {
    let config = EffectiveConfig(settings: settings, includeSystemFlag: opts.includeSystem)
    if !cliJSONStdout {
        for line in config.lines {
            print(terminalSafe(line))
        }
    }
    publishJSON(config, file: opts.json)
}

/// Delete the stored scan snapshot and report what happened. The line printed
/// is redacted, so it can be pasted into a bug report without naming the
/// account, and the JSON payload keeps the real path for a script that checks
/// where the snapshot was.
func runEraseCommand(_ opts: CLIOptions) {
    let url = defaultScanCacheURL()
    let erased: Bool
    do {
        erased = try eraseScanCache(at: url)
    } catch {
        let message = redactHomePaths(error.localizedDescription)
        fputs("error: \(terminalSafe(message))\n", stderr)
        if cliJSONStdout {
            fputs(cliErrorEnvelope(kind: "failure", message: message, hint: nil), stderr)
        }
        Foundation.exit(1)
    }
    // Text mode prints the result on stdout, so
    // `appattic -o text erase | grep removed` works. When stdout is not a
    // terminal, auto writes the JSON document instead. The result used to go
    // to stderr, which left it off stdout.
    let shown = terminalSafe(redactHomePaths(url.path))
    if !cliJSONStdout {
        print(erased ? "removed \(shown)" : "no scan snapshot at \(shown)")
    }
    publishJSON(ErasePayload(path: url.path, erased: erased, changed: erased), file: opts.json)
}

/// Put `settings.json.bak` back in place of `settings.json`, and say what was
/// restored. The read is `restoreSettingsBackup`'s, so the backup is checked
/// through the app's own loader before anything is written and a backup that
/// does not load leaves the disk alone; the file it replaces is kept as
/// `settings.json.bad` first. Like `erase`, this runs before the settings load,
/// so it is reachable on the machine whose settings file is what is broken.
///
/// The reported lines go to stdout with every other command's result, and the
/// paths are redacted so they can be pasted into a bug report; `--json FILE`
/// writes the real paths for a script.
func runRestoreCommand(_ opts: CLIOptions) {
    let url = defaultSettingsURL()
    let backup = settingsBackupURL(url)
    let rejected = settingsRejectedURL(url)
    // What was in `settings.json` before the restore. It is the same read the
    // restore makes, and the question it answers is what this restore replaced,
    // not what `.bad` happens to hold: a `.bad` already on disk from an earlier
    // restore is not this command's output, and a restore that writes back what
    // was already there keeps nothing.
    let replaced: Data? = try? Data(contentsOf: url)
    let restored: AppAtticSettings
    do {
        restored = try restoreSettingsBackup(from: url)
    } catch {
        // Exit 1, not 2: a backup that does not load is a failure of the
        // machine's state, not a usage error, and the runbook tells the user to
        // stop and leave the files alone rather than treat it as a bad command.
        // Nothing on disk has changed by the time this prints.
        let message = redactHomePaths(error.localizedDescription)
        fputs("error: \(terminalSafe(message))\n", stderr)
        fputs("nothing was changed; docs/runbooks/state-recovery.md says what to do next\n", stderr)
        if cliJSONStdout {
            fputs(
                cliErrorEnvelope(
                    kind: "failure",
                    message: message,
                    hint: "nothing was changed; docs/runbooks/state-recovery.md says what to do next"
                ),
                stderr
            )
        }
        Foundation.exit(1)
    }
    // These are the rules `restoreSettingsBackup` keeps a replaced file under,
    // so the file named below is one this restore actually wrote. `encoded` is
    // what it wrote as settings.json: the backup's settings, normalized.
    let written = restored.normalized()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let encoded = (try? encoder.encode(written)) ?? Data()
    let keptThisRestore = replaced != nil && !replaced!.isEmpty && replaced != encoded
    if !cliJSONStdout {
        print("restored \(terminalSafe(redactHomePaths(url.path))) from \(terminalSafe(redactHomePaths(backup.path)))")
        print(
            "includeSystem: \(written.includeSystem), confirmDelete: \(written.confirmDelete), "
                + "ignoredLeftoverPaths: \(localeCount(written.ignoredLeftoverPaths.count))"
        )
        if keptThisRestore {
            print("the settings file this restore replaced is at \(terminalSafe(redactHomePaths(rejected.path)))")
        }
    }
    publishJSON(
        RestoreResult(
            path: url.path,
            restoredFrom: backup.path,
            replacedPath: keptThisRestore ? rejected.path : "",
            settings: written
        ),
        file: opts.json
    )
}

func runDiskCommand(_ opts: CLIOptions) {
    let root = opts.diskPath ?? FileManager.default.homeDirectoryForCurrentUser.path
    do {
        try validateDiskRoot(root)
    } catch {
        failUsage(redactHomePaths(error.localizedDescription))
    }
    fputs("scanning \(terminalSafe(redactHomePaths(root)))\n", stderr)
    fflush(stderr)
    let tree = scanDiskUsage(root: root, oneFileSystem: !opts.allFileSystems)
    // `scanDiskUsage` ranks by allocated blocks; the default report prints
    // apparent size, so re-rank by the metric being shown or `--top N` slices
    // the wrong rows.
    tree.sortChildren(allocatedSize: opts.allocated)
    if !cliJSONStdout {
        print(formatDiskTree(tree, allocatedSize: opts.allocated, top: opts.top), terminator: "")
        if let top = opts.top {
            let hidden = diskTreeHiddenEntries(tree, top: top)
            if hidden > 0 {
                print(C.dim("  \(hidden) more \(hidden == 1 ? "entry" : "entries") not shown (--top \(top))"))
            }
        }
    }
    do {
        let payload = try diskUsageJSON(tree)
        if let jsonPath = opts.json {
            try writeJSONFile(payload, to: jsonPath)
        }
        if cliJSONStdout { writeJSONStdoutData(payload) }
    } catch {
        failJSONWrite(error)
    }
}

/// Write a `--json` payload and report where it landed. A failed write ends
/// the run: the flag was the point of the command, so a missing file would
/// read as an empty result.
func writeJSONFile(_ data: Data, to path: String) {
    do {
        try writeOwnerOnlyFile(data, to: URL(fileURLWithPath: path))
    } catch {
        failJSONWrite(error)
    }
    fputs("JSON written to \(terminalSafe(redactHomePaths(path)))\n", stderr)
}

func writeJSONFile<T: Encodable>(_ value: T, to path: String) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    do {
        try writeJSONFile(try encoder.encode(value), to: path)
    } catch {
        failJSONWrite(error)
    }
}

func failJSONWrite(_ error: Error) -> Never {
    let message = "error writing JSON: \(redactHomePaths(error.localizedDescription))"
    fputs("\(terminalSafe(message))\n", stderr)
    if cliJSONStdout {
        fputs(cliErrorEnvelope(kind: "failure", message: message, hint: nil), stderr)
    }
    Foundation.exit(1)
}

func failUsage(_ message: String) -> Never {
    fputs("error: \(terminalSafe(message))\n", stderr)
    fputs("\(cliUsageHint)\n", stderr)
    if cliJSONStdout {
        fputs(cliErrorEnvelope(kind: "usage", message: message, hint: cliUsageHint), stderr)
    }
    Foundation.exit(2)
}

struct ErasePayload: Encodable {
    let path: String
    let erased: Bool
    let changed: Bool
}

func publishJSON<T: Encodable>(_ value: T, file: String?) {
    if let file { writeJSONFile(value, to: file) }
    if cliJSONStdout { writeJSONStdout(value) }
}

func writeJSONStdout<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    var formatting: JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if isatty(STDOUT_FILENO) != 0 { formatting.insert(.prettyPrinted) }
    encoder.outputFormatting = formatting
    do {
        var data = try encoder.encode(value)
        if data.last != 0x0A { data.append(0x0A) }
        try FileHandle.standardOutput.write(contentsOf: data)
    } catch {
        failJSONWrite(error)
    }
}

func writeJSONStdoutData(_ data: Data) {
    var payload = data
    if isatty(STDOUT_FILENO) == 0,
        let object = try? JSONSerialization.jsonObject(with: data),
        let compact = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    {
        payload = compact
    }
    if payload.last != 0x0A { payload.append(0x0A) }
    do {
        try FileHandle.standardOutput.write(contentsOf: payload)
    } catch {
        failJSONWrite(error)
    }
}

enum C {
    static var noColorFlag = false
    private static let env = ProcessInfo.processInfo.environment
    /// Resolved once: the status colors a run uses cannot change mid-report.
    static let tone = cliTone(env: env)
    static var enabled: Bool {
        cliColorEnabled(
            stdoutIsTTY: isatty(STDOUT_FILENO) != 0,
            env: env,
            noColorFlag: noColorFlag
        )
    }
    static func paint(_ s: String, _ codes: String...) -> String {
        if !enabled || codes.isEmpty { return terminalSafe(s) }
        // The value goes through `terminalSafe` before the codes wrap it: a
        // painted cell is where a scanned name lands, and the codes are ours
        // while the value is the filesystem's.
        let safe = terminalSafe(s)
        return codes.map { "\u{1b}[\($0)m" }.joined() + safe + "\u{1b}[0m"
    }
    static func bold(_ s: String) -> String { paint(s, "1") }
    static func dim(_ s: String) -> String { paint(s, "2") }
    static func red(_ s: String) -> String { paint(s, tone.forRole(.remove)) }
    static func green(_ s: String) -> String { paint(s, tone.forRole(.keep)) }
    static func yellow(_ s: String) -> String { paint(s, tone.forRole(.review)) }
}

/// The SGR escape the table paints with, matched once per measured cell.
/// Compiled at file scope because `renderTable` measures every cell.
let sgrEscape = try! NSRegularExpression(pattern: #"\u{1b}\[[0-9;]*m"#)

func visibleLen(_ s: String) -> Int {
    if !C.enabled { return displayWidth(s) }
    // `stringByReplacingMatches` allocates the result string whether or not it
    // matched, and the NSRange it takes converts the whole cell to UTF-16
    // offsets first. A cell with no ESC in it has no SGR escape to drop, and
    // most cells have none: an unpainted table paints none at all, and the
    // painted ones carry them in a handful of columns. The byte test is the
    // ~10 ns scan `asciiHasByte` documents.
    guard asciiHasByte(s, 0x1b) else { return displayWidth(s) }
    return displayWidth(sgrEscape.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: ""))
}

func padCell(_ cell: String, to width: Int, measured: Int? = nil) -> String {
    let pad = max(0, width - (measured ?? visibleLen(cell)))
    return pad == 0 ? cell : cell + String(repeating: " ", count: pad)
}

func renderTable(headers: [String], rows: [[String]]) -> String {
    // Names come off the filesystem, where a newline or an ESC is a legal
    // byte. Sanitize before measuring, so the column width and the printed
    // cell come from the same text.
    let clean = rows.map { $0.map(sanitizeForTerminal) }
    // Each cell is measured once here and the measurement is handed to
    // `padCell`: `visibleLen` is a regex pass plus a `displayWidth` walk over
    // every scalar, and measuring a cell twice to pad it once is the whole of
    // what the width pass bought.
    let headerWidths = headers.map { visibleLen($0) }
    var widths = headerWidths
    var cellWidths: [[Int]] = []
    cellWidths.reserveCapacity(clean.count)
    for row in clean {
        var rowWidths: [Int] = []
        rowWidths.reserveCapacity(row.count)
        for (i, cell) in row.enumerated() {
            let w = visibleLen(cell)
            if i < widths.count { widths[i] = max(widths[i], w) }
            rowWidths.append(w)
        }
        cellWidths.append(rowWidths)
    }
    var lines: [String] = []
    // The header is padded to the finished column width but measured from its
    // own text, so it carries the pre-max width alongside the post-max one.
    var headerLine: [String] = []
    for (i, header) in headers.enumerated() {
        headerLine.append(padCell(header, to: widths[i], measured: headerWidths[i]))
    }
    lines.append(headerLine.joined(separator: "  ").trimmingCharacters(in: .whitespaces))
    lines.append(widths.map { String(repeating: "-", count: $0) }.joined(separator: "  "))
    for (row, rowWidths) in zip(clean, cellWidths) {
        var cells: [String] = []
        for (i, cell) in row.enumerated() {
            cells.append(padCell(cell, to: i < widths.count ? widths[i] : 0, measured: rowWidths[i]))
        }
        lines.append(cells.joined(separator: "  ").trimmingCharacters(in: .whitespaces))
    }
    return lines.joined(separator: "\n")
}

func fmtDt(_ dt: Date?) -> String {
    guard let dt else { return "-" }
    return TimestampFormat.string(from: dt)
}

func printLeftovers(_ result: ScanResult, limit: Int?, category: [String]) {
    var orphans = orphanedBySize(result)
    if !category.isEmpty {
        orphans = orphans.filter { leftoverMatchesCategory($0, categories: category) }
    }
    let system = result.dataItems.filter { $0.leftoverStatus == .system }
    let bytes = orphans.reduce(0) { addBytes($0, $1.sizeBytes) }
    print()
    print(C.bold("LEFTOVERS: leftover data and PATH overlays (\(localeCount(orphans.count)) items, \(humanSize(bytes)))"))
    if orphans.isEmpty {
        print(C.green("  Nothing found: no leftover data or overlays."))
    }
    let shown = limit.map { Array(orphans.prefix($0)) } ?? orphans
    var rows: [[String]] = []
    for i in shown {
        let label = leftoverSizeText(
            measured: i.sizeMeasured,
            sizeBytes: i.sizeBytes,
            kind: i.kind,
            root: i.rootLabel
        )
        let size = i.sizeMeasured ? label : C.dim(label)
        let nameColor: (String) -> String = i.leftoverStatus == .shadow ? C.yellow : C.red
        rows.append([
            nameColor(leftoverDisplayName(name: i.name, extraPaths: i.extraPaths)),
            C.dim(leftoverWhatText(
                rootLabel: i.rootLabel,
                kind: i.kind,
                name: i.name,
                extraPaths: i.extraPaths,
                storedSummary: i.summary,
                shadows: i.shadows
            )),
            C.dim(leftoverLocationLabel(rootLabel: i.rootLabel, extraCount: i.extraPaths.count)),
            size,
            C.dim(fmtDt(i.mtime)),
            C.dim(leftoverWhyText(
                rootLabel: i.rootLabel,
                kind: i.kind,
                extraPaths: i.extraPaths,
                storedReason: i.reason,
                shadows: i.shadows
            )),
        ])
    }
    if !rows.isEmpty {
        print(renderTable(headers: ["Name", "What", "Location", "Size", "Modified", "Why"], rows: rows))
    }
    // Outside the table guard: `--top 0` shows no rows, and the count line is
    // the only thing that says the cut was the reason.
    if let limit, orphans.count > limit {
        print(C.dim("  …and \(orphans.count - limit) more not shown (--top \(limit))"))
    }
    if !system.isEmpty {
        print()
        print(C.dim("System-owned data (not counted as reclaimable): \(localeCount(system.count)) items"))
    }
    // The total is a sum over the rows that carry a byte count. A row whose
    // size query failed is in the item count and not in the bytes, so the
    // line says so instead of letting the two read as one number.
    let unmeasured = orphans.filter {
        !$0.sizeMeasured && !leftoverSizeIsNested(kind: $0.kind, root: $0.rootLabel)
    }
    if !unmeasured.isEmpty {
        print()
        print(C.dim("\(localeCount(unmeasured.count)) item(s) could not be sized and are missing from the total below"))
    }
    if !orphans.isEmpty {
        print()
        print(C.dim("Total reclaimable from leftovers: \(C.green(humanSize(bytes)))"))
    }
}

func printStale(_ result: ScanResult, includeSystem: Bool) {
    var verdicts = staleVerdicts(result.verdicts, includeSystem: includeSystem)
    // `StaleTier.staleSortRank` owns the order, so a tier this table used to
    // miss (`.system`, reachable under `--include-system`) ranks from the tier
    // set itself rather than from a table one case short of it. The label
    // switch below covers the same set.
    verdicts.sort { lhs, rhs in
        let a = StaleTier.staleSortRank(lhs.tierKind)
        let b = StaleTier.staleSortRank(rhs.tierKind)
        if a != b { return a < b }
        return addBytes(lhs.software.sizeBytes, lhs.software.dataBytes)
            > addBytes(rhs.software.sizeBytes, rhs.software.dataBytes)
    }
    let nRemove = verdicts.filter { $0.tierKind == .remove }.count
    let nReview = verdicts.filter { $0.tierKind == .review }.count
    print()
    print(C.bold("STALE: unused installed software (\(localeCount(verdicts.count)) items)"))
    if verdicts.isEmpty {
        // The other three sections say so instead of printing a table with no
        // rows: a header and a rule read as a report about nothing.
        print(C.green("  Nothing found: no unused installed software.")
            + (includeSystem ? "" : C.dim(" System apps are hidden; --include-system shows them.")))
        printOutdatedHint(result)
        return
    }
    print(C.dim("  \(C.yellow("\(nReview)")) review · \(C.red("\(nRemove)")) remove candidates"))
    var rows: [[String]] = []
    for v in verdicts {
        let s = v.software
        let (label, style): (String, (String) -> String) = {
            switch v.tierKind {
            case .keep?: return ("KEEP", C.green)
            case .review?: return ("REVIEW", C.yellow)
            case .remove?: return ("REMOVE", C.red)
            case .system?: return ("SYSTEM", C.dim)
            default: return (v.tier.uppercased(), C.dim)
            }
        }()
        let size = staleSizeText(sizeBytes: s.sizeBytes, sizeMeasured: s.sizeMeasured, dataBytes: s.dataBytes)
        let last = s.usageSource == "unknown" ? C.dim("no data") : fmtDt(s.lastUsed)
        rows.append([
            style(label),
            terminalSafe(s.name),
            C.dim(softwareDisplaySummary(s)),
            C.dim(s.source.replacingOccurrences(of: "-", with: " ")),
            last,
            size,
            C.dim(displayStaleReason(v.reason)),
        ])
    }
    print(renderTable(headers: ["Verdict", "Name", "What", "Source", "Last used", "Size", "Why"], rows: rows))
    let reclaim = verdicts.filter { $0.tierKind == .remove }.reduce(0) {
        addBytes($0, addBytes($1.software.sizeBytes, $1.software.dataBytes))
    }
    if reclaim > 0 {
        print()
        print(C.dim("Reclaimable by acting on REMOVE candidates: \(C.green(humanSize(reclaim)))"))
    }
    print()
    print(C.dim("  Tiers: KEEP = in use · REVIEW = idle, check before deleting · REMOVE = stale & easy to reinstall"))
    printOutdatedHint(result)
}

/// A scan that found stale software still found something to update, and the
/// pointer belongs under whichever section the reader just finished.
func printOutdatedHint(_ result: ScanResult) {
    if !result.outdated.isEmpty {
        print(C.dim("  \(localeCount(result.outdated.count)) package(s) have a newer version. See: appattic outdated"))
    }
}

func printOutdated(_ result: ScanResult) {
    let pkgs = result.outdated
    print()
    print(C.bold("OUTDATED: newer version available (\(localeCount(pkgs.count)) packages)"))
    if pkgs.isEmpty {
        print(C.green("  Nothing found. Installed packages look up to date, or no package manager responded."))
        return
    }
    var rows: [[String]] = []
    for p in pkgs {
        let latest: String
        if p.kind == "untrusted" {
            latest = "untrusted"
        } else {
            latest = p.latestVersion ?? "?"
        }
        rows.append([
            terminalSafe(p.title ?? p.name),
            C.dim(outdatedSummaryFallback(p)),
            C.dim(p.manager.replacingOccurrences(of: "-", with: " ")),
            C.dim(p.currentVersion ?? "-"),
            C.yellow(latest),
        ])
    }
    print(renderTable(headers: ["Name", "What", "Manager", "Current", "Latest"], rows: rows))
    print()
    for line in outdatedReportFooter(pkgs) {
        print(C.dim("  \(line)"))
    }
}

func printPackages(_ result: ScanResult) {
    let pkgs = filterPackages(result.packages, filter: .all)
    print()
    print(C.bold("PACKAGES: distro orphans, language globals, and unused container images (\(localeCount(pkgs.count)))"))
    if pkgs.isEmpty {
        if result.incomplete {
            print(C.yellow("  Nothing found, but a package check failed: this list is incomplete."))
        } else {
            print(C.green("  Nothing found. Distro tools reported no orphans, or language globals are absent."))
        }
        return
    }
    var rows: [[String]] = []
    for p in pkgs {
        let kind = packageKindLabel(p.kind)
        let kindPaint: (String) -> String = p.kind == "global" ? C.yellow : C.red
        let size = p.size_measured ? humanSize(p.size_bytes ?? 0) : C.dim("unknown")
        rows.append([
            terminalSafe(p.name),
            C.dim(p.summary ?? packageWhatText(manager: p.manager, kind: p.kind)),
            C.dim(p.manager.replacingOccurrences(of: "-", with: " ")),
            kindPaint(kind),
            size,
        ])
    }
    print(renderTable(headers: ["Name", "What", "Manager", "Kind", "Size"], rows: rows))
    print()
    print(C.dim("  Remove and mark-manual are confirm + script only. Distro upgrades are never included."))
}

func confirmUpdate(entries: [OutdatedPkg], assumeYes: Bool, jsonMode: Bool) -> Bool {
    if assumeYes { return true }
    if isatty(STDIN_FILENO) == 0 {
        let message = "update needs confirmation and stdin is not a terminal"
        let hint = "pass --yes to run it unattended, or --dry-run to print the script"
        fputs("error: \(message)\n", stderr)
        fputs("       \(hint)\n", stderr)
        if jsonMode {
            fputs(cliErrorEnvelope(kind: "confirmation_required", message: message, hint: hint), stderr)
        }
        Foundation.exit(2)
    }
    for entry in entries {
        let name = (entry.title?.isEmpty == false ? entry.title : nil) ?? entry.name
        let current = entry.currentVersion ?? "-"
        let latest = entry.latestVersion ?? "?"
        fputs(
            "  \(terminalSafe(name))  \(terminalSafe(entry.manager))  "
                + "\(terminalSafe(current)) → \(terminalSafe(latest))\n",
            stderr
        )
    }
    fputs("Update \(localeCount(entries.count)) package(s)? [y/N] ", stderr)
    fflush(stderr)
    guard let line = readLine() else { return false }
    let answer = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return answer == "y" || answer == "yes"
}

/// Runs a generated script under `/bin/sh` and returns the exit status and
/// whatever the script wrote to stderr, which is the only thing that says
/// which of `set -e`'s lines failed. A script that outruns
/// `scriptRunTimeout` is stopped and reported as `scriptStoppedStatus`
/// with the reason appended, so the caller never sees a killed process as an
/// ordinary nonzero exit.
func runShellScript(_ script: String) -> (status: Int32, stderr: String) {
    do {
        let run = try runGeneratedScript(script)
        return (run.status, run.stderr)
    } catch {
        // The reason goes back through the caller, which prints one error.
        // Reporting here too would print the reason and then "Command failed
        // (exit 1)" with nothing after it.
        return (1, redactHomePaths(error.localizedDescription))
    }
}
