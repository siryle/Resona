import SwiftUI
import AppKit

private enum Section: String, CaseIterable {
    case tracks = "全部音乐", albums = "专辑", artists = "艺术家", favorites = "我喜欢的", downloads = "已下载"
    var symbol: String {
        switch self {
        case .tracks: return "music.note.list"
        case .albums: return "square.stack"
        case .artists: return "person.2"
        case .favorites: return "heart"
        case .downloads: return "arrow.down.circle"
        }
    }
}

struct DesktopView: View {
    @EnvironmentObject private var library: LibraryModel
    @EnvironmentObject private var player: PlayerModel
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue
    @Environment(\.colorScheme) private var colorScheme
    @Binding var showingSettings: Bool
    @State private var section = Section.tracks
    @State private var query = ""
    @State private var album: Album?
    @State private var artist: String?
    @State private var showQueue = false
    @State private var showLibraryMenu = false
    @State private var selecting = false
    @State private var selection = TrackSelection()
    @State private var showSelectionFilters = false
    @StateObject private var batch = TrackBatchActions()

    private var collectionTracks: [Track] {
        let source: [Track]
        if section == .downloads {
            let current = Dictionary(library.tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            source = library.libraryDownloads.map { current[$0.id] ?? $0 }
        } else { source = library.tracks }
        return source.filter {
            (section != .favorites || $0.favorite) &&
            (album == nil || ($0.album == album?.title && $0.albumArtist == album?.artist)) &&
            (artist == nil || $0.artist == artist || $0.albumArtist == artist)
        }
    }
    private var tracks: [Track] {
        selection.filtered(collectionTracks, downloadedIDs: Set(library.downloaded.map(\.id)))
    }
    private var selectedTracks: [Track] {
        selection.selected(in: collectionTracks)
    }
    private var songCollection: Bool {
        !showingSettings && !player.expanded && !(section == .albums && album == nil) && !(section == .artists && artist == nil)
    }
    private var title: String { showingSettings ? "设置" : album?.title ?? artist ?? section.rawValue }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            VStack(spacing: 0) {
                header
                Divider()
                HStack(spacing: 0) {
                    Group {
                        if showingSettings { ServerSettings() }
                        else if player.expanded { ListeningView() }
                        else { collection }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if showQueue { queue.frame(width: 290).transition(.move(edge: .trailing)) }
                }
                Divider()
                ZStack {
                    DesktopPlaybackBar(showingSettings: $showingSettings, showQueue: $showQueue)
                        .opacity(selecting && songCollection ? 0 : 1)
                        .disabled(selecting && songCollection)
                        .allowsHitTesting(!(selecting && songCollection))
                        .accessibilityHidden(selecting && songCollection)
                    if selecting && songCollection { selectionActions }
                }
            }.background(Theme.paper)
        }.foregroundStyle(Theme.ink)
        .onExitCommand {
            cancelSelection()
            player.expanded = false
            showQueue = false
        }
        .onChange(of: section) { _, _ in resetCollection() }
        .onChange(of: album?.id) { _, _ in resetCollection() }
        .onChange(of: artist) { _, _ in resetCollection() }
        .onChange(of: library.libraryScope) { _, _ in resetCollection() }
        .onChange(of: showingSettings) { _, value in if value { cancelSelection() } }
        .onChange(of: player.expanded) { _, value in if value { cancelSelection() } }
        .alert("Resona", isPresented: Binding(get: { library.error != nil || player.error != nil }, set: { if !$0 { library.error = nil; player.error = nil } })) {
            Button("好", role: .cancel) { library.error = nil; player.error = nil }
        } message: { Text(player.error ?? library.error ?? "") }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 10) {
                if let url = Bundle.main.url(forResource: "BrandIcon", withExtension: "png"), let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().frame(width: 34, height: 34).clipShape(RoundedRectangle(cornerRadius: 9))
                }
                Text("Resona.").font(.system(size: 26, weight: .semibold, design: .rounded))
            }.padding(.top, 44).padding(.horizontal, 10)
            Text("你的音乐空间").font(.caption).foregroundStyle(Theme.muted).padding(.horizontal, 12)
            Button { showLibraryMenu.toggle() } label: {
                HStack(spacing: 12) {
                    Image(systemName: library.libraryScope == "local" ? "internaldrive" : "cloud")
                        .frame(width: 20, height: 20, alignment: .center)
                    Text(library.libraryScope == "local" ? "本地音乐库" : "网盘音乐库")
                        .fontWeight(.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                }
                .font(.system(size: 13.5))
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .leading)
                .padding(.horizontal, 12)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border) }
                .contentShape(Rectangle())
                .foregroundStyle(Theme.accent)
            }.buttonStyle(.plain).help("切换音乐库")
                .accessibilityLabel("音乐库")
                .accessibilityValue(library.libraryScope == "local" ? "本地音乐库" : "网盘音乐库")
            .popover(isPresented: $showLibraryMenu, arrowEdge: .trailing) {
                VStack(spacing: 4) {
                    ForEach(["local", "cloud"], id: \.self) { scope in
                        Button {
                            showLibraryMenu = false
                            guard scope != library.libraryScope else { return }
                            album = nil; artist = nil; query = ""
                            Task { await library.selectLibrary(scope) }
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: scope == "local" ? "internaldrive" : "cloud")
                                    .frame(width: 24, height: 20)
                                    .foregroundStyle(library.libraryScope == scope ? Theme.accent : Theme.muted)
                                Text(scope == "local" ? "本地音乐库" : "网盘音乐库")
                                Spacer(minLength: 8)
                                if library.libraryScope == scope { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                            }.font(.system(size: 14)).padding(.horizontal, 12).frame(height: 40)
                                .background(library.libraryScope == scope ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.padding(8).frame(width: 220).foregroundStyle(Theme.ink).background(Theme.surface)
            }
            VStack(spacing: 6) {
                ForEach(Section.allCases, id: \.self) { item in
                    let active = section == item && !showingSettings
                    Button {
                        section = item; album = nil; artist = nil; query = ""; player.expanded = false; showingSettings = false
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: item.symbol).frame(width: 24, height: 20, alignment: .center)
                                .foregroundStyle(active ? Theme.accent : Theme.muted)
                            Text(item.rawValue).frame(maxWidth: .infinity, alignment: .leading)
                        }
                            .font(.system(size: 14, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? Theme.ink : Theme.secondary)
                            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .leading).padding(.horizontal, 14)
                            .background(active ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 9))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            Spacer()
            if !library.downloading.isEmpty {
                ProgressView("正在下载 \(library.downloading.count) 首").font(.caption).controlSize(.small).padding(.horizontal, 10)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Circle().fill(library.offline ? Theme.muted : Theme.ok).frame(width: 7, height: 7)
                    Text(library.offline ? "离线音乐空间" : "已连接音乐服务器")
                }.foregroundStyle(Theme.secondary)
                Text("\(library.libraryDownloads.count) 首已下载 · 随时聆听").font(.caption2).foregroundStyle(Theme.muted)
            }.font(.caption).padding(.horizontal, 10).padding(.bottom, 18)
        }.padding(.horizontal, 14).frame(width: 204).frame(maxHeight: .infinity, alignment: .top).background(Theme.sidebar)
            .overlay(alignment: .trailing) { Rectangle().fill(Theme.border).frame(width: 1) }
    }

    private var header: some View {
        HStack(spacing: 16) {
            if player.expanded {
                Button { player.expanded = false } label: { Image(systemName: "chevron.down") }.help("收起播放页")
            } else if !showingSettings && (album != nil || artist != nil) {
                Button { album = nil; artist = nil } label: { Image(systemName: "chevron.left") }.help("返回")
            }
            Text(player.expanded ? "正在播放" : title)
                .font(.system(size: 24, weight: .semibold)).lineLimit(1)
            Spacer()
            if library.busy { ProgressView().controlSize(.small) }
            if !showingSettings && !songCollection && !selecting { HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                TextField("搜索歌曲、专辑、艺术家", text: $query).textFieldStyle(.plain)
                    .onSubmit { player.expanded = false; selection.query = query }
                if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
            }.padding(10).frame(width: 255).background(Theme.surface, in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.border) } }
            Button {
                appearanceRaw = (colorScheme == .dark ? AppearanceMode.light : .dark).rawValue
            } label: {
                Image(systemName: colorScheme == .dark ? "sun.max" : "moon")
            }.help(colorScheme == .dark ? "切换为日间纸韵" : "切换为夜间黑胶")
                .accessibilityLabel(colorScheme == .dark ? "切换为日间纸韵" : "切换为夜间黑胶")
            Button { Task { await library.refresh() } } label: { Image(systemName: "arrow.clockwise") }.disabled(library.busy).help("刷新音乐库")
            Button { player.expanded = false; showingSettings = true } label: { Image(systemName: "gearshape") }.help("设置与服务器登录")
        }.buttonStyle(.borderless).padding(.horizontal, 28).frame(height: 70)
    }

    private var collection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("YOUR PERSONAL MUSIC UNIVERSE").font(.system(size: 9, weight: .medium)).tracking(3).foregroundStyle(Theme.muted)
                    Text(library.offline ? "已下载的旋律，始终在身边。连接服务器请前往设置。" : "让每一份热爱，产生共鸣。")
                        .font(.callout).foregroundStyle(Theme.muted)
                }.padding(.vertical, 12)
                if section == .albums && album == nil {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 24)], spacing: 28) {
                        ForEach(library.albums.filter { query.isEmpty || "\($0.title) \($0.artist)".localizedCaseInsensitiveContains(query) }) { item in
                            Button { album = item } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    Artwork(path: item.artwork)
                                    Text(item.title).font(.headline).lineLimit(1)
                                    Text(item.artist).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                                }
                            }.buttonStyle(.plain)
                        }
                    }
                } else if section == .artists && artist == nil {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 20)]) {
                        ForEach(library.artists.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { item in
                            Button { artist = item.name } label: {
                                HStack {
                                    Artwork(path: item.artwork, fallback: String(item.name.prefix(1)))
                                        .frame(width: 48, height: 48).clipShape(Circle())
                                    VStack(alignment: .leading) { Text(item.name); Text("\(item.tracks) 首").font(.caption).foregroundStyle(Theme.muted) }
                                    Spacer()
                                }.padding(14).background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                                    .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.border) }
                            }.buttonStyle(.plain)
                        }
                    }
                } else {
                    let visibleTracks = tracks
                    if selecting {
                        selectionToolbar
                    } else {
                        VStack(spacing: 16) {
                            HStack(spacing: 10) {
                                Button { playAll() } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "play.fill").font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(Theme.accentOn).frame(width: 28, height: 28).background(Theme.accentFill, in: Circle())
                                        Text("全部播放").font(.system(size: 14, weight: .medium))
                                    }
                                }.disabled(visibleTracks.isEmpty).accessibilityLabel("全部播放")
                                Text("（共 \(visibleTracks.count) 首）").font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.secondary)
                                Spacer()
                                Button { selecting = true; showQueue = false } label: { Image(systemName: "checklist").collectionIcon() }
                                    .accessibilityLabel("选歌").help("选歌").disabled(visibleTracks.isEmpty)
                                Button { playAll(shuffle: true) } label: { Image(systemName: "shuffle").collectionIcon() }
                                    .accessibilityLabel("随机播放").help("随机播放").disabled(visibleTracks.isEmpty)
                            }.buttonStyle(.plain)
                            trackSearchControls
                        }
                    }
                    if visibleTracks.isEmpty {
                        ContentUnavailableView(collectionTracks.isEmpty ? "等待下一次共鸣" : "没有匹配的歌曲", systemImage: collectionTracks.isEmpty ? "opticaldisc" : "magnifyingglass", description: Text(collectionTracks.isEmpty ? "在设置中连接服务器并下载音乐，之后可离线播放。" : "试试其他关键词或取消筛选，已选歌曲会保留。"))
                            .frame(maxWidth: .infinity).padding(.top, 55)
                    }
                    LazyVStack(spacing: 0) {
                        ForEach(Array(visibleTracks.enumerated()), id: \.element.id) { index, track in
                            trackRow(track, index: index, queue: visibleTracks)
                            Divider().opacity(0.45)
                        }
                    }
                }
            }.padding(30)
        }
    }

    private var selectionActions: some View {
        let chosen = selectedTracks
        let downloadedIDs = Set(library.downloaded.map(\.id))
        return HStack(spacing: 10) {
            Text("已选 \(chosen.count) 首").font(.callout).monospacedDigit()
            if batch.busy {
                ProgressView().controlSize(.small)
                Text("\(batch.completed) / \(batch.total)").font(.caption).monospacedDigit()
            }
            Spacer()
            Button { runBatch(.download) } label: { Image(systemName: "arrow.down.to.line").collectionIcon() }
                .help("下载所选歌曲").accessibilityLabel("下载所选歌曲")
                .disabled(batch.busy || library.session == nil || library.offline || chosen.isEmpty ||
                          chosen.allSatisfy { downloadedIDs.contains($0.id) })
            Button { runBatch(.favorite) } label: { Image(systemName: "heart").collectionIcon() }
                .help("喜欢所选歌曲").accessibilityLabel("喜欢所选歌曲")
                .disabled(batch.busy || library.session == nil || library.offline || chosen.isEmpty || chosen.allSatisfy(\.favorite))
            Button {
                player.append(chosen, session: library.session)
                cancelSelection()
            } label: { Image(systemName: "text.badge.plus").collectionIcon() }
                .help("加入播放列表").accessibilityLabel("加入播放列表")
                .disabled(batch.busy || chosen.isEmpty)
        }.buttonStyle(.plain).padding(.horizontal, 30).frame(height: 82).background(Theme.playerBar)
    }

    private func runBatch(_ action: TrackBatchActions.Action) {
        let chosen = selectedTracks
        Task { _ = await batch.run(action, tracks: chosen, library: library, player: player) }
    }

    private var selectionToolbar: some View {
        VStack(spacing: 16) {
            HStack(spacing: 16) {
                Button { selection.toggleAll(in: tracks) } label: {
                    Label(selection.allSelected(in: tracks) ? "取消全选" : "全选",
                          systemImage: selection.allSelected(in: tracks) ? "checkmark.circle.fill" :
                            (tracks.contains { selection.selectedIDs.contains($0.id) } ? "minus.circle.fill" : "circle"))
                }.buttonStyle(.plain).disabled(tracks.isEmpty || batch.busy)
                    .accessibilityLabel("全选当前结果")
                    .accessibilityValue(selection.allSelected(in: tracks) ? "已全选" : "未全选")
                Text("已选 \(selectedTracks.count) 首").font(.caption).foregroundStyle(Theme.secondary)
                Spacer()
                Button("完成") { cancelSelection() }.buttonStyle(.plain).foregroundStyle(Theme.accent)
                    .help("退出选歌，不修改播放列表")
            }
            trackSearchControls
        }
    }

    private var trackSearchControls: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                TextField("搜索歌曲 / 专辑 / 歌手", text: $selection.query).textFieldStyle(.plain).accessibilityLabel("搜索歌曲")
                if !selection.query.isEmpty {
                    Button { selection.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted) }
                        .buttonStyle(.plain).accessibilityLabel("清除歌曲搜索")
                }
            }.padding(10).background(Theme.surface, in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.border) }
            Button { showSelectionFilters.toggle() } label: {
                Image(systemName: "line.3.horizontal.decrease").collectionIcon()
            }.buttonStyle(.plain).foregroundStyle(selection.hasFilters ? Theme.accent : Theme.ink)
                .help("筛选歌曲").accessibilityLabel("筛选歌曲")
                .popover(isPresented: $showSelectionFilters) {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("筛选歌曲").font(.headline)
                        Picker("搜索范围", selection: $selection.searchField) {
                            ForEach(TrackSelection.SearchField.allCases, id: \.self) { field in Text(field.rawValue).tag(field) }
                        }
                        Toggle("仅我喜欢的", isOn: $selection.favoritesOnly)
                        Toggle("仅已下载", isOn: $selection.downloadsOnly)
                        Button("重置筛选") {
                            selection.searchField = .all
                            selection.favoritesOnly = false
                            selection.downloadsOnly = false
                        }.disabled(!selection.hasFilters)
                    }.padding(20).frame(width: 260).tint(Theme.accent)
                }
        }
    }

    private func cancelSelection() {
        selecting = false
        selection.selectedIDs.removeAll()
        showSelectionFilters = false
    }

    private func resetCollection() {
        cancelSelection()
        selection = TrackSelection()
    }

    private func playAll(shuffle: Bool = false) {
        player.shuffle = shuffle
        if let track = shuffle ? tracks.randomElement() : tracks.first { player.play(track, queue: tracks, session: library.session) }
    }

    private func trackRow(_ track: Track, index: Int, queue: [Track]) -> some View {
        HStack(spacing: 14) {
            Button {
                if selecting { selection.toggle(track.id) }
                else { player.play(track, queue: queue, session: library.session) }
            } label: {
                HStack(spacing: 14) {
                    if selecting {
                        Image(systemName: selection.selectedIDs.contains(track.id) ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20)).frame(width: 24)
                            .foregroundStyle(selection.selectedIDs.contains(track.id) ? Theme.accent : Theme.ink.opacity(0.6))
                    } else {
                        if player.current?.id == track.id && player.playing {
                            Image(systemName: "waveform").font(.caption).frame(width: 24)
                        } else {
                            Text(String(format: "%02d", index + 1)).font(.caption.monospacedDigit()).frame(width: 24)
                        }
                    }
                    Artwork(path: track.artwork).frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(track.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                        HStack(spacing: 8) {
                            Text(track.format.uppercased() + (track.bitrate > 0 ? " \(track.bitrate / 1000)K" : ""))
                                .font(.system(size: 10, weight: .medium).monospacedDigit()).padding(.horizontal, 6).padding(.vertical, 2)
                                .foregroundStyle(Theme.sageInk)
                                .background(Theme.sage, in: RoundedRectangle(cornerRadius: 5))
                            Text("\(track.artist) · \(track.album)").font(.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Text(clock(track.duration)).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(selecting && batch.busy)
                .accessibilityLabel(selecting ? "\(selection.selectedIDs.contains(track.id) ? "取消选择" : "选择") \(track.title)" : "播放 \(track.title)")
                .accessibilityValue(selecting ? (selection.selectedIDs.contains(track.id) ? "已选择" : "未选择") : "")
            if !selecting {
                Button { Task { await library.favorite(track) } } label: {
                    Image(systemName: track.favorite ? "heart.fill" : "heart").foregroundStyle(track.favorite ? Theme.accent : Theme.muted)
                }.buttonStyle(.borderless).disabled(library.offline).help("收藏")
                Menu {
                    Button("加入播放列表") { player.append([track], session: library.session) }
                    if library.downloaded.contains(where: { $0.id == track.id }) {
                        Text("已下载 · 支持离线播放")
                        Button("删除下载", role: .destructive) {
                            if player.current?.id == track.id { player.stop() }
                            library.removeDownload(track)
                        }
                    } else {
                        Button("下载到本机") { Task { await library.download(track) } }
                            .disabled(library.session == nil || library.offline || library.downloading.contains(track.id))
                    }
                } label: { Image(systemName: library.downloading.contains(track.id) ? "arrow.down.circle.dotted" : "ellipsis").foregroundStyle(Theme.muted) }
                    .menuStyle(.borderlessButton).frame(width: 24).help("下载与播放操作")
            }
        }.padding(.horizontal, 12).padding(.vertical, 14)
            .background((selecting ? selection.selectedIDs.contains(track.id) : player.current?.id == track.id) ? Theme.selected : .clear,
                        in: RoundedRectangle(cornerRadius: 9))
            .foregroundStyle(player.current?.id == track.id ? Theme.accent : Theme.ink)
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("播放列表").font(.headline); Spacer(); Button { showQueue = false } label: { Image(systemName: "xmark") }.buttonStyle(.plain) }
            Text("\(player.queue.count) 首 · 点击切换播放").font(.caption).foregroundStyle(Theme.muted)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(player.queue) { track in
                            Button { player.play(track, queue: player.queue, session: library.session) } label: {
                                HStack(spacing: 10) {
                                    Artwork(path: track.artwork).frame(width: 36, height: 36)
                                    VStack(alignment: .leading, spacing: 5) { Text(track.title).lineLimit(1); Text(track.artist).font(.caption).foregroundStyle(Theme.muted).lineLimit(1) }
                                    Spacer()
                                    if player.current?.id == track.id { Image(systemName: "speaker.wave.2.fill").foregroundStyle(Theme.accent) }
                                }.padding(9).background(player.current?.id == track.id ? Theme.selected : .clear, in: RoundedRectangle(cornerRadius: 8))
                            }.buttonStyle(.plain).id(track.id)
                        }
                    }
                }.onAppear {
                    if let id = player.current?.id {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
        }.padding(18).background(Theme.surface)
            .overlay(alignment: .leading) { Rectangle().fill(Theme.border).frame(width: 1) }
    }
}

private extension View {
    func collectionIcon() -> some View {
        font(.system(size: 15, weight: .regular)).frame(width: 34, height: 34)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border) }
            .contentShape(Rectangle())
    }
}

struct Artwork: View {
    @EnvironmentObject private var library: LibraryModel
    @Environment(\.displayScale) private var displayScale
    let path: String?
    var fallback: String? = nil
    @State private var image: NSImage?

    private var cacheKey: String? {
        guard let path, !path.isEmpty else { return nil }
        let pixelSize = max(64, Int((320 * displayScale).rounded(.up)))
        return "\(library.session?.server.absoluteString ?? "offline")|\(path)|\(pixelSize)"
    }

    var body: some View {
        let displayed = image ?? cacheKey.flatMap { ArtworkCache.shared.cached(for: $0) }
        ZStack {
            LinearGradient(colors: [Theme.surfaceElevated, Theme.selected], startPoint: .topLeading, endPoint: .bottomTrailing)
            if let displayed { Image(nsImage: displayed).resizable().scaledToFill() }
            else if let fallback { Text(fallback).font(.title2).foregroundStyle(Theme.ink) }
            else { Image(systemName: "opticaldisc").resizable().scaledToFit().padding(15).foregroundStyle(Theme.muted) }
        }.aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: "\(cacheKey ?? "")|\(library.session?.token ?? "")") {
            image = nil
            guard let path, !path.isEmpty, let key = cacheKey else { return }
            if let hit = ArtworkCache.shared.cached(for: key) {
                image = hit
                return
            }
            var localURLs: [URL] = []
            if path.hasPrefix("/api/v1/tracks/"), let id = path.split(separator: "/").dropLast().last {
                let trackID = String(id)
                if let url = OfflineStore.shared.sidecar(trackID, name: "cover") { localURLs.append(url) }
                if let url = PlaybackCache.shared.store?.sidecar(trackID, name: "cover") { localURLs.append(url) }
            }
            let token = library.session?.token
            let remoteURL = token == nil ? nil : library.resource(path)
            let pixelSize = max(64, Int((320 * displayScale).rounded(.up)))
            let loaded = await ArtworkCache.shared.load(
                key: key,
                localURLs: localURLs,
                remoteURL: remoteURL,
                token: token,
                maxPixelSize: pixelSize
            )
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

struct ListeningView: View {
    @EnvironmentObject private var player: PlayerModel
    @State private var showSpeedPicker = false
    @State private var showAirPlayPicker = false
    private var active: Int? { Lyrics.activeLineID(player.lyrics, at: player.position) }
    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 40) {
                if let track = player.current {
                    VStack(spacing: 22) {
                        PlaybackRecord(playing: player.playing) {
                            Artwork(path: track.artwork)
                        }.frame(maxWidth: 350, maxHeight: geometry.size.height * 0.58)
                        Text(track.title).font(.title2.weight(.semibold))
                        Text("\(track.artist) · \(track.album)").font(.callout).foregroundStyle(Theme.secondary).lineLimit(2)
                        HStack(spacing: 8) {
                            Text("\(track.format.uppercased()) · \(track.sampleRate / 1000) kHz")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(Theme.sageInk)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(Theme.sage, in: Capsule())
                            let directName = player.directAirPlayOutputs.first(where: { $0.id == player.directAirPlayID })?.name
                            let isAirPlay = directName != nil || player.airPlayActive
                            let displayTitle = player.isCastingDLNA ? player.outputName : directName.map { "AirPlay · \($0)" } ?? (player.airPlayActive ? "AirPlay · \(player.activeOutput.name)" : "播放至音箱")
                            Button {
                                showAirPlayPicker.toggle()
                            } label: {
                                Label(displayTitle, systemImage: player.isCastingDLNA ? "hifispeaker.fill" : "airplayaudio")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .foregroundStyle(player.isCastingDLNA || isAirPlay || player.directAirPlayConnectingID != nil ? Theme.accent : Theme.secondary)
                                    .padding(.horizontal, 10).padding(.vertical, 4)
                                    .background(Theme.surface, in: Capsule())
                                    .overlay { Capsule().strokeBorder(Theme.border) }
                            }.buttonStyle(.plain)
                                .help("选择 AirPlay 或 DLNA 音箱")
                                .popover(isPresented: $showAirPlayPicker, arrowEdge: .bottom) {
                                    MacAirPlayPopover()
                                }
                            Button {
                                showSpeedPicker.toggle()
                            } label: {
                                Label(
                                    PlayerModel.formatPlaybackRate(player.playbackRate),
                                    systemImage: "speedometer"
                                )
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(abs(player.playbackRate - 1.0) > 0.001 ? Theme.accent : Theme.secondary)
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(Theme.surface, in: Capsule())
                                .overlay { Capsule().strokeBorder(Theme.border) }
                            }.buttonStyle(.plain)
                                .help("倍速播放 · \(PlayerModel.formatPlaybackRate(player.playbackRate))")
                                .popover(isPresented: $showSpeedPicker, arrowEdge: .bottom) {
                                    MacPlaybackSpeedPopover()
                                }
                        }
                    }.frame(maxWidth: .infinity)
                }
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 26) {
                            if player.lyrics.isEmpty {
                                Text(player.plainLyrics.isEmpty ? "纯粹聆听，也是共鸣。\n暂无歌词" : player.plainLyrics).font(.title3).foregroundStyle(Theme.muted).lineSpacing(12)
                            }
                            ForEach(player.lyrics) { line in
                                Button { player.seek(line.time) } label: {
                                    Text(line.text).font(.system(size: active == line.id ? 22 : 19, weight: active == line.id ? .semibold : .regular))
                                        .foregroundStyle(active == line.id ? Theme.ink : Theme.muted.opacity(0.7)).multilineTextAlignment(.leading)
                                }.buttonStyle(.plain).id(line.id)
                            }
                        }.padding(.vertical, 100).frame(maxWidth: .infinity, alignment: .leading)
                            .background(HiddenScrollbars())
                    }
                    .scrollIndicators(.never)
                    .task(id: player.lyrics) {
                        await Task.yield()
                        if let value = active { proxy.scrollTo(value, anchor: .center) }
                    }
                    .onChange(of: active) { _, value in
                        if let value { withAnimation { proxy.scrollTo(value, anchor: .center) } }
                    }
                }.frame(maxWidth: .infinity)
            }.padding(40).frame(width: geometry.size.width, height: geometry.size.height)
        }.background(LinearGradient(colors: [Theme.listeningStart, Theme.paper, Theme.listeningEnd], startPoint: .topLeading, endPoint: .bottomTrailing))
    }
}

private struct HiddenScrollbars: NSViewRepresentable {
    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            hide()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            hide()
        }

        override func layout() {
            super.layout()
            hide()
        }

        func hide() {
            guard let scrollView = enclosingScrollView else { return }
            if scrollView.hasVerticalScroller { scrollView.hasVerticalScroller = false }
            if scrollView.hasHorizontalScroller { scrollView.hasHorizontalScroller = false }
            scrollView.verticalScroller?.isHidden = true
            scrollView.horizontalScroller?.isHidden = true
        }
    }

    func makeNSView(context: Context) -> ProbeView { ProbeView() }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.hide()
        Task { @MainActor [weak view] in view?.hide() }
    }
}

struct ServerSettings: View {
    @EnvironmentObject private var library: LibraryModel
    @EnvironmentObject private var desktop: DesktopIntegration
    @ObservedObject private var cache = PlaybackCache.shared
    @AppStorage(AppearanceMode.storageKey) private var appearanceRaw = AppearanceMode.system.rawValue
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                settingsSection("外观主题") {
                    Picker("主题模式", selection: $appearanceRaw) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }.pickerStyle(.segmented).labelsHidden()
                }
                settingsSection("服务器") {
                    if let session = library.session {
                        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 16) {
                            informationRow("地址", value: session.server.absoluteString)
                            informationRow("账号", value: session.username)
                            GridRow(alignment: .firstTextBaseline) {
                                fieldLabel("状态")
                                Label(library.offline ? "离线，已下载音乐可播放" : "已连接", systemImage: library.offline ? "wifi.slash" : "checkmark.circle.fill")
                                    .foregroundStyle(library.offline ? Theme.ink.opacity(0.7) : Theme.ink)
                            }
                        }
                        Divider().overlay(Theme.ink.opacity(0.06)).padding(.vertical, 4)
                        HStack(spacing: 12) {
                            Button("重新连接与刷新") { Task { await library.refresh() } }
                            Spacer(minLength: 12)
                            Button("退出服务器登录", role: .destructive) { Task { await library.logout() } }
                        }.disabled(library.busy)
                    } else {
                        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 16) {
                            GridRow { fieldLabel("地址"); TextField("https://music.example.com", text: $library.serverInput) }
                            GridRow { fieldLabel("账号"); TextField("用户名", text: $library.username) }
                            GridRow {
                                fieldLabel("密码")
                                SecureField("密码", text: $library.password).onSubmit {
                                    if !library.busy { Task { await library.login() } }
                                }
                            }
                        }.textFieldStyle(.roundedBorder).disabled(library.busy)
                        explanation("首次使用，请先在服务端网页设置管理员密码。未登录时也可播放已下载音乐。")
                        HStack(spacing: 12) {
                            Button("连接服务器") { Task { await library.login() } }
                                .buttonStyle(.borderedProminent)
                                .disabled(library.busy || library.serverInput.isEmpty || library.username.isEmpty || library.password.isEmpty)
                            if library.busy { ProgressView().controlSize(.small) }
                        }
                    }
                }
                settingsSection("歌词与菜单栏") {
                    Toggle("桌面歌词", isOn: $desktop.desktopLyricsEnabled)
                    Toggle("锁定桌面歌词（鼠标穿透）", isOn: $desktop.lyricsLocked)
                        .disabled(!desktop.desktopLyricsEnabled)
                    HStack(spacing: 16) {
                        Text("歌词字号")
                        Slider(value: $desktop.fontSize, in: 18...48, step: 1)
                            .accessibilityLabel("桌面歌词字号")
                        Text("\(Int(desktop.fontSize))").monospacedDigit().frame(width: 28)
                    }.disabled(!desktop.desktopLyricsEnabled)
                    Divider()
                    Toggle("菜单栏歌词", isOn: $desktop.menuLyricsEnabled)
                    Toggle("菜单栏播控", isOn: $desktop.menuControlsEnabled)
                    Toggle("菜单栏图标", isOn: $desktop.menuIconEnabled)
                }.toggleStyle(.switch)
                settingsSection("离线音乐") {
                    HStack {
                        Text("本机下载")
                        Spacer()
                        Text("\(library.downloaded.count) 首").fontWeight(.medium).monospacedDigit()
                    }
                }
                settingsSection("播放缓存") {
                    HStack {
                        Text("占用空间")
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: cache.bytes, countStyle: .file))
                            .fontWeight(.medium).monospacedDigit()
                    }
                    explanation("播放时自动缓存完整歌曲，再次播放优先读取本地。清理缓存会保留手动下载的音乐。")
                    HStack(spacing: 12) {
                        Button(cache.clearing ? "正在清理…" : "清理缓存") { Task { await library.clearPlaybackCache() } }
                            .disabled(cache.clearing)
                        if cache.clearing { ProgressView().controlSize(.small) }
                    }
                    if let message = cache.message { explanation(message).accessibilityAddTraits(.updatesFrequently) }
                }
                if let error = library.error {
                    Text(error).font(.system(size: 13)).foregroundStyle(Theme.accent)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("关于 Resona").font(.system(size: 14, weight: .semibold))
                        explanation("让每一份热爱，产生共鸣。")
                    }
                    Spacer()
                    Text("\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))")
                        .font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.ink.opacity(0.7))
                }.padding(.horizontal, 4)
            }
            .font(.system(size: 14)).foregroundStyle(Theme.ink).controlSize(.large)
            .frame(maxWidth: .infinity, alignment: .leading).padding(30)
        }.background(Theme.paper).task { await cache.refreshSize() }
    }

    private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 16, weight: .semibold)).padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 16, content: content)
                .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.border) }
        }
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title).foregroundStyle(Theme.secondary).frame(width: 64, alignment: .leading)
    }

    private func informationRow(_ title: String, value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            fieldLabel(title)
            Text(value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func explanation(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Theme.muted)
            .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
    }
}
