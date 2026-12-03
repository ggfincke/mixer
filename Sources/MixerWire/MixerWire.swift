// Sources/MixerWire/MixerWire.swift
// unix socket plumbing shared by the app's server & the browser relay: path, address, write loop & line splitting

import Foundation

/// Where the app listens and each relay connects.
public let socketURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Mixer/browser.sock")

/// Calls `body` with `path` as a unix socket address, in the shape `bind` and `connect` take.
///
/// Returns nil without calling `body` when the path doesn't fit in `sun_path`.
public func withSocketAddress<Result>(
    _ path: String,
    _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result
) -> Result? {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let bytes = path.utf8CString
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        bytes.withUnsafeBytes { buffer.copyMemory(from: $0) }
    }
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
}

/// Writes all of `data` to `fd`, retrying when a signal interrupts the call.
///
/// Any other failure returns false. On a non-blocking descriptor that includes a full buffer,
/// and part of `data` may already have gone out.
public func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let written = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
            if written > 0 {
                offset += written
            } else if written == 0 || errno != EINTR {
                return false
            }
        }
        return true
    }
}

extension Data {
    /// Removes every complete newline-terminated line from the front and returns them without the newline.
    ///
    /// A trailing partial line stays in place for the next read to finish.
    public mutating func popLines() -> [Data] {
        var lines: [Data] = []
        var lineStart = startIndex
        while let newline = self[lineStart...].firstIndex(of: 0x0A) {
            lines.append(subdata(in: lineStart ..< newline))
            lineStart = newline + 1
        }
        removeSubrange(startIndex ..< lineStart)
        return lines
    }
}
