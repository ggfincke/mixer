// swift-tools-version: 6.0
// Package.swift
// swiftpm manifest for the mixer menu bar app & its browser extension relay

import PackageDescription

let package = Package(
    name: "Mixer",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "MixerWire"),
        .executableTarget(name: "Mixer", dependencies: ["MixerWire"]),
        .executableTarget(name: "MixerBrowserHost", dependencies: ["MixerWire"]),
        .testTarget(name: "MixerTests", dependencies: ["Mixer"]),
    ]
)
