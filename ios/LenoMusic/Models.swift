import Foundation

enum Source: String, Codable, CaseIterable, Identifiable {
    case net = "网易云", kw = "酷我", qq = "QQ音乐", kg = "酷狗", index = "音乐库", imported = "导入"
    static let online: [Source] = [.net, .kw, .qq, .kg, .index]
    var id: String { rawValue }
}

struct Track: Identifiable, Codable, Hashable {
    let source: Source
    var key: String
    var title: String
    var artist: String
    var seconds = 0
    var cover = ""
    var provider = ""
    var signature = ""
    var id: String { "\(source.rawValue)-\(provider)-\(key)" }
    var query: String { [title, artist.components(separatedBy: " / ").first ?? ""].joined(separator: " ").trim }
    static func imported(_ title: String, _ artist: String, _ seconds: Int = 0) -> Self {
        Self(source: .imported, key: title.normal + "|" + artist.normal, title: title.trim, artist: artist.trim, seconds: seconds)
    }

    func matches(_ other: Track) -> Bool {
        guard title.normal == other.title.normal,
              seconds <= 0 || other.seconds <= 0 || abs(seconds - other.seconds) <= 6 else { return false }
        if artist.isEmpty { return source == .imported }
        return artist != "未知歌手" && artist.credits == other.artist.credits
    }
}

struct Album: Identifiable, Hashable {
    let source: Source
    let key: String
    var title: String
    var artist: String
    var cover = ""
    var count = 0
    var id: String { "\(source.rawValue)-album-\(key)" }
}

struct Playlist: Codable, Identifiable {
    var id = UUID()
    var title: String
    var tracks: [Track] = []
}

struct CollectionData: Codable {
    var playlists: [Playlist] = []
    var downloads: [Track] = []
    var history: [Track] = []
    var mix: [Track] = []
    var day = Date.distantPast
}

extension String {
    var trim: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var normal: String {
        precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "–", with: "-")
            .filter { !$0.isWhitespace }
    }
    var credits: [String] {
        replacingOccurrences(of: #"(?i)\s+(feat\.?|ft\.?)\s+"#, with: "/", options: .regularExpression)
            .components(separatedBy: CharacterSet(charactersIn: "/、&,，;；")).map(\.normal).filter { !$0.isEmpty }.sorted()
    }
    func match(_ pattern: String, group: Int = 1) -> String? {
        guard let exp = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let hit = exp.firstMatch(in: self, range: NSRange(startIndex..., in: self)),
              group < hit.numberOfRanges, let range = Range(hit.range(at: group), in: self) else { return nil }
        return String(self[range])
    }
}

extension Array where Element == Track {
    var unique: Self {
        var seen = Set<String>()
        return filter { !$0.title.trim.isEmpty && !$0.key.isEmpty && seen.insert($0.id).inserted }
    }
}

enum Mode: String, CaseIterable, Identifiable {
    case order = "顺序播放", shuffle = "随机播放", loop = "列表循环", one = "单曲循环"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .order: return "text.line.first.and.arrowtriangle.forward"
        case .shuffle: return "shuffle"
        case .loop: return "repeat"
        case .one: return "repeat.1"
        }
    }
}

struct PlayOrder {
    let size: Int
    private(set) var index: Int
    let mode: Mode
    private var bag: [Int]
    private var history: [Int] = []
    private var forward: [Int] = []

    init(size: Int = 0, index: Int = 0, mode: Mode = .order) {
        self.size = size
        self.index = index
        self.mode = mode
        bag = mode == .shuffle ? (0..<size).filter { $0 != index }.shuffled() : []
    }

    // Zero means a natural end. The previous button retraces shuffle history.
    mutating func move(_ step: Int) -> Int? {
        guard size > 0 else { return nil }
        if mode == .shuffle && size > 1 {
            if step < 0 {
                if let previous = history.popLast() { forward.append(index); index = previous }
            } else {
                if history.count >= size { history.removeFirst() }
                history.append(index)
                if let next = forward.popLast() { index = next }
                else {
                    if bag.isEmpty {
                        bag = (0..<size).shuffled()
                        if bag.last == index { bag.swapAt(0, size - 1) }
                    }
                    index = bag.removeLast()
                }
            }
        } else {
            if step == 0 && mode == .order && index == size - 1 { return nil }
            if step == 0 && mode == .one { return index }
            index = (index + (step < 0 ? -1 : 1) + size) % size
        }
        return index
    }
}

struct Line: Identifiable {
    let id: Int
    let time: Double
    let text: String

    static func parse(_ lrc: String) -> [Self] {
        guard let exp = try? NSRegularExpression(pattern: #"\[(\d+):(\d+(?:[.:]\d+)?)\]"#) else { return [] }
        let offset = (Double(lrc.match(#"\[offset:([+-]?\d+)\]"#) ?? "") ?? 0) / 1000
        var result: [Self] = []
        for row in lrc.components(separatedBy: .newlines) where !row.trim.isEmpty {
            let range = NSRange(row.startIndex..., in: row)
            let text = exp.stringByReplacingMatches(in: row, range: range, withTemplate: "").trim
            if text.isEmpty { continue }
            let hits = exp.matches(in: row, range: range)
            if hits.isEmpty && !text.hasPrefix("[") {
                result.append(Self(id: result.count, time: -1, text: text))
            }
            for hit in hits {
                let ns = row as NSString
                let m = Double(ns.substring(with: hit.range(at: 1))) ?? 0
                let s = Double(ns.substring(with: hit.range(at: 2)).replacingOccurrences(of: ":", with: ".")) ?? 0
                result.append(Self(id: result.count, time: max(0, m * 60 + s - offset), text: text))
            }
        }
        return result.sorted { $0.time < $1.time }
    }
}
