import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import AppAtticScan

final class DiskSizeTests: XCTestCase {
    func testDirectoryByteSizeCountsFilesInDirectoryWithSpaces() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("du-spaces-\(UUID().uuidString)")
            .appendingPathComponent("Application Support")
        let dir = root.appendingPathComponent("BetterDisplay")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let payload = Data(repeating: 0x61, count: 5000)
        try payload.write(to: dir.appendingPathComponent("cache.bin"))
        let (bytes, ok) = directoryByteSize(dir.path, timeout: 6)
        XCTAssertTrue(ok, "directoryByteSize failed for \(dir.path)")
        XCTAssertEqual(bytes, 5000)
    }


    func testDirectoryByteSizePmapMeasuresEveryDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("du-pmap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var dirs: [String] = []
        for i in 0..<24 {
            let dir = root.appendingPathComponent("App \(i)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: UInt8(i), count: 1024).write(to: dir.appendingPathComponent("f.bin"))
            dirs.append(dir.path)
        }
        let results = pmap(dirs, workers: 4) { directoryByteSize($0, timeout: 6) }
        for (path, pair) in zip(dirs, results) {
            XCTAssertTrue(pair.1, "unmeasured \(path)")
            XCTAssertGreaterThanOrEqual(pair.0, 1024, path)
        }
    }


    /// The partial total is evidence only if it is pinned to a number. A real
    /// deadline either overruns before the first read or not at all, so the
    /// old `timeout: -1` call always reported 0 and every bound below it held
    /// for free. The clock is injected instead, and the read sequence is
    /// counted rather than guessed: one read builds the deadline, one more is
    /// taken on entering the walk, and one heads every `readdir` call, `.` and
    /// `..` included, so that an entry the loop `continue`s past still meets
    /// the deadline (024bca2). Where the dot entries fall is up to the
    /// filesystem, so the test reads the directory's own order and lets the
    /// clock pass the deadline on the read before the fourth file: exactly
    /// three 1 KiB files are counted, whatever order `readdir` hands them in.
    func testDirectoryByteSizeKeepsPartialTotalOnTimeout() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("du-timeout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<8 {
            try Data(repeating: 0x61, count: 1024).write(to: root.appendingPathComponent("f\(i).bin"))
        }
        let dirp = try XCTUnwrap(opendir(root.path))
        var order: [String] = []
        while let ent = readdir(dirp) {
            order.append(try XCTUnwrap(direntName(ent)))
        }
        closedir(dirp)
        let fourthFile = try XCTUnwrap(
            order.indices.filter { order[$0] != "." && order[$0] != ".." }.dropFirst(3).first
        )
        // Reads 1 and 2 are the deadline and the walk's entry; read 3 + i heads
        // the `readdir` that returns entry i.
        let readsBeforeFourthFile = 2 + fourthFile
        var reads = 0
        let clock: MonotonicFn = {
            reads += 1
            return reads <= readsBeforeFourthFile ? 0 : 100
        }
        let (partialBytes, partialOK) = directoryByteSize(root.path, timeout: 10, clock: clock)
        XCTAssertFalse(partialOK, "a deadline overrun is a partial measurement")
        XCTAssertEqual(partialBytes, 3 * 1024, "the walk stops where the deadline first lands")
        let (fullBytes, fullOK) = directoryByteSize(root.path, timeout: 60)
        XCTAssertTrue(fullOK, "the same tree measures cleanly once the deadline is out of the way")
        XCTAssertEqual(fullBytes, 8 * 1024)
        XCTAssertLessThan(partialBytes, fullBytes, "a partial total cannot reach the whole tree")
    }


    func testDirectoryByteSizeReportsNameThatIsNotUTF8() throws {
        // A POSIX name may hold any byte but NUL and `/`. Decoding 0xff with a
        // lossy decoder yields U+FFFD, whose re-encoded bytes name a different
        // file, so the walk must refuse the entry and say the total is partial
        // rather than attribute some other file's size to it.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("du-badname-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x61, count: 1024).write(to: root.appendingPathComponent("measured.bin"))
        // The path is passed to `open` as raw bytes, not as a Swift String: a
        // U+FFFD in a String re-encodes to two bytes and names a different file.
        var badName: [UInt8] = Array((root.path + "/bad-").utf8) + [0xFF, 0x00]
        let fd = badName.withUnsafeBufferPointer { buf in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) {
                open($0, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            }
        }
        try XCTSkipIf(fd < 0, "filesystem refuses a name that is not UTF-8")
        close(fd)
        badName.removeLast()
        // unlink(2) through the raw bytes, not FileManager.removeItem(atPath:):
        // the name is 0xff, so the only String spelling of it carries U+FFFD,
        // and on the pinned 5.10.1 Linux Foundation `fileExists(atPath:)` and
        // `removeItem(atPath:)` trap with an illegal instruction in
        // `FileManager.string(withFileSystemRepresentation:length:)` on a path
        // holding one. The bytes are the file; use them.
        defer {
            _ = badName.withUnsafeBufferPointer { buf in
                buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) { unlink($0) }
            }
        }

        let (bytes, ok) = directoryByteSize(root.path, timeout: 6)
        XCTAssertFalse(ok, "an undecodable entry means the walk is not complete")
        XCTAssertEqual(bytes, 1024, "the named file is still measured")
    }


    func testParseDuKBRequiresLeadingInteger() {
        XCTAssertEqual(parseDuKB("49188\t/Applications/The Unarchiver.app\n").0, 49188 * 1024)
        XCTAssertTrue(parseDuKB("49188\t/Applications/The Unarchiver.app\n").1)
        XCTAssertFalse(parseDuKB("").1)
        XCTAssertFalse(parseDuKB("du: Operation not permitted\n").1)
        XCTAssertFalse(parseDuKB("-5\t/x\n").1)
        XCTAssertFalse(parseDuKB("0\t/x\n").1)
        let overflow = parseDuKB("\(Int.max)\t/x\n")
        XCTAssertFalse(overflow.1)
        XCTAssertEqual(overflow.0, 0)
    }


    func testIntFromSizeAttributeAcceptsBoxedIntegers() {
        XCTAssertEqual(intFromSizeAttribute(NSNumber(value: 5000)), 5000)
        XCTAssertEqual(intFromSizeAttribute(5000), 5000)
        XCTAssertEqual(intFromSizeAttribute(Int64(5000)), 5000)
        XCTAssertEqual(intFromSizeAttribute(UInt64(5000)), 5000)
        XCTAssertEqual(intFromSizeAttribute(nil), 0)
        XCTAssertEqual(intFromSizeAttribute("nope"), 0)
        XCTAssertEqual(intFromSizeAttribute(NSNumber(value: -1)), 0)
        XCTAssertEqual(intFromSizeAttribute(UInt64.max), Int.max)
    }


    func testFileSizeReadsNSNumberBytes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("file-size-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("blob.bin").path
        try Data(repeating: 0x61, count: 5000).write(to: URL(fileURLWithPath: path))
        XCTAssertEqual(fileSize(path), 5000)
        XCTAssertEqual(fileSize(dir.appendingPathComponent("missing.bin").path), 0)
    }


    func testDuSizeFallsBackWhenSpawnedDuIsUnusable() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("du-fallback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x62, count: 4096).write(to: root.appendingPathComponent("blob.bin"))
        let denied: CommandRun = { cmd, _ in
            if cmd.contains(where: { $0.hasSuffix("mdls") }) { return (1, "", "not indexed") }
            return (0, "du: Operation not permitted\n", "")
        }
        let (bytes, ok) = duSize(root.path, timeout: 6, run: denied)
        XCTAssertTrue(ok)
        XCTAssertEqual(bytes, 4096)
    }


    func testDuSizeFallsBackWhenDuReportsZeroForNonemptyTree() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("du-zero-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x63, count: 2048).write(to: root.appendingPathComponent("blob.bin"))
        let zero: CommandRun = { cmd, _ in
            if cmd.contains(where: { $0.hasSuffix("mdls") }) { return (1, "", "") }
            return (0, "0\t\(root.path)\n", "")
        }
        let (bytes, ok) = duSize(root.path, timeout: 6, run: zero)
        XCTAssertTrue(ok)
        XCTAssertEqual(bytes, 2048)
    }


    func testDuSizeUsesSpotlightSizeWhenWalkCannotMeasure() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("du-mdls-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let run: CommandRun = { cmd, _ in
            if cmd.contains(where: { $0.hasSuffix("mdls") }) { return (0, "49163005\n", "") }
            return (1, "", "denied")
        }
        let (bytes, ok) = duSize(root.path, timeout: -1, run: run)
        XCTAssertTrue(ok)
        XCTAssertEqual(bytes, 49_163_005)
    }


    func testDuSizeIgnoresSpotlightStubSizeOnNonAppDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Caskroom-\(UUID().uuidString)")
            .appendingPathComponent("bbedit")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        try Data(repeating: 0x64, count: 5000).write(to: root.appendingPathComponent("payload.bin"))
        let stub: CommandRun = { cmd, _ in
            if cmd.contains(where: { $0.hasSuffix("mdls") }) { return (0, "2\n", "") }
            return (0, "0\t\(root.path)\n", "")
        }
        let (bytes, ok) = duSize(root.path, timeout: 6, run: stub)
        XCTAssertTrue(ok)
        XCTAssertEqual(bytes, 5000)
    }


    func testSpotlightFSSizeParsesRawBytes() {
        let run: CommandRun = { _, _ in (0, "49163005\n", "") }
        XCTAssertEqual(spotlightFSSize("/Applications/The Unarchiver.app", run: run), 49_163_005)
        let missing: CommandRun = { _, _ in (0, "(null)\n", "") }
        XCTAssertNil(spotlightFSSize("/tmp/missing.app", run: missing))
    }


    func testDuSizesBatchesOneSpawnAndFallsBack() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("du-batch-\(UUID().uuidString)")
        let dirA = root.appendingPathComponent("a")
        let dirB = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x65, count: 100).write(to: dirA.appendingPathComponent("f.bin"))
        try Data(repeating: 0x65, count: 100).write(to: dirB.appendingPathComponent("g.bin"))
        var spawns = 0
        let run: CommandRun = { cmd, _ in
            spawns += 1
            // Only dirA reported; dirB must fall back to the in-process walk.
            // The missing path falls back too.
            return (0, "4\t\(dirA.path)\n", "")
        }
        let sizes = duSizes([dirA.path, dirB.path, root.appendingPathComponent("gone").path], run: run)
        // One spawn per chunk, not one per path (nor per fallback binary).
        XCTAssertEqual(spawns, 1)
        XCTAssertEqual(sizes[dirA.path]?.0, 4096)
        XCTAssertEqual(sizes[dirA.path]?.1, true)
        XCTAssertEqual(sizes[dirB.path]?.0, 100)
        XCTAssertEqual(sizes[dirB.path]?.1, true)
        XCTAssertEqual(sizes[root.appendingPathComponent("gone").path]?.1, false)
    }


    /// A rescan does not run `du` on a folder whose stamp matches the size the
    /// last scan saved, and measures it again once a child changes.
    func testDuSizesReusesRememberedSizeUntilFolderChanges() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("du-memo-\(UUID().uuidString)")
        let child = dir.appendingPathComponent("f.bin")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(repeating: 0x65, count: 100).write(to: child)
        let then = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: then], ofItemAtPath: child.path)
        try FileManager.default.setAttributes([.modificationDate: then], ofItemAtPath: dir.path)
        var spawns = 0
        let run: CommandRun = { _, _ in
            spawns += 1
            return (0, "8\t\(dir.path)\n", "")
        }
        let now = Date()
        let first = SizeMemo(now: now)
        XCTAssertEqual(duSizes([dir.path], run: run, memo: first)[dir.path]?.0, 8192)
        XCTAssertEqual(spawns, 1)
        XCTAssertEqual(first.entries[dir.path]?.bytes, 8192)

        let second = SizeMemo(previous: first.entries, now: now.addingTimeInterval(60))
        let reused = duSizes([dir.path], run: run, memo: second)[dir.path]
        XCTAssertEqual(spawns, 1, "an unchanged folder must not be measured again")
        XCTAssertEqual(reused?.0, 8192)
        XCTAssertEqual(reused?.1, true)
        XCTAssertEqual(second.entries[dir.path]?.bytes, 8192, "a reused size is saved again")

        try FileManager.default.setAttributes(
            [.modificationDate: then.addingTimeInterval(5)], ofItemAtPath: child.path
        )
        let third = SizeMemo(previous: second.entries, now: now.addingTimeInterval(120))
        _ = duSizes([dir.path], run: run, memo: third)
        XCTAssertEqual(spawns, 2, "a changed child must be measured again")
    }

    /// Entries come from a file anything running as the account can write.
    func testSizeMemoDropsUntrustedAndExpiredEntries() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let memo = SizeMemo(previous: [
            "/ok": SizeMemoEntry(stamp: "s", bytes: 1, measuredAt: now.addingTimeInterval(-60)),
            "/negative": SizeMemoEntry(stamp: "s", bytes: -1, measuredAt: now),
            "/future": SizeMemoEntry(stamp: "s", bytes: 1, measuredAt: now.addingTimeInterval(60)),
            "/old": SizeMemoEntry(stamp: "s", bytes: 1, measuredAt: now.addingTimeInterval(-sizeMemoMaxAge)),
        ], now: now)
        XCTAssertEqual(memo.cachedBytes("/ok", stamp: "s"), 1)
        XCTAssertNil(memo.cachedBytes("/ok", stamp: "other"))
        XCTAssertNil(memo.cachedBytes("/negative", stamp: "s"))
        XCTAssertNil(memo.cachedBytes("/future", stamp: "s"))
        XCTAssertNil(memo.cachedBytes("/old", stamp: "s"))
        XCTAssertEqual(Set(memo.entries.keys), ["/ok"])
    }

    func testDuSizesFilePathsNeedNoSpawn() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("du-batch-file-\(UUID().uuidString).bin")
        try Data(repeating: 0x66, count: 512).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var spawns = 0
        let run: CommandRun = { cmd, _ in
            spawns += 1
            return (1, "", "")
        }
        let sizes = duSizes([url.path], run: run)
        XCTAssertEqual(spawns, 0)
        XCTAssertEqual(sizes[url.path]?.0, 512)
    }

    func testPathSizesBatchesWithoutAHookAndHonoursOne() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("path-sizes-\(UUID().uuidString)")
        let dirA = root.appendingPathComponent("a")
        let dirB = root.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var spawns = 0
        let run: CommandRun = { _, _ in
            spawns += 1
            return (0, "8\t\(dirA.path)\n16\t\(dirB.path)\n", "")
        }
        let batched = pathSizes([dirA.path, dirB.path], run: run)
        XCTAssertEqual(spawns, 1, "one spawn per chunk, not one per path")
        XCTAssertEqual(batched[dirA.path]?.0, 8 * 1024)
        XCTAssertEqual(batched[dirB.path]?.0, 16 * 1024)
        XCTAssertEqual(batched[dirA.path]?.1, true)

        var hookCalls: [String] = []
        let hooked = pathSizes([dirA.path, dirB.path], du: { path in
            hookCalls.append(path)
            return (7, false)
        }, run: run)
        XCTAssertEqual(hookCalls, [dirA.path, dirB.path], "the hook is called once per path, in order")
        XCTAssertEqual(spawns, 1, "the hook replaces the spawn")
        XCTAssertEqual(hooked[dirA.path]?.0, 7)
        XCTAssertEqual(hooked[dirB.path]?.1, false)
    }
}
