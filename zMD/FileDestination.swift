import Foundation

/// Where a write lands: one name in one real folder, with the links on the way to that folder
/// already resolved. The only way the app writes to a path that a user or a document names.
///
/// The new file is finished beside the destination and then takes its name. An interrupted write
/// leaves the old file whole, and whatever has the name at that moment is replaced itself: a
/// symbolic link is never followed. A link planted at the suggested export or copy name used to
/// lead the write to any file the user could change (security findings, 2026-12).
nonisolated struct FileDestination: Equatable, Sendable {
    private let folder: String
    private let name: String

    var path: String { url.path }
    var url: URL { URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(name, isDirectory: false) }

    /// The entry `url` names, itself: what the user chose in a save panel.
    init(entry url: URL) throws {
        guard let folder = realpath(url.deletingLastPathComponent().path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        defer { free(folder) }
        self.folder = String(cString: folder)
        name = url.lastPathComponent
    }

    /// The file `url` leads to, links followed; the entry itself when it leads nowhere. For an
    /// open document, which may have been opened through a link.
    init(following url: URL) throws {
        guard let target = realpath(url.path, nil) else {
            try self.init(entry: url)
            return
        }
        defer { free(target) }
        try self.init(entry: URL(fileURLWithPath: String(cString: target)))
    }

    /// Puts the file that `write` creates at the URL it is given in place of this destination,
    /// keeping the permissions of the file it replaces. Fails, changing nothing, when a link has
    /// taken the place of the folder since this destination was made.
    func replace(_ write: (URL) throws -> Void) throws {
        func check(_ result: Int32) throws {
            guard result >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        // Search access is enough (a drop box cannot be listed). Everything below that decides
        // where the bytes go is relative to this descriptor.
        let descriptor = open(folder, O_EXEC | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        try check(descriptor)
        defer { close(descriptor) }

        let temporary = url.deletingLastPathComponent().appendingPathComponent(".zMD-\(UUID().uuidString)", isDirectory: false)
        defer { unlink(temporary.path) }
        try write(temporary)

        var created = stat(), existing = stat()
        try check(fstatat(descriptor, temporary.lastPathComponent, &created, AT_SYMLINK_NOFOLLOW))
        guard (created.st_mode & S_IFMT) == S_IFREG else { throw POSIXError(.EFTYPE) }
        if fstatat(descriptor, name, &existing, AT_SYMLINK_NOFOLLOW) == 0, (existing.st_mode & S_IFMT) == S_IFREG {
            try check(fchmodat(descriptor, temporary.lastPathComponent, existing.st_mode & 0o777, AT_SYMLINK_NOFOLLOW))
        }
        try check(renameat(descriptor, temporary.lastPathComponent, descriptor, name))
    }
}
