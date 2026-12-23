import Foundation
import UIKit
import AuthenticationServices
import CryptoKit

struct TrackInfo: Equatable {
    var id: String
    var title: String
    var artist: String
    var albumName: String
    var artworkURL: URL?
    var durationMs: Int
    var progressMs: Int
    var isPlaying: Bool
    var fetchedAt: Date

    /// 取得時刻から補間した現在の再生位置（ミリ秒）
    func interpolatedProgressMs(now: Date) -> Int {
        guard isPlaying else { return progressMs }
        let elapsed = Int(now.timeIntervalSince(fetchedAt) * 1000)
        return min(durationMs, progressMs + max(0, elapsed))
    }
}

/// Spotify Web APIクライアント。
/// 再生中の曲の読み取りだけを行う（アプリ作成にはPremiumが必要）。認証はPKCE方式で、
/// Client Secretは使わない。トークンはKeychainに保存する。
@MainActor
final class SpotifyClient: ObservableObject {
    @Published var clientID: String {
        didSet { UserDefaults.standard.set(clientID, forKey: "spotifyClientID") }
    }
    @Published private(set) var isConnected = false
    @Published private(set) var track: TrackInfo?
    @Published private(set) var artwork: UIImage?
    @Published private(set) var artworkTint: (deep: SIMD3<Float>, light: SIMD3<Float>)?
    @Published private(set) var status = "Spotify未接続"
    @Published private(set) var isLiked: Bool?
    private var likedTrackID: String?

    private let redirectURI = "glassrain://callback"
    private var accessToken: String?
    private var tokenExpiry: Date?
    private var authSession: ASWebAuthenticationSession?
    private let presentationProvider = AuthPresentationProvider()
    private var pollTimer: Timer?
    private var artworkTrackID: String?

    init() {
        clientID = UserDefaults.standard.string(forKey: "spotifyClientID") ?? ""
        isConnected = KeychainHelper.load(key: "refreshToken") != nil
        if isConnected {
            status = "Spotify接続済み"
        }
    }

    // MARK: - 認証

    func connect() {
        let trimmedID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            status = "先に設定でClient IDを入力してください"
            return
        }
        let verifier = Self.makeCodeVerifier()
        let challenge = Self.codeChallenge(for: verifier)
        let state = Self.makeCodeVerifier(length: 16)
        let params: [(String, String)] = [
            ("client_id", trimmedID),
            ("response_type", "code"),
            ("redirect_uri", redirectURI),
            ("scope", "user-read-currently-playing user-read-playback-state user-modify-playback-state user-library-read user-library-modify"),
            ("code_challenge_method", "S256"),
            ("code_challenge", challenge),
            ("state", state)
        ]
        let query = params.map { "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))" }.joined(separator: "&")
        guard let url = URL(string: "https://accounts.spotify.com/authorize?\(query)") else { return }

        status = "Spotifyログイン中"
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "glassrain") { [weak self] callbackURL, error in
            Task { @MainActor in
                guard let self else { return }
                self.authSession = nil
                if let error {
                    if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                        self.status = "ログインをキャンセルしました"
                    } else {
                        self.status = "ログイン失敗: \(error.localizedDescription)"
                    }
                    return
                }
                guard let callbackURL,
                      let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false),
                      let code = components.queryItems?.first(where: { $0.name == "code" })?.value else {
                    self.status = "ログイン応答を読み取れませんでした"
                    return
                }
                let returnedState = components.queryItems?.first(where: { $0.name == "state" })?.value
                guard returnedState == state else {
                    self.status = "ログイン応答のstateが一致しません"
                    return
                }
                await self.exchangeCode(code, verifier: verifier)
            }
        }
        session.presentationContextProvider = presentationProvider
        session.prefersEphemeralWebBrowserSession = false
        authSession = session
        session.start()
    }

    func disconnect() {
        KeychainHelper.delete(key: "refreshToken")
        accessToken = nil
        tokenExpiry = nil
        isConnected = false
        track = nil
        artwork = nil
        artworkTint = nil
        artworkTrackID = nil
        status = "Spotify未接続"
    }

    private func exchangeCode(_ code: String, verifier: String) async {
        let params: [(String, String)] = [
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("client_id", clientID.trimmingCharacters(in: .whitespacesAndNewlines)),
            ("code_verifier", verifier)
        ]
        if await requestToken(params: params) {
            status = "Spotify接続済み"
            await poll()
        }
    }

    private func validAccessToken() async -> String? {
        if let accessToken, let tokenExpiry, tokenExpiry > Date().addingTimeInterval(30) {
            return accessToken
        }
        guard let refreshToken = KeychainHelper.load(key: "refreshToken") else {
            isConnected = false
            return nil
        }
        let params: [(String, String)] = [
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", clientID.trimmingCharacters(in: .whitespacesAndNewlines))
        ]
        if await requestToken(params: params) {
            return accessToken
        }
        return nil
    }

    @discardableResult
    private func requestToken(params: [(String, String)]) async -> Bool {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = params.map { "\(Self.formEncode($0.0))=\(Self.formEncode($0.1))" }.joined(separator: "&")
        request.httpBody = Data(body.utf8)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            guard http.statusCode == 200 else {
                status = "Spotify認証エラー (\(http.statusCode))。Client IDとRedirect URIを確認してください"
                if http.statusCode == 400 {
                    KeychainHelper.delete(key: "refreshToken")
                    isConnected = false
                }
                return false
            }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let token = try decoder.decode(TokenResponse.self, from: data)
            accessToken = token.accessToken
            tokenExpiry = Date().addingTimeInterval(TimeInterval(token.expiresIn))
            if let refreshToken = token.refreshToken {
                KeychainHelper.save(refreshToken, key: "refreshToken")
            }
            isConnected = KeychainHelper.load(key: "refreshToken") != nil
            return true
        } catch {
            status = "Spotify通信エラー: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - 再生中トラックの取得

    func startPolling() {
        stopPolling()
        guard isConnected else { return }
        Task { await poll() }
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.poll()
            }
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func poll() async {
        guard isConnected, let token = await validAccessToken() else { return }
        await fetchCurrentlyPlaying(token: token, allowRetry: true)
    }

    private func fetchCurrentlyPlaying(token: String, allowRetry: Bool) async {
        var request = URLRequest(url: URL(string: "https://api.spotify.com/v1/me/player/currently-playing")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return }
            switch http.statusCode {
            case 204:
                track = nil
                status = "再生中の曲がありません"
            case 401 where allowRetry:
                accessToken = nil
                tokenExpiry = nil
                if let newToken = await validAccessToken() {
                    await fetchCurrentlyPlaying(token: newToken, allowRetry: false)
                }
            case 200:
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                let playing = try decoder.decode(CurrentlyPlaying.self, from: data)
                guard let item = playing.item else {
                    track = nil
                    status = "再生中の曲がありません"
                    return
                }
                let newTrack = TrackInfo(
                    id: item.id ?? item.name,
                    title: item.name,
                    artist: item.artists?.map(\.name).joined(separator: ", ") ?? "",
                    albumName: item.album?.name ?? "",
                    artworkURL: item.album?.images?.first.flatMap { URL(string: $0.url) },
                    durationMs: item.durationMs,
                    progressMs: playing.progressMs ?? 0,
                    isPlaying: playing.isPlaying,
                    fetchedAt: Date()
                )
                let trackChanged = track?.id != newTrack.id
                track = newTrack
                status = newTrack.isPlaying ? "Spotify再生中" : "Spotify一時停止中"
                if trackChanged {
                    await loadArtwork(for: newTrack)
                    await checkLiked(trackID: newTrack.id)
                }
            default:
                status = "Spotify取得エラー (\(http.statusCode))"
            }
        } catch {
            status = "Spotify通信エラー"
        }
    }


    // MARK: - 再生操作

    func play() async { await playerCommand(method: "PUT", path: "/me/player/play") }
    func pause() async { await playerCommand(method: "PUT", path: "/me/player/pause") }
    func next() async { await playerCommand(method: "POST", path: "/me/player/next") }
    func previous() async { await playerCommand(method: "POST", path: "/me/player/previous") }

    func seek(positionMs: Int) async {
        await playerCommand(method: "PUT", path: "/me/player/seek?position_ms=\(max(0, positionMs))")
    }

    /// 指定した曲を再生する。アクティブなデバイスがなければ利用可能なデバイスを探し、
    /// それもなければSpotifyアプリでその曲を開く。
    func playTrack(id: String) async -> String {
        let body: [String: Any] = ["uris": ["spotify:track:\(id)"]]
        let code = await playerCommand(method: "PUT", path: "/me/player/play", body: body)
        switch code {
        case 200, 202, 204:
            return "再生を開始しました"
        case 404:
            if let deviceID = await firstAvailableDeviceID() {
                let retry = await playerCommand(
                    method: "PUT",
                    path: "/me/player/play?device_id=\(deviceID)",
                    body: body)
                if [200, 202, 204].contains(retry) {
                    return "再生を開始しました"
                }
            }
            if let url = URL(string: "spotify:track:\(id)") {
                await UIApplication.shared.open(url)
                return "Spotifyアプリで開きました"
            }
            return "再生デバイスが見つかりません"
        case 403:
            return "操作には再接続が必要です（設定から接続し直してください）"
        case -1:
            return "Spotifyに接続されていません"
        default:
            return "再生できませんでした（\(code)）"
        }
    }

    private func firstAvailableDeviceID() async -> String? {
        guard isConnected, let token = await validAccessToken(),
              let url = URL(string: "https://api.spotify.com/v1/me/player/devices") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let devices = json["devices"] as? [[String: Any]] else { return nil }
        let available = devices.filter { ($0["is_restricted"] as? Bool) != true }
        let preferred = available.first { ($0["is_active"] as? Bool) == true } ?? available.first
        return preferred?["id"] as? String
    }

    @discardableResult
    private func playerCommand(method: String, path: String,
                               body: [String: Any]? = nil) async -> Int {
        guard isConnected, let token = await validAccessToken(),
              let url = URL(string: "https://api.spotify.com/v1" + path) else { return -1 }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return -2 }
            switch http.statusCode {
            case 200, 202, 204:
                try? await Task.sleep(nanoseconds: 700_000_000)
                await poll()
            case 403:
                status = "操作には再接続が必要です（設定から接続し直してください）"
            case 404:
                status = "再生デバイスが見つかりません（Spotifyで再生を始めてください）"
            default:
                status = "Spotify操作エラー (\(http.statusCode))"
            }
            return http.statusCode
        } catch {
            status = "Spotify通信エラー"
            return -2
        }
    }

    // MARK: - お気に入り

    private func checkLiked(trackID: String) async {
        likedTrackID = trackID
        isLiked = nil
        guard isConnected, let token = await validAccessToken() else { return }
        // 新しいライブラリAPIを先に試し、駄目なら旧APIへ
        let paths = [
            "/me/library/contains?uris=spotify:track:\(trackID)",
            "/me/tracks/contains?ids=\(trackID)"
        ]
        for path in paths {
            guard let url = URL(string: "https://api.spotify.com/v1" + path) else { continue }
            var request = URLRequest(url: url)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse, http.statusCode == 200,
               let flags = try? JSONDecoder().decode([Bool].self, from: data),
               let first = flags.first {
                if likedTrackID == trackID {
                    isLiked = first
                }
                return
            }
        }
    }

    func toggleLike() async {
        guard let track, isConnected, let token = await validAccessToken() else { return }
        let liked = isLiked ?? false
        let method = liked ? "DELETE" : "PUT"
        let paths = [
            "/me/library?uris=spotify:track:\(track.id)",
            "/me/tracks?ids=\(track.id)"
        ]
        for path in paths {
            guard let url = URL(string: "https://api.spotify.com/v1" + path) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let (_, response) = try? await URLSession.shared.data(for: request),
               let http = response as? HTTPURLResponse {
                if [200, 201, 204].contains(http.statusCode) {
                    isLiked = !liked
                    return
                }
                if http.statusCode == 403 {
                    status = "お気に入り操作には再接続が必要です"
                    return
                }
            }
        }
        status = "お気に入り操作に失敗しました"
    }

    private func loadArtwork(for track: TrackInfo) async {
        artworkTrackID = track.id
        guard let url = track.artworkURL else {
            artwork = nil
            artworkTint = nil
            return
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard artworkTrackID == track.id, let image = UIImage(data: data) else { return }
            artwork = image
            if let color = image.averageColor() {
                let light = SIMD3<Float>(
                    Float(min(0.92, color.r * 0.85 + 0.10)),
                    Float(min(0.92, color.g * 0.85 + 0.10)),
                    Float(min(0.92, color.b * 0.85 + 0.10))
                )
                let deep = SIMD3<Float>(
                    Float(color.r * 0.20 + 0.008),
                    Float(color.g * 0.20 + 0.008),
                    Float(color.b * 0.20 + 0.012)
                )
                artworkTint = (deep: deep, light: light)
            }
        } catch {
            // ジャケット取得失敗は致命的ではないので無視する
        }
    }

    // MARK: - PKCE ユーティリティ

    private static func makeCodeVerifier(length: Int = 64) -> String {
        let characters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return String(bytes.map { characters[Int($0) % characters.count] })
    }

    private static func codeChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func formEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

private struct TokenResponse: Decodable {
    let accessToken: String
    let expiresIn: Int
    let refreshToken: String?
}

private struct CurrentlyPlaying: Decodable {
    let isPlaying: Bool
    let progressMs: Int?
    let item: Item?

    struct Item: Decodable {
        let id: String?
        let name: String
        let durationMs: Int
        let artists: [Artist]?
        let album: Album?
    }

    struct Artist: Decodable {
        let name: String
    }

    struct Album: Decodable {
        let name: String?
        let images: [Image]?
    }

    struct Image: Decodable {
        let url: String
    }
}

final class AuthPresentationProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        return windows.first { $0.isKeyWindow } ?? windows.first ?? ASPresentationAnchor()
    }
}

extension UIImage {
    /// 1x1に縮小して平均色を求める
    func averageColor() -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let cgImage,
              let context = CGContext(
                data: &pixel,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (CGFloat(pixel[0]) / 255, CGFloat(pixel[1]) / 255, CGFloat(pixel[2]) / 255)
    }
}
