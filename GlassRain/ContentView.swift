import SwiftUI
import AVFoundation
import PhotosUI

struct ContentView: View {
    @StateObject private var beat = BeatDetector()
    @StateObject private var spotify = SpotifyClient()
    @StateObject private var background = BackgroundStore()
    @StateObject private var bpmSync = BpmSync()
    @State private var showSettings = false
    @State private var showBackgroundPicker = false
    @State private var lastWakePoint: CGPoint?
    @State private var tickCount = 0
    @State private var micWasRunning = false
    @State private var resumeToken = 0
    @Environment(\.scenePhase) private var scenePhase

    private let autoRainTimer = Timer.publish(every: 0.6, on: .main, in: .common).autoconnect()
    private let bpmTimer = Timer.publish(every: 0.02, on: .main, in: .common).autoconnect()
    private let accent = Color(red: 0.55, green: 0.90, blue: 0.88)

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                WaterView(engine: .shared, appearance: appearance, resumeToken: resumeToken)
                    .ignoresSafeArea()

                Color.clear
                    .contentShape(Rectangle())
                    .gesture(wakeGesture(size: geometry.size))

                VStack(alignment: .leading, spacing: 0) {
                    header
                    Spacer()
                    glassCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
        }
        .onAppear {
            // カテゴリだけambientにしておく（有効化はしない。有効化すると
            // その後の録音開始が失敗する環境があるため）
            try? AVAudioSession.sharedInstance().setCategory(.ambient, options: [.mixWithOthers])
            beat.onBeat = { strength in
                RippleEngine.shared.addRainDrop(strength: strength)
            }
            spotify.startPolling()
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
        }
        .onReceive(bpmTimer) { _ in
            if !beat.isRunning, bpmSync.tick(track: spotify.track) {
                RippleEngine.shared.addRainDrop(strength: bpmSync.rainStrength)
            }
        }
        .onReceive(autoRainTimer) { _ in
            tickCount += 1
            let bpmActive = bpmSync.isEnabled && bpmSync.bpm != nil
            if spotify.track?.isPlaying == true && !beat.isRunning && !bpmActive {
                // Spotify再生中は自動の雨（ビート同期ではない）。反射を楽しめるよう控えめに
                if tickCount % 2 == 0 {
                    RippleEngine.shared.addRainDrop(strength: 0.5)
                }
            } else if !beat.isRunning && tickCount % 9 == 0 {
                RippleEngine.shared.addRainDrop(strength: 0.28)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(beat: beat, spotify: spotify)
        }
        .sheet(isPresented: $showBackgroundPicker) {
            BackgroundPickerView(background: background)
                .presentationDetents([.medium])
        }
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
                    fitContain: true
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

    // MARK: - 部品

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("ガラスの雨")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
            Text(statusLine)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.72))
        }
        .shadow(color: .black.opacity(0.35), radius: 6, y: 1)
    }

    private var statusLine: String {
        if beat.isRunning {
            return "マイクでビート検出中 ・ \(spotify.status)"
        }
        if bpmSync.isEnabled, bpmSync.bpm != nil, spotify.track?.isPlaying == true {
            return "BPM同期中（\(bpmSync.bpmLabel)）・ ずれたらタップで合わせ直し"
        }
        if spotify.track?.isPlaying == true {
            return "Spotify再生中（自動の雨）"
        }
        return spotify.status
    }

    private var glassCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            trackRow
            if let track = spotify.track {
                progressRow(track: track)
                playbackRow(track: track)
                bpmRow
            }
            controlsRow
        }
        .padding(18)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
        )
    }

    private var trackRow: some View {
        HStack(spacing: 14) {
            Group {
                if let artwork = spotify.artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        Color.white.opacity(0.08)
                        Image(systemName: "music.note")
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(spotify.track?.title ?? "再生中の曲がありません")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(trackSubtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    private var trackSubtitle: String {
        guard let track = spotify.track else {
            return spotify.isConnected ? "Spotifyで曲を再生してください" : "設定からSpotifyに接続できます"
        }
        return track.artist.isEmpty ? track.albumName : track.artist
    }

    private func progressRow(track: TrackInfo) -> some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let progress = track.interpolatedProgressMs(now: context.date)
            let fraction = track.durationMs > 0 ? Double(progress) / Double(track.durationMs) : 0
            VStack(spacing: 5) {
                GeometryReader { bar in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.18))
                        Capsule().fill(accent)
                            .frame(width: bar.size.width * min(1, max(0, fraction)))
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onEnded { value in
                                let ratio = min(1, max(0, value.location.x / bar.size.width))
                                Task { await spotify.seek(positionMs: Int(ratio * Double(track.durationMs))) }
                            }
                    )
                }
                .frame(height: 4)
                HStack {
                    Text(formatTime(ms: progress))
                    Spacer()
                    Text(formatTime(ms: track.durationMs))
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
            }
        }
    }


    private func playbackRow(track: TrackInfo) -> some View {
        HStack(spacing: 22) {
            Spacer(minLength: 0)
            Button {
                Task { await spotify.previous() }
            } label: {
                Image(systemName: "backward.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.white)
            }
            Button {
                Task {
                    if track.isPlaying {
                        await spotify.pause()
                    } else {
                        await spotify.play()
                    }
                }
            } label: {
                Image(systemName: track.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.white)
            }
            Button {
                Task { await spotify.next() }
            } label: {
                Image(systemName: "forward.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.white)
            }
            Button {
                Task { await spotify.toggleLike() }
            } label: {
                Image(systemName: spotify.isLiked == true ? "heart.fill" : "heart")
                    .font(.system(size: 19))
                    .foregroundStyle(spotify.isLiked == true ? Color(red: 0.45, green: 0.85, blue: 0.55) : .white)
            }
            .opacity(spotify.isLiked == nil ? 0.45 : 1)
            Spacer(minLength: 0)
        }
    }

    private var bpmRow: some View {
        HStack(spacing: 8) {
            Text(bpmSync.status.isEmpty ? bpmSync.bpmLabel : bpmSync.status)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))

            Button {
                bpmSync.isEnabled.toggle()
            } label: {
                Text(bpmSync.isEnabled ? "BPM同期 ON" : "BPM同期 OFF")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(bpmSync.isEnabled ? accent.opacity(0.28) : .white.opacity(0.10),
                                in: Capsule())
                    .foregroundStyle(.white)
            }
            .disabled(bpmSync.bpm == nil)
            .opacity(bpmSync.bpm == nil ? 0.45 : 1)

            Button {
                if let track = spotify.track {
                    bpmSync.tapAlign(progressMs: track.interpolatedProgressMs(now: Date()))
                    RippleEngine.shared.addRainDrop(strength: bpmSync.rainStrength)
                }
            } label: {
                Label("ビートにタップ", systemImage: "hand.tap.fill")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.white.opacity(0.10), in: Capsule())
                    .foregroundStyle(.white)
            }
            .disabled(bpmSync.bpm == nil)
            .opacity(bpmSync.bpm == nil ? 0.45 : 1)

            Button {
                bpmSync.cycleMultiplier()
            } label: {
                Text(bpmSync.multiplierLabel)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.white.opacity(0.10), in: Capsule())
                    .foregroundStyle(.white)
            }

            Spacer(minLength: 0)
        }
    }

    private var controlsRow: some View {
        HStack(spacing: 12) {
            Button {
                beat.toggle()
            } label: {
                Label(beat.isRunning ? "マイク ON" : "マイク OFF",
                      systemImage: beat.isRunning ? "mic.fill" : "mic.slash.fill")
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(beat.isRunning ? accent.opacity(0.28) : .white.opacity(0.10),
                                in: Capsule())
                    .foregroundStyle(.white)
            }

            if beat.isRunning {
                levelMeter
            }

            Spacer(minLength: 0)

            Button {
                showBackgroundPicker = true
            } label: {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 15))
                    .padding(8)
                    .background(.white.opacity(0.10), in: Circle())
                    .foregroundStyle(.white)
            }

            Button {
                if spotify.isConnected {
                    Task { await spotify.poll() }
                } else if spotify.clientID.trimmingCharacters(in: .whitespaces).isEmpty {
                    showSettings = true
                } else {
                    spotify.connect()
                }
            } label: {
                Label(spotify.isConnected ? "Spotify接続済み" : "Spotifyに接続",
                      systemImage: "music.note.list")
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.white.opacity(0.10), in: Capsule())
                    .foregroundStyle(.white)
            }

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 15))
                    .padding(8)
                    .background(.white.opacity(0.10), in: Circle())
                    .foregroundStyle(.white)
            }
        }
    }

    private var levelMeter: some View {
        GeometryReader { bar in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.16))
                Capsule().fill(accent)
                    .frame(width: bar.size.width * CGFloat(beat.level))
            }
        }
        .frame(width: 56, height: 5)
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

// MARK: - 背景ピッカー

struct BackgroundPickerView: View {
    @ObservedObject var background: BackgroundStore
    @Environment(\.dismiss) private var dismiss
    @State private var photoItem: PhotosPickerItem?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Picker("背景", selection: $background.mode) {
                    ForEach(BackgroundMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                switch background.mode {
                case .artwork:
                    Text("再生中の曲のジャケットを水面の下に敷きます。Spotify未接続・曲なしのときは深海の色になります。")
                        .font(.system(size: 13))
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
                                                              ? Color.accentColor : .clear,
                                                              lineWidth: 2.5)
                                        )
                                    Text(preset.name)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.primary)
                                }
                            }
                        }
                    }
                case .photo:
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label(background.photoImage == nil ? "写真を選ぶ" : "写真を選び直す",
                              systemImage: "photo.badge.plus")
                            .font(.system(size: 15, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.accentColor.opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    Text("選んだ写真はこの端末の中だけに保存されます。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
            .padding(20)
            .navigationTitle("背景")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
            .onChange(of: photoItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    if let data = try? await newItem.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        await MainActor.run {
                            background.setPhoto(image)
                        }
                    }
                }
            }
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
    @Environment(\.dismiss) private var dismiss
    @State private var sensitivity: Double = 1.7

    var body: some View {
        NavigationStack {
            Form {
                Section("Spotify連携") {
                    TextField("Client ID", text: $spotify.clientID)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                        .font(.system(size: 14).monospaced())
                    Text("※2026年2月以降、アプリの作成にはSpotify Premiumが必要です。\n1. developer.spotify.com/dashboard でアプリを作成\n2. Redirect URI に glassrain://callback を追加\n3. Client ID を上に貼り付けて「Spotifyに接続」")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    if spotify.isConnected {
                        Button("接続を解除", role: .destructive) {
                            spotify.disconnect()
                        }
                    } else {
                        Button("Spotifyに接続") {
                            spotify.connect()
                        }
                    }
                    Text(spotify.status)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Section("BPM同期（近似）") {
                    Text("曲のBPMをReccoBeats（無料の第三者データベース）から取得し、再生位置に合わせてビート間隔で雨を落とします。イヤホン再生でも使えます。BPMは推定値のため徐々にずれることがあります。そのときは「ビートにタップ」で合わせ直してください。間隔が2倍・半分に感じる曲は ×1 ボタンで切り替えられます。曲IDだけがReccoBeatsに送られます。")
                        .font(.system(size: 12))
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
                            Text("敏感").font(.system(size: 11)).foregroundStyle(.secondary)
                            Spacer()
                            Text("鈍感").font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    Text("スピーカーで再生した音をマイクで拾います。イヤホン再生では検出できません。音声は端末の外に送信されません。LiveContainerのマルチタスク（小窓）モードではマイクが使えないため、通常表示で開いてください。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text(beat.status)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Section("このアプリについて") {
                    Text("水面のガラスに、タッチの航跡と音楽のビートが雨として落ちる試作です。背景はジャケット・プリセット・写真から選べます。Spotify連携では再生中の曲名・ジャケット・再生位置だけを読み取ります。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text("バージョン 2.2")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
            .onAppear {
                sensitivity = Double(beat.sensitivity)
            }
        }
    }

    private var sensitivityLabel: String {
        switch sensitivity {
        case ..<1.55: return "高め"
        case ..<1.9: return "標準"
        default: return "低め"
        }
    }
}
