// Sources/Mixer/MixerModel.swift
// app state: per-app settings, persistence, launch at login & deciding which apps need a tap

import CoreAudio
import Foundation
import Observation
import ServiceManagement

struct AppSettings: Codable, Equatable {
    var volume: Float = 1
    var muted = false
    // nil follows the system default output
    var outputUID: String?

    var gain: Float { muted ? 0 : volume }
    var isDefault: Bool { self == AppSettings() }
}

// what one app's tap should capture, where it replays & how loud
private struct TapPlan {
    let target: TapTarget
    // nil is a muted tap, which replays nothing & needs no output
    let deviceUID: String?
    let gain: Float
}

@MainActor
@Observable
final class MixerModel {
    let processes = AudioProcessMonitor()
    let outputs = OutputDevices()
    let nowPlaying = NowPlaying()
    let browserTabs = BrowserTabs()

    private(set) var settings: [String: AppSettings]
    // browser rows whose tab list is open
    private(set) var expandedBrowsers: Set<String> = []
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    private(set) var permissionDenied = false
    private(set) var tapErrors: [String: String] = [:]

    @ObservationIgnored private var taps: [String: AppTap] = [:]
    // app id -> the non-default output its processes were last seen on (a device picked inside the app);
    // remembered because an idle process reports no device at all
    @ObservationIgnored private var ownOutputs: [String: String] = [:]
    // one per process of every app w/ settings: an app that moves outputs on its own has to be replanned
    @ObservationIgnored private var outputListeners: [AudioObjectID: PropertyListener] = [:]
    // apps whose slider is mid-drag
    @ObservationIgnored private var adjusting: Set<String> = []
    @ObservationIgnored private var requestingPermission = false
    @ObservationIgnored private var permissionGranted = false

    private static let settingsKey = "appSettings"
    // 10 ms each: how long a replaced tap waits for a successor whose io hasn't started, which it won't
    // until the app next makes sound
    private static let handoverPolls = 200

    init() {
        settings = UserDefaults.standard.data(forKey: Self.settingsKey)
            .flatMap { try? JSONDecoder().decode([String: AppSettings].self, from: $0) } ?? [:]
        processes.onChange = { [weak self] in self?.reconcile() }
        outputs.onChange = { [weak self] in self?.reconcile() }
        reconcile()
    }

    // playing apps (incl. the linger window), the now-playing app while paused so it can be resumed from
    // here, any app w/ non-default settings so a muted app can be unmuted after it goes quiet, & browsers
    // whose extension still lists tabs (e.g. one we muted)
    var visibleApps: [AudioApp] {
        let media = nowPlaying.info
        return processes.apps.filter {
            $0.isPlaying || media?.belongs(to: $0) == true || settings[$0.id] != nil || !tabs(for: $0).isEmpty
        }
    }

    func media(for app: AudioApp) -> NowPlayingInfo? {
        nowPlaying.info.flatMap { $0.belongs(to: app) ? $0 : nil }
    }

    func tabs(for app: AudioApp) -> [BrowserTab] {
        browserTabs.tabs(for: app.id)
    }

    func isExpanded(_ app: AudioApp) -> Bool {
        expandedBrowsers.contains(app.id)
    }

    func toggleExpanded(_ app: AudioApp) {
        if expandedBrowsers.remove(app.id) == nil {
            expandedBrowsers.insert(app.id)
        }
    }

    // the slider reads site memory rather than the tab's reported multiplier so it doesn't lag a round trip
    func tabVolume(for tab: BrowserTab) -> Float {
        browserTabs.volume(forHost: tab.host)
    }

    func setTabVolume(_ volume: Float, tab: BrowserTab, in app: AudioApp) {
        browserTabs.setVolume(volume, tab: tab, browser: app.id)
    }

    func setTabMuted(_ muted: Bool, tab: BrowserTab, in app: AudioApp) {
        browserTabs.setMuted(muted, tab: tab, browser: app.id)
    }

    func settings(for app: AudioApp) -> AppSettings {
        settings[app.id] ?? AppSettings()
    }

    func update(_ app: AudioApp, _ change: (inout AppSettings) -> Void) {
        let old = settings(for: app)
        var updated = old
        change(&updated)
        guard updated != old else { return }
        settings[app.id] = updated.isDefault ? nil : updated
        let isDragging = adjusting.contains(app.id)
        if !isDragging {
            saveSettings()
        }
        // a volume-only change on a tap that stays up just moves its gain; anything else is replanned
        let volumeOnly = updated.muted == old.muted && updated.outputUID == old.outputUID
        if volumeOnly, isDragging || updated.volume != 1, let tap = taps[app.id], tap.deviceUID != nil {
            tap.gain.set(updated.volume)
        } else {
            reconcile()
        }
    }

    // a slider drag in progress keeps its tap through the 100% snap, where it would otherwise be dropped
    // & rebuilt a moment later, & writes settings once when it ends rather than on every tick
    func setAdjusting(_ isAdjusting: Bool, _ app: AudioApp) {
        if isAdjusting {
            adjusting.insert(app.id)
        } else if adjusting.remove(app.id) != nil {
            saveSettings()
            reconcile()
        }
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("Mixer: launch at login change failed: \(error)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // where an app plays w/o us: the device its processes picked themselves, otherwise the default
    private func nativeOutput(of app: AudioApp) -> String? {
        if let inUse = outputs.outputInUse(by: app.processObjects) {
            ownOutputs[app.id] = inUse == outputs.defaultUID ? nil : inUse
        }
        if let own = ownOutputs[app.id], outputs.contains(uid: own) { return own }
        return outputs.defaultUID
    }

    // the tap an app needs: muted, or on its saved device when connected, otherwise wherever it already
    // plays. nil when that comes to 100% on its own output, so it plays natively
    private func plan(for app: AudioApp) -> TapPlan? {
        let appSettings = settings(for: app)
        if appSettings.muted {
            return TapPlan(target: app.tapTarget, deviceUID: nil, gain: 0)
        }
        guard let native = nativeOutput(of: app) else { return nil }
        let device = appSettings.outputUID.flatMap { outputs.contains(uid: $0) ? $0 : nil } ?? native
        let held = adjusting.contains(app.id) && taps[app.id] != nil
        guard appSettings.volume != 1 || device != native || held else { return nil }
        return TapPlan(target: app.tapTarget, deviceUID: device, gain: appSettings.volume)
    }

    private func watchOutputs(of processObjects: Set<AudioObjectID>) {
        outputListeners = outputListeners.filter { processObjects.contains($0.key) }
        for object in processObjects where outputListeners[object] == nil {
            outputListeners[object] = PropertyListener(
                object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput
            ) { [weak self] in self?.reconcile() }
        }
    }

    // * an app only gets a tap while it differs from "100% on the output it already plays to"; untouched
    // apps are skipped outright & play natively
    private func reconcile() {
        var plans: [String: TapPlan] = [:]
        var watched = Set<AudioObjectID>()
        for app in processes.apps where settings[app.id] != nil || adjusting.contains(app.id) {
            watched.formUnion(app.processObjects)
            plans[app.id] = plan(for: app)
        }
        watchOutputs(of: watched)
        let liveIDs = Set(processes.apps.map(\.id))
        ownOutputs = ownOutputs.filter { liveIDs.contains($0.key) }

        if !plans.isEmpty, !ensurePermission() {
            plans = [:]
        }

        for (id, tap) in taps where plans[id] == nil {
            tap.stop()
            taps[id] = nil
        }
        for (id, plan) in plans {
            apply(plan, to: id)
        }
        for id in tapErrors.keys where plans[id] == nil {
            tapErrors[id] = nil
        }
    }

    // moves one app's tap onto its plan w/o the app ever playing untapped (i.e. at 100%) in between
    private func apply(_ plan: TapPlan, to id: String) {
        let current = taps[id]
        if let current, current.deviceUID == plan.deviceUID {
            current.gain.set(plan.gain)
            // same output (or still muted): repoint the live tap in place rather than build another one
            if current.target == plan.target || (try? current.retarget(plan.target)) != nil { return }
        }
        do {
            let replacement = try AppTap(target: plan.target, deviceUID: plan.deviceUID, gain: plan.gain)
            taps[id] = replacement
            tapErrors[id] = nil
            if let current {
                // fades the outgoing tap out when the app was just muted
                current.gain.set(plan.gain)
                retire(current, replacedBy: replacement)
            }
        } catch {
            current?.stop()
            taps[id] = nil
            tapErrors[id] = "\(error)"
            NSLog("Mixer: tap for \(id) failed: \(error)")
        }
    }

    // * a replaced tap stays up until its successor has taken over: a new tap's io needs tens of ms to
    // start, & stopping the old one first would let the app through at full volume. the two overlap briefly
    private func retire(_ old: AppTap, replacedBy replacement: AppTap) {
        Task {
            var polls = 0
            while !replacement.hasTakenOver, polls < Self.handoverPolls {
                try? await Task.sleep(for: .milliseconds(10))
                polls += 1
            }
            try? await Task.sleep(for: .milliseconds(20))
            old.stop()
        }
    }

    // returns true once audio capture is granted; kicks off the system prompt the first time. a grant is
    // cached for the life of the process (the status read is an xpc round trip, & a revoke kills taps anyway)
    private func ensurePermission() -> Bool {
        if permissionGranted { return true }
        switch AudioCapturePermission.status {
        case .authorized:
            permissionGranted = true
            permissionDenied = false
            return true
        case .denied:
            permissionDenied = true
            return false
        case .unknown:
            guard !requestingPermission else { return false }
            requestingPermission = true
            AudioCapturePermission.request { [weak self] granted in
                guard let self else { return }
                requestingPermission = false
                permissionGranted = granted
                permissionDenied = !granted
                reconcile()
            }
            return false
        }
    }

    func recheckPermission() {
        permissionGranted = false
        reconcile()
    }
}
