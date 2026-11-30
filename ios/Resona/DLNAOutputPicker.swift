import SwiftUI
#if os(iOS)
import AVKit
import UIKit
#endif

struct AudioOutputSectionHeader: View {
    let title: String
    var scanning = false
    let refresh: () -> Void

    var body: some View {
        HStack {
            Text(title).font(.headline).foregroundStyle(Theme.ink)
            Spacer(minLength: 12)
            Button(action: refresh) {
                HStack(spacing: 6) {
                    if scanning { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise") }
                    Text(scanning ? "搜索中" : "刷新")
                }.font(.subheadline)
                    .frame(minHeight: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accent)
            .disabled(scanning)
            .accessibilityLabel("\(scanning ? "正在搜索" : "刷新")\(title)")
        }
    }
}

struct AudioOutputDeviceLabel: View {
    let name: String
    let symbol: String
    let detail: String
    var selected = false
    var connecting = false
    var opensSystemPicker = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).frame(width: 24)
                .foregroundStyle(selected || connecting ? Theme.accent : Theme.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.body.weight(selected ? .semibold : .regular))
                    .foregroundStyle(Theme.ink).lineLimit(2)
                Text(detail).font(.caption).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if connecting { ProgressView().controlSize(.small) }
            else if selected { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
            else if opensSystemPicker { Image(systemName: "chevron.right").foregroundStyle(Theme.secondary) }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background(selected ? Theme.selected : Theme.surface, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
    }
}

struct DirectAirPlayOutputSection: View {
    @EnvironmentObject private var player: PlayerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AudioOutputSectionHeader(title: "AirPlay 音箱") { player.refreshDirectAirPlayDevices() }
            ForEach(player.directAirPlayOutputs) { device in
                let selected = player.directAirPlayID == device.id
                let connecting = player.directAirPlayConnectingID == device.id
                Button {
                    if selected { player.disconnectDirectAirPlay() }
                    else { player.selectDirectAirPlay(device.id) }
                } label: {
                    AudioOutputDeviceLabel(name: device.name, symbol: "airplayaudio",
                                           detail: connecting ? "正在连接…" : selected ? "已连接 · 点击断开" : "点击投送",
                                           selected: selected, connecting: connecting)
                }.buttonStyle(.plain)
                    .accessibilityValue(selected ? "已选择" : connecting ? "正在连接" : "")
            }
            if player.directAirPlayOutputs.isEmpty {
                Text("未发现可直连的 AirPlay 音箱")
                    .font(.subheadline).foregroundStyle(Theme.muted).padding(.vertical, 6)
            }
            if player.directAirPlayID != nil {
                Button("断开连接，切回本机播放") { player.disconnectDirectAirPlay() }
                    .buttonStyle(.plain).font(.subheadline).foregroundStyle(Theme.accent).frame(minHeight: 32)
                HStack {
                    Image(systemName: "speaker.wave.2")
                    Slider(value: $player.volume, in: 0...1).accessibilityLabel("AirPlay 音箱音量")
                }.foregroundStyle(Theme.secondary)
            }
            if let error = player.directAirPlayError {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Text("支持直连的音箱可在此点选；AirPlay 2 或需要配对的设备请使用系统列表。")
                .font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
        .task { player.refreshDirectAirPlayDevices() }
    }
}

struct DLNAOutputSection: View {
    @EnvironmentObject private var player: PlayerModel
    @EnvironmentObject private var library: LibraryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AudioOutputSectionHeader(title: "DLNA 音箱", scanning: player.dlnaScanning) {
                Task { await player.scanDLNADevices(session: library.session) }
            }
            ForEach(player.dlnaDevices) { device in
                let selected = player.dlnaDevice?.id == device.id
                Button { player.selectDLNADevice(selected ? nil : device) } label: {
                    AudioOutputDeviceLabel(name: device.name, symbol: "hifispeaker",
                                           detail: selected && player.dlnaConnecting ? "正在连接…" : selected ? "已连接 · 点击断开" : "点击投送",
                                           selected: selected, connecting: selected && player.dlnaConnecting)
                }.buttonStyle(.plain)
                    .accessibilityValue(selected ? "已选择" : "")
            }
            if player.dlnaDevices.isEmpty {
                Text(player.dlnaScanning ? "正在搜索局域网内的音箱…" : "未发现 DLNA 音箱")
                    .font(.subheadline).foregroundStyle(Theme.muted)
                    .padding(.vertical, 6)
            }
            if let selected = player.dlnaDevice {
                Button("断开连接，切回本机播放") { player.selectDLNADevice(nil) }
                    .buttonStyle(.plain).font(.subheadline).foregroundStyle(Theme.accent)
                    .frame(minHeight: 32)
                if selected.renderingURL != nil {
                    HStack {
                        Image(systemName: "speaker.wave.2")
                        Slider(value: $player.volume, in: 0...1).accessibilityLabel("DLNA 音箱音量")
                    }.foregroundStyle(Theme.secondary)
                }
            }
            if let message = player.dlnaDiscoveryMessage {
                Text(message).font(.caption).foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.updatesFrequently)
                #if os(iOS)
                Button("打开系统设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }.buttonStyle(.plain).font(.subheadline).foregroundStyle(Theme.accent).frame(minHeight: 32)
                #endif
            }
            if let error = player.dlnaError {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Text("本机与音箱需连接同一网络。投送以原速播放，音频格式需由音箱支持。本机中继播放时请保持 App 在前台。")
                .font(.caption).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
        .task { await player.scanDLNADevices(session: library.session) }
    }
}

#if os(iOS)
// Keep Apple's route picker as the actual control; the complete row is its touch target.
final class FullWidthAirPlayRoutePickerView: AVRoutePickerView {
    var onPrepare: (() -> Void)?
    var fullWidth = false
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let button = subviews.compactMap({ $0 as? UIButton }).first else { return }
        if fullWidth {
            button.frame = bounds
            button.accessibilityLabel = "AirPlay 与蓝牙，打开系统设备列表"
        }
        button.removeTarget(self, action: #selector(prepare), for: .touchDown)
        button.addTarget(self, action: #selector(prepare), for: .touchDown)
    }
    @objc private func prepare() { onPrepare?() }
}

struct AirPlayRoutePicker: UIViewRepresentable {
    let player: PlayerModel
    var fullWidth = false

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeUIView(context: Context) -> FullWidthAirPlayRoutePickerView {
        let picker = FullWidthAirPlayRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.delegate = context.coordinator
        updateUIView(picker, context: context)
        return picker
    }

    func updateUIView(_ picker: FullWidthAirPlayRoutePickerView, context: Context) {
        context.coordinator.player = player
        picker.fullWidth = fullWidth
        picker.tintColor = fullWidth ? .clear : UIColor(Theme.secondary)
        picker.activeTintColor = fullWidth ? .clear : UIColor(Theme.accent)
        picker.onPrepare = { [weak player] in player?.prepareForAudioRouteSelection() }
        picker.setNeedsLayout()
    }

    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var player: PlayerModel
        init(player: PlayerModel) { self.player = player }
        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            MainActor.assumeIsolated { player.prepareForAudioRouteSelection() }
        }
        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            MainActor.assumeIsolated { player.handleAudioRouteSelectionEnded() }
        }
    }
}

struct AudioOutputPicker: View {
    @EnvironmentObject private var player: PlayerModel
    @State private var presenting = false
    var body: some View {
        Button { presenting = true } label: {
            Image(systemName: player.isCastingDLNA ? "hifispeaker.fill" : "airplayaudio")
                .foregroundStyle(player.isCastingDLNA || player.airPlayActive || player.directAirPlayConnectingID != nil ? Theme.accent : Theme.secondary)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("播放至音箱")
        .accessibilityValue(player.outputName)
        .sheet(isPresented: $presenting) { AudioOutputPanel() }
    }
}

struct AudioOutputPanel: View {
    @EnvironmentObject private var player: PlayerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    DirectAirPlayOutputSection()
                    DisclosureGroup("更多设备（AirPlay 2 与蓝牙）") {
                        AudioOutputDeviceLabel(name: player.activeOutput.name,
                                               symbol: "airplayaudio", detail: "打开系统设备列表",
                                               opensSystemPicker: true)
                            .accessibilityHidden(true)
                            .overlay { AirPlayRoutePicker(player: player, fullWidth: true) }
                            .accessibilityElement(children: .contain)
                            .padding(.top, 8)
                    }.font(.subheadline).tint(Theme.accent)
                    Divider()
                    DLNAOutputSection()
                }.padding(20)
            }
            .foregroundStyle(Theme.ink).background(Theme.paper).tint(Theme.accent)
            .navigationTitle("播放至音箱")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}
#endif
