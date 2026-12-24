import XCTest
import SwiftUI
import JavaScriptCore
@testable import zMD

nonisolated final class InlineMarkdownTests: XCTestCase {
    @MainActor
    func testCodeSpansAreAtomicBeforeEmphasis() {
        XCTAssertEqual(
            InlineMarkdown.tokenize("`*literal*` **strong**"),
            [.code("*literal*"), .text(" "), .strong("strong")]
        )
    }

    @MainActor
    func testInlineMathIsAtomicBeforeEmphasis() {
        XCTAssertEqual(
            InlineMarkdown.tokenize("value $a * b$ end"),
            [.text("value "), .math("a * b"), .text(" end")]
        )
    }

    @MainActor
    func testMathTokenRejectsCarriageReturnAndLineSeparators() {
        // A \r, U+2028, or U+2029 inside a $...$ span must not be accepted into a
        // .math token — those characters break the single-quoted JS string literal
        // that WebRenderer splices math content into. The tokenizer already rejects
        // literal \n the same way; confirm \r and the Unicode line separators are
        // rejected too. With no other token type able to claim a lone "$", a rejected
        // span falls all the way through to plain buffered text (mirroring how "\n"
        // already behaves today).
        XCTAssertEqual(InlineMarkdown.tokenize("$a\rb$"), [.text("$a\rb$")])
        XCTAssertEqual(InlineMarkdown.tokenize("$a\u{2028}b$"), [.text("$a\u{2028}b$")])
        XCTAssertEqual(InlineMarkdown.tokenize("$a\u{2029}b$"), [.text("$a\u{2029}b$")])

        XCTAssertNil(InlineMarkdown.tokenize("$a\rb$").first { if case .math = $0 { return true } else { return false } })
        XCTAssertNil(InlineMarkdown.tokenize("$a\u{2028}b$").first { if case .math = $0 { return true } else { return false } })
        XCTAssertNil(InlineMarkdown.tokenize("$a\u{2029}b$").first { if case .math = $0 { return true } else { return false } })
    }

    @MainActor
    func testHighlightTokenizesAsDistinctFromEquals() {
        XCTAssertEqual(
            InlineMarkdown.tokenize("==important== and =not= this"),
            [.highlight("important"), .text(" and =not= this")]
        )
    }

    @MainActor
    func testMixedInlineImagePreservesSurroundingTextInHTML() {
        let html = MarkdownParser.shared.toHTML("See ![diagram](diagram.png) for the flow.", includeStyles: false)

        XCTAssertTrue(html.contains("See "))
        XCTAssertTrue(html.contains("<img src=\"diagram.png\" alt=\"diagram\">"))
        XCTAssertTrue(html.contains(" for the flow."))
    }

    @MainActor
    func testInlineImageURLIsEscapedOnce() {
        let html = MarkdownParser.shared.formatInlineHTML("![remote](https://host/img.png?a=1&b=2)")

        XCTAssertTrue(html.contains("src=\"https://host/img.png?a=1&amp;b=2\""))
        XCTAssertFalse(html.contains("&amp;amp;"))
    }

    @MainActor
    func testRawHTMLBlockIsEscapedInExportHTML() {
        let html = MarkdownParser.shared.toHTML("<div/onclick=alert(1)>raw</div>", includeStyles: false)

        XCTAssertTrue(html.contains("&lt;div/onclick=alert(1)&gt;raw&lt;/div&gt;"))
        XCTAssertFalse(html.contains("<div/onclick"))
    }

    @MainActor
    func testMarkdownGeneratedLinkStillEmitsHTML() {
        let html = MarkdownParser.shared.toHTML("[site](https://example.com?a=1&b=2)", includeStyles: false)

        XCTAssertTrue(html.contains("<a href=\"https://example.com?a=1&amp;b=2\">site</a>"))
    }

    @MainActor
    func testObfuscatedJavaScriptLinkIsNeutralized() {
        let html = MarkdownParser.shared.toHTML("[bad](java&#9;script:alert(1))", includeStyles: false)

        XCTAssertTrue(html.contains("<a href=\"#\">bad</a>"))
        XCTAssertFalse(html.contains("java&#9;script"))
    }

    @MainActor
    func testSVGDataImageSourceIsNeutralized() {
        let html = MarkdownParser.shared.toHTML("![bad](data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=)", includeStyles: false)

        XCTAssertTrue(html.contains("<img src=\"#\" alt=\"bad\">"))
        XCTAssertFalse(html.contains("data:image/svg+xml"))
    }

    @MainActor
    func testNestedInlineFormattingInsideLinkLabelRendersInHTML() {
        let html = MarkdownParser.shared.formatInlineHTML("[**bold**](https://example.com)")

        XCTAssertEqual(html, "<a href=\"https://example.com\"><strong>bold</strong></a>")
    }

    @MainActor
    func testLinkInsideStrongFormattingRendersInHTML() {
        let html = MarkdownParser.shared.formatInlineHTML("**[label](https://example.com)**")

        XCTAssertEqual(html, "<strong><a href=\"https://example.com\">label</a></strong>")
    }

    @MainActor
    func testHighlightRendersAsMarkTagInHTML() {
        let html = MarkdownParser.shared.formatInlineHTML("==important==")

        XCTAssertEqual(html, "<mark>important</mark>")
    }

    @MainActor
    func testDOCXHyperlinkURLsUseSameSchemeHardening() {
        XCTAssertEqual(ExportManager.safeDOCXHyperlinkURL("https://example.com?a=1&b=2"), "https://example.com?a=1&b=2")
        XCTAssertNil(ExportManager.safeDOCXHyperlinkURL("javascript:alert(1)"))
        XCTAssertNil(ExportManager.safeDOCXHyperlinkURL("java&#9;script:alert(1)"))
        XCTAssertNil(ExportManager.safeDOCXHyperlinkURL("#fragment"))
    }

    @MainActor
    func testEmphasisSkipsEscapedDelimiter() {
        XCTAssertEqual(
            InlineMarkdown.tokenize("*a\\*b*"),
            [.emphasis("a\\*b")]
        )
    }

    func testUnderscoreEmphasisFollowsWordBoundaries() {
        XCTAssertEqual(InlineMarkdown.tokenize("Creswell & Poth — _Qualitative Inquiry and Research Design_"),
                       [.text("Creswell & Poth — "), .emphasis("Qualitative Inquiry and Research Design")])
        XCTAssertEqual(InlineMarkdown.tokenize("__bold__ and _it_."), [.strong("bold"), .text(" and "), .emphasis("it"), .text(".")])
        XCTAssertEqual(InlineMarkdown.tokenize("(_aside_)"), [.text("("), .emphasis("aside"), .text(")")])
        // Inside words an underscore is just a character.
        for literal in ["snake_case_name", "file_v2_final.md", "a _ b _ c", "_open but never closed", "x__y__z", "\\_not_"] {
            XCTAssertEqual(InlineMarkdown.tokenize(literal).filter { if case .text = $0 { return false } else { return true } }, [],
                           literal)
        }
        XCTAssertEqual(InlineMarkdown.tokenize("\\_a_"), [.text("_a_")])
        XCTAssertEqual(InlineMarkdown.tokenize("_a_b c_"), [.emphasis("a_b c")])
        let html = MarkdownParser.shared.toHTMLBody("| Item |\n|---|\n| Maxwell — _Qualitative Research Design_ |")
        XCTAssertTrue(html.contains("<em>Qualitative Research Design</em>"), html)
    }

    func testUnderscoreDelimitersStayLinear() {
        for unit in ["a_b", "_ ", "\\_", "__a"] {
            let text = "_x" + String(repeating: unit, count: 100_000)
            let start = Date()
            _ = InlineMarkdown.tokenize(text)
            XCTAssertLessThan(Date().timeIntervalSince(start), 5, unit)
        }
    }

    @MainActor
    func testExportFindsMathWithTheParsersRule() {
        let math = ExportManager.shared.collectMath("literal ZMDMATHPH0ZMDEND and $x + y$\n\n$$\na^2\n$$\n\n`$not math$`")
        XCTAssertEqual(math, [.init(latex: "x + y", display: false), .init(latex: "a^2", display: true)])
    }

    @MainActor
    func testIsNewerVersionRejectsEqualAndOlderVersions() {
        let manager = UpdateManager.shared
        XCTAssertFalse(manager.isNewerVersion(remote: "2.7.1", current: "2.7.1"))
        XCTAssertFalse(manager.isNewerVersion(remote: "2.6.0", current: "2.7.1"))
        XCTAssertTrue(manager.isNewerVersion(remote: "2.7.2", current: "2.7.1"))
        XCTAssertTrue(manager.isNewerVersion(remote: "3.0.0", current: "2.7.1"))
    }

    // Regression test for the stuck-"ready"-stage bug: sheet reaches .ready -> user clicks
    // "Later" (onLater's unconditional reset, mirrored here since onLater itself lives in a
    // SwiftUI closure in zMDApp.swift and isn't independently callable) -> "Check for Updates"
    // reopens the sheet -> user clicks "Update Now" again. Before the fix, onLater only reset
    // `stage` on `.failed`, so `.ready` stuck around forever and downloadAndInstall()'s
    // re-entrancy guard (`stage == .idle`) permanently no-oped "Update Now".
    @MainActor
    func testLaterFromReadyUnsticksDownloadAndInstall() {
        let manager = UpdateManager.shared
        let previousStage = manager.stage
        let previousDownloadURL = manager.downloadURL
        let previousLatestVersion = manager.latestVersion
        defer {
            manager.stage = previousStage
            manager.downloadURL = previousDownloadURL
            manager.latestVersion = previousLatestVersion
        }

        manager.stage = .ready
        // This is exactly onLater's new body from zMDApp.swift.
        manager.stage = .idle
        XCTAssertEqual(manager.stage, .idle, "stage should be unstuck after Later")

        // Now simulate clicking "Update Now" again: downloadAndInstall()'s re-entrancy guard
        // must NOT bounce it back out immediately (that was the bug). Use a version that's not
        // newer so the *new* downgrade guard (Step 2) is what stops it, not a stale .ready stage.
        manager.latestVersion = manager.currentVersion
        manager.downloadURL = URL(string: "https://example.com/zMD.dmg")
        manager.downloadAndInstall()
        if case .failed(let message) = manager.stage {
            XCTAssertTrue(message.contains("not newer"), "should fail on the downgrade guard, not the stale re-entrancy guard: \(message)")
        } else {
            XCTFail("expected .failed from the downgrade guard, got \(manager.stage)")
        }
    }

    @MainActor
    func testAccessibilityToggleCopyReportsState() {
        XCTAssertEqual(AccessibilityCopy.matchCase, "Match Case")
        XCTAssertEqual(AccessibilityCopy.regularExpression, "Use Regular Expression")
        XCTAssertEqual(AccessibilityCopy.toggleValue(true), "On")
        XCTAssertEqual(AccessibilityCopy.toggleValue(false), "Off")
    }

    @MainActor
    func testReduceMotionDisablesLayoutAnimation() {
        XCTAssertNil(Motion.layoutAnimation(reduceMotion: true))
        XCTAssertNotNil(Motion.layoutAnimation(reduceMotion: false))
    }

    @MainActor
    func testHelpHTMLSupportsDarkAppearance() {
        XCTAssertTrue(HelpHTML.content.contains("color-scheme: light dark"))
        XCTAssertTrue(HelpHTML.content.contains("prefers-color-scheme: dark"))
    }
}

nonisolated final class RuntimeSmokeTests: XCTestCase {
    @MainActor
    func testSourceReplaceUsesFreshSourceRangesAfterEdit() throws {
        let manager = DocumentManager.shared
        let previousAutoSave = manager.autoSaveEnabled
        let previousDocuments = manager.openDocuments
        let previousSelectedId = manager.selectedDocumentId
        let previousViewMode = manager.viewMode
        let previousSearchText = manager.searchText
        let previousReplaceText = manager.replaceText
        let previousSearchMatches = manager.searchMatches
        let previousRenderedMatchCount = manager.renderedMatchCount
        let previousCurrentMatchIndex = manager.currentMatchIndex
        let previousIsSearching = manager.isSearching
        let previousShowReplace = manager.showReplace
        let previousRegex = manager.isRegexSearch
        let previousCaseSensitive = manager.isCaseSensitive

        defer {
            manager.autoSaveEnabled = previousAutoSave
            manager.openDocuments = previousDocuments
            manager.selectedDocumentId = previousSelectedId
            manager.viewMode = previousViewMode
            manager.searchText = previousSearchText
            manager.replaceText = previousReplaceText
            manager.searchMatches = previousSearchMatches
            manager.renderedMatchCount = previousRenderedMatchCount
            manager.currentMatchIndex = previousCurrentMatchIndex
            manager.isSearching = previousIsSearching
            manager.showReplace = previousShowReplace
            manager.isRegexSearch = previousRegex
            manager.isCaseSensitive = previousCaseSensitive
        }

        manager.autoSaveEnabled = false
        manager.openDocuments = []
        manager.selectedDocumentId = nil
        manager.viewMode = .source
        manager.isRegexSearch = false
        manager.isCaseSensitive = true
        manager.renderedMatchCount = 0

        let documentId = UUID()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-source-replace-\(UUID().uuidString).md")
        manager.openDocuments = [
            MarkdownDocument(id: documentId, url: url, content: "alpha target beta target")
        ]
        manager.selectedDocumentId = documentId
        manager.startFindAndReplace()
        manager.searchText = "target"
        manager.replaceText = "REPLACED"
        manager.performSearch(immediate: true)

        XCTAssertEqual(manager.searchMatches.count, 2)
        XCTAssertEqual(manager.searchControlMatchCount, 2)

        manager.updateContent(for: documentId, newContent: "prefix alpha target beta target")
        XCTAssertEqual(manager.searchMatches.count, 2)

        manager.replaceCurrentMatch()

        XCTAssertEqual(manager.openDocuments.first?.content, "prefix alpha REPLACED beta target")
    }

    @MainActor
    func testEnteringPreviewClearsReplaceStateAndUsesRenderedCount() {
        let manager = DocumentManager.shared
        let previousViewMode = manager.viewMode
        let previousShowReplace = manager.showReplace
        let previousReplaceText = manager.replaceText
        let previousSearchMatches = manager.searchMatches
        let previousRenderedMatchCount = manager.renderedMatchCount
        let previousCurrentMatchIndex = manager.currentMatchIndex

        defer {
            manager.viewMode = previousViewMode
            manager.showReplace = previousShowReplace
            manager.replaceText = previousReplaceText
            manager.searchMatches = previousSearchMatches
            manager.renderedMatchCount = previousRenderedMatchCount
            manager.currentMatchIndex = previousCurrentMatchIndex
        }

        manager.viewMode = .source
        manager.showReplace = true
        manager.replaceText = "replacement"
        manager.searchMatches = [
            SearchMatch(range: NSRange(location: 0, length: 1), lineNumber: 1),
            SearchMatch(range: NSRange(location: 4, length: 1), lineNumber: 1)
        ]
        manager.renderedMatchCount = 1
        manager.currentMatchIndex = 1

        manager.viewMode = .preview

        XCTAssertFalse(manager.showReplace)
        XCTAssertEqual(manager.replaceText, "")
        XCTAssertEqual(manager.searchControlMatchCount, 1)
        XCTAssertEqual(manager.currentMatchIndex, 0)
    }

    @MainActor
    func testFileWatcherSurvivesIgnoredAtomicRenameAndReportsLaterEdit() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-filewatcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("watch.md")
        try "initial".write(to: url, atomically: true, encoding: .utf8)

        let changed = expectation(description: "reports edit after ignored atomic rename")
        let delegate = FileWatcherProbe(expectedURL: url, changed: changed)
        let watcher = FileWatcher(url: url)
        watcher.delegate = delegate
        watcher.startWatching()
        defer { watcher.stopWatching() }

        watcher.ignoreNextChange = true
        try "self-save".write(to: url, atomically: true, encoding: .utf8)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            try? "external-edit".write(to: url, atomically: true, encoding: .utf8)
        }

        wait(for: [changed], timeout: 4.0)
    }

    // MARK: - Plan 013 Step 1: characterization tests for already-in-memory-testable behavior.
    // These lock in current updateContent/hasUnsavedChanges/closeDocument-fast-path behavior
    // BEFORE any DirtyCloseConfirming extraction, so Step 2's extraction can be verified against
    // them for zero behavior change.

    @MainActor
    func testUpdateContentMarksDocumentDirtyImmediately() {
        let manager = DocumentManager.shared
        let previousAutoSave = manager.autoSaveEnabled
        let previousDocuments = manager.openDocuments
        let previousSelectedId = manager.selectedDocumentId

        defer {
            manager.autoSaveEnabled = previousAutoSave
            manager.openDocuments = previousDocuments
            manager.selectedDocumentId = previousSelectedId
        }

        manager.autoSaveEnabled = false
        let documentId = UUID()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-update-content-\(UUID().uuidString).md")
        manager.openDocuments = [
            MarkdownDocument(id: documentId, url: url, content: "initial", isDirty: false)
        ]
        manager.selectedDocumentId = documentId

        manager.updateContent(for: documentId, newContent: "changed")

        XCTAssertTrue(manager.openDocuments.first?.isDirty ?? false)
        XCTAssertEqual(manager.openDocuments.first?.content, "changed")
    }

    @MainActor
    func testUpdateContentSchedulesAutoSaveWhenEnabled() throws {
        let manager = DocumentManager.shared
        let previousAutoSave = manager.autoSaveEnabled
        let previousDocuments = manager.openDocuments
        let previousSelectedId = manager.selectedDocumentId

        defer {
            manager.autoSaveEnabled = previousAutoSave
            manager.openDocuments = previousDocuments
            manager.selectedDocumentId = previousSelectedId
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-autosave-on-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("doc.md")
        try "initial".write(to: url, atomically: true, encoding: .utf8)

        manager.autoSaveEnabled = true
        let documentId = UUID()
        manager.openDocuments = [
            MarkdownDocument(id: documentId, url: url, content: "initial", isDirty: false)
        ]
        manager.selectedDocumentId = documentId

        manager.updateContent(for: documentId, newContent: "autosaved content")
        XCTAssertTrue(manager.openDocuments.first?.isDirty ?? false, "should be dirty immediately after the edit")

        // Timing.autoSaveDebounce is 2.0s — wait comfortably past it for the timer to fire and
        // saveDocument to complete its (synchronous, non-untitled, non-sandboxed) disk write.
        let saved = expectation(description: "auto-save fires and clears dirty flag")
        var attempts = 0
        func poll() {
            attempts += 1
            if manager.openDocuments.first?.isDirty == false {
                saved.fulfill()
            } else if attempts < 40 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() }
            }
        }
        poll()
        wait(for: [saved], timeout: 4.0)

        let onDisk = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(onDisk, "autosaved content")
    }

    @MainActor
    func testUpdateContentDoesNotAutoSaveWhenDisabled() throws {
        let manager = DocumentManager.shared
        let previousAutoSave = manager.autoSaveEnabled
        let previousDocuments = manager.openDocuments
        let previousSelectedId = manager.selectedDocumentId

        defer {
            manager.autoSaveEnabled = previousAutoSave
            manager.openDocuments = previousDocuments
            manager.selectedDocumentId = previousSelectedId
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-autosave-off-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("doc.md")
        try "initial".write(to: url, atomically: true, encoding: .utf8)

        manager.autoSaveEnabled = false
        let documentId = UUID()
        manager.openDocuments = [
            MarkdownDocument(id: documentId, url: url, content: "initial", isDirty: false)
        ]
        manager.selectedDocumentId = documentId

        manager.updateContent(for: documentId, newContent: "not autosaved")

        // Wait past the 2.0s auto-save debounce interval to prove no timer fires when disabled.
        let waited = expectation(description: "wait past the auto-save debounce window")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { waited.fulfill() }
        wait(for: [waited], timeout: 4.0)

        XCTAssertTrue(manager.openDocuments.first?.isDirty ?? false, "should remain dirty — auto-save is disabled")
        let onDisk = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(onDisk, "initial", "disk content must be untouched when auto-save is disabled")
    }

    @MainActor
    func testHasUnsavedChangesReflectsMixedDirtyStateAcrossDocuments() {
        let manager = DocumentManager.shared
        let previousDocuments = manager.openDocuments
        defer { manager.openDocuments = previousDocuments }

        let cleanId = UUID()
        let dirtyId = UUID()
        let tmp = FileManager.default.temporaryDirectory

        // All clean -> false.
        manager.openDocuments = [
            MarkdownDocument(id: cleanId, url: tmp.appendingPathComponent("a.md"), content: "a", isDirty: false)
        ]
        XCTAssertFalse(manager.hasUnsavedChanges())

        // One dirty among several clean -> true.
        manager.openDocuments = [
            MarkdownDocument(id: cleanId, url: tmp.appendingPathComponent("a.md"), content: "a", isDirty: false),
            MarkdownDocument(id: dirtyId, url: tmp.appendingPathComponent("b.md"), content: "b", isDirty: true)
        ]
        XCTAssertTrue(manager.hasUnsavedChanges())

        // No open documents -> false.
        manager.openDocuments = []
        XCTAssertFalse(manager.hasUnsavedChanges())
    }

    @MainActor
    func testCloseDocumentOnCleanDocumentClosesImmediatelyWithNoAlert() {
        let manager = DocumentManager.shared
        let previousDocuments = manager.openDocuments
        let previousSelectedId = manager.selectedDocumentId
        defer {
            manager.openDocuments = previousDocuments
            manager.selectedDocumentId = previousSelectedId
        }

        let documentId = UUID()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-close-clean-\(UUID().uuidString).md")
        let document = MarkdownDocument(id: documentId, url: url, content: "clean", isDirty: false)
        manager.openDocuments = [document]
        manager.selectedDocumentId = documentId

        // If resolveDirtyClose's `guard document.isDirty else { return .proceed }` fast path were
        // broken, this would hang the test process on a real NSAlert.runModal() instead of
        // returning promptly — the test completing at all is the load-bearing assertion.
        manager.closeDocument(document)

        XCTAssertTrue(manager.openDocuments.isEmpty)
        XCTAssertNil(manager.selectedDocumentId)
    }
}

private final class FileWatcherProbe: FileWatcherDelegate {
    private let expectedURL: URL
    private let changed: XCTestExpectation

    init(expectedURL: URL, changed: XCTestExpectation) {
        self.expectedURL = expectedURL
        self.changed = changed
    }

    func fileWatcher(_ watcher: FileWatcher, fileDidChange url: URL) {
        if url == expectedURL {
            changed.fulfill()
        }
    }

    func fileWatcher(_ watcher: FileWatcher, fileWasDeleted url: URL) {}
}

nonisolated final class FolderManagerTests: XCTestCase {
    @MainActor
    func testFolderScanDoesNotRecurseIntoSymlinkCycle() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-symlink-cycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // A real markdown file so the folder isn't filtered out as empty.
        try "hello".write(to: root.appendingPathComponent("note.md"), atomically: true, encoding: .utf8)

        // A directory symlink pointing back at `root` itself — the simplest cycle.
        let cycleLink = root.appendingPathComponent("loop")
        try FileManager.default.createSymbolicLink(at: cycleLink, withDestinationURL: root)

        // FolderManager's initializer is private (singleton), so drive this through
        // .shared and restore its state afterward, matching the RuntimeSmokeTests pattern
        // above for DocumentManager.shared.
        let manager = FolderManager.shared
        let previousFolderURL = manager.folderURL
        let previousFileTree = manager.fileTree
        let previousShowingSidebar = manager.isShowingFolderSidebar

        defer {
            manager.closeFolder()
            manager.folderURL = previousFolderURL
            manager.fileTree = previousFileTree
            manager.isShowingFolderSidebar = previousShowingSidebar
        }

        let done = expectation(description: "tree scan completes without crashing")

        // setFolder dispatches the scan async and publishes fileTree on main;
        // poll briefly rather than relying on a Combine subscription to keep this
        // test dependency-free.
        manager.setFolder(root)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            done.fulfill()
        }
        wait(for: [done], timeout: 3.0)

        // Reaching here without a crash/timeout is the primary assertion. Also
        // confirm the real file surfaced and the cyclic symlink did not appear
        // as a nested directory entry.
        XCTAssertTrue(manager.fileTree.contains { $0.name == "note.md" })
        XCTAssertFalse(manager.fileTree.contains { $0.name == "loop" })
    }
}

nonisolated final class FolderManagerLifecycleTests: XCTestCase {
    // Regression pin for the suppression-window drop bug (Plan 007): a genuine external edit
    // landing inside the 800ms self-write suppression window used to be dropped silently with
    // nothing scheduled to catch it. This drives the real FolderManager.shared singleton (its
    // initializer is private) through setFolder/noteSelfWrite/closeFolder with real file I/O,
    // matching the RuntimeSmokeTests pattern above for DocumentManager.shared.
    @MainActor
    func testExternalEditWithinSuppressionWindowIsEventuallyReflected() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-folder-suppress-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = root.appendingPathComponent("a.md")
        try "initial".write(to: fileA, atomically: true, encoding: .utf8)

        let manager = FolderManager.shared
        let previousFolderURL = manager.folderURL
        let previousFileTree = manager.fileTree
        let previousShowingSidebar = manager.isShowingFolderSidebar

        defer {
            manager.closeFolder()
            manager.folderURL = previousFolderURL
            manager.fileTree = previousFileTree
            manager.isShowingFolderSidebar = previousShowingSidebar
        }

        manager.setFolder(root)

        // Give the initial scan time to complete and publish.
        let initialScan = expectation(description: "initial scan completes")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { initialScan.fulfill() }
        wait(for: [initialScan], timeout: 4.0)
        XCTAssertTrue(manager.fileTree.contains { $0.name == "a.md" })

        // Simulate zMD's own save (marks the suppression window), then immediately write a
        // SECOND file externally within that window — this is the exact scenario the bug drops.
        manager.noteSelfWrite(at: fileA)
        let fileB = root.appendingPathComponent("b.md")
        try "external".write(to: fileB, atomically: false, encoding: .utf8)

        // Wait comfortably past FSEvents latency (1.0s) + DirectoryWatcher's debounce (0.3s) +
        // the 800ms self-write suppression window + the deferred-rescan timer, with margin.
        let eventuallyReflected = expectation(description: "b.md eventually appears in sidebar")
        var attempts = 0
        func poll() {
            attempts += 1
            if manager.fileTree.contains(where: { $0.name == "b.md" }) {
                eventuallyReflected.fulfill()
            } else if attempts < 40 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { poll() }
            }
        }
        poll()
        wait(for: [eventuallyReflected], timeout: 12.0)
    }
}

// MARK: - Plan 013 Step 3: seam-driven tests for prepareForTermination's multi-document logic.

/// Consumes `responses` in call order — one response per dirty document `resolveDirtyClose` asks
/// about. Answering past the end of `responses` returns `.cancel` (a safe default that would stop
/// any further recursion rather than silently discarding data the test didn't intend).
private final class FakeDirtyCloseConfirmer: DirtyCloseConfirming {
    private(set) var callIndex = 0
    private let responses: [DirtyCloseChoice]

    init(responses: [DirtyCloseChoice]) {
        self.responses = responses
    }

    func confirmDirtyClose(for document: MarkdownDocument) -> DirtyCloseChoice {
        defer { callIndex += 1 }
        return callIndex < responses.count ? responses[callIndex] : .cancel
    }
}

nonisolated final class DocumentManagerTerminationTests: XCTestCase {
    @MainActor
    func testDiscardingAllDirtyDocumentsTerminatesNowWithoutCallingCompletion() {
        let manager = DocumentManager.shared
        let previousDocuments = manager.openDocuments
        let previousConfirmer = manager.dirtyCloseConfirmer
        defer {
            manager.openDocuments = previousDocuments
            manager.dirtyCloseConfirmer = previousConfirmer
        }

        let tmp = FileManager.default.temporaryDirectory
        let docA = MarkdownDocument(url: tmp.appendingPathComponent("a-\(UUID().uuidString).md"), content: "a", isDirty: true)
        let docB = MarkdownDocument(url: tmp.appendingPathComponent("b-\(UUID().uuidString).md"), content: "b", isDirty: true)
        manager.openDocuments = [docA, docB]

        let fake = FakeDirtyCloseConfirmer(responses: [.discard, .discard])
        manager.dirtyCloseConfirmer = fake

        var completionCalled = false
        let result = manager.prepareForTermination { _ in completionCalled = true }

        // Both discards resolve synchronously (no NSSavePanel involved), so the whole recursive
        // chain — ask about docA, discard, recurse; ask about docB, discard, recurse; no more
        // dirty docs left — completes within this single call.
        if case .terminateNow = result {} else { XCTFail("expected .terminateNow, got \(result)") }
        XCTAssertEqual(fake.callIndex, 2, "both dirty documents should have been asked about")
        // completion is AppKit's async-reply channel for the .terminateLater case only; a
        // synchronous .terminateNow result must not also invoke it (the caller reads the return
        // value directly — see AppDelegate.applicationShouldTerminate in zMDApp.swift).
        XCTAssertFalse(completionCalled)
    }

    @MainActor
    func testCancelOnFirstDirtyDocumentStopsTheChainBeforeAskingAboutTheSecond() {
        let manager = DocumentManager.shared
        let previousDocuments = manager.openDocuments
        let previousConfirmer = manager.dirtyCloseConfirmer
        defer {
            manager.openDocuments = previousDocuments
            manager.dirtyCloseConfirmer = previousConfirmer
        }

        let tmp = FileManager.default.temporaryDirectory
        let docA = MarkdownDocument(url: tmp.appendingPathComponent("a-\(UUID().uuidString).md"), content: "a", isDirty: true)
        let docB = MarkdownDocument(url: tmp.appendingPathComponent("b-\(UUID().uuidString).md"), content: "b", isDirty: true)
        manager.openDocuments = [docA, docB]

        // Cancel on the very first document; a .discard queued second would only be consumed if
        // the (buggy) chain kept going instead of stopping.
        let fake = FakeDirtyCloseConfirmer(responses: [.cancel, .discard])
        manager.dirtyCloseConfirmer = fake

        var completionCalled = false
        let result = manager.prepareForTermination { _ in completionCalled = true }

        if case .cancel = result {} else { XCTFail("expected .cancel, got \(result)") }
        XCTAssertEqual(fake.callIndex, 1, "the second document must never be asked once the first cancels")
        XCTAssertFalse(completionCalled)
    }

    @MainActor
    func testSavingTheOnlyDirtyDocumentDefersAndEventuallyCompletesTermination() throws {
        let manager = DocumentManager.shared
        let previousDocuments = manager.openDocuments
        let previousConfirmer = manager.dirtyCloseConfirmer
        defer {
            manager.openDocuments = previousDocuments
            manager.dirtyCloseConfirmer = previousConfirmer
        }

        // A real, non-untitled, writable URL so saveDocument takes its direct-write branch
        // instead of popping an NSSavePanel (which would hang the test).
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zmd-terminate-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("doc.md")
        try "initial".write(to: url, atomically: true, encoding: .utf8)

        let documentId = UUID()
        let document = MarkdownDocument(id: documentId, url: url, content: "unsaved edits", isDirty: true)
        manager.openDocuments = [document]

        let fake = FakeDirtyCloseConfirmer(responses: [.save])
        manager.dirtyCloseConfirmer = fake

        let completed = expectation(description: "termination completes after the deferred save finishes")
        var completionResult: Bool?
        let result = manager.prepareForTermination { success in
            completionResult = success
            completed.fulfill()
        }

        // Save is asynchronous (NSSavePanel-shaped API even on the direct-write branch, which
        // still round-trips through a completion closure), so the outer call returns
        // .terminateLater immediately; completion fires later once the save — and the recursive
        // re-check that finds nothing left dirty — finishes.
        if case .terminateLater = result {} else { XCTFail("expected .terminateLater, got \(result)") }

        wait(for: [completed], timeout: 4.0)

        XCTAssertEqual(completionResult, true)
        XCTAssertEqual(fake.callIndex, 1)
        XCTAssertFalse(manager.openDocuments.first?.isDirty ?? true)
        let onDisk = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(onDisk, "unsaved edits")
    }
}

/// Placement math for the preview's left/center/right text-column alignment
/// (`PreviewTextView.containerOriginX`). Column 800pt, margin 50pt — the app's real values.
nonisolated final class ContentAlignmentTests: XCTestCase {
    private func originX(_ alignment: SettingsManager.ContentAlignment, viewWidth: CGFloat) -> CGFloat {
        PreviewTextView.containerOriginX(alignment: alignment, viewWidth: viewWidth, containerWidth: 800, inset: 50)
    }

    func testWidePanePlacesColumnLeftCenterRight() {
        // 1500 wide → 600pt of free space beyond column + both margins.
        XCTAssertEqual(originX(.left, viewWidth: 1500), 50)
        XCTAssertEqual(originX(.center, viewWidth: 1500), 350)   // equal space on both sides
        XCTAssertEqual(originX(.right, viewWidth: 1500), 650)    // right margin stays exactly 50
        XCTAssertEqual(1500 - (originX(.right, viewWidth: 1500) + 800), 50)
    }

    func testNarrowPaneCollapsesEveryAlignmentToTheLeftMargin() {
        // No free space (split panes, Focus Mode's 720pt column): the column must never be
        // pushed off-screen or lose its leading margin, whatever the setting.
        for width in [300, 720, 899, 900] as [CGFloat] {
            for alignment in SettingsManager.ContentAlignment.allCases {
                XCTAssertEqual(originX(alignment, viewWidth: width), 50, "\(alignment) at \(width)")
            }
        }
    }

    func testCenteringIsContinuousAsThePaneGrows() {
        // Just past the threshold the column should nudge, not jump.
        XCTAssertEqual(originX(.center, viewWidth: 902), 51)
        XCTAssertEqual(originX(.right, viewWidth: 902), 52)
    }
}

/// Column-width math for the Content Width setting (`PreviewTextView.columnWidth`).
nonisolated final class ContentWidthTests: XCTestCase {
    func testColumnNeverExceedsThePane() {
        // Regression: the column was a hard 800pt, so a 720pt pane (Focus Mode) laid text out
        // to x=847 and silently clipped ~127pt off the right edge of every line.
        XCTAssertEqual(PreviewTextView.columnWidth(preferred: 800, viewWidth: 720, inset: 50), 620)
        XCTAssertEqual(PreviewTextView.columnWidth(preferred: 1000, viewWidth: 600, inset: 50), 500)
    }

    func testColumnStopsGrowingAtTheSetting() {
        XCTAssertEqual(PreviewTextView.columnWidth(preferred: 640, viewWidth: 2000, inset: 50), 640)
        XCTAssertEqual(PreviewTextView.columnWidth(preferred: 800, viewWidth: 900, inset: 50), 800)
    }

    func testFullTracksThePane() {
        XCTAssertEqual(PreviewTextView.columnWidth(preferred: nil, viewWidth: 1500, inset: 50), 1400)
    }

    func testUnsizedViewUsesThePreferredWidthAndTinyPanesKeepAFloor() {
        XCTAssertEqual(PreviewTextView.columnWidth(preferred: 800, viewWidth: 0, inset: 50), 800)
        XCTAssertEqual(PreviewTextView.columnWidth(preferred: 800, viewWidth: 120, inset: 50), 200)
    }

    /// End-to-end against the real view, reproducing the original bug's exact geometry.
    @MainActor
    func testTextIsNotClippedInAFocusModeWidthPane() throws {
        let scrollView = PreviewTextView.scrollableTextView()
        let textView = try XCTUnwrap(scrollView.documentView as? PreviewTextView)
        textView.textContainerInset = NSSize(width: 50, height: 40)
        textView.textContainer?.widthTracksTextView = false
        scrollView.frame = NSRect(x: 0, y: 0, width: 720, height: 600)
        scrollView.layoutSubtreeIfNeeded()
        textView.string = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 40)

        let layoutManager = try XCTUnwrap(textView.layoutManager)
        let container = try XCTUnwrap(textView.textContainer)
        layoutManager.ensureLayout(for: container)
        let textRightEdge = textView.textContainerOrigin.x + layoutManager.usedRect(for: container).maxX

        XCTAssertLessThanOrEqual(textRightEdge, textView.frame.width, "text runs past the pane's right edge")
        XCTAssertGreaterThan(textRightEdge, 500, "sanity: text should still use most of the column")
    }

    @MainActor
    func testMediumKeepsTheLongStandingImageCap() {
        XCTAssertEqual(SettingsManager.ContentWidth.medium.points, 800)
        XCTAssertEqual(SettingsManager.ContentWidth.medium.attachmentMaxWidth, 700)
    }
}

/// Code-block copy: drives PreviewTextView's real hit-testing through an off-screen window.
nonisolated final class CodeBlockCopyTests: XCTestCase {
    @MainActor
    func testRightClickInsideACodeBlockCopiesTheRawSourceNotTheRenderedBorders() throws {
        let scrollView = PreviewTextView.scrollableTextView()
        let textView = try XCTUnwrap(scrollView.documentView as? PreviewTextView)
        // Never ordered front, so nothing appears on screen.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        // Rendered form carries the "│ " prefixes; the payload is the clean source.
        let text = NSMutableAttributedString(string: "Intro paragraph\n")
        let blockStart = text.length
        text.append(NSAttributedString(string: "  │ let x = 1\n  │ let y = 2\n"))
        text.addAttribute(PreviewTextView.codeBlockKey,
                          value: CodeBlockPayload(code: "let x = 1\nlet y = 2"),
                          range: NSRange(location: blockStart, length: text.length - blockStart))
        text.append(NSAttributedString(string: "Outro paragraph\n"))
        textView.textStorage?.setAttributedString(text)

        let layoutManager = try XCTUnwrap(textView.layoutManager)
        let container = try XCTUnwrap(textView.textContainer)
        layoutManager.ensureLayout(for: container)

        // Private pasteboard: the suite must never clobber the user's real clipboard.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("zMD.tests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        textView.pasteboard = pasteboard

        func rightClick(atCharacter index: Int, xOffset: CGFloat) throws -> NSMenu? {
            let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
            let origin = textView.textContainerOrigin
            let pointInView = NSPoint(x: origin.x + xOffset, y: origin.y + rect.midY)
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: textView.convert(pointInView, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            return textView.menu(for: event)
        }

        // Far to the right of a short code line still counts as "in the block".
        let blockMenu = try XCTUnwrap(try rightClick(atCharacter: blockStart + 4, xOffset: 400))
        let copyItem = try XCTUnwrap(blockMenu.items.first)
        XCTAssertEqual(copyItem.title, "Copy Code Block")
        _ = textView.perform(try XCTUnwrap(copyItem.action), with: copyItem)
        XCTAssertEqual(pasteboard.string(forType: .string), "let x = 1\nlet y = 2")

        // Outside any block: no code item offered.
        let proseMenu = try rightClick(atCharacter: 2, xOffset: 10)
        XCTAssertNotEqual(proseMenu?.items.first?.title, "Copy Code Block")
    }
}

/// Clicking rendered task checkboxes: the real PreviewTextView hit-testing and ordinal counting.
nonisolated final class TaskCheckboxClickTests: XCTestCase {
    @MainActor
    func testClickReportsTheCheckboxOrdinalAndFlipsOnlyOnSuccess() throws {
        let scrollView = PreviewTextView.scrollableTextView()
        let textView = try XCTUnwrap(scrollView.documentView as? PreviewTextView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        // Three rendered task rows, as appendList builds them: tagged box glyph, then text.
        let font = NSFont.systemFont(ofSize: 16)
        let text = NSMutableAttributedString(string: "Heading\n", attributes: [.font: font])
        var boxIndexes: [Int] = []
        for (label, checked) in [("alpha", false), ("beta", true), ("gamma", false)] {
            boxIndexes.append(text.length)
            let row = NSMutableAttributedString(string: (checked ? "☑" : "☐") + "  \(label)\n", attributes: [.font: font])
            row.addAttribute(PreviewTextView.taskItemKey, value: TaskItemPayload(isChecked: checked, text: label),
                             range: NSRange(location: 0, length: 1))
            text.append(row)
        }
        textView.textStorage?.setAttributedString(text)
        let layoutManager = try XCTUnwrap(textView.layoutManager)
        let container = try XCTUnwrap(textView.textContainer)
        layoutManager.ensureLayout(for: container)

        func click(characterIndex: Int, dx: CGFloat = 0) throws {
            let glyph = layoutManager.glyphIndexForCharacter(at: characterIndex)
            let rect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            let origin = textView.textContainerOrigin
            let pointInView = NSPoint(x: origin.x + rect.midX + dx, y: origin.y + rect.midY)
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: textView.convert(pointInView, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            textView.mouseDown(with: event)
        }

        var received: [(Int, Bool, String)] = []
        var accept = true
        textView.onToggleTask = { ordinal, checked, label in
            received.append((ordinal, checked, label))
            return accept
        }

        // Third box → ordinal 2, and the glyph flips immediately on success.
        try click(characterIndex: boxIndexes[2])
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received.last?.0, 2)
        XCTAssertEqual(received.last?.1, false)
        XCTAssertEqual(received.last?.2, "gamma")
        XCTAssertEqual((textView.string as NSString).substring(with: NSRange(location: boxIndexes[2], length: 1)), "☑")

        // Second box (checked) → ordinal 1; REFUSED toggle must leave the glyph untouched.
        accept = false
        try click(characterIndex: boxIndexes[1])
        XCTAssertEqual(received.last?.0, 1)
        XCTAssertEqual(received.last?.1, true)
        XCTAssertEqual((textView.string as NSString).substring(with: NSRange(location: boxIndexes[1], length: 1)), "☑")

        // The flipped box now reports its NEW state on the next click (payload was swapped).
        accept = true
        try click(characterIndex: boxIndexes[2])
        XCTAssertEqual(received.last?.0, 2)
        XCTAssertEqual(received.last?.1, true)
        XCTAssertEqual((textView.string as NSString).substring(with: NSRange(location: boxIndexes[2], length: 1)), "☐")
    }
}

/// Folder-wide content search (Quick Open's ">" mode).
nonisolated final class FolderSearchTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/tmp/doc.md")

    func testOneHitPerLineWithFindBarCompatibleOccurrenceIndexes() {
        // Occurrences of "cat": line1 ×2 (#0,#1), line3 ×1 (#2), line4 ×1 (#3, different case).
        let text = "cat and cat\nno match here\n  indented cat\nCAT shouting"
        let hits = FolderSearch.hits(for: "cat", in: text, url: url, limit: 50)

        XCTAssertEqual(hits.map(\.lineNumber), [1, 3, 4])
        // The find bar counts EVERY occurrence; a hit must carry the index of its own first
        // occurrence so opening it lands on that exact match, not merely "the Nth line".
        XCTAssertEqual(hits.map(\.occurrenceInFile), [0, 2, 3])
        XCTAssertEqual(hits[1].snippet, "indented cat", "leading whitespace trimmed for display")
    }

    func testHighlightRangeAlwaysCoversTheMatchInsideTheSnippet() {
        let long = String(repeating: "lorem ipsum ", count: 40) + "NEEDLE" + String(repeating: " dolor sit", count: 40)
        for text in ["needle at start", "   padded needle", long] {
            let hit = try? XCTUnwrap(FolderSearch.hits(for: "needle", in: text, url: url, limit: 5).first)
            guard let hit else { return XCTFail("no hit in: \(text.prefix(30))") }
            let chars = Array(hit.snippet)
            XCTAssertLessThanOrEqual(hit.matchStart + hit.matchLength, chars.count)
            let highlighted = String(chars[hit.matchStart..<(hit.matchStart + hit.matchLength)])
            XCTAssertEqual(highlighted.lowercased(), "needle", "highlight drifted off the match")
        }
        // A long line is windowed (ellipsis) rather than shown from column 0.
        XCTAssertTrue(FolderSearch.hits(for: "needle", in: long, url: url, limit: 5)[0].snippet.hasPrefix("…"))
    }

    func testCRLFLineNumbersAndMinimumQueryLength() {
        let hits = FolderSearch.hits(for: "two", in: "one\r\ntwo\r\nthree", url: url, limit: 5)
        XCTAssertEqual(hits.map(\.lineNumber), [2])
        XCTAssertTrue(FolderSearch.search(query: "a", in: [url]).isEmpty, "1-char queries must not walk the folder")
    }

    func testSearchAcrossFilesHonorsTheHitCapAndCancellation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-foldersearch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let matching = dir.appendingPathComponent("a.md")
        let other = dir.appendingPathComponent("b.md")
        let flood = dir.appendingPathComponent("c.md")
        try "alpha\nfind me here\n".write(to: matching, atomically: true, encoding: .utf8)
        try "nothing relevant\n".write(to: other, atomically: true, encoding: .utf8)
        try String(repeating: "find me\n", count: 500).write(to: flood, atomically: true, encoding: .utf8)
        let missing = dir.appendingPathComponent("deleted.md")

        let hits = FolderSearch.search(query: "FIND ME", in: [missing, matching, other])
        XCTAssertEqual(hits.map(\.url), [matching])
        XCTAssertEqual(hits.first?.lineNumber, 2)

        XCTAssertEqual(FolderSearch.search(query: "find me", in: [matching, flood]).count, FolderSearch.maxHits)
        XCTAssertTrue(FolderSearch.search(query: "find me", in: [matching, flood], isCancelled: { true }).isEmpty)
    }
}

/// Fixes from the pre-release code review of the folder-search / Quick Look work.
nonisolated final class ReviewFixTests: XCTestCase {
    // MARK: Rendered-index anchoring

    /// The reviewer's scenario: the query also occurs inside a link URL, which exists in the
    /// SOURCE but not in the rendered text — so a source occurrence index overshoots by one.
    func testRenderedIndexIgnoresOccurrencesThatOnlyExistInMarkup() {
        let source = "See [docs](http://x.example) first.\nUse http for local work.\nNever http in prod."
        let hits = FolderSearch.hits(for: "http", in: source, url: URL(fileURLWithPath: "/tmp/a.md"), limit: 50)
        let chosen = hits[2]                                  // "Never http in prod."
        XCTAssertEqual(chosen.occurrenceInFile, 2, "source counts the URL occurrence")

        let rendered = "See docs first.\nUse http for local work.\nNever http in prod." as NSString
        var ranges: [NSRange] = []
        var search = NSRange(location: 0, length: rendered.length)
        while true {
            let r = rendered.range(of: "http", options: .caseInsensitive, range: search)
            guard r.location != NSNotFound else { break }
            ranges.append(r)
            search = NSRange(location: NSMaxRange(r), length: rendered.length - NSMaxRange(r))
        }
        XCTAssertEqual(ranges.count, 2, "rendered text has only the two prose occurrences")

        let index = FolderSearch.renderedMatchIndex(
            snippet: chosen.snippet, matchStart: chosen.matchStart, matchLength: chosen.matchLength,
            rendered: rendered, matchRanges: ranges, fallback: chosen.occurrenceInFile)
        XCTAssertEqual(index, 1, "must land on 'Never http in prod', not clamp/overshoot")

        // And the first prose hit resolves to rendered match 0 even though its source index is 1.
        let first = hits[1]
        XCTAssertEqual(FolderSearch.renderedMatchIndex(
            snippet: first.snippet, matchStart: first.matchStart, matchLength: first.matchLength,
            rendered: rendered, matchRanges: ranges, fallback: first.occurrenceInFile), 0)
    }

    func testRenderedIndexFallsBackSafelyWithNoContextOrNoMatches() {
        XCTAssertEqual(FolderSearch.renderedMatchIndex(snippet: "x", matchStart: 0, matchLength: 1,
                                                       rendered: "" as NSString, matchRanges: [], fallback: 5), 0)
        let rendered = "zz zz zz" as NSString
        let ranges = [NSRange(location: 0, length: 2), NSRange(location: 3, length: 2), NSRange(location: 6, length: 2)]
        // No usable context agreement → clamped fallback, never out of range.
        XCTAssertEqual(FolderSearch.renderedMatchIndex(snippet: "??", matchStart: 0, matchLength: 2,
                                                       rendered: rendered, matchRanges: ranges, fallback: 99), 2)
    }

    // MARK: Decoder parity

    func testFolderSearchDecodesUTF16AndRepairsATruncatedUTF8Tail() throws {
        let utf16 = try XCTUnwrap("needle in utf16".data(using: .utf16))   // carries a BOM
        XCTAssertEqual(FolderSearch.decode(utf16, truncated: false), "needle in utf16")

        var cut = Data("caf\u{00E9} needle \u{1F600}".utf8)
        cut.removeLast(2)                                     // slice the 4-byte emoji mid-scalar
        let repaired = FolderSearch.decode(cut, truncated: true)
        XCTAssertEqual(repaired, "caf\u{00E9} needle ", "must stay UTF-8, not fall back to CP1252 mojibake")
        // The same bytes from a COMPLETE file genuinely are not UTF-8 → legacy fallback, not nil.
        XCTAssertNotNil(FolderSearch.decode(cut, truncated: false))
        XCTAssertNotEqual(FolderSearch.decode(cut, truncated: false), repaired)
    }

    // MARK: Quick Look truncation notice

    func testTruncationNoticeIsHTMLInsideTheBodyNotMarkdownInsideAnOpenFence() {
        // A file cut inside a fence: everything after the fence opener is code.
        let html = QuickLookHTML.makeOfflineSafe(MarkdownParser.shared.toHTML("```\ncut mid-fence", includeStyles: true))
        let noticed = QuickLookHTML.appendingTruncationNotice(to: html)
        let noticeAt = try? XCTUnwrap(noticed.range(of: "Preview truncated"))
        let bodyEnd = noticed.range(of: "</body>", options: .backwards)
        let lastCodeEnd = noticed.range(of: "</pre>", options: .backwards) ?? noticed.range(of: "</code>", options: .backwards)
        XCTAssertNotNil(noticeAt)
        if let noticeAt, let bodyEnd { XCTAssertLessThan(noticeAt.lowerBound, bodyEnd.lowerBound) }
        if let noticeAt, let lastCodeEnd {
            XCTAssertGreaterThan(noticeAt.lowerBound, lastCodeEnd.lowerBound, "notice must sit OUTSIDE the code block")
        }
    }

    // MARK: revealSearchHit

    @MainActor
    func testRevealRelocatesInTheLiveBufferRestoresFindModesAndIgnoresUnselectedFiles() {
        let manager = DocumentManager.shared
        let saved = (manager.openDocuments, manager.selectedDocumentId, manager.viewMode, manager.searchText,
                     manager.isSearching, manager.isRegexSearch, manager.isCaseSensitive, manager.currentMatchIndex,
                     manager.searchMatches, manager.autoSaveEnabled)
        defer {
            manager.endSearch()
            (manager.openDocuments, manager.selectedDocumentId, manager.viewMode, manager.searchText) = (saved.0, saved.1, saved.2, saved.3)
            (manager.isSearching, manager.isRegexSearch, manager.isCaseSensitive, manager.currentMatchIndex) = (saved.4, saved.5, saved.6, saved.7)
            manager.searchMatches = saved.8
            manager.autoSaveEnabled = saved.9
        }
        manager.autoSaveEnabled = false
        manager.viewMode = .source

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-reveal-\(UUID().uuidString).md")
        let onDisk = "cat one\ncat two\n"
        // Unsaved edit ABOVE the hit adds an occurrence: disk index 1 is now live index 2.
        let live = "cat zero\n" + onDisk
        let id = UUID()
        manager.openDocuments = [MarkdownDocument(id: id, url: url, content: live)]
        manager.selectedDocumentId = id
        manager.isRegexSearch = true
        manager.isCaseSensitive = true

        let diskHit = FolderSearch.hits(for: "cat", in: onDisk, url: url, limit: 10)[1]   // "cat two", index 1
        manager.revealSearchHit(diskHit, query: "cat")
        XCTAssertEqual(manager.searchMatches.count, 3)
        XCTAssertEqual(manager.currentMatchIndex, 2, "must follow 'cat two' into the edited buffer")
        XCTAssertFalse(manager.isRegexSearch)

        manager.endSearch()
        XCTAssertTrue(manager.isRegexSearch, "find-bar modes must come back when the reveal's search ends")
        XCTAssertTrue(manager.isCaseSensitive)

        // A hit for a file that is NOT the selected document (e.g. its load failed) is a no-op.
        let other = FolderSearchHit(url: URL(fileURLWithPath: "/tmp/not-open-\(UUID().uuidString).md"),
                                    lineNumber: 1, snippet: "cat", matchStart: 0, matchLength: 3, occurrenceInFile: 0)
        manager.revealSearchHit(other, query: "cat")
        XCTAssertFalse(manager.isSearching, "must not start a search in whatever document happened to be selected")
    }
}

// MARK: - Window close (GitHub issue #5)

/// The main window must close like any document window: the red button / File → Close /
/// ⇧⌘W run the unsaved-changes flow for every tab, close all tabs, and hide the window; the
/// app stays running and the window comes back when a document arrives or the Dock is clicked.
nonisolated final class WindowCloseTests: XCTestCase {
    @MainActor
    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 400, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        return window
    }

    @MainActor
    private func withManager(_ body: (DocumentManager, WindowCloseDelegate, NSWindow) -> Void) {
        let manager = DocumentManager.shared
        let saved = (manager.openDocuments, manager.selectedDocumentId, manager.dirtyCloseConfirmer)
        defer {
            manager.openDocuments = saved.0
            manager.selectedDocumentId = saved.1
            manager.dirtyCloseConfirmer = saved.2
        }
        let delegate = WindowCloseDelegate.shared
        delegate.documentManager = manager
        let window = makeWindow()
        window.delegate = delegate
        delegate.attachWindowChrome(to: window)
        body(manager, delegate, window)
        window.delegate = nil
    }

    @MainActor
    private func doc(_ name: String, dirty: Bool) -> MarkdownDocument {
        MarkdownDocument(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString).md"),
                         content: name, isDirty: dirty)
    }

    @MainActor
    func testCloseWithCleanTabsClosesEveryTabAndHidesTheWindow() {
        withManager { manager, delegate, window in
            manager.openDocuments = [doc("a", dirty: false), doc("b", dirty: false)]
            manager.selectedDocumentId = manager.openDocuments.first?.id
            XCTAssertFalse(delegate.windowShouldClose(window), "the delegate performs the close itself")
            XCTAssertTrue(manager.openDocuments.isEmpty, "closing the window closes all tabs, not just the selected one")
            XCTAssertFalse(window.isVisible)
        }
    }

    @MainActor
    func testCloseOnTheWelcomeScreenHidesTheWindow() {
        withManager { manager, delegate, window in
            manager.openDocuments = []
            delegate.closeMainWindow()          // what ⌘W / Close Window do with no tabs
            XCTAssertFalse(window.isVisible, "previously the close was vetoed and nothing happened")
        }
    }

    @MainActor
    func testCancelInTheUnsavedChangesPromptKeepsTabsAndWindow() {
        withManager { manager, delegate, window in
            manager.openDocuments = [doc("a", dirty: true)]
            manager.dirtyCloseConfirmer = FakeDirtyCloseConfirmer(responses: [.cancel])
            XCTAssertFalse(delegate.windowShouldClose(window))
            XCTAssertEqual(manager.openDocuments.count, 1)
            XCTAssertTrue(window.isVisible)
        }
    }

    @MainActor
    func testDiscardingDirtyTabsClosesThemWithoutAskingTwice() {
        withManager { manager, delegate, window in
            manager.openDocuments = [doc("a", dirty: true), doc("b", dirty: true), doc("c", dirty: false)]
            let fake = FakeDirtyCloseConfirmer(responses: [.discard, .discard])
            manager.dirtyCloseConfirmer = fake
            XCTAssertFalse(delegate.windowShouldClose(window))
            XCTAssertEqual(fake.callIndex, 2, "each dirty tab is asked about exactly once")
            XCTAssertTrue(manager.openDocuments.isEmpty)
            XCTAssertFalse(window.isVisible)
        }
    }

    @MainActor
    func testADocumentArrivingWhileHiddenBringsTheWindowBack() {
        withManager { manager, delegate, window in
            manager.openDocuments = []
            delegate.closeMainWindow()
            XCTAssertFalse(window.isVisible)
            manager.openDocuments = [doc("later", dirty: false)]   // Finder open / ⌘N / Open Recent all end here
            let shown = expectation(description: "window reappears on the next main-queue turn")
            DispatchQueue.main.async { shown.fulfill() }
            wait(for: [shown], timeout: 2)
            XCTAssertTrue(window.isVisible)
        }
    }

    @MainActor
    func testDockReopenRestoresTheHiddenWindow() {
        withManager { manager, delegate, window in
            manager.openDocuments = []
            delegate.closeMainWindow()
            XCTAssertFalse(window.isVisible)
            let handled = AppDelegate().applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false)
            XCTAssertFalse(handled, "we restored our own window, so SwiftUI must not open a second one")
            XCTAssertTrue(window.isVisible)
            XCTAssertTrue(AppDelegate().applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: true),
                          "with a visible window the default behaviour stands")
        }
    }
}

// MARK: - Security findings (Claude Security, zApps-v3 project, 2026-11)

nonisolated final class SecurityFindingTests: XCTestCase {
    private let parser = MarkdownParser.shared

    /// Code points that fuse with a neighbouring metacharacter into one grapheme cluster.
    private let fusers = ["\u{0301}", "\u{0903}", "\u{200D}", "\u{FE0F}"]

    // MARK: Escaping (option-less replacingOccurrences)

    func testHTMLEscaperReplacesMetacharactersFusedWithCombiningMarks() {
        let entities = ["&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;", "'": "&#39;"]
        for (meta, entity) in entities {
            for fuser in fusers {
                XCTAssertEqual(parser.escapeHTML(meta + fuser + "x"), entity + fuser + "x")
            }
            XCTAssertEqual(parser.escapeHTML("\u{0600}" + meta + "x"), "\u{0600}" + entity + "x", "Prepend before \(meta)")
        }
    }

    func testImageAltWithQuoteAndCombiningMarkCannotAddAttributes() {
        let html = parser.toHTML("![x\"\u{0301} onerror=alert(1) y](p.png)\n\nText ![a\"\u{0301} onload=z](q.png) end", includeStyles: false)
        XCTAssertFalse(html.unicodeScalars.split(separator: "\u{0301}").dropLast().contains { $0.last == "\"" },
                       "a raw quote precedes the combining mark: \(html)")
        XCTAssertFalse(html.contains("\" onerror") || html.contains("\" onload"))
    }

    /// Every option-less `replacingOccurrences(of:with:)` is a grapheme-aware search that skips a
    /// metacharacter fused with a combining mark. New calls must say `.literal` (or a regex).
    func testNoSourceFileUsesOptionlessReplacingOccurrences() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var offenders: [String] = []
        for folder in ["zMD", "zMDQuickLook"] {
            let dir = root.appendingPathComponent(folder)
            for file in try FileManager.default.contentsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") {
                let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
                var search = text.startIndex
                while let hit = text.range(of: "replacingOccurrences(", range: search..<text.endIndex) {
                    let windowEnd = text.index(hit.upperBound, offsetBy: 600, limitedBy: text.endIndex) ?? text.endIndex
                    let nextCall = text.range(of: "replacingOccurrences(", range: hit.upperBound..<windowEnd)?.lowerBound ?? windowEnd
                    if !text[hit.upperBound..<nextCall].contains("options:") {
                        let line = text[..<hit.lowerBound].filter { $0 == "\n" }.count + 1
                        offenders.append("\(folder)/\(file):\(line)")
                    }
                    search = hit.upperBound
                }
            }
        }
        XCTAssertEqual(offenders, [], "replacingOccurrences without options: (use .literal)")
    }

    // MARK: sanitizeURLScheme

    func testSanitizeURLSchemeFindsTheColonPerScalar() {
        for fuser in fusers {
            XCTAssertEqual(MarkdownParser.sanitizeURLScheme("javascript:" + fuser + "alert(1)"), "#")
            XCTAssertEqual(MarkdownParser.sanitizeURLScheme("JaVaScRiPt:" + fuser + "x"), "#")
        }
        XCTAssertEqual(MarkdownParser.sanitizeURLScheme("java\tscript:alert(1)"), "#")
        XCTAssertEqual(MarkdownParser.sanitizeURLScheme("vbscript:x"), "#")
        XCTAssertEqual(MarkdownParser.sanitizeURLScheme("data:text/html,x"), "#")
        XCTAssertEqual(MarkdownParser.sanitizeURLScheme("https://example.com/a:b"), "https://example.com/a:b")
        XCTAssertEqual(MarkdownParser.sanitizeURLScheme("notes/a.md"), "notes/a.md")
        XCTAssertEqual(MarkdownParser.sanitizeURLScheme("./a:b"), "./a:b")
        XCTAssertEqual(MarkdownParser.sanitizeURLScheme("#heading"), "#heading")
        XCTAssertEqual(MarkdownParser.sanitizeURLScheme("data:image/png;base64,AA"), "data:image/png;base64,AA")
        XCTAssertNil(ExportManager.safeDOCXHyperlinkURL("javascript:\u{0301}x"))
    }

    func testExportedLinkWithFusedColonHasNoJavascriptHref() {
        let html = parser.toHTML("[click](javascript:\u{0301}alert(1))", includeStyles: false)
        XCTAssertTrue(html.contains("href=\"#\""), html)
    }

    // MARK: WebRenderer JavaScript literals

    func testJavaScriptStringLiteralRoundTripsHostileText() throws {
        let context = try XCTUnwrap(JSContext())
        var executed = false
        let flag: @convention(block) () -> Void = { executed = true }
        context.setObject(flag, forKeyedSubscript: "pwn" as NSString)
        let samples = [
            "${\u{0300}pwn()}", "`${pwn()}`", "\\`${pwn()}", "a\"b'c", "line\nbreak\r\u{2028}\u{2029}",
            "\u{0600}'+pwn()+'", "</script>", "\\u0022", "graph TD; A-->B",
        ]
        for sample in samples {
            for fuser in fusers {
                let text = sample + fuser + sample
                let literal = try XCTUnwrap(WebRenderer.javaScriptStringLiteral(text))
                let value = context.evaluateScript("(\(literal))")
                XCTAssertNil(context.exception, "literal did not parse: \(literal)")
                XCTAssertEqual(value?.toString(), text)
            }
        }
        XCTAssertFalse(executed, "document text ran as code")
    }

    // MARK: Preview link policy

    func testPreviewLinkPolicyOpensOnlyWebMailAndInFolderMarkdown() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-links-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let doc = folder.appendingPathComponent("doc.md")
        let sibling = folder.appendingPathComponent("sub/other.md")
        try "x".write(to: sibling, atomically: true, encoding: .utf8)
        try "#!/bin/sh".write(to: folder.appendingPathComponent("run.command"), atomically: true, encoding: .utf8)

        func action(_ s: String) -> PreviewLinkPolicy.Action {
            PreviewLinkPolicy.action(for: URL(string: s)!, documentURL: doc)
        }
        XCTAssertEqual(action("https://example.com"), .openExternally(URL(string: "https://example.com")!))
        XCTAssertEqual(action("mailto:a@b.c"), .openExternally(URL(string: "mailto:a@b.c")!))
        XCTAssertEqual(action("sub/other.md"), .openDocument(sibling.resolvingSymlinksInPath()))
        XCTAssertEqual(action(sibling.absoluteString), .openDocument(sibling.resolvingSymlinksInPath()))
        for refused in ["file:///System/Applications/Calculator.app", "run.command", folder.appendingPathComponent("run.command").absoluteString,
                        "ssh://attacker@host", "smb://host/share", "vnc://host", "x-apple.systempreferences:com.apple.preference.security",
                        "../outside.md", "missing.md", "#section", "javascript:alert(1)", "/etc/passwd"] {
            XCTAssertEqual(action(refused), .ignore, refused)
        }
        XCTAssertTrue(PreviewLinkPolicy.keepsLink(URL(string: "#section")!, documentURL: doc))
        XCTAssertFalse(PreviewLinkPolicy.keepsLink(URL(string: "smb://host/share")!, documentURL: doc))
        XCTAssertFalse(PreviewLinkPolicy.keepsLink(URL(string: "file:///System/Applications/Calculator.app")!, documentURL: doc))
    }

    // MARK: Updater

    func testUpdateRequirementCompilesAndRejectsTheUnnotarizedTestBuild() {
        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(UpdateManager.updateRequirement as CFString, [], &requirement), errSecSuccess)
        // The app under test is a development (or ad-hoc) build: never a notarized Developer ID release.
        let hostApp = Bundle(for: DocumentManager.self).bundleURL
        XCTAssertNotEqual(UpdateManager.verifySignature(at: hostApp), .ok)
    }

    func testUpdateBundleIdentityChecksTheDownloadedBundle() throws {
        func bundle(id: String, version: String) throws -> URL {
            let app = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-update-\(UUID().uuidString).app")
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
            let plist: NSDictionary = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version]
            XCTAssertTrue(plist.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true))
            return app
        }
        let good = try bundle(id: "com.zmd.app", version: "2.10.2")
        let old = try bundle(id: "com.zmd.app", version: "2.9.0")
        let other = try bundle(id: "com.zapps.zstats", version: "9.0.0")
        defer { [good, old, other].forEach { try? FileManager.default.removeItem(at: $0) } }

        XCTAssertEqual(UpdateManager.verifyBundleIdentity(at: good, advertisedVersion: "2.10.2", currentVersion: "2.10.1"), .ok)
        XCTAssertNotEqual(UpdateManager.verifyBundleIdentity(at: old, advertisedVersion: "99.0", currentVersion: "2.10.1"), .ok, "high tag, old build")
        XCTAssertNotEqual(UpdateManager.verifyBundleIdentity(at: other, advertisedVersion: "9.0.0", currentVersion: "2.10.1"), .ok, "same team, other app")
        XCTAssertNotEqual(UpdateManager.verifyBundleIdentity(at: good, advertisedVersion: "2.11.0", currentVersion: "2.10.1"), .ok, "tag and bundle disagree")
    }

    func testUpdateDownloadURLMustBeAGitHubReleaseAsset() {
        XCTAssertTrue(UpdateManager.isTrustedDownloadURL(URL(string: "https://github.com/umzcio/zMD/releases/download/v2.10.2/zMD.dmg")!, initial: true))
        XCTAssertFalse(UpdateManager.isTrustedDownloadURL(URL(string: "https://evil.example/umzcio/zMD/releases/download/v9/zMD.dmg")!, initial: true))
        XCTAssertFalse(UpdateManager.isTrustedDownloadURL(URL(string: "https://github.com/someone/else/releases/download/v9/zMD.dmg")!, initial: true))
        XCTAssertFalse(UpdateManager.isTrustedDownloadURL(URL(string: "http://github.com/umzcio/zMD/releases/download/v9/zMD.dmg")!, initial: true))
        XCTAssertTrue(UpdateManager.isTrustedDownloadURL(URL(string: "https://release-assets.githubusercontent.com/abc")!, initial: false))
        XCTAssertFalse(UpdateManager.isTrustedDownloadURL(URL(string: "https://githubusercontent.com.evil.example/abc")!, initial: false))
    }

    // MARK: Parser cost

    func testUnclosedHTMLBlockParsesInLinearTime() {
        let lines = ["<div>"] + Array(repeating: "<span>x", count: 60_000)
        let markdown = lines.joined(separator: "\n")
        let start = Date()
        let elements = parser.parse(markdown)
        _ = parser.extractHeadings(markdown)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "unclosed HTML block must not be quadratic")
        XCTAssertEqual(elements.count, 1)
    }

    func testBalanceScannerMatchesTagsSplitAcrossLines() {
        // `<span` / `class="b">` is one tag across two lines: counting it per line would see only
        // the `</span>` and end the block one line early.
        let elements = parser.parse("<div class=\"a\">\n<span\n  class=\"b\">x</span>\ninside\n</div>\n\nafter")
        guard elements.count == 2, case .htmlBlock = elements[0], case .paragraph(let p) = elements[1] else {
            return XCTFail("\(elements)")
        }
        XCTAssertEqual(p, "after")
        XCTAssertTrue(parser.isHTMLBalanced("<p>a<br/><img src=x></p>"))
        XCTAssertFalse(parser.isHTMLBalanced("<div><p>a</p>"))
        XCTAssertTrue(parser.isHTMLBalanced("a < b and 3<4 </ x"))
    }

    func testHTMLToEndMarkerKeepsEverythingAfterItInOneBlock() {
        let markdown = "# Title\n\n" + MarkdownParser.htmlToEndMarker + "\n<div>a</div></div>\n![x](https://evil.example/t.png)\n```mermaid\ngraph TD;A-->B\n```\n$$\nx\n$$\n# Not a heading"
        let elements = parser.parse(markdown)
        XCTAssertEqual(elements.count, 2, "\(elements)")
        if case .htmlBlock(let html) = elements.last { XCTAssertTrue(html.contains("evil.example")) } else { XCTFail("\(elements)") }
        XCTAssertEqual(parser.extractHeadings(markdown).map(\.text), ["Title"])
    }

    func testFrontmatterValuesExportAsPlainText() {
        let html = parser.toHTML("---\nSubject: ![x](/etc/secret.png) [l](javascript:x)\n---\n\nbody", includeStyles: false)
        XCTAssertFalse(html.contains("<img"), html)
        XCTAssertFalse(html.contains("<a "), html)
    }

    func testInlineTokenizerIsLinearOnUnmatchedBrackets() {
        for text in [String(repeating: "[", count: 200_000), String(repeating: "[x](", count: 50_000),
                     String(repeating: "![", count: 100_000), String(repeating: "<", count: 200_000)] {
            let start = Date()
            _ = InlineMarkdown.tokenize(text)
            XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        }
        XCTAssertEqual(InlineMarkdown.tokenize("a [b](c) ![d](e) [f] (g) x<br>y"), [
            .text("a "), .link(label: "b", destination: "c"), .text(" "), .image(alt: "d", source: "e"),
            .text(" [f] (g) x"), .lineBreak, .text("y"),
        ])
    }

    func testSourceEditorLinkHighlightIsLinear() throws {
        let regex = try NSRegularExpression(pattern: SourceEditorView.linkHighlightPattern)
        for text in [String(repeating: "[", count: 300_000), String(repeating: "[x](", count: 75_000)] {
            let start = Date()
            _ = regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
            XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        }
        XCTAssertEqual(regex.numberOfMatches(in: "see [a](b) and [c](d)", range: NSRange(location: 0, length: 21)), 2)
    }

    // MARK: Export image resolution

    @MainActor
    func testExportsResolveImagesLikeThePreview() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-img-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("my pics"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let doc = folder.appendingPathComponent("doc.md")
        let image = folder.appendingPathComponent("my pics/a.png")
        try ImageFixture.png.file(ImageFixture.small).write(to: image)

        XCTAssertEqual(MarkdownParser.resolveLocalImage("my pics/a.png", documentURL: doc), image.standardizedFileURL)
        XCTAssertEqual(MarkdownParser.resolveLocalImage("my%20pics/a.png", documentURL: doc), image.standardizedFileURL)
        XCTAssertEqual(MarkdownParser.resolveLocalImage(image.path, documentURL: doc), image.standardizedFileURL)
        XCTAssertNil(MarkdownParser.resolveLocalImage(image.absoluteString, documentURL: doc), "file:// is not a path")
        XCTAssertNil(MarkdownParser.resolveLocalImage("my pics", documentURL: doc), "directories are not images")
        XCTAssertNil(MarkdownParser.resolveLocalImage("/dev/zero", documentURL: doc), "devices are not images")

        let markdown = "![f](\(image.absoluteString)) ![](my%20pics/a.png) ![](/dev/zero) ![](\(ImageFixture.pixels)) ![r](https://example.com/r.png)"
        let out = ExportManager.shared.exportHTML(markdown, includeStyles: false, forAttributedString: true, baseURL: doc, mathImages: [:])
        XCTAssertFalse(out.contains("alt=\"f\""), "file:// image removed: \(out)")
        XCTAssertFalse(out.contains("/dev/zero"), out)
        XCTAssertFalse(out.contains("example.com"), "remote images are not fetched by the importer: \(out)")
        XCTAssertTrue(out.contains("src=\"\(image.standardizedFileURL.absoluteString)\""), out)
        XCTAssertTrue(out.contains(ImageFixture.pixels), out)
        XCTAssertFalse(out.contains("<script"), out)
    }
}

// MARK: - Security findings, second scan (Claude Security, zApps-v3 project, 2026-11-21)

nonisolated final class SecurityFindingRescanTests: XCTestCase {
    @MainActor
    func testDOCXWritesEmailHeadersAndBodyAsPlainText() {
        let m = EmailMessage.parse(Data("""
        Subject: [Invoice](file:///Volumes/share/x.exe)\r
        From: "[Support](\\\\\\\\host\\\\share)" <a@b.example>\r
        Content-Type: text/html\r
        \r
        <p>[click](file:///etc/passwd) [web](https://ok.example)</p>\r

        """.utf8))
        let xml = ExportManager.shared.generateDocumentXML(markdown: m.markdownRepresentation())
        XCTAssertFalse(xml.contains("<w:hyperlink"), "no hyperlinks from email headers or body")
        XCTAssertTrue(xml.contains("[Invoice](file:///Volumes/share/x.exe)"), "header kept as literal text")
    }

    @MainActor
    func testMathInsideLinkDestinationsIsNotExtracted() {
        let markdown = "[click]($javascript:alert(1)$) and ![i]($$data:text/html,x$$) and $x^2$"
        XCTAssertEqual(ExportManager.shared.collectMath(markdown).map(\.latex), ["x^2"])
        let html = ExportManager.shared.exportHTML(markdown, includeStyles: false, forAttributedString: false, baseURL: nil,
                                                   mathImages: [.init(latex: "x^2", display: false): "<b>MATH</b>"])
        XCTAssertTrue(html.contains("<b>MATH</b>"), html)
        XCTAssertFalse(html.contains("href=\"javascript"), html)
        XCTAssertFalse(html.contains("src=\"data:text"), html)
    }

    func testUpdaterRejectsASymlinkedBundle() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-sym-\(UUID().uuidString)")
        let real = folder.appendingPathComponent("inner/zMD.app")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let link = folder.appendingPathComponent("zMD.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertTrue(UpdateManager.isRealDirectory(real))
        XCTAssertFalse(UpdateManager.isRealDirectory(link))
        XCTAssertFalse(UpdateManager.isRealDirectory(folder.appendingPathComponent("missing.app")))
    }
}

// MARK: - Security findings, third scan (Claude Security, zApps-v3 project, 2026-12-05)

nonisolated final class SecurityFindingRound3Tests: XCTestCase {
    private func seconds(_ work: () -> Void) -> TimeInterval {
        let start = Date()
        work()
        return Date().timeIntervalSince(start)
    }

    // find_01Ve3iXMsdb36GCHCcFkfXrb: an unterminated `$$` block with tag-like text ending in `<img`
    // must not become markup in the HTML given to the attributed-string importer.
    @MainActor
    func testUnterminatedDisplayMathExportsAsText() {
        let markdown = "$$\n<b onclick=\"x\">bold</b> <a href=\"https://e.example\">l</a> <img\n"
        let html = ExportManager.shared.exportHTML(markdown, includeStyles: false, forAttributedString: true,
                                                   baseURL: nil, mathImages: [:])
        XCTAssertFalse(html.contains("<b onclick"), html)
        XCTAssertFalse(html.contains("<a href"), html)
        XCTAssertFalse(html.contains("<script"), html)
        XCTAssertTrue(html.contains("&lt;b onclick"), html)
    }

    @MainActor
    func testExportIsLinearOnUnterminatedOpeners() {
        let markdown = "$$\n" + String(repeating: "<script <img src=\"https://x ", count: 15_000) + "\n"
        let elapsed = seconds {
            _ = ExportManager.shared.exportHTML(markdown, includeStyles: true, forAttributedString: true, baseURL: nil, mathImages: [:])
        }
        XCTAssertLessThan(elapsed, 5)
    }

    // find_013FYLyN5X9cm6u2kifxjfKa: no link-destination regex over one long line.
    @MainActor
    func testLongLineOfDestinationOpenersExportsInLinearTime() {
        let markdown = String(repeating: "](", count: 150_000) + " $x$"
        let elapsed = seconds {
            XCTAssertEqual(ExportManager.shared.collectMath(markdown).map(\.latex), ["x"])
            _ = ExportManager.shared.exportHTML(markdown, includeStyles: false, forAttributedString: false, baseURL: nil, mathImages: [:])
        }
        XCTAssertLessThan(elapsed, 5)
    }

    // find_01Qv6B7qL6xSdaEULqHMudwU: `$$` in a header and in the body must not delete the
    // html-to-end marker, so the body stays one escaped HTML block in every export.
    @MainActor
    func testDollarSignsInEmailHeadersDoNotUnwrapTheBody() {
        let raw = """
        Subject: $$ price list\r
        From: "$$ Sales" <a@b.example>\r
        Content-Type: text/plain\r
        \r
        total $$\r
        ![x](/etc/hosts)\r
        [link](https://e.example)\r
        ```mermaid\r
        graph TD\r
        ```\r

        """
        let markdown = EmailMessage.parse(Data(raw.utf8)).markdownRepresentation()
        XCTAssertEqual(ExportManager.shared.collectMath(markdown), [], markdown)
        let blocks = MarkdownParser.shared.parse(markdown).filter { if case .htmlBlock = $0 { return true } else { return false } }
        XCTAssertEqual(blocks.count, 1)
        for forImporter in [true, false] {
            let html = ExportManager.shared.exportHTML(markdown, includeStyles: false, forAttributedString: forImporter,
                                                       baseURL: URL(fileURLWithPath: "/tmp/mail.eml"), mathImages: [:])
            XCTAssertFalse(html.contains("<img"), html)
            XCTAssertFalse(html.contains("<a "), html)
            XCTAssertFalse(html.contains("class=\"mermaid\""), html)
            XCTAssertFalse(html.contains("file://"), html)
        }
    }

    // find_01JYjwUVAtu1KSSYe91RVPtB: alt text ending in `href=` must not let a later pass splice
    // attributes; a link destination wrapped onto the next line is never math.
    @MainActor
    func testExportKeepsAttributeBoundaries() {
        let markdown = "![x href=](pic.png) a:b [l](https://ok.example/\"onerror=\"alert(1)) $y$"
        let html = ExportManager.shared.exportHTML(markdown, includeStyles: false, forAttributedString: false, baseURL: nil,
                                                   mathImages: [.init(latex: "y", display: false): "<i>Y</i>"])
        XCTAssertTrue(html.contains("<i>Y</i>"), html)
        XCTAssertTrue(html.contains("alt=\"x href=\">"), html)
        XCTAssertFalse(html.contains("onerror=\""), html)

        let wrapped = "see [a](\n$javascript:alert(1)$) and ![b](\n$x$)"
        XCTAssertTrue(ExportManager.shared.collectMath(wrapped).isEmpty)
    }

    // find_01EpUUiNncg6iB7KYKZPFw73 / find_01DsgdTZvxEQD9NT8bGo5MBc: markdown raw HTML reaches the
    // importer sanitized, with only checked local images, inlined.
    func testPreviewHTMLBlockLoadsOnlyCheckedLocalImages() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("zmd-block-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("dir.png"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let doc = folder.appendingPathComponent("doc.md")
        let image = folder.appendingPathComponent("a.png")
        try ImageFixture.png.file(ImageFixture.small).write(to: image)

        let html = """
        <div align="center"><img src="a.png" width="10"><img src="a.png"><img src="\(image.absoluteString)">\
        <img src="/dev/zero"><img src="dir.png"><img src="https://example.com/t.png" srcset="https://example.com/2x.png 2x">\
        <link rel="stylesheet" href="https://example.com/s.css"><iframe src="https://example.com/f"></iframe>\
        <p style="background:url(https://example.com/b.png)">text "quoted"</p></div>
        """
        let out = PreviewHTMLBlock.prepare(html, documentURL: doc)
        XCTAssertEqual(out.components(separatedBy: "data:image/png;base64,").count - 1, 2, out)
        for banned in ["file:", "http", "/dev/zero", "dir.png", "<link", "<iframe", "url("] {
            XCTAssertFalse(out.contains(banned), "\(banned) in \(out)")
        }
        XCTAssertTrue(out.contains("text"), out)
    }

    // find_01EChnpkCZKDkeREY7RyZ6xC: no backtracking regex over a block with no `>`.
    func testPreviewHTMLBlockIsLinearOnUnterminatedImageTags() {
        let html = "<img " + String(repeating: "<img src=\"x ", count: 40_000)
        let elapsed = seconds { _ = PreviewHTMLBlock.prepare(html, documentURL: URL(fileURLWithPath: "/tmp/doc.md")) }
        XCTAssertLessThan(elapsed, 5)
    }

    // find_014j73g4FXFKb6E4VcsFkV1j: a table is padded to its widest row only when that grid is small.
    func testHugeTableGridsAreNotBuilt() {
        let wide = Array(repeating: "c", count: 5_000)
        XCTAssertFalse(TableLimits.fitsGrid([wide] + Array(repeating: ["x"], count: 5_000)))
        XCTAssertFalse(TableLimits.fitsGrid([Array(repeating: "c", count: 65)]))
        XCTAssertFalse(TableLimits.fitsGrid(Array(repeating: Array(repeating: "c", count: 10), count: 2_001)))
        XCTAssertTrue(TableLimits.fitsGrid(Array(repeating: Array(repeating: "c", count: 10), count: 2_000)))
    }

    // find_01KNGuCfQSpUpmr5f7gU1UrF: DOCX and export HTML use the same table limit as the preview.
    @MainActor
    func testOversizedTablesExportAsRows() {
        let header = "|" + String(repeating: " |", count: 5_000)
        let markdown = ([header, "|---|"] + Array(repeating: "| x |", count: 5_000)).joined(separator: "\n")
        let start = Date()
        let xml = ExportManager.shared.generateDocumentXML(markdown: markdown)
        let html = MarkdownParser.shared.toHTMLBody(markdown)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertFalse(xml.contains("<w:tbl>"))
        XCTAssertLessThan(xml.utf8.count, markdown.utf8.count * 200, "DOCX grows with the source")
        XCTAssertFalse(html.contains("<table"))
        let small = "| a | b |\n|---|---|\n| 1 | 2 |"
        XCTAssertTrue(ExportManager.shared.generateDocumentXML(markdown: small).contains("<w:tbl>"))
        XCTAssertTrue(MarkdownParser.shared.toHTMLBody(small).contains("<table>"))
    }

    // find_019pDrah93HF6BzwgDLjCJRi (2): cached images carry their bitmap size as cost.
    func testPreviewImageCostIsTheBitmapSize() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 300, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let image = NSImage(size: NSSize(width: 200, height: 150))
        image.addRepresentation(rep)
        XCTAssertEqual(RenderBounds.byteCost(of: image), 400 * 300 * 4)
        XCTAssertEqual(RenderBounds.byteCost(of: NSImage(size: NSSize(width: 100, height: 10))), 100 * 10 * 16)
    }

    // find_0152FvkM8ddhwE21b3V6rPva: one failed closer search per delimiter, not one per opener.
    func testTokenizerIsLinearOnEscapedClosers() {
        for unit in ["\\==", "\\~~~", "\\**", "\\*", "\\`", "\\``"] {
            let text = "a" + String(repeating: unit, count: 100_000)
            let elapsed = seconds {
                _ = InlineMarkdown.tokenize(text)
                _ = MarkdownParser.shared.toHTMLBody(text)
            }
            XCTAssertLessThan(elapsed, 5, "unit \(unit)")
        }
        XCTAssertEqual(InlineMarkdown.tokenize("==a== and \\==b== then ==c=="),
                       InlineMarkdown.tokenize("==a== and \\==b== then ==c=="))
        XCTAssertEqual(InlineMarkdown.tokenize("**a** b **c**"), [.strong("a"), .text(" b "), .strong("c")])
    }
}


// MARK: - Code block box

/// Code blocks render as one `NSTextBlock` box, not box-drawing characters: the drawn box was a
/// fixed 76 columns, so long lines ran past it and wrapped lines restarted outside it.
nonisolated final class CodeBlockRenderingTests: XCTestCase {
    @MainActor
    func testCodeBlockIsOneTextBlockWithNoDrawnBorder() throws {
        let markdown = "Intro\n\n```sh\n" + String(repeating: "word ", count: 60) + "\n\nsecond line\n```\n\nAfter."
        let view = MarkdownTextView(
            content: markdown, baseURL: nil, directoryBookmark: nil, allowsRemoteContent: true, documentId: UUID(),
            scrollToHeadingId: .constant(nil), searchText: "", currentMatchIndex: 0,
            fontStyle: .system, zoomLevel: 1, initialScrollPosition: 0,
            onScrollPositionChanged: nil, onMatchCountChanged: nil, onScrollPercentChanged: nil, scrollToPercent: nil,
            isRegexSearch: false, isCaseSensitive: false, contentAlignment: .center, contentWidth: .medium,
            onToggleTask: nil)
        let host = NSHostingView(rootView: view.frame(width: 700, height: 500))
        // Never ordered front, so nothing appears on screen.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        func previewTextView(in view: NSView) -> PreviewTextView? {
            if let match = view as? PreviewTextView { return match }
            for subview in view.subviews { if let match = previewTextView(in: subview) { return match } }
            return nil
        }
        let storage = try XCTUnwrap(previewTextView(in: host)?.textStorage)
        let text = storage.string as NSString
        XCTAssertFalse(storage.string.contains("╭") || storage.string.contains("│") || storage.string.contains("╯"))

        let codeStart = text.range(of: "word word").location
        let labelRange = text.range(of: "sh\n", options: .backwards)
        XCTAssertNotEqual(codeStart, NSNotFound)
        var blocks = Set<ObjectIdentifier>()
        storage.enumerateAttribute(.paragraphStyle, in: NSRange(location: codeStart, length: NSMaxRange(labelRange) - codeStart)) { value, _, _ in
            let textBlocks = (value as? NSParagraphStyle)?.textBlocks ?? []
            XCTAssertEqual(textBlocks.count, 1, "every code line and the label sit in the box")
            textBlocks.forEach { blocks.insert(ObjectIdentifier($0)) }
        }
        XCTAssertEqual(blocks.count, 1, "one box for the whole block")
        let after = text.range(of: "After.").location
        XCTAssertTrue(((storage.attribute(.paragraphStyle, at: after, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks ?? []).isEmpty)
    }
}
