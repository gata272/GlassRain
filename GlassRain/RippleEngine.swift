import Foundation
import QuartzCore

/// 波紋の状態を保持する。UI・ビート検出・描画スレッドから触るのでロックで守る。
/// 座標系はシェーダー側に合わせる: x は 0...aspect、y は 0...1（下が 0）。
final class RippleEngine {
    struct Ripple {
        var x: Float
        var y: Float
        var start: Double // CACurrentMediaTime
        var strength: Float
    }

    static let shared = RippleEngine()

    private let lock = NSLock()
    private var ripples: [Ripple] = []

    /// 水面の色（深い色 / 明るい色）。ジャケットの平均色から差し替える。
    private(set) var targetDeep = SIMD3<Float>(0.012, 0.085, 0.105)
    private(set) var targetLight = SIMD3<Float>(0.075, 0.42, 0.45)

    let defaultDeep = SIMD3<Float>(0.012, 0.085, 0.105)
    let defaultLight = SIMD3<Float>(0.075, 0.42, 0.45)

    func addRipple(x: Float, y: Float, strength: Float) {
        lock.lock()
        ripples.append(Ripple(x: x, y: y, start: CACurrentMediaTime(), strength: strength))
        if ripples.count > 128 {
            ripples.removeFirst(ripples.count - 128)
        }
        lock.unlock()
    }

    /// 描画側が毎フレーム更新する画面の縦横比（幅/高さ）。
    private(set) var currentAspect: Float = 0.5

    func setAspect(_ aspect: Float) {
        lock.lock()
        currentAspect = aspect
        lock.unlock()
    }

    /// ランダムな位置に雨粒を落とす。
    func addRainDrop(strength: Float) {
        lock.lock()
        let aspect = currentAspect
        lock.unlock()
        let margin: Float = 0.08
        let x = Float.random(in: margin...(max(margin + 0.01, aspect - margin)))
        let y = Float.random(in: 0.18...0.92)
        addRipple(x: x, y: y, strength: strength)
    }

    /// 描画用スナップショット。最大48個、古いもの（6.5秒超）は捨てる。反射まで見せるため長めに残す。
    func snapshot(now: Double) -> [Ripple] {
        lock.lock()
        ripples.removeAll { now - $0.start > 6.5 }
        let result = Array(ripples.suffix(48))
        lock.unlock()
        return result
    }

    func setTint(deep: SIMD3<Float>, light: SIMD3<Float>) {
        lock.lock()
        targetDeep = deep
        targetLight = light
        lock.unlock()
    }

    func resetTint() {
        setTint(deep: defaultDeep, light: defaultLight)
    }

    func currentTint() -> (deep: SIMD3<Float>, light: SIMD3<Float>) {
        lock.lock()
        let value = (targetDeep, targetLight)
        lock.unlock()
        return value
    }
}
