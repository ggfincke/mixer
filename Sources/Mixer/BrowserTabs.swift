// Sources/Mixer/BrowserTabs.swift
// unix socket server fed by the browser extension relay: audible tabs per browser & per-tab commands

import Foundation
import Observation

struct BrowserTab: Identifiable, Equatable {
    let id: Int
    let title: String
    let host: String
    let favIconURL: URL?
    let isAudible: Bool
    let isMuted: Bool
    // multiplier the extension currently applies, 0...1
    let volume: Float

    init?(json: [String: Any]) {
        guard let id = json["id"] as? Int else { return nil }
        self.id = id
        title = json["title"] as? String ?? ""
        host = json["host"] as? String ?? ""
        favIconURL = (json["favIconUrl"] as? String).flatMap(URL.init(string:))
        isAudible = json["audible"] as? Bool ?? false
        isMuted = json["muted"] as? Bool ?? false
        volume = Float(json["volume"] as? Double ?? 1)
    }
}

@MainActor
@Observable
final class BrowserTabs {
    // listed tabs keyed by browser bundle id; a browser w/o a relay connection has no entry
    private(set) var tabs: [String: [BrowserTab]] = [:]
    // remembered volume per site host; absent means 100%
    private(set) var siteVolumes: [String: Float]

    // * must match socketPath in Sources/MixerBrowserHost/main.swift
    nonisolated static let socketURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Mixer/browser.sock")

    private static let siteVolumesKey = "siteVolumes"

    @ObservationIgnored private var acceptSource: DispatchSourceRead?
    @ObservationIgnored private var clients: [Int32: Client] = [:]

    private final class Client {
        let source: DispatchSourceRead
        var browser: String?
        var pending = Data()

        init(source: DispatchSourceRead) {
            self.source = source
        }
    }

    init() {
        siteVolumes = UserDefaults.standard.data(forKey: Self.siteVolumesKey)
            .flatMap { try? JSONDecoder().decode([String: Float].self, from: $0) } ?? [:]
        startListening()
    }

    func tabs(for browser: String) -> [BrowserTab] {
        tabs[browser] ?? []
    }

    func volume(forHost host: String) -> Float {
        siteVolumes[host] ?? 1
    }

    func setMuted(_ muted: Bool, tab: BrowserTab, browser: String) {
        send(["type": "mute", "tabId": tab.id, "muted": muted], to: browser)
    }

    // saved per site; other tabs on the same host catch up on their next snapshot
    func setVolume(_ volume: Float, tab: BrowserTab, browser: String) {
        if !tab.host.isEmpty {
            siteVolumes[tab.host] = volume == 1 ? nil : volume
            if let data = try? JSONEncoder().encode(siteVolumes) {
                UserDefaults.standard.set(data, forKey: Self.siteVolumesKey)
            }
        }
        send(["type": "volume", "tabId": tab.id, "volume": Double(volume)], to: browser)
    }

    private func startListening() {
        let path = Self.socketURL.path
        try? FileManager.default.createDirectory(at: Self.socketURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            bytes.withUnsafeBytes { buffer.copyMemory(from: $0) }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 4) == 0 else {
            NSLog("Mixer: browser socket failed: \(String(cString: strerror(errno)))")
            close(fd)
            return
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            MainActor.assumeIsolated { self?.add(client) }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        acceptSource = source
    }

    private func add(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 65536)
            let count = read(fd, &buffer, buffer.count)
            let chunk = count > 0 ? Data(buffer.prefix(count)) : nil
            MainActor.assumeIsolated {
                guard let self else { return }
                if let chunk {
                    self.receive(chunk, from: fd)
                } else {
                    self.remove(fd)
                }
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        clients[fd] = Client(source: source)
    }

    private func remove(_ fd: Int32) {
        guard let client = clients.removeValue(forKey: fd) else { return }
        client.source.cancel()
        // a browser reconnecting can briefly hold two relays; only the last one's tabs go away
        if let browser = client.browser, !clients.values.contains(where: { $0.browser == browser }) {
            tabs[browser] = nil
        }
    }

    private func receive(_ data: Data, from fd: Int32) {
        guard let client = clients[fd] else { return }
        client.pending.append(data)
        while let newline = client.pending.firstIndex(of: 0x0A) {
            let line = client.pending[client.pending.startIndex ..< newline]
            client.pending.removeSubrange(client.pending.startIndex ... newline)
            if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                handle(message, from: fd)
            }
        }
    }

    private func handle(_ message: [String: Any], from fd: Int32) {
        guard let client = clients[fd], let type = message["type"] as? String else { return }
        switch type {
        case "hello":
            client.browser = message["browser"] as? String
        case "tabs":
            guard let browser = client.browser, let list = message["tabs"] as? [[String: Any]] else { return }
            let parsed = list.compactMap(BrowserTab.init(json:))
            tabs[browser] = parsed.isEmpty ? nil : parsed
            // the extension only knows per-tab multipliers; site memory is reconciled from here
            for tab in parsed where abs(tab.volume - volume(forHost: tab.host)) > 0.001 {
                send(["type": "volume", "tabId": tab.id, "volume": Double(volume(forHost: tab.host))], to: fd)
            }
        default:
            break
        }
    }

    private func send(_ message: [String: Any], to browser: String) {
        for (fd, client) in clients where client.browser == browser {
            send(message, to: fd)
        }
    }

    private func send(_ message: [String: Any], to fd: Int32) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        let line = data + Data([0x0A])
        var offset = 0
        while offset < line.count {
            let written = line.withUnsafeBytes { write(fd, $0.baseAddress! + offset, line.count - offset) }
            guard written > 0 else {
                remove(fd)
                return
            }
            offset += written
        }
    }
}
