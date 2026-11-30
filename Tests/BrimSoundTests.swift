// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import Foundation

/// Brim's Sound module: the volume, the output device and the input device
/// from the menu panel.
///
/// The fixture has the shape of a real desk read through Core Audio on
/// 2026-11-18: two displays with no volume control and no mute, a USB
/// speakerphone that is two devices (a speaker with a volume, a microphone
/// with a mute and no level), a webcam microphone, a USB optical output and
/// the MacBook's own speakers and microphone. Names and identifiers are
/// stand-ins.
///
/// Fixtures only: nothing here talks to Core Audio, so no device on the Mac
/// running the tests is read or changed.
enum BrimSoundTests {
    static func run(_ suite: TestSuite) {
        suite.run("sound: each side lists its devices by name with the one in use and its controls") { reading(suite) }
        suite.run("sound: switching the output takes alerts along only when they were following") { switching(suite) }
        suite.run("sound: volume and mute go to the device in use") { levels(suite) }
        suite.run("sound: a dragged slider keeps its value until its last write lands") { dragging(suite) }
        suite.run("sound: queued writes reach the device they were meant for, and no change is missed") { ordering(suite) }
        suite.run("sound: percent, glyphs and transports") { formatting(suite) }
        suite.run("sound: strings, the feature and its panel section") { stringsAndRegistration(suite) }
        suite.run("sound: the module listens and never polls") { sourceContracts(suite) }
    }

    // MARK: Fixture

    final class Hardware: SoundHardware, SoundWatcher {
        struct Entry {
            var device: SoundDevice
            var direction: SoundDirection
            var volume: Double?
            var muted: Bool?
        }

        var entries: [Entry]
        var defaults: [SoundDirection: UInt32]
        var alerts: UInt32?
        /// Devices the Mac refuses to make the default.
        var refused: Set<UInt32> = []
        /// Every write, in order.
        var writes: [String] = []
        /// The devices whose volume and mute are being followed.
        var watched: Set<UInt32> = []
        /// Watching and level reads, in the order they happened.
        var events: [String] = []
        /// Runs after a device's mute was read: a change made elsewhere at
        /// that moment.
        var afterMuteRead: ((UInt32) -> Void)?

        func watch(output: UInt32?, input: UInt32?) {
            watched = Set([output, input].compactMap { $0 })
            events.append("watch")
        }

        init(entries: [Entry], output: UInt32?, input: UInt32?, alerts: UInt32?) {
            self.entries = entries
            defaults = [:]
            defaults[.output] = output
            defaults[.input] = input
            self.alerts = alerts
        }

        private func index(_ id: UInt32, _ direction: SoundDirection) -> Int? {
            entries.firstIndex { $0.device.id == id && $0.direction == direction }
        }

        /// The mute as it is, without counting as a read.
        func isMutedNow(_ id: UInt32) -> Bool {
            entries.first { $0.device.id == id }?.muted == true
        }

        /// Another app, or the device's own button, unmutes it.
        func unmuteElsewhere(_ id: UInt32) {
            guard let index = entries.firstIndex(where: { $0.device.id == id }) else { return }
            entries[index].muted = false
        }

        func devices(_ direction: SoundDirection) -> [SoundDevice] {
            entries.filter { $0.direction == direction }.map(\.device)
        }

        func defaultDevice(_ direction: SoundDirection) -> UInt32? { defaults[direction] }

        func setDefaultDevice(_ id: UInt32, _ direction: SoundDirection) -> Bool {
            guard index(id, direction) != nil, !refused.contains(id) else { return false }
            writes.append("default \(direction.rawValue) \(id)")
            defaults[direction] = id
            return true
        }

        func alertDevice() -> UInt32? { alerts }

        func setAlertDevice(_ id: UInt32) -> Bool {
            guard index(id, .output) != nil else { return false }
            writes.append("alerts \(id)")
            alerts = id
            return true
        }

        func volume(_ id: UInt32, _ direction: SoundDirection) -> Double? {
            events.append("level \(id)")
            return index(id, direction).flatMap { entries[$0].volume }
        }

        func setVolume(_ value: Double, _ id: UInt32, _ direction: SoundDirection) -> Bool {
            guard let index = index(id, direction), entries[index].volume != nil else { return false }
            writes.append("volume \(direction.rawValue) \(id) \(value)")
            entries[index].volume = value
            return true
        }

        func isMuted(_ id: UInt32, _ direction: SoundDirection) -> Bool? {
            events.append("level \(id)")
            let muted = index(id, direction).flatMap { entries[$0].muted }
            afterMuteRead?(id)
            return muted
        }

        func setMuted(_ muted: Bool, _ id: UInt32, _ direction: SoundDirection) -> Bool {
            guard let index = index(id, direction), entries[index].muted != nil else { return false }
            writes.append("mute \(direction.rawValue) \(id) \(muted)")
            entries[index].muted = muted
            return true
        }
    }

    static let deskMonitor: UInt32 = 112
    static let wideMonitor: UInt32 = 93
    static let opticalOut: UInt32 = 87
    static let webcam: UInt32 = 108
    static let speakerphoneMicrophone: UInt32 = 132
    static let speakerphone: UInt32 = 127
    static let macMicrophone: UInt32 = 82
    static let macSpeakers: UInt32 = 75

    /// The desk as Core Audio returned it, in Core Audio's order: the
    /// speakerphone plays and records, and alerts play through it too.
    static func desk() -> Hardware {
        func entry(_ id: UInt32, _ name: String, _ transport: SoundTransport, _ direction: SoundDirection,
                   volume: Double?, muted: Bool?) -> Hardware.Entry {
            Hardware.Entry(device: SoundDevice(id: id, uid: "fixture-\(id)", name: name, transport: transport),
                           direction: direction, volume: volume, muted: muted)
        }
        return Hardware(entries: [
            entry(deskMonitor, "Desk Monitor", .displayPort, .output, volume: nil, muted: nil),
            entry(wideMonitor, "Wide Monitor", .displayPort, .output, volume: nil, muted: nil),
            entry(opticalOut, "USB Optical Out", .usb, .output, volume: 1, muted: false),
            entry(webcam, "Webcam", .usb, .input, volume: 0.706, muted: false),
            entry(speakerphoneMicrophone, "Speakerphone", .usb, .input, volume: nil, muted: false),
            entry(speakerphone, "Speakerphone", .usb, .output, volume: 1, muted: false),
            entry(macMicrophone, "MacBook Pro Microphone", .builtIn, .input, volume: 0.5, muted: false),
            entry(macSpeakers, "MacBook Pro Speakers", .builtIn, .output, volume: 0.4375, muted: false),
        ], output: speakerphone, input: speakerphoneMicrophone, alerts: speakerphone)
    }

    // MARK: Reading

    private static func reading(_ suite: TestSuite) {
        let hardware = desk()
        let snapshot = SoundController(hardware: hardware).snapshot()
        suite.expect(snapshot.output.devices.map(\.name)
                        == ["Desk Monitor", "MacBook Pro Speakers", "Speakerphone", "USB Optical Out", "Wide Monitor"]
                        && snapshot.input.devices.map(\.name) == ["MacBook Pro Microphone", "Speakerphone", "Webcam"],
                     "each side lists only its own devices, by name: \(snapshot.output.devices.map(\.name)), \(snapshot.input.devices.map(\.name))")
        suite.expect(snapshot.output.current?.id == speakerphone && snapshot.output.volume == 1 && snapshot.output.muted == false,
                     "the output in use shows its volume and mute")
        suite.expect(snapshot.input.current?.id == speakerphoneMicrophone && snapshot.input.volume == nil
                        && snapshot.input.muted == false,
                     "a microphone with a mute and no level control shows the mute and no slider")
        suite.expect(hardware.writes.isEmpty, "reading changes nothing")

        hardware.defaults[.output] = deskMonitor
        let onDisplay = SoundController(hardware: hardware).endpoint(.output)
        suite.expect(onDisplay.current?.name == "Desk Monitor" && onDisplay.volume == nil && onDisplay.muted == nil,
                     "a display that sets its own volume shows no slider and no mute")

        hardware.defaults[.input] = nil
        hardware.entries.removeAll { $0.direction == .input }
        let noInput = SoundController(hardware: hardware).endpoint(.input)
        suite.expect(noInput == SoundEndpoint(), "a Mac with no microphone has an empty input side")

        hardware.defaults[.output] = 999
        let hiddenDefault = SoundController(hardware: hardware).endpoint(.output)
        suite.expect(hiddenDefault.current == nil && hiddenDefault.devices.count == 5 && hiddenDefault.volume == nil,
                     "a default device outside the list ticks no row")

        func device(_ name: String, _ uid: String) -> SoundDevice {
            SoundDevice(id: UInt32(abs(uid.hashValue % 1000)), uid: uid, name: name, transport: .displayPort)
        }
        let sorted = SoundDevice.sorted([device("Display 10", "c"), device("Display 2", "b"), device("display 2", "a"),
                                         device("Display 2", "a2")])
        suite.expect(sorted.map(\.name) == ["display 2", "Display 2", "Display 2", "Display 10"]
                        || sorted.map(\.name) == ["Display 2", "Display 2", "display 2", "Display 10"],
                     "numbers in names sort as numbers: \(sorted.map(\.name))")
        let twins = SoundDevice.sorted([device("Twin", "right"), device("Twin", "left")])
        suite.expect(twins.map(\.uid) == ["left", "right"]
                        && SoundDevice.sorted(twins.reversed()).map(\.uid) == ["left", "right"],
                     "two devices of one name keep one order, whichever way Core Audio lists them")
    }

    // MARK: Switching

    private static func switching(_ suite: TestSuite) {
        // The case that started this: alerts were set to the speakerphone by
        // hand, the same device as the output. Switching the output must not
        // leave the alert sounds behind on the speakerphone.
        let following = desk()
        suite.expect(SoundController(hardware: following).select(macSpeakers, .output)
                        && following.defaults[.output] == macSpeakers && following.alerts == macSpeakers
                        && following.writes == ["default output \(macSpeakers)", "alerts \(macSpeakers)"],
                     "alerts on the old output move to the new one: \(following.writes)")

        let pinned = desk()
        pinned.alerts = opticalOut
        suite.expect(SoundController(hardware: pinned).select(macSpeakers, .output)
                        && pinned.defaults[.output] == macSpeakers && pinned.alerts == opticalOut
                        && pinned.writes == ["default output \(macSpeakers)"],
                     "alerts pinned to another device stay there: \(pinned.writes)")

        // macOS moves alerts by itself when they follow the output. The
        // fixture does it inside the switch; Brim must not write them again.
        final class SelfFollowing: SoundHardware {
            let base: Hardware
            init(_ base: Hardware) { self.base = base }
            func devices(_ direction: SoundDirection) -> [SoundDevice] { base.devices(direction) }
            func defaultDevice(_ direction: SoundDirection) -> UInt32? { base.defaultDevice(direction) }
            func setDefaultDevice(_ id: UInt32, _ direction: SoundDirection) -> Bool {
                guard base.setDefaultDevice(id, direction) else { return false }
                if direction == .output { base.alerts = id }
                return true
            }
            func alertDevice() -> UInt32? { base.alertDevice() }
            func setAlertDevice(_ id: UInt32) -> Bool { base.setAlertDevice(id) }
            func volume(_ id: UInt32, _ direction: SoundDirection) -> Double? { base.volume(id, direction) }
            func setVolume(_ value: Double, _ id: UInt32, _ direction: SoundDirection) -> Bool {
                base.setVolume(value, id, direction)
            }
            func isMuted(_ id: UInt32, _ direction: SoundDirection) -> Bool? { base.isMuted(id, direction) }
            func setMuted(_ muted: Bool, _ id: UInt32, _ direction: SoundDirection) -> Bool {
                base.setMuted(muted, id, direction)
            }
        }
        let native = desk()
        suite.expect(SoundController(hardware: SelfFollowing(native)).select(macSpeakers, .output)
                        && native.alerts == macSpeakers && native.writes == ["default output \(macSpeakers)"],
                     "alerts macOS already moved are not written a second time: \(native.writes)")

        let input = desk()
        suite.expect(SoundController(hardware: input).select(webcam, .input)
                        && input.defaults[.input] == webcam && input.defaults[.output] == speakerphone
                        && input.alerts == speakerphone && input.writes == ["default input \(webcam)"],
                     "switching the microphone changes nothing about the output or the alerts: \(input.writes)")

        let refusing = desk()
        refusing.refused = [wideMonitor]
        suite.expect(!SoundController(hardware: refusing).select(wideMonitor, .output)
                        && refusing.defaults[.output] == speakerphone && refusing.alerts == speakerphone
                        && refusing.writes.isEmpty,
                     "a switch the Mac refuses moves neither the output nor the alerts")

        let none = desk()
        none.defaults[.output] = nil
        suite.expect(SoundController(hardware: none).select(macSpeakers, .output)
                        && none.defaults[.output] == macSpeakers && none.alerts == speakerphone,
                     "with no output before, alerts had nothing to follow and stay")
    }

    // MARK: Volume and mute

    private static func levels(_ suite: TestSuite) {
        let hardware = desk()
        let controller = SoundController(hardware: hardware)
        suite.expect(controller.setVolume(0.31, .output) && hardware.volume(speakerphone, .output) == 0.31
                        && hardware.volume(macSpeakers, .output) == 0.4375
                        && hardware.writes == ["volume output \(speakerphone) 0.31"],
                     "the volume goes to the output in use and no other: \(hardware.writes)")
        suite.expect(controller.setVolume(1.7, .output) && hardware.volume(speakerphone, .output) == 1
                        && controller.setVolume(-3, .output) && hardware.volume(speakerphone, .output) == 0,
                     "a volume outside 0 to 1 is held to the range")
        let before = hardware.writes.count
        suite.expect(!controller.setVolume(.nan, .output) && !controller.setVolume(.infinity, .output)
                        && hardware.writes.count == before,
                     "a volume that is not a number is not written")
        suite.expect(!controller.setVolume(0.5, .input) && hardware.writes.count == before,
                     "a microphone with no level control takes no volume")

        suite.expect(controller.setMuted(true, .input) && hardware.isMuted(speakerphoneMicrophone, .input) == true
                        && hardware.isMuted(macMicrophone, .input) == false,
                     "mute goes to the microphone in use and no other")
        suite.expect(controller.setMuted(false, .input) && hardware.isMuted(speakerphoneMicrophone, .input) == false,
                     "and comes off again")

        // Dragging the slider of a muted device unmutes it; leaving it at
        // zero does not.
        let muted = desk()
        muted.entries[muted.entries.firstIndex { $0.device.id == speakerphone }!].muted = true
        let mutedController = SoundController(hardware: muted)
        let shown = mutedController.endpoint(.output)
        suite.expect(mutedController.setVolume(0, .output) && muted.isMuted(speakerphone, .output) == true,
                     "a muted device set to zero stays muted")
        suite.expect(mutedController.endpoint(.output) == shown.settingVolume(0),
                     "what the panel shows at once is what the device then reads, at zero")
        let atZero = mutedController.endpoint(.output)
        suite.expect(mutedController.setVolume(0.4, .output) && muted.isMuted(speakerphone, .output) == false
                        && muted.volume(speakerphone, .output) == 0.4,
                     "a muted device given a volume plays again")
        suite.expect(mutedController.endpoint(.output) == atZero.settingVolume(0.4),
                     "what the panel shows at once is what the device then reads, unmuted")

        let display = desk()
        display.defaults[.output] = deskMonitor
        let displayController = SoundController(hardware: display)
        let displayEndpoint = displayController.endpoint(.output)
        suite.expect(!displayController.setVolume(0.5, .output) && !displayController.setMuted(true, .output)
                        && display.writes.isEmpty && displayEndpoint.settingVolume(0.5) == displayEndpoint,
                     "a display with no controls takes no volume and no mute, and shows none")

        let none = desk()
        none.defaults[.output] = nil
        suite.expect(!SoundController(hardware: none).setVolume(0.5, .output)
                        && !SoundController(hardware: none).setMuted(true, .output) && none.writes.isEmpty,
                     "with no output in use there is nothing to set")
    }

    // MARK: A drag

    private static func dragging(_ suite: TestSuite) {
        var shown = SoundController(hardware: desk()).snapshot()
        shown.output = shown.output.settingVolume(0.80)

        // A reading taken after an earlier write of the same drag.
        var stale = shown
        stale.output.volume = 0.42
        stale.input.muted = true
        let during = stale.keepingLevels(of: shown, for: [.output])
        suite.expect(during.output.volume == 0.80 && during.input.muted == true,
                     "the side being dragged keeps the slider's value and the other side takes the reading")
        suite.expect(stale.keepingLevels(of: shown, for: []) == stale,
                     "with no drag the reading is shown as it is")

        var switched = stale
        switched.output.currentID = macSpeakers
        switched.output.volume = 0.4375
        suite.expect(switched.keepingLevels(of: shown, for: [.output]).output.volume == 0.4375,
                     "a side whose device changed takes that device's volume, drag or not")

        var unplugged = stale
        unplugged.output.devices.removeAll { $0.id == macSpeakers }
        suite.expect(unplugged.keepingLevels(of: shown, for: [.output]).output.devices.count == 4,
                     "the device list is always the fresh one")

        let pending = SoundPendingVolumes()
        let first = pending.set(0.2, .output)
        let second = pending.set(0.6, .output)
        let input = pending.set(0.9, .input)
        suite.expect(first == second && pending.take(.output, batch: first) == 0.6
                        && pending.take(.output, batch: second) == nil && pending.take(.input, batch: input) == 0.9,
                     "the writes of one drag send its newest value once; the ones it skipped are never sent")
    }

    // MARK: Order

    /// The two blockers of the change's review (2026-11-18). Each case plays
    /// the service's queue by hand: what the main thread queued, then the
    /// queue running it in order.
    private static func ordering(_ suite: TestSuite) {
        // 1. Drag the speakerphone to 30 %, switch to the Mac's speakers and
        // drag those to 70 %, all before the queue ran the first write. With
        // one pending value per side, the first write took 70 % and sent it
        // to the speakerphone, and the Mac's speakers got nothing.
        let hardware = desk()
        let controller = SoundController(hardware: hardware)
        let pending = SoundPendingVolumes()
        let onSpeakerphone = pending.set(0.3, .output)
        pending.endBatch(.output)
        let onMac = pending.set(0.7, .output)
        suite.expect(onSpeakerphone != onMac, "a device switch starts a new batch of volume writes")
        if let value = pending.take(.output, batch: onSpeakerphone) { controller.setVolume(value, .output) }
        controller.select(macSpeakers, .output)
        if let value = pending.take(.output, batch: onMac) { controller.setVolume(value, .output) }
        suite.expect(hardware.volume(speakerphone, .output) == 0.3 && hardware.volume(macSpeakers, .output) == 0.7,
                     "each device gets the volume its own slider was dragged to: speakerphone \(hardware.volume(speakerphone, .output) ?? -1), Mac \(hardware.volume(macSpeakers, .output) ?? -1)")

        // The same with a mute between two drags: drag, mute, drag again
        // ends unmuted at the last volume, because the last drag unmutes.
        let muting = desk()
        let mutingController = SoundController(hardware: muting)
        let mutingPending = SoundPendingVolumes()
        let before = mutingPending.set(0.3, .output)
        mutingPending.endBatch(.output)
        let after = mutingPending.set(0.6, .output)
        if let value = mutingPending.take(.output, batch: before) { mutingController.setVolume(value, .output) }
        mutingController.setMuted(true, .output)
        if let value = mutingPending.take(.output, batch: after) { mutingController.setVolume(value, .output) }
        suite.expect(muting.volume(speakerphone, .output) == 0.6 && muting.isMuted(speakerphone, .output) == false
                        && muting.writes == ["volume output \(speakerphone) 0.3", "mute output \(speakerphone) true",
                                            "volume output \(speakerphone) 0.6", "mute output \(speakerphone) false"],
                     "a mute between two drags keeps the three in order: \(muting.writes)")

        let sides = SoundPendingVolumes()
        let inputBatch = sides.set(0.5, .input)
        sides.endBatch(.output)
        suite.expect(sides.set(0.8, .input) == inputBatch && sides.take(.input, batch: inputBatch) == 0.8,
                     "a switch on one side leaves the other side's drag alone")

        // 2. The microphone is unmuted somewhere else right after its mute
        // was read. Watched before the read, the change is reported and the
        // next reading has it; watched after, nobody hears of it and the
        // panel shows "Muted" until something else changes.
        let racing = desk()
        racing.entries[racing.entries.firstIndex { $0.device.id == speakerphoneMicrophone }!].muted = true
        var reported = 0
        racing.afterMuteRead = { id in
            guard id == speakerphoneMicrophone, racing.isMutedNow(id) else { return }
            racing.unmuteElsewhere(id)
            if racing.watched.contains(id) { reported += 1 }
        }
        let racingController = SoundController(hardware: racing)
        let stale = racingController.watchedSnapshot(racing)
        suite.expect(stale.input.muted == true && reported == 1,
                     "a change landing right after the read is reported, because the device was already watched")
        suite.expect(racing.events.first == "watch" && racing.watched == [speakerphone, speakerphoneMicrophone]
                        && !racing.events.dropFirst().contains("watch"),
                     "the devices in use are watched before any volume or mute is read: \(racing.events.prefix(4))")
        suite.expect(racingController.watchedSnapshot(racing).input.muted == false,
                     "and the reading that report asks for shows the microphone unmuted")
    }

    // MARK: Formatting

    private static func formatting(_ suite: TestSuite) {
        suite.expect(SoundFormat.percent(0.4375) == 44 && SoundFormat.percent(0) == 0 && SoundFormat.percent(1) == 100
                        && SoundFormat.percent(0.004) == 0 && SoundFormat.percent(0.995) == 100
                        && SoundFormat.percent(7) == 100 && SoundFormat.percent(-1) == 0 && SoundFormat.percent(.nan) == 0,
                     "the percent is rounded and stays between 0 and 100")
        func output(_ volume: Double?, _ muted: Bool?) -> String { SoundFormat.symbol(.output, volume: volume, muted: muted) }
        suite.expect(output(0.5, true) == "speaker.slash.fill" && output(0, false) == "speaker.fill"
                        && output(0.01, false) == "speaker.wave.1.fill" && output(0.33, false) == "speaker.wave.1.fill"
                        && output(0.34, false) == "speaker.wave.2.fill" && output(0.66, false) == "speaker.wave.2.fill"
                        && output(0.67, false) == "speaker.wave.3.fill" && output(1, nil) == "speaker.wave.3.fill"
                        && output(nil, nil) == "speaker.wave.2.fill",
                     "the speaker glyph has a slash when muted and otherwise a wave per third of the volume")
        suite.expect(SoundFormat.symbol(.input, volume: nil, muted: true) == "mic.slash.fill"
                        && SoundFormat.symbol(.input, volume: 0.5, muted: false) == "mic.fill"
                        && SoundFormat.symbol(.input, volume: nil, muted: nil) == "mic.fill",
                     "the microphone glyph has a slash only when muted")

        // The codes Core Audio returned for the desk's devices, and the rest
        // of its transport list.
        let codes: [(String, SoundTransport)] = [
            ("bltn", .builtIn), ("usb ", .usb), ("dprt", .displayPort), ("hdmi", .hdmi), ("blue", .bluetooth),
            ("blea", .bluetooth), ("airp", .airPlay), ("thun", .thunderbolt), ("ccwd", .continuity),
            ("ccwl", .continuity), ("virt", .virtual), ("grup", .aggregate), ("1394", .other), ("eavb", .other),
        ]
        let wrong = codes.filter { SoundTransport(code: SoundTransport.fourCC($0.0)) != $0.1 }.map(\.0)
        suite.expect(wrong.isEmpty && SoundTransport(code: 0) == .other
                        && SoundTransport.fourCC("dprt") == 0x6470_7274,
                     "transport codes read as Core Audio defines them, wrong: \(wrong)")
    }

    // MARK: Strings and registration

    private static func stringsAndRegistration(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let text = FeatureStrings.sound(language)
            let empty = Mirror(reflecting: text).children.compactMap { child -> String? in
                guard let value = child.value as? String else { return nil }
                return value.isEmpty ? child.label : nil
            }
            let speakerphoneDevice = SoundDevice(id: speakerphone, uid: "fixture", name: "Speakerphone", transport: .usb)
            let plain = SoundDevice(id: 1, uid: "plain", name: "Mixer", transport: .other)
            suite.expect(empty.isEmpty && text.percent(0.4375) == "44%" && text.percent(1) == "100%"
                            && text.title(.output) == "Output" && text.title(.input) == "Input"
                            && text.muteAction(.input, muted: false) == "Mute microphone"
                            && text.muteAction(.input, muted: true) == "Unmute microphone"
                            && text.muteAction(.output, muted: true) == "Unmute output"
                            && text.deviceLabel(speakerphoneDevice, isCurrent: true) == "Speakerphone, USB, in use"
                            && text.deviceLabel(speakerphoneDevice, isCurrent: false) == "Speakerphone, USB"
                            && text.deviceLabel(plain, isCurrent: false) == "Mixer",
                         "Sound has every string in \(language.rawValue): empty \(empty)")
            let unnamed = SoundTransport.allCases.filter { $0 != .other && text.transport($0).isEmpty }
            suite.expect(unnamed.isEmpty && text.transport(.other).isEmpty,
                         "every known transport has a name and an unknown one prints nothing: \(unnamed)")
        }

        let sound = AppFeature.sound
        suite.expect(sound.rawValue == "sound" && sound.group == .sound && AppFeature.features(in: .sound) == [.sound]
                        && sound.enabledKeys.isEmpty && sound.permissions.isEmpty && sound.onboardingPermissions.isEmpty
                        && sound.energyProfile == .idle && !sound.isBeta,
                     "Sound works on demand, asks for no permission and keeps nothing running")
        suite.expect(sound.installedByDefault && FeaturePreset.essential.features.contains(.sound)
                        && !FeaturePreset.battery.features.contains(.sound),
                     "Sound is installed without a visit to Features, and is in the essential first-run set")
        // A section anchor made Sound a row of the Settings sidebar that took
        // the selection of General's own "Menu bar" row (2026-11-18).
        let allPages: [SettingsPage] = [.general, .features, .energy, .monitor, .cleaner, .uninstaller, .homebrew,
                                        .appUpdates, .clipboard, .killProcess, .portManager, .notch, .memory,
                                        .claudeAccounts, .shortcuts, .advanced, .about]
        let generalRows = SettingsSidebarSupport.items(page: .general, title: "General", icon: "gearshape",
                                                       preferredFeatures: [], includePage: true,
                                                       isAvailable: { _ in true }, featureTitle: { $0.rawValue })
        suite.expect(sound.settingsDestination == FeatureSettingsDestination(.features)
                        && !sound.hasNavigableSettingsDestination
                        && generalRows.map(\.id) == [.page(.general)]
                        && !allPages.contains { page in
                            SettingsSidebarSupport.items(page: page, title: "", icon: "", preferredFeatures: [],
                                                         includePage: true, isAvailable: { _ in true },
                                                         featureTitle: { $0.rawValue })
                                .contains { $0.id == .feature(.sound) }
                        },
                     "Sound has no settings: no link from Features and no row in the Settings sidebar")

        typealias Section = MenuPanelSectionGateContract.PanelSectionID
        let order = Section.allCases
        suite.expect(Section.sound.featureGate == [.sound] && Section.sound.visibilityKey == DefaultsKey.panelShowSound
                        && DefaultsKey.panelShowSound == "panelShowSound" && Section.sound.rawValue == "sound"
                        && order.firstIndex(of: .sound) == order.firstIndex(of: .controls).map { $0 + 1 },
                     "the panel's Sound section belongs to the Sound feature and comes after the quick controls")
    }

    // MARK: Source contracts

    private static func sourceContracts(_ suite: TestSuite) {
        let folder = "Sources/Brim/Modules/Sound"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".swift") }
        suite.expect(Set(names) == ["SoundModel.swift", "SoundHardware.swift", "SoundService.swift",
                                    "SoundStrings.swift", "SoundViews.swift"],
                     "the Sound module is these five files: \(names.sorted())")
        var code: [String: String] = [:]
        for name in names {
            let lines = ((try? String(contentsOfFile: folder + "/" + name, encoding: .utf8)) ?? "")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            code[name] = lines.joined(separator: "\n")
        }
        // Code rule 1: changes come from Core Audio's listeners, and the
        // only other read is the section showing or the panel opening.
        let timers = ["Timer", "asyncAfter", "DispatchSource", "sleep(", "schedule(", "RunLoop"]
        let polling = code.flatMap { name, text in timers.filter(text.contains).map { "\(name): \($0)" } }
        suite.expect(!code.isEmpty && polling.isEmpty, "nothing in the Sound module runs on a timer: \(polling.sorted())")
        let hardware = code["SoundHardware.swift"] ?? ""
        suite.expect(hardware.contains("AudioObjectAddPropertyListener(") && hardware.contains("AudioObjectRemovePropertyListener(")
                        && hardware.contains("kAudioHardwarePropertyDevices")
                        && hardware.contains("kAudioHardwarePropertyDefaultOutputDevice")
                        && hardware.contains("kAudioHardwarePropertyDefaultInputDevice")
                        && hardware.contains("kAudioDevicePropertyMute"),
                     "device, default-device, volume and mute changes are pushed by Core Audio")
        // Capturing audio would need the microphone permission the feature
        // says it does not use.
        let capture = ["AVCaptureDevice", "AVAudioEngine", "AudioDeviceCreateIOProcID", "AVAudioRecorder", "AudioUnit"]
        let capturing = code.flatMap { name, text in capture.filter(text.contains).map { "\(name): \($0)" } }
        suite.expect(capturing.isEmpty, "the Sound module opens no audio stream: \(capturing.sorted())")
        // A slow device must never stall the panel: the service's Core Audio
        // calls all sit behind its queue.
        let service = code["SoundService.swift"] ?? ""
        let views = code["SoundViews.swift"] ?? ""
        suite.expect(service.contains("dispatchPrecondition(condition: .onQueue(queue))")
                        && !views.contains("CoreAudioSoundHardware") && !views.contains("SoundController("),
                     "the views reach the hardware only through the service and its queue")
        // The order the two review blockers were about, where the service
        // could put it back: readings go through `watchedSnapshot`, and a
        // device switch and a mute both end the batch of volume writes.
        suite.expect(service.contains("controller.watchedSnapshot(hardware)") && !service.contains("controller.snapshot()")
                        && !service.contains("hardware.watch(")
                        && service.components(separatedBy: "pendingVolumes.endBatch(direction)").count == 3
                        && service.contains("pendingVolumes.take(direction, batch: batch)"),
                     "the service watches before it reads, and ends a volume batch at a switch and at a mute")
    }
}
