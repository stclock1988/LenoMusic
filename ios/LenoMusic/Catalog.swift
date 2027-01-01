import Foundation
import CryptoKit

struct Node {
    let raw: Any
    init(_ value: Any) { raw = value }
    init(data: Data) throws { raw = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) }
    subscript(_ key: String) -> Node { Node((raw as? [String: Any])?[key] ?? NSNull()) }
    var rows: [Node] { (raw as? [Any] ?? []).map { Node($0) } }
    var first: Node { rows.first ?? Node(NSNull()) }
    var string: String {
        if let n = raw as? NSNumber { return n.stringValue }
        return (raw as? String ?? "").replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&nbsp;", with: " ").trim
    }
    var int: Int { Int(string) ?? 0 }
    var names: String { rows.map { $0["name"].string.or($0.string) }.filter { !$0.isEmpty }.joined(separator: " / ") }
}

extension String {
    var q: String { addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
    var secure: String { hasPrefix("http://") ? "https://" + dropFirst(7) : self }
    func or(_ fallback: String) -> String { isEmpty ? fallback : self }
}

struct Audio {
    let track: Track
    let url: URL
    let ext: String
}

enum Catalog {
    static let net = "https://music.163.com/"
    static let kw = "https://www.kuwo.cn/"
    static let index = "https://yinyueku.cn/api.php"
    static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/17.5 Safari/605.1.15"

    static func request(_ path: String) throws -> URLRequest {
        try Task.checkCancellation()
        guard let url = URL(string: path.secure), let host = url.host?.lowercased(), url.scheme == "https",
              url.user == nil, url.port == nil, host.contains("."), !host.hasSuffix(".local"),
              host.last?.isLetter == true else { throw URLError(.badURL) }
        var r = URLRequest(url: url, timeoutInterval: 6)
        r.setValue(ua, forHTTPHeaderField: "User-Agent")
        for (suffix, ref) in [(".qq.com", "https://y.qq.com/"), (".163.com", net), (".126.net", net),
                             (".kuwo.cn", kw), (".kugou.com", "https://www.kugou.com/"), ("yinyueku.cn", "https://yinyueku.cn/")] where host.hasSuffix(suffix) {
            r.setValue(ref, forHTTPHeaderField: "Referer")
        }
        return r
    }

    static func data(_ path: String, form: String? = nil, json: [String: Any]? = nil) async throws -> Data {
        var r = try request(path)
        if let json {
            r.httpMethod = "POST"
            r.httpBody = try JSONSerialization.data(withJSONObject: json)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if let form {
            r.httpMethod = "POST"
            r.httpBody = Data(form.utf8)
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: r)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 8 * 1024 * 1024 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    static func get(_ path: String, form: String? = nil) async throws -> Node {
        try await Node(data: data(path, form: form))
    }

    static func qq(_ module: String, _ method: String, _ params: [String: Any]) async throws -> Node {
        let search = method.hasPrefix("DoSearch")
        let key = search ? module + "." + method : "req"
        let comm: [String: Any] = ["ct": search ? 11 : 19, "cv": 13020508, "v": 13020508, "format": "json", "tmeAppID": "qqmusic"]
        let rpc: [String: Any] = ["module": module, "method": method, "param": params]
        let bytes = try await data("https://u.y.qq.com/cgi-bin/musicu.fcg", json: ["comm": comm, key: rpc])
        return try Node(data: bytes)[key]["data"]
    }

    static func track(_ row: Node, _ source: Source) -> Track {
        switch source {
        case .net:
            let album = row["al"]["picUrl"].string.or(row["album"]["picUrl"].string)
            return Track(source: source, key: row["id"].string, title: row["name"].string,
                         artist: row["ar"].names.or(row["artists"].names),
                         seconds: max(row["dt"].int, row["duration"].int) / 1000,
                         cover: album.isEmpty ? "" : album.secure + "?param=600y600")
        case .kw:
            let key = row["MUSICRID"].string.replacingOccurrences(of: "MUSIC_", with: "").or(row["id"].string)
            let pic = row["web_albumpic_short"].string
            let cover = pic.isEmpty ? row["albumpic"].string : "https://img2.kuwo.cn/star/albumcover/" + pic
            return Track(source: source, key: key, title: row["SONGNAME"].string.or(row["name"].string),
                         artist: row["ARTIST"].string.or(row["artist"].string),
                         seconds: max(row["DURATION"].int, row["duration"].int),
                         cover: cover.secure.replacingOccurrences(of: "/120/", with: "/500/"))
        case .qq:
            let album = row["album"]["mid"].string.or(row["albummid"].string)
            let name = row["title"].string.or(row["name"].string).or(row["songname"].string)
            return Track(source: source, key: row["mid"].string.or(row["songmid"].string), title: name,
                         artist: row["singer"].names.or(row["singer"].string), seconds: row["interval"].int,
                         cover: album.isEmpty ? "" : "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(album).jpg")
        case .kg:
            let parts = row["filename"].string.components(separatedBy: " - ")
            return Track(source: source, key: row["hash"].string.or(row["FileHash"].string),
                         title: row["songname"].string.or(row["SongName"].string).or(parts.last ?? ""),
                         artist: row["singername"].string.or(row["SingerName"].string).or(parts.count > 1 ? parts[0] : ""),
                         seconds: max(row["duration"].int, row["Duration"].int),
                         cover: row["Image"].string.secure.replacingOccurrences(of: "{size}", with: "480"))
        case .index:
            return Track(source: source, key: row["id"].string, title: row["name"].string, artist: row["artist"].names,
                         provider: row["source"].string, signature: row["sign"].string)
        case .imported: return .imported(row["title"].string, row["artist"].string)
        }
    }

static func search(_ source: Source, _ query: String) async throws -> [Track] {
        try await searchPage(source, query, page: 0).tracks
    }

    static func searchPage(_ source: Source, _ query: String, page: Int) async throws -> (tracks: [Track], hasMore: Bool) {
        let q = query.q
        var rows: [Node]
        var total = 0
        var pageSize = 0
        switch source {
        case .net:
            pageSize = 100
            let result = try await get(net + "api/cloudsearch/pc?type=1&limit=\(pageSize)&offset=\(page * pageSize)&s=" + q)["result"]
            rows = result["songs"].rows
            total = result["songCount"].int
        case .kw:
            pageSize = 100
            let data = try await get(kw + "search/searchMusicBykeyWord?vipver=1&client=kt&ft=music&cluster=0&strategy=2012&encoding=utf8&rformat=json&mobi=1&issubtitle=1&show_copyright_off=1&pn=\(page)&rn=\(pageSize)&all=" + q)
            rows = data["abslist"].rows
            total = data["TOTAL"].int
        case .qq:
            pageSize = 60
            let result = try? await qq("music.search.SearchCgiService", "DoSearchForQQMusicMobile",
                                       ["query": query, "page_num": page + 1, "num_per_page": pageSize, "grp": 1, "highlight": 0, "search_type": 0])
            rows = result?["body"]["item_song"].rows ?? []
            total = result?["meta"]["sum"].int ?? 0
            if rows.isEmpty && page == 0 {
                rows = try await get("https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?format=json&key=" + q)["data"]["song"]["itemlist"].rows
                return (rows.map { track($0, source) }.unique, false)
            }
        case .kg:
            pageSize = 100
            let data = try await get("https://mobilecdn.kugou.com/api/v3/search/song?format=json&page=\(page + 1)&pagesize=\(pageSize)&showtype=1&keyword=" + q)["data"]
            rows = data["info"].rows
            total = data["total"].int
        case .index:
            pageSize = 30
            rows = try await get(index, form: "types=search&count=\(pageSize)&pages=\(page + 1)&name=" + q).rows
        case .imported: return ([], false)
        }
        let loaded = (page + 1) * pageSize
        let hasMore = !rows.isEmpty && (total > 0 ? loaded < total : rows.count >= pageSize)
        return (rows.map { track($0, source) }.unique, hasMore)
    }

    static let albumSources: [Source] = [.net, .kg]

    static func searchAlbums(_ source: Source, _ query: String, page: Int) async throws -> (albums: [Album], hasMore: Bool) {
        let q = query.q
        let pageSize = 30
        var albums: [Album] = []
        var total = 0
        switch source {
        case .net:
            let result = try await get(net + "api/cloudsearch/pc?type=10&limit=\(pageSize)&offset=\(page * pageSize)&s=" + q)["result"]
            total = result["albumCount"].int
            albums = result["albums"].rows.map { row in
                let pic = row["picUrl"].string
                return Album(source: source, key: row["id"].string, title: row["name"].string,
                             artist: row["artist"]["name"].string,
                             cover: pic.isEmpty ? "" : pic.secure + "?param=600y600",
                             count: row["size"].int)
            }
        case .kg:
            let data = try await get("https://mobilecdn.kugou.com/api/v3/search/album?format=json&page=\(page + 1)&pagesize=\(pageSize)&showtype=1&keyword=" + q)["data"]
            total = data["total"].int
            albums = data["info"].rows.map { row in
                Album(source: source, key: row["albumid"].string, title: row["albumname"].string,
                      artist: row["singername"].string,
                      cover: row["imgurl"].string.secure.replacingOccurrences(of: "{size}", with: "480"),
                      count: row["songcount"].int)
            }
        default: return ([], false)
        }
        albums = albums.filter { !$0.key.isEmpty && !$0.title.isEmpty }
        let loaded = (page + 1) * pageSize
        return (albums, !albums.isEmpty && (total > 0 ? loaded < total : albums.count >= pageSize))
    }

    static func albumTracks(_ album: Album) async throws -> [Track] {
        switch album.source {
        case .net:
            let rows = try await get(net + "api/v1/album/" + album.key.q)["songs"].rows
            return rows.map { track($0, .net) }.unique
        case .kg:
            let rows = try await get("https://mobilecdn.kugou.com/api/v3/album/song?format=json&albumid=" + album.key.q + "&page=1&pagesize=100")["data"]["info"].rows
            return rows.map { row in
                var song = track(row, .kg)
                if song.cover.isEmpty { song.cover = album.cover }
                if song.artist.isEmpty { song.artist = album.artist }
                return song
            }.unique
        default: return []
        }
    }

    static func verify(_ path: String, _ song: Track) async throws -> Audio {
        var r = try request(path)
        r.setValue("bytes=0-63", forHTTPHeaderField: "Range")
        let (stream, response) = try await URLSession.shared.bytes(for: r)
        guard let http = response as? HTTPURLResponse, [200,206].contains(http.statusCode) else { throw URLError(.badServerResponse) }
        var head: [UInt8] = []
        for try await byte in stream { head.append(byte); if head.count == 12 { break } }
        guard head.count == 12 else { throw URLError(.cannotDecodeContentData) }
        let magic = String(decoding: head, as: UTF8.self)
        let ext: String
        if magic.hasPrefix("fLaC") { ext = "flac" }
        else if head[4...7].elementsEqual("ftyp".utf8) { ext = "m4a" }
        else if magic.hasPrefix("RIFF") { ext = "wav" }
        else if magic.hasPrefix("ID3") || (head[0] == 255 && (head[1] & 224) == 224) { ext = "mp3" }
        else { throw URLError(.cannotDecodeContentData) }
        let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int($0) }
        let size = total ?? (http.statusCode == 200 ? Int(http.expectedContentLength) : -1)
        if size >= 0 && (size < max(131072, song.seconds * 8000) || [252992,208879].contains(size)) { throw URLError(.dataLengthExceedsMaximum) }
        return Audio(track: song, url: r.url!, ext: ext)
    }

    static func direct(_ s: Track) async throws -> Audio {
        let id = s.key.q
        var path = ""
        switch s.source {
        case .net:
            let item = try await get(net + "api/song/enhance/player/url?ids=%5B\(id)%5D&br=320000")["data"].first
            if item["freeTrialInfo"].raw is NSNull && item["id"].string == s.key { path = item["url"].string }
        case .kw:
            for quality in ["320kmp3", "128kmp3"] {
                let media = try await get("https://nmobi.kuwo.cn/mobi.s?f=web&type=convert_url_with_sign&br=\(quality)&rid=\(id)&source=kwplayerhd_ar_4.3.0.8_tianbao_T1A_qirui.apk&user=0")["data"]
                if media["duration"].int + 8 >= s.seconds, let file = try? await verify(media["url"].string, s) { return file }
            }
        case .qq:
            for tier in ["M800", "M500", "C400"] {
                let file = tier + s.key + (tier == "C400" ? ".m4a" : ".mp3")
                let p: [String: Any] = ["guid": "1000000000", "uin": "0", "songmid": [s.key], "songtype": [0],
                                         "platform": "20", "loginflag": 1, "filename": [file]]
                let result = try await qq("music.vkey.GetVkey", "UrlGetVkey", p)
                let relative = result["midurlinfo"].first["purl"].string
                if !relative.isEmpty {
                    for server in result["sip"].rows.prefix(2) {
                        if let audio = try? await verify(server.string + relative, s) { return audio }
                    }
                }
            }
        case .kg:
            let key = Insecure.MD5.hash(data: Data((s.key + "kgcloudv2").utf8)).map { String(format: "%02x", $0) }.joined()
            let info = try await get("https://trackercdn.kugou.com/i/v2/?cdnBackup=1&behavior=download&pid=1&cmd=21&appid=1001&hash=\(id)&key=\(key)")
            for url in info["mp3Url"].rows.prefix(3) {
                if let audio = try? await verify(url.string, s) { return audio }
            }
        case .index:
            let bytes = try await data(index, form: "types=url&source=\(s.provider.q)&id=\(id)&sign=\(s.signature.q)")
            path = (try? Node(data: bytes)["url"].string) ?? String(decoding: bytes, as: UTF8.self).trim
        case .imported: break
        }
        return try await verify(path, s)
    }

    static func resolve(_ song: Track, excluded: Set<String> = []) async throws -> Audio {
        let result = try await withThrowingTaskGroup(of: Audio?.self, returning: Audio?.self) { group in
            let prefer = song.source != .imported && !excluded.contains(song.id)
            if prefer { group.addTask { try? await direct(song) } }
            for source in Source.online where source != song.source || !prefer || source == .index {
                group.addTask {
                    if prefer { try? await Task.sleep(nanoseconds: 650_000_000) }
                    var seen = Set<String>()
                    for term in song.query == song.title ? [song.title] : [song.query, song.title] {
                        guard !Task.isCancelled, let rows = try? await search(source, term) else { return nil }
                        for row in rows where song.matches(row) && !excluded.contains(row.id) && seen.insert(row.id).inserted {
                            if row.id == song.id && row.signature == song.signature { continue }
                            if let file = try? await direct(row) { return file }
                        }
                    }
                    return nil
                }
            }
            let count = (prefer ? 1 : 0) + Source.online.filter { $0 != song.source || !prefer || $0 == .index }.count
            group.addTask {
                try await Task.sleep(nanoseconds: 13_000_000_000)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            for _ in 0..<count {
                if let response = try await group.next(), let value = response { return value }
            }
            return nil
        }
        guard let result else { throw URLError(.resourceUnavailable) }
        return result
    }
}
