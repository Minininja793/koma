import Darwin
import Foundation

public enum AtomicIOError: Error, LocalizedError, Sendable {
    case posixError(operation: String, path: String, errno: Int32)

    public var errorDescription: String? {
        switch self {
        case let .posixError(operation, path, code):
            let message = String(cString: strerror(code))
            return "\(operation) failed for \(path): \(message) (errno \(code))"
        }
    }
}

public enum AtomicIO: Sendable {
    public static func writeUTF8(_ content: String, to url: URL) throws {
        try writeData(Data(content.utf8), to: url)
    }

    public static func writeData(_ data: Data, to url: URL) throws {
        let targetURL = url.standardizedFileURL
        let parentDir = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let tempName = ".\(targetURL.lastPathComponent).\(UUID().uuidString).tmp"
        let tempURL = parentDir.appendingPathComponent(tempName, isDirectory: false)
        let tempPath = tempURL.path
        let targetPath = targetURL.path

        let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        if fd < 0 {
            throw AtomicIOError.posixError(operation: "open", path: tempPath, errno: Darwin.errno)
        }

        var closed = false
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress, rawBuffer.count > 0 else {
                    return
                }
                var bytesWritten = 0
                while bytesWritten < rawBuffer.count {
                    let remaining = rawBuffer.count - bytesWritten
                    let written = Darwin.write(fd, baseAddress.advanced(by: bytesWritten), remaining)
                    if written < 0 {
                        if Darwin.errno == EINTR {
                            continue
                        }
                        throw AtomicIOError.posixError(operation: "write", path: tempPath, errno: Darwin.errno)
                    }
                    bytesWritten += written
                }
            }

            while Darwin.fsync(fd) != 0 {
                if Darwin.errno == EINTR {
                    continue
                }
                throw AtomicIOError.posixError(operation: "fsync", path: tempPath, errno: Darwin.errno)
            }

            if Darwin.close(fd) != 0 {
                closed = true
                throw AtomicIOError.posixError(operation: "close", path: tempPath, errno: Darwin.errno)
            }
            closed = true

            if Darwin.rename(tempPath, targetPath) != 0 {
                throw AtomicIOError.posixError(operation: "rename", path: targetPath, errno: Darwin.errno)
            }
        } catch {
            if !closed {
                _ = Darwin.close(fd)
            }
            _ = Darwin.unlink(tempPath)
            throw error
        }
    }
}
