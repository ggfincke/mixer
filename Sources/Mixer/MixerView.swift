// Sources/Mixer/MixerView.swift
// menu bar popover: one row per playing app plus footer controls

import AppKit
import SwiftUI

struct MixerView: View {
    let model: MixerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.visibleApps.isEmpty {
                Text("Nothing is playing")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else {
                ForEach(Array(model.visibleApps.enumerated()), id: \.element.id) { index, app in
                    if index > 0 { Divider().padding(.horizontal, 12) }
                    AppRow(model: model, app: app)
                    if model.isExpanded(app) {
                        ForEach(model.browserTabs.tabs(for: app.id)) { tab in
                            TabRow(model: model, app: app, tab: tab)
                        }
                    }
                }
            }

            Divider()
            footer
        }
        .frame(width: 340)
        .onAppear { model.popoverOpened() }
        .onDisappear { model.popoverClosed() }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.permissionDenied {
                HStack {
                    Text("Mixer needs System Audio Recording access to change app volumes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Settings") { AudioCapturePermission.openSettings() }
                        .controlSize(.small)
                    Button("Retry") { model.recheckPermission() }
                        .controlSize(.small)
                }
            }
            HStack {
                // tucked in a menu so it can't be unchecked by a stray click
                Menu {
                    Toggle("Launch at Login", isOn: Binding(
                        get: { model.launchAtLogin },
                        set: { model.setLaunchAtLogin($0) }
                    ))
                    if model.loginItemNeedsApproval {
                        Text("Needs approval in Login Items settings")
                    }
                    Divider()
                    Button("Set Up Browser Extension…") { BrowserSetup.install() }
                } label: {
                    Image(systemName: "gearshape")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Settings")
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(12)
    }
}

private struct AppRow: View {
    let model: MixerModel
    let app: AudioApp

    var body: some View {
        let media = model.media(for: app)
        let settings = model.settings(for: app)
        HStack(spacing: 10) {
            artwork(media)
                .frame(width: 40, height: 40)

            VStack(alignment: .leading, spacing: 4) {
                title(media)
                if let media {
                    Text(media.subtitle ?? app.name)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                VolumeControls(
                    style: .app,
                    volume: settings.volume,
                    isMuted: settings.muted,
                    setVolume: { volume in model.update(app) { $0.volume = volume } },
                    toggleMute: { model.update(app) { $0.muted.toggle() } },
                    onEditingChanged: { model.setAdjusting($0, app) }
                )
                if let error = model.tapErrors[app.id] {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }

            VStack(alignment: .trailing, spacing: 6) {
                if let media {
                    transport(media)
                }
                DeviceMenu(model: model, app: app)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func title(_ media: NowPlayingInfo?) -> some View {
        HStack(spacing: 4) {
            Text(media?.title ?? app.name)
                .font(.headline)
                .lineLimit(1)
            // browsers w/ the extension connected drop down into their tabs
            if !model.browserTabs.tabs(for: app.id).isEmpty {
                Button { model.toggleExpanded(app) } label: {
                    Image(systemName: model.isExpanded(app) ? "chevron.down" : "chevron.right")
                        .font(.caption.bold())
                }
                .buttonStyle(.borderless)
                .help(model.isExpanded(app) ? "Hide Tabs" : "Show Tabs")
            }
        }
    }

    private func transport(_ media: NowPlayingInfo) -> some View {
        HStack(spacing: 8) {
            Button { model.nowPlaying.send(.togglePlayPause) } label: {
                Image(systemName: media.isPlaying ? "pause.fill" : "play.fill")
            }
            .help(media.isPlaying ? "Pause" : "Play")
            Button { model.nowPlaying.send(.nextTrack) } label: {
                Image(systemName: "forward.fill")
            }
            .help("Next")
        }
        .buttonStyle(.borderless)
        .font(.title3)
    }

    // album art w/ the app icon badged in the corner, like the system now playing menu
    @ViewBuilder
    private func artwork(_ media: NowPlayingInfo?) -> some View {
        if let image = media?.artwork {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .bottomTrailing) {
                    icon
                        .frame(width: 18, height: 18)
                        .offset(x: 4, y: 4)
                }
        } else {
            icon
        }
    }

    @ViewBuilder
    private var icon: some View {
        if let image = app.icon {
            Image(nsImage: image).resizable()
        } else {
            Image(systemName: "app.dashed")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.secondary)
                .padding(4)
        }
    }
}

// one browser tab under its app row: favicon, title, mute & a 0-100% slider
private struct TabRow: View {
    let model: MixerModel
    let app: AudioApp
    let tab: BrowserTab

    var body: some View {
        HStack(spacing: 8) {
            favicon
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 4) {
                Text(tab.title.isEmpty ? tab.host : tab.title)
                    .font(.subheadline)
                    .lineLimit(1)
                VolumeControls(
                    style: .tab,
                    volume: model.tabVolume(for: tab),
                    isMuted: tab.isMuted,
                    setVolume: { model.browserTabs.setVolume($0, tab: tab, browser: app.id) },
                    toggleMute: { model.browserTabs.setMuted(!tab.isMuted, tab: tab, browser: app.id) }
                )
            }
        }
        .padding(.leading, 62)
        .padding(.trailing, 12)
        .padding(.vertical, 6)
    }

    // the url is page-controlled, so only https & inline data are ever fetched
    @ViewBuilder
    private var favicon: some View {
        let globe = Image(systemName: "globe").foregroundStyle(.secondary)
        if let url = tab.favIconURL, ["https", "data"].contains(url.scheme?.lowercased()) {
            AsyncImage(url: url) { image in
                image.resizable()
            } placeholder: {
                globe
            }
        } else {
            globe
        }
    }
}

// mute button, slider & percent label, shared by app & tab rows
private struct VolumeControls: View {
    // what differs between the two kinds of row
    struct Style {
        let range: ClosedRange<Double>
        // a value the slider sticks to when dragged close; 100% for apps, since that's what drops the tap
        let snapPoint: Double?
        let sliderSize: ControlSize
        let muteHelp: String
        let unmuteHelp: String

        static let app = Style(range: 0 ... 2, snapPoint: 1, sliderSize: .small, muteHelp: "Mute", unmuteHelp: "Unmute")
        static let tab = Style(range: 0 ... 1, snapPoint: nil, sliderSize: .mini, muteHelp: "Mute Tab", unmuteHelp: "Unmute Tab")
    }

    let style: Style
    let volume: Float
    let isMuted: Bool
    let setVolume: (Float) -> Void
    let toggleMute: () -> Void
    var onEditingChanged: (Bool) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: toggleMute) {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 18)
            }
            .buttonStyle(.borderless)
            .help(isMuted ? style.unmuteHelp : style.muteHelp)

            Slider(value: snappedVolume, in: style.range, onEditingChanged: onEditingChanged)
                .controlSize(style.sliderSize)
                .disabled(isMuted)

            Text("\(Int((volume * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)
        }
    }

    private var snappedVolume: Binding<Double> {
        Binding(
            get: { Double(volume) },
            set: { value in
                if let snapPoint = style.snapPoint, abs(value - snapPoint) < 0.04 {
                    setVolume(Float(snapPoint))
                } else {
                    setVolume(Float(value))
                }
            }
        )
    }
}

// output picker for one app row
private struct DeviceMenu: View {
    let model: MixerModel
    let app: AudioApp

    private var settings: AppSettings { model.settings(for: app) }

    var body: some View {
        Menu {
            Button {
                model.update(app) { $0.outputUID = nil }
            } label: {
                checkmarkLabel("System Default", checked: settings.outputUID == nil)
            }
            Divider()
            ForEach(model.outputs.devices) { device in
                Button {
                    model.update(app) { $0.outputUID = device.uid }
                } label: {
                    checkmarkLabel(device.name, checked: settings.outputUID == device.uid)
                }
            }
        } label: {
            Image(systemName: settings.outputUID == nil ? "hifispeaker" : "hifispeaker.fill")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(deviceHelp)
    }

    private var deviceHelp: String {
        guard let uid = settings.outputUID else { return "Output: System Default" }
        let name = model.outputs.devices.first { $0.uid == uid }?.name
        return "Output: \(name ?? "Disconnected device (using default)")"
    }

    @ViewBuilder
    private func checkmarkLabel(_ title: String, checked: Bool) -> some View {
        if checked {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }
}
