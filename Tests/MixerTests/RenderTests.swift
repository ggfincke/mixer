// Tests/MixerTests/RenderTests.swift
// the io block's channel mapping, gain ramp & soft limiter

import CoreAudio
import Testing
@testable import Mixer

/// Runs `render` over one interleaved stereo tap buffer into output buffers of the given channel counts.
private func run(left: [Float], right: [Float], outputChannels: [Int], gain: GainControl) -> [[Float]] {
    let frames = left.count
    var interleaved = zip(left, right).flatMap { [$0, $1] }
    let input = AudioBufferList.allocate(maximumBuffers: 1)
    defer { free(input.unsafeMutablePointer) }

    let output = AudioBufferList.allocate(maximumBuffers: outputChannels.count)
    defer { free(output.unsafeMutablePointer) }
    let storage = outputChannels.map { UnsafeMutablePointer<Float>.allocate(capacity: frames * $0) }
    defer { storage.forEach { $0.deallocate() } }
    for (index, channels) in outputChannels.enumerated() {
        output[index] = AudioBuffer(
            mNumberChannels: UInt32(channels),
            mDataByteSize: UInt32(frames * channels * MemoryLayout<Float>.size),
            mData: storage[index]
        )
    }

    interleaved.withUnsafeMutableBufferPointer { samples in
        input[0] = AudioBuffer(
            mNumberChannels: 2,
            mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.size),
            mData: samples.baseAddress
        )
        render(input: input.unsafePointer, output: output.unsafeMutablePointer, skipInputs: 0, gain: gain)
    }
    return zip(storage, outputChannels).map { Array(UnsafeBufferPointer(start: $0, count: frames * $1)) }
}

@Test func stereoGoesToTheFirstTwoChannelsOnly() {
    let out = run(left: [0.1, 0.2], right: [0.3, 0.4], outputChannels: [4], gain: GainControl(1))
    #expect(out[0] == [0.1, 0.3, 0, 0, 0.2, 0.4, 0, 0])
}

@Test func monoDeviceGetsTheMixdown() {
    let out = run(left: [0.2, 0.6], right: [0.4, 0], outputChannels: [1], gain: GainControl(1))
    #expect(out[0].map { ($0 * 1000).rounded() / 1000 } == [0.3, 0.3])
}

@Test func splitOutputBuffersEachGetTheirChannel() {
    let out = run(left: [0.5], right: [0.25], outputChannels: [1, 1], gain: GainControl(1))
    #expect(out[0] == [0.5])
    #expect(out[1] == [0.25])
}

// a gain change fades across the next buffer instead of jumping, then holds
@Test func gainChangeRampsWithinOneBuffer() {
    let gain = GainControl(1)
    gain.set(0)
    let ones = [Float](repeating: 0.5, count: 8)
    let first = run(left: ones, right: ones, outputChannels: [2], gain: gain)[0]
    let lefts = stride(from: 0, to: first.count, by: 2).map { first[$0] }
    #expect(lefts.first == 0.5)
    #expect(zip(lefts, lefts.dropFirst()).allSatisfy { $0 > $1 })

    let second = run(left: ones, right: ones, outputChannels: [2], gain: gain)[0]
    #expect(second.allSatisfy { $0 == 0 })
}

@Test func softLimitIsTransparentBelowTheKneeAndNeverClips() {
    for sample: Float in [0, 0.3, -0.5, 0.8] {
        #expect(softLimit(sample) == sample)
    }
    let loud: [Float] = [0.81, 0.9, 1, 1.5, 3, 100]
    let limited = loud.map(softLimit)
    #expect(limited.allSatisfy { $0 <= 1 })
    #expect(zip(limited, limited.dropFirst()).allSatisfy { $0 < $1 || $1 == 1 })
    #expect(softLimit(-3) == -softLimit(3))
}
