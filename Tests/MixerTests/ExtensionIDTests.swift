// Tests/MixerTests/ExtensionIDTests.swift
// the native-messaging manifest must allow the id chrome gives the unpacked extension

import Foundation
import Testing
@testable import Mixer

// expected id computed outside swift: base64 -D | shasum -a 256 | cut -c1-32 | tr '0-9a-f' 'a-p'
@Test func extensionIDMatchesChromesDerivation() throws {
    let manifestURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Extension/manifest.json")
    let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
    let key = try #require(manifest?["key"] as? String)
    #expect(BrowserSetup.extensionID(forKey: key) == "gjmhbablipngbiglgapllojblakgpphj")
}
