// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import AudioToolbox
import CoreAudio
import Foundation

/// The Mac's sound devices through Core Audio's hardware layer.
///
/// It reads and sets device properties only: no audio is captured or played,
/// so it needs no microphone permission. Changes arrive from Core Audio's
/// property listeners, so nothing here runs on a timer.
///
/// Every call goes to `coreaudiod` and can wait on a device that is slow to
/// answer (a Bluetooth headset still connecting), so the owner calls from its
/// own queue and never from the main thread.
final class CoreAudioSoundHardware: SoundHardware, SoundWatcher {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    // MARK: Devices

    func devices(_ direction: SoundDirection) -> [SoundDevice] {
        let scope = Self.scope(direction)
        return Self.deviceIDs().compactMap { id in
            // A property a driver does not publish reads as nil, which never
            // rules the device out; only an explicit "no" does.
            guard Self.hasStreams(id, direction),
                  Self.uint32(id, Self.address(kAudioDevicePropertyDeviceCanBeDefaultDevice, scope)) != 0,
                  Self.uint32(id, Self.address(kAudioDevicePropertyIsHidden)) != 1,
                  Self.uint32(id, Self.address(kAudioDevicePropertyDeviceIsAlive)) != 0,
                  let uid = Self.string(id, kAudioDevicePropertyDeviceUID)
            else { return nil }
            let transport = Self.uint32(id, Self.address(kAudioDevicePropertyTransportType)) ?? 0
            return SoundDevice(id: id, uid: uid,
                               name: Self.string(id, kAudioObjectPropertyName) ?? uid,
                               transport: SoundTransport(code: transport))
        }
    }

    func defaultDevice(_ direction: SoundDirection) -> UInt32? {
        Self.device(Self.address(Self.defaultSelector(direction)))
    }

    func setDefaultDevice(_ id: UInt32, _ direction: SoundDirection) -> Bool {
        Self.set(Self.system, Self.address(Self.defaultSelector(direction)), uint32: id)
    }

    func alertDevice() -> UInt32? {
        Self.device(Self.address(kAudioHardwarePropertyDefaultSystemOutputDevice))
    }

    func setAlertDevice(_ id: UInt32) -> Bool {
        Self.set(Self.system, Self.address(kAudioHardwarePropertyDefaultSystemOutputDevice), uint32: id)
    }

    // MARK: Volume and mute

    func volume(_ id: UInt32, _ direction: SoundDirection) -> Double? {
        guard let address = Self.volumeAddress(id, direction),
              let value = Self.float32(id, address), value.isFinite else { return nil }
        return SoundFormat.clamped(Double(value))
    }

    func setVolume(_ value: Double, _ id: UInt32, _ direction: SoundDirection) -> Bool {
        guard let address = Self.volumeAddress(id, direction) else { return false }
        return Self.set(id, address, float32: Float32(SoundFormat.clamped(value)))
    }

    func isMuted(_ id: UInt32, _ direction: SoundDirection) -> Bool? {
        let address = Self.address(kAudioDevicePropertyMute, Self.scope(direction))
        guard Self.isSettable(id, address), let value = Self.uint32(id, address) else { return nil }
        return value != 0
    }

    func setMuted(_ muted: Bool, _ id: UInt32, _ direction: SoundDirection) -> Bool {
        let address = Self.address(kAudioDevicePropertyMute, Self.scope(direction))
        guard Self.isSettable(id, address) else { return false }
        return Self.set(id, address, uint32: muted ? 1 : 0)
    }

    /// The control the volume keys and Control Center move. Core Audio
    /// builds this "virtual main" volume for any device with a volume
    /// control, whether the device has one control or one per channel; on
    /// this Mac (2026-11-18) it was present on every device that had any
    /// volume control and absent on the two DisplayPort displays and the
    /// speakerphone's microphone, which have none. The plain main control is
    /// the second choice for a driver that publishes only that.
    private static func volumeAddress(_ id: AudioObjectID, _ direction: SoundDirection) -> AudioObjectPropertyAddress? {
        let scope = scope(direction)
        return [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar]
            .map { address($0, scope) }
            .first { isSettable(id, $0) }
    }

    // MARK: Changes

    /// One registered listener: what it listens to, so it can be removed.
    private struct Listener {
        let object: AudioObjectID
        var address: AudioObjectPropertyAddress
    }

    /// Where changes are delivered, and the one queue `startObserving`,
    /// `watch` and `stopObserving` are called on.
    private let queue: DispatchQueue
    private var onChange: (() -> Void)?
    private var systemListeners: [Listener] = []
    private var deviceListeners: [Listener] = []
    private var watched: [SoundDirection: AudioObjectID] = [:]
    private let notifyLock = NSLock()
    private var notifyQueued = false

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// Starts calling `onChange` on the queue when the device list or either
    /// default device changes, and when a device named by `watch` changes its
    /// volume or mute.
    func startObserving(_ onChange: @escaping () -> Void) {
        guard self.onChange == nil else { return }
        self.onChange = onChange
        for selector in [kAudioHardwarePropertyDevices,
                         kAudioHardwarePropertyDefaultOutputDevice,
                         kAudioHardwarePropertyDefaultInputDevice] {
            add(Listener(object: Self.system, address: Self.address(selector)), to: &systemListeners)
        }
    }

    /// Follows the volume and mute of the two devices in use. The listeners
    /// move when a default device does.
    func watch(output: UInt32?, input: UInt32?) {
        guard onChange != nil else { return }
        var wanted: [SoundDirection: AudioObjectID] = [:]
        wanted[.output] = output
        wanted[.input] = input
        guard wanted != watched else { return }
        removeAll(&deviceListeners)
        watched = wanted
        for (direction, id) in wanted {
            // Every element: a device with one volume control per channel
            // reports changes on the channels, not on the main element.
            for selector in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                             kAudioDevicePropertyVolumeScalar,
                             kAudioDevicePropertyMute] {
                add(Listener(object: id,
                             address: AudioObjectPropertyAddress(mSelector: selector,
                                                                 mScope: Self.scope(direction),
                                                                 mElement: kAudioObjectPropertyElementWildcard)),
                    to: &deviceListeners)
            }
        }
    }

    func stopObserving() {
        removeAll(&deviceListeners)
        removeAll(&systemListeners)
        watched = [:]
        onChange = nil
    }

    private func add(_ listener: Listener, to list: inout [Listener]) {
        var address = listener.address
        let status = AudioObjectAddPropertyListener(listener.object, &address, Self.listenerProc,
                                                    Unmanaged.passUnretained(self).toOpaque())
        if status == noErr { list.append(listener) }
    }

    /// A device that was unplugged takes its listeners with it, so a failed
    /// removal there is expected and nothing to report.
    private func removeAll(_ list: inout [Listener]) {
        for listener in list {
            var address = listener.address
            AudioObjectRemovePropertyListener(listener.object, &address, Self.listenerProc,
                                              Unmanaged.passUnretained(self).toOpaque())
        }
        list = []
    }

    /// Core Audio calls this on a thread of its own. The function-pointer
    /// form is used because a listener is removed by passing the same
    /// function and pointer again, which always matches; a Swift closure
    /// passed as a block is wrapped anew on each call and may not.
    ///
    /// The pointer is not retained: the hardware belongs to `SoundService`,
    /// which lives as long as the app.
    private static let listenerProc: AudioObjectPropertyListenerProc = { _, _, _, client in
        guard let client else { return noErr }
        Unmanaged<CoreAudioSoundHardware>.fromOpaque(client).takeUnretainedValue().propertyChanged()
        return noErr
    }

    /// One change to a volume arrives as several notifications (the virtual
    /// volume and each channel), so they collapse into one call.
    private func propertyChanged() {
        let alreadyQueued = notifyLock.withLock { () -> Bool in
            defer { notifyQueued = true }
            return notifyQueued
        }
        guard !alreadyQueued else { return }
        queue.async { [weak self] in
            guard let self else { return }
            // Cleared before the read, so a change that lands during it
            // queues the next one.
            self.notifyLock.withLock { self.notifyQueued = false }
            self.onChange?()
        }
    }

    // MARK: Core Audio properties

    private static func scope(_ direction: SoundDirection) -> AudioObjectPropertyScope {
        direction == .output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput
    }

    private static func defaultSelector(_ direction: SoundDirection) -> AudioObjectPropertySelector {
        direction == .output ? kAudioHardwarePropertyDefaultOutputDevice : kAudioHardwarePropertyDefaultInputDevice
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func deviceIDs() -> [AudioObjectID] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        let stride = MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        guard !ids.isEmpty else { return [] }
        let status = ids.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, buffer.baseAddress!)
        }
        guard status == noErr else { return [] }
        // A device unplugged between the two calls shortens the answer.
        return Array(ids.prefix(Int(size) / stride))
    }

    private static func device(_ address: AudioObjectPropertyAddress) -> UInt32? {
        // 0 is kAudioObjectUnknown: no device holds the role.
        guard let id = uint32(system, address), id != 0 else { return nil }
        return id
    }

    private static func hasStreams(_ id: AudioObjectID, _ direction: SoundDirection) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope(direction))
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr
            && size >= UInt32(MemoryLayout<AudioStreamID>.size)
    }

    private static func isSettable(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        guard AudioObjectHasProperty(id, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
    }

    // One reader per type, on purpose. A generic reader takes whatever type
    // the call site infers, and inside `String(format:)` that is `any
    // CVarArg`: Core Audio then writes four bytes into an existential box
    // and the process dies when the box is destroyed.

    private static func uint32(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> UInt32? {
        var address = address
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func float32(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Float32? {
        var address = address
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func set(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, uint32 value: UInt32) -> Bool {
        var address = address
        var value = value
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    private static func set(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, float32 value: Float32) -> Bool {
        var address = address
        var value = value
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }
}
