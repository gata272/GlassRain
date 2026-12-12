import Foundation

/// BPM近似同期。
/// ReccoBeats（無料・キー不要）から曲のBPMを取得し、Spotifyの再生位置に
/// 合わせてビート間隔で雨を落とす。ビートの頭（位相）は分からないため、
/// ユーザーのタップで基準点を作る。BPMは推定値なので徐々にずれる。
@MainActor
final class BpmSync: ObservableObject {
    @Published var isEnabled = false
    @Published private(set) var bpm: Double?
    @Published private(set) var energy: Double = 0.5
    @Published private(set) var status = ""
    /// 雨の間隔の倍率（2で2倍速、0.5で半分）
    @Published var multiplier: Double = 1

    private var trackID: String?
    /// トラック再生位置（秒）におけるビート格子の位相
    private var phaseOffset: Double = 0
    private var lastBeatIndex: Int = -1

    var beatInterval: Double? {
        guard let bpm, bpm > 0 else { return nil }
        return 60.0 / (bpm * multiplier)
    }

    var bpmLabel: String {
        guard let bpm else { return "BPM —" }
        return "BPM \(Int(bpm.rounded()))"
    }

    /// 曲が変わったらBPMを取り直す
    func trackChanged(id: String?) async {
        guard id != trackID else { return }
        trackID = id
        bpm = nil
        phaseOffset = 0
        lastBeatIndex = -1
        guard let id, !id.isEmpty else {
            status = ""
            return
        }
        status = "BPM取得中"
        guard let url = URL(string: "https://api.reccobeats.com/v1/audio-features?ids=\(id)") else { return }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard trackID == id else { return }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                status = "BPM取得失敗"
                return
            }
            let decoded = try JSONDecoder().decode(ReccoBeatsResponse.self, from: data)
            if let item = decoded.content.first, let tempo = item.tempo, tempo > 0 {
                bpm = tempo
                energy = item.energy ?? 0.5
                status = ""
            } else {
                status = "この曲のBPMデータなし"
            }
        } catch {
            if trackID == id {
                status = "BPM取得失敗"
            }
        }
    }

    /// BPM取得に失敗したとき、同じ曲でもう一度取りに行く
    func retryFetch() {
        guard let id = trackID, bpm == nil else { return }
        trackID = nil
        Task { await trackChanged(id: id) }
    }

    /// ビートに合わせてタップされたら、その再生位置を位相の基準にする
    func tapAlign(progressMs: Int) {
        guard let interval = beatInterval else { return }
        let progress = Double(progressMs) / 1000
        phaseOffset = progress.truncatingRemainder(dividingBy: interval)
        lastBeatIndex = Int(floor((progress - phaseOffset) / interval))
    }

    func cycleMultiplier() {
        switch multiplier {
        case 1: multiplier = 2
        case 2: multiplier = 0.5
        default: multiplier = 1
        }
        lastBeatIndex = -1
    }

    var multiplierLabel: String {
        switch multiplier {
        case 2: return "×2"
        case 0.5: return "÷2"
        default: return "×1"
        }
    }

    /// 定期的に呼ぶ。ビート境界を越えたらtrue（雨を落とす合図）
    func tick(track: TrackInfo?) -> Bool {
        guard isEnabled, let interval = beatInterval,
              let track, track.isPlaying else { return false }
        let progress = Double(track.interpolatedProgressMs(now: Date())) / 1000
        let index = Int(floor((progress - phaseOffset) / interval))
        if lastBeatIndex < 0 {
            lastBeatIndex = index
            return false
        }
        if index > lastBeatIndex {
            lastBeatIndex = index
            return true
        }
        return false
    }

    /// 雨の強さ（energyが高い曲ほど強く）
    var rainStrength: Float {
        Float(0.65 + energy * 0.8)
    }
}

private struct ReccoBeatsResponse: Decodable {
    var content: [Item]
    struct Item: Decodable {
        var tempo: Double?
        var energy: Double?
    }
}
