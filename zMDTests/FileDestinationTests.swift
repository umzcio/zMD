import AppKit
import XCTest
@testable import zMD

/// Regression tests for the December 2026 Claude Security scan (findings of 2026-12-20) where the
/// app wrote through a symbolic link: exports (find_016N1uzKtAXsNMg3pog4ej1U), Save As, Duplicate
/// and saves (find_013wVRcH3zvdkvZoMQF8XpbZ). Dialogs are answered in code; none is shown.
nonisolated final class FileDestinationTests: XCTestCase {
    private enum Kind { case missing, file, link, folder, other }

    private static func kind(_ url: URL) -> Kind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFLNK: return .link
        case S_IFDIR: return .folder
        default: return .other
        }
    }

    private static func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    private static func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    private static func link(_ url: URL, to target: URL) throws {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
    }

    /// Answers every dialog and save panel of one test, and puts back what the test changed.
    @MainActor
    private final class Desk {
        let manager = DocumentManager.shared
        private let alerts = AlertManager.shared
        /// The text of every alert so far.
        private(set) var shown: [String] = []
        /// Names the button to press in an alert (nil: the last one).
        var press: (NSAlert) -> String? = { _ in nil }
        /// The file to choose in a save panel. By default, whatever the panel suggests in `folder`.
        var choose: ((NSSavePanel) -> URL?)?
        let folder: URL
        private let restore: () -> Void

        init(folder: URL) {
            self.folder = folder
            let manager = manager, alerts = alerts
            let saved = (manager.openDocuments, manager.selectedDocumentId, manager.autoSaveEnabled, manager.recentFileURLs,
                         UserDefaults.standard.object(forKey: DefaultsKeys.recentFiles), alerts.runModal, alerts.runSavePanel,
                         manager.ignoreAllFileChanges)
            restore = {
                for document in manager.openDocuments { manager.closeDocumentWithoutPrompt(id: document.id) }
                (manager.openDocuments, manager.selectedDocumentId, manager.autoSaveEnabled, manager.recentFileURLs) = (saved.0, saved.1, saved.2, saved.3)
                UserDefaults.standard.set(saved.4, forKey: DefaultsKeys.recentFiles)
                (alerts.runModal, alerts.runSavePanel) = (saved.5, saved.6)
                manager.ignoreAllFileChanges = saved.7
            }
            manager.openDocuments = []
            manager.autoSaveEnabled = false
            alerts.runModal = { [weak self] alert in
                self?.shown.append(alert.messageText + "\n" + alert.informativeText)
                let index = self?.press(alert).flatMap { title in alert.buttons.firstIndex { $0.title == title } } ?? alert.buttons.count - 1
                return NSApplication.ModalResponse(NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
            }
            alerts.runSavePanel = { [weak self] panel, completion in
                guard let self else { return completion(nil) }
                if let choose = self.choose { return completion(choose(panel)) }
                completion(folder.appendingPathComponent(panel.nameFieldStringValue))
            }
        }

        func close() { restore() }

        /// Opens a file the way the app does and returns its document id.
        func open(_ url: URL) throws -> UUID {
            manager.loadDocument(from: url)
            return try XCTUnwrap(manager.openDocuments.first { $0.url == url }).id
        }
        func document(_ id: UUID) -> MarkdownDocument? { manager.openDocuments.first { $0.id == id } }
    }

    @MainActor
    private func desk(in folder: URL) -> Desk {
        let desk = Desk(folder: folder)
        addTeardownBlock { @MainActor in desk.close() }
        return desk
    }

    // MARK: - The writer itself

    /// Choosing and writing are separate moments. Whatever is swapped in between, the bytes only
    /// ever land under the chosen name in the chosen folder.
    func testSwappingTheItemOrItsFolderAfterTheChoiceCannotRedirectTheWrite() throws {
        let root = try makeTemporaryFolder()
        let folder = root.appendingPathComponent("chosen"), other = root.appendingPathComponent("other")
        for dir in [folder, other] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
        let chosen = folder.appendingPathComponent("out.txt"), victim = other.appendingPathComponent("out.txt")
        try Self.write("precious", to: victim)

        // The item: also while the new file is being written, the last moment before it is placed.
        for destination in [try FileDestination(entry: chosen), try FileDestination(following: chosen)] {
            try? FileManager.default.removeItem(at: chosen)
            try destination.replace { temporary in
                try Self.write("new", to: temporary)
                try Self.link(chosen, to: victim)
            }
            XCTAssertEqual(Self.kind(chosen), .file)
            XCTAssertEqual(Self.text(chosen), "new")
            XCTAssertEqual(Self.text(victim), "precious")
        }

        // The folder: refused, and nothing is written behind the link.
        let destination = try FileDestination(entry: chosen)
        let moved = root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: folder, to: moved)
        try Self.link(folder, to: other)
        XCTAssertThrowsError(try destination.replace { try Self.write("new", to: $0) })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), ["out.txt"])
        XCTAssertEqual(Self.text(victim), "precious")

        // Swapped while the new file is being written: the original folder gets it, or nobody does.
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: moved, to: folder)
        try? destination.replace { temporary in
            try Self.write("newer", to: temporary)
            try FileManager.default.moveItem(at: folder, to: moved)
            try Self.link(folder, to: other)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), ["out.txt"])
        XCTAssertEqual(Self.text(victim), "precious")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: moved.path), ["out.txt"], "nothing left behind")
    }

    /// A failed write leaves the old file as it was, and something that is not a file is not placed.
    func testAFailedWriteChangesNothing() throws {
        let folder = try makeTemporaryFolder()
        let chosen = folder.appendingPathComponent("out.txt")
        try Self.write("old", to: chosen)
        let destination = try FileDestination(entry: chosen)
        XCTAssertThrowsError(try destination.replace { temporary in
            try Self.write("half", to: temporary)
            throw POSIXError(.ENOSPC)
        })
        XCTAssertThrowsError(try destination.replace { _ in }, "nothing was written")
        XCTAssertThrowsError(try destination.replace { try Self.link($0, to: chosen) }, "not a regular file")
        XCTAssertEqual(Self.text(chosen), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["out.txt"])
        XCTAssertThrowsError(try FileDestination(entry: folder.appendingPathComponent("missing/out.txt")))
    }

    // MARK: - Exports (find_016N1uzKtAXsNMg3pog4ej1U)

    @MainActor
    private static let exports: [(name: String, magic: String, run: () -> Void)] = {
        let content = "# Title\n\nBody text.\n"
        let manager = ExportManager.shared
        return [
            ("notes.pdf", "%PDF", { manager.exportToPDF(content: content, fileName: "notes.md") }),
            ("notes.html", "<!DOCTYPE", { manager.exportToHTML(content: content, fileName: "notes.md") }),
            ("notes.rtf", "{\\rtf", { manager.exportToWord(content: content, fileName: "notes.md") }),
            ("notes.docx", "PK", { manager.exportToDOCX(content: content, fileName: "notes.md") }),
        ]
    }()

    @MainActor
    func testExportsReplaceALinkInsteadOfWritingThroughIt() throws {
        for export in Self.exports {
            for target in ["a file", "nothing", "a folder"] {
                let folder = try makeTemporaryFolder(), elsewhere = try makeTemporaryFolder()
                let desk = desk(in: folder)
                let victim = elsewhere.appendingPathComponent("victim")
                switch target {
                case "a file": try Self.write("precious", to: victim)
                case "a folder": try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: false)
                default: break
                }
                let chosen = folder.appendingPathComponent(export.name)
                try Self.link(chosen, to: victim)
                export.run()
                waitOnMain(20) { Self.kind(chosen) == .file || !desk.shown.isEmpty || (target == "nothing" && Self.kind(victim) != .missing) }
                let label = "\(export.name), a link to \(target)"
                XCTAssertEqual(desk.shown, [], label)
                XCTAssertEqual(Self.kind(chosen), .file, label)
                XCTAssertTrue(try Data(contentsOf: chosen).starts(with: Data(export.magic.utf8)), label)
                switch target {
                case "a file": XCTAssertEqual(Self.text(victim), "precious", label)
                case "a folder": XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: victim.path), [], label)
                default: XCTAssertEqual(Self.kind(victim), .missing, label)
                }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [export.name], "nothing left behind: \(label)")
                desk.close()
            }
        }
    }

    @MainActor
    func testExportsReplaceAFileAndLeaveAFolderAlone() throws {
        for export in Self.exports {
            let folder = try makeTemporaryFolder()
            let desk = desk(in: folder)
            let chosen = folder.appendingPathComponent(export.name)
            try Self.write(String(repeating: "old ", count: 200_000), to: chosen)
            chmod(chosen.path, 0o600)
            var before = stat(), after = stat()
            stat(chosen.path, &before)
            export.run()
            waitOnMain(20) { !desk.shown.isEmpty || (try? Data(contentsOf: chosen))?.starts(with: Data(export.magic.utf8)) == true }
            stat(chosen.path, &after)
            XCTAssertEqual(desk.shown, [])
            XCTAssertFalse(try Data(contentsOf: chosen).suffix(100).starts(with: Data("old ".utf8)), "no tail of the old file: \(export.name)")
            XCTAssertNotEqual(before.st_ino, after.st_ino, "written elsewhere, then put in place: \(export.name)")
            XCTAssertEqual(after.st_mode & 0o777, 0o600, "permissions are kept: \(export.name)")

            // A folder with that name is an error, not something to remove.
            try FileManager.default.removeItem(at: chosen)
            try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: false)
            try Self.write("inside", to: chosen.appendingPathComponent("file"))
            export.run()
            waitOnMain(20) { !desk.shown.isEmpty }
            XCTAssertEqual(desk.shown.count, 1, export.name)
            XCTAssertEqual(Self.text(chosen.appendingPathComponent("file")), "inside", export.name)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [export.name], "nothing left behind: \(export.name)")
            desk.close()
        }
    }

    // MARK: - Save As and Duplicate (find_013wVRcH3zvdkvZoMQF8XpbZ)

    @MainActor
    func testDuplicateReplacesALinkAtTheSuggestedName() throws {
        let email = "From: a@example.com\r\nSubject: s\r\n\r\nhello\r\n"
        for (name, copyName, bytes) in [("notes.md", "notes copy.md", "attacker text\n"), ("mail.eml", "mail copy.eml", email)] {
            for dangling in [false, true] {
                let folder = try makeTemporaryFolder(), elsewhere = try makeTemporaryFolder()
                let desk = desk(in: folder)
                let original = folder.appendingPathComponent(name), copy = folder.appendingPathComponent(copyName)
                let victim = elsewhere.appendingPathComponent("victim")
                try Self.write(bytes, to: original)
                if !dangling { try Self.write("precious", to: victim) }
                try Self.link(copy, to: victim)
                let id = try desk.open(original)
                desk.manager.duplicateDocument(document: try XCTUnwrap(desk.document(id)))
                let label = "\(copyName), \(dangling ? "dangling" : "live") link"
                XCTAssertEqual(Self.text(victim), dangling ? nil : "precious", label)
                XCTAssertEqual(Self.kind(copy), .file, label)
                XCTAssertEqual(Self.text(copy), bytes, label)
                XCTAssertEqual(Self.text(original), bytes, label)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), [copyName, name].sorted(), label)
                desk.close()
            }
        }
    }

    /// The document itself may be a link. The copy is a file with its bytes, not a second link.
    @MainActor
    func testDuplicatingAnEmailCopiesTheFileItWasReadFrom() throws {
        let folder = try makeTemporaryFolder()
        let desk = desk(in: folder)
        let bytes = "Subject: s\r\n\r\nhello\r\n"
        let real = folder.appendingPathComponent("real.eml"), opened = folder.appendingPathComponent("mail.eml")
        let copy = folder.appendingPathComponent("mail copy.eml")
        try Self.write(bytes, to: real)
        try Self.link(opened, to: real)
        var id = try desk.open(opened)
        desk.manager.duplicateDocument(document: try XCTUnwrap(desk.document(id)))
        XCTAssertEqual(Self.kind(copy), .file)
        XCTAssertEqual(Self.text(copy), bytes)

        // Onto itself: the message used to be removed before it was copied.
        try Self.write(bytes, to: folder.appendingPathComponent("same.eml"))
        id = try desk.open(folder.appendingPathComponent("same.eml"))
        desk.choose = { _ in folder.appendingPathComponent("same.eml") }
        desk.manager.duplicateDocument(document: try XCTUnwrap(desk.document(id)))
        XCTAssertEqual(Self.text(folder.appendingPathComponent("same.eml")), bytes)

        // The path now leads to another file: its bytes must not end up in the copy.
        let secret = try makeTemporaryFolder().appendingPathComponent("secret")
        try Self.write("secret", to: secret)
        try Self.link(folder.appendingPathComponent("same.eml"), to: secret)
        desk.choose = { _ in folder.appendingPathComponent("leak.eml") }
        desk.manager.duplicateDocument(document: try XCTUnwrap(desk.document(id)))
        waitOnMain(5) { !desk.shown.isEmpty }
        XCTAssertEqual(Self.kind(folder.appendingPathComponent("leak.eml")), .missing)
        XCTAssertTrue(desk.shown.last?.contains(realPath(secret)) == true, "\(desk.shown)")
    }

    @MainActor
    func testFirstSaveOfAnUntitledDocumentReplacesALink() throws {
        let folder = try makeTemporaryFolder(), elsewhere = try makeTemporaryFolder()
        let desk = desk(in: folder)
        let victim = elsewhere.appendingPathComponent("victim"), chosen = folder.appendingPathComponent("Untitled.md")
        try Self.write("precious", to: victim)
        try Self.link(chosen, to: victim)
        desk.manager.createNewFile()
        let id = try XCTUnwrap(desk.manager.selectedDocumentId)
        desk.manager.updateContent(for: id, newContent: "new text")
        desk.manager.saveDocument(id: id)
        XCTAssertEqual(Self.text(victim), "precious")
        XCTAssertEqual(Self.kind(chosen), .file)
        XCTAssertEqual(Self.text(chosen), "new text")

        // From now on it saves there without asking.
        desk.choose = { _ in XCTFail("asked again"); return nil }
        desk.manager.updateContent(for: id, newContent: "newer text")
        desk.manager.saveDocument(id: id)
        XCTAssertEqual(Self.text(chosen), "newer text")
        XCTAssertEqual(desk.document(id)?.isDirty, false)
        XCTAssertEqual(desk.shown, [])
    }

    // MARK: - Saves of an open document

    /// Where a document's path can be made to lead somewhere else after it was opened.
    private static let redirections: [(name: String, apply: @Sendable (_ folder: URL, _ victim: URL) throws -> Void)] = [
        ("the file became a link", { folder, victim in
            try link(folder.appendingPathComponent("sub/notes.md"), to: victim)
        }),
        ("its folder became a link", { folder, victim in
            try FileManager.default.moveItem(at: folder.appendingPathComponent("sub"), to: folder.appendingPathComponent("gone"))
            try FileManager.default.removeItem(at: folder.appendingPathComponent("gone/notes.md"))
            try link(folder.appendingPathComponent("sub"), to: victim.deletingLastPathComponent())
        }),
    ]

    /// A document in `folder`/sub, opened and edited, whose path then leads to `victim`.
    @MainActor
    private func redirectedDocument(_ desk: Desk, _ redirect: (URL, URL) throws -> Void) throws -> (id: UUID, victim: URL) {
        let sub = desk.folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        try Self.write("original", to: sub.appendingPathComponent("notes.md"))
        let victim = try makeTemporaryFolder().appendingPathComponent("notes.md")
        try Self.write("precious", to: victim)
        let id = try desk.open(sub.appendingPathComponent("notes.md"))
        try redirect(desk.folder, victim)
        return (id, victim)
    }

    @MainActor
    func testSavingAPathThatNowLeadsElsewhereAsksAndNamesTheTarget() throws {
        for redirection in Self.redirections {
            let desk = desk(in: try makeTemporaryFolder())
            let (id, victim) = try redirectedDocument(desk, redirection.apply)
            desk.press = { _ in "Cancel" }
            desk.manager.updateContent(for: id, newContent: "edited")
            desk.manager.saveDocument(id: id)
            XCTAssertEqual(Self.text(victim), "precious", redirection.name)
            XCTAssertEqual(desk.document(id)?.isDirty, true, "\(redirection.name): the edit is not lost")
            XCTAssertTrue(desk.shown.last?.contains(realPath(victim)) == true, "\(redirection.name): the prompt names the file (\(desk.shown))")

            // Save As: the chosen file gets the edit, and later saves go there without asking.
            let elsewhere = desk.folder.appendingPathComponent("rescued.md")
            desk.press = { _ in "Save As…" }
            desk.choose = { _ in elsewhere }
            desk.manager.saveDocument(id: id)
            XCTAssertEqual(Self.text(elsewhere), "edited", redirection.name)
            XCTAssertEqual(Self.text(victim), "precious", redirection.name)
            XCTAssertEqual(desk.document(id)?.isDirty, false, redirection.name)
            let asked = desk.shown.count
            desk.manager.updateContent(for: id, newContent: "edited again")
            desk.manager.saveDocument(id: id)
            XCTAssertEqual(Self.text(elsewhere), "edited again", redirection.name)
            XCTAssertEqual(desk.shown.count, asked, redirection.name)
            desk.close()
        }
    }

    @MainActor
    func testReplacingTheOtherFileTakesAnExplicitAnswer() throws {
        let desk = desk(in: try makeTemporaryFolder())
        let (id, victim) = try redirectedDocument(desk, Self.redirections[0].apply)
        desk.press = { _ in "Replace That File" }
        desk.manager.updateContent(for: id, newContent: "edited")
        desk.manager.saveDocument(id: id)
        XCTAssertEqual(Self.text(victim), "edited")
        XCTAssertEqual(Self.kind(desk.folder.appendingPathComponent("sub/notes.md")), .link)
        desk.manager.updateContent(for: id, newContent: "edited again")
        desk.manager.saveDocument(id: id)
        XCTAssertEqual(Self.text(victim), "edited again")
        XCTAssertEqual(desk.shown.count, 1, "asked once per destination")
    }

    /// Auto-save runs from a timer while the user types: it writes nothing and shows no dialog.
    @MainActor
    func testAutoSaveNeverFollowsAPathThatNowLeadsElsewhere() throws {
        let desk = desk(in: try makeTemporaryFolder())
        desk.manager.ignoreAllFileChanges = true
        let (id, victim) = try redirectedDocument(desk, Self.redirections[0].apply)
        desk.manager.autoSaveEnabled = true
        desk.manager.updateContent(for: id, newContent: "edited")
        waitOnMain(Timing.autoSaveDebounce + 1) { false }
        XCTAssertEqual(Self.text(victim), "precious")
        XCTAssertEqual(desk.document(id)?.isDirty, true)
        XCTAssertFalse(desk.shown.contains { $0.contains(realPath(victim)) }, "no dialog from a timer: \(desk.shown)")
    }

    /// The external-change dialog appears first; Ignore must not make the next save follow the link.
    @MainActor
    func testIgnoringTheExternalChangeDoesNotApproveTheNewTarget() throws {
        let desk = desk(in: try makeTemporaryFolder())
        desk.press = { alert in alert.messageText == "File Changed Externally" ? alert.buttons[1].title : "Cancel" }
        let (id, victim) = try redirectedDocument(desk) { folder, victim in
            // As a co-author on a shared folder could: the link replaces the file in one step.
            let next = folder.appendingPathComponent("next")
            try Self.link(next, to: victim)
            guard rename(next.path, folder.appendingPathComponent("sub/notes.md").path) == 0 else { throw POSIXError(.EIO) }
        }
        desk.manager.updateContent(for: id, newContent: "edited")
        waitOnMain(5) { desk.shown.contains { $0.contains("File Changed Externally") } }
        XCTAssertTrue(desk.shown.contains { $0.contains("File Changed Externally") }, "\(desk.shown)")
        desk.manager.saveDocument(id: id)
        XCTAssertEqual(Self.text(victim), "precious")
        XCTAssertTrue(desk.shown.last?.contains(realPath(victim)) == true, "\(desk.shown)")
        desk.manager.autoSaveEnabled = true
        desk.manager.updateContent(for: id, newContent: "edited again")
        waitOnMain(Timing.autoSaveDebounce + 1) { false }
        XCTAssertEqual(Self.text(victim), "precious")
    }

    /// A document opened through a link (dotfiles, a "today" note) saves to the file behind it.
    @MainActor
    func testADocumentOpenedThroughALinkKeepsItsLink() throws {
        let folder = try makeTemporaryFolder(), elsewhere = try makeTemporaryFolder()
        let desk = desk(in: folder)
        let target = elsewhere.appendingPathComponent("real.md"), opened = folder.appendingPathComponent("notes.md")
        try Self.write("original", to: target)
        chmod(target.path, 0o640)
        try Self.link(opened, to: target)
        let id = try desk.open(opened)
        for text in ["first edit", "second edit"] {
            desk.manager.updateContent(for: id, newContent: text)
            desk.manager.saveDocument(id: id)
            XCTAssertEqual(Self.kind(opened), .link)
            XCTAssertEqual(Self.text(target), text)
        }
        var info = stat()
        stat(target.path, &info)
        XCTAssertEqual(info.st_mode & 0o777, 0o640, "permissions are kept")
        XCTAssertEqual(desk.shown, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), ["real.md"])
    }

    /// Rename and Move keep saving to the moved file. A relative link that leads elsewhere from its
    /// new place is a different file, so that asks.
    @MainActor
    func testRenamingADocumentKeepsItsFileButNotARetargetedLink() throws {
        let folder = try makeTemporaryFolder()
        let desk = desk(in: folder)
        let plain = folder.appendingPathComponent("plain.md"), renamed = folder.appendingPathComponent("renamed.md")
        try Self.write("original", to: plain)
        let id = try desk.open(plain)
        desk.choose = { _ in renamed }
        desk.manager.renameDocument(document: try XCTUnwrap(desk.document(id)))
        desk.manager.updateContent(for: id, newContent: "edited")
        desk.manager.saveDocument(id: id)
        XCTAssertEqual(Self.text(renamed), "edited")
        XCTAssertEqual(Self.kind(plain), .missing)
        XCTAssertEqual(desk.shown, [])

        let sub = folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        try Self.write("linked", to: folder.appendingPathComponent("target.md"))
        let victim = sub.appendingPathComponent("target.md")
        try Self.write("precious", to: victim)
        let link = folder.appendingPathComponent("link.md"), moved = sub.appendingPathComponent("link.md")
        guard symlink("target.md", link.path) == 0 else { return XCTFail("symlink") }
        let linked = try desk.open(link)
        desk.choose = { _ in moved }
        desk.manager.moveDocument(document: try XCTUnwrap(desk.document(linked)))
        XCTAssertEqual(Self.kind(moved), .link)
        desk.manager.updateContent(for: linked, newContent: "edited")
        desk.manager.saveDocument(id: linked)   // the prompt is answered with Cancel
        XCTAssertEqual(Self.text(victim), "precious")
        XCTAssertTrue(desk.shown.last?.contains(realPath(victim)) == true, "\(desk.shown)")
    }

    /// Text the file's encoding cannot store still converts to UTF-8 instead of failing for good.
    @MainActor
    func testUnencodableTextIsSavedAsUTF8() throws {
        let folder = try makeTemporaryFolder()
        let desk = desk(in: folder)
        let url = folder.appendingPathComponent("latin.md")
        try Data([0x63, 0x61, 0x66, 0xE9]).write(to: url)   // "café" in CP1252
        let id = try desk.open(url)
        XCTAssertEqual(desk.document(id)?.detectedEncoding, "CP1252")
        desk.manager.updateContent(for: id, newContent: "café 🙂")
        desk.manager.saveDocument(id: id)
        XCTAssertEqual(Self.text(url), "café 🙂")
        XCTAssertEqual(desk.document(id)?.detectedEncoding, "UTF-8")
        XCTAssertEqual(desk.shown, [])
    }
}
