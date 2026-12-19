import Foundation
import UIKit

enum BackgroundMode: String, CaseIterable {
    case artwork
    case preset
    case photo

    var label: String {
        switch self {
        case .artwork: return "ジャケット"
        case .preset: return "プリセット"
        case .photo: return "写真"
        }
    }
}

struct BackgroundPreset: Identifiable {
    var id: Int
    var name: String
    var deep: SIMD3<Float>
    var light: SIMD3<Float>
    var glow: SIMD3<Float>
    var glowY: Float
    var glowStrength: Float
}

let backgroundPresets: [BackgroundPreset] = [
    BackgroundPreset(id: 0, name: "深海",
                     deep: SIMD3(0.012, 0.085, 0.105), light: SIMD3(0.075, 0.42, 0.45),
                     glow: SIMD3(0.35, 0.85, 0.85), glowY: 0.78, glowStrength: 0.35),
    BackgroundPreset(id: 1, name: "夕景",
                     deep: SIMD3(0.10, 0.05, 0.14), light: SIMD3(0.85, 0.42, 0.25),
                     glow: SIMD3(1.0, 0.65, 0.35), glowY: 0.62, glowStrength: 0.55),
    BackgroundPreset(id: 2, name: "夜空",
                     deep: SIMD3(0.01, 0.02, 0.06), light: SIMD3(0.10, 0.16, 0.35),
                     glow: SIMD3(0.85, 0.90, 1.0), glowY: 0.85, glowStrength: 0.45),
    BackgroundPreset(id: 3, name: "森",
                     deep: SIMD3(0.02, 0.09, 0.05), light: SIMD3(0.20, 0.50, 0.28),
                     glow: SIMD3(0.75, 0.95, 0.60), glowY: 0.80, glowStrength: 0.35),
    BackgroundPreset(id: 4, name: "桜",
                     deep: SIMD3(0.16, 0.08, 0.12), light: SIMD3(0.92, 0.62, 0.70),
                     glow: SIMD3(1.0, 0.85, 0.88), glowY: 0.75, glowStrength: 0.40),
    BackgroundPreset(id: 5, name: "墨",
                     deep: SIMD3(0.03, 0.03, 0.035), light: SIMD3(0.35, 0.36, 0.38),
                     glow: SIMD3(0.90, 0.90, 0.92), glowY: 0.80, glowStrength: 0.30)
]

/// 水面の背景（ジャケット／プリセット／写真）の選択状態。
final class BackgroundStore: ObservableObject {
    @Published var mode: BackgroundMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: "backgroundMode") }
    }
    @Published var presetIndex: Int {
        didSet { UserDefaults.standard.set(presetIndex, forKey: "backgroundPreset") }
    }
    /// ジャケットの上下位置（画面高さに対する割合、正で上へ）
    @Published var artworkOffsetY: Double {
        didSet { UserDefaults.standard.set(artworkOffsetY, forKey: "artworkOffsetY") }
    }
    @Published private(set) var photoImage: UIImage?
    @Published private(set) var photoTint: (deep: SIMD3<Float>, light: SIMD3<Float>)?

    private var photoURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("background.jpg")
    }

    init() {
        let savedMode = UserDefaults.standard.string(forKey: "backgroundMode")
        mode = BackgroundMode(rawValue: savedMode ?? "") ?? .artwork
        let savedPreset = UserDefaults.standard.integer(forKey: "backgroundPreset")
        presetIndex = min(max(0, savedPreset), backgroundPresets.count - 1)
        artworkOffsetY = min(max(-0.25, UserDefaults.standard.double(forKey: "artworkOffsetY")), 0.25)
        if let data = try? Data(contentsOf: photoURL), let image = UIImage(data: data) {
            photoImage = image
            photoTint = Self.tint(from: image)
        }
    }

    var preset: BackgroundPreset {
        backgroundPresets[min(max(0, presetIndex), backgroundPresets.count - 1)]
    }

    func setPhoto(_ image: UIImage) {
        photoImage = image
        photoTint = Self.tint(from: image)
        mode = .photo
        if let data = image.jpegData(compressionQuality: 0.85) {
            try? data.write(to: photoURL)
        }
    }

    static func tint(from image: UIImage) -> (deep: SIMD3<Float>, light: SIMD3<Float>)? {
        guard let color = image.averageColor() else { return nil }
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
        return (deep, light)
    }
}
