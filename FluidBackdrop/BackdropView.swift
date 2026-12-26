import SwiftUI
import MetalKit
import UIKit

/// SwiftUI shell around an MTKView that renders the chosen image as a
/// slowly flowing, folded album-art backdrop.
///
/// Pipeline (three passes, all render passes):
///   1. Composite — three rotating artwork quads drawn instanced into a
///      quarter-resolution rgba16Float texture, opaque overwrite.
///   2. Blur — separable Gaussian, horizontal then vertical, same size,
///      out-of-bounds taps read as zero so alpha decays at the edges.
///   3. Mesh — a 64x64 grid whose vertices breathe between a flat layout
///      and a precomputed fold deformation, sampling the blurred texture
///      and applying the final colour grade.
/// Four-band audio energy (0...1 each) driving pulse/contrast/
/// saturation. Feed from your player's FFT; zero when silent.
struct BackdropAudioLevels: Equatable {
    var bass: Double = 0
    var lowMid: Double = 0
    var midHigh: Double = 0
    var presence: Double = 0
    static let zero = BackdropAudioLevels()
}

/// User-adjustable rendering parameters (settings page).
struct BackdropSettings: Equatable, Codable {
    var flowSpeed: Double = 1.0          // 流动速度倍率
    var alwaysFold: Bool = true          // 每次融合必须出现明显褶皱
    var foldIntensity: Double = 1.04      // 褶皱强度
    var blurScale: Double = 0.70         // 模糊程度
    var saturation: Double = 1.80        // 饱和度
    var dimAmount: Double = 0.30         // 压暗
    var shadowLift: Double = 0.08        // 暗部抬升
    var musicRhythm: Bool = true         // 音乐律动开关
    var blackCoverPriority: Double = 0.7 // 黑色封面优先程度 0...1
    var blackCoverColorPercent: Double = 70 // 黑封面中其他颜色渲染百分比
}

struct BackdropView: UIViewRepresentable {
    var image: UIImage?
    var isPlaying: Bool = true
    var audioLevels: BackdropAudioLevels = .zero
    var settings: BackdropSettings = BackdropSettings()

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = context.coordinator.renderer.device
        view.delegate = context.coordinator.renderer
        view.colorPixelFormat = .rgba16Float
        (view.layer as? CAMetalLayer)?.colorspace =
            CGColorSpace(name: CGColorSpace.extendedSRGB)
        view.framebufferOnly = true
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
        context.coordinator.renderer.setPlaying(isPlaying, view: uiView)
        context.coordinator.renderer.setAudioLevels(audioLevels)
        context.coordinator.renderer.settings = settings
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
    private let compositePipeline: MTLRenderPipelineState
    private let blurPipeline: MTLRenderPipelineState
    private let meshPipeline: MTLRenderPipelineState
    private let samplerState: MTLSamplerState
    private let blurSamplerState: MTLSamplerState
    private let fallbackTexture: MTLTexture

    private var currentTexture: MTLTexture
    private var previousTexture: MTLTexture
    private var crossfadeStart: CFTimeInterval = 0
    private var hasSetImage = false
    private let crossfadeDuration: Double = 0.8
    // Simulation clock integrated per frame (dt clamped), starting at
    // morph 0.86 so the first image already shows a strong fold.
    private var simTime: Double = 0
    private var lastFrameTime: CFTimeInterval?
    // Playback / power state. When paused, motion eases out, the fold
    // relaxes open, blur grows, and rendering stops entirely once
    // settled so an idle backdrop costs no GPU time.
    private var isPlaying = true
    private var motionVelocity: Double = 1
    private var settledFrames = 0
    private weak var metalView: MTKView?
    // Audio envelopes (three-stage: lowpass+gate, leaky peak hold,
    // asymmetric follow).
    var settings = BackdropSettings()
    // Cover analysis for black-cover handling.
    private var coverDarkness: Double = 0   // 0 bright ... 1 black
    private var coverColorfulness: Double = 0
    private var audioTarget = BackdropAudioLevels.zero
    private var audioLowpass = BackdropAudioLevels.zero
    private var audioPeak = BackdropAudioLevels.zero
    private var audioFollow = BackdropAudioLevels.zero

    func setPlaying(_ playing: Bool, view: MTKView) {
        metalView = view
        if playing != isPlaying {
            isPlaying = playing
            settledFrames = 0
        }
        if playing && view.isPaused {
            view.isPaused = false
        }
    }

    func setAudioLevels(_ levels: BackdropAudioLevels) {
        audioTarget = levels
    }

    // Intermediate quarter-resolution textures (composite + blur ping-pong).
    private var intermediateA: MTLTexture?
    private var intermediateB: MTLTexture?
    private var intermediateSize = CGSize.zero

    // Fold mesh: six precomputed deformation variants, rotated at each
    // breathing valley.
    private var gridBuffers: [MTLBuffer] = []
    private var gridIndexBuffer: MTLBuffer?
    private var gridAspect: Double = 0
    private var gridVariant = Int.random(in: 0...5)
    private var previousMorphDelta: Double = 0

    private struct CompositeUniforms {
        var time: Float
        var aspect: Float
        var crossfade: Float
        var contrast: Float = 1
        var saturation: Float = 1.80
        var pad0: Float = 0
        var pad1: Float = 0
        var pad2: Float = 0
    }

    private struct LayerUniform {
        var angle: Float
        var scale: Float
        var offsetX: Float
        var offsetY: Float
    }

    private struct BlurUniforms {
        var directionX: Float
        var directionY: Float
        var texelX: Float
        var texelY: Float
        var sigma: Float
        var pad0: Float = 0
        var pad1: Float = 0
        var pad2: Float = 0
    }

    private struct MeshUniforms {
        var morph: Float
        var pad0: Float = 0
        var pad1: Float = 0
        var pad2: Float = 0
    }

    private struct GridVertex {
        var a: SIMD2<Float>
        var b: SIMD2<Float>
        var uv: SIMD2<Float>
    }

    override init() {
        NSLog("BackdropRenderer init start")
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

        func makePipeline(vertex: String, fragment: String,
                          format: MTLPixelFormat) -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: vertex)
            descriptor.fragmentFunction = library.makeFunction(name: fragment)
            descriptor.colorAttachments[0].pixelFormat = format
            do {
                return try device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                fatalError("Pipeline creation failed: \(error)")
            }
        }

        compositePipeline = makePipeline(vertex: "compositeVertex",
                                         fragment: "compositeFragment",
                                         format: .rgba16Float)
        blurPipeline = makePipeline(vertex: "fullscreenVertex",
                                    fragment: "blurFragment",
                                    format: .rgba16Float)
        meshPipeline = makePipeline(vertex: "meshVertex",
                                    fragment: "meshFragment",
                                    format: .rgba16Float)

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.mipFilter = .notMipmapped
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        samplerState = device.makeSamplerState(descriptor: samplerDescriptor)!
        samplerDescriptor.sAddressMode = .clampToZero
        samplerDescriptor.tAddressMode = .clampToZero
        blurSamplerState = device.makeSamplerState(descriptor: samplerDescriptor)!

        fallbackTexture = Self.makeFallbackTexture(device: device)
        currentTexture = fallbackTexture
        previousTexture = fallbackTexture

        super.init()
        NSLog("BackdropRenderer init done")
    }

    // MARK: Image intake

    private func analyzeCover(_ image: UIImage?) {
        guard let image, let cg = image.cgImage else {
            coverDarkness = 0; coverColorfulness = 0; return
        }
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        var lumSum = 0.0, satSum = 0.0
        for i in 0..<(side * side) {
            let r = Double(pixels[i * 4]) / 255
            let g = Double(pixels[i * 4 + 1]) / 255
            let b = Double(pixels[i * 4 + 2]) / 255
            lumSum += 0.2126 * r + 0.7152 * g + 0.0722 * b
            satSum += max(r, g, b) - min(r, g, b)
        }
        let avgLum = lumSum / Double(side * side)
        coverDarkness = min(max(1 - avgLum / 0.35, 0), 1)
        coverColorfulness = min(satSum / Double(side * side) / 0.4, 1)
    }

    func setImage(_ image: UIImage?) {
        analyzeCover(image)
        previousTexture = currentTexture
        // First image appears immediately, later ones crossfade.
        crossfadeStart = hasSetImage ? simTime : simTime - crossfadeDuration
        hasSetImage = true
        if let image, let texture = makeArtworkTexture(from: image) {
            currentTexture = texture
        } else {
            currentTexture = fallbackTexture
        }
    }

    private func makeArtworkTexture(from image: UIImage) -> MTLTexture? {
        let size = 256
        guard let pixels = rasterize(image, width: size, height: size) else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        pixels.withUnsafeBytes { buffer in
            texture.replace(region: MTLRegionMake2D(0, 0, size, size),
                            mipmapLevel: 0,
                            withBytes: buffer.baseAddress!,
                            bytesPerRow: size * 4)
        }
        return texture
    }

    /// Procedural deep rock-grey artwork with two soft light spots, used
    /// before any image is chosen (and when image loading fails) so the
    /// backdrop never renders pure black.
    private static func makeFallbackTexture(device: MTLDevice) -> MTLTexture {
        let size = 64
        var pixels = [UInt8](repeating: 255, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let u = Double(x) / Double(size - 1)
                let v = Double(y) / Double(size - 1)
                var r = 0.08, g = 0.10, b = 0.14
                let d1 = (u - 0.28) * (u - 0.28) + (v - 0.34) * (v - 0.34)
                let s1 = exp(-d1 / 0.24)
                r += 0.07 * s1; g += 0.08 * s1; b += 0.13 * s1
                let d2 = (u - 0.74) * (u - 0.74) + (v - 0.68) * (v - 0.68)
                let s2 = exp(-d2 / 0.28)
                r += 0.05 * s2; g += 0.09 * s2; b += 0.12 * s2
                let i = (y * size + x) * 4
                pixels[i]     = UInt8(min(1, r) * 255)
                pixels[i + 1] = UInt8(min(1, g) * 255)
                pixels[i + 2] = UInt8(min(1, b) * 255)
                pixels[i + 3] = 255
            }
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: false)
        descriptor.usage = .shaderRead
        let texture = device.makeTexture(descriptor: descriptor)!
        pixels.withUnsafeBytes { buffer in
            texture.replace(region: MTLRegionMake2D(0, 0, size, size),
                            mipmapLevel: 0,
                            withBytes: buffer.baseAddress!,
                            bytesPerRow: size * 4)
        }
        return texture
    }

    /// Draws the image stretched into an sRGB RGBA8 buffer over a dark
    /// base. sRGB matters: on wide-gamut phones DeviceRGB is Display P3,
    /// which would shift every cover's colours before the shader (which
    /// works in sRGB perceptual space) ever sees them. Orientation is
    /// honoured by drawing the UIImage rather than its raw CGImage.
    private func rasterize(_ image: UIImage, width: Int, height: Int) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = pixels.withUnsafeMutableBytes({ buffer in
            CGContext(data: buffer.baseAddress, width: width, height: height,
                      bitsPerComponent: 8, bytesPerRow: width * 4,
                      space: colorSpace, bitmapInfo: bitmapInfo)
        }) else { return nil }

        context.setFillColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        // Normalise orientation and colour space first, then stretch
        // the resulting CGImage into the sRGB buffer.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        format.preferredRange = .standard
        let normalized = UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height), format: format
        ).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        if let cgImage = normalized.cgImage {
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    // MARK: Intermediate textures

    private func ensureIntermediates(drawableSize: CGSize) {
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }
        var w = max(64, Int(drawableSize.width) / 4)
        var h = max(64, Int(drawableSize.height) / 4)
        let longEdge = max(w, h)
        if longEdge > 256 {
            let scale = 256.0 / Double(longEdge)
            w = max(64, Int((Double(w) * scale).rounded()))
            h = max(64, Int((Double(h) * scale).rounded()))
        }
        let size = CGSize(width: w, height: h)
        guard size != intermediateSize else { return }
        intermediateSize = size

        func makeTexture() -> MTLTexture? {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: Int(size.width), height: Int(size.height),
                mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            return device.makeTexture(descriptor: descriptor)
        }
        intermediateA = makeTexture()
        intermediateB = makeTexture()
    }

    private func passDescriptor(for texture: MTLTexture) -> MTLRenderPassDescriptor {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store
        descriptor.colorAttachments[0].clearColor =
            MTLClearColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1)
        return descriptor
    }

    // MARK: Fold mesh generation

    /// Deforms one B-base point for a fold variant. Coordinates are in
    /// "screen" space where the visible rect is [0,1]^2 and the B base
    /// spans [-0.14, 1.14]^2, so folds flow off the edges instead of
    /// being pinned at the border. Each variant defines a ridge curve;
    /// material is pinched toward it, compressed along it, sheared
    /// along it, then swirled by a Gaussian vortex.
    private static func foldPoint(variant: Int, x: Double, y: Double) -> (Double, Double) {
        let cx = x - 0.5
        let cy = y - 0.5
        let root2 = sqrt(2.0)

        // Ridge frame: s across the ridge, t along it; ridge value sc(t),
        // focus F(t) in [0,1] peaking where the fold is strongest.
        var s: Double, t: Double, sc: Double, focus: Double
        var tau: Double  // along-ridge coordinate used for compression
        switch variant {
        case 0: // diagonal rising
            s = (cx + cy) / root2; t = (cx - cy) / root2; tau = t + 0.10
            sc = -0.15 + 0.33 * cos(1.95 * tau) + 0.12 * sin(1.15 * tau)
            focus = exp(-pow(tau / 0.84, 2))
        case 1: // diagonal falling
            s = (cx - cy) / root2; t = (cx + cy) / root2; tau = t + 0.08
            sc = -0.13 + 0.32 * cos(1.90 * tau) - 0.13 * sin(1.15 * tau)
            focus = exp(-pow(tau / 0.82, 2))
        case 2: // lower bowl: across = y, along = x
            s = y; t = x; tau = x - 0.46
            sc = 0.32 + 0.36 * cos(2.05 * tau) - 0.15 * (x - 0.50)
            focus = exp(-pow(tau / 0.76, 2))
        case 3: // upper dome
            s = y; t = x; tau = x - 0.52
            sc = 0.68 - 0.36 * cos(2.05 * tau) + 0.16 * (0.50 - x)
            focus = exp(-pow(tau / 0.76, 2))
        case 4: // double-focus diagonal
            s = (cx + cy) / root2; t = (cx - cy) / root2; tau = t
            sc = 0.32 * sin(2.15 * t + 0.25) - 0.06 * cos(1.20 * t)
            focus = min(1.0, exp(-pow((t + 0.44) / 0.48, 2))
                           + exp(-pow((t - 0.42) / 0.48, 2)))
        default: // vertical current: across = x, along = y
            s = x; t = y; tau = y - 0.48
            sc = 0.36 + 0.34 * cos(2.15 * tau) - 0.13 * sin(1.35 * tau)
            focus = exp(-pow(tau / 0.82, 2))
        }

        let d = s - sc
        let strength = variant == 4 ? 0.18 + 0.75 * focus
                                    : 0.16 + 0.77 * focus
        // Pinch across the ridge; compress along it (parallel, raw d).
        let s1 = s - strength * d * exp(-pow(d / 0.29, 2))
        var t1: Double
        if variant == 4 {
            t1 = t - 0.16 * sin(2.1 * t) * focus * exp(-pow(d / 0.45, 2))
        } else {
            t1 = t - 0.20 * tau * focus * exp(-pow(d / 0.45, 2))
        }
        // Shear: slide along the ridge as a function of across position.
        let shearSign: Double = (variant == 0 || variant == 2 || variant == 4) ? 1 : -1
        let shearAmount = [0.16, 0.16, 0.15, 0.15, 0.16, 0.16][variant]
        let shearArg: Double
        switch variant {
        case 2: shearArg = (s1 - 0.50) / 0.30
        case 3: shearArg = (s1 - 0.46) / 0.30
        case 5: shearArg = (s1 - 0.48) / 0.30
        default: shearArg = s1 / 0.30
        }
        t1 += shearSign * shearAmount * tanh(shearArg)

        // Back to screen space.
        var qx: Double, qy: Double
        switch variant {
        case 0, 4:
            qx = 0.5 + (s1 + t1) / root2
            qy = 0.5 + (s1 - t1) / root2
        case 1:
            qx = 0.5 + (s1 + t1) / root2
            qy = 0.5 + (t1 - s1) / root2
        case 2, 3:
            qx = t1; qy = s1
        default:
            qx = s1; qy = t1
        }

        // Gaussian vortex around an off-centre pivot.
        let pivots: [(Double, Double, Double, Double)] = [
            (0.38, 0.54, 0.70, 0.65), (0.58, 0.46, -0.70, 0.65),
            (0.48, 0.56, 0.66, 0.66), (0.50, 0.44, -0.66, 0.66),
            (0.44, 0.52, 0.66, 0.68), (0.54, 0.52, 0.74, 0.65),
        ]
        let (pvx, pvy, amp, radius) = pivots[variant]
        let rx = qx - pvx
        let ry = qy - pvy
        let theta = amp * exp(-(rx * rx + ry * ry) / (radius * radius))
        let cosT = cos(theta)
        let sinT = sin(theta)
        qx = pvx + rx * cosT - ry * sinT
        qy = pvy + rx * sinT + ry * cosT
        return (qx, qy)
    }

    /// Builds the six 64x64 grid variants. A spans [-0.02, 1.02]^2;
    /// the B base spans [-0.14, 1.14]^2 and is the fold input, so
    /// morphing expands and crops rather than shrinking. Aspect does
    /// not enter the grid.
    private func ensureGrid(aspect: Double) {
        guard abs(aspect - gridAspect) > 0.001 || gridBuffers.isEmpty else { return }
        gridAspect = aspect

        let cells = 64
        let vertsPerSide = cells + 1

        gridBuffers = (0..<6).map { variant in
            var vertices: [GridVertex] = []
            vertices.reserveCapacity(vertsPerSide * vertsPerSide)
            for row in 0..<vertsPerSide {
                for col in 0..<vertsPerSide {
                    let u = Double(col) / Double(cells)
                    let v = Double(row) / Double(cells)
                    let a = SIMD2<Float>(Float(-0.02 + 1.04 * u),
                                         Float(-0.02 + 1.04 * v))
                    let bx = -0.14 + 1.28 * u
                    let by = -0.14 + 1.28 * v
                    let (qx, qy) = Self.foldPoint(variant: variant, x: bx, y: by)
                    let gx = 2 * u - 1
                    let gy = 2 * v - 1
                    let envelope = (1 - gx * gx) * (1 - gy * gy)
                    let fx = bx + (qx - bx) * envelope
                    let fy = by + (qy - by) * envelope
                    vertices.append(GridVertex(
                        a: a,
                        b: SIMD2<Float>(Float(fx), Float(fy)),
                        uv: SIMD2<Float>(Float(u), Float(v))))
                }
            }
            return device.makeBuffer(
                bytes: vertices,
                length: MemoryLayout<GridVertex>.stride * vertices.count,
                options: .storageModeShared)!
        }

        if gridIndexBuffer == nil {
            var indices: [UInt32] = []
            indices.reserveCapacity(cells * cells * 6)
            for row in 0..<cells {
                for col in 0..<cells {
                    let i0 = UInt32(row * vertsPerSide + col)
                    let i1 = i0 + 1
                    let i2 = i0 + UInt32(vertsPerSide)
                    let i3 = i2 + 1
                    // Checkerboard-alternating diagonals.
                    if (row + col) % 2 == 0 {
                        indices.append(contentsOf: [i0, i2, i1, i1, i2, i3])
                    } else {
                        indices.append(contentsOf: [i0, i2, i3, i0, i3, i1])
                    }
                }
            }
            gridIndexBuffer = device.makeBuffer(
                bytes: indices,
                length: MemoryLayout<UInt32>.stride * indices.count,
                options: .storageModeShared)
        }
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    private var didLogFirstDraw = false

    func draw(in view: MTKView) {
        if !didLogFirstDraw {
            didLogFirstDraw = true
            NSLog("BackdropRenderer first draw, drawableSize=%f x %f",
                  view.drawableSize.width, view.drawableSize.height)
        }
        let drawableSize = view.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }
        ensureIntermediates(drawableSize: drawableSize)
        let aspect = Double(drawableSize.width / drawableSize.height)
        ensureGrid(aspect: aspect)

        guard let drawable = view.currentDrawable,
              let viewPass = view.currentRenderPassDescriptor,
              let texA = intermediateA,
              let texB = intermediateB,
              let indexBuffer = gridIndexBuffer,
              !gridBuffers.isEmpty,
              let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }

        let now = CACurrentMediaTime()
        var dt: Double = 0
        if let last = lastFrameTime {
            dt = min(max(now - last, 0), 0.1)
        }
        lastFrameTime = now
        // Motion velocity eases toward playing/paused (tau 0.28/0.45).
        let velocityTarget: Double = isPlaying ? 1 : 0
        let tau = isPlaying ? 0.28 : 0.45
        if dt > 0 {
            motionVelocity += (velocityTarget - motionVelocity)
                * (1 - exp(-dt / tau))
        }
        let pauseRelax = 1 - motionVelocity
        simTime += dt * motionVelocity * settings.flowSpeed
        let time = simTime

        // Audio envelopes.
        func envelope(_ target: Double, _ lowpass: inout Double,
                      _ peak: inout Double, _ follow: inout Double,
                      peakTau: Double, gate: Double) {
            guard dt > 0 else { return }
            lowpass += (target - lowpass) * (1 - exp(-dt / 0.025))
            let gated = max(0, lowpass - gate) / max(1 - gate, 0.001)
            peak = max(gated, peak * exp(-dt / peakTau))
            let followTau = peak > follow ? 0.008 : 0.12
            follow += (peak - follow) * (1 - exp(-dt / followTau))
        }
        envelope(audioTarget.bass, &audioLowpass.bass, &audioPeak.bass,
                 &audioFollow.bass, peakTau: 0.40, gate: 0.10)
        envelope(audioTarget.lowMid, &audioLowpass.lowMid, &audioPeak.lowMid,
                 &audioFollow.lowMid, peakTau: 0.9, gate: 0)
        envelope(audioTarget.midHigh, &audioLowpass.midHigh, &audioPeak.midHigh,
                 &audioFollow.midHigh, peakTau: 2.5, gate: 0)
        envelope(audioTarget.presence, &audioLowpass.presence, &audioPeak.presence,
                 &audioFollow.presence, peakTau: 0.9, gate: 0)
        func smootherstep(_ x: Double) -> Double {
            let t = min(max(x, 0), 1)
            return t * t * t * (t * (t * 6 - 15) + 10)
        }
        let bassEnergy = smootherstep(audioFollow.bass)
        let midHighEnergy = smootherstep(audioFollow.midHigh)
        let pulseScale = settings.musicRhythm ? 1 + 0.85 * 0.17 * bassEnergy : 1
        let bassContrast = settings.musicRhythm ? 1 + 0.07 * bassEnergy * 0.85 : 1
        let audioSaturation = settings.musicRhythm ? 1.80 + 0.15 * midHighEnergy * 0.85 : 1.80

        // Breathing morph, ~22 s period; switch fold variant at each valley.
        // `--fold-max` (CI screenshots) pins the fold fully formed.
        let morphRaw = 0.5 * (sin(0.285 * time + 0.8) + 1)
        // Morph floor: the fold never fully flattens out.
        let morphFloor = settings.alwaysFold ? 0.35 : 0.0
        let morphBase = morphFloor + (1 - morphFloor) * morphRaw
        let morph = ProcessInfo.processInfo.arguments.contains("--fold-max")
            ? 1.0
            : min(morphBase * settings.foldIntensity, 1.2)
        let morphDelta = cos(0.285 * time + 0.8)
        if previousMorphDelta < 0, morphDelta >= 0, morphRaw < 0.05 {
            var next = gridVariant
            while next == gridVariant {
                next = Int.random(in: 0..<gridBuffers.count)
            }
            gridVariant = next
        }
        previousMorphDelta = morphDelta

        // Ease-out cubic crossfade over 0.8 s.
        let fadeT = min(1, max(0, (time - crossfadeStart) / crossfadeDuration))
        let easedFade = 1 - pow(1 - fadeT, 3)

        // Layer transforms. Angles advance at the specified rates; the
        // third layer's offset orbits with the first layer's angle.
        let angle0 = -2 * Double.pi / 115 * time
        let angle1 = -1.1 + 2 * Double.pi / 74 * time
        let angle2 = -2.3 - 2 * Double.pi / 88 * time
        let orbitX = 0.31 * cos(angle0) + 0.29 * sin(angle0)
        let orbitY = 0.31 * sin(angle0) - 0.29 * cos(angle0)
        var layers: [LayerUniform] = [
            LayerUniform(angle: Float(angle0), scale: Float(1.45 * pulseScale), offsetX: 0, offsetY: 0),
            LayerUniform(angle: Float(angle1), scale: Float(0.84 * pulseScale), offsetX: -0.14, offsetY: -0.09),
            LayerUniform(angle: Float(angle2), scale: Float(0.80 * pulseScale),
                         offsetX: Float(orbitX), offsetY: Float(orbitY)),
        ]
        // Black-cover priority: on dark covers, lift the coloured
        // elements by the chosen percentage instead of letting the
        // black swallow them.
        let blackBoost = coverDarkness * settings.blackCoverPriority
        let colorRender = settings.blackCoverColorPercent / 100
        let effectiveSaturation = settings.saturation
            + (audioSaturation - 1.80)
            + blackBoost * colorRender * coverColorfulness * 1.2
        let effectiveDim = max(settings.dimAmount
            - blackBoost * colorRender * 0.18, 0.05)
        let effectiveLift = settings.shadowLift
            + blackBoost * (1 - colorRender * 0.5) * 0.06
        var compositeUniforms = CompositeUniforms(
            time: Float(time), aspect: Float(aspect), crossfade: Float(easedFade),
            contrast: Float(bassContrast), saturation: Float(effectiveSaturation),
            pad0: Float(effectiveDim))

        // Pass 1: composite three rotating layers into texA.
        if let encoder = commandBuffer.makeRenderCommandEncoder(
            descriptor: passDescriptor(for: texA)) {
            encoder.setRenderPipelineState(compositePipeline)
            encoder.setVertexBytes(&layers,
                                   length: MemoryLayout<LayerUniform>.stride * layers.count,
                                   index: 0)
            encoder.setVertexBytes(&compositeUniforms,
                                   length: MemoryLayout<CompositeUniforms>.stride,
                                   index: 1)
            encoder.setFragmentBytes(&compositeUniforms,
                                     length: MemoryLayout<CompositeUniforms>.stride,
                                     index: 0)
            encoder.setFragmentTexture(currentTexture, index: 0)
            encoder.setFragmentTexture(previousTexture, index: 1)
            encoder.setFragmentSamplerState(samplerState, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0,
                                   vertexCount: 4, instanceCount: 3)
            encoder.endEncoding()
        }

        // Pass 2: separable Gaussian blur, texA -> texB -> texA.
        let longEdge = Double(max(intermediateSize.width, intermediateSize.height))
        // Tuned down from the reference 0.75: at 0.75 the fold ridge's
        // compressed colour boundary was blurred away entirely.
        let sigma = Float(min(88, max(24, longEdge * 0.145)) * settings.blurScale * (1 + 0.55 * pauseRelax))
        let texelX = Float(1.0 / intermediateSize.width)
        let texelY = Float(1.0 / intermediateSize.height)

        func blurPass(from source: MTLTexture, to target: MTLTexture,
                      directionX: Float, directionY: Float) {
            guard let encoder = commandBuffer.makeRenderCommandEncoder(
                descriptor: passDescriptor(for: target)) else { return }
            var uniforms = BlurUniforms(directionX: directionX, directionY: directionY,
                                        texelX: texelX, texelY: texelY, sigma: sigma)
            encoder.setRenderPipelineState(blurPipeline)
            encoder.setFragmentTexture(source, index: 0)
            encoder.setFragmentSamplerState(blurSamplerState, index: 0)
            encoder.setFragmentBytes(&uniforms,
                                     length: MemoryLayout<BlurUniforms>.stride,
                                     index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        blurPass(from: texA, to: texB, directionX: 1, directionY: 0)
        blurPass(from: texB, to: texA, directionX: 0, directionY: 1)

        // Pass 3: fold mesh sampling the blurred texture to the drawable.
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: viewPass) {
            var meshUniforms = MeshUniforms(morph: Float(morph), pad0: Float(pauseRelax), pad1: Float(effectiveLift))
            encoder.setRenderPipelineState(meshPipeline)
            encoder.setVertexBuffer(gridBuffers[gridVariant], offset: 0, index: 0)
            encoder.setVertexBytes(&meshUniforms,
                                   length: MemoryLayout<MeshUniforms>.stride,
                                   index: 1)
            encoder.setFragmentBytes(&meshUniforms,
                                     length: MemoryLayout<MeshUniforms>.stride,
                                     index: 0)
            encoder.setFragmentTexture(texA, index: 0)
            encoder.setFragmentSamplerState(samplerState, index: 0)
            encoder.drawIndexedPrimitives(type: .triangle,
                                          indexCount: 64 * 64 * 6,
                                          indexType: .uint32,
                                          indexBuffer: indexBuffer,
                                          indexBufferOffset: 0)
            encoder.endEncoding()
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()

        // Power saving: once paused and fully relaxed, stop the
        // display loop. setPlaying(true) resumes it.
        if !isPlaying && motionVelocity < 0.001 {
            settledFrames += 1
            if settledFrames > 30 {
                view.isPaused = true
            }
        } else {
            settledFrames = 0
        }
    }

    // MARK: - Shaders

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct CompositeUniforms {
        float time;
        float aspect;
        float crossfade;
        float contrast;
        float saturation;
        float pad0;
        float pad1;
        float pad2;
    };

    struct LayerUniform {
        float angle;
        float scale;
        float offsetX;
        float offsetY;
    };

    struct BlurUniforms {
        float directionX;
        float directionY;
        float texelX;
        float texelY;
        float sigma;
        float pad0;
        float pad1;
        float pad2;
    };

    struct MeshUniforms {
        float morph;
        float pad0;
        float pad1;
        float pad2;
    };

    struct GridVertex {
        float2 a;
        float2 b;
        float2 uv;
    };

    struct CompositeOut {
        float4 position [[position]];
        float2 uv;
        float layer;
    };

    struct FullscreenOut {
        float4 position [[position]];
        float2 uv;
    };

    struct MeshOut {
        float4 position [[position]];
        float2 uv;
    };

    static float2 rotate2D(float2 p, float angle) {
        float c = cos(angle);
        float s = sin(angle);
        return float2(p.x * c - p.y * s, p.x * s + p.y * c);
    }

    // Pass 1: one rotating artwork quad per instance, opaque overwrite.
    vertex CompositeOut compositeVertex(uint vertexID [[vertex_id]],
                                        uint instanceID [[instance_id]],
                                        constant LayerUniform *layers [[buffer(0)]],
                                        constant CompositeUniforms &u [[buffer(1)]]) {
        float2 corners[4] = {
            float2(-0.5, -0.5), float2(0.5, -0.5),
            float2(-0.5,  0.5), float2(0.5,  0.5)
        };
        LayerUniform layer = layers[instanceID];
        float2 corner = corners[vertexID];

        // Long-axis-normalised centred space, y pointing down.
        float2 p = rotate2D(corner * layer.scale, layer.angle)
                 + float2(layer.offsetX, layer.offsetY);
        float maxAxis = max(u.aspect, 1.0);
        float2 ndc = float2(p.x * 2.0 * maxAxis / u.aspect,
                            -p.y * 2.0 * maxAxis);

        CompositeOut out;
        out.position = float4(ndc, 0.0, 1.0);
        out.uv = corner + 0.5;
        out.layer = float(instanceID);
        return out;
    }

    fragment float4 compositeFragment(CompositeOut in [[stage_in]],
                                      texture2d<float> currentTex [[texture(0)]],
                                      texture2d<float> previousTex [[texture(1)]],
                                      sampler texSampler [[sampler(0)]],
                                      constant CompositeUniforms &u [[buffer(0)]]) {
        float3 current = currentTex.sample(texSampler, in.uv).rgb;
        float3 previous = previousTex.sample(texSampler, in.uv).rgb;
        float3 color = mix(previous, current, u.crossfade);

        // Per-layer dim, contrast, then saturation, fp16 headroom.
        color = mix(color, float3(0.0), u.pad0 + 0.008 * in.layer);
        color = 0.5 + (color - 0.5) * u.contrast;
        float lum = dot(color, float3(0.2126, 0.7152, 0.0722));
        color = mix(float3(lum), color, u.saturation);
        color = clamp(color, -1.0, 2.5);
        return float4(color, 1.0);
    }

    vertex FullscreenOut fullscreenVertex(uint vertexID [[vertex_id]]) {
        float2 positions[3] = {
            float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0)
        };
        FullscreenOut out;
        out.position = float4(positions[vertexID], 0.0, 1.0);
        out.uv = positions[vertexID] * 0.5 + 0.5;
        out.uv.y = 1.0 - out.uv.y;
        return out;
    }

    static float4 sampleOrZero(texture2d<float> tex, sampler s, float2 uv) {
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
            return float4(0.0);
        }
        return tex.sample(s, uv);
    }

    // Pass 2: one direction of the separable Gaussian. Taps step by two
    // texels out to 3 sigma; out-of-bounds taps contribute zero (alpha
    // included) while still counting toward the weight normalisation,
    // so edges fade in alpha for the final un-premultiply.
    fragment float4 blurFragment(FullscreenOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]],
                                 sampler texSampler [[sampler(0)]],
                                 constant BlurUniforms &u [[buffer(0)]]) {
        float2 step = float2(u.directionX * u.texelX,
                             u.directionY * u.texelY);
        float radius = ceil(3.0 * u.sigma);
        float4 sum = float4(0.0);
        float weightSum = 0.0;
        for (float i = -radius; i <= radius; i += 2.0) {
            float w = exp(-(i * i) / (2.0 * u.sigma * u.sigma));
            sum += w * sampleOrZero(tex, texSampler, in.uv + step * i);
            weightSum += w;
        }
        return sum / weightSum;
    }

    // Pass 3: fold mesh. Vertices breathe between the flat layout
    // (expanded to roughly the folded extent) and the folded layout.
    vertex MeshOut meshVertex(uint vertexID [[vertex_id]],
                              const device GridVertex *vertices [[buffer(0)]],
                              constant MeshUniforms &u [[buffer(1)]]) {
        GridVertex gv = vertices[vertexID];
        float2 flatPos = 0.5 + (gv.a - 0.5) * (1.0 + 0.22 * u.pad0);
        float2 pos = mix(flatPos, gv.b, u.morph * (1.0 - u.pad0));
        MeshOut out;
        out.position = float4(pos.x * 2.0 - 1.0, 1.0 - pos.y * 2.0, 0.0, 1.0);
        out.uv = gv.uv;
        return out;
    }

    static float hash21(float2 p) {
        p = fract(p * float2(234.34, 435.345));
        p += dot(p, p + 34.23);
        return fract(p.x * p.y);
    }

    fragment float4 meshFragment(MeshOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]],
                                 sampler texSampler [[sampler(0)]],
                                 constant MeshUniforms &u [[buffer(0)]]) {
        float4 sampled = tex.sample(texSampler, in.uv);
        float3 color = sampled.rgb / max(sampled.a, 0.001);

        // Uniform shadow lift, then clamp negatives.
        color = max(mix(color, float3(1.0), u.pad1), 0.0);

        // Reinhard knee above 0.85, approaching 1.0 asymptotically.
        float3 over = max(color - 0.85, 0.0);
        color = min(color, 0.85) + over / (1.0 + over / 0.15);

        // Warm-red rollback: smoky terracotta instead of clipped tomato.
        float warmMask = smoothstep(0.08, 0.35, color.r - color.b)
                       * (1.0 - smoothstep(0.06, 0.28, color.b - color.g));
        float redExcess = max(color.r - max(color.g, color.b), 0.0);
        float warmT = warmMask * smoothstep(0.16, 0.62, redExcess);
        color.r -= 0.42 * redExcess * warmT;
        color.g += 0.042 * warmT;
        color.b += 0.036 * warmT;

        // Electric-blue rollback at extreme excess only.
        float blueExcess = max(color.b - max(color.r, color.g), 0.0);
        color.b -= 0.18 * blueExcess * smoothstep(0.50, 0.90, blueExcess);

        // Near-white tanh ceiling: luminance above 0.66 compresses
        // toward roughly 0.72, preserving hue by scaling.
        float lum = dot(color, float3(0.2126, 0.7152, 0.0722));
        if (lum > 0.66) {
            float capped = 0.66 + 0.06 * tanh((lum - 0.66) / 0.06);
            color *= capped / lum;
        }

        return float4(clamp(color, 0.0, 1.0), 1.0);
    }
    """
}
