import XCTest
@testable import zMD

/// Regression tests for the December 2026 Claude Security scan (findings of 2026-12-20) where a
/// value or a file from a document, or from the network, was used without a limit: ordered-list
/// numbers, fuzzy-match positions, release notes, and paths that turn out not to be files.
nonisolated final class InputLimitTests: XCTestCase {

    // MARK: - Ordered-list numbers (find_01NbG2p1qLRsZJB7KRurWkak)

    /// `Int.max` as the first number: the counter used to trap on the second item.
    private static let overflowingList = "9223372036854775807. first\n9223372036854775807. second\n"
    /// The largest number that is still a list marker (CommonMark allows at most nine digits).
    private static let largestList = "999999999. first\n1. second\n"

    @MainActor
    private func previewText(_ markdown: String) -> String {
        previewStorage(markdown).string
    }

    func testTheLargestListNumberCountsOnWithoutWrapping() {
        XCTAssertEqual(MarkdownParser.listNumber(after: nil, start: nil), 1)
        XCTAssertEqual(MarkdownParser.listNumber(after: nil, start: 4), 4)
        XCTAssertEqual(MarkdownParser.listNumber(after: 4, start: 9), 5, "a start number only opens a list")
        XCTAssertEqual(MarkdownParser.listNumber(after: Int.max, start: nil), Int.max, "saturates, never traps")
    }

    func testListStartNumbersFitEveryFormat() {
        for markdown in [Self.overflowingList, Self.largestList, "4294967296. x\n5. y\n", String(repeating: "9", count: 400) + ". x\n"] {
            for case .list(let items) in MarkdownParser.shared.parse(markdown) {
                for item in items {
                    XCTAssertLessThanOrEqual(item.startNumber ?? 1, 999_999_999, "w:startOverride is a 32-bit value")
                }
            }
        }
        // Too long to be a list marker: the line is text, shown exactly as written.
        guard case .paragraph(let text)? = MarkdownParser.shared.parse(Self.overflowingList).first else {
            return XCTFail("expected a paragraph")
        }
        XCTAssertTrue(text.contains("9223372036854775807. first"), text)
        guard case .list(let items)? = MarkdownParser.shared.parse(Self.largestList).first else { return XCTFail("nine digits is a list") }
        XCTAssertEqual(items.map(\.startNumber), [999_999_999, 1])
    }

    @MainActor
    func testHugeListNumbersRenderInThePreview() {
        XCTAssertTrue(previewText(Self.overflowingList).contains("second"))
        let largest = previewText(Self.largestList)
        XCTAssertTrue(largest.contains("999999999."), largest)
        XCTAssertTrue(largest.contains("1000000000."), largest)
    }

    /// Every export format, from the menu command to the file.
    @MainActor
    func testHugeListNumbersExport() throws {
        let folder = try makeTemporaryFolder(), exports = ExportManager.shared
        let panel = AlertManager.shared.runSavePanel
        defer { AlertManager.shared.runSavePanel = panel }
        for (name, markdown) in [("overflowing", Self.overflowingList), ("largest", Self.largestList)] {
            for (type, export) in [
                ("html", { exports.exportToHTML(content: markdown, fileName: name) }),
                ("pdf", { exports.exportToPDF(content: markdown, fileName: name) }),
                ("rtf", { exports.exportToWord(content: markdown, fileName: name) }),
                ("docx", { exports.exportToDOCX(content: markdown, fileName: name) }),
            ] {
                let output = folder.appendingPathComponent("\(name).\(type)")
                AlertManager.shared.runSavePanel = { _, completion in completion(output) }
                export()
                waitOnMain(10) { FileManager.default.fileExists(atPath: output.path) }
                XCTAssertGreaterThan((try? Data(contentsOf: output))?.count ?? 0, 100, output.lastPathComponent)
            }
        }
    }

    @MainActor
    func testHugeListNumbersPrint() {
        XCTAssertTrue(PrintManager.shared.buildPrintableAttributedString(from: Self.overflowingList).string.contains("second"))
        let largest = PrintManager.shared.buildPrintableAttributedString(from: Self.largestList).string
        XCTAssertTrue(largest.contains("1000000000."), largest)
        XCTAssertTrue(largest.contains("second"), largest)
    }

    // MARK: - Return on a numbered line (find_01LfrbbpXLPbA4PULJymGMbK)

    /// Puts the caret at the end of `line`, presses Return, and returns the editor's text.
    @MainActor
    private func textAfterReturn(on line: String) -> String {
        let storage = NSTextStorage(), layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 400, height: 10_000))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let editor = EditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200), textContainer: container)
        editor.string = line
        editor.setSelectedRange(NSRange(location: (line as NSString).length, length: 0))
        editor.insertNewline(nil)
        return editor.string
    }

    @MainActor
    func testReturnContinuesAListWithTheSameMarker() {
        for marker in ["-", "*", "+"] {
            XCTAssertEqual(textAfterReturn(on: "\(marker) item"), "\(marker) item\n\(marker) ")
            XCTAssertEqual(textAfterReturn(on: "  \(marker) item"), "  \(marker) item\n  \(marker) ", "in a nested list too")
            XCTAssertEqual(textAfterReturn(on: "\(marker) "), "\n", "an empty item ends the list")
        }
        XCTAssertEqual(textAfterReturn(on: "- [x] done"), "- [x] done\n- [ ] ")
        XCTAssertEqual(textAfterReturn(on: "9. item"), "9. item\n10. ")
    }

    @MainActor
    func testReturnNeverTrapsOnOrDeletesANumberedLine() {
        let lines = [
            "9223372036854775807. at Int.max",
            "92233720368547758070000. past Int.max",
            "\u{0663}. Arabic-Indic digit",
            "\u{0967}\u{0968}. Devanagari digits",
            "999999999. the largest list number",
        ]
        for line in lines {
            XCTAssertEqual(textAfterReturn(on: line), line + "\n", "a plain newline, and the line is kept")
            XCTAssertEqual(textAfterReturn(on: "  " + line), "  " + line + "\n  ", "auto-indent still applies")
        }
    }

    @MainActor
    func testReturnStillContinuesAndEndsNumberedLists() {
        XCTAssertEqual(textAfterReturn(on: "1. one"), "1. one\n2. ")
        XCTAssertEqual(textAfterReturn(on: "  41. nested"), "  41. nested\n  42. ")
        XCTAssertEqual(textAfterReturn(on: "- [x] done"), "- [x] done\n- [ ] ")
        XCTAssertEqual(textAfterReturn(on: "3. "), "\n", "an empty item ends the list")
        XCTAssertEqual(textAfterReturn(on: "92233720368547758070000. "), "\n")
    }

    // MARK: - Fuzzy match positions (find_016XmaxuufWTNHiAgMnj7c6Y)

    @MainActor
    func testFuzzyMatchPositionsAreAlwaysInTheOriginalTarget() {
        // U+24C2 joined by U+200D is ONE Character; its lowercase form is several, so positions
        // found in the lowercased text ran past the end of the original.
        let joined = Array(repeating: "\u{24C2}", count: 12).joined(separator: "\u{200D}")
        let targets = [
            joined + "abc.md",
            joined + " Notes xyz.md",
            "\u{0130}stanbul \u{0130}\u{0130} notes.md",       // İ lowercases to two scalars
            "Stra\u{00DF}e \u{1E9E} file.md",
            "\u{FB03}ce \u{FB01}le.md",
        ]
        for target in targets {
            let characters = Array(target)
            for query in ["c.md", "md", "z.md", "abc", "notes", ".", "e.md"] {
                guard let result = fuzzyMatch(query: query, target: target) else { continue }
                XCTAssertEqual(result.matchedIndices.count, query.count)
                for (index, wanted) in zip(result.matchedIndices, query) {
                    XCTAssertLessThan(index, characters.count, target)
                    if index < characters.count {
                        XCTAssertEqual(characters[index].lowercased(), String(wanted), "\(query) in \(target)")
                    }
                }
            }
            XCTAssertNotNil(fuzzyMatch(query: "md", target: target), target)
        }
    }

    @MainActor
    func testFuzzyMatchKeepsItsScoring() {
        XCTAssertEqual(fuzzyMatch(query: "", target: "x")?.score, 0)
        XCTAssertNil(fuzzyMatch(query: "zz", target: "readme.md"))
        XCTAssertEqual(fuzzyMatch(query: "RM", target: "ReadMe.md")?.matchedIndices, [0, 4])
        XCTAssertEqual(fuzzyMatch(query: "rm", target: "ReadMe.md")?.score, 10 + 5 + 8 + 5, "start of word, then camelCase")
        XCTAssertEqual(fuzzyMatch(query: "\u{0130}", target: "\u{0130}stanbul")?.matchedIndices, [0], "a query may fold to several scalars")
    }

    // MARK: - Release notes and the update check (find_017mVCnXkuicKHzeGETbCAuy)

    func testReleaseNotesAreCleanedInLinearTime() {
        // At GitHub's 125,000-character limit the old patterns needed minutes for the first two.
        for unit in ["\n", "[", "[x](", " ", "\t\n", "\r\n", "* ", "- ", "\n- ", "*", "#", "[a](b", "x\u{0301}"] {
            let body = "x" + String(repeating: unit, count: ReleaseInfo.maxResponseBytes / unit.utf8.count)
            let start = Date()
            let notes = ReleaseInfo.plainNotes(body)
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.5, unit.debugDescription)
            XCTAssertLessThanOrEqual(notes.unicodeScalars.count, ReleaseInfo.maxNotesLength + 1, unit.debugDescription)
        }
    }

    func testReleaseNotesReadAsBefore() {
        let markdown = """
        ## What's new

        Some **bold**, *italic* and ***both***, see [the docs](https://example.com/a?b=c).


        ### Fixed

        - First [issue](https://github.com/umzcio/zMD/issues/5) fixed
          * nested star
        - `code` stays

        Notarized + stapled.
        """
        let expected = """
        What's new

        Some bold, italic and both, see the docs.

        Fixed
        - First issue fixed
        - nested star
        - `code` stays

        Notarized + stapled.
        """
        XCTAssertEqual(ReleaseInfo.plainNotes(markdown), expected)
        XCTAssertEqual(ReleaseInfo.plainNotes(markdown.replacingOccurrences(of: "\n", with: "\r\n", options: .literal)), expected)
        XCTAssertEqual(ReleaseInfo.plainNotes("  \n\n "), "")
        XCTAssertTrue(ReleaseInfo.plainNotes(String(repeating: "long ", count: 50_000)).hasSuffix("\u{2026}"), "a cut is visible")
    }

    func testReleaseResponseParsing() throws {
        let release = try XCTUnwrap(ReleaseInfo(response: Self.releaseJSON(tag: "v9.1.0", body: "# Hi")))
        XCTAssertEqual(release.version, "9.1.0")
        XCTAssertEqual(release.notes, "Hi")
        XCTAssertEqual(release.downloadURL?.lastPathComponent, "zMD.dmg")
        XCTAssertNil(ReleaseInfo(response: Data("[]".utf8)))
        XCTAssertNil(ReleaseInfo(response: Data(String(repeating: "[", count: 100_000).utf8)))
        XCTAssertNil(ReleaseInfo(response: Self.releaseJSON(tag: "v" + String(repeating: "9", count: 500_000), body: "")),
                     "the version goes into the sheet's title")
    }

    private static func releaseJSON(tag: String, body: String) -> Data {
        let object: [String: Any] = ["tag_name": tag, "body": body, "assets": [
            ["name": "notes.txt", "browser_download_url": "https://github.com/umzcio/zMD/releases/download/v9/notes.txt"],
            ["name": "zMD.dmg", "browser_download_url": "https://github.com/umzcio/zMD/releases/download/v9/zMD.dmg"],
        ]]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// An update manager with its own preferences, whose requests are answered by `server`.
    @MainActor
    private func makeManager(_ server: StubServer) throws -> (UpdateManager, UserDefaults) {
        // A path, so that nothing is left in ~/Library/Preferences: even a removed domain leaves
        // an empty file there.
        let defaults = try XCTUnwrap(UserDefaults(suiteName: makeTemporaryFolder().appendingPathComponent("preferences").path))
        let fetcher = BoundedFetcher(maxBytes: ReleaseInfo.maxResponseBytes, timeout: 5, configuration: server.configuration)
        addTeardownBlock { fetcher.invalidate() }
        return (UpdateManager(defaults: defaults, fetcher: fetcher, releaseURL: server.url("latest")), defaults)
    }

    @MainActor
    func testTheResponseIsHandledOffTheMainThread() throws {
        let server = StubServer { _ in
            .respond(body: Self.releaseJSON(tag: "v99.0.0", body: "x" + String(repeating: "\n", count: 125_000) + "end"))
        }
        let (manager, defaults) = try makeManager(server)
        manager.checkOnLaunchIfNeeded()
        // The main thread is busy here and its run loop never turns, yet the response is read
        // and the check is recorded.
        let deadline = Date().addingTimeInterval(5)
        while defaults.double(forKey: DefaultsKeys.lastUpdateCheckDate) == 0, Date() < deadline { usleep(5_000) }
        XCTAssertGreaterThan(defaults.double(forKey: DefaultsKeys.lastUpdateCheckDate), 0)
        XCTAssertFalse(manager.showingUpdateAlert, "state only changes on the main thread")

        waitOnMain(5) { manager.showingUpdateAlert }
        XCTAssertEqual(manager.latestVersion, "99.0.0")
        XCTAssertEqual(manager.releaseNotes, "x\n\n\u{2026}", "cut to the size limit")
        XCTAssertFalse(manager.isChecking)
    }

    @MainActor
    func testAnUnusableResponseIsNotFetchedAgainOnEveryLaunch() throws {
        let replies: [(String, StubServer.Reply, repeated: Bool)] = [
            ("not JSON", .respond(body: Data("<html>".utf8)), false),
            ("endless", .stream(chunk: Data(count: 256 * 1024)), false),
            ("no answer", .fail(.networkConnectionLost), true),
            ("server error", .respond(status: 503, body: Data()), true),
        ]
        for (name, reply, repeated) in replies {
            let server = StubServer { _ in reply }
            let (manager, _) = try makeManager(server)
            manager.checkOnLaunchIfNeeded()
            waitOnMain(5) { !manager.isChecking }
            XCTAssertFalse(manager.isChecking, name)
            XCTAssertFalse(manager.showingUpdateAlert, name)
            manager.checkOnLaunchIfNeeded()
            waitOnMain(5) { !manager.isChecking }
            XCTAssertEqual(server.requests.count, repeated ? 2 : 1, name)
        }
    }

    // MARK: - Capped downloads

    func testFetchStopsAtTheByteLimitAndTheTimeLimit() {
        func fetch(_ reply: StubServer.Reply, maxBytes: Int = 1_000_000, timeout: TimeInterval = 10) -> (Result<BoundedFetcher.Response, any Error>?, TimeInterval) {
            let server = StubServer { _ in reply }
            let fetcher = BoundedFetcher(maxBytes: maxBytes, timeout: timeout, configuration: server.configuration)
            defer { fetcher.invalidate() }
            let done = expectation(description: "completed"), box = Box<Result<BoundedFetcher.Response, any Error>?>(nil), start = Date()
            fetcher.fetch(URLRequest(url: server.url("x"))) { box.value = $0; done.fulfill() }
            wait(for: [done], timeout: 8)
            return (box.value, Date().timeIntervalSince(start))
        }
        guard case .success(let exact)? = fetch(.respond(body: Data(count: 1_000_000))).0 else { return XCTFail("at the limit is fine") }
        XCTAssertEqual(exact.data.count, 1_000_000)
        XCTAssertEqual(exact.status, 200)
        for reply in [StubServer.Reply.respond(body: Data(count: 1_000_001)), .stream(chunk: Data(count: 100_000)),
                      .respond(headers: ["Content-Length": "5000000000"], body: Data(count: 10))] {
            guard case .failure(let error)? = fetch(reply).0 else { return XCTFail("over the limit must fail") }
            XCTAssertEqual(error as? BoundedFetcher.Failure, .tooLarge)
        }
        // A server that trickles, or never answers, resets or outlasts an idle timeout.
        for reply in [StubServer.Reply.stream(chunk: Data(count: 1)), .silence] {
            let (result, elapsed) = fetch(reply, timeout: 1)
            guard case .failure(let error)? = result else { return XCTFail("must time out") }
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
            XCTAssertLessThan(elapsed, 4)
        }
    }

    func testFetchesRunAFewAtATimeAndAllComplete() {
        let server = StubServer { _ in .respond(body: Data(count: 10)) }
        let fetcher = BoundedFetcher(maxBytes: 100, timeout: 10, maxConcurrent: 2, configuration: server.configuration)
        defer { fetcher.invalidate() }
        let done = expectation(description: "all"); done.expectedFulfillmentCount = 40
        for i in 0..<40 { fetcher.fetch(URLRequest(url: server.url("\(i)"))) { _ in done.fulfill() } }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(server.requests.count, 40)
        XCTAssertLessThanOrEqual(server.peakConcurrency, 2)
    }

    // MARK: - Paths that are not files (find_01VCjK9GnaR8K7gASAEv5SPF)

    @MainActor
    private final class WatcherLog: FileWatcherDelegate {
        var changed = 0, unavailable = 0
        func fileWatcher(_ watcher: FileWatcher, fileDidChange url: URL) { changed += 1 }
        func fileWatcher(_ watcher: FileWatcher, fileWasDeleted url: URL) { unavailable += 1 }
    }

    /// Another process swaps a FIFO in at the path of an open document. Re-opening it for the
    /// watch blocked the main thread until something opened the FIFO for writing.
    @MainActor
    func testAFIFOSwappedInAtAWatchedPathNeverBlocksMain() throws {
        for keepsDate in [false, true] {
            let dir = try makeTemporaryFolder()
            let document = dir.appendingPathComponent("open.md"), fifo = dir.appendingPathComponent("pipe")
            try "text\n".write(to: document, atomically: true, encoding: .utf8)
            try makeFIFO(at: fifo)
            if keepsDate {   // an unchanged date used to skip the delegate and go straight to the re-open
                let date = try FileManager.default.attributesOfItem(atPath: document.path)[.modificationDate]
                try FileManager.default.setAttributes([.modificationDate: date as Any], ofItemAtPath: fifo.path)
            }
            let log = WatcherLog(), watcher = FileWatcher(url: document)
            watcher.delegate = log
            watcher.startWatching()
            defer { watcher.stopWatching() }

            let rescue = releaseBlockedReaders(of: document, after: 3)
            defer { rescue.cancel() }
            let start = Date()
            XCTAssertEqual(rename(fifo.path, document.path), 0)
            waitOnMain(2) { log.unavailable > 0 }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertLessThan(Date().timeIntervalSince(start), 2.5, "the main thread was blocked")
            XCTAssertEqual(log.unavailable, 1, "the document is reported as gone (same date: \(keepsDate))")
            XCTAssertEqual(log.changed, 0, "a FIFO is not a changed document")
            XCTAssertEqual(openDescriptorCount(at: document), 0, "the FIFO's descriptor is closed")
        }
    }

    @MainActor
    func testTheWatchStillFollowsAnAtomicSave() throws {
        let document = try makeTemporaryFolder().appendingPathComponent("open.md")
        try "one\n".write(to: document, atomically: true, encoding: .utf8)
        let log = WatcherLog(), watcher = FileWatcher(url: document)
        watcher.delegate = log
        watcher.startWatching()
        defer { watcher.stopWatching() }
        for round in 1...2 {   // the second change is only seen if the watch moved to the new file
            usleep(20_000)
            try "change \(round)\n".write(to: document, atomically: true, encoding: .utf8)
            waitOnMain(3) { log.changed == round }
            XCTAssertEqual(log.changed, round)
        }
        XCTAssertEqual(log.unavailable, 0)
    }

    /// The type check and the read used to be two separate opens of the path, so the item could
    /// be swapped in between. A device then read as the document's text (an empty one for
    /// /dev/null, an endless one for /dev/zero), and a FIFO could block.
    func testReadingARegularFileCannotBeRacedIntoAnotherItem() throws {
        let dir = try makeTemporaryFolder()
        let path = dir.appendingPathComponent("doc.md"), file = dir.appendingPathComponent("file"), fifo = dir.appendingPathComponent("fifo")
        try "text\n".write(to: file, atomically: true, encoding: .utf8)
        try makeFIFO(at: fifo)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: file)
        let stop = DispatchSemaphore(value: 0), stopped = DispatchSemaphore(value: 0), done = expectation(description: "every read returned")
        DispatchQueue.global().async {
            let targets = [file.path, "/dev/null", file.path, fifo.path]
            var turn = 0
            while stop.wait(timeout: .now()) == .timedOut {
                let next = dir.appendingPathComponent("next")
                symlink(targets[turn % targets.count], next.path)
                rename(next.path, path.path)
                turn += 1
            }
            stopped.signal()
        }
        let outcomes = Box((read: 0, refused: 0, wrong: 0))
        DispatchQueue.global().async {
            let deadline = Date().addingTimeInterval(1)
            while Date() < deadline {
                switch try? RegularFile.read(path, maxBytes: 100) {
                case Data("text\n".utf8): outcomes.value.read += 1
                case nil: outcomes.value.refused += 1
                default: outcomes.value.wrong += 1
                }
            }
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        stop.signal()
        stopped.wait()      // it would put a link back into the folder while that is deleted
        XCTAssertGreaterThan(outcomes.value.read, 0)
        XCTAssertGreaterThan(outcomes.value.refused, 0)
        XCTAssertEqual(outcomes.value.wrong, 0, "the bytes came from something that is not the checked file")
    }

    func testRegularFileReadsAreBoundedAndTyped() throws {
        let dir = try makeTemporaryFolder()
        let file = dir.appendingPathComponent("a.md")
        try Data(repeating: 0x61, count: 1000).write(to: file)
        XCTAssertEqual(try RegularFile.read(file, maxBytes: 1000).count, 1000)
        XCTAssertThrowsError(try RegularFile.read(file, maxBytes: 999)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadTooLarge)
        }
        XCTAssertThrowsError(try RegularFile.read(dir, maxBytes: 10)) { XCTAssertEqual(($0 as? POSIXError)?.code, .EFTYPE) }
        XCTAssertThrowsError(try RegularFile.read(dir.appendingPathComponent("none"), maxBytes: 10)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        // A sparse file is as cheap to deliver as an empty one.
        let sparse = dir.appendingPathComponent("sparse.md")
        FileManager.default.createFile(atPath: sparse.path, contents: nil)
        XCTAssertEqual(truncate(sparse.path, off_t(1) << 40), 0)
        XCTAssertThrowsError(try RegularFile.read(sparse, maxBytes: 1 << 20))
    }
}
