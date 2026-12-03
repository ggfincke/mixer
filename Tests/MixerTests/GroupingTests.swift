// Tests/MixerTests/GroupingTests.swift
// which processes an app's tap captures

import Testing
@testable import Mixer

private func app(_ id: String) -> AudioApp {
    AudioApp(id: id, name: id, icon: nil, processObjects: [], isPlaying: false)
}

// the bundle-id target is macOS 26+; older systems always use the process list
private let bundleTargets: Bool = if #available(macOS 26, *) { true } else { false }

@Test(.enabled(if: bundleTargets)) func helpersOfTheAppTapByBundleID() {
    var chrome = app("com.google.Chrome")
    chrome.add(10, bundleID: "com.google.Chrome", isRunning: false, claimsBundleIDs: true)
    chrome.add(11, bundleID: "com.google.Chrome.helper", isRunning: true, claimsBundleIDs: true)
    #expect(chrome.isPlaying)
    #expect(chrome.tapTarget == .bundleIDs(["com.google.Chrome", "com.google.Chrome.helper"]))
}

// a lookalike prefix isn't a helper: com.google.Chromebook is not under com.google.Chrome
@Test func lookalikeBundleIDForcesAProcessList() {
    var chrome = app("com.google.Chrome")
    chrome.add(10, bundleID: "com.google.Chrome", isRunning: false, claimsBundleIDs: true)
    chrome.add(11, bundleID: "com.google.Chromebook", isRunning: false, claimsBundleIDs: true)
    #expect(chrome.tapTarget == .processes([10, 11]))
}

// a shared service like com.apple.WebKit.GPU w/ no owning app must not tap every app using that id
@Test func unownedProcessNeverClaimsItsBundleID() {
    var webkit = app("com.apple.WebKit.GPU")
    webkit.add(20, bundleID: "com.apple.WebKit.GPU", isRunning: true, claimsBundleIDs: false)
    #expect(webkit.tapTarget == .processes([20]))
}

@Test func foreignHelperForcesAProcessList() {
    var safari = app("com.apple.Safari")
    safari.add(30, bundleID: "com.apple.Safari", isRunning: false, claimsBundleIDs: true)
    safari.add(31, bundleID: "com.apple.WebKit.GPU", isRunning: true, claimsBundleIDs: true)
    #expect(safari.tapTarget == .processes([30, 31]))
}
