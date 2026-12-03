// Sources/MixerBrowserHost/main.swift
// native messaging relay launched by the browser: pumps chrome's stdio frames to mixer's unix socket & back

import AppKit
import Foundation

// * must match BrowserTabs.socketURL in Sources/Mixer/BrowserTabs.swift
let socketPath = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Mixer/browser.sock").path

// the browser spawned us, so the nearest regular app up the parent chain is the one to report
func browserBundleID() -> String? {
    var pid = getppid()
    for _ in 0 ..< 8 {
        if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
            return app.bundleIdentifier
        }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid > 1 else { return nil }
        pid = pid_t(info.pbi_ppid)
    }
    return nil
}

func connectToMixer() -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = socketPath.utf8CString
    guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        path.withUnsafeBytes { buffer.copyMemory(from: $0) }
    }
    let status = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard status == 0 else {
        close(fd)
        return nil
    }
    return fd
}

func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    var offset = 0
    while offset < data.count {
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress! + offset, data.count - offset) }
        guard written > 0 else { return false }
        offset += written
    }
    return true
}

func readExactly(_ handle: FileHandle, _ count: Int) -> Data? {
    var data = Data()
    while data.count < count {
        let chunk = handle.readData(ofLength: count - data.count)
        if chunk.isEmpty { return nil }
        data.append(chunk)
    }
    return data
}

// mixer isn't running: exit so the browser reports a disconnect & the extension retries later
guard let socketFD = connectToMixer() else { exit(1) }

let hello: [String: Any] = ["type": "hello", "browser": browserBundleID() ?? "unknown"]
guard let helloData = try? JSONSerialization.data(withJSONObject: hello), writeAll(socketFD, helloData + Data([0x0A])) else { exit(1) }

// browser -> mixer: each frame is a little-endian u32 length followed by json; forward as one line
let pump = Thread {
    let input = FileHandle.standardInput
    while let header = readExactly(input, 4) {
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        guard let payload = readExactly(input, Int(UInt32(littleEndian: length))) else { break }
        guard writeAll(socketFD, payload + Data([0x0A])) else { break }
    }
    exit(0)
}
pump.start()

// mixer -> browser: lines back into frames, on the main thread
let output = FileHandle.standardOutput
var pending = Data()
var buffer = [UInt8](repeating: 0, count: 65536)
while true {
    let count = read(socketFD, &buffer, buffer.count)
    guard count > 0 else { break }
    pending.append(contentsOf: buffer[0 ..< count])
    while let newline = pending.firstIndex(of: 0x0A) {
        let line = pending[pending.startIndex ..< newline]
        var length = UInt32(line.count).littleEndian
        let frame = Data(bytes: &length, count: 4) + line
        pending.removeSubrange(pending.startIndex ... newline)
        try? output.write(contentsOf: frame)
    }
}
exit(0)
