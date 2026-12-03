// Sources/Mixer/BrowserTabs.swift
// unix socket server fed by the browser extension relays: audible tabs per browser & per-tab commands

import Foundation
import MixerWire
import Observation

struct BrowserTab: Identifiable {
    let id: Int
    let title: String
    let host: String
    let favIconURL: URL?
    let isMuted: Bool
    // from a private window; its site volume is never written to disk
    let isIncognito: Bool
    // multiplier the extension currently applies, 0...1
    let volume: Float

    init?(json: [String: Any]) {
        guard let id = json["id"] as? Int else { return nil }
        self.id = id
        title = json["title"] as? String ?? ""
        host = json["host"] as? String ?? ""
        favIconURL = (json["favIconUrl"] as? String).flatMap(URL.init(string:))
        isMuted = json["muted"] as? Bool ?? false
        isIncognito = json["incognito"] as? Bool ?? false
        volume = Float(json["volume"] as? Double ?? 1)
    }
}

@MainActor
@Observable
final class BrowserTabs {
    // listed tabs keyed by browser bundle id, merged across its profiles; a browser w/o a relay has no entry
    private(set) var tabs: [String: [BrowserTab]] = [:]
    // remembered volume per site host; absent means 100%. changes made from private windows live only here
    private(set) var siteVolumes: [String: Float]

    private static let siteVolumesKey = "siteVolumes"
    // a client holding this much w/o a newline isn't speaking the protocol
    private static let maxPendingBytes = 1 << 20
    // a slider drag yields a value per mouse move; each tab gets at most one send per interval
    private static let volumeSendInterval = Duration.milliseconds(50)

    // the part of siteVolumes that is on disk
    @ObservationIgnored private var savedVolumes: [String: Float]
    @ObservationIgnored private var acceptSource: DispatchSourceRead?
    @ObservationIgnored private var clients: [Int32: Client] = [:]
    @ObservationIgnored private var readBuffer = [UInt8](repeating: 0, count: 65536)
    @ObservationIgnored private var isFlushScheduled = false

    /// One relay connection, which is one browser profile.
    private final class Client {
        let fd: Int32
        let source: DispatchSourceRead
        var browser: String?
        var pending = Data()
        var tabs: [BrowserTab] = []
        // newest volume waiting to go out, per tab id
        var queuedVolumes: [Int: Float] = [:]
        // last volume sent, per tab id; snapshots lag behind commands, so a value is never sent twice
        var sentVolumes: [Int: Float] = [:]

        init(fd: Int32, source: DispatchSourceRead) {
            self.fd = fd
            self.source = source
        }
    }

    init() {
        savedVolumes = UserDefaults.standard.data(forKey: Self.siteVolumesKey)
            .flatMap { try? JSONDecoder().decode([String: Float].self, from: $0) } ?? [:]
        siteVolumes = savedVolumes
        startListening()
    }

    func tabs(for browser: String) -> [BrowserTab] {
        tabs[browser] ?? []
    }

    func volume(forHost host: String) -> Float {
        siteVolumes[host] ?? 1
    }

    func setMuted(_ muted: Bool, tab: BrowserTab, browser: String) {
        for client in owners(of: tab, in: browser) {
            send(["type": "mute", "tabId": tab.id, "muted": muted], to: client)
        }
    }

    // remembered per site; other tabs on the same host catch up on their next snapshot
    func setVolume(_ volume: Float, tab: BrowserTab, browser: String) {
        if !tab.host.isEmpty {
            let remembered: Float? = volume == 1 ? nil : volume
            siteVolumes[tab.host] = remembered
            if !tab.isIncognito {
                savedVolumes[tab.host] = remembered
                if let data = try? JSONEncoder().encode(savedVolumes) {
                    UserDefaults.standard.set(data, forKey: Self.siteVolumesKey)
                }
            }
        }
        for client in owners(of: tab, in: browser) {
            client.queuedVolumes[tab.id] = volume
        }
        scheduleVolumeFlush()
    }

    // * tab ids are unique within a browser session, so only the profile that listed a tab matches.
    // a reconnecting profile can briefly hold two relays, & then both get the command
    private func owners(of tab: BrowserTab, in browser: String) -> [Client] {
        clients.values.filter { client in
            client.browser == browser && client.tabs.contains { $0.id == tab.id }
        }
    }

    // the extension only knows per-tab multipliers, so site memory is pushed from here. tabs w/o a host
    // (file:, data:, blob:) have no site memory & keep whatever they were set to
    private func reconcileVolumes(of client: Client) {
        for tab in client.tabs where !tab.host.isEmpty {
            let remembered = volume(forHost: tab.host)
            if abs(tab.volume - remembered) > 0.001 {
                client.queuedVolumes[tab.id] = remembered
            }
        }
        if !client.queuedVolumes.isEmpty {
            scheduleVolumeFlush()
        }
    }

    // every volume goes out through the queue, so a drag is throttled & its final value still lands
    private func scheduleVolumeFlush() {
        guard !isFlushScheduled else { return }
        isFlushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: Self.volumeSendInterval)
            self?.flushVolumes()
        }
    }

    private func flushVolumes() {
        isFlushScheduled = false
        for client in clients.values {
            let queued = client.queuedVolumes
            client.queuedVolumes.removeAll()
            for (tabID, volume) in queued where client.sentVolumes[tabID] != volume {
                client.sentVolumes[tabID] = volume
                let message: [String: Any] = ["type": "volume", "tabId": tabID, "volume": Double(volume)]
                guard send(message, to: client) else { break }
            }
        }
    }

    private func startListening() {
        let path = socketURL.path
        let directory = socketURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // owner only, here & on the socket: whoever can connect can list & control tabs
        chmod(directory.path, 0o700)
        guard !Self.isServed(path) else {
            NSLog("Mixer: another instance is serving the browser socket, leaving it alone")
            return
        }
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        // nothing can connect before listen, so the socket is never reachable w/ wider permissions
        guard
            withSocketAddress(path, { bind(fd, $0, $1) }) == 0,
            chmod(path, 0o600) == 0,
            Darwin.listen(fd, 4) == 0
        else {
            NSLog("%@", "Mixer: browser socket failed: \(String(cString: strerror(errno)))")
            close(fd)
            return
        }
        setNonBlocking(fd)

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

    // a stale socket file refuses connections; one that accepts belongs to a running instance
    private static func isServed(_ path: String) -> Bool {
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { return false }
        defer { close(probe) }
        return withSocketAddress(path) { connect(probe, $0, $1) } == 0
    }

    private func add(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // the kernel buffer is the outbound queue; the 8 KB default is small for a many-tab reconcile
        var sendBufferSize: Int32 = 65536
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBufferSize, socklen_t(MemoryLayout<Int32>.size))
        setNonBlocking(fd)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.readAvailable(from: fd) }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        clients[fd] = Client(fd: fd, source: source)
    }

    private func remove(_ client: Client) {
        guard clients.removeValue(forKey: client.fd) != nil else { return }
        client.source.cancel()
        if let browser = client.browser {
            publishTabs(for: browser)
        }
    }

    private func readAvailable(from fd: Int32) {
        guard let client = clients[fd] else { return }
        var failure: Int32 = 0
        let count = readBuffer.withUnsafeMutableBytes { buffer in
            let count = read(fd, buffer.baseAddress, buffer.count)
            failure = errno
            return count
        }
        if count > 0 {
            client.pending.append(contentsOf: readBuffer[..<count])
            receive(from: client)
        } else if count == 0 || (failure != EINTR && failure != EAGAIN) {
            remove(client)
        }
        // interrupted or drained: the source fires again when there is more to read
    }

    private func receive(from client: Client) {
        for line in client.pending.popLines() {
            if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                handle(message, from: client)
            }
        }
        if client.pending.count > Self.maxPendingBytes {
            remove(client)
        }
    }

    private func handle(_ message: [String: Any], from client: Client) {
        switch message["type"] as? String {
        case "hello":
            // the relay says it once; a connection never changes browsers
            guard client.browser == nil else { return }
            client.browser = message["browser"] as? String
        case "tabs":
            guard let browser = client.browser, let list = message["tabs"] as? [[String: Any]] else { return }
            client.tabs = list.compactMap(BrowserTab.init(json:))
            publishTabs(for: browser)
            reconcileVolumes(of: client)
        default:
            break
        }
    }

    // a browser's list is every profile's snapshot, in fd order so rows hold their place. two relays
    // of a reconnecting profile list the same tabs for a moment, so ids are deduplicated
    private func publishTabs(for browser: String) {
        var seen: Set<Int> = []
        let merged = clients.values
            .filter { $0.browser == browser }
            .sorted { $0.fd < $1.fd }
            .flatMap(\.tabs)
            .filter { seen.insert($0.id).inserted }
        tabs[browser] = merged.isEmpty ? nil : merged
    }

    // ! never blocks the main thread: a relay that stopped reading fails the write & is dropped.
    // returns false when that happened
    @discardableResult
    private func send(_ message: [String: Any], to client: Client) -> Bool {
        guard
            let data = try? JSONSerialization.data(withJSONObject: message),
            writeAll(client.fd, data + Data([0x0A]))
        else {
            remove(client)
            return false
        }
        return true
    }
}

private func setNonBlocking(_ fd: Int32) {
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
}
