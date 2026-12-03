// Tests/MixerTests/SettingsAndPlanTests.swift
// saved settings decode & the rule for which apps get a tap

import Foundation
import Testing
@testable import Mixer

// the stored shape of UserDefaults' "appSettings"; a rename here silently resets every saved volume
@Test func savedSettingsDecode() throws {
    let json = """
    {
        "com.spotify.client": {"volume": 0.5, "muted": false, "outputUID": "BuiltInSpeakerDevice"},
        "com.google.Chrome": {"volume": 0.8, "muted": true}
    }
    """
    let settings = try JSONDecoder().decode([String: AppSettings].self, from: Data(json.utf8))

    let spotify = try #require(settings["com.spotify.client"])
    #expect(spotify.volume == 0.5)
    #expect(spotify.outputUID == "BuiltInSpeakerDevice")
    #expect(spotify.gain == 0.5)

    let chrome = try #require(settings["com.google.Chrome"])
    #expect(chrome.outputUID == nil)
    #expect(chrome.gain == 0)
    #expect(!chrome.isDefault)
    #expect(AppSettings().isDefault)
}

private let target = TapTarget.processes([42])

private func plan(
    _ settings: AppSettings,
    native: String? = "speakers",
    saved: String? = nil,
    held: Bool = false
) -> TapPlan? {
    TapPlan(settings: settings, target: target, nativeOutput: native, savedOutput: saved, isHeld: held)
}

// * apps at 100% on the output they already play to are never tapped
@Test func untouchedAppGetsNoTap() {
    #expect(plan(AppSettings()) == nil)
    #expect(plan(AppSettings(outputUID: "speakers"), saved: "speakers") == nil)
}

@Test func quietedAppReplaysOnItsOwnOutput() {
    #expect(plan(AppSettings(volume: 0.5)) == TapPlan(target: target, deviceUID: "speakers", gain: 0.5))
    // an app that picked its own device stays there rather than moving to the system default
    #expect(plan(AppSettings(volume: 0.5), native: "headset") == TapPlan(target: target, deviceUID: "headset", gain: 0.5))
}

@Test func savedOutputRoutesEvenAtFullVolume() {
    #expect(plan(AppSettings(outputUID: "dac"), saved: "dac") == TapPlan(target: target, deviceUID: "dac", gain: 1))
    // a disconnected pick arrives as nil and falls back to where the app plays
    #expect(plan(AppSettings(volume: 0.5, outputUID: "dac"), saved: nil) == TapPlan(target: target, deviceUID: "speakers", gain: 0.5))
}

@Test func mutedAppGetsAMutedTap() {
    #expect(plan(AppSettings(volume: 0.5, muted: true), native: nil) == TapPlan(target: target, deviceUID: nil, gain: 0))
}

@Test func dragHoldsTheTapAtFullVolume() {
    #expect(plan(AppSettings(), held: true) == TapPlan(target: target, deviceUID: "speakers", gain: 1))
}
