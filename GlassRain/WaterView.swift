import SwiftUI
import MetalKit

/// 水面の描画パラメータ。背景（ジャケット／写真／プリセット）と色合い。
struct WaterAppearance {
    var image: UIImage?
    var deep: SIMD3<Float>
    var light: SIMD3<Float>
    var glow: SIMD3<Float>
    var glowY: Float
    var glowStrength: Float
    /// trueなら画像全体が見える配置（ジャケット用）、falseなら画面いっぱいに拡大
    var fitContain: Bool = false
    /// ジャケットの上下位置（画面高さに対する割合、正で上へ）
    var imageOffsetY: Float = 0

    static let standard = WaterAppearance(
        image: nil,
        deep: SIMD3(0.012, 0.085, 0.105),
        light: SIMD3(0.075, 0.42, 0.45),
        glow: SIMD3(0.35, 0.85, 0.85),
        glowY: 0.78,
        glowStrength: 0.35
    )
}

/// Metalシェーダーで水面を描くビュー。
/// 波紋は解析的な波の重ね合わせで、背景（ジャケット・写真・プリセット景色）を
/// 屈折させて映すことで「本物の水面」の質感を作る。
struct WaterView: UIViewRepresentable {
    var engine: RippleEngine
    var appearance: WaterAppearance
    /// フォアグラウンド復帰のたびに増える。描画再開の合図に使う
    var resumeToken: Int = 0

    func makeCoordinator() -> Renderer {
        Renderer(engine: engine)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.colorPixelFormat = .bgra8Unorm
        view.preferredFramesPerSecond = 60
        view.isOpaque = true
        view.backgroundColor = .black
        view.delegate = context.coordinator
        context.coordinator.setup(view: view)
        context.coordinator.appearance = appearance
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.appearance = appearance
        // バックグラウンド復帰後に描画が止まったままになる環境への対策
        if uiView.isPaused {
            uiView.isPaused = false
        }
        uiView.enableSetNeedsDisplay = false
    }

    final class Renderer: NSObject, MTKViewDelegate {
        private let engine: RippleEngine
        var appearance: WaterAppearance = .standard {
            didSet { updateTextureIfNeeded() }
        }

        private var device: MTLDevice?
        private var commandQueue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var sampler: MTLSamplerState?
        private var texture: MTLTexture?
        private var dummyTexture: MTLTexture?
        private var currentImageID: ObjectIdentifier?
        private var startTime = CACurrentMediaTime()
        // 色は急に変えず、少しずつ寄せる
        private var shownDeep = WaterAppearance.standard.deep
        private var shownLight = WaterAppearance.standard.light
        private var shownGlow = WaterAppearance.standard.glow

        init(engine: RippleEngine) {
            self.engine = engine
        }

        func setup(view: MTKView) {
            guard let device = view.device else { return }
            self.device = device
            commandQueue = device.makeCommandQueue()

            let samplerDescriptor = MTLSamplerDescriptor()
            samplerDescriptor.minFilter = .linear
            samplerDescriptor.magFilter = .linear
            samplerDescriptor.mipFilter = .linear
            samplerDescriptor.sAddressMode = .clampToEdge
            samplerDescriptor.tAddressMode = .clampToEdge
            sampler = device.makeSamplerState(descriptor: samplerDescriptor)

            let dummyDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
            dummyDescriptor.usage = .shaderRead
            dummyTexture = device.makeTexture(descriptor: dummyDescriptor)

            do {
                let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: "vertex_main")
                descriptor.fragmentFunction = library.makeFunction(name: "fragment_main")
                descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                pipeline = nil
            }
            updateTextureIfNeeded()
        }

        private func updateTextureIfNeeded() {
            guard let device else { return }
            guard let image = appearance.image, let cgImage = image.cgImage else {
                texture = nil
                currentImageID = nil
                return
            }
            let id = ObjectIdentifier(image)
            guard id != currentImageID else { return }
            currentImageID = id
            let loader = MTKTextureLoader(device: device)
            texture = try? loader.newTexture(
                cgImage: cgImage,
                options: [
                    MTKTextureLoader.Option.SRGB: false,
                    MTKTextureLoader.Option.generateMipmaps: true
                ]
            )
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let pipeline, let commandQueue,
                  let drawable = view.currentDrawable,
                  let passDescriptor = view.currentRenderPassDescriptor else { return }

            let size = view.drawableSize
            guard size.width > 0, size.height > 0 else { return }
            let aspect = Float(size.width / size.height)
            engine.setAspect(aspect)

            // 色を目標へ少しずつ寄せる
            let lerp: Float = 0.04
            shownDeep += (appearance.deep - shownDeep) * lerp
            shownLight += (appearance.light - shownLight) * lerp
            shownGlow += (appearance.glow - shownGlow) * lerp

            let now = CACurrentMediaTime()
            let time = Float(now - startTime)
            let ripples = engine.snapshot(now: now)

            // 背景画像を画面いっぱいに敷くためのcover変換
            var texScale = SIMD2<Float>(1, 1)
            var texOffset = SIMD2<Float>(0, 0)
            var bgMode: Float = 0
            if let texture {
                let imageAspect = Float(texture.width) / Float(texture.height)
                if appearance.fitContain {
                    // 画像全体が見える配置。余白はシェーダー側で景色グラデーションになる
                    bgMode = 3
                    if imageAspect > aspect {
                        texScale.y = imageAspect / aspect
                        // 正のオフセットで画像を上へ（uvは下原点のため引く）
                        texOffset.y = (1 - texScale.y) / 2 - appearance.imageOffsetY * texScale.y
                    } else {
                        texScale.x = aspect / imageAspect
                        texOffset.x = (1 - texScale.x) / 2
                    }
                } else {
                    bgMode = 1
                    if imageAspect > aspect {
                        texScale.x = aspect / imageAspect
                        texOffset.x = (1 - texScale.x) / 2
                    } else {
                        texScale.y = imageAspect / aspect
                        texOffset.y = (1 - texScale.y) / 2
                    }
                }
            }

            // ユニフォーム配置（シェーダー側の構造体と一致させる）
            var uniforms: [Float] = []
            uniforms += [time, aspect, Float(ripples.count), bgMode]
            uniforms += [shownDeep.x, shownDeep.y, shownDeep.z, 1]
            uniforms += [shownLight.x, shownLight.y, shownLight.z, 1]
            uniforms += [shownGlow.x, shownGlow.y, shownGlow.z, appearance.glowStrength]
            uniforms += [aspect * 0.5, appearance.glowY, 0, 0]
            uniforms += [texScale.x, texScale.y, texOffset.x, texOffset.y]

            var rippleData: [Float] = []
            rippleData.reserveCapacity(256)
            for ripple in ripples {
                rippleData += [ripple.x, ripple.y, Float(now - ripple.start), ripple.strength]
            }
            while rippleData.count < 256 {
                rippleData.append(0)
            }

            guard let commandBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else { return }
            encoder.setRenderPipelineState(pipeline)
            uniforms.withUnsafeBytes { buffer in
                encoder.setFragmentBytes(buffer.baseAddress!, length: buffer.count, index: 0)
            }
            rippleData.withUnsafeBytes { buffer in
                encoder.setFragmentBytes(buffer.baseAddress!, length: buffer.count, index: 1)
            }
            encoder.setFragmentTexture(texture ?? dummyTexture, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            float time;
            float aspect;
            float rippleCount;
            float bgMode;
            float4 tintDeep;
            float4 tintLight;
            float4 glowColor;
            float4 glowParams;
            float4 texTransform;
        };

        struct VertexOut {
            float4 position [[position]];
            float2 uv;
        };

        vertex VertexOut vertex_main(uint vid [[vertex_id]]) {
            float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
            VertexOut out;
            out.position = float4(positions[vid], 0.0, 1.0);
            out.uv = positions[vid] * 0.5 + 0.5;
            return out;
        }

        // 波の高さ・傾き・雨粒の閃きを返す。
        // 画面の4辺に対して鏡像の波源を置くことで、波が縁で反射して戻ってくる。
        float4 waveField(float2 p, float aspect, float time, constant float4 *ripples, int count) {
            float h = 0.0;
            float2 grad = float2(0.0);
            float flash = 0.0;
            // 常に揺れている細かいさざ波
            float a1 = sin(p.x * 14.0 + time * 0.9);
            float b1 = sin(p.y * 11.0 - time * 0.7);
            h += a1 * b1 * 0.0035;
            grad += float2(cos(p.x * 14.0 + time * 0.9) * 14.0 * b1,
                           a1 * cos(p.y * 11.0 - time * 0.7) * 11.0) * 0.0035;
            float ph2 = p.x * 23.0 - time * 1.3 + p.y * 17.0;
            h += sin(ph2) * 0.0022;
            grad += float2(23.0, 17.0) * cos(ph2) * 0.0022;
            float a3 = sin(p.x * 41.0 + time * 1.9);
            float b3 = sin(p.y * 37.0 + time * 1.5);
            h += a3 * b3 * 0.0011;
            grad += float2(cos(p.x * 41.0 + time * 1.9) * 41.0 * b3,
                           a3 * cos(p.y * 37.0 + time * 1.5) * 37.0) * 0.0011;
            for (int i = 0; i < count; i++) {
                float4 r = ripples[i];
                float age = r.z;
                float strength = r.w;
                float radius = age * 0.55;
                float decay = exp(-age * 1.0);
                float2 centers[5] = {
                    r.xy,
                    float2(-r.x, r.y),
                    float2(2.0 * aspect - r.x, r.y),
                    float2(r.x, -r.y),
                    float2(r.x, 2.0 - r.y)
                };
                for (int j = 0; j < 5; j++) {
                    float2 delta = p - centers[j];
                    float dist = max(length(delta), 0.0001);
                    float x = dist - radius;
                    float envelope = exp(-pow(x * 6.0, 2.0));
                    if (envelope < 0.001) { continue; }
                    float s = sin(x * 55.0);
                    float c = cos(x * 55.0);
                    float amp = envelope * decay * strength * 0.016;
                    h += s * amp;
                    grad += (delta / dist) * (55.0 * c - 72.0 * x * s) * amp;
                    if (j == 0) {
                        flash += exp(-dist * 55.0) * exp(-age * 16.0) * strength;
                    }
                }
            }
            return float4(h, grad.x, grad.y, flash);
        }

        fragment float4 fragment_main(VertexOut in [[stage_in]],
                                      constant Uniforms &u [[buffer(0)]],
                                      constant float4 *ripples [[buffer(1)]],
                                      texture2d<float> bgTexture [[texture(0)]],
                                      sampler bgSampler [[sampler(0)]]) {
            float2 uv = in.uv;
            float2 p = float2(uv.x * u.aspect, uv.y);
            int count = int(u.rippleCount);
            float4 field = waveField(p, u.aspect, u.time, ripples, count);
            float2 center = float2(field.x, field.w);
            float2 gradient = field.yz;
            float3 normal = normalize(float3(-gradient.x * 0.85, -gradient.y * 0.85, 1.0));

            // 屈折：波の傾きで背景の見え方をずらす
            float2 duv = uv + normal.xy * 0.055;

            // 景色グラデーション（プリセット背景と、ジャケット配置の余白に使う）
            float2 dp = float2(duv.x * u.aspect, duv.y);
            float3 sceneBg = mix(u.tintDeep.rgb, u.tintLight.rgb, smoothstep(0.05, 1.0, duv.y));
            float glowDist = length(dp - u.glowParams.xy);
            sceneBg += u.glowColor.rgb * exp(-glowDist * glowDist * 2.6) * u.glowColor.a;

            float3 bg = sceneBg;
            if (u.bgMode > 0.5) {
                float2 texUV = duv * u.texTransform.xy + u.texTransform.zw;
                float2 sampleUV = float2(texUV.x, 1.0 - texUV.y);
                float3 imageColor = bgTexture.sample(bgSampler, sampleUV).rgb;
                // 水の色を薄く重ねて一体感を出す
                imageColor = mix(imageColor, u.tintDeep.rgb, 0.16);
                if (u.bgMode > 2.5) {
                    // 画像の範囲内だけ画像を表示し、縁は少しぼかして景色へ溶かす
                    float2 edge = min(texUV, 1.0 - texUV);
                    float inside = smoothstep(-0.004, 0.012, min(edge.x, edge.y));
                    bg = mix(sceneBg, imageColor, inside);
                } else {
                    bg = imageColor;
                }
            }

            // 波の谷は暗く、山は明るく
            bg *= clamp(1.0 + center.x * 2.4, 0.72, 1.30);

            // フレネル反射：傾いた面ほど空の色を映す
            float fresnel = pow(1.0 - normal.z, 2.0);
            float3 color = mix(bg, u.tintLight.rgb * 1.08, fresnel * 0.55);

            // 光の反射（鋭いきらめき＋柔らかい光沢）
            float3 lightDir = normalize(float3(-0.45, 0.55, 0.72));
            float3 halfVec = normalize(lightDir + float3(0.0, 0.0, 1.0));
            float ndh = max(dot(normal, halfVec), 0.0);
            float glint = pow(ndh, 150.0) * 1.15;
            float sheen = pow(ndh, 10.0) * 0.12;
            float3 specColor = mix(float3(1.0), u.glowColor.rgb, 0.35);
            color += specColor * (glint + sheen);

            // 雨粒の閃き
            color += float3(1.0) * center.y * 0.35;

            // 周辺減光
            float vignette = smoothstep(1.25, 0.45, length(uv - 0.5) * 1.6);
            color *= mix(0.78, 1.0, vignette);

            // きらめきが白飛びで潰れないよう、明部だけ緩やかに丸める
            color = color / (1.0 + max(color - 1.0, 0.0) * 0.35);
            // 滑らかなグラデーションの縞（バンディング）を消す微小ディザ
            float grain = fract(sin(dot(uv * float2(1234.5, 987.6),
                                        float2(12.9898, 78.233))) * 43758.5453);
            color += (grain - 0.5) * 0.006;

            return float4(color, 1.0);
        }
        """
    }
}
