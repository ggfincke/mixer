// Tests/MixerTests/NowPlayingTests.swift
// merging the adapter's full payloads & diffs into one now-playing item

import Foundation
import Testing
@testable import Mixer

private func line(_ json: String) -> Data {
    Data(json.utf8)
}

// no adapter is bundled under the test runner, so this never launches perl
@MainActor
@Test func diffsPatchTheCurrentItem() throws {
    let nowPlaying = NowPlaying()
    nowPlaying.apply(line("""
    {"type":"data","diff":false,"payload":{"bundleIdentifier":"com.spotify.client","title":"One","artist":"A","album":"B","playing":true}}
    """))
    var info = try #require(nowPlaying.info)
    #expect(info.title == "One")
    #expect(info.subtitle == "A – B")
    #expect(info.isPlaying)

    nowPlaying.apply(line(#"{"type":"data","diff":true,"payload":{"title":"Two","playing":false}}"#))
    info = try #require(nowPlaying.info)
    #expect(info.title == "Two")
    #expect(info.subtitle == "A – B")
    #expect(!info.isPlaying)

    // a key removed in a diff arrives as null
    nowPlaying.apply(line(#"{"type":"data","diff":true,"payload":{"artist":null}}"#))
    #expect(nowPlaying.info?.subtitle == "B")
}

@MainActor
@Test func fullPayloadReplacesTheItem() {
    let nowPlaying = NowPlaying()
    nowPlaying.apply(line(#"{"type":"data","diff":false,"payload":{"bundleIdentifier":"a","title":"One","artist":"A"}}"#))
    nowPlaying.apply(line(#"{"type":"data","diff":false,"payload":{"bundleIdentifier":"b","title":"Two"}}"#))
    #expect(nowPlaying.info?.bundleID == "b")
    #expect(nowPlaying.info?.subtitle == nil)

    nowPlaying.apply(line(#"{"type":"data","diff":false,"payload":{}}"#))
    #expect(nowPlaying.info == nil)
}
