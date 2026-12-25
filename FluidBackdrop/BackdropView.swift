import SwiftUI
import MetalKit
import UIKit

/// SwiftUI shell around an MTKView that renders a slowly flowing,
/// blurred, colour-graded version of the chosen image (album-art style).
struct BackdropView: UIViewRepresentable {
    var image: UIImage?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = context.coordinator.renderer.device
        view.delegate = context.coordinator.renderer
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1)
        view.preferredFramesPerSecond = 60
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        if context.coordinator.lastImage !== image {
            context.coordinator.lastImage = image
            context.coordinator.renderer.setImage(image)
        }
    }

    final class Coordinator {
        let renderer = BackdropRenderer()
        var lastImage: UIImage?
    }
}

// MARK: - Renderer

final class BackdropRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let samplerState: MTLSamplerState
    private let dummyTexture: MTLTexture

    private var currentTexture: MTLTexture?
    private var previousTexture: MTLTexture?
    private var crossfadeStart: CFTimeInterval = 0
    private let crossfadeDuration: Double = 0.8
    private let startTime = CACurrentMediaTime()

    // Adaptive colour parameters, recomputed per image.
    private var dim: Float = 0.28
    private var shadowLift: Float = 0.07
    private var proceduralMix: Float = 1.0   // 1 = no image yet, pure procedural
    private var averageColor = SIMD3<Float>(0.10, 0.16, 0.24)

    private struct Uniforms {
        var time: Float
        var aspect: Float
        var crossfade: Float
        var dim: Float
        var shadowLift: Float
        var proceduralMix: Float
        var saturation: Float
        var avgR: Float
        var avgG: Float
        var avgB: Float
        var hasImage: Float
    }

    override init() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            fatalError("Metal is not available on this device")
        }
        self.device = device
        self.commandQueue = queue

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: Self.shaderSource, options: nil)
        } catch {
            fatalError("Shader compile failed: \(error)")
        }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "backdropVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "backdropFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        do {
            pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            fatalError("Pipeline creation failed: \(error)")
        }

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.mipFilter = .linear
        samplerDescriptor.sAddressMode = .mirrorRepeat
        samplerDescriptor.tAddressMode = .mirrorRepeat
        samplerState = device.makeSamplerState(descriptor: samplerDescriptor)!

        let dummyDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        dummyTexture = device.makeTexture(descriptor: dummyDescriptor)!
        var pixel: [UInt8] = [26, 41, 61, 255]
        dummyTexture.replace(region: MTLRegionMake2D(0, 0, 1, 1),
                             mipmapLevel: 0, withBytes: &pixel, bytesPerRow: 4)

        super.init()
    }

    // MARK: Image intake

    func setImage(_ image: UIImage?) {
        previousTexture = currentTexture
        crossfadeStart = CACurrentMediaTime()

        guard let image else {
            currentTexture = nil
            proceduralMix = 1.0
            return
        }

        currentTexture = makeTexture(from: image)
        let stats = analyze(image)
        averageColor = stats.average

        // Adaptive grading so extreme covers still look good:
        // bright covers get dimmed harder, dark covers get more shadow
        // lift, and near-uniform covers (pure black / pure white) get
        // procedural light spots blended in so the flow stays visible.
        let lum = stats.luminance
        if lum > 0.65 {
            dim = 0.28 + Float(min(1, (lum - 0.65) / 0.35)) * 0.27
        } else if lum < 0.15 {
            dim = 0.12
        } else {
            dim = 0.28
        }
        shadowLift = lum < 0.15 ? 0.14 : (lum > 0.65 ? 0.03 : 0.07)

        if stats.stdDev < 0.04 {
            proceduralMix = 0.55
        } else if stats.stdDev < 0.10 {
            proceduralMix = 0.30
        } else {
            proceduralMix = 0.08
        }
    }

    private func makeTexture(from image: UIImage) -> MTLTexture? {
        let size = 256
        guard let pixels = rasterize(image, width: size, height: size) else { return nil }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: true)
        descriptor.usage = [.shaderRead, .renderTarget]
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        pixels.withUnsafeBytes { buffer in
            texture.replace(region: MTLRegionMake2D(0, 0, size, size),
                            mipmapLevel: 0,
                            withBytes: buffer.baseAddress!,
                            bytesPerRow: size * 4)
        }
        if let commandBuffer = commandQueue.makeCommandBuffer(),
           let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            commandBuffer.commit()
        }
        return texture
    }

    private struct ImageStats {
        var average: SIMD3<Float>
        var luminance: Double
        var stdDev: Double
    }

    private func analyze(_ image: UIImage) -> ImageStats {
        let size = 32
        guard let pixels = rasterize(image, width: size, height: size) else {
            return ImageStats(average: averageColor, luminance: 0.3, stdDev: 0.2)
        }
        var r = 0.0, g = 0.0, b = 0.0
        var luminances: [Double] = []
        luminances.reserveCapacity(size * size)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let pr = Double(pixels[i]) / 255
            let pg = Double(pixels[i + 1]) / 255
            let pb = Double(pixels[i + 2]) / 255
            r += pr; g += pg; b += pb
            luminances.append(0.2126 * pr + 0.7152 * pg + 0.0722 * pb)
        }
        let count = Double(size * size)
        let meanLum = luminances.reduce(0, +) / count
        let variance = luminances.reduce(0) { $0 + ($1 - meanLum) * ($1 - meanLum) } / count
        return ImageStats(
            average: SIMD3<Float>(Float(r / count), Float(g / count), Float(b / count)),
            luminance: meanLum,
            stdDev: variance.squareRoot()
        )
    }

    /// Draws the image aspect-fill into an RGBA8 buffer over a dark base,
    /// so transparent artwork never produces dirty edges.
    private func rasterize(_ image: UIImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = pixels.withUnsafeMutableBytes({ buffer in
            CGContext(data: buffer.baseAddress, width: width, height: height,
                      bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: colorSpace, bitmapInfo: bitmapInfo)
        }) else { return nil }

        context.setFillColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        guard let cgImage = image.cgImage else { return pixels }
        let imageAspect = CGFloat(cgImage.width) / CGFloat(cgImage.height)
        let targetAspect = CGFloat(width) / CGFloat(height)
        var drawRect = CGRect(x: 0, y: 0, width: width, height: height)
        if imageAspect > targetAspect {
            let w = CGFloat(height) * imageAspect
            drawRect = CGRect(x: (CGFloat(width) - w) / 2, y: 0, width: w, height: CGFloat(height))
        } else {
            let h = CGFloat(width) / imageAspect
            drawRect = CGRect(x: 0, y: (CGFloat(height) - h) / 2, width: CGFloat(width), height: h)
        }
        context.interpolationQuality = .high
        context.draw(cgImage, in: drawRect)
        return pixels
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let passDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor)
        else { return }

        let now = CACurrentMediaTime()
        let crossfade = Float(min(1, max(0, (now - crossfadeStart) / crossfadeDuration)))
        let size = view.drawableSize
        var uniforms = Uniforms(
            time: Float(now - startTime),
            aspect: Float(size.width / max(size.height, 1)),
            crossfade: crossfade,
            dim: dim,
            shadowLift: shadowLift,
            proceduralMix: proceduralMix,
            saturation: 1.70,
            avgR: averageColor.x,
            avgG: averageColor.y,
            avgB: averageColor.z,
            hasImage: currentTexture == nil ? 0 : 1
        )

        encoder.setRenderPipelineState(pipelineState)
        encoder.setFragmentTexture(currentTexture ?? dummyTexture, index: 0)
        encoder.setFragmentTexture(previousTexture ?? currentTexture ?? dummyTexture, index: 1)
        encoder.setFragmentSamplerState(samplerState, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    // MARK: - Shader

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float time;
        float aspect;
        float crossfade;
        float dim;
        float shadowLift;
        float proceduralMix;
        float saturation;
        float avgR;
        float avgG;
        float avgB;
        float hasImage;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut backdropVertex(uint vertexID [[vertex_id]]) {
        float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        VertexOut out;
        out.position = float4(positions[vertexID], 0.0, 1.0);
        out.uv = positions[vertexID] * 0.5 + 0.5;
        out.uv.y = 1.0 - out.uv.y;
        return out;
    }

    static float hash21(float2 p) {
        p = fract(p * float2(234.34, 435.345));
        p += dot(p, p + 34.23);
        return fract(p.x * p.y);
    }

    static float valueNoise(float2 p) {
        float2 i = floor(p);
        float2 f = fract(p);
        float2 u = f * f * (3.0 - 2.0 * f);
        float a = hash21(i);
        float b = hash21(i + float2(1.0, 0.0));
        float c = hash21(i + float2(0.0, 1.0));
        float d = hash21(i + float2(1.0, 1.0));
        return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
    }

    static float fbm(float2 p) {
        float value = 0.0;
        float amplitude = 0.5;
        for (int i = 0; i < 4; i++) {
            value += amplitude * valueNoise(p);
            p = p * 2.03 + float2(17.3, 9.1);
            amplitude *= 0.5;
        }
        return value;
    }

    static float2 rotate2D(float2 p, float angle) {
        float c = cos(angle);
        float s = sin(angle);
        return float2(p.x * c - p.y * s, p.x * s + p.y * c);
    }

    // One artwork layer: rotated, zoomed, heavily blurred via mip bias.
    static float3 sampleLayer(texture2d<float> tex, sampler s, float2 p,
                              float angle, float zoom, float2 offset) {
        float2 q = rotate2D(p, angle) * zoom + offset;
        float2 uv = q + 0.5;
        return tex.sample(s, uv, bias(1.8)).rgb;
    }

    static float3 renderArtwork(texture2d<float> tex, sampler s, float2 p, float time) {
        // Fold-like domain warp so the image flows like silk.
        float2 warp = float2(
            fbm(p * 1.7 + float2(time * 0.045, 0.0)),
            fbm(p * 1.7 + float2(5.2, 1.3) - float2(0.0, time * 0.038))
        ) - 0.5;
        float2 q = p + warp * 0.38;

        float3 layerA = sampleLayer(tex, s, q,  time * 0.030,        0.62, float2(0.00, 0.00));
        float3 layerB = sampleLayer(tex, s, q, -time * 0.022 + 2.1,  0.78, float2(0.13, -0.09));
        float3 layerC = sampleLayer(tex, s, q,  time * 0.016 + 4.2,  0.50, float2(-0.10, 0.12));
        return layerA * 0.45 + layerB * 0.33 + layerC * 0.22;
    }

    // Procedural drifting light spots, tinted by the artwork average colour.
    static float3 renderProcedural(float2 p, float time, float3 avg) {
        float3 tint = avg;
        float lum = dot(tint, float3(0.2126, 0.7152, 0.0722));
        if (lum < 0.08) {
            tint = float3(0.16, 0.30, 0.48);
        } else {
            tint = clamp(tint * (0.55 / max(lum, 0.001)), 0.0, 1.0);
        }
        float3 paletteA = mix(float3(0.10, 0.45, 0.55), tint, 0.55);
        float3 paletteB = mix(float3(0.55, 0.22, 0.48), tint.bgr, 0.45);
        float3 paletteC = mix(float3(0.65, 0.42, 0.16), tint.grb, 0.40);

        float2 cA = float2(sin(time * 0.11) * 0.45, cos(time * 0.09) * 0.32);
        float2 cB = float2(cos(time * 0.08 + 2.0) * 0.50, sin(time * 0.10 + 1.0) * 0.36);
        float2 cC = float2(sin(time * 0.07 + 4.0) * 0.40, cos(time * 0.12 + 3.0) * 0.30);

        float3 color = float3(0.03, 0.04, 0.06);
        color += paletteA * exp(-dot(p - cA, p - cA) * 2.6) * 0.85;
        color += paletteB * exp(-dot(p - cB, p - cB) * 3.2) * 0.75;
        color += paletteC * exp(-dot(p - cC, p - cC) * 4.0) * 0.55;
        return color;
    }

    fragment float4 backdropFragment(VertexOut in [[stage_in]],
                                     texture2d<float> currentTex [[texture(0)]],
                                     texture2d<float> previousTex [[texture(1)]],
                                     sampler texSampler [[sampler(0)]],
                                     constant Uniforms &u [[buffer(0)]]) {
        float2 p = (in.uv - 0.5) * float2(u.aspect, 1.0);

        float3 color;
        if (u.hasImage > 0.5) {
            float3 current = renderArtwork(currentTex, texSampler, p, u.time);
            float3 previous = renderArtwork(previousTex, texSampler, p, u.time);
            float t = u.crossfade * u.crossfade * (3.0 - 2.0 * u.crossfade);
            color = mix(previous, current, t);
        } else {
            color = float3(0.0);
        }

        float3 procedural = renderProcedural(p, u.time, float3(u.avgR, u.avgG, u.avgB));
        color = mix(color, procedural, u.proceduralMix);

        // Silk fold lighting: ridges of the warp field catch light,
        // valleys fall into shade, which is what makes the folds read.
        float e = 0.035;
        float hx = fbm((p + float2(e, 0.0)) * 1.7 + float2(u.time * 0.045, 0.0))
                 - fbm((p - float2(e, 0.0)) * 1.7 + float2(u.time * 0.045, 0.0));
        float hy = fbm((p + float2(0.0, e)) * 1.7 + float2(5.2, 1.3) - float2(0.0, u.time * 0.038))
                 - fbm((p - float2(0.0, e)) * 1.7 + float2(5.2, 1.3) - float2(0.0, u.time * 0.038));
        float3 foldNormal = normalize(float3(-hx * 6.0, -hy * 6.0, 1.0));
        float3 lightDir = normalize(float3(-0.45, 0.65, 0.75));
        float diffuse = max(dot(foldNormal, lightDir), 0.0);
        float spec = pow(max(dot(reflect(-lightDir, foldNormal), float3(0.0, 0.0, 1.0)), 0.0), 24.0);
        color *= 0.72 + 0.55 * diffuse;
        color += spec * 0.10;

        // Colour grade: saturation, dim, shadow lift, soft highlight cap.
        float lum = dot(color, float3(0.2126, 0.7152, 0.0722));
        color = mix(float3(lum), color, u.saturation);
        color *= (1.0 - u.dim);
        float liftWeight = pow(1.0 - clamp(lum, 0.0, 1.0), 2.0);
        color = mix(color, float3(1.0), u.shadowLift * liftWeight);
        color = mix(color, 0.72 + (color - 0.72) * 0.25,
                    smoothstep(0.72, 0.95, color));

        // Dither to hide 8-bit banding in the gradients.
        float dither = (hash21(in.position.xy) - 0.5) / 255.0;
        color += dither;

        return float4(clamp(color, 0.0, 1.0), 1.0);
    }
    """
}
