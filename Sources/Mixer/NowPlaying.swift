// Sources/Mixer/NowPlaying.swift
// streams the system now-playing item via the bundled mediaremote-adapter & sends playback commands

import AppKit
import Observation

struct NowPlayingInfo {
    let bundleID: String
    // set when a helper reports for its app (e.g. a web view inside a browser)
    let parentBundleID: String?
    let title: String
    let subtitle: String?
    let isPlaying: Bool
    let artwork: NSImage?

    func belongs(to app: AudioApp) -> Bool {
        bundleID == app.id || parentBundleID == app.id
    }
}

// ! mediaremote is private & locked to entitled processes since macOS 15.4; the adapter reaches it through
// /usr/bin/perl. if a future macOS breaks that, `info` just stays nil and the mixer keeps working
@MainActor
@Observable
final class NowPlaying {
    private(set) var info: NowPlayingInfo?

    enum Command: Int {
        case togglePlayPause = 2
        case nextTrack = 4
    }

    private static let initialRestartDelay: TimeInterval = 2
    private static let maxRestartDelay: TimeInterval = 60

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var pending = Data()
    // merged stream state; the adapter sends diffs after the first full payload
    @ObservationIgnored private var payload: [String: Any] = [:]
    @ObservationIgnored private var artwork: NSImage?
    // wait before the next relaunch; doubles per exit up to the cap so a broken adapter can't relaunch in
    // a tight loop, & resets once a run produces output
    @ObservationIgnored private var restartDelay = NowPlaying.initialRestartDelay

    private let adapter: (script: String, framework: String)? = {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let script = resources.appendingPathComponent("mediaremote-adapter.pl").path
        let framework = resources.appendingPathComponent("MediaRemoteAdapter.framework").path
        let files = FileManager.default
        guard files.fileExists(atPath: script), files.fileExists(atPath: framework) else { return nil }
        return (script, framework)
    }()

    init() {
        start()
        // w/o this the child lingers after quit until its next write to the closed pipe
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    func send(_ command: Command) {
        try? adapterProcess(["send", String(command.rawValue)])?.run()
    }

    /// Builds a perl invocation of the adapter with the given trailing arguments, or nil when it isn't bundled.
    private func adapterProcess(_ arguments: [String]) -> Process? {
        guard let adapter else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [adapter.script, adapter.framework] + arguments
        // * minimal environment: an inherited PERL5LIB or PERL5OPT would load arbitrary code into the child
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]
        return process
    }

    private func start() {
        guard let process = adapterProcess(["stream", "--debounce=100"]) else { return }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        // main queue (not a Task) keeps chunks in order
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            // ! empty data means EOF, & the handler keeps firing on a closed pipe until it is cleared
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.consume(data) } }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.adapterExited() } }
        }

        do {
            try process.run()
            self.process = process
        } catch {
            NSLog("%@", "Mixer: now playing adapter failed to launch: \(error)")
        }
    }

    // clears the dead run's state right away so the card doesn't show a stale track through the backoff,
    // then relaunches after the current delay
    private func adapterExited() {
        process?.standardOutput.flatMap { $0 as? Pipe }?.fileHandleForReading.readabilityHandler = nil
        process = nil
        pending.removeAll()
        payload.removeAll()
        artwork = nil
        info = nil

        let delay = restartDelay
        restartDelay = min(restartDelay * 2, Self.maxRestartDelay)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.start() }
        }
    }

    private func stop() {
        // dropped first so the exit doesn't schedule a relaunch
        process?.terminationHandler = nil
        process?.terminate()
        process = nil
    }

    private func consume(_ data: Data) {
        // a chunk can still be queued behind the exit of the run that wrote it
        guard process != nil else { return }
        restartDelay = Self.initialRestartDelay
        pending.append(data)
        while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
            let line = pending[pending.startIndex ..< newline]
            pending.removeSubrange(pending.startIndex ... newline)
            apply(line)
        }
    }

    // merges one stream line into the current item; a full payload replaces it, a diff patches it
    func apply(_ line: Data) {
        guard
            let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let update = message["payload"] as? [String: Any]
        else { return }

        if (message["diff"] as? Bool) != true {
            payload = [:]
            artwork = nil
        }
        for (key, value) in update {
            payload[key] = value is NSNull ? nil : value
        }
        if update.keys.contains("artworkData") {
            artwork = (payload["artworkData"] as? String)
                .flatMap { Data(base64Encoded: $0) }
                .flatMap(NSImage.init(data:))
        }

        guard let bundleID = payload["bundleIdentifier"] as? String, let title = payload["title"] as? String else {
            info = nil
            return
        }
        let subtitle = [payload["artist"], payload["album"]]
            .compactMap { $0 as? String }
            .filter { !$0.isEmpty }
            .joined(separator: " – ")
        info = NowPlayingInfo(
            bundleID: bundleID,
            parentBundleID: payload["parentApplicationBundleIdentifier"] as? String,
            title: title,
            subtitle: subtitle.isEmpty ? nil : subtitle,
            isPlaying: payload["playing"] as? Bool ?? false,
            artwork: artwork
        )
    }
}
