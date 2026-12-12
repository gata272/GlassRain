# ガラスの雨 (GlassRain) v1.4 試作

水面のガラスに、タッチの航跡と音楽のビートが雨として落ちるビジュアライザ試作。
マイク方式とSpotify連携の両方を内蔵しています。

## できること

- 水面をなぞると航跡の波紋、タップで大きな波紋（Metalシェーダー描画）
- **マイク方式**: スピーカーで再生した音をマイクで拾い、低音の立ち上がりをビートとして検出して雨を落とす。音声は端末内処理のみで送信・保存なし
- **Spotify連携**: 再生中の曲名・アーティスト・ジャケット・再生位置を表示し、水面の色をジャケットの平均色に合わせる。読み取り専用なので無料アカウントで可
- Spotify再生中かつマイクOFFのときは自動の雨（ビート同期ではない。ビート位置はSpotify APIから取得できないため）

## ビルド

GitHub Actions（`.github/workflows/build.yml`）で未署名IPAをビルドします。
GHUploaderでこのフォルダの中身をリポジトリにアップロードしてください。

## Spotify連携の準備（初回のみ）

※2026年2月以降、Development Modeアプリの作成・運用にはアプリ所有者のSpotify Premiumが必須です。Premiumがない場合、Spotify連携は使えません（マイク方式は単体で完結します）。

1. https://developer.spotify.com/dashboard でアプリを作成
2. Redirect URI に `glassrain://callback` を追加
3. アプリの設定画面（歯車）に Client ID を貼り付け、「Spotifyに接続」でログイン

Client Secretは使いません（PKCE方式）。トークンはKeychainに保存されます。

## 実機確認ポイント

- LiveContainer経由でマイク許可ダイアログが出るか（許可はLiveContainer名義）
- Spotify再生中にマイクをONにしても再生が止まらないか
- ビート検出の感度（設定画面のスライダーで調整可）
- Spotifyログインが完了して曲情報が表示されるか

## 構成

- `GlassRain/WaterView.swift` — Metal水面シェーダー（実行時コンパイル）
- `GlassRain/RippleEngine.swift` — 波紋と色の状態
- `GlassRain/BeatDetector.swift` — マイク入力とビート検出
- `GlassRain/SpotifyClient.swift` — PKCE認証と再生中トラック取得
- `GlassRain/ContentView.swift` — 画面と設定

## v1.1 変更点

- アプリを開くとSpotifyの曲が止まる問題への対策：起動時にambient（他アプリと混ざる）セッションを設定し、マイク使用中はplayAndRecord + mixWithOthersに変更。バックグラウンドに回ったらマイクとセッションを解放する。

## v1.2 変更点

- マイク開始がエラー2003329396（unspecified）で失敗する問題への対策：セッション設定の組み合わせ3方式を順に試し、最後はAVAudioRecorderメータリング方式にフォールバック。エンジンは毎回作り直し、タップ形式はハードウェア形式のまま受ける。失敗時は必ずambientセッションに戻して他アプリの音楽を止めない。状態表示に成功した方式／失敗した方式とエラーコードを出す。

## v1.3 変更点

- 全方式失敗（A/B/C:2003329396、D:-1002）を受けて追加対策：起動時のambientセッション有効化を廃止、カテゴリ変更前に必ず無効化、エンジンは入力をミキサー（音量0）にも接続、AVCaptureSession方式（方式E）を追加、失敗時に利用可能入力数と現在のルートを状態表示に付記。

## v1.4 変更点

- 実機確認で判明：LiveContainerのマルチタスクモードがONだとマイクが起動しない（OFFで動作）。また、イヤホン使用中にマイクをONにするとSpotifyが止まる問題への対策として、入力を内蔵マイクに固定し、Bluetooth出力（A2DP）を維持するオプションを追加。
