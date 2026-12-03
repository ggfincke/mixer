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
struct TapPlan: Equatable {
    let target: TapTarget
    // nil is a muted tap, which replays nothing & needs no output
    let deviceUID: String?
    let gain: Float

    func hasSameRoute(as other: TapPlan) -> Bool {
        target == other.target && deviceUID == other.deviceUID
    }
}

extension TapPlan {
    /// The tap an app needs: muted, or on its saved output, otherwise wherever it already plays.
    ///
    /// Nil when that comes to 100% on the app's own output, so it plays natively. `savedOutput` is the
    /// user's pick only while that device is connected, & `isHeld` keeps a mid-drag tap up at 100%.
    init?(settings: AppSettings, target: TapTarget, nativeOutput: String?, savedOutput: String?, isHeld: Bool) {
        if settings.muted {
            self.init(target: target, deviceUID: nil, gain: 0)
            return
        }
        guard let device = savedOutput ?? nativeOutput else { return nil }
        guard settings.volume != 1 || device != nativeOutput || isHeld else { return nil }
        self.init(target: target, deviceUID: device, gain: settings.volume)
    }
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
    private var loginItemStatus = SMAppService.mainApp.status
    private(set) var permissionDenied = false
    private(set) var tapErrors: [String: String] = [:]
    // rows kept listed while the popover is open, so one doesn't vanish under the cursor when its last
    // reason to show (a non-default setting) goes away; nil while the popover is closed
    private var pinnedRows: Set<String>?

    @ObservationIgnored private var taps: [String: AppTap] = [:]
    // app id -> the non-default output its processes were last seen on (a device picked inside the app);
    // remembered because an idle process reports no device at all
    @ObservationIgnored private var ownOutputs: [String: String] = [:]
    // one per process of every app w/ settings: an app that moves outputs on its own has to be replanned
    @ObservationIgnored private var outputListeners: [AudioObjectID: PropertyListener] = [:]
    // apps whose slider is mid-drag
    @ObservationIgnored private var adjusting: Set<String> = []
    // app id -> the plan whose tap last threw; not retried until it changes or the user touches the row
    @ObservationIgnored private var failedPlans: [String: TapPlan] = [:]
    @ObservationIgnored private var requestingPermission = false
    // the system prompt is asked for once per launch, whatever it answers
    @ObservationIgnored private var permissionRequestAnswered = false
    @ObservationIgnored private var permissionGranted = false

    private static let settingsKey = "appSettings"
    // 10 ms each: how long a replaced tap waits for a successor whose io hasn't started, which it won't
    // until the app next makes sound
    private static let handoverPolls = 200

    init() {
        let stored = UserDefaults.standard.data(forKey: Self.settingsKey)
            .flatMap { try? JSONDecoder().decode([String: AppSettings].self, from: $0) } ?? [:]
        settings = stored.filter { !Self.isEphemeral($0.key) }
        processes.onChange = { [weak self] in self?.reconcile() }
        outputs.onChange = { [weak self] in self?.reconcile() }
        reconcile()
    }

    // playing apps (incl. the linger window), the now-playing app while paused so it can be resumed from
    // here, any app w/ non-default settings so a muted app can be unmuted after it goes quiet, browsers
    // whose extension still lists tabs (e.g. one we muted), & rows pinned while the popover is open
    var visibleApps: [AudioApp] {
        let media = nowPlaying.info
        return processes.apps.filter {
            $0.isPlaying || media?.belongs(to: $0) == true || settings[$0.id] != nil
                || !browserTabs.tabs(for: $0.id).isEmpty || pinnedRows?.contains($0.id) == true
        }
    }

    // pins the rows on screen & refreshes state that can change behind our back in system settings
    func popoverOpened() {
        pinnedRows = nil
        pinnedRows = Set(visibleApps.map(\.id))
        loginItemStatus = SMAppService.mainApp.status
        if permissionDenied {
            recheckPermission()
        }
    }

    func popoverClosed() {
        pinnedRows = nil
        // a drag cut off by the popover closing never reports its end
        guard !adjusting.isEmpty else { return }
        adjusting = []
        saveSettings()
        reconcile()
    }

    func media(for app: AudioApp) -> NowPlayingInfo? {
        nowPlaying.info.flatMap { $0.belongs(to: app) ? $0 : nil }
    }

    func isExpanded(_ app: AudioApp) -> Bool {
        expandedBrowsers.contains(app.id)
    }

    func toggleExpanded(_ app: AudioApp) {
        if expandedBrowsers.remove(app.id) == nil {
            expandedBrowsers.insert(app.id)
        }
    }

    // the slider reads site memory rather than the tab's reported multiplier so it doesn't lag a round
    // trip. pages w/o a host (file:, data:, blob:) have no site memory, so theirs is the tab's own
    func tabVolume(for tab: BrowserTab) -> Float {
        tab.host.isEmpty ? tab.volume : browserTabs.volume(forHost: tab.host)
    }

    func settings(for app: AudioApp) -> AppSettings {
        settings[app.id] ?? AppSettings()
    }

    func update(_ app: AudioApp, _ change: (inout AppSettings) -> Void) {
        let old = settings(for: app)
        var updated = old
        change(&updated)
        // touching a row is the cue to retry a tap that failed
        let retry = failedPlans.removeValue(forKey: app.id) != nil
        guard updated != old || retry else { return }
        settings[app.id] = updated.isDefault ? nil : updated
        pinnedRows?.insert(app.id)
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
        let durable = settings.filter { !Self.isEphemeral($0.key) }
        if let data = try? JSONEncoder().encode(durable) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
    }

    // a "pid:<n>" id names one process, not an app: its settings live in memory only & die w/ the
    // process, since the pid can come back as something unrelated
    private static func isEphemeral(_ id: String) -> Bool {
        id.hasPrefix("pid:")
    }

    // registered counts as on even while macOS still wants the user to approve it
    var launchAtLogin: Bool {
        loginItemStatus == .enabled || loginItemNeedsApproval
    }

    var loginItemNeedsApproval: Bool {
        loginItemStatus == .requiresApproval
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("%@", "Mixer: launch at login change failed: \(error)")
        }
        loginItemStatus = SMAppService.mainApp.status
    }

    // where an app plays w/o us: the device its processes picked themselves, otherwise the default
    private func nativeOutput(of app: AudioApp) -> String? {
        if let inUse = outputs.outputInUse(by: app.processObjects) {
            ownOutputs[app.id] = inUse == outputs.defaultUID ? nil : inUse
        }
        if let own = ownOutputs[app.id], outputs.contains(uid: own) { return own }
        return outputs.defaultUID
    }

    // gathers what an app's plan depends on from the hal & the model's own state
    private func plan(for app: AudioApp) -> TapPlan? {
        let appSettings = settings(for: app)
        // a muted tap needs no output, so the hal isn't asked where the app plays
        let native = appSettings.muted ? nil : nativeOutput(of: app)
        let saved = appSettings.outputUID.flatMap { outputs.contains(uid: $0) ? $0 : nil }
        let held = adjusting.contains(app.id) && taps[app.id] != nil
        return TapPlan(settings: appSettings, target: app.tapTarget, nativeOutput: native, savedOutput: saved, isHeld: held)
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
        forgetGoneApps()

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
        failedPlans = failedPlans.filter { plans[$0.key] != nil }
    }

    private func forgetGoneApps() {
        let liveIDs = Set(processes.apps.map(\.id))
        ownOutputs = ownOutputs.filter { liveIDs.contains($0.key) }
        for id in settings.keys where Self.isEphemeral(id) && !liveIDs.contains(id) {
            settings[id] = nil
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
        // a tap that threw is left alone until its target or output changes; each attempt can mute the
        // app for a moment
        if let failed = failedPlans[id], failed.hasSameRoute(as: plan) { return }
        do {
            let replacement = try AppTap(target: plan.target, deviceUID: plan.deviceUID, gain: plan.gain)
            taps[id] = replacement
            tapErrors[id] = nil
            failedPlans[id] = nil
            if let current {
                // fades the outgoing tap out when the app was just muted
                current.gain.set(plan.gain)
                retire(current, replacedBy: replacement)
            }
        } catch {
            current?.stop()
            taps[id] = nil
            tapErrors[id] = "\(error)"
            failedPlans[id] = plan
            NSLog("%@", "Mixer: tap for \(id) failed: \(error)")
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
    // cached for the life of the process because reading the status is an xpc round trip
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
            // an answer of "no" w/o a prompt leaves the status unknown; asking again on every reconcile
            // would loop, so the banner's settings button is the way forward from there
            guard !requestingPermission, !permissionRequestAnswered else { return false }
            requestingPermission = true
            AudioCapturePermission.request { [weak self] granted in
                guard let self else { return }
                requestingPermission = false
                permissionRequestAnswered = true
                permissionGranted = granted
                permissionDenied = !granted
                reconcile()
            }
            return false
        }
    }

    // re-reads the grant; the banner clears as soon as it's there, whether or not any app wants a tap
    func recheckPermission() {
        permissionGranted = AudioCapturePermission.status == .authorized
        if permissionGranted {
            permissionDenied = false
        }
        reconcile()
    }
}
