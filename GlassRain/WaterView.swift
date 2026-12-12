import SwiftUI
import MetalKit
import QuartzCore

/// Metalシェーダーで描く水面。波紋は解析的に計算する（シミュレーション不要）。
struct WaterView: UIViewRepresentable {
    func makeCoordinator() -> WaterRenderer {
        WaterRenderer()
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.delegate = context.coordinator
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.clearColor = MTLClearColor(red: 0.012, green: 0.085, blue: 0.105, alpha: 1)
        view.isUserInteractionEnabled = false
        context.coordinator.setup(device: view.device)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}
}

final class WaterRenderer: NSObject, MTKViewDelegate {
    private var commandQueue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private let epoch = CACurrentMediaTime()
    private var currentDeep = RippleEngine.shared.defaultDeep
    private var currentLight = RippleEngine.shared.defaultLight

    func setup(device: MTLDevice?) {
        guard let device else { return }
        commandQueue = device.makeCommandQueue()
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
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let commandQueue,
              let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else { return }
        let size = view.drawableSize
        let aspect = size.height > 0 ? Float(size.width / size.height) : 0.5
        RippleEngine.shared.setAspect(aspect)

        guard let pipeline else {
            // シェーダーが作れなかった場合は単色で塗るだけ
            if let buffer = commandQueue.makeCommandBuffer(),
               let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor) {
                encoder.endEncoding()
                buffer.present(drawable)
                buffer.commit()
            }
            return
        }

        let now = CACurrentMediaTime()
        let ripples = RippleEngine.shared.snapshot(now: now)
        let tint = RippleEngine.shared.currentTint()
        currentDeep += (tint.deep - currentDeep) * 0.035
        currentLight += (tint.light - currentLight) * 0.035

        var header: [Float] = [
            Float(now - epoch), aspect, Float(ripples.count), 0,
            currentDeep.x, currentDeep.y, currentDeep.z, 1,
            currentLight.x, currentLight.y, currentLight.z, 1
        ]
        var rippleData = [Float](repeating: 0, count: 64 * 4)
        for (index, ripple) in ripples.enumerated() {
            rippleData[index * 4 + 0] = ripple.x
            rippleData[index * 4 + 1] = ripple.y
            rippleData[index * 4 + 2] = Float(now - ripple.start)
            rippleData[index * 4 + 3] = ripple.strength
        }

        guard let buffer = commandQueue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&header, length: header.count * MemoryLayout<Float>.size, index: 0)
        encoder.setFragmentBytes(&rippleData, length: rippleData.count * MemoryLayout<Float>.size, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Header {
        float time;
        float aspect;
        float rippleCount;
        float pad;
        float4 tintDeep;
        float4 tintLight;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut vertex_main(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        VertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        out.uv = pos[vid] * 0.5 + 0.5;
        return out;
    }

    static float waveHeight(float2 p, float time, constant float4 *ripples, int count) {
        float h = 0.0;
        h += sin(p.x * 9.0 + time * 0.7) * sin(p.y * 7.0 - time * 0.55) * 0.012;
        h += sin((p.x + p.y) * 14.0 - time * 0.9) * 0.006;
        for (int i = 0; i < count; i++) {
            float4 r = ripples[i];
            float age = r.z;
            if (age < 0.0 || age > 4.5) { continue; }
            float dist = length(p - r.xy);
            float radius = age * 0.42;
            float ring = exp(-abs(dist - radius) * 22.0);
            float wave = sin((dist - radius) * 90.0);
            float decay = exp(-age * 1.15) * exp(-dist * 1.1);
            h += wave * ring * decay * r.w * 0.045;
        }
        return h;
    }

    fragment float4 fragment_main(VertexOut in [[stage_in]],
                                  constant Header &header [[buffer(0)]],
                                  constant float4 *ripples [[buffer(1)]]) {
        float2 uv = in.uv;
        float2 p = float2(uv.x * header.aspect, uv.y);
        int count = int(header.rippleCount);
        float eps = 0.006;
        float h  = waveHeight(p, header.time, ripples, count);
        float hx = waveHeight(p + float2(eps, 0.0), header.time, ripples, count);
        float hy = waveHeight(p + float2(0.0, eps), header.time, ripples, count);
        float2 grad = float2(hx - h, hy - h) / eps;
        float3 normal = normalize(float3(-grad.x * 0.55, -grad.y * 0.55, 1.0));

        float2 duv = uv + normal.xy * 0.045;
        float3 base = mix(header.tintDeep.rgb, header.tintLight.rgb, smoothstep(0.0, 1.05, duv.y));
        float glow = exp(-length((duv - float2(0.5, 0.78)) * float2(1.4, 1.0)) * 2.6);
        base += header.tintLight.rgb * glow * 0.35;

        float3 lightDir = normalize(float3(-0.45, 0.65, 0.62));
        float facing = max(dot(normal, lightDir), 0.0);
        float spec = pow(facing, 90.0);
        float sheen = pow(facing, 8.0) * 0.10;

        float3 color = base + spec * 0.85 + sheen;
        float vig = smoothstep(1.25, 0.45, length(uv - 0.5) * 1.35);
        color *= mix(0.72, 1.0, vig);
        return float4(color, 1.0);
    }
    """
}
