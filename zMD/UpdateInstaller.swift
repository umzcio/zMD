import Foundation

/// Puts the app from a downloaded disk image in place of the installed one.
///
/// Nobody vouches for the image. The signature check covers the contents of the app in it and
/// nothing else, so nothing else is relied on: not how long `hdiutil` works on the image or how
/// much it prints, not how much the image holds, and not the permissions, flags, access lists and
/// attributes of its files (security findings, 2026-12).
nonisolated struct UpdateInstaller: Sendable {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Far more than zMD.app has. Checking and copying it ends, whatever the image claims to hold.
    private static let maxEntries = 10_000
    private static let maxBytes = 500 * 1024 * 1024

    var destination = URL(fileURLWithPath: "/Applications/zMD.app")
    var hdiutil = "/usr/bin/hdiutil"
    /// Attaching the image of a release takes a few seconds.
    var attachTimeout: TimeInterval = 60
    /// Judges the app in the image, and then the copy that is about to be installed.
    let verify: @Sendable (URL) -> UpdateManager.VerifyResult

    /// Takes several seconds, so never on the main thread. When this throws, the installed app is
    /// what it was before. Either way, nothing of the image stays attached.
    func install(from image: URL) throws {
        defer { detach(image) }
        let volume = try attach(image)

        guard let name = try Self.names(in: volume.path).first(where: { $0.hasSuffix(".app") }) else {
            throw Failure("There is no app in the disk image.")
        }
        let app = volume.appendingPathComponent(name, isDirectory: true)
        // A link would be checked as what it leads to and installed as what it is.
        guard UpdateManager.isRealDirectory(app) else { throw Failure("The app in the disk image is not an ordinary app.") }
        let entries = try Self.entries(of: app)
        if case .invalid(let reason) = verify(app) { throw Failure("The downloaded app was rejected: \(reason).") }

        // A new folder each time, on the volume of the destination, that only this user can enter.
        let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                 appropriateFor: destination.deletingLastPathComponent(), create: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let staged = folder.appendingPathComponent(destination.lastPathComponent, isDirectory: true)
        try Self.copy(entries, from: app, to: staged)
        // What gets installed is what was checked last.
        if case .invalid(let reason) = verify(staged) { throw Failure("The copy of the downloaded app was rejected: \(reason).") }
        try exchange(staged)
    }

    // MARK: - The app

    private struct Entry {
        /// Relative to the bundle, with a leading slash; empty for the bundle itself.
        let path: String
        let kind: mode_t
    }

    /// Everything in the bundle, each folder before what is in it.
    private static func entries(of app: URL) throws -> [Entry] {
        var paths = [""], entries: [Entry] = [], bytes = 0
        while entries.count < paths.count {
            let path = paths[entries.count]
            var info = stat()
            guard lstat(app.path + path, &info) == 0 else { throw Failure("The app in the disk image cannot be read.") }
            let kind = info.st_mode & S_IFMT
            switch kind {
            case S_IFDIR:
                paths += try names(in: app.path + path).map { path + "/" + $0 }
            case S_IFREG where (0...Int64(maxBytes - bytes)).contains(info.st_size):
                bytes += Int(info.st_size)
            case S_IFLNK:
                break
            default:
                throw Failure("The app in the disk image is not an ordinary app.")
            }
            guard paths.count <= maxEntries else { throw Failure("The app in the disk image has too many files.") }
            entries.append(Entry(path: path, kind: kind))
        }
        return entries
    }

    private static func names(in folder: String) throws -> [String] {
        guard let directory = opendir(folder) else { throw Failure("The disk image cannot be read.") }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
            guard names.count <= maxEntries else { throw Failure("The disk image has too many files.") }
        }
        return names
    }

    /// Writes the bundle anew. Only names, contents and link targets come from the image, which is
    /// what the signature covers. Everything may be executed, because whether a file was marked as
    /// a program is one more thing that only the image says. There is no quarantine mark, so the
    /// new version opens without a question: `verify` has already asked for a notarized app.
    private static func copy(_ entries: [Entry], from app: URL, to copy: URL) throws {
        let files = FileManager.default
        for entry in entries {
            let source = app.path + entry.path, target = copy.path + entry.path
            switch entry.kind {
            case S_IFLNK:
                try files.createSymbolicLink(atPath: target, withDestinationPath: files.destinationOfSymbolicLink(atPath: source))
                continue
            case S_IFDIR:
                try files.createDirectory(atPath: target, withIntermediateDirectories: false)
            default:
                try RegularFile.read(URL(fileURLWithPath: source, isDirectory: false), maxBytes: maxBytes)
                    .write(to: URL(fileURLWithPath: target, isDirectory: false), options: .withoutOverwriting)
            }
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target)
        }
    }

    /// Puts `staged` in place in one step, so there is a complete app at every moment. The one it
    /// replaces is at `staged` afterwards. Deleting that one first used to leave no app at all when
    /// the next step failed.
    private func exchange(_ staged: URL) throws {
        // Moving a folder takes write access to it, and an earlier update may have left that out.
        fchmodat(AT_FDCWD, destination.path, 0o755, AT_SYMLINK_NOFOLLOW)
        var result = renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP))
        if result != 0, errno == ENOENT {   // not installed there yet
            result = renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL))
        }
        guard result == 0 else { throw Failure("The installed app could not be replaced: \(String(cString: strerror(errno))).") }
    }

    // MARK: - The disk image

    /// Attaches the image and returns its first volume.
    private func attach(_ image: URL) throws -> URL {
        // `-stdinpass`, with nothing to read there, makes an encrypted image fail. Otherwise the
        // tool would ask the user for its password.
        let output = try run(["attach", image.path, "-nobrowse", "-plist", "-stdinpass"], maxOutput: 64 * 1024, timeout: attachTimeout)
        guard let entities = Self.dictionary(output)?["system-entities"] as? [[String: Any]],
              let mountPoint = entities.lazy.compactMap({ $0["mount-point"] as? String }).first else {
            throw Failure("There is no volume in the disk image.")
        }
        return URL(fileURLWithPath: mountPoint, isDirectory: true)
    }

    /// Detaches everything that is attached for the image. Only the system can say what that is.
    /// It may not answer at once, and more may appear shortly after an attach was cut off, so
    /// "nothing" counts when it was the answer three times in a row.
    private func detach(_ image: URL) {
        let deadline = ProcessInfo.processInfo.systemUptime + 120
        var emptyAnswers = 0
        while true {
            let devices = devices(of: image)
            emptyAnswers = devices.isEmpty ? emptyAnswers + 1 : 0
            if emptyAnswers == 3 || ProcessInfo.processInfo.systemUptime > deadline { return }
            for device in devices { _ = try? run(["detach", device, "-force"], maxOutput: 64 * 1024, timeout: 60) }
            Thread.sleep(forTimeInterval: 0.3)
        }
    }

    /// One device for each time the image is attached. Whatever else is attached is not ours.
    private func devices(of image: URL) -> [String] {
        // This lists every volume of every image, so it can be long.
        guard let output = try? run(["info", "-plist"], maxOutput: 32 * 1024 * 1024, timeout: 30),
              let images = Self.dictionary(output)?["images"] as? [[String: Any]],
              let file = try? FileDestination(following: image) else { return [] }
        return images
            .filter { ($0["image-path"] as? String).map { try? FileDestination(following: URL(fileURLWithPath: $0)) } == file }
            .compactMap { ($0["system-entities"] as? [[String: Any]])?.lazy.compactMap { $0["dev-entry"] as? String }.first }
    }

    private static func dictionary(_ plist: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any]
    }

    /// Runs `hdiutil` and returns what it printed. Throws when it fails, and stops it when it takes
    /// longer than `timeout` or prints more than `maxOutput`.
    private func run(_ arguments: [String], maxOutput: Int, timeout: TimeInterval) throws -> Data {
        let process = Process(), pipe = Pipe(), exited = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: hdiutil)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.signal() }
        try process.run()

        // Read while it runs. A pipe holds 64 KB; waiting for the tool to exit first left both
        // sides waiting for each other when the image made it print more.
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var output = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1024), hasExited = false
        while output.count <= maxOutput, ProcessInfo.processInfo.systemUptime < deadline {
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            if poll(&ready, 1, 100) > 0 {
                let count = read(descriptor, &buffer, buffer.count)
                if count <= 0 { break }
                output.append(contentsOf: buffer[..<count])
            } else if hasExited {
                break   // a process it started still has the other end
            } else {
                hasExited = !process.isRunning
            }
        }
        let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        guard output.count <= maxOutput, exited.wait(timeout: .now() + remaining) == .success else {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
            throw Failure("The disk image could not be opened in time, or is not one of a zMD release.")
        }
        guard process.terminationStatus == 0 else { throw Failure("The disk image could not be opened.") }
        return output
    }
}
