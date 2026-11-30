// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Robles Consulting LLC

import AppKit
import SwiftUI

/// The menu panel's Sound section: one card for what plays and one for what
/// records. Each card has the volume of the device in use on top and the
/// devices to switch to under it, so a volume and a device change are both
/// one click from the panel.
struct SoundPanelSection: View {
    var collapsible = true
    @ObservedObject private var service = SoundService.shared
    @ObservedObject private var l10n = L10n.shared

    private var text: SoundStrings { FeatureStrings.sound(l10n.language) }

    var body: some View {
        PanelSection(.sound, title: text.title, collapsible: collapsible) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(SoundDirection.allCases, id: \.self) { direction in
                    SoundEndpointCard(direction: direction,
                                      endpoint: service.snapshot[direction],
                                      isLoaded: service.isLoaded,
                                      text: text,
                                      setVolume: { service.setVolume($0, direction) },
                                      setMuted: { service.setMuted($0, direction) },
                                      select: { service.select($0, direction) })
                }
                HStack {
                    Spacer(minLength: 0)
                    Button(text.settingsLink, action: Self.openSoundSettings)
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
            }
        }
        // Core Audio reports every later change. The section showing and the
        // panel opening are the two moments it reads on its own; the popover
        // keeps its views between openings, so its notice counts too.
        .onAppear { service.foreground() }
        .onReceive(NotificationCenter.default.publisher(for: .menuPanelWillShow)) { _ in service.foreground() }
    }

    private static func openSoundSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// One side of the Mac's sound: its level, then its devices.
struct SoundEndpointCard: View {
    let direction: SoundDirection
    let endpoint: SoundEndpoint
    /// False until the first reading arrives, so an empty list is not yet
    /// called "no device".
    let isLoaded: Bool
    let text: SoundStrings
    let setVolume: (Double) -> Void
    let setMuted: (Bool) -> Void
    let select: (SoundDevice) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.notchPresentation) private var notchPresentation

    private var isMuted: Bool { endpoint.muted == true }
    private var mutedColor: Color { PanelMetricColor.red(for: colorScheme) }
    private var inset: CGFloat { PanelRowMetrics.horizontalInset(island: notchPresentation) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            level.panelRowInsets()
            ForEach(Array(endpoint.devices.enumerated()), id: \.element.id) { index, device in
                // The first line closes the level row across the card; the
                // others start under the names, as in every panel list.
                separator(leading: index == 0 ? inset : PanelRowMetrics.separatorInset(island: notchPresentation))
                SoundDeviceRow(name: device.name,
                               transport: text.transport(device.transport),
                               isCurrent: device.id == endpoint.currentID,
                               label: text.deviceLabel(device, isCurrent: device.id == endpoint.currentID)) {
                    select(device)
                }
            }
            if isLoaded, endpoint.devices.isEmpty {
                separator(leading: inset)
                Text(text.noDevice(direction))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .panelRowInsets()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelCard(interactive: false, padded: false)
    }

    private func separator(leading: CGFloat) -> some View {
        Divider()
            .padding(.leading, leading)
            .padding(.trailing, inset)
            .accessibilityHidden(true)
    }

    private var level: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(text.title(direction))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text(levelText)
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(isMuted ? mutedColor : Color.primary)
            }
            if endpoint.currentID != nil {
                HStack(spacing: PanelRowMetrics.iconSpacing) {
                    muteButton
                    if let volume = endpoint.volume {
                        // Dragging a muted device's slider unmutes it, so the
                        // slider stays live and only dims.
                        Slider(value: Binding(get: { volume }, set: setVolume), in: 0...1) {
                            Text(text.levelLabel(direction))
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .opacity(isMuted ? 0.55 : 1)
                        .accessibilityValue(levelText)
                    } else {
                        Text(text.noLevelControl(direction))
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    private var levelText: String {
        if isMuted { return text.muted }
        return endpoint.volume.map(text.percent) ?? ""
    }

    /// The glyph sits in the icon column, so the slider starts where the
    /// device names do.
    private var muteButton: some View {
        let canMute = endpoint.muted != nil
        let tint = isMuted ? mutedColor : Color.primary
        return Button {
            setMuted(!isMuted)
        } label: {
            Image(systemName: SoundFormat.symbol(direction, volume: endpoint.volume, muted: endpoint.muted))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(canMute ? tint : Color.secondary)
                .frame(width: PanelRowMetrics.iconWidth, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(tint.opacity(canMute ? (isMuted ? 0.16 : 0.08) : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canMute)
        .help(canMute ? text.muteAction(direction, muted: isMuted) : text.noMuteControl(direction))
        .accessibilityLabel(canMute ? text.muteAction(direction, muted: isMuted) : text.noMuteControl(direction))
    }
}

/// A device to switch to. The one in use carries the tick, as in a menu.
private struct SoundDeviceRow: View {
    let name: String
    let transport: String
    let isCurrent: Bool
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: PanelRowMetrics.iconSpacing) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(isCurrent ? 1 : 0)
                    .frame(width: PanelRowMetrics.iconWidth)
                Text(name)
                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text(transport)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            .panelRowInsets()
            .background(PanelRowHighlight(isVisible: hovering && !isCurrent))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
    }
}
