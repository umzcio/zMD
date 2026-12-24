import Foundation

/// Opens a path only when it names a regular file, and never waits to find out.
///
/// A plain `open(2)` of a FIFO with no writer does not return, and a device can be read forever.
/// Checking the path first is not enough: the item can be swapped before the open. So every open
/// is non-blocking, the type is checked on the opened descriptor, and the bytes come from that
/// same descriptor (security findings, 2026-12). Links are followed; what they lead to is checked.
///
/// Foundation only: a member of the app, the Quick Look extension and the tests.
nonisolated enum RegularFile {
    /// A descriptor for `url`, for the caller to close.
    static func openDescriptor(_ url: URL, _ flags: Int32 = O_RDONLY) throws -> (descriptor: Int32, size: Int) {
        let descriptor = open(url.path, flags | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw openError(errno, url) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw POSIXError(.EFTYPE)
        }
        return (descriptor, Int(info.st_size))
    }

    /// At most `maxBytes` from the start of the file. `truncated` is true when the file has more.
    static func readPrefix(of url: URL, maxBytes: Int) throws -> (data: Data, truncated: Bool) {
        let handle = FileHandle(fileDescriptor: try openDescriptor(url).descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        // One extra byte is how we learn the file continues, without trusting its stated size.
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        return data.count > maxBytes ? (data.prefix(maxBytes), true) : (data, false)
    }

    /// The whole file. Throws `.fileReadTooLarge` when it is longer than `maxBytes`.
    static func read(_ url: URL, maxBytes: Int) throws -> Data {
        let (descriptor, size) = try openDescriptor(url)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = size <= maxBytes ? try handle.read(upToCount: maxBytes + 1) ?? Data() : nil
        guard let data, data.count <= maxBytes else {
            throw CocoaError(.fileReadTooLarge, userInfo: [NSURLErrorKey: url, NSFilePathErrorKey: url.path])
        }
        return data
    }

    /// True when `url`, following links, is a regular file right now. For listing files; anything
    /// that goes on to read one uses the calls above.
    static func exists(at url: URL) -> Bool {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    /// The Cocoa error a failed open is reported as, so alerts keep their familiar wording.
    private static func openError(_ code: Int32, _ url: URL) -> any Error {
        let kind: CocoaError.Code = switch code {
        case ENOENT, ENOTDIR: .fileReadNoSuchFile
        case EACCES, EPERM: .fileReadNoPermission
        default: .fileReadUnknown
        }
        return CocoaError(kind, userInfo: [NSURLErrorKey: url, NSFilePathErrorKey: url.path,
                                           NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code))])
    }
}
