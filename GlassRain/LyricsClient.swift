import Foundation

/// 同期歌詞の1行
struct LyricLine: Equatable, Identifiable {
    var timeMs: Int
    var text: String
    var id: Int { timeMs }
}

/// LRCLIB（無料・キー不要）から同期歌詞を取得する。
/// Spotify公式APIには歌詞がなく、日本向けのプチリリも第三者アプリには
/// 開かれていないため、コミュニティDBのLRCLIBを使う。
/// 検索手順はお気に入り曲120曲で実測したもの:
/// 1. アーティスト名+曲名+再生時間で直接取得
/// 2. アーティスト名+曲名で検索し、再生時間が近い候補を拾う
/// 3. 曲名だけで検索し、再生時間の差が2秒以内の候補を拾う
///    （Spotify側のローマ字表記とLRCLIB側の日本語表記のゆれ対策。
///     同名曲の誤爆を防ぐため、曲名の一致と時間差の両方で絞る）
@MainActor
final class LyricsClient: ObservableObject {
    enum State: Equatable {
        case idle
        case loading
        case synced([LyricLine])
        case plain(String)
        case instrumental
        case notFound
        case failed
    }

    @Published private(set) var state: State = .idle
    /// 表示中の歌詞がどの曲のものか（曲が変わった直後の古い表示を防ぐ）
    @Published private(set) var trackID: String?

    private var cache: [String: State] = [:]
    private var fetchToken = 0

    func trackChanged(_ track: TrackInfo?) async {
        fetchToken += 1
        let token = fetchToken
        guard let track, !track.id.isEmpty else {
            trackID = nil
            state = .idle
            return
        }
        trackID = track.id
        if let cached = cache[track.id] {
            state = cached
            return
        }
        state = .loading
        let result = await fetchLyrics(for: track)
        guard token == fetchToken else { return }
        cache[track.id] = result
        state = result
    }

    /// 再生位置に対応する行の添字。まだ始まっていなければnil
    func currentIndex(progressMs: Int) -> Int? {
        guard case .synced(let lines) = state, !lines.isEmpty else { return nil }
        var low = 0
        var high = lines.count - 1
        var answer: Int?
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].timeMs <= progressMs {
                answer = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return answer
    }

    // MARK: - 取得

    private func fetchLyrics(for track: TrackInfo) async -> State {
        let artist = track.artist
            .split(separator: ",")
            .first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let durationSec = Double(track.durationMs) / 1000

        // 1. 直接取得
        var query: [URLQueryItem] = [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "track_name", value: track.title),
            URLQueryItem(name: "duration", value: String(Int(durationSec.rounded())))
        ]
        if !track.albumName.isEmpty {
            query.append(URLQueryItem(name: "album_name", value: track.albumName))
        }
        let direct: LRCLIBItem? = await get(path: "/api/get", query: query)
        if let direct, let state = state(from: direct) {
            return state
        }

        // 2. アーティスト名+曲名で検索
        let byArtist: [LRCLIBItem]? = await get(path: "/api/search", query: [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "track_name", value: track.title)
        ])
        if let byArtist, let state = pick(from: byArtist, durationSec: durationSec, maxDiff: 5) {
            return state
        }

        // 3. 曲名だけで検索（表記ゆれ対策）。元の曲名と、feat.等を落とした曲名の両方
        var titles = [track.title]
        let cleaned = Self.cleanedTitle(track.title)
        if cleaned != track.title, !cleaned.isEmpty {
            titles.append(cleaned)
        }
        for title in titles {
            let byTitle: [LRCLIBItem]? = await get(path: "/api/search", query: [
                URLQueryItem(name: "track_name", value: title)
            ])
            guard let byTitle else { continue }
            let matching = byTitle.filter {
                Self.normalizedTitle($0.trackName ?? "") == Self.normalizedTitle(title)
            }
            if let state = pick(from: matching, durationSec: durationSec, maxDiff: 2) {
                return state
            }
        }
        return .notFound
    }

    /// 候補から、再生時間が近い順に同期歌詞→通常歌詞の順で選ぶ
    private func pick(from items: [LRCLIBItem], durationSec: Double, maxDiff: Double) -> State? {
        let candidates = items
            .filter { item in
                guard let duration = item.duration else { return false }
                return abs(duration - durationSec) <= maxDiff
            }
            .sorted {
                abs(($0.duration ?? 0) - durationSec) < abs(($1.duration ?? 0) - durationSec)
            }
        for item in candidates where item.instrumental == true {
            return .instrumental
        }
        for item in candidates {
            if let synced = item.syncedLyrics, !synced.isEmpty {
                let lines = Self.parseLRC(synced)
                if !lines.isEmpty { return .synced(lines) }
            }
        }
        for item in candidates {
            if let plain = item.plainLyrics, !plain.isEmpty {
                return .plain(plain)
            }
        }
        return nil
    }

    private func state(from item: LRCLIBItem) -> State? {
        if item.instrumental == true { return .instrumental }
        if let synced = item.syncedLyrics, !synced.isEmpty {
            let lines = Self.parseLRC(synced)
            if !lines.isEmpty { return .synced(lines) }
        }
        if let plain = item.plainLyrics, !plain.isEmpty {
            return .plain(plain)
        }
        return nil
    }

    private func get<T: Decodable>(path: String, query: [URLQueryItem]) async -> T? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "lrclib.net"
        components.path = path
        components.queryItems = query
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue("MusicRain/2.3 (personal lyrics display)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            return nil
        }
    }

    // MARK: - 曲名の正規化

    /// "(feat. ...)" や "- From THE FIRST TAKE" などの付属部分を落とす
    static func cleanedTitle(_ title: String) -> String {
        var result = title
        if let range = result.range(of: #"\s*\(feat\.[^)]*\)"#,
                                     options: [.regularExpression, .caseInsensitive]) {
            result.removeSubrange(range)
        }
        if let range = result.range(of: #"\s*-\s*From THE FIRST TAKE.*$"#,
                                     options: [.regularExpression, .caseInsensitive]) {
            result.removeSubrange(range)
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// 同名曲判定用の正規化。括弧内と " - " 以降を落とし、空白と大小を無視する
    static func normalizedTitle(_ title: String) -> String {
        var result = cleanedTitle(title)
        if let range = result.range(of: #"\s*\(.*\)\s*$"#, options: .regularExpression) {
            result.removeSubrange(range)
        }
        if let range = result.range(of: " - ") {
            result = String(result[..<range.lowerBound])
        }
        return result
            .lowercased()
            .filter { !$0.isWhitespace }
    }

    // MARK: - LRC解析

    /// "[mm:ss.xx]歌詞" 形式を解析する。1行に複数タイムスタンプがある形式と
    /// [offset:±ms] タグにも対応する。
    static func parseLRC(_ lrc: String) -> [LyricLine] {
        var offsetMs = 0
        var lines: [LyricLine] = []
        let stampPattern = #"\[(\d+):(\d{1,2})(?:[.:](\d{1,3}))?\]"#
        guard let stampRegex = try? NSRegularExpression(pattern: stampPattern) else {
            return []
        }
        for rawLine in lrc.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[offset:") {
                let value = line
                    .replacingOccurrences(of: "[offset:", with: "")
                    .replacingOccurrences(of: "]", with: "")
                    .trimmingCharacters(in: .whitespaces)
                offsetMs = Int(value) ?? 0
                continue
            }
            let nsLine = line as NSString
            let matches = stampRegex.matches(
                in: line, range: NSRange(location: 0, length: nsLine.length))
            guard let last = matches.last else { continue }
            let text = nsLine.substring(from: last.range.location + last.range.length)
                .trimmingCharacters(in: .whitespaces)
            for match in matches {
                let minutes = Int(nsLine.substring(with: match.range(at: 1))) ?? 0
                let seconds = Int(nsLine.substring(with: match.range(at: 2))) ?? 0
                var fractionMs = 0
                if match.range(at: 3).location != NSNotFound {
                    let fraction = nsLine.substring(with: match.range(at: 3))
                    // ".5" は500ms、".05" は50ms、".123" は123ms
                    let padded = (fraction + "000").prefix(3)
                    fractionMs = Int(padded) ?? 0
                }
                let timeMs = max(0, (minutes * 60 + seconds) * 1000 + fractionMs - offsetMs)
                lines.append(LyricLine(timeMs: timeMs, text: text))
            }
        }
        lines.sort { $0.timeMs < $1.timeMs }
        // 同じ時刻の重複は最初の1行だけ残す
        var deduped: [LyricLine] = []
        for line in lines where deduped.last?.timeMs != line.timeMs {
            deduped.append(line)
        }
        return deduped
    }
}

private struct LRCLIBItem: Decodable {
    var trackName: String?
    var artistName: String?
    var duration: Double?
    var instrumental: Bool?
    var plainLyrics: String?
    var syncedLyrics: String?
}
