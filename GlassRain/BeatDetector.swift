import Foundation
import AVFoundation
import QuartzCore

/// マイク入力から低音のエネルギーの立ち上がりを検出してビートとして通知する。
/// 音声は端末内でのみ処理し、保存も送信もしない。
final class BeatDetector: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var status = "マイク停止中"
    @Published private(set) var level: Float = 0 // 0...1 の入力レベル
    @Published private(set) var beatCount = 0

    /// ビート検出時にメインスレッドで呼ばれる。引数は強さ（0.7〜1.6程度）。
    var onBeat: ((Float) -> Void)?

    /// 検出のしきい値（平均エネルギーの何倍で反応するか）。小さいほど敏感。
    var sensitivity: Float = 1.7

    private let engine = AVAudioEngine()
    private var tapInstalled = false

    // オーディオスレッドでのみ触る状態
    private var lowpassState: Float = 0
    private var averageEnergy: Float = 0
    private var previousEnergy: Float = 0
    private var lastBeatTime: Double = 0
    private var bufferCounter = 0

    func toggle() {
        if isRunning {
            stop()
        } else {
            start()
        }
    }

    func start() {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted:
            startEngine()
        case .undetermined:
            status = "マイク許可を確認中"
            AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.startEngine()
                    } else {
                        self.status = "マイクが許可されていません（設定でLiveContainerのマイクを許可してください）"
                    }
                }
            }
        case .denied:
            status = "マイクが許可されていません（設定でLiveContainerのマイクを許可してください）"
        @unknown default:
            status = "マイク許可の状態が不明です"
        }
    }

    private func startEngine() {
        let session = AVAudioSession.sharedInstance()
        do {
            // 他アプリ（Spotify）の再生を止めないよう、録音しながら混ぜられる
            // playAndRecord + mixWithOthers を使う（record単体は他アプリを止めることがある）
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
            try session.setActive(true)
        } catch {
            status = "オーディオセッション開始失敗: \(error.localizedDescription)"
            return
        }

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            status = "マイク入力が取得できませんでした"
            return
        }

        averageEnergy = 0
        previousEnergy = 0
        lowpassState = 0
        lastBeatTime = 0

        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.process(buffer: buffer)
        }
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
            isRunning = true
            status = "マイクでビート検出中"
        } catch {
            status = "マイク開始失敗: \(error.localizedDescription)"
            cleanupTap()
        }
    }

    func stop() {
        cleanupTap()
        engine.stop()
        // セッションを掴んだままにせず、他アプリと混ざるambientに戻す
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.ambient, options: [.mixWithOthers])
        try? session.setActive(true)
        isRunning = false
        level = 0
        status = "マイク停止中"
    }

    private func cleanupTap() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    private func process(buffer: AVAudioPCMBuffer) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }

        // 一次ローパスで低音成分だけのエネルギーを測る（キックドラム狙い）
        var energySum: Float = 0
        var rmsSum: Float = 0
        var state = lowpassState
        for i in 0..<frames {
            let sample = channel[i]
            state += 0.08 * (sample - state)
            energySum += state * state
            rmsSum += sample * sample
        }
        lowpassState = state
        let energy = energySum / Float(frames)
        let rms = sqrt(rmsSum / Float(frames))

        // 平均エネルギーの指数移動平均（時定数およそ1秒）
        if averageEnergy == 0 {
            averageEnergy = energy
        } else {
            averageEnergy += 0.02 * (energy - averageEnergy)
        }

        let now = CACurrentMediaTime()
        let ratio = averageEnergy > 0 ? energy / averageEnergy : 0
        let isBeat = ratio > sensitivity
            && energy > previousEnergy * 1.12
            && rms > 0.004
            && now - lastBeatTime > 0.17
        previousEnergy = energy

        if isBeat {
            lastBeatTime = now
            let strength = min(1.6, 0.7 + (ratio - sensitivity) * 0.45)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.beatCount += 1
                self.onBeat?(strength)
            }
        }

        bufferCounter += 1
        if bufferCounter % 4 == 0 {
            let normalized = min(1, max(0, (20 * log10(max(rms, 0.00001)) + 55) / 55))
            DispatchQueue.main.async { [weak self] in
                self?.level = normalized
            }
        }
    }
}
