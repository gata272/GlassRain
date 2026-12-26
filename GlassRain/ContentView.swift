import SwiftUI
import AVFoundation
import PhotosUI
import UIKit
import UniformTypeIdentifiers

/// 背景と設定を1枚のシートに集約するタブ。シートの重なりをなくす
enum ControlTab: String, CaseIterable {
    case background = "背景"
    case settings = "設定"
}

struct ContentView: View {
    @StateObject private var beat = BeatDetector()
    @StateObject private var spotify = SpotifyClient()
    @StateObject private var background = BackgroundStore()
    @StateObject private var bpmSync = BpmSync()
    @StateObject private var lyrics = LyricsClient()
    @StateObject private var analysisStore = AnalysisStore()
    @AppStorage("lyricsEnabled") private var lyricsEnabled = true
    /// 自動の雨の頻度倍率（0でなし、1で従来通り）
    @AppStorage("autoRainRate") private var autoRainRate = 1.0
    @State private var showControls = false
    @State private var controlTab: ControlTab = .background
    /// 歌詞全文はシートではなく水面上のインラインパネルで開く
    @State private var showLyrics = false
    @State private var showAnalysis = false
    @State private var lastWakePoint: CGPoint?
    @State private var autoRainCredit = 0.0
    @State private var micWasRunning = false
    @State private var resumeToken = 0
    @State private var outputIsHeadphones = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let autoRainTimer = Timer.publish(every: 0.6, on: .main, in: .common).autoconnect()
    private let bpmTimer = Timer.publish(every: 0.02, on: .main, in: .common).autoconnect()
    private let accent = GlassRainDesign.accent
    /// 操作パネルの表示状態は覚えておく（水面だけ見たい人の初期状態を保つ）
    @AppStorage("chromeVisible") private var chromeVisible = true

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                WaterView(engine: .shared, appearance: appearance, resumeToken: resumeToken)
                    .ignoresSafeArea()

                Color.clear
                    .contentShape(Rectangle())
                    .gesture(wakeGesture(size: geometry.size))
                    // 水面のダブルタップで操作パネルを出し入れする（小さいボタンを狙わなくてよい）
                    .simultaneousGesture(TapGesture(count: 2).onEnded {
                        withAnimation(reduceMotion ? nil : GlassRainDesign.spring) {
                            chromeVisible.toggle()
                        }
                    })

                VStack(alignment: .leading, spacing: 0) {
                    Spacer()
                    VStack(alignment: .leading, spacing: 12) {
                        if showLyrics, chromeVisible {
                            LyricsPanelView(lyrics: lyrics, spotify: spotify,
                                            accent: accent) {
                                withAnimation(reduceMotion ? nil : GlassRainDesign.spring) {
                                    showLyrics = false
                                }
                            }
                            .frame(height: min(380, geometry.size.height * 0.52))
                            .transition(reduceMotion ? .opacity
                                        : .move(edge: .bottom).combined(with: .opacity))
                        }
                        if let notice {
                            noticeView(notice)
                        }
                        if chromeVisible {
                            if lyricsEnabled, spotify.track != nil {
                                lyricsBlock
                                    .transition(.opacity)
                            }
                            trackPanel
                                .transition(reduceMotion ? .opacity
                                            : .move(edge: .bottom).combined(with: .opacity))
                        } else {
                            collapsedPill
                                .transition(reduceMotion ? .opacity
                                            : .move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .animation(reduceMotion ? nil : GlassRainDesign.spring,
                               value: chromeVisible)
                    .animation(reduceMotion ? nil : GlassRainDesign.spring,
                               value: showLyrics)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2),
                               value: notice?.message)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
        }
        .sensoryFeedback(.selection, trigger: chromeVisible)
        .onAppear {
            // カテゴリだけambientにしておく（有効化はしない。有効化すると
            // その後の録音開始が失敗する環境があるため）
            try? AVAudioSession.sharedInstance().setCategory(.ambient, options: [.mixWithOthers])
            beat.onBeat = { strength in
                RippleEngine.shared.addRainDrop(strength: strength)
            }
            updateOutputRoute()
            spotify.startPolling()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.routeChangeNotification)) { _ in
            updateOutputRoute()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // scenePhaseが届かない環境でも、復帰時に必ず再開させる
            resumeToken += 1
            spotify.startPolling()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                resumeToken += 1
                spotify.startPolling()
                if micWasRunning {
                    micWasRunning = false
                    beat.start()
                }
            } else if phase == .background {
                spotify.stopPolling()
                if beat.isRunning {
                    // 裏に回ったらマイクとセッションを解放して、他アプリの再生を邪魔しない
                    micWasRunning = true
                    beat.stop()
                }
            }
        }
        .onChange(of: spotify.track?.id) { _, newID in
            Task { await bpmSync.trackChanged(id: newID) }
            if lyricsEnabled {
                Task { await lyrics.trackChanged(spotify.track) }
            }
        }
        .onChange(of: lyricsEnabled) { _, enabled in
            if enabled {
                Task { await lyrics.trackChanged(spotify.track) }
            }
        }
        .onReceive(bpmTimer) { _ in
            if !beat.isRunning, bpmSync.tick(track: spotify.track) {
                RippleEngine.shared.addRainDrop(strength: bpmSync.rainStrength)
            }
        }
        .onReceive(autoRainTimer) { _ in
            // 自動の雨（ビート同期ではない）。頻度は背景シートのスライダーで調整でき、
            // 倍率1のとき再生中は約1.2秒に1滴、待機中は約5.4秒に1滴
            guard autoRainRate > 0, !beat.isRunning else { return }
            let bpmActive = bpmSync.isEnabled && bpmSync.bpm != nil
            let playing = spotify.track?.isPlaying == true && !bpmActive
            autoRainCredit += autoRainRate * (playing ? 0.5 : 0.6 / 5.4)
            if autoRainCredit >= 1 {
                autoRainCredit -= 1
                RippleEngine.shared.addRainDrop(strength: playing ? 0.5 : 0.28)
            }
        }
        // 背景と設定は1枚のシート内のタブ切替（シートの重なりと開閉を減らす）
        .sheet(isPresented: $showControls) {
            ControlsSheetView(tab: $controlTab, background: background, beat: beat,
                              spotify: spotify, autoRainRate: $autoRainRate, accent: accent)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
        }
        .sheet(isPresented: $showAnalysis) {
            AnalysisSheetView(store: analysisStore, spotify: spotify, accent: accent)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(28)
        }
    }

    private func openControls(_ tab: ControlTab) {
        controlTab = tab
        showControls = true
    }

    // MARK: - 背景

    private var appearance: WaterAppearance {
        switch background.mode {
        case .artwork:
            if let artwork = spotify.artwork {
                let tint = spotify.artworkTint
                return WaterAppearance(
                    image: artwork,
                    deep: tint?.deep ?? WaterAppearance.standard.deep,
                    light: tint?.light ?? WaterAppearance.standard.light,
                    glow: SIMD3(0.9, 0.95, 1.0),
                    glowY: 0.8,
                    glowStrength: 0.25,
                    fitContain: true,
                    imageOffsetY: Float(background.artworkOffsetY)
                )
            }
            return .standard
        case .preset:
            let preset = background.preset
            return WaterAppearance(
                image: nil,
                deep: preset.deep,
                light: preset.light,
                glow: preset.glow,
                glowY: preset.glowY,
                glowStrength: preset.glowStrength
            )
        case .photo:
            if let photo = background.photoImage {
                let tint = background.photoTint
                return WaterAppearance(
                    image: photo,
                    deep: tint?.deep ?? WaterAppearance.standard.deep,
                    light: tint?.light ?? WaterAppearance.standard.light,
                    glow: SIMD3(0.9, 0.95, 1.0),
                    glowY: 0.8,
                    glowStrength: 0.25
                )
            }
            return .standard
        }
    }

    // MARK: - 制約・失敗をその場で知らせる

    private struct Notice {
        var message: String
        var actionTitle: String?
        var action: (() -> Void)?
    }

    private var notice: Notice? {
        if beat.status.contains("許可されていません") {
            return Notice(
                message: "マイクが許可されていません。設定でLiveContainerのマイクを許可してから、もう一度試してください。",
                actionTitle: "もう一度試す",
                action: { beat.start() })
        }
        if beat.status.contains("開始失敗") {
            return Notice(
                message: "マイクを開始できませんでした。LiveContainerの小窓表示では使えないため、通常表示で開き直してください。",
                actionTitle: "もう一度試す",
                action: { beat.start() })
        }
        if beat.isRunning, outputIsHeadphones {
            return Notice(
                message: "イヤホン再生の音はマイクで拾えません。スピーカー再生にするか、BPM同期を使ってください。",
                actionTitle: bpmSync.bpm == nil ? nil : "マイクを止めてBPM同期",
                action: bpmSync.bpm == nil ? nil : {
                    beat.stop()
                    bpmSync.isEnabled = true
                })
        }
        return nil
    }

    private func noticeView(_ notice: Notice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(accent)
                    .frame(width: 28, height: 28)
                    .background(accent.opacity(0.18), in: Circle())
                    .accessibilityHidden(true)
                Text(notice.message)
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let title = notice.actionTitle, let action = notice.action {
                Button(title, action: action)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(accent)
                    .frame(minHeight: 44)
                    .buttonStyle(PressableButtonStyle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .floatingPanel(radius: 20)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
    }

    private func updateOutputRoute() {
        let headphonePorts: Set<AVAudioSession.Port> = [
            .headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP
        ]
        outputIsHeadphones = AVAudioSession.sharedInstance().currentRoute.outputs
            .contains { headphonePorts.contains($0.portType) }
    }

    // MARK: - 曲パネルと操作ドック

    private var trackPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            trackRow
            if let track = spotify.track {
                progressRow(track: track)
                playbackRow(track: track)
                bpmRow
            } else {
                emptyTrackAction
                HStack(spacing: 8) {
                    // よく使うマイクはシートを開かず直接切り替える
                    chipButton("マイク", systemImage: beat.isRunning ? "mic.fill" : "mic.slash.fill",
                               isOn: beat.isRunning) {
                        beat.toggle()
                    }
                    chipButton("背景", systemImage: "photo.on.rectangle.angled") {
                        openControls(.background)
                    }
                    chipButton("考察", systemImage: "text.book.closed",
                               isOn: analysisStore.isImported) {
                        showAnalysis = true
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(16)
        .floatingPanel()
    }

    /// パネルを隠したときの最小表示。タップ（または水面ダブルタップ）で戻る
    private var collapsedPill: some View {
        Button {
            withAnimation(reduceMotion ? nil : GlassRainDesign.spring) {
                chromeVisible = true
            }
        } label: {
            HStack(spacing: 10) {
                Group {
                    if let artwork = spotify.artwork {
                        Image(uiImage: artwork).resizable().scaledToFill()
                    } else {
                        ZStack {
                            Color.white.opacity(0.08)
                            Image(systemName: "music.note")
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.6))
                        }
                    }
                }
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                Text(spotify.track?.title ?? "GlassRain")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if spotify.track?.isPlaying == true {
                    Image(systemName: "waveform")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(accent)
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.55))
                    .accessibilityHidden(true)
            }
            .padding(.leading, 8)
            .padding(.trailing, 14)
            .frame(minHeight: 48)
            .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .floatingPanel(radius: 24)
        .frame(maxWidth: 340, alignment: .leading)
        .accessibilityLabel("操作パネルを表示")
        .accessibilityValue(spotify.track?.title ?? "")
    }

    private var emptyTrackAction: some View {
        Button {
            if spotify.isConnected {
                Task { await spotify.poll() }
            } else if spotify.clientID.trimmingCharacters(in: .whitespaces).isEmpty {
                openControls(.settings)
            } else {
                spotify.connect()
            }
        } label: {
            Label(emptyTrackActionTitle, systemImage: "music.note.list")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(PressableButtonStyle())
        .background(accent.opacity(0.28), in: Capsule())
        .foregroundStyle(.white)
    }

    private var emptyTrackActionTitle: String {
        if spotify.isConnected { return "再生情報を更新" }
        if spotify.clientID.trimmingCharacters(in: .whitespaces).isEmpty {
            return "Client IDを入力して接続"
        }
        return "Spotifyに接続"
    }

    private var trackRow: some View {
        HStack(spacing: 14) {
            // ジャケット自体が再生/一時停止ボタン（大きい的で1タップ）
            Button {
                guard let track = spotify.track else {
                    openControls(.background)
                    return
                }
                Task {
                    if track.isPlaying { await spotify.pause() } else { await spotify.play() }
                }
            } label: {
                Group {
                    if let artwork = spotify.artwork {
                        Image(uiImage: artwork)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ZStack {
                            LinearGradient(
                                colors: [Color(red: 0.05, green: 0.23, blue: 0.26),
                                         Color(red: 0.02, green: 0.10, blue: 0.13)],
                                startPoint: .top, endPoint: .bottom)
                            Image(systemName: "music.note")
                                .font(.title3)
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                )
                .overlay(alignment: .bottomTrailing) {
                    if let track = spotify.track, !track.isPlaying {
                        Image(systemName: "play.fill")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 20, height: 20)
                            .background(.black.opacity(0.55), in: Circle())
                            .padding(4)
                            .accessibilityHidden(true)
                    }
                }
                .shadow(color: .black.opacity(0.30), radius: 8, y: 3)
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel(spotify.track == nil ? "背景を選ぶ"
                                : (spotify.track?.isPlaying == true ? "一時停止" : "再生"))

            VStack(alignment: .leading, spacing: 3) {
                Text(spotify.track?.title ?? "再生中の曲がありません")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(trackSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            // 設定へ直接（背景シート経由の3タップを1タップに）
            panelIconButton("gearshape.fill", label: "設定を開く") {
                openControls(.settings)
            }
            panelIconButton("chevron.down", label: "操作パネルを隠す") {
                withAnimation(reduceMotion ? nil : GlassRainDesign.spring) {
                    showLyrics = false
                    chromeVisible = false
                }
            }
        }
    }

    private func panelIconButton(_ systemImage: String, label: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.75))
                .frame(width: 44, height: 44)
                .background(.white.opacity(0.08), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(label)
    }

    private var trackSubtitle: String {
        guard let track = spotify.track else {
            return spotify.isConnected
                ? "Spotifyで曲を再生すると、ここに表示されます"
                : "接続すると再生中の曲に雨が合います"
        }
        return track.artist.isEmpty ? track.albumName : track.artist
    }

    private func progressRow(track: TrackInfo) -> some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let progress = track.interpolatedProgressMs(now: context.date)
            let fraction = track.durationMs > 0 ? Double(progress) / Double(track.durationMs) : 0
            VStack(spacing: 0) {
                GeometryReader { bar in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.18))
                            .frame(height: 5)
                        Capsule().fill(accent)
                            .frame(width: bar.size.width * min(1, max(0, fraction)), height: 5)
                        Circle().fill(.white)
                            .frame(width: 11, height: 11)
                            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                            .offset(x: bar.size.width * min(1, max(0, fraction)) - 5.5)
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onEnded { value in
                                let ratio = min(1, max(0, value.location.x / bar.size.width))
                                Task { await spotify.seek(positionMs: Int(ratio * Double(track.durationMs))) }
                            }
                    )
                }
                .frame(height: 28)
                .accessibilityLabel("再生位置")
                .accessibilityValue("\(formatTime(ms: progress)) / \(formatTime(ms: track.durationMs))")
                HStack {
                    Text(formatTime(ms: progress))
                    Spacer()
                    Text(formatTime(ms: track.durationMs))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
            }
        }
    }


    private func playbackRow(track: TrackInfo) -> some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button {
                Task { await spotify.previous() }
            } label: {
                Image(systemName: "backward.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("前の曲へ")
            Button {
                Task {
                    if track.isPlaying {
                        await spotify.pause()
                    } else {
                        await spotify.play()
                    }
                }
            } label: {
                ZStack {
                    Circle().fill(.white)
                        .shadow(color: .black.opacity(0.30), radius: 10, y: 4)
                    Image(systemName: track.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color(red: 0.03, green: 0.09, blue: 0.11))
                        .offset(x: track.isPlaying ? 0 : 2)
                }
                .frame(width: 56, height: 56)
                .contentShape(Circle())
            }
            .accessibilityLabel(track.isPlaying ? "一時停止" : "再生")
            Button {
                Task { await spotify.next() }
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("次の曲へ")
            Button {
                Task { await spotify.toggleLike() }
            } label: {
                Image(systemName: spotify.isLiked == true ? "heart.fill" : "heart")
                    .font(.title3)
                    .foregroundStyle(spotify.isLiked == true
                                     ? Color(red: 0.45, green: 0.85, blue: 0.55) : .white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .opacity(spotify.isLiked == nil ? 0.45 : 1)
            .accessibilityLabel(spotify.isLiked == true ? "お気に入りから外す" : "お気に入りに追加")
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .buttonStyle(PressableButtonStyle())
    }

    // よく使う順に並べる：BPM同期→歌詞→マイク→背景→考察→間隔。
    // 横スクロールしなくても先頭の操作に届くようにする
    private var bpmRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text(bpmSync.status.isEmpty ? bpmSync.bpmLabel : bpmSync.status)
                    .font(.footnote.weight(.medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)

                if bpmSync.bpm == nil {
                    if bpmSync.status.contains("失敗") || bpmSync.status.contains("なし") {
                        chipButton("BPMを再取得", systemImage: "arrow.clockwise") {
                            bpmSync.retryFetch()
                        }
                    }
                } else {
                    chipButton(bpmSync.isEnabled ? "同期を止める" : "BPMに合わせる",
                               systemImage: "metronome.fill",
                               isOn: bpmSync.isEnabled) {
                        bpmSync.isEnabled.toggle()
                    }
                    chipButton("タップで合わせる", systemImage: "hand.tap.fill") {
                        if let track = spotify.track {
                            bpmSync.tapAlign(progressMs: track.interpolatedProgressMs(now: Date()))
                            RippleEngine.shared.addRainDrop(strength: bpmSync.rainStrength)
                        }
                    }
                }

                chipButton("歌詞", systemImage: "text.quote", isOn: lyricsEnabled) {
                    lyricsEnabled.toggle()
                }
                // マイクはシートを開かず直接切り替える
                chipButton("マイク", systemImage: beat.isRunning ? "mic.fill" : "mic.slash.fill",
                           isOn: beat.isRunning) {
                    beat.toggle()
                }
                chipButton("背景", systemImage: "photo.on.rectangle.angled") {
                    openControls(.background)
                }
                chipButton("考察", systemImage: "text.book.closed",
                           isOn: analysisStore.entry(for: spotify.track)?.isDone == true) {
                    showAnalysis = true
                }
                if bpmSync.bpm != nil {
                    chipButton("間隔 \(bpmSync.multiplierLabel)", systemImage: "timer") {
                        bpmSync.cycleMultiplier()
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func chipButton(_ title: String, systemImage: String, isOn: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .glassChip(isOn: isOn, accent: accent)
                .foregroundStyle(.white)
                .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    // MARK: - 歌詞（水面の上に直接置く。カードで囲わない）

    private var lyricsBlock: some View {
        Group {
            switch lyrics.state {
            case .synced(let lines):
                TimelineView(.periodic(from: .now, by: 0.25)) { context in
                    let progress = spotify.track?.interpolatedProgressMs(now: context.date) ?? 0
                    let index = lyrics.currentIndex(progressMs: progress)
                    let current = index.map { lines[$0].text } ?? "♪"
                    let next = index.flatMap { $0 + 1 < lines.count ? lines[$0 + 1].text : nil }
                        ?? lines.first?.text
                    VStack(alignment: .leading, spacing: 4) {
                        Text(current.isEmpty ? "♪" : current)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                            .frame(minHeight: 28, alignment: .topLeading)
                        Text(next ?? " ")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                            .frame(minHeight: 20, alignment: .topLeading)
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: index)
                }
            case .plain(let text):
                VStack(alignment: .leading, spacing: 4) {
                    Text(text.components(separatedBy: .newlines)
                        .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .frame(minHeight: 28, alignment: .topLeading)
                    Text("同期なし歌詞・タップで全文")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(minHeight: 20, alignment: .topLeading)
                }
            case .loading:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white.opacity(0.7))
                    Text("歌詞を探しています")
                }
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.55))
                .frame(minHeight: 52, alignment: .topLeading)
            case .instrumental:
                lyricsStatusLine("インスト曲です", systemImage: "music.note")
            case .notFound, .failed:
                lyricsStatusLine("この曲の歌詞は見つかりませんでした", systemImage: "text.quote")
            case .idle:
                lyricsStatusLine(" ")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
        .contentShape(Rectangle())
        .onTapGesture {
            switch lyrics.state {
            case .synced, .plain:
                withAnimation(reduceMotion ? nil : GlassRainDesign.spring) {
                    showLyrics.toggle()
                }
            default:
                break
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("タップで歌詞全文を表示・非表示")
    }

    private func lyricsStatusLine(_ message: String, systemImage: String? = nil) -> some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .accessibilityHidden(true)
            }
            Text(message)
        }
        .font(.footnote)
        .foregroundStyle(.white.opacity(0.55))
        .frame(minHeight: 52, alignment: .topLeading)
    }

    // MARK: - ジェスチャ

    private func wakeGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if let last = lastWakePoint {
                    let distance = hypot(value.location.x - last.x, value.location.y - last.y)
                    if distance > 14 {
                        // 速く動かすほど強い航跡になる
                        let strength = Float(min(0.85, 0.30 + distance / 140))
                        addRipple(at: value.location, size: size, strength: strength)
                        lastWakePoint = value.location
                    }
                } else {
                    addRipple(at: value.location, size: size, strength: 1.0)
                    lastWakePoint = value.location
                }
            }
            .onEnded { _ in
                lastWakePoint = nil
            }
    }

    private func addRipple(at location: CGPoint, size: CGSize, strength: Float) {
        guard size.width > 0, size.height > 0 else { return }
        let aspect = Float(size.width / size.height)
        let x = Float(location.x / size.width) * aspect
        let y = Float(1 - location.y / size.height)
        RippleEngine.shared.addRipple(x: x, y: y, strength: strength)
    }

    private func formatTime(ms: Int) -> String {
        let seconds = max(0, ms / 1000)
        return "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }
}

// MARK: - 歌詞全文パネル（シートではなく水面上の浮遊パネル）

struct LyricsPanelView: View {
    @ObservedObject var lyrics: LyricsClient
    @ObservedObject var spotify: SpotifyClient
    var accent: Color
    var onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(spotify.track?.title ?? "歌詞")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text("LRCLIB")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.4))
                Button(action: onClose) {
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.08), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("歌詞全文を閉じる")
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .padding(.top, 8)
            content
        }
        .floatingPanel(radius: 24)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var content: some View {
        switch lyrics.state {
        case .synced(let lines):
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                let progress = spotify.track?.interpolatedProgressMs(now: context.date) ?? 0
                let current = lyrics.currentIndex(progressMs: progress)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                Button {
                                    // 行タップでその位置へ移り、水面に戻る（閉じる操作を省く）
                                    Task { await spotify.seek(positionMs: line.timeMs) }
                                    onClose()
                                } label: {
                                    Text(line.text.isEmpty ? "♪" : line.text)
                                        .font(index == current
                                              ? .title3.weight(.semibold)
                                              : .body.weight(.medium))
                                        .foregroundStyle(lineColor(index: index, current: current))
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                        .padding(.horizontal, 12)
                                        .background(index == current ? accent.opacity(0.13) : .clear,
                                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(index)
                                .accessibilityLabel(line.text.isEmpty ? "間奏" : line.text)
                                .accessibilityHint("タップでこの位置へ移動")
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 24)
                    }
                    .onChange(of: current) { _, newIndex in
                        guard let newIndex else { return }
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.4)) {
                            proxy.scrollTo(newIndex, anchor: .center)
                        }
                    }
                    .onAppear {
                        if let current {
                            proxy.scrollTo(current, anchor: .center)
                        }
                    }
                }
            }
        case .plain(let text):
            ScrollView {
                Text(text)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 24)
            }
        default:
            EmptyStateView(systemImage: "text.quote",
                           message: "この曲の歌詞は見つかりませんでした")
                .frame(maxHeight: .infinity)
        }
    }

    private func lineColor(index: Int, current: Int?) -> Color {
        guard let current else { return .white.opacity(0.85) }
        if index == current { return accent }
        return index < current ? .white.opacity(0.4) : .white.opacity(0.85)
    }
}


// MARK: - 背景・設定シート（1枚に集約し、タブで切り替える）

struct ControlsSheetView: View {
    @Binding var tab: ControlTab
    @ObservedObject var background: BackgroundStore
    @ObservedObject var beat: BeatDetector
    @ObservedObject var spotify: SpotifyClient
    @Binding var autoRainRate: Double
    var accent: Color
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("表示", selection: $tab) {
                    ForEach(ControlTab.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)

                switch tab {
                case .background:
                    BackgroundPickerView(background: background, beat: beat,
                                         spotify: spotify,
                                         autoRainRate: $autoRainRate, accent: accent)
                case .settings:
                    SettingsView(beat: beat, spotify: spotify)
                }
            }
            .background(GlassRainDesign.sheetBackground)
            .navigationTitle(tab.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - 背景タブ（マイク・背景・ジャケット位置・自動の雨）

struct BackgroundPickerView: View {
    @ObservedObject var background: BackgroundStore
    @ObservedObject var beat: BeatDetector
    @ObservedObject var spotify: SpotifyClient
    @Binding var autoRainRate: Double
    var accent: Color
    @State private var photoItem: PhotosPickerItem?
    @State private var photoError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                micSection
                backgroundSection
                if background.mode == .artwork {
                    artworkPositionSection
                }
                autoRainSection
            }
            .padding(20)
        }
        .tint(accent)
        .onChange(of: photoItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    await MainActor.run {
                        photoError = nil
                        background.setPhoto(image)
                    }
                } else {
                    await MainActor.run {
                        photoError = "写真を読み込めませんでした。別の写真を選んでください。"
                    }
                }
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        SheetSectionTitle(title: title)
    }

    // MARK: マイク

    private var micSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("マイクでビート検出")
            Button {
                beat.toggle()
            } label: {
                HStack(spacing: 10) {
                    Label(beat.isRunning ? "マイクを止める" : "マイクで検出",
                          systemImage: beat.isRunning ? "mic.fill" : "mic.slash.fill")
                        .font(.body.weight(.medium))
                    Spacer(minLength: 0)
                    levelMeter
                        .opacity(beat.isRunning ? 1 : 0)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 52)
                .background(beat.isRunning ? accent.opacity(0.30) : Color.white.opacity(0.08),
                            in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.10), lineWidth: 1))
                .foregroundStyle(.primary)
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityValue(beat.isRunning ? "検出中" : "停止中")
            if !beat.status.isEmpty {
                Text(beat.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var levelMeter: some View {
        GeometryReader { bar in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.16))
                Capsule().fill(accent)
                    .frame(width: bar.size.width * CGFloat(beat.level))
            }
        }
        .frame(width: 56, height: 5)
        .accessibilityHidden(true)
    }

    // MARK: 背景

    private var backgroundSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("背景")
            Picker("背景", selection: $background.mode) {
                ForEach(BackgroundMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            switch background.mode {
            case .artwork:
                Text("未接続・曲なしのときは深海の色になります。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .preset:
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 12)], spacing: 12) {
                    ForEach(backgroundPresets) { preset in
                        Button {
                            background.presetIndex = preset.id
                        } label: {
                            VStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(LinearGradient(
                                        colors: [color(preset.light), color(preset.deep)],
                                        startPoint: .top, endPoint: .bottom))
                                    .frame(height: 56)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(background.presetIndex == preset.id
                                                          ? accent : .white.opacity(0.10),
                                                          lineWidth: 2.5)
                                    )
                                    .overlay(alignment: .topTrailing) {
                                        if background.presetIndex == preset.id {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(.body)
                                                .foregroundStyle(.white, accent)
                                                .padding(6)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                Text(preset.name)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                            }
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel(preset.name)
                        .accessibilityAddTraits(background.presetIndex == preset.id ? .isSelected : [])
                    }
                }
            case .photo:
                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label(background.photoImage == nil ? "写真を選ぶ" : "写真を選び直す",
                          systemImage: "photo.badge.plus")
                        .font(.body.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(accent.opacity(0.16),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                if let photoError {
                    Text(photoError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                Text("写真は端末内だけに保存されます。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: ジャケットの位置

    private var artworkPositionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("ジャケットの位置")
                Spacer(minLength: 0)
                if background.artworkOffsetY != 0 {
                    Button("中央に戻す") {
                        background.artworkOffsetY = 0
                    }
                    .font(.footnote.weight(.medium))
                    .frame(minHeight: 44)
                }
            }
            HStack(spacing: 12) {
                Image(systemName: "arrow.down")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Slider(value: $background.artworkOffsetY, in: -0.25...0.25, step: 0.01)
                    .accessibilityLabel("ジャケットの上下位置")
                    .accessibilityValue(artworkOffsetLabel)
                Image(systemName: "arrow.up")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private var artworkOffsetLabel: String {
        let percent = Int((background.artworkOffsetY * 100).rounded())
        if percent == 0 { return "中央" }
        return percent > 0 ? "上へ\(percent)%" : "下へ\(-percent)%"
    }

    // MARK: 自動の雨

    private var autoRainSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("自動の雨の頻度")
                Spacer(minLength: 0)
                Text(autoRainRate == 0 ? "なし" : "×\(String(format: "%.1f", autoRainRate))")
                    .font(.footnote.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Text("少ない")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Slider(value: $autoRainRate, in: 0...2.5, step: 0.1)
                    .accessibilityLabel("自動の雨の頻度")
                Text("多い")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text("マイク検出中・BPM同期中は止まります。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func color(_ v: SIMD3<Float>) -> Color {
        Color(red: Double(v.x), green: Double(v.y), blue: Double(v.z))
    }
}

// MARK: - 設定

struct SettingsView: View {
    @ObservedObject var beat: BeatDetector
    @ObservedObject var spotify: SpotifyClient
    @State private var sensitivity: Double = 1.7

    var body: some View {
        Form {
            Section("Spotify連携") {
                TextField("Client ID", text: $spotify.clientID)
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                Text("※2026年2月以降、アプリの作成にはSpotify Premiumが必要です。\n1. developer.spotify.com/dashboard でアプリを作成\n2. Redirect URI に glassrain://callback を追加\n3. Client ID を上に貼り付けて「Spotifyに接続」")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if spotify.isConnected {
                    Button("Spotifyの接続を解除", role: .destructive) {
                        spotify.disconnect()
                    }
                } else {
                    Button("Spotifyに接続") {
                        spotify.connect()
                    }
                }
                Text(spotify.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("BPM同期（近似）") {
                Text("BPMはReccoBeatsから取得する推定値です。ずれたら「タップで合わせる」、2倍・半分に感じたら「間隔」で調整してください。送信されるのは曲IDだけです。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("マイクのビート検出") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("感度")
                        Spacer()
                        Text(sensitivityLabel)
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $sensitivity, in: 1.35...2.3, step: 0.05)
                        .onChange(of: sensitivity) { _, newValue in
                            beat.sensitivity = Float(newValue)
                        }
                    HStack {
                        Text("敏感").font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                        Text("鈍感").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text("スピーカー再生の音を拾います（イヤホン不可）。音声は送信されません。LiveContainerは小窓表示でなく通常表示で開いてください。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(beat.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("このアプリについて") {
                Text("タッチの航跡と音楽のビートが、水面に雨として落ちるビジュアライザです。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("バージョン 3.1.1")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .onAppear {
            sensitivity = Double(beat.sensitivity)
        }
        .tint(GlassRainDesign.accent)
    }

    private var sensitivityLabel: String {
        switch sensitivity {
        case ..<1.55: return "高め"
        case ..<1.9: return "標準"
        default: return "低め"
        }
    }
}

// MARK: - 歌詞考察シート

struct AnalysisSheetView: View {
    @ObservedObject var store: AnalysisStore
    @ObservedObject var spotify: SpotifyClient
    var accent: Color
    @Environment(\.dismiss) private var dismiss
    @State private var showPicker = false
    @State private var query = ""
    @State private var path: [LyricAnalysis] = []
    @State private var selectedGenre: String?
    @State private var selectedTag: TagFilter?
    @State private var playFeedback = ""
    @FocusState private var searchFocused: Bool

    enum TagFilter: Equatable {
        case theme(String)
        case keyword(String)

        var label: String {
            switch self {
            case .theme(let value): return "テーマ: \(value)"
            case .keyword(let value): return "キーワード: \(value)"
            }
        }
    }

    private var results: [LyricAnalysis] {
        var theme: String?
        var keyword: String?
        switch selectedTag {
        case .theme(let value): theme = value
        case .keyword(let value): keyword = value
        case nil: break
        }
        return store.search(query, genre: selectedGenre, theme: theme, keyword: keyword)
    }
    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var isFiltering: Bool { isSearching || selectedGenre != nil || selectedTag != nil }

    var body: some View {
        NavigationStack(path: $path) {
            root
                .navigationDestination(for: LyricAnalysis.self) { entry in
                    detailPage(entry)
                }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showPicker) {
            AnalysisDocumentPicker { url in
                showPicker = false
                store.importCSV(from: url)
            } onCancel: {
                showPicker = false
            }
            .ignoresSafeArea()
        }
        .overlay(alignment: .bottom) { feedbackToast }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: playFeedback)
        .sensoryFeedback(.selection, trigger: selectedGenre)
        .sensoryFeedback(.selection, trigger: selectedTag)
    }

    // MARK: - 一覧（ルート）

    private var root: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Color.clear.frame(height: 0).id("analysisTop")
                    content
                    Divider().overlay(Color.white.opacity(0.15))
                    footer
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .onChange(of: selectedGenre) { _, _ in scrollToTop(proxy) }
            .onChange(of: selectedTag) { _, _ in scrollToTop(proxy) }
            .onChange(of: query) { _, _ in scrollToTop(proxy) }
        }
        .background(sheetBackground)
        .safeAreaInset(edge: .top, spacing: 0) {
            if store.isImported { header }
        }
        .navigationTitle(spotify.track != nil && !isFiltering
                         ? (spotify.track?.title ?? "歌詞考察") : "歌詞考察")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("閉じる") { dismiss() }
            }
        }
    }

    private func scrollToTop(_ proxy: ScrollViewProxy) {
        // 絞り込みが変わったら一覧の先頭から見せる
        proxy.scrollTo("analysisTop", anchor: .top)
    }

    private var sheetBackground: Color { GlassRainDesign.sheetBackground }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            searchField
            if !store.genreCounts.isEmpty {
                genreChips
            }
            if let selectedTag {
                activeTagChip(selectedTag)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(.ultraThinMaterial)
        .background(sheetBackground.opacity(0.55))
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.5))
            TextField("曲名・アーティスト名で検索", text: $query)
                .font(.subheadline)
                .foregroundStyle(.white)
                .autocorrectionDisabled()
                .focused($searchFocused)
            if isSearching {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleButtonStyle())
                .accessibilityLabel("検索をクリア")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(.white.opacity(searchFocused ? 0.14 : 0.08), in: Capsule())
        .overlay(Capsule().stroke(accent.opacity(searchFocused ? 0.6 : 0), lineWidth: 1))
        .animation(.easeOut(duration: 0.18), value: searchFocused)
    }

    private var genreChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                genreChip(name: nil, label: "すべて")
                ForEach(store.genreCounts, id: \.name) { item in
                    genreChip(name: item.name, label: "\(item.name) \(item.count)")
                }
            }
            .padding(.vertical, 2)
            .padding(.horizontal, 1)
        }
        .scrollClipDisabled()
    }

    private func genreChip(name: String?, label: String) -> some View {
        let isOn = name == nil
            ? (selectedGenre == nil && selectedTag == nil)
            : selectedGenre == name
        return Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                selectedGenre = isOn ? nil : name
            }
        } label: {
            Text(label)
                .font(.footnote.weight(.medium).monospacedDigit())
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(isOn ? accent.opacity(0.5) : .white.opacity(0.08), in: Capsule())
                .foregroundStyle(.white)
                .contentShape(Capsule())
        }
        .buttonStyle(PressScaleButtonStyle())
    }

    private func activeTagChip(_ tag: TagFilter) -> some View {
        Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                selectedTag = nil
            }
        } label: {
            HStack(spacing: 6) {
                Text(tag.label)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(accent.opacity(0.5), in: Capsule())
            .foregroundStyle(.white)
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityLabel("\(tag.label)の絞り込みを解除")
        .transition(.scale(scale: 0.92).combined(with: .opacity))
    }

    @ViewBuilder
    private var content: some View {
        if !store.isImported {
            emptyState(
                icon: "text.book.closed",
                text: "考察CSVがまだ取り込まれていません。下のボタンからCSVファイルを選んでください。取り込み後は端末内に保存され、次回から自動で表示されます。")
        } else if isFiltering {
            resultList(results, heading: "\(results.count)件")
        } else if spotify.track != nil {
            currentTrackContent
        } else {
            resultList(Array(results.prefix(30)), heading: "最近追加した曲")
        }
    }

    private func emptyState(icon: String, text: String) -> some View {
        EmptyStateView(systemImage: icon, message: text)
    }

    private func resultList(_ entries: [LyricAnalysis], heading: String) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            Text(heading)
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.55))
                .padding(.bottom, 6)
            if entries.isEmpty {
                emptyState(icon: "magnifyingglass", text: "見つかりませんでした。")
            }
            ForEach(entries) { entry in
                HStack(spacing: 4) {
                    NavigationLink(value: entry) {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(entry.artist)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.55))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Text(entry.isDone ? "考察あり" : "なし")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(entry.isDone ? accent : .white.opacity(0.4))
                        }
                        .padding(.vertical, 7)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    Button {
                        play(entry)
                    } label: {
                        Image(systemName: "play.circle.fill")
                            .font(.title3)
                            .foregroundStyle(accent)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PressScaleButtonStyle())
                    .accessibilityLabel("\(entry.title)を再生")
                }
                Divider().overlay(Color.white.opacity(0.07))
            }
        }
    }

    @ViewBuilder
    private var currentTrackContent: some View {
        if let entry = store.entry(for: spotify.track) {
            entryDetail(entry)
        } else {
            emptyState(
                icon: "music.note",
                text: "この曲は考察CSVの対象（お気に入り曲）に入っていません。上の検索やジャンルから他の曲の考察も見られます。")
        }
    }

    // MARK: - 詳細（プッシュ）

    private func detailPage(_ entry: LyricAnalysis) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                entryDetail(entry)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .background(sheetBackground)
        .navigationTitle(entry.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func entryDetail(_ entry: LyricAnalysis) -> some View {
        Text(entry.artist)
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.6))
        if !entry.genres.isEmpty {
            chipRow(entry.genres.map { genre in
                (label: genre, action: { jumpToGenre(genre) })
            })
        }
        Button {
            play(entry)
        } label: {
            Label("この曲を再生", systemImage: "play.fill")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(accent.opacity(0.35), in: Capsule())
                .foregroundStyle(.white)
                .contentShape(Capsule())
        }
        .buttonStyle(PressScaleButtonStyle())
        if entry.isDone {
            Text(entry.summary)
                .font(.title3.weight(.semibold))
                .foregroundStyle(accent)
                .fixedSize(horizontal: false, vertical: true)
            if !entry.themeList.isEmpty {
                tagSection(title: "テーマ", tags: entry.themeList) { tag in
                    jumpToTag(.theme(tag))
                }
            }
            analysisBody(entry.analysis)
            if !entry.keywordList.isEmpty {
                tagSection(title: "キーワード", tags: entry.keywordList) { tag in
                    jumpToTag(.keyword(tag))
                }
            }
            if !entry.notes.isEmpty {
                Text(entry.notes)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.45))
            }
        } else {
            Text(entry.status == "no_lyrics"
                 ? "この曲は歌詞が見つかっていないため、考察はまだありません。"
                 : "この曲の考察はまだ準備中です。")
                .font(.body)
                .foregroundStyle(.white.opacity(0.85))
        }
    }

    private func tagSection(title: String, tags: [String],
                            onTap: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.55))
            chipRow(tags.map { tag in (label: tag, action: { onTap(tag) }) })
        }
    }

    private func chipRow(_ chips: [(label: String, action: () -> Void)]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(chips.enumerated()), id: \.offset) { _, chip in
                    Button(action: chip.action) {
                        Text(chip.label)
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(accent.opacity(0.18), in: Capsule())
                            .overlay(Capsule().stroke(accent.opacity(0.45), lineWidth: 1))
                            .foregroundStyle(.white)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(PressScaleButtonStyle())
                }
            }
            .padding(.vertical, 2)
            .padding(.horizontal, 1)
        }
        .scrollClipDisabled()
    }

    private func analysisBody(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                if line.hasPrefix("■") {
                    Text(line)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .padding(.top, 6)
                } else if !line.isEmpty {
                    Text(line)
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.9))
                        .lineSpacing(5)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - 遷移・再生

    private func jumpToGenre(_ genre: String) {
        query = ""
        selectedTag = nil
        selectedGenre = genre
        path = []
    }

    private func jumpToTag(_ tag: TagFilter) {
        query = ""
        selectedGenre = nil
        selectedTag = tag
        path = []
    }

    private func play(_ entry: LyricAnalysis) {
        playFeedback = "再生中…"
        Task {
            playFeedback = await spotify.playTrack(id: entry.spotifyID)
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if playFeedback != "再生中…" {
                playFeedback = ""
            }
        }
    }

    @ViewBuilder
    private var feedbackToast: some View {
        if !playFeedback.isEmpty {
            Text(playFeedback)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.isImported {
                Text("考察済み \(store.doneCount) / \(store.totalCount) 曲")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.55))
            }
            if !store.message.isEmpty {
                Text(store.message)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.7))
            }
            Button {
                showPicker = true
            } label: {
                Label(store.isImported ? "考察CSVを更新" : "考察CSVを取り込む",
                      systemImage: "square.and.arrow.down")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .background(accent.opacity(0.25), in: Capsule())
                    .foregroundStyle(.white)
                    .contentShape(Capsule())
            }
            .buttonStyle(PressScaleButtonStyle())
        }
    }
}

struct AnalysisDocumentPicker: UIViewControllerRepresentable {
    var onPick: (URL) -> Void
    var onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [.commaSeparatedText, .plainText, .text, .data]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: AnalysisDocumentPicker

        init(_ parent: AnalysisDocumentPicker) {
            self.parent = parent
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                parent.onPick(url)
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel()
        }
    }
}
