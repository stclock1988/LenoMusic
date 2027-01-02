import Foundation
import AVFoundation
import MediaPlayer
import UIKit
import CryptoKit

@MainActor final class PlaybackClock: ObservableObject {
    @Published var seconds = 0.0
}

@MainActor final class Player: ObservableObject {
    @Published private(set) var library = CollectionData()
    @Published private(set) var current: Track?
    @Published private(set) var duration = 0.0
    @Published private(set) var playing = false
    @Published private(set) var loading = false
    @Published private(set) var tag = ""
    @Published private(set) var lyrics: [Line] = []
    @Published private(set) var fetching = false
    @Published private(set) var mixing = false
    @Published private(set) var downloading = Set<String>()
    @Published var notice = ""
    @Published var mode = Mode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .order {
        didSet {
            guard oldValue != mode else { return }
            UserDefaults.standard.set(mode.rawValue, forKey: "mode")
            order = PlayOrder(size: queue.count, index: order.index, mode: mode)
        }
    }

    let clock = PlaybackClock()
    private let engine = AVPlayer()
    private let writer = DispatchQueue(label: "io.leno.library")
    private let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private var database: URL { folder.appendingPathComponent("library.json") }
    private var queue: [Track] = []
    private var order = PlayOrder()
    private var skipped = 0, token = 0
    private var ended = false, continuous = false
    private var rejected = Set<String>()
    private var active: Track?
    private var resolver: Task<Void, Never>?, lyricTask: Task<Void, Never>?, timeout: Task<Void, Never>?
    private var status: NSKeyValueObservation?
    private var timer: Any?
    private var events: [NSObjectProtocol] = []
    private var noteTask: Task<Void, Never>?
    private var artwork: MPMediaItemArtwork?
    private var artworkID = "", artworkFetchingID = ""
    private var artworkTask: Task<Void, Never>?

    init() {
        if let bytes = try? Data(contentsOf: database), let saved = try? JSONDecoder().decode(CollectionData.self, from: bytes) {
            library = saved
            library.downloads = saved.downloads.filter { local($0) != nil }
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.resume() }; return .success }
        commands.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.pause() }; return .success }
        commands.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.skip(1) }; return .success }
        commands.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in self?.skip(-1) }; return .success }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(e.positionTime) }
            return .success
        }
        timer = engine.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, time.seconds.isFinite, !self.loading else { return }
                self.clock.seconds = max(0, time.seconds)
            }
        }
        let center = NotificationCenter.default
        for event in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification] {
            events.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] notification in
                guard let item = notification.object as? AVPlayerItem else { return }
                Task { @MainActor in
                    guard let self, self.engine.currentItem === item else { return }
                    if event == AVPlayerItem.didPlayToEndTimeNotification { self.complete() }
                    else { self.retry() }
                }
            })
        }
        events.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] event in
            if (event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue {
                Task { @MainActor in self?.pause() }
            }
        })
        events.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] event in
            if (event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                Task { @MainActor in self?.pause() }
            }
        })
    }

    func inform(_ message: String) {
        noteTask?.cancel()
        notice = message
        noteTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { notice = "" }
        }
    }

    private func save() {
        let snapshot = library, url = database
        writer.async {
            do { try JSONEncoder().encode(snapshot).write(to: url, options: .atomic) }
            catch { Task { @MainActor in self.inform("保存失败，请检查剩余空间") } }
        }
    }

func backupFile() -> URL? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(library) else { return nil }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmm"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LenoMusic-backup-\(stamp.string(from: Date())).json")
        do { try data.write(to: url, options: .atomic); return url } catch { return nil }
    }

    func restoreBackup(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(CollectionData.self, from: data) else {
            inform("备份文件无法读取")
            return
        }
        var added = 0, merged = 0
        for list in saved.playlists {
            if let i = library.playlists.firstIndex(where: { $0.title == list.title }) {
                let before = library.playlists[i].tracks.count
                library.playlists[i].tracks = (library.playlists[i].tracks + list.tracks).unique
                merged += library.playlists[i].tracks.count - before
            } else {
                library.playlists.append(list)
                added += 1
            }
        }
        library.history = Array((library.history + saved.history).unique.prefix(100))
        let known = Set(library.downloads.map(\.id))
        library.downloads += saved.downloads.filter { !known.contains($0.id) && local($0) != nil }
        save()
        inform("恢复完成：新增 \(added) 个歌单，合并 \(merged) 首歌曲")
    }

    func create(_ list: Playlist) {
        var copy = list
        let base = list.title.trim.or("导入的歌单")
        copy.title = base
        var number = 2
        while library.playlists.contains(where: { $0.title == copy.title }) { copy.title = "\(base) (\(number))"; number += 1 }
        library.playlists.insert(copy, at: 0)
        save()
    }

    func rename(_ id: UUID, _ title: String) {
        guard let i = library.playlists.firstIndex(where: { $0.id == id }), !title.trim.isEmpty else { return }
        library.playlists[i].title = title.trim
        save()
    }

    func add(_ track: Track, to id: UUID) {
        guard let i = library.playlists.firstIndex(where: { $0.id == id }) else { return }
        if library.playlists[i].tracks.contains(where: { $0.id == track.id }) { inform("已在歌单中"); return }
        library.playlists[i].tracks.append(track)
        save()
        inform("已添加到歌单")
    }

    func removeLists(_ ids: Set<UUID>) {
        library.playlists.removeAll { ids.contains($0.id) }
        save()
    }

    func remove(_ ids: Set<String>, from id: UUID?) {
        if let id, let i = library.playlists.firstIndex(where: { $0.id == id }) {
            library.playlists[i].tracks.removeAll { ids.contains($0.id) }
        } else if id == nil {
            var deleted = Set<String>()
            for song in library.downloads where ids.contains(song.id) {
                do {
                    if let file = local(song) { try FileManager.default.removeItem(at: file) }
                    deleted.insert(song.id)
                } catch { inform("部分文件无法删除") }
            }
            library.downloads.removeAll { deleted.contains($0.id) }
        }
        save()
    }

    func mix(refresh: Bool = false) async {
        guard !mixing, refresh || library.mix.isEmpty || !Calendar.current.isDateInToday(library.day) else { return }
        mixing = true
        defer { mixing = false }
        async let a = try? Catalog.chart("3779629")
        async let b = try? Catalog.chart("3778678")
        let (new, hot) = await (a, b)
        let left = new?.tracks.shuffled() ?? [], right = hot?.tracks.shuffled() ?? []
        var tracks: [Track] = []
        for i in 0..<max(left.count, right.count) {
            if i < left.count { tracks.append(left[i]) }
            if i < right.count { tracks.append(right[i]) }
        }
        if tracks.isEmpty { inform("暂时无法加载推荐"); return }
        library.mix = Array(tracks.unique.prefix(20))
        library.day = Date()
        save()
    }

    private func path(_ s: Track, _ ext: String) -> URL {
        let key = SHA256.hash(data: Data(s.id.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(key).appendingPathExtension(ext)
    }

    private func local(_ song: Track) -> URL? {
        for ext in ["mp3","flac","m4a","wav"] {
            let file = path(song, ext)
            if FileManager.default.fileExists(atPath: file.path) { return file }
        }
        return nil
    }

    func downloadBytes(_ song: Track) -> Int {
        guard let file = local(song) else { return 0 }
        return (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    var downloadsBytes: Int { library.downloads.reduce(0) { $0 + downloadBytes($1) } }

    func download(_ song: Track) {
        if downloading.contains(song.id) { return }
        if local(song) != nil { inform("已保存到下载"); return }
        downloading.insert(song.id)
        Task {
            defer { downloading.remove(song.id) }
            do {
                let audio = try await Catalog.resolve(song)
                let (file, response) = try await URLSession.shared.download(for: Catalog.request(audio.url.absoluteString))
                let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard (response as? HTTPURLResponse)?.statusCode == 200, bytes >= max(131072, song.seconds * 8000),
                      response.mimeType?.hasPrefix("text/") != true else { throw URLError(.badServerResponse) }
                try FileManager.default.moveItem(at: file, to: path(song, audio.ext))
                library.downloads.insert(song, at: 0)
                save()
                inform("下载完成")
            } catch { inform("下载失败，请稍后重试") }
        }
    }

    func play(_ songs: [Track], at song: Track? = nil, continuous: Bool = true) {
        guard !songs.isEmpty else { return }
        queue = songs
        let start = song.flatMap { songs.firstIndex(of: $0) } ?? (mode == .shuffle ? Int.random(in: songs.indices) : 0)
        order = PlayOrder(size: songs.count, index: start, mode: mode)
        self.continuous = continuous
        skipped = 0
        load()
    }

    private func reset() {
        token += 1
        resolver?.cancel()
        timeout?.cancel()
        lyricTask?.cancel()
        status = nil
        engine.pause()
        engine.replaceCurrentItem(with: nil)
        playing = false
        loading = false
        fetching = false
    }

    private func load() {
        rejected.removeAll()
        ended = false
        current = queue[order.index]
        lyrics = []
        clock.seconds = 0
        duration = Double(queue[order.index].seconds)
        connect(localFirst: true)
    }

    private func connect(localFirst: Bool) {
        guard let song = current else { return }
        reset()
        let version = token
        active = nil
        loading = true
        tag = localFirst ? "正在连接音源…" : "正在切换音源…"
        let offset = clock.seconds
        resolver = Task {
            do {
                let item: AVPlayerItem
                if localFirst, let file = local(song) {
                    item = AVPlayerItem(url: file)
                    tag = "本地文件"
                } else {
                    let audio = try await Catalog.resolve(song, excluded: rejected)
                    guard version == token else { return }
                    active = audio.track
                    tag = audio.track.source.rawValue + " · " + audio.ext.uppercased()
                    item = AVPlayerItem(url: audio.url)
                }
                engine.replaceCurrentItem(with: item)
                timeout = Task {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    if !Task.isCancelled && token == version && loading { retry() }
                }
                status = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                    Task { @MainActor in
                        guard let self, version == self.token, self.engine.currentItem === item else { return }
                        switch item.status {
                        case .failed: self.retry()
                        case .readyToPlay: self.ready(song, item: item, offset: offset)
                        default: break
                        }
                    }
                }
            } catch { if version == token { fail() } }
        }
    }

    private func ready(_ song: Track, item: AVPlayerItem, offset: Double) {
        guard loading else { return }
        timeout?.cancel()
        let seconds = item.duration.seconds
        if seconds.isFinite && seconds > 0 {
            if song.seconds >= 60 && seconds + 9 < Double(song.seconds) { retry(); return }
            duration = seconds
        }
        loading = false
        skipped = 0
        if offset > 0 && offset < duration { seek(offset) }
        resume()
        library.history = Array(([song] + library.history).unique.prefix(100))
        save()
        fetching = true
        let source = active ?? song
        lyricTask = Task {
            let lines = await Catalog.lyrics(song, resolved: source)
            if !Task.isCancelled { lyrics = lines; fetching = false }
        }
    }

    private func retry() {
        if let active { rejected.insert(active.id) }
        if rejected.count >= 3 { fail() } else { connect(localFirst: false) }
    }

    private func fail() {
        reset()
        skipped += 1
        if continuous && mode != .one && skipped < queue.count && order.move(0) != nil {
            inform("上一首暂不可用，已跳过")
            load()
        } else {
            tag = "音源暂不可用，点击播放重试"
            inform(tag)
            nowPlaying()
        }
    }

    func skip(_ step: Int) {
        if order.move(step) != nil { skipped = 0; load() }
    }

    private func complete() {
        if mode == .one { seek(0); resume() }
        else if order.move(0) != nil { continuous = true; load() }
        else { ended = true; pause() }
    }

    func toggle() { if playing || loading { pause() } else { resume() } }

    private func pause() {
        if loading { reset(); tag = "已暂停" }
        engine.pause()
        playing = false
        nowPlaying()
    }

    private func resume() {
        guard !loading, !queue.isEmpty else { return }
        if ended { play(queue); return }
        if engine.currentItem == nil { load(); return }
        do { try AVAudioSession.sharedInstance().setActive(true) }
        catch { inform("暂时无法播放音频"); return }
        engine.play()
        playing = true
        nowPlaying()
    }

    func seek(_ value: Double) {
        guard !loading && engine.currentItem != nil else { return }
        clock.seconds = max(0, min(value, duration))
        engine.seek(to: CMTime(seconds: clock.seconds, preferredTimescale: 600))
        nowPlaying()
    }

    private func nowPlaying() {
        guard let song = current else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title, MPMediaItemPropertyArtist: song.artist,
            MPMediaItemPropertyPlaybackDuration: duration, MPNowPlayingInfoPropertyElapsedPlaybackTime: clock.seconds,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0
        ]
        if artworkID == song.id, let artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        } else {
            fetchArtwork(song)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func fetchArtwork(_ song: Track) {
        guard artworkFetchingID != song.id, !song.cover.isEmpty, let url = URL(string: song.cover) else { return }
        artworkFetchingID = song.id
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            let image = (try? await URLSession.shared.data(from: url)).flatMap { UIImage(data: $0.0) }
            guard let self else { return }
            if self.artworkFetchingID == song.id { self.artworkFetchingID = "" }
            guard let image, self.current?.id == song.id else { return }
            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.artworkID = song.id
            self.nowPlaying()
        }
    }
}
