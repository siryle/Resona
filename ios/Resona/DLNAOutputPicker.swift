import SwiftUI

struct DLNAOutputSection: View {
    @EnvironmentObject private var player: PlayerModel
    @EnvironmentObject private var library: LibraryModel
    @State private var address = ""
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("DLNA 音箱").font(.headline)
                Spacer()
                Button {
                    Task { await player.scanDLNADevices(session: library.session) }
                } label: {
                    if player.dlnaScanning { ProgressView().controlSize(.small) }
                    else { Label("搜索", systemImage: "arrow.clockwise") }
                }
                .disabled(player.dlnaScanning)
                .accessibilityLabel(player.dlnaScanning ? "正在搜索 DLNA 音箱" : "搜索 DLNA 音箱")
            }
            if let selected = player.dlnaDevice {
                Label(player.dlnaConnecting ? "正在连接 \(selected.name)…" : "已选择 \(selected.name)", systemImage: "hifispeaker.fill")
                    .font(.subheadline).foregroundStyle(Theme.accent)
                    .fixedSize(horizontal: false, vertical: true)
                Button("停止投送，切回本机") { player.selectDLNADevice(nil) }
                if selected.renderingURL != nil {
                    HStack {
                        Image(systemName: "speaker.wave.2")
                        Slider(value: $player.volume, in: 0...1)
                            .accessibilityLabel("DLNA 音箱音量")
                    }
                }
            }
            ForEach(player.dlnaDevices) { device in
                Button { player.selectDLNADevice(device) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "hifispeaker")
                        Text(device.name).multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        if player.dlnaDevice?.id == device.id { Image(systemName: "checkmark") }
                    }
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(player.dlnaDevice?.id == device.id ? Theme.accent : Theme.ink)
                .accessibilityValue(player.dlnaDevice?.id == device.id ? "已选择" : "")
            }
            if player.dlnaDevices.isEmpty {
                Text(player.dlnaScanning ? "正在搜索局域网内的音箱…" : "未发现 DLNA 音箱。请确认音箱和本机连接同一网络，或手动添加。")
                    .font(.caption).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("手动添加音箱") {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("设备描述地址（http://…/description.xml）", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .accessibilityLabel("DLNA 设备描述地址")
                        .onSubmit { addDevice() }
                    Button(adding ? "正在添加…" : "添加音箱") { addDevice() }
                        .disabled(adding || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding(.top, 8)
            }.font(.subheadline)
            if let error = player.dlnaError {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            Text("投送时以原速播放，音频格式需由音箱支持。本机中继播放时请保持 App 在前台。")
                .font(.caption).foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task {
            if player.dlnaDevices.isEmpty { await player.scanDLNADevices(session: library.session) }
        }
    }

    private func addDevice() {
        guard !adding else { return }
        adding = true
        Task {
            await player.addDLNADevice(address)
            adding = false
        }
    }
}

#if os(iOS)
struct AudioOutputPicker: View {
    @EnvironmentObject private var player: PlayerModel
    @State private var presenting = false
    var body: some View {
        Button { presenting = true } label: {
            Image(systemName: player.isCastingDLNA ? "hifispeaker.fill" : "airplayaudio")
                .foregroundStyle(player.isCastingDLNA ? Theme.accent : Theme.secondary)
                .frame(width: 44, height: 44)
        }
        .accessibilityLabel("播放至音箱")
        .accessibilityValue(player.outputName)
        .sheet(isPresented: $presenting) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        HStack {
                            Label("AirPlay 与蓝牙", systemImage: "airplayaudio")
                            Spacer()
                            AirPlayRoutePicker(player: player).frame(width: 44, height: 44)
                        }
                        Divider()
                        DLNAOutputSection()
                    }.padding(20)
                }
                .foregroundStyle(Theme.ink).background(Theme.paper)
                .navigationTitle("播放至音箱")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { presenting = false } } }
            }
        }
    }
}
#endif
