import SwiftUI

enum Page: Equatable {
    case list(UUID), downloads, history, mix
    var listID: UUID? { if case .list(let id) = self { return id }; return nil }
}

struct ModeButton: View {
    @EnvironmentObject var player: Player
    var body: some View {
        Menu {
            Picker("播放模式", selection: $player.mode) {
                ForEach(Mode.allCases) { mode in Label(mode.rawValue, systemImage: mode.icon).tag(mode) }
            }
        } label: {
            Label(player.mode.rawValue, systemImage: player.mode.icon).font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).padding(.vertical, 10).background(Color.mintWash, in: Capsule())
        }.accessibilityLabel("播放模式，" + player.mode.rawValue)
    }
}

struct Tracks: View {
    let page: Page
    @EnvironmentObject var player: Player
    @State private var selecting = false
    @State private var deleting = false
    @State private var renaming = false
    @State private var selection = Set<String>()
    @State private var name = ""
    @State private var pendingDelete: Track?
    var list: Playlist? { player.library.playlists.first { $0.id == page.listID } }
    var canEdit: Bool { page == .downloads || page.listID != nil }
    var title: String {
        switch page {
        case .downloads: return "我的下载"
        case .history: return "最近播放"
        case .mix: return "每日推荐"
        case .list: return list?.title ?? "歌单"
        }
    }
    var songs: [Track] {
        switch page {
        case .downloads: return player.library.downloads
        case .history: return player.library.history
        case .mix: return player.library.mix
        case .list: return list?.tracks ?? []
        }
    }
    private func sizeText(_ bytes: Int) -> String {
        if bytes >= 1024 * 1024 * 1024 { return String(format: "%.1f GB", Double(bytes) / 1073741824) }
        if bytes >= 1024 * 1024 { return String(format: "%.1f MB", Double(bytes) / 1048576) }
        return "\(max(1, bytes / 1024)) KB"
    }
    var body: some View {
        let rows = songs
        ScrollView {
            LazyVStack(spacing: 16) {
                if !rows.isEmpty {
                    if page == .downloads {
                        HStack {
                            Text("共 \(rows.count) 首 · 占用 \(sizeText(player.downloadsBytes))")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Text("长按歌曲可删除").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        if selecting {
                            Button(selection.count == rows.count ? "取消全选" : "全选") {
                                selection = selection.count == rows.count ? [] : Set(rows.map(\.id))
                            }
                            Button("删除 \(selection.count)", role: .destructive) { deleting = true }.disabled(selection.isEmpty)
                        } else {
                            Button { player.play(rows) } label: { Label("播放全部", systemImage: "play.fill") }
                                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                            ModeButton()
                        }
                        Spacer()
                        if canEdit { Button(selecting ? "完成" : "多选") { selecting.toggle(); selection.removeAll() } }
                    }.font(.subheadline).padding(.vertical, 5)
                    ForEach(rows) { song in
                        if selecting {
                            Button {
                                if !selection.insert(song.id).inserted { selection.remove(song.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: selection.contains(song.id) ? "checkmark.circle.fill" : "circle")
                                    TrackTitle(track: song, subtitle: song.artist)
                                    Spacer()
                                }.frame(minHeight: 50).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        } else {
                            SongRow(song: song, queue: rows, search: false)
                                .contextMenu {
                                    if page == .downloads {
                                        Button("删除下载", role: .destructive) { pendingDelete = song }
                                    } else if page.listID != nil {
                                        Button("从歌单移除", role: .destructive) { pendingDelete = song }
                                    }
                                    if canEdit { Button("多选") { selection = [song.id]; selecting = true } }
                                    if page != .downloads { Button("下载") { player.download(song) } }
                                }
                        }
                    }
                } else if page == .mix && player.mixing {
                    ProgressView("正在加载推荐…").padding(.top, 100)
                } else {
                    Text(page == .downloads ? "还没有下载歌曲" : "暂无歌曲").foregroundStyle(.secondary).padding(.top, 100)
                    NavigationLink("搜索歌曲") { SearchView() }
                }
            }.padding(18)
        }
        .navigationTitle(title)
        .toolbar {
            if page == .mix {
                Button("换一批") { Task { await player.mix(refresh: true) } }.disabled(player.mixing)
            } else {
                if page.listID != nil { Button("重命名") { name = title; renaming = true } }
                NavigationLink { SearchView() } label: { Image(systemName: "magnifyingglass").accessibilityLabel("搜索") }
            }
        }
        .task { if page == .mix { await player.mix() } }
        .alert("重命名歌单", isPresented: $renaming) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") { if let id = page.listID { player.rename(id, name) } }.disabled(name.trim.isEmpty)
        }
        .confirmationDialog(page == .downloads ? "删除这首已下载歌曲及本地文件？" : "从歌单移除这首歌曲？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("确认删除", role: .destructive) {
                if let song = pendingDelete { player.remove([song.id], from: page.listID) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        }
        .confirmationDialog(page == .downloads ? "同时删除所选的本地音频文件？" : "从歌单移除所选歌曲？",
                            isPresented: $deleting, titleVisibility: .visible) {
            Button("确认删除 \(selection.count) 首", role: .destructive) {
                player.remove(selection, from: page.listID)
                selecting = false
                selection.removeAll()
            }
        }
    }
}

struct SongRow: View {
    let song: Track
    let queue: [Track]
    let search: Bool
    @EnvironmentObject var player: Player
    @State private var adding = false
    var body: some View {
        HStack(spacing: 10) {
            Button { player.play(queue, at: song, continuous: !search) } label: {
                HStack(spacing: 12) {
                    Cover(track: song, size: 48)
                    TrackTitle(track: song, subtitle: search ? song.source.rawValue + " · " + song.artist : song.artist)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(player.current?.id == song.id ? Color.jade : Color.primary)
            DownloadButton(song: song)
            Button { adding = true } label: {
                Image(systemName: "plus.circle").frame(width: 35, height: 44).accessibilityLabel("添加到歌单")
            }
        }.sheet(isPresented: $adding) { AddToList(song: song) }
    }
}

struct DownloadButton: View {
    let song: Track
    @EnvironmentObject var player: Player
    var body: some View {
        if player.downloading.contains(song.id) { ProgressView().frame(width: 35, height: 44) }
        else {
            Button { player.download(song) } label: {
                Image(systemName: player.library.downloads.contains(where: { $0.id == song.id }) ? "checkmark.circle" : "arrow.down.to.line")
                    .frame(width: 35, height: 44).accessibilityLabel("下载")
            }
        }
    }
}

struct AddToList: View {
    let song: Track
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var player: Player
    @State private var name = ""
    var body: some View {
        NavigationStack {
            List {
                HStack {
                    TextField("新歌单名称", text: $name)
                    Button("新建并添加") { player.create(Playlist(title: name, tracks: [song])); dismiss() }.disabled(name.trim.isEmpty)
                }
                ForEach(player.library.playlists) { list in
                    Button(list.title) { player.add(song, to: list.id); dismiss() }
                }
            }.navigationTitle("添加到歌单").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("取消") { dismiss() } }
        }.presentationDetents([.medium, .large])
    }
}

struct SearchView: View {
    @State private var text = ""
    @State private var query = ""
    @State private var filter: Source?
    @State private var results: [Source: [Track]] = [:]
    @State private var failed = Set<Source>()
    @State private var pages: [Source: Int] = [:]
    @State private var more = Set<Source>()
    @State private var loadingMore = false
    @State private var albumMode = false
    @State private var albums: [Source: [Album]] = [:]
    @State private var albumFailed = Set<Source>()
    @State private var albumPages: [Source: Int] = [:]
    @State private var albumMore = Set<Source>()
    @State private var requestID = UUID()
    private var rows: [Track] {
        if let filter { return results[filter] ?? [] }
        return Source.online.flatMap { results[$0] ?? [] }
    }
    private var albumRows: [Album] {
        if let filter { return albums[filter] ?? [] }
        return Catalog.albumSources.flatMap { albums[$0] ?? [] }
    }
    var body: some View {
        let songs = rows
        ScrollView {
            LazyVStack(spacing: 15) {
                Picker("类型", selection: $albumMode) {
                    Text("歌曲").tag(false)
                    Text("专辑").tag(true)
                }.pickerStyle(.segmented)
                    .onChange(of: albumMode) { _ in filter = nil }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        chip(nil)
                        ForEach(albumMode ? Catalog.albumSources : Source.online) { source in chip(source) }
                    }
                }
                if albumMode {
                    if !query.isEmpty {
                        if let filter, albumFailed.contains(filter) {
                            Button("该音源暂时连接失败，点此重试") { requestID = UUID() }
                        } else if albums.count + albumFailed.count < Catalog.albumSources.count { ProgressView() }
                        else if albumRows.isEmpty { Button("没有找到专辑，重新搜索") { requestID = UUID() } }
                    }
                    ForEach(albumRows) { album in AlbumRow(album: album) }
                    if canLoadMoreAlbums {
                        Button(loadingMore ? "正在加载…" : "加载更多专辑") {
                            Task { await loadMoreAlbums() }
                        }.disabled(loadingMore).padding(.vertical, 6)
                            .onAppear { Task { await loadMoreAlbums() } }
                    }
                } else {
                    if !query.isEmpty {
                        if let filter, failed.contains(filter) {
                            Button("该音源暂时连接失败，点此重试") { requestID = UUID() }
                        } else if results.count + failed.count < Source.online.count { ProgressView() }
                        else if songs.isEmpty { Button("没有找到歌曲，重新搜索") { requestID = UUID() } }
                    }
                    ForEach(songs) { song in SongRow(song: song, queue: songs, search: true) }
                    if canLoadMore {
                        Button(loadingMore ? "正在加载…" : "加载更多结果") {
                            Task { await loadMore() }
                        }.disabled(loadingMore).padding(.vertical, 6)
                            .onAppear { Task { await loadMore() } }
                    }
                }
            }.padding(.horizontal, 18).padding(.vertical, 10)
        }.navigationTitle("搜索").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "歌曲或歌手")
            .onSubmit(of: .search) { query = text.trim; requestID = UUID() }
            .task(id: requestID.uuidString + (albumMode ? "-album" : "-song")) {
                let term = query
                if albumMode {
                    albums.removeAll()
                    albumFailed.removeAll()
                    albumPages.removeAll()
                    albumMore.removeAll()
                    guard !term.isEmpty else { return }
                    await withTaskGroup(of: (Source, [Album]?, Bool).self) { group in
                        for source in Catalog.albumSources {
                            group.addTask {
                                let page = try? await Catalog.searchAlbums(source, term, page: 0)
                                return (source, page?.albums, page?.hasMore ?? false)
                            }
                        }
                        for await (source, found, hasMore) in group {
                            guard !Task.isCancelled else { return }
                            if let found {
                                albums[source] = found
                                albumPages[source] = 1
                                if hasMore { albumMore.insert(source) }
                            } else { albumFailed.insert(source) }
                        }
                    }
                    return
                }
                results.removeAll()
                failed.removeAll()
                pages.removeAll()
                more.removeAll()
                guard !term.isEmpty else { return }
                await withTaskGroup(of: (Source, [Track]?, Bool).self) { group in
                    for source in Source.online {
                        group.addTask {
                            let page = try? await Catalog.searchPage(source, term, page: 0)
                            return (source, page?.tracks, page?.hasMore ?? false)
                        }
                    }
                    for await (source, tracks, hasMore) in group {
                        guard !Task.isCancelled else { return }
                        if let tracks {
                            results[source] = tracks
                            pages[source] = 1
                            if hasMore { more.insert(source) }
                        } else { failed.insert(source) }
                    }
                }
            }
    }
    private var canLoadMore: Bool {
        guard !query.isEmpty, results.count + failed.count >= Source.online.count else { return false }
        if let filter { return more.contains(filter) }
        return !more.isEmpty
    }

    private func loadMore() async {
        guard !loadingMore, canLoadMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        let term = query
        let targets = filter.map { [$0] } ?? Source.online.filter { more.contains($0) }
        await withTaskGroup(of: (Source, [Track]?, Bool).self) { group in
            for source in targets {
                let page = pages[source] ?? 1
                group.addTask {
                    let result = try? await Catalog.searchPage(source, term, page: page)
                    return (source, result?.tracks, result?.hasMore ?? true)
                }
            }
            for await (source, tracks, hasMore) in group {
                guard term == query else { return }
                if let tracks {
                    results[source] = ((results[source] ?? []) + tracks).unique
                    pages[source] = (pages[source] ?? 1) + 1
                    if hasMore && !tracks.isEmpty { more.insert(source) } else { more.remove(source) }
                }
            }
        }
    }

    private var canLoadMoreAlbums: Bool {
        guard !query.isEmpty, albums.count + albumFailed.count >= Catalog.albumSources.count else { return false }
        if let filter { return albumMore.contains(filter) }
        return !albumMore.isEmpty
    }

    private func loadMoreAlbums() async {
        guard !loadingMore, canLoadMoreAlbums else { return }
        loadingMore = true
        defer { loadingMore = false }
        let term = query
        let targets = filter.map { [$0] } ?? Catalog.albumSources.filter { albumMore.contains($0) }
        await withTaskGroup(of: (Source, [Album]?, Bool).self) { group in
            for source in targets {
                let page = albumPages[source] ?? 1
                group.addTask {
                    let result = try? await Catalog.searchAlbums(source, term, page: page)
                    return (source, result?.albums, result?.hasMore ?? true)
                }
            }
            for await (source, found, hasMore) in group {
                guard term == query else { return }
                if let found {
                    var seen = Set((albums[source] ?? []).map(\.id))
                    albums[source] = (albums[source] ?? []) + found.filter { seen.insert($0.id).inserted }
                    albumPages[source] = (albumPages[source] ?? 1) + 1
                    if hasMore && !found.isEmpty { albumMore.insert(source) } else { albumMore.remove(source) }
                }
            }
        }
    }

    private func chip(_ source: Source?) -> some View {
        Button(source?.rawValue ?? "全部") { filter = source }
            .font(.subheadline.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 8)
            .foregroundStyle(source == filter ? Color.white : Color.jade)
            .background(source == filter ? Color.jade : Color.mintWash, in: Capsule())
    }
}

struct AlbumRow: View {
    let album: Album
    var body: some View {
        NavigationLink { AlbumView(album: album) } label: {
            HStack(spacing: 12) {
                ZStack {
                    Color.mintWash
                    Image(systemName: "opticaldisc").font(.system(size: 22)).foregroundStyle(Color.jade)
                    if !album.cover.isEmpty {
                        AsyncImage(url: URL(string: album.cover)) { phase in
                            if let image = phase.image { image.resizable().aspectRatio(contentMode: .fill) }
                        }
                    }
                }.frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 5) {
                    Text(album.title).font(.body.weight(.medium))
                    Text(album.source.rawValue + " · " + album.artist + (album.count > 0 ? " · \(album.count) 首" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct AlbumView: View {
    let album: Album
    @EnvironmentObject var player: Player
    @State private var tracks: [Track] = []
    @State private var failed = false
    @State private var requestID = UUID()
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 15) {
                if tracks.isEmpty && !failed { ProgressView() }
                if failed {
                    Button("专辑加载失败，点此重试") { requestID = UUID() }
                }
                if !tracks.isEmpty {
                    Button {
                        if let first = tracks.first { player.play(tracks, at: first, continuous: true) }
                    } label: {
                        Label("播放整张专辑", systemImage: "play.fill")
                            .font(.subheadline.weight(.medium)).padding(.horizontal, 16).padding(.vertical, 9)
                            .foregroundStyle(Color.white).background(Color.jade, in: Capsule())
                    }
                }
                ForEach(tracks) { song in SongRow(song: song, queue: tracks, search: false) }
            }.padding(.horizontal, 18).padding(.vertical, 10)
        }.navigationTitle(album.title).navigationBarTitleDisplayMode(.inline)
            .task(id: requestID) {
                failed = false
                do { tracks = try await Catalog.albumTracks(album) }
                catch { if !Task.isCancelled { failed = true } }
            }
    }
}
