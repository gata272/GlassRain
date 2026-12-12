import SwiftUI
import AVFoundation

struct ContentView: View {
    @StateObject private var beat = BeatDetector()
    @StateObject private var spotify = SpotifyClient()
    @State private var showSettings = false
    @State private var lastWakePoint: CGPoint?
    @State private var tickCount = 0
    @State private var micWasRunning = false
    @Environment(\.scenePhase) private var scenePhase

    private let autoRainTimer = Timer.publish(every: 0.45, on: .main, in: .common).autoconnect()
    private let accent = Color(red: 0.55, green: 0.90, blue: 0.88)

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                WaterView()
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
            // 起動直後から他アプリの音楽を止めないセッションにしておく
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.ambient, options: [.mixWithOthers])
            try? session.setActive(true)
            beat.onBeat = { strength in
                RippleEngine.shared.addRainDrop(strength: strength)
            }
            spotify.startPolling()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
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
        .onReceive(autoRainTimer) { _ in
            tickCount += 1
            if spotify.track?.isPlaying == true && !beat.isRunning {
                // Spotify再生中は自動の雨（ビート同期ではない）
                RippleEngine.shared.addRainDrop(strength: 0.55)
            } else if !beat.isRunning && tickCount % 7 == 0 {
                RippleEngine.shared.addRainDrop(strength: 0.28)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(beat: beat, spotify: spotify)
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
                    if distance > 26 {
                        addRipple(at: value.location, size: size, strength: 0.38)
                        lastWakePoint = value.location
                    }
                } else {
                    addRipple(at: value.location, size: size, strength: 0.95)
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
                    Text("スピーカーで再生した音をマイクで拾います。イヤホン再生では検出できません。音声は端末の外に送信されません。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text(beat.status)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Section("このアプリについて") {
                    Text("水面のガラスに、タッチの航跡と音楽のビートが雨として落ちる試作です。Spotify連携では再生中の曲名・ジャケット・再生位置だけを読み取り、水面の色をジャケットに合わせます。ビートの正確な位置はSpotifyから取得できないため、ビート連動はマイク検出で行います。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text("バージョン 1.1")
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
