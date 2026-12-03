// Sources/Mixer/CoreAudioProperties.swift
// thin typed wrappers over the core audio property api & listener lifetimes

import CoreAudio
import Foundation
import Synchronization

struct CoreAudioError: Error, CustomStringConvertible {
    let status: OSStatus
    let operation: String

    var description: String { "\(operation) failed (OSStatus \(status))" }
}

func check(_ status: OSStatus, _ operation: @autoclosure () -> String) throws {
    guard status == noErr else { throw CoreAudioError(status: status, operation: operation()) }
}

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func address(
        _ selector: AudioObjectPropertySelector,
        _ scope: AudioObjectPropertyScope
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    // reads a fixed-size scalar property (ids, pids, flags)
    func read<T: BitwiseCopyable>(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        as _: T.Type = T.self
    ) throws -> T {
        var address = Self.address(selector, scope)
        var size = UInt32(MemoryLayout<T>.size)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        defer { buffer.deallocate() }
        try check(AudioObjectGetPropertyData(self, &address, 0, nil, &size, buffer), "read '\(selector.fourCC)'")
        return buffer.load(as: T.self)
    }

    func readString(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> String {
        var address = Self.address(selector, scope)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        try check(
            withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0) },
            "read '\(selector.fourCC)'"
        )
        guard let value else { throw CoreAudioError(status: kAudioHardwareUnspecifiedError, operation: "read '\(selector.fourCC)'") }
        return value.takeRetainedValue() as String
    }

    func readObjectIDs(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> [AudioObjectID] {
        var address = Self.address(selector, scope)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size), "size '\(selector.fourCC)'")
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
        guard !ids.isEmpty else { return [] }
        try check(AudioObjectGetPropertyData(self, &address, 0, nil, &size, &ids), "read '\(selector.fourCC)'")
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride))
    }
}

extension AudioObjectPropertySelector {
    // four-char code for readable error messages
    var fourCC: String {
        let bytes = [24, 16, 8, 0].map { UInt8((self >> $0) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii) ?? "\(self)"
    }
}

/// Registers a property listener that runs on the main actor for as long as the instance is alive.
final class PropertyListener {
    private struct Registry {
        var nextToken: UInt = 1
        var handlers: [UInt: @MainActor () -> Void] = [:]
    }

    // * the hal is handed a token, never a pointer, so a callback racing deinit finds no handler, not freed memory
    private static let registry = Mutex(Registry())

    // the c api removes by function + client data. the block api can't remove from swift: each call
    // bridges the closure to a new block object, which the hal never matches
    private static let proc: AudioObjectPropertyListenerProc = { _, _, _, clientData in
        let token = UInt(bitPattern: clientData)
        // the hal calls this on its own thread; a hop already queued when deinit runs finds nothing & drops
        DispatchQueue.main.async {
            let handler = registry.withLock { $0.handlers[token] }
            MainActor.assumeIsolated { handler?() }
        }
        return noErr
    }

    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let token: UInt

    init(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        handler: @escaping @MainActor () -> Void
    ) {
        self.object = object
        address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        token = Self.registry.withLock { registry in
            defer { registry.nextToken += 1 }
            registry.handlers[registry.nextToken] = handler
            return registry.nextToken
        }
        AudioObjectAddPropertyListener(object, &address, Self.proc, UnsafeMutableRawPointer(bitPattern: token))
    }

    deinit {
        AudioObjectRemovePropertyListener(object, &address, Self.proc, UnsafeMutableRawPointer(bitPattern: token))
        // the handler is released after the lock drops, in case freeing its captures tears down another listener
        _ = Self.registry.withLock { $0.handlers.removeValue(forKey: token) }
    }
}
