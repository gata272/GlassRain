import Foundation
import AVFoundation
import QuartzCore

/// マイク入力から低音のエネルギーの立ち上がりを検出してビートとして通知する。
/// 音声は端末内でのみ処理し、保存も送信もしない。
///
/// LiveContainer等の環境ではAVAudioEngineの開始が失敗することがあるため、
/// セッション設定の組み合わせを順に試し、最後はAVAudioRecorderの
/// メータリング方式にフォールバックする。失敗時は必ずセッションを
/// ambientに戻して、他アプリの音楽が止まったままにならないようにする。
final class BeatDetector: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var status = "マイク停止中"
    @Published private(set) var level: Float = 0 // 0...1 の入力レベル
    @Published private(set) var beatCount = 0

    /// ビート検出時にメインスレッドで呼ばれる。引数は強さ（0.7〜1.6程度）。
    var onBeat: ((Float) -> Void)?

    /// 検出のしきい値（平均エネルギーの何倍で反応するか）。小さいほど敏感。
    var sensitivity: Float = 1.7

    private var engine: AVAudioEngine?
    private var recorder: AVAudioRecorder?
    private var meterTimer: Timer?

    // オンセット検出の状態（オーディオスレッドとメインスレッドの両方から触るが、
    // 方式ごとにどちらか一方しか動かない）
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
            startWithStrategies()
        case .undetermined:
            status = "マイク許可を確認中"
            AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.startWithStrategies()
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

    private struct Strategy {
        var name: String
        var category: AVAudioSession.Category
        var mode: AVAudioSession.Mode
        var options: AVAudioSession.CategoryOptions
    }

    private func startWithStrategies() {
        let strategies: [Strategy] = [
            Strategy(name: "方式A", category: .playAndRecord, mode: .default,
                     options: [.mixWithOthers, .defaultToSpeaker]),
            Strategy(name: "方式B", category: .playAndRecord, mode: .measurement,
                     options: [.mixWithOthers, .defaultToSpeaker]),
            Strategy(name: "方式C", category: .record, mode: .measurement,
                     options: [.mixWithOthers])
        ]
        var failures: [String] = []

        for strategy in strategies {
            do {
                try configureSession(strategy)
                try startEngine()
                isRunning = true
                status = "マイクでビート検出中（\(strategy.name)）"
                return
            } catch {
                failures.append("\(strategy.name):\((error as NSError).code)")
                teardownEngine()
            }
        }

        // 最後の手段: AVAudioRecorderのメータリングで音量の立ち上がりを見る
        do {
            try configureSession(strategies[0])
            try startRecorder()
            isRunning = true
            status = "マイクでビート検出中（方式D・音量検出）"
            return
        } catch {
            failures.append("方式D:\((error as NSError).code)")
            teardownRecorder()
        }

        restoreAmbientSession()
        isRunning = false
        status = "マイク開始失敗（\(failures.joined(separator: " / "))）"
    }

    private func configureSession(_ strategy: Strategy) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(strategy.category, mode: strategy.mode, options: strategy.options)
        try session.setActive(true)
    }

    private func restoreAmbientSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.ambient, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    // MARK: - AVAudioEngine方式

    private func startEngine() throws {
        resetDetectionState()
        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "GlassRain", code: -1001,
                          userInfo: [NSLocalizedDescriptionKey: "マイク入力フォーマット不正"])
        }
        // formatにnilを渡してハードウェア形式のまま受け取る
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            self?.process(buffer: buffer)
        }
        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        engine = newEngine
    }

    private func teardownEngine() {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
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
        evaluateOnset(energy: energy, rms: rms)

        bufferCounter += 1
        if bufferCounter % 4 == 0 {
            publishLevel(rms: rms)
        }
    }

    // MARK: - AVAudioRecorderメータリング方式

    private func startRecorder() throws {
        resetDetectionState()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glassrain-meter.caf")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.low.rawValue
        ]
        let newRecorder = try AVAudioRecorder(url: url, settings: settings)
        newRecorder.isMeteringEnabled = true
        guard newRecorder.record() else {
            throw NSError(domain: "GlassRain", code: -1002,
                          userInfo: [NSLocalizedDescriptionKey: "レコーダー開始失敗"])
        }
        recorder = newRecorder
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
            self?.pollMeter()
        }
    }

    private func teardownRecorder() {
        meterTimer?.invalidate()
        meterTimer = nil
        recorder?.stop()
        recorder = nil
    }

    private func pollMeter() {
        guard let recorder else { return }
        recorder.updateMeters()
        let decibels = recorder.averagePower(forChannel: 0) // -160...0 dB
        let rms = pow(10, decibels / 20)
        let energy = pow(10, decibels / 10)
        evaluateOnset(energy: energy, rms: rms)
        bufferCounter += 1
        if bufferCounter % 4 == 0 {
            publishLevel(rms: rms)
        }
    }

    // MARK: - 共通

    func stop() {
        teardownEngine()
        teardownRecorder()
        restoreAmbientSession()
        isRunning = false
        level = 0
        status = "マイク停止中"
    }

    private func resetDetectionState() {
        lowpassState = 0
        averageEnergy = 0
        previousEnergy = 0
        lastBeatTime = 0
        bufferCounter = 0
    }

    private func evaluateOnset(energy: Float, rms: Float) {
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
    }

    private func publishLevel(rms: Float) {
        let normalized = min(1, max(0, (20 * log10(max(rms, 0.00001)) + 55) / 55))
        DispatchQueue.main.async { [weak self] in
            self?.level = normalized
        }
    }
}
