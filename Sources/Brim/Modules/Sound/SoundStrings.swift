// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import Foundation

/// The words of Brim's Sound module: the menu panel section and its entry on
/// the Features page.
struct SoundStrings {
    let title: String
    let panelDescription: String
    let hubDescription: String
    let output: String
    let input: String
    let outputVolume: String
    let inputLevel: String
    let muteOutput: String
    let unmuteOutput: String
    let muteInput: String
    let unmuteInput: String
    let muted: String
    let percentFormat: String
    let noOutputVolume: String
    let noInputLevel: String
    let noOutputMute: String
    let noInputMute: String
    let noOutputDevice: String
    let noInputDevice: String
    let inUse: String
    let settingsLink: String
    let transportBuiltIn: String
    let transportUSB: String
    let transportBluetooth: String
    let transportHDMI: String
    let transportDisplayPort: String
    let transportAirPlay: String
    let transportThunderbolt: String
    let transportContinuity: String
    let transportVirtual: String
    let transportAggregate: String

    func title(_ direction: SoundDirection) -> String {
        direction == .output ? output : input
    }

    func levelLabel(_ direction: SoundDirection) -> String {
        direction == .output ? outputVolume : inputLevel
    }

    func percent(_ volume: Double) -> String {
        String(format: percentFormat, SoundFormat.percent(volume))
    }

    /// What the mute button does next.
    func muteAction(_ direction: SoundDirection, muted: Bool) -> String {
        switch direction {
        case .output: return muted ? unmuteOutput : muteOutput
        case .input: return muted ? unmuteInput : muteInput
        }
    }

    func noLevelControl(_ direction: SoundDirection) -> String {
        direction == .output ? noOutputVolume : noInputLevel
    }

    func noMuteControl(_ direction: SoundDirection) -> String {
        direction == .output ? noOutputMute : noInputMute
    }

    func noDevice(_ direction: SoundDirection) -> String {
        direction == .output ? noOutputDevice : noInputDevice
    }

    /// Empty for a transport with nothing useful to say.
    func transport(_ transport: SoundTransport) -> String {
        switch transport {
        case .builtIn: return transportBuiltIn
        case .usb: return transportUSB
        case .bluetooth: return transportBluetooth
        case .hdmi: return transportHDMI
        case .displayPort: return transportDisplayPort
        case .airPlay: return transportAirPlay
        case .thunderbolt: return transportThunderbolt
        case .continuity: return transportContinuity
        case .virtual: return transportVirtual
        case .aggregate: return transportAggregate
        case .other: return ""
        }
    }

    /// A device row read aloud: its name, how it is attached, and whether it
    /// is the one in use.
    func deviceLabel(_ device: SoundDevice, isCurrent: Bool) -> String {
        ([device.name, transport(device.transport)].filter { !$0.isEmpty } + (isCurrent ? [inUse] : []))
            .joined(separator: ", ")
    }

    static let enUS = SoundStrings(
        title: "Sound",
        panelDescription: "Volume, and which speaker and microphone the Mac uses",
        hubDescription: "Set the volume and switch speakers and microphones from the panel",
        output: "Output",
        input: "Input",
        outputVolume: "Output volume",
        inputLevel: "Input level",
        muteOutput: "Mute output",
        unmuteOutput: "Unmute output",
        muteInput: "Mute microphone",
        unmuteInput: "Unmute microphone",
        muted: "Muted",
        percentFormat: "%d%%",
        noOutputVolume: "This device sets its own volume",
        noInputLevel: "This microphone sets its own level",
        noOutputMute: "This device cannot be muted from the Mac",
        noInputMute: "This microphone cannot be muted from the Mac",
        noOutputDevice: "No output device",
        noInputDevice: "No input device",
        inUse: "in use",
        settingsLink: "Sound Settings…",
        transportBuiltIn: "Built-in",
        transportUSB: "USB",
        transportBluetooth: "Bluetooth",
        transportHDMI: "HDMI",
        transportDisplayPort: "DisplayPort",
        transportAirPlay: "AirPlay",
        transportThunderbolt: "Thunderbolt",
        transportContinuity: "Continuity",
        transportVirtual: "Virtual",
        transportAggregate: "Aggregate")
}

extension FeatureStrings {
    static func sound(_ language: AppLanguage) -> SoundStrings {
        switch language {
        case .enUS: return .enUS
        }
    }
}
