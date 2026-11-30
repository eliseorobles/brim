// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import Foundation

extension DefaultsKey {
    /// Shows the Sound section in the menu panel.
    static let panelShowSound = "panelShowSound"
}

/// The two sides of the Mac's sound: what plays and what records.
enum SoundDirection: String, CaseIterable, Hashable {
    case output, input
}

/// How a device is attached, from Core Audio's transport type. The model
/// keeps the four-character codes as numbers so it needs no Core Audio.
enum SoundTransport: String, Equatable, CaseIterable {
    case builtIn, usb, bluetooth, hdmi, displayPort, airPlay, thunderbolt, continuity, virtual, aggregate, other

    init(code: UInt32) {
        switch code {
        case Self.fourCC("bltn"): self = .builtIn
        case Self.fourCC("usb "): self = .usb
        case Self.fourCC("blue"), Self.fourCC("blea"): self = .bluetooth
        case Self.fourCC("hdmi"): self = .hdmi
        case Self.fourCC("dprt"): self = .displayPort
        case Self.fourCC("airp"): self = .airPlay
        case Self.fourCC("thun"): self = .thunderbolt
        case Self.fourCC("ccwd"), Self.fourCC("ccwl"): self = .continuity
        case Self.fourCC("virt"): self = .virtual
        case Self.fourCC("grup"): self = .aggregate
        default: self = .other
        }
    }

    static func fourCC(_ text: String) -> UInt32 {
        text.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }
}

/// One device on one side. A speakerphone is two of these: its speaker in
/// the output list and its microphone in the input list.
struct SoundDevice: Equatable, Identifiable {
    /// Core Audio's object id, valid while the device stays attached.
    let id: UInt32
    /// The device's own identifier, the same after a restart or a replug.
    let uid: String
    let name: String
    let transport: SoundTransport

    /// By name, the way System Settings lists them, so a row never moves
    /// when the selection does. Numbers sort as numbers ("Display 2" before
    /// "Display 10") and two devices of one name keep a fixed order.
    static func sorted(_ devices: [SoundDevice]) -> [SoundDevice] {
        devices.sorted { left, right in
            switch left.name.localizedStandardCompare(right.name) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return left.uid < right.uid
            }
        }
    }
}

/// One side as the panel shows it: the devices, the one in use and its
/// controls.
struct SoundEndpoint: Equatable {
    var devices: [SoundDevice] = []
    var currentID: UInt32?
    /// 0...1. `nil` when the device in use has no volume control: a display
    /// over DisplayPort, or a speakerphone's microphone.
    var volume: Double?
    /// `nil` when the device in use cannot be muted.
    var muted: Bool?

    var current: SoundDevice? { devices.first { $0.id == currentID } }

    /// This side once `value` is set: the volume moves, and a muted device
    /// with a volume above zero plays again, as it does when the slider in
    /// Control Center moves. The panel shows this at once; the device's own
    /// reading follows.
    func settingVolume(_ value: Double) -> SoundEndpoint {
        guard volume != nil, value.isFinite else { return self }
        var next = self
        next.volume = SoundFormat.clamped(value)
        if muted == true, value > 0 { next.muted = false }
        return next
    }
}

struct SoundSnapshot: Equatable {
    var output = SoundEndpoint()
    var input = SoundEndpoint()

    subscript(direction: SoundDirection) -> SoundEndpoint {
        get { direction == .output ? output : input }
        set {
            switch direction {
            case .output: output = newValue
            case .input: input = newValue
            }
        }
    }

    /// A fresh reading, except that a side whose slider is still being
    /// dragged keeps the volume and mute the panel already shows. A reading
    /// taken between two writes of one drag would otherwise pull the thumb
    /// back for a frame. A side whose device changed takes the fresh values.
    func keepingLevels(of shown: SoundSnapshot, for dragging: Set<SoundDirection>) -> SoundSnapshot {
        var next = self
        for direction in dragging where self[direction].currentID == shown[direction].currentID {
            next[direction].volume = shown[direction].volume
            next[direction].muted = shown[direction].muted
        }
        return next
    }
}

/// The Mac's sound hardware, as much of it as the Sound section uses.
/// `CoreAudioSoundHardware` is the real one; tests bring a fixture.
protocol SoundHardware {
    /// The devices that can be the default for this side, in no order.
    func devices(_ direction: SoundDirection) -> [SoundDevice]
    func defaultDevice(_ direction: SoundDirection) -> UInt32?
    func setDefaultDevice(_ id: UInt32, _ direction: SoundDirection) -> Bool
    /// The device that plays alerts and sound effects.
    func alertDevice() -> UInt32?
    func setAlertDevice(_ id: UInt32) -> Bool
    /// 0...1, or `nil` when the device has no volume control to set.
    func volume(_ id: UInt32, _ direction: SoundDirection) -> Double?
    func setVolume(_ value: Double, _ id: UInt32, _ direction: SoundDirection) -> Bool
    /// `nil` when the device has no mute to set.
    func isMuted(_ id: UInt32, _ direction: SoundDirection) -> Bool?
    func setMuted(_ muted: Bool, _ id: UInt32, _ direction: SoundDirection) -> Bool
}

/// Follows the volume and mute of the two devices in use, so a change made
/// anywhere else reaches the panel.
protocol SoundWatcher {
    func watch(output: UInt32?, input: UInt32?)
}

/// What the Sound section reads and changes, with no threads and no Core
/// Audio of its own.
struct SoundController {
    let hardware: SoundHardware

    func snapshot() -> SoundSnapshot {
        SoundSnapshot(output: endpoint(.output), input: endpoint(.input))
    }

    /// A reading for the panel. The devices in use are watched before their
    /// volume and mute are read: watched after, a change landing in between
    /// would be neither in the reading nor reported, and the panel would
    /// show the old value until something else changed. A default device
    /// that moves in between is reported by its own listener and read again.
    func watchedSnapshot(_ watcher: SoundWatcher) -> SoundSnapshot {
        watcher.watch(output: hardware.defaultDevice(.output), input: hardware.defaultDevice(.input))
        return snapshot()
    }

    func endpoint(_ direction: SoundDirection) -> SoundEndpoint {
        let current = hardware.defaultDevice(direction)
        return SoundEndpoint(devices: SoundDevice.sorted(hardware.devices(direction)),
                             currentID: current,
                             volume: current.flatMap { hardware.volume($0, direction) },
                             muted: current.flatMap { hardware.isMuted($0, direction) })
    }

    /// Makes `id` the device in use. Alerts and sound effects that played
    /// through the old output move with it, which is what "Selected sound
    /// output device" means in System Settings; alerts pinned to some other
    /// device stay where they are.
    @discardableResult
    func select(_ id: UInt32, _ direction: SoundDirection) -> Bool {
        let previous = hardware.defaultDevice(direction)
        let alertsFollow = direction == .output && previous != nil && hardware.alertDevice() == previous
        guard hardware.setDefaultDevice(id, direction) else { return false }
        if alertsFollow, hardware.alertDevice() != id {
            _ = hardware.setAlertDevice(id)
        }
        return true
    }

    /// Sets the volume of the device in use. A muted device given a volume
    /// above zero is unmuted too (`SoundEndpoint.settingVolume`).
    @discardableResult
    func setVolume(_ value: Double, _ direction: SoundDirection) -> Bool {
        guard value.isFinite, let id = hardware.defaultDevice(direction),
              hardware.volume(id, direction) != nil else { return false }
        let value = SoundFormat.clamped(value)
        guard hardware.setVolume(value, id, direction) else { return false }
        if value > 0, hardware.isMuted(id, direction) == true {
            _ = hardware.setMuted(false, id, direction)
        }
        return true
    }

    @discardableResult
    func setMuted(_ muted: Bool, _ direction: SoundDirection) -> Bool {
        guard let id = hardware.defaultDevice(direction), hardware.isMuted(id, direction) != nil else { return false }
        return hardware.setMuted(muted, id, direction)
    }
}

/// The slider's volume waiting to be written. A drag changes the value far
/// faster than a device takes it, so a write picks up the newest value of
/// its drag and the ones it skipped are never sent.
///
/// Only the writes of one drag share a value. A device switch or a mute on
/// that side ends the batch: a write queued before it must not send a value
/// set after it, or a volume meant for the new device would go to the old
/// one and the new one would get none.
final class SoundPendingVolumes {
    private struct Key: Hashable {
        let direction: SoundDirection
        let batch: Int
    }

    private let lock = NSLock()
    private var batches: [SoundDirection: Int] = [:]
    private var values: [Key: Double] = [:]

    /// Keeps `value` as the newest of the side's current batch and returns
    /// that batch, for the write that will send it.
    func set(_ value: Double, _ direction: SoundDirection) -> Int {
        lock.withLock {
            let batch = batches[direction, default: 0]
            values[Key(direction: direction, batch: batch)] = value
            return batch
        }
    }

    /// A device switch or a mute was queued on this side.
    func endBatch(_ direction: SoundDirection) {
        lock.withLock { batches[direction, default: 0] += 1 }
    }

    /// The value a write queued in `batch` sends: the batch's newest, once.
    func take(_ direction: SoundDirection, batch: Int) -> Double? {
        lock.withLock { values.removeValue(forKey: Key(direction: direction, batch: batch)) }
    }
}

enum SoundFormat {
    static func clamped(_ volume: Double) -> Double {
        volume.isFinite ? min(max(volume, 0), 1) : 0
    }

    static func percent(_ volume: Double) -> Int {
        Int((clamped(volume) * 100).rounded())
    }

    /// The glyph on the mute button: a slash when muted, otherwise the
    /// speaker with as many waves as the volume has thirds.
    static func symbol(_ direction: SoundDirection, volume: Double?, muted: Bool?) -> String {
        switch direction {
        case .input:
            return muted == true ? "mic.slash.fill" : "mic.fill"
        case .output:
            if muted == true { return "speaker.slash.fill" }
            guard let volume else { return "speaker.wave.2.fill" }
            switch percent(volume) {
            case 0: return "speaker.fill"
            case 1...33: return "speaker.wave.1.fill"
            case 34...66: return "speaker.wave.2.fill"
            default: return "speaker.wave.3.fill"
            }
        }
    }
}
