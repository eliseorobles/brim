// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import Combine
import Foundation

/// Brim's Sound module: the volume, the output device and the input device,
/// from the menu panel.
///
/// The published snapshot is read and changed on the main thread. Every
/// Core Audio call runs on the module's own queue, in order, because a
/// device can be slow to answer and the panel must not wait on it. Changes
/// made anywhere else (the volume keys, Control Center, a device plugged in)
/// arrive from Core Audio's listeners; the only other refresh is the panel
/// opening.
final class SoundService: ObservableObject {
    static let shared = SoundService()

    @Published private(set) var snapshot = SoundSnapshot()
    /// False until the first reading arrives.
    @Published private(set) var isLoaded = false

    private let queue: DispatchQueue
    private let hardware: CoreAudioSoundHardware
    private let controller: SoundController
    private let pendingVolumes = SoundPendingVolumes()
    private var isRunning = false
    /// Volume writes the queue has not finished, per side. While a side has
    /// any, its slider is being dragged and keeps the value it shows.
    private var volumeWrites: [SoundDirection: Int] = [:]

    private init() {
        let queue = DispatchQueue(label: "brim.sound", qos: .userInitiated)
        let hardware = CoreAudioSoundHardware(queue: queue)
        self.queue = queue
        self.hardware = hardware
        controller = SoundController(hardware: hardware)
    }

    /// The Sound feature was installed or uninstalled. Listening starts when
    /// the section first shows, so installing does nothing here.
    static func syncWithFeature() {
        if !AppFeature.sound.isAvailable { shared.stop() }
    }

    /// The section came on screen: start listening if needed and read the
    /// devices as they are now.
    func foreground() {
        guard AppFeature.sound.isAvailable else { return }
        if !isRunning {
            isRunning = true
            queue.async { [weak self, hardware] in
                hardware.startObserving { self?.readOnQueue() }
            }
        }
        queue.async { [weak self] in self?.readOnQueue() }
    }

    func select(_ device: SoundDevice, _ direction: SoundDirection) {
        guard isRunning, snapshot[direction].currentID != device.id else { return }
        // The tick moves at once; the read that follows brings the device's
        // volume, or puts the tick back if the Mac refused the switch.
        snapshot[direction].currentID = device.id
        pendingVolumes.endBatch(direction)
        queue.async { [weak self, controller] in
            controller.select(device.id, direction)
            self?.readOnQueue()
        }
    }

    func setVolume(_ value: Double, _ direction: SoundDirection) {
        guard isRunning, snapshot[direction].volume != nil else { return }
        snapshot[direction] = snapshot[direction].settingVolume(value)
        let batch = pendingVolumes.set(value, direction)
        volumeWrites[direction, default: 0] += 1
        queue.async { [weak self, controller, pendingVolumes] in
            // An earlier write of the same drag may already have sent this
            // value.
            if let newest = pendingVolumes.take(direction, batch: batch) {
                controller.setVolume(newest, direction)
            }
            self?.readOnQueue(finishingVolumeWrite: direction)
        }
    }

    func setMuted(_ muted: Bool, _ direction: SoundDirection) {
        guard isRunning, snapshot[direction].muted != nil else { return }
        snapshot[direction].muted = muted
        pendingVolumes.endBatch(direction)
        queue.async { [weak self, controller] in
            controller.setMuted(muted, direction)
            self?.readOnQueue()
        }
    }

    private func stop() {
        guard isRunning else { return }
        isRunning = false
        queue.async { [hardware] in hardware.stopObserving() }
        snapshot = SoundSnapshot()
        isLoaded = false
    }

    private func readOnQueue(finishingVolumeWrite direction: SoundDirection? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        let fresh = controller.watchedSnapshot(hardware)
        DispatchQueue.main.async { [weak self] in self?.show(fresh, finishingVolumeWrite: direction) }
    }

    private func show(_ fresh: SoundSnapshot, finishingVolumeWrite direction: SoundDirection?) {
        if let direction { volumeWrites[direction, default: 1] -= 1 }
        // A read queued before the uninstall can land after it.
        guard isRunning else { return }
        let dragging = Set(SoundDirection.allCases.filter { volumeWrites[$0, default: 0] > 0 })
        let next = fresh.keepingLevels(of: snapshot, for: dragging)
        if next != snapshot { snapshot = next }
        if !isLoaded { isLoaded = true }
    }
}
