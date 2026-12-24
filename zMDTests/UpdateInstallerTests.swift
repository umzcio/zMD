import XCTest
@testable import zMD

/// The install step of the updater (Claude Security findings find_01DqB6EaxeAzy8kPphaZWB3Y and
/// find_015rcu34EhW4Yd64khDrUMFG). Nothing here touches /Applications: the installed app is a small
/// folder, and so is the one in the image. `verify` stands in for the signature check, which only
/// a notarized release passes.
nonisolated final class UpdateInstallerTests: XCTestCase {
    /// An installed app, and an image that a script pretends to attach.
    private struct Site {
        let folder: URL
        var installed: URL { folder.appendingPathComponent("Applications/zMD.app") }
        var volume: URL { folder.appendingPathComponent("volume") }
        var image: URL { folder.appendingPathComponent("update.dmg") }
        var tool: URL { folder.appendingPathComponent("hdiutil") }
        var isAttached: Bool { FileManager.default.fileExists(atPath: folder.path + "/attached") }
        /// The devices that were detached.
        var detached: Set<String> { Set(lines("detached")) }

        func lines(_ name: String) -> [String] {
            ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
    }

    private static let files = ["Contents/Info.plist", "Contents/MacOS/zMD", "Contents/PlugIns/zMDQuickLook.appex/Contents/MacOS/zMDQuickLook"]

    /// A bundle that says `version` in every file.
    private func makeApp(_ version: String, at app: URL) throws {
        for file in Self.files {
            let url = app.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("\(version) \(file)".utf8).write(to: url)
        }
        try FileManager.default.createSymbolicLink(atPath: app.path + "/Contents/link", withDestinationPath: "MacOS/zMD")
    }

    /// The version of a complete bundle; nil when a file is missing or from another version.
    private func version(of app: URL) -> String? {
        let versions = Set((Self.files + ["Contents/link"]).map { file -> String in
            let text = (try? String(contentsOf: app.appendingPathComponent(file), encoding: .utf8)) ?? "missing"
            return String(text.prefix { $0 != " " })
        })
        return versions.count == 1 && versions != ["missing"] ? versions.first : nil
    }

    /// - Parameter attach: what the stand-in for hdiutil does when it is told to attach. By default
    ///   it reports `volume` as mounted, like the real one.
    private func makeSite(attach: String = "cat \"$here/attach.plist\"") throws -> Site {
        let site = Site(folder: try makeTemporaryFolder())
        addTeardownBlock { try Self.run("/usr/bin/chflags", "-R", "0", site.folder.path); try Self.run("/bin/chmod", "-R", "u+rwX", site.folder.path) }
        try makeApp("old", at: site.installed)
        try makeApp("new", at: site.volume.appendingPathComponent("zMD.app"))
        try Data("image".utf8).write(to: site.image)
        func plist(_ value: Any, _ name: String) throws {
            try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0).write(to: site.folder.appendingPathComponent(name))
        }
        try plist(["system-entities": [["dev-entry": "/dev/disk99"], ["dev-entry": "/dev/disk99s1", "mount-point": site.volume.path]]], "attach.plist")
        // Other images are attached too. They are none of the updater's business.
        let other = ["image-path": "/Users/someone/work.dmg", "system-entities": [["dev-entry": "/dev/disk1"]]] as [String: Any]
        try plist(["images": [other]], "others.plist")
        try plist(["images": [other, ["image-path": realPath(site.image), "system-entities": [["dev-entry": "/dev/disk99"], ["dev-entry": "/dev/disk99s1"]]]]], "info.plist")
        try Data("""
        #!/bin/sh
        here='\(site.folder.path)'
        case "$1" in
        attach) touch "$here/attached"; \(attach) ;;
        info) if mv "$here/busy" "$here/was-busy" 2>/dev/null; then exit 1; fi
              if [ -e "$here/attached" ]; then cat "$here/info.plist"; else cat "$here/others.plist"; fi ;;
        detach) echo "$2" >> "$here/detached"; mv -f "$here/attached" "$here/was-attached" ;;
        esac
        """.utf8).write(to: site.tool)
        XCTAssertEqual(chmod(site.tool.path, 0o755), 0)
        return site
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: String...) throws -> String {
        let process = Process(), pipe = Pipe()
        (process.executableURL, process.arguments) = (URL(fileURLWithPath: tool), arguments)
        (process.standardOutput, process.standardError) = (pipe, FileHandle.nullDevice)
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self)
    }

    private func installer(_ site: Site, verify: @escaping @Sendable (URL) -> UpdateManager.VerifyResult = { _ in .ok }) -> UpdateInstaller {
        var installer = UpdateInstaller(verify: verify)
        (installer.destination, installer.hdiutil) = (site.installed, site.tool.path)
        return installer
    }

    /// Installs on another thread: with a helper that blocks, this used to take for ever.
    /// Returns "installed", the error, or "stuck".
    private func install(_ image: URL, _ installer: UpdateInstaller, within seconds: TimeInterval = 15) -> String {
        let result = Box("stuck"), done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let outcome: String
            do { try installer.install(from: image); outcome = "installed" } catch { outcome = "error: \(error.localizedDescription)" }
            result.value = outcome
            done.signal()
        }
        return done.wait(timeout: .now() + seconds) == .success ? result.value : "stuck"
    }

    private func assertRefused(_ site: Site, _ outcome: String, _ what: String = "", line: UInt = #line) {
        XCTAssertTrue(outcome.hasPrefix("error: "), "\(what) \(outcome)", line: line)
        XCTAssertEqual(version(of: site.installed), "old", "\(what) the installed app is untouched", line: line)
        XCTAssertFalse(site.isAttached, "\(what) the image is still attached", line: line)
        XCTAssertTrue(site.detached.isSubset(of: ["/dev/disk99"]), "\(what) \(site.detached)", line: line)
    }

    // MARK: - hdiutil is not trusted (find_01DqB6EaxeAzy8kPphaZWB3Y)

    func testAnImageThatMakesHdiutilTalkativeCannotBlockTheUpdate() throws {
        let site = try makeSite(attach: "cat \"$here/attach.plist\"; head -c 3000000 /dev/zero | tr '\\0' x")
        assertRefused(site, install(site.image, installer(site)))
    }

    func testAnImageThatHdiutilNeverFinishesIsGivenUp() throws {
        let site = try makeSite(attach: "trap '' TERM; echo $$ > \"$here/pid\"; while :; do sleep 0.2; done")
        var installer = installer(site)
        installer.attachTimeout = 2     // long enough for the script to say who it is
        assertRefused(site, install(site.image, installer))
        let process = try XCTUnwrap(site.lines("pid").first.flatMap { pid_t($0) })
        XCTAssertEqual(kill(process, 0), -1, "the helper is still running")
    }

    func testAnAttachThatFailedIsNotBelieved() throws {
        let site = try makeSite(attach: "cat \"$here/attach.plist\"; exit 1")
        assertRefused(site, install(site.image, installer(site)))
    }

    /// Only the system knows what is attached, and one question it does not answer means nothing.
    func testAnUnansweredQuestionDoesNotLeaveTheImageAttached() throws {
        let site = try makeSite(attach: "touch \"$here/busy\"; cat \"$here/attach.plist\"")
        XCTAssertEqual(install(site.image, installer(site)), "installed")
        XCTAssertFalse(site.isAttached)
        XCTAssertEqual(site.detached, ["/dev/disk99"])
    }

    /// With the real tool. It prints the whole licence of an image before it asks for consent, so
    /// a long one was enough to fill the pipe and block both sides.
    func testARealImageInstallsAndOneWithALongLicenceIsRefused() throws {
        let site = try makeSite(), raw = site.folder.appendingPathComponent("raw.dmg"), image = site.folder.appendingPathComponent("real.dmg")
        try Self.run("/usr/bin/hdiutil", "makehybrid", "-quiet", "-hfs", "-hfs-volume-name", "zMD test", "-o", raw.path, site.volume.path)
        try Self.run("/usr/bin/hdiutil", "convert", raw.path, "-quiet", "-format", "UDZO", "-o", image.path)
        XCTAssertLessThan(try Data(contentsOf: image).count, 100_000)
        var installer = installer(site)
        installer.hdiutil = "/usr/bin/hdiutil"
        XCTAssertEqual(install(image, installer, within: 60), "installed")
        XCTAssertEqual(version(of: site.installed), "new")

        func resource(_ data: Data) -> [[String: Any]] { [["Attributes": "0x0000", "Data": data, "ID": "5000", "Name": ""]] }
        let strings = ["English", "Agree", "Disagree", "Print", "Save", "text"].reduce(Data([0, 6])) { $0 + [UInt8($1.utf8.count)] + $1.utf8 }
        let licence: [String: Any] = ["LPic": resource(Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0])), "STR#": resource(strings),
                                      "TEXT": resource(Data(String(repeating: "A long licence.\r", count: 20_000).utf8))]
        let resources = site.folder.appendingPathComponent("licence.plist")
        try PropertyListSerialization.data(fromPropertyList: licence, format: .xml, options: 0).write(to: resources)
        try Self.run("/usr/bin/hdiutil", "udifrez", "-xml", resources.path, "", image.path)
        XCTAssertGreaterThan(try Data(contentsOf: image).count, 320_000, "the licence is in the image")
        try FileManager.default.removeItem(at: site.installed)
        try makeApp("old", at: site.installed)
        assertRefused(site, install(image, installer, within: 60))
        XCTAssertFalse(try Self.run("/usr/bin/hdiutil", "info").contains(realPath(image)), "the image is still attached")
    }

    /// Whatever becomes of an install, the sheet ends at a stage with a button that closes it.
    @MainActor
    func testTheUpdateSheetReachesAnEnd() throws {
        let manager = UpdateManager()
        for (attach, end) in [("exit 1", UpdateStage.failed("The disk image could not be opened.")), ("cat \"$here/attach.plist\"", .ready)] {
            let site = try makeSite(attach: attach), installer = installer(site)
            manager.stage = .installing
            DispatchQueue.global().async { manager.install(site.image, with: installer) }
            waitOnMain(15) { manager.stage != .installing }
            XCTAssertEqual(manager.stage, end)
            XCTAssertFalse(FileManager.default.fileExists(atPath: site.image.path), "the download is deleted")
        }
    }

    // MARK: - The image does not choose permissions (find_015rcu34EhW4Yd64khDrUMFG, part 1)

    func testInstalledFilesHaveNothingOfTheImageButTheirContents() throws {
        let site = try makeSite(), app = site.volume.appendingPathComponent("zMD.app")
        func path(_ name: String) -> String { app.appendingPathComponent(name).path }
        for name in ["Contents/Info.plist", "Contents/PlugIns"] {
            try Self.run("/bin/chmod", "+a", "everyone allow write,delete,append,writeattr", path(name))
            XCTAssertNotNil(acl_get_file(path(name), ACL_TYPE_EXTENDED), "the fixture has an access list")
        }
        for name in ["com.apple.quarantine", "evil"] {
            XCTAssertEqual(setxattr(path("Contents/Info.plist"), name, "0081;0;x;", 9, 0, 0), 0)
        }
        XCTAssertEqual(chmod(path("Contents/PlugIns"), 0o7777), 0)
        XCTAssertEqual(chmod(path("Contents/Info.plist"), 0o6777), 0)
        XCTAssertEqual(chmod(path("Contents/MacOS/zMD"), 0o666), 0, "a program that cannot be started")
        XCTAssertEqual(chmod(path("Contents/MacOS"), 0o577), 0, "a folder the owner cannot write to")
        XCTAssertEqual(lchflags(path("Contents/Info.plist"), UInt32(UF_IMMUTABLE)), 0)
        XCTAssertEqual(lchflags(path("Contents/PlugIns"), UInt32(UF_APPEND)), 0)

        XCTAssertEqual(install(site.image, installer(site)), "installed")
        XCTAssertEqual(version(of: site.installed), "new")
        let installed = try [""] + FileManager.default.subpathsOfDirectory(atPath: site.installed.path).map { "/" + $0 }
        XCTAssertEqual(installed.count, 11)
        for name in installed {
            let entry = site.installed.path + name
            var info = stat()
            XCTAssertEqual(lstat(entry, &info), 0)
            if info.st_mode & S_IFMT != S_IFLNK { XCTAssertEqual(info.st_mode & 0o7777, 0o755, "\(name) \(String(info.st_mode, radix: 8))") }
            XCTAssertEqual(info.st_flags, 0, name)
            XCTAssertNil(acl_get_file(entry, ACL_TYPE_EXTENDED), name)
            var names = [CChar](repeating: 0, count: 4_096)
            let length = max(0, listxattr(entry, &names, names.count, XATTR_NOFOLLOW))
            let attributes = Set(names[..<length].split(separator: 0).map { String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) })
            XCTAssertTrue(attributes.isSubset(of: ["com.apple.provenance"]), "\(name) \(attributes)")   // the system adds that one
        }
        XCTAssertFalse(site.isAttached)
    }

    func testOnlyAnOrdinaryBundleIsAccepted() throws {
        let changes: [(String, (URL) throws -> Void)] = [
            ("a link", { app in
                let elsewhere = app.deletingLastPathComponent().appendingPathComponent("elsewhere")
                try FileManager.default.moveItem(at: app, to: elsewhere)
                try FileManager.default.createSymbolicLink(at: app, withDestinationURL: elsewhere)
            }),
            ("a pipe", { XCTAssertEqual(mkfifo($0.path + "/Contents/pipe", 0o644), 0) }),
            ("a huge file", { app in
                let file = app.path + "/Contents/huge"
                XCTAssertTrue(FileManager.default.createFile(atPath: file, contents: nil))
                XCTAssertEqual(truncate(file, 1 << 40), 0)
            }),
            ("too many entries", { app in
                for index in 0..<10_001 { XCTAssertEqual(mkdir(app.path + "/Contents/\(index)", 0o755), 0) }
            }),
        ]
        for (what, change) in changes {
            let site = try makeSite()
            try change(site.volume.appendingPathComponent("zMD.app"))
            assertRefused(site, install(site.image, installer(site), within: 10), what)
        }
    }

    // MARK: - There is always a complete app (find_015rcu34EhW4Yd64khDrUMFG, part 2)

    func testAFailedExchangeLeavesTheInstalledApp() throws {
        let site = try makeSite()
        XCTAssertEqual(lchflags(site.installed.path, UInt32(UF_IMMUTABLE)), 0)
        assertRefused(site, install(site.image, installer(site)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: site.installed.deletingLastPathComponent().path), ["zMD.app"])
    }

    /// Earlier updates may have installed locked files and folders without write access, or left a
    /// staged copy that cannot be deleted.
    func testWhatEarlierUpdatesLeftBehindDoesNotStopThisOne() throws {
        let site = try makeSite()
        let stale = site.installed.deletingLastPathComponent().appendingPathComponent(".zMD.app.update")
        try makeApp("stale", at: stale)
        for file in [stale, site.installed].map({ $0.path + "/Contents/Info.plist" }) { XCTAssertEqual(lchflags(file, UInt32(UF_IMMUTABLE)), 0) }
        XCTAssertEqual(chmod(site.installed.path + "/Contents/MacOS", 0o555), 0)
        XCTAssertEqual(chmod(site.installed.path, 0o555), 0)
        XCTAssertEqual(install(site.image, installer(site)), "installed")
        XCTAssertEqual(version(of: site.installed), "new")
    }

    func testARejectedAppChangesNothing() throws {
        for rejectsImage in [true, false] {
            let site = try makeSite(), seen = Box<[URL]>([])
            let outcome = install(site.image, installer(site) { app in
                seen.value.append(app)
                return seen.value.count == (rejectsImage ? 1 : 2) ? .invalid("not zMD") : .ok
            })
            assertRefused(site, outcome)
            XCTAssertTrue(outcome.contains("not zMD") || !rejectsImage, outcome)
            for app in seen.value.dropFirst() {
                XCTAssertFalse(FileManager.default.fileExists(atPath: app.deletingLastPathComponent().path + "/zMD.app"), "the staged copy is gone")
            }
        }
    }

    func testTheFirstInstallNeedsNoEarlierApp() throws {
        let site = try makeSite()
        try FileManager.default.removeItem(at: site.installed)
        XCTAssertEqual(install(site.image, installer(site)), "installed")
        XCTAssertEqual(version(of: site.installed), "new")
    }
}
