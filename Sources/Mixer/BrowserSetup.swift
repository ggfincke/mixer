// Sources/Mixer/BrowserSetup.swift
// writes the native messaging manifest into each installed chromium browser & reveals the extension to load

import AppKit
import CryptoKit

enum BrowserSetup {
    // * must match HOST in Extension/background.js
    static let hostName = "com.ggfincke.mixer"

    // chromium browsers' support dirs under ~/Library/Application Support; only existing ones get a manifest
    private static let browserDirs = [
        "Google/Chrome",
        "Google/Chrome Beta",
        "Google/Chrome Dev",
        "Google/Chrome Canary",
        "BraveSoftware/Brave-Browser",
        "Microsoft Edge",
        "Microsoft Edge Beta",
        "Microsoft Edge Dev",
        "Arc/User Data",
        "Chromium",
        "Vivaldi",
    ]

    static var extensionURL: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("Extension")
    }

    private static var relayURL: URL? {
        Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("MixerBrowserHost")
    }

    // idempotent: rerun after moving or reinstalling the app
    static func install() {
        guard let extensionURL, let relayURL, let id = extensionID() else {
            NSLog("Mixer: browser setup skipped, extension or relay missing from the bundle")
            return
        }
        let manifest: [String: Any] = [
            "name": hostName,
            "description": "Mixer per-tab volume relay",
            "path": relayURL.path,
            "type": "stdio",
            "allowed_origins": ["chrome-extension://\(id)/"],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) else { return }

        let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        for dir in browserDirs {
            let base = support.appendingPathComponent(dir)
            guard FileManager.default.fileExists(atPath: base.path) else { continue }
            let hosts = base.appendingPathComponent("NativeMessagingHosts")
            do {
                try FileManager.default.createDirectory(at: hosts, withIntermediateDirectories: true)
                try data.write(to: hosts.appendingPathComponent(hostName + ".json"))
            } catch {
                NSLog("%@", "Mixer: couldn't write native messaging manifest for \(dir): \(error)")
            }
        }
        NSWorkspace.shared.activateFileViewerSelecting([extensionURL])
    }

    // the id of the extension bundled w/ the app, from its manifest's key
    private static func extensionID() -> String? {
        guard
            let extensionURL,
            let data = try? Data(contentsOf: extensionURL.appendingPathComponent("manifest.json")),
            let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let key = manifest["key"] as? String
        else { return nil }
        return extensionID(forKey: key)
    }

    // chrome derives an unpacked extension's id from the manifest's "key": the first 16 bytes of
    // sha256(der public key), each nibble mapped onto a-p
    static func extensionID(forKey key: String) -> String? {
        guard let der = Data(base64Encoded: key) else { return nil }
        let letters = Array("abcdefghijklmnop")
        return SHA256.hash(data: der).prefix(16)
            .map { byte in String([letters[Int(byte >> 4)], letters[Int(byte & 0x0F)]]) }
            .joined()
    }
}
