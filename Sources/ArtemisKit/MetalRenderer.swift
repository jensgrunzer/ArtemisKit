// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/.

import CoreGraphics
import Foundation
@preconcurrency import Metal
import simd

/// Draws an Artemis stage with Metal: the layer tree (transforms, opacity, colour fills,
/// clipped pictures, add/screen/multiply blending, negative/grayscale/colormultiply), the
/// message text with its typewriter reveal, pixel shaders on layers and whole layer groups
/// (a layer with `shader=` or `intermediate_render` draws its children offscreen first, as
/// the engine does), and fade and rule transitions between presented frames.
///
/// Shaders are the game's own when it ships them as GLSL (`ArtemisShaderProgram`); built-in
/// versions of the stock effects stand in otherwise. Shared by the app and `artemis-cli`,
/// so frames can be checked headless on the Mac.
/// Spatial upscaling / sharpening filters for Artemis stage images.
/// CoreText dialogue layers always bypass these so text stays at native Retina sharpness.
public enum ArtemisUpscaler: String, CaseIterable, Identifiable, Sendable {
    case bilinear
    case catmullRom
    case lanczos2
    case cas
    case fsrEASU
    case fsrEASURCAS

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .bilinear: "Bilinear (Default)"
        case .catmullRom: "Catmull-Rom (Cubic)"
        case .lanczos2: "Lanczos2 (Sharp)"
        case .cas: "FidelityFX CAS (Sharpen)"
        case .fsrEASU: "AMD FSR 1.0 (EASU)"
        case .fsrEASURCAS: "AMD FSR 1.0 (EASU + RCAS)"
        }
    }

    public var supportsSharpness: Bool {
        self == .cas || self == .fsrEASURCAS
    }

    fileprivate var quadFilterMode: Float {
        switch self {
        case .bilinear, .cas: 0
        case .catmullRom: 1
        case .lanczos2: 2
        case .fsrEASU, .fsrEASURCAS: 3
        }
    }

    fileprivate var presentMode: Float {
        switch self {
        case .cas: 1
        case .fsrEASURCAS: 2
        default: 0
        }
    }
}

@MainActor
public final class ArtemisMetalRenderer {
    /// Active stage image upscaler.
    public var upscaler: ArtemisUpscaler = .bilinear
    /// Sharpening strength in 0...1 for `.cas` and `.fsrEASURCAS`.
    public var sharpness: Float = 0.5
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    private let library: MTLLibrary
    private var blendPipelines: [String: MTLRenderPipelineState] = [:]
    private var effectPipelines: [String: MTLRenderPipelineState] = [:]
    /// Game shader programs by `lyshader` id; nil when one didn't compile.
    private var programPipelines: [String: (source: String, state: MTLRenderPipelineState?)] = [:]
    private var transitionPipeline: MTLRenderPipelineState?
    private var presentPipeline: MTLRenderPipelineState?
    private let linear: MTLSamplerState
    private let nearest: MTLSamplerState
    /// The game's own shaders: their HLSL twins declare `AddressU = Clamp; AddressV = Clamp;`
    /// on every sampler, so a raster wave pulls in the edge column rather than black.
    private let edge: MTLSamplerState
    private let clearTexture: MTLTexture
    private let whiteTexture: MTLTexture

    public static let pixelFormat = MTLPixelFormat.bgra8Unorm

    public init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: ArtemisMetalShaders.source, options: nil)
        } catch {
            NSLog("Artemis: Metal shaders failed to compile: %@", "\(error)")
            return nil
        }
        self.device = device
        self.queue = queue
        self.library = library
        func sampler(_ filter: MTLSamplerMinMagFilter, address: MTLSamplerAddressMode = .clampToZero) -> MTLSamplerState? {
            let descriptor = MTLSamplerDescriptor()
            descriptor.minFilter = filter
            descriptor.magFilter = filter
            // Past a picture's edge is transparent (a clip wider than its picture).
            descriptor.sAddressMode = address
            descriptor.tAddressMode = address
            return device.makeSamplerState(descriptor: descriptor)
        }
        func pixel(_ value: UInt8) -> MTLTexture? {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            var bytes = [value, value, value, value]
            texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &bytes, bytesPerRow: 4)
            return texture
        }
        guard let linear = sampler(.linear), let nearest = sampler(.nearest), let edge = sampler(.linear, address: .clampToEdge),
              let clear = pixel(0), let white = pixel(255) else { return nil }
        self.linear = linear
        self.nearest = nearest
        self.edge = edge
        clearTexture = clear
        whiteTexture = white
    }

    // MARK: Pipelines

    private func pipeline(blend: String) -> MTLRenderPipelineState? {
        if let state = blendPipelines[blend] { return state }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "quad_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "quad_fragment")
        let attachment = descriptor.colorAttachments[0]!
        attachment.pixelFormat = Self.pixelFormat
        attachment.isBlendingEnabled = true
        // Premultiplied colour throughout.
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        switch blend {
        case "add":
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .one
        case "screen":
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceColor
        case "multiply":
            // src*dst + dst*(1-srcA): multiplies where the layer is, leaves the rest.
            attachment.sourceRGBBlendFactor = .destinationColor
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        case "subtract":
            attachment.rgbBlendOperation = .reverseSubtract
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .one
        default:
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        }
        let state = try? device.makeRenderPipelineState(descriptor: descriptor)
        blendPipelines[blend] = state
        return state
    }

    private func passPipeline(fragment: MTLFunction?, vertex: MTLFunction?) -> MTLRenderPipelineState? {
        guard let fragment, let vertex else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// A full-target pass running one of the built-in effects over a source texture.
    private func effectPipeline(_ name: String) -> MTLRenderPipelineState? {
        if let state = effectPipelines[name] { return state }
        let state = passPipeline(fragment: library.makeFunction(name: "effect_" + name), vertex: library.makeFunction(name: "quad_vertex"))
        effectPipelines[name] = state
        return state
    }

    /// The game's own shader, compiled once per source.
    private func programPipeline(_ id: String, _ program: ArtemisShaderProgram) -> MTLRenderPipelineState? {
        if let cached = programPipelines[id], cached.source == program.metalSource { return cached.state }
        var state: MTLRenderPipelineState?
        do {
            let library = try device.makeLibrary(source: program.metalSource, options: nil)
            state = passPipeline(fragment: library.makeFunction(name: ArtemisShaderProgram.fragmentName),
                                 vertex: library.makeFunction(name: ArtemisShaderProgram.vertexName))
        } catch {
            NSLog("Artemis: shader %@ didn't compile (using the built-in effect): %@", id, "\(error)")
        }
        programPipelines[id] = (program.metalSource, state)
        return state
    }

    // MARK: Textures

    private final class CachedTexture {
        let image: CGImage
        let texture: MTLTexture
        var lastUsed: Int
        init(image: CGImage, texture: MTLTexture, lastUsed: Int) {
            self.image = image
            self.texture = texture
            self.lastUsed = lastUsed
        }
    }
    private var textures: [ObjectIdentifier: CachedTexture] = [:]
    private var textureBytes = 0
    private static let maxTextureBytes = 96 << 20
    private var frameNumber = 0

    /// The picture as a premultiplied RGBA texture (cached while the same image is shown).
    public func texture(for image: CGImage) -> MTLTexture? {
        let key = ObjectIdentifier(image)
        if let cached = textures[key], cached.image === image {
            cached.lastUsed = frameNumber
            return cached.texture
        }
        guard let texture = Self.makeTexture(image, device: device) else { return nil }
        if let old = textures.removeValue(forKey: key) {
            textureBytes -= old.texture.width * old.texture.height * 4
        }
        textures[key] = CachedTexture(image: image, texture: texture, lastUsed: frameNumber)
        textureBytes += texture.width * texture.height * 4
        return texture
    }

    private var prefetching: Set<ObjectIdentifier> = []

    /// Decodes and uploads pictures on a background thread, so a flip-book's frames (NUKITASHI's
    /// 1600×900 smoke) don't each cost a decode on the main thread the first time round.
    public func prefetch(_ images: [CGImage]) {
        guard textureBytes < Self.maxTextureBytes else { return }
        let wanted = images.filter { textures[ObjectIdentifier($0)] == nil && !prefetching.contains(ObjectIdentifier($0)) }
        guard !wanted.isEmpty else { return }
        for image in wanted { prefetching.insert(ObjectIdentifier(image)) }
        let device = self.device
        DispatchQueue.global(qos: .userInitiated).async {
            let made: [(CGImage, MTLTexture)] = autoreleasepool {
                wanted.compactMap { image in Self.makeTexture(image, device: device).map { (image, $0) } }
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for (image, texture) in made where self.textures[ObjectIdentifier(image)] == nil {
                        self.textures[ObjectIdentifier(image)] = CachedTexture(image: image, texture: texture, lastUsed: self.frameNumber)
                        self.textureBytes += texture.width * texture.height * 4
                    }
                    for image in wanted { self.prefetching.remove(ObjectIdentifier(image)) }
                }
            }
        }
    }

    nonisolated private static func makeTexture(_ image: CGImage, device: MTLDevice) -> MTLTexture? {
        autoreleasepool {
            let width = image.width, height = image.height
            guard width > 0, height > 0 else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
            descriptor.usage = .shaderRead
            guard let texture = device.makeTexture(descriptor: descriptor),
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = context.data else { return nil }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: width * 4)
            return texture
        }
    }

    /// Drops textures no frame has used for a while and enforces an LRU VRAM byte budget.
    private func trimTextures() {
        frameNumber += 1
        guard frameNumber % 15 == 0 || textureBytes > Self.maxTextureBytes else { return }
        var kept: [ObjectIdentifier: CachedTexture] = [:]
        var bytes = 0
        for (k, v) in textures where frameNumber - v.lastUsed < 60 {
            kept[k] = v
            bytes += v.texture.width * v.texture.height * 4
        }
        textures = kept
        textureBytes = bytes
        if textureBytes > Self.maxTextureBytes && textures.count > 1 {
            let sorted = textures.sorted { $0.value.lastUsed < $1.value.lastUsed }
            for (k, v) in sorted where textureBytes > Self.maxTextureBytes && textures.count > 1 {
                textures.removeValue(forKey: k)
                textureBytes -= v.texture.width * v.texture.height * 4
            }
        }
    }

    private var toolbarPillCache: (width: Int, height: Int, image: CGImage)?

    /// Renders a rounded dark pill matched to `size`'s aspect ratio so corners stay circular.
    private func toolbarPillImage(size: CGSize) -> CGImage? {
        guard size.width >= 8, size.height >= 8 else { return nil }
        let scale = min(1.0, 1024.0 / max(1.0, Double(size.width)))
        let w = max(8, Int((Double(size.width) * scale / 4.0).rounded()) * 4)
        let h = max(8, Int((Double(size.height) * scale / 4.0).rounded()) * 4)
        if let c = toolbarPillCache, c.width == w, c.height == h { return c.image }
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let full = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)).insetBy(dx: 0.75, dy: 0.75)
        let radius = min(full.height * 0.34, 18.0)
        let path = CGPath(roundedRect: full, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1.0)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
        guard let img = ctx.makeImage() else { return nil }
        toolbarPillCache = (w, h, img)
        return img
    }

    /// Offscreen targets for groups, reused once the GPU is done with them.
    private var pool: [MTLTexture] = []
    private var inFlight: [MTLTexture] = []

    private func scratch(like target: MTLTexture) -> MTLTexture? {
        let texture: MTLTexture?
        if let index = pool.firstIndex(where: { $0.width == target.width && $0.height == target.height }) {
            texture = pool.remove(at: index)
        } else {
            texture = makeTarget(width: target.width, height: target.height)
        }
        if let texture { inFlight.append(texture) }
        return texture
    }

    /// Frames' offscreen targets, back in the pool once the GPU can't still be using them
    /// (drawables keep at most three frames in flight).
    private var generations: [[MTLTexture]] = []

    private func recycle(after buffer: MTLCommandBuffer) {
        generations.append(inFlight)
        inFlight = []
        while generations.count > 3 { pool.append(contentsOf: generations.removeFirst()) }
        // Enough for every group of a busy scene (NUKITASHI nests blur, tone and shader
        // groups), so steady frames allocate nothing.
        if pool.count > 8 { pool.removeFirst(pool.count - 8) }
    }

    /// A texture the renderer can draw into and sample, `width`×`height` pixels.
    public func makeTarget(width: Int, height: Int, readable: Bool = false) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Self.pixelFormat, width: max(1, width),
                                                                  height: max(1, height), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = readable ? .shared : .private
        return device.makeTexture(descriptor: descriptor)
    }

    // MARK: Drawing

    /// One message layer's text, drawn over the whole stage, and how much of it shows.
    public struct Text {
        public var id: String
        public var image: CGImage
        /// Rectangles (stage pixels) of the text revealed so far; nil when all of it shows.
        public var reveal: [CGRect]?
        /// Optional right-edge alpha feather widths (stage pixels) matching `reveal`.
        public var revealFeathers: [Double]?
        /// Drawn at its stand-in layer in the tree (`chgmsg layered=1`), else above it all.
        public var layered: Bool
        /// Logical origin and size of `image` in layer-local coordinates (defaults to full stage).
        public var origin: CGPoint
        public var size: CGSize?
        public init(id: String, image: CGImage, reveal: [CGRect]?, revealFeathers: [Double]? = nil, layered: Bool,
                    origin: CGPoint = .zero, size: CGSize? = nil) {
            self.id = id
            self.image = image
            self.reveal = reveal
            self.revealFeathers = revealFeathers
            self.layered = layered
            self.origin = origin
            self.size = size
        }
    }

    private struct Vertex {
        var position: SIMD2<Float>
        var uv: SIMD2<Float>
    }

    /// Matches `Uniforms` in the shader source (80 bytes, 16-byte aligned).
    private struct Uniforms {
        var color: SIMD4<Float> = .zero
        var multiply: SIMD4<Float> = SIMD4(1, 1, 1, 1)
        /// Clamped half-texel inset UV bounds (minU, minV, maxU, maxV) so multi-tap filters
        /// never bleed across sprite-sheet clips.
        var uvBounds: SIMD4<Float> = SIMD4(0, 0, 1, 1)
        var texSize: SIMD2<Float> = SIMD2(1, 1)
        var alpha: Float = 1
        /// 1: sample the texture; 0: flat colour.
        var textured: Float = 1
        var grayscale: Float = 0
        var negative: Float = 0
        /// 0: bilinear, 1: Catmull-Rom, 2: Lanczos2, 3: AMD FSR 1.0 EASU.
        var filterMode: Float = 0
        var feather: Float = 0
    }

    /// Matches `PresentUniforms` in the shader source (16 bytes).
    private struct PresentUniforms {
        var texel: SIMD2<Float> = .zero
        var sharpness: Float = 0.5
        /// 0: copy, 1: FidelityFX CAS, 2: AMD FSR 1.0 RCAS.
        var mode: Float = 0
    }

    private struct Frame {
        let target: MTLTexture
        let stageSize: CGSize
        var encoder: MTLRenderCommandEncoder
        let buffer: MTLCommandBuffer
        let stage: ArtemisStage
        let layeredTexts: [String: [Text]]
        let skipLayeredTextIDs: Set<String>
    }

    /// Draws `stage` (and `texts`) into `target`, which covers the whole stage.
    /// Offscreen groups the last `render` drew (performance checks).
    public private(set) var lastGroupCount = 0
    private var groupCount = 0

    public func render(stage: ArtemisStage, texts: [Text], textsVisible: Bool, into target: MTLTexture,
                       commandBuffer: MTLCommandBuffer, skipLayeredTextIDs: Set<String> = []) {
        trimTextures()
        groupCount = 0
        defer { lastGroupCount = groupCount }
        guard let encoder = begin(target, buffer: commandBuffer, load: .clear) else { return }
        let layered = Dictionary(grouping: texts.filter { $0.layered && !skipLayeredTextIDs.contains($0.id) }, by: \.id)
        var frame = Frame(target: target, stageSize: CGSize(width: stage.width, height: stage.height), encoder: encoder,
                          buffer: commandBuffer, stage: stage, layeredTexts: layered, skipLayeredTextIDs: skipLayeredTextIDs)
        for child in stage.root.children { draw(child, transform: .identity, opacity: 1, frame: &frame) }
        if textsVisible {
            for text in texts where !text.layered {
                let t = frame.stage.displayTransform(for: text.id) ?? .identity
                drawText(text, transform: t, opacity: 1, frame: frame)
            }
        }
        frame.encoder.endEncoding()
        recycle(after: commandBuffer)
    }

    /// Draws non-layered (and overlaid layered) texts over an already rendered stage.
    public func renderTexts(_ texts: [Text], stageSize: CGSize, stage: ArtemisStage? = nil,
                            overlayLayeredIDs: Set<String> = [],
                            into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        guard let encoder = begin(target, buffer: commandBuffer, load: .load) else { return }
        for text in texts where !text.layered || overlayLayeredIDs.contains(text.id) {
            if text.layered, let ws = stage?.worldState(for: text.id) {
                guard ws.visible else { continue }
                drawText(text, transform: ws.transform, opacity: ws.opacity, stageSize: stageSize, encoder: encoder)
            } else {
                let t = stage?.displayTransform(for: text.id) ?? .identity
                drawText(text, transform: t, opacity: 1, stageSize: stageSize, encoder: encoder)
            }
        }
        encoder.endEncoding()
    }

    /// Copies `source` over `target` (the cached stage under this frame's text).
    public func draw(_ source: MTLTexture, into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        guard let encoder = begin(target, buffer: commandBuffer, load: .clear) else { return }
        fullQuad(source, uniforms: Uniforms(), blend: "copy", encoder: encoder)
        encoder.endEncoding()
    }

    /// Presents `source` (the rendered stage) into `target`, applying CAS or RCAS when selected.
    public func presentStage(_ source: MTLTexture, into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let mode = upscaler.presentMode
        guard mode > 0 else {
            draw(source, into: target, commandBuffer: commandBuffer)
            return
        }
        if presentPipeline == nil {
            presentPipeline = passPipeline(fragment: library.makeFunction(name: "present_fragment"),
                                           vertex: library.makeFunction(name: "quad_vertex"))
        }
        guard let pipeline = presentPipeline, let encoder = begin(target, buffer: commandBuffer, load: .clear) else {
            draw(source, into: target, commandBuffer: commandBuffer)
            return
        }
        var uniforms = PresentUniforms(
            texel: SIMD2(1 / Float(max(1, source.width)), 1 / Float(max(1, source.height))),
            sharpness: min(1, max(0, sharpness)),
            mode: mode
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(Self.fullVertices, length: MemoryLayout<Vertex>.stride * 4, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PresentUniforms>.stride, index: 0)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentSamplerState(edge, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }

    /// Single hook for resolving a stage image texture.
    /// Future CoreML/Neural Engine (e.g. CuNNy2-NVL) 2x settled-frame caching plugs in right here.
    private func layerTexture(for image: CGImage) -> MTLTexture? {
        texture(for: image)
    }

    private func begin(_ target: MTLTexture, buffer: MTLCommandBuffer, load: MTLLoadAction) -> MTLRenderCommandEncoder? {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = load
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        return buffer.makeRenderCommandEncoder(descriptor: pass)
    }

    private static func effects(of layer: ArtemisLayer) -> Uniforms {
        var uniforms = Uniforms()
        let m = layer.colorMultiply
        uniforms.multiply = SIMD4(Float((m >> 16) & 0xFF) / 255, Float((m >> 8) & 0xFF) / 255, Float(m & 0xFF) / 255, 1)
        uniforms.grayscale = layer.grayscale ? 1 : 0
        uniforms.negative = layer.negative ? 1 : 0
        return uniforms
    }

    private static func hasColorEffects(_ layer: ArtemisLayer) -> Bool {
        layer.negative || layer.grayscale || layer.colorMultiply != 0xFFFFFF
    }

    private func draw(_ layer: ArtemisLayer, transform parent: CGAffineTransform, opacity: Double, frame: inout Frame) {
        guard layer.visible else { return }
        let alpha = opacity * layer.alpha / 255
        guard alpha > 0.001 else { return }
        let transform = frame.stage.combinedTransform(for: layer, parent: parent)

        // A group: the layer and its children draw offscreen; its shader and colour effects
        // apply to the result, which goes on the stage with its opacity and blending.
        let grouped = layer.shader != nil
            || (layer.intermediateRender && !layer.children.isEmpty && (Self.hasColorEffects(layer) || layer.alpha < 255))
        if grouped, let group = scratch(like: frame.target) {
            groupCount += 1
            frame.encoder.endEncoding()
            guard let groupEncoder = begin(group, buffer: frame.buffer, load: .clear) else { return }
            var groupFrame = Frame(target: group, stageSize: frame.stageSize, encoder: groupEncoder, buffer: frame.buffer,
                                   stage: frame.stage, layeredTexts: frame.layeredTexts, skipLayeredTextIDs: frame.skipLayeredTextIDs)
            drawContent(layer, transform: transform, opacity: 1, effects: Uniforms(), frame: &groupFrame)
            groupFrame.encoder.endEncoding()
            var result = group
            if let shader = layer.shader, let output = scratch(like: frame.target) {
                applyShader(shader, layer: layer, source: group, output: output, frame: frame)
                result = output
            }
            guard let resumed = begin(frame.target, buffer: frame.buffer, load: .load) else { return }
            frame.encoder = resumed
            var uniforms = Self.effects(of: layer)
            uniforms.alpha = Float(alpha)
            fullQuad(result, uniforms: uniforms, blend: layer.blendMode, encoder: frame.encoder)
            return
        }
        drawContent(layer, transform: transform, opacity: alpha, effects: Self.effects(of: layer), frame: &frame)
    }

    /// The layer's own fill, picture and text, then its children.
    private func drawContent(_ layer: ArtemisLayer, transform: CGAffineTransform, opacity alpha: Double, effects: Uniforms,
                             frame: inout Frame) {
        let rect = CGRect(x: 0, y: 0, width: layer.width, height: layer.height)
        if let color = layer.color {
            let a = Float((color >> 24) & 0xFF) / 255
            var uniforms = effects
            uniforms.color = SIMD4(Float((color >> 16) & 0xFF) / 255 * a, Float((color >> 8) & 0xFF) / 255 * a,
                                   Float(color & 0xFF) / 255 * a, a)
            uniforms.alpha = Float(alpha)
            uniforms.textured = 0
            quad(rect, uv: CGRect(x: 0, y: 0, width: 1, height: 1), transform: transform, texture: nil, uniforms: uniforms,
                 blend: layer.blendMode, stageSize: frame.stageSize, encoder: frame.encoder)
        }
        if let image = layer.maskedImage, let texture = layerTexture(for: image) {
            let clip = layer.clip ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
            let texW = Double(max(1, texture.width))
            let texH = Double(max(1, texture.height))
            let uv = CGRect(x: clip.minX / Double(image.width), y: clip.minY / Double(image.height),
                            width: clip.width / Double(image.width), height: clip.height / Double(image.height))
            let padX = min(0.5 / texW, max(0, uv.width * 0.5))
            let padY = min(0.5 / texH, max(0, uv.height * 0.5))
            var uniforms = effects
            uniforms.alpha = Float(alpha)
            uniforms.texSize = SIMD2(Float(texW), Float(texH))
            uniforms.uvBounds = SIMD4(Float(uv.minX + padX), Float(uv.minY + padY),
                                      Float(uv.maxX - padX), Float(uv.maxY - padY))
            uniforms.filterMode = upscaler.quadFilterMode
            quad(rect, uv: uv, transform: transform, texture: texture, uniforms: uniforms, blend: layer.blendMode,
                 stageSize: frame.stageSize, encoder: frame.encoder)
        }
        if let id = layer.messageLayer, !frame.skipLayeredTextIDs.contains(id) {
            for text in frame.layeredTexts[id] ?? [] { drawText(text, transform: transform, opacity: alpha, frame: frame) }
        }
        if let backdrop = frame.stage.toolbarBackdrop,
           backdrop.parentID == layer.id,
           let pill = toolbarPillImage(size: backdrop.rect.size),
           let texture = texture(for: pill) {
            var uniforms = Uniforms()
            uniforms.alpha = Float(alpha * backdrop.opacity)
            uniforms.texSize = SIMD2(Float(max(1, texture.width)), Float(max(1, texture.height)))
            uniforms.uvBounds = SIMD4(0, 0, 1, 1)
            uniforms.filterMode = 0
            quad(backdrop.rect, uv: CGRect(x: 0, y: 0, width: 1, height: 1), transform: transform, texture: texture,
                 uniforms: uniforms, blend: "normal", stageSize: frame.stageSize, encoder: frame.encoder)
        }
        for child in layer.children { draw(child, transform: transform, opacity: alpha, frame: &frame) }
    }

    private func drawText(_ text: Text, transform: CGAffineTransform, opacity: Double, frame: Frame) {
        drawText(text, transform: transform, opacity: opacity, stageSize: frame.stageSize, encoder: frame.encoder)
    }

    private func drawText(_ text: Text, transform: CGAffineTransform, opacity: Double, stageSize size: CGSize,
                          encoder: MTLRenderCommandEncoder) {
        guard let texture = texture(for: text.image) else { return }
        let imageRect = CGRect(origin: text.origin, size: text.size ?? size)
        guard imageRect.width > 0, imageRect.height > 0 else { return }
        let rects = text.reveal ?? [imageRect]
        let feathers = text.revealFeathers
        for (idx, rect) in rects.enumerated() {
            let area = rect.intersection(imageRect)
            guard !area.isEmpty else { continue }
            let uv = CGRect(x: (area.minX - imageRect.minX) / imageRect.width,
                            y: (area.minY - imageRect.minY) / imageRect.height,
                            width: area.width / imageRect.width,
                            height: area.height / imageRect.height)
            var uniforms = Uniforms(alpha: Float(opacity))
            if let feathers, idx < feathers.count, feathers[idx] > 0.5, area.width > 0 {
                uniforms.uvBounds = SIMD4(Float(uv.minX), Float(uv.minY), Float(uv.maxX), Float(uv.maxY))
                uniforms.feather = Float((feathers[idx] / area.width) * uv.width)
            }
            quad(area, uv: uv, transform: transform, texture: texture, uniforms: uniforms,
                 blend: "normal", stageSize: size, encoder: encoder)
        }
    }

    /// One textured or flat quad: `rect` in layer pixels, placed by `transform` on the stage.
    private func quad(_ rect: CGRect, uv: CGRect, transform: CGAffineTransform, texture: MTLTexture?, uniforms: Uniforms,
                      blend: String, stageSize: CGSize, encoder: MTLRenderCommandEncoder) {
        guard let pipeline = pipeline(blend: blend) else { return }
        let w = stageSize.width, h = stageSize.height
        func ndc(_ x: Double, _ y: Double) -> SIMD2<Float> {
            let p = CGPoint(x: x, y: y).applying(transform)
            return SIMD2(Float(p.x / w * 2 - 1), Float(1 - p.y / h * 2))
        }
        let vertices = [
            Vertex(position: ndc(rect.minX, rect.minY), uv: SIMD2(Float(uv.minX), Float(uv.minY))),
            Vertex(position: ndc(rect.maxX, rect.minY), uv: SIMD2(Float(uv.maxX), Float(uv.minY))),
            Vertex(position: ndc(rect.minX, rect.maxY), uv: SIMD2(Float(uv.minX), Float(uv.maxY))),
            Vertex(position: ndc(rect.maxX, rect.maxY), uv: SIMD2(Float(uv.maxX), Float(uv.maxY))),
        ]
        var uniforms = uniforms
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(vertices, length: MemoryLayout<Vertex>.stride * 4, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture ?? whiteTexture, index: 0)
        encoder.setFragmentSamplerState(linear, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    private static let fullVertices = [
        Vertex(position: SIMD2(-1, 1), uv: SIMD2(0, 0)), Vertex(position: SIMD2(1, 1), uv: SIMD2(1, 0)),
        Vertex(position: SIMD2(-1, -1), uv: SIMD2(0, 1)), Vertex(position: SIMD2(1, -1), uv: SIMD2(1, 1)),
    ]

    private func fullQuad(_ texture: MTLTexture, uniforms: Uniforms, blend: String, encoder: MTLRenderCommandEncoder) {
        guard let pipeline = pipeline(blend: blend == "copy" ? "normal" : blend) else { return }
        var uniforms = uniforms
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(Self.fullVertices, length: MemoryLayout<Vertex>.stride * 4, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentSamplerState(linear, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    // MARK: Shaders

    /// Matches `Effect` in the shader source.
    private struct EffectUniforms {
        var color: SIMD4<Float> = SIMD4(1, 1, 1, 0)
        /// One stage pixel in texture coordinates.
        var texel: SIMD2<Float> = .zero
        var padding: SIMD2<Float> = .zero
        var params: SIMD4<Float> = .zero
        var weights0: SIMD4<Float> = .zero
        var weights1: SIMD4<Float> = .zero
    }

    /// Runs the layer's shader over its group: the game's program when it has one, else the
    /// built-in effect of that name.
    private func applyShader(_ shader: ArtemisShader, layer: ArtemisLayer, source: MTLTexture, output: MTLTexture, frame: Frame) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = frame.buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        defer { encoder.endEncoding() }
        encoder.setVertexBytes(Self.fullVertices, length: MemoryLayout<Vertex>.stride * 4, index: 0)

        if let program = frame.stage.shaderPrograms[shader.name], let pipeline = programPipeline(shader.name, program) {
            encoder.setRenderPipelineState(pipeline)
            var values = program.uniformValues(shader.values)
            encoder.setFragmentBytes(&values, length: MemoryLayout<Float>.stride * values.count, index: 0)
            for (slot, name) in program.textures.enumerated() {
                let texture: MTLTexture?
                switch name {
                case "textureFore": texture = source
                case "textureMask": texture = whiteTexture
                default:
                    // `shadertexture` names another layer (often hidden) whose picture it reads.
                    texture = shader.textures[name].flatMap { frame.stage.layer($0)?.maskedImage }.flatMap { self.texture(for: $0) }
                }
                encoder.setFragmentTexture(texture ?? clearTexture, index: slot)
            }
            encoder.setFragmentSamplerState(edge, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            return
        }

        func number(_ key: String, _ fallback: Float = 0) -> Float {
            shader.values[key].flatMap { Float($0.trimmingCharacters(in: .whitespaces)) } ?? fallback
        }
        var uniforms = EffectUniforms()
        uniforms.color = SIMD4(number("red", 1), number("green", 1), number("blue", 1), 0)
        uniforms.texel = SIMD2(Float(1 / frame.stageSize.width), Float(1 / frame.stageSize.height))
        let name: String
        switch shader.name {
        case "cmul": name = "multiply"
        case "cadd", "rgb": name = "add"
        case "csub":
            name = "add"
            uniforms.color = -uniforms.color
        case "gray": name = "gray"
        case "sepia", "sepia2": name = "sepia"
        case "nega": name = "negative"
        case "blur_h", "blur_v":
            name = shader.name
            let weights = (shader.values["weights"] ?? "").split(separator: ",").compactMap { Float($0.trimmingCharacters(in: .whitespaces)) }
            let w = weights + Array(repeating: 0, count: max(0, 8 - weights.count))
            uniforms.weights0 = SIMD4(w[0], w[1], w[2], w[3])
            uniforms.weights1 = SIMD4(w[4], w[5], w[6], w[7])
            // `width`: the step between taps (one pixel unless the game says otherwise).
            if let step = shader.values["width"].flatMap({ Float($0) }), step > 0 {
                uniforms.texel = shader.name == "blur_h" ? SIMD2(step, uniforms.texel.y) : SIMD2(uniforms.texel.x, step)
            }
        case "mosaic":
            name = "mosaic"
            uniforms.params = SIMD4(number("size"), number("ratio", Float(frame.stageSize.width / frame.stageSize.height)), 0, 0)
        case "raster":
            name = "raster"
            uniforms.params = SIMD4(number("angle"), number("inter"), number("size"), 0)
        case "uzumaki":
            name = "swirl"
            uniforms.params = SIMD4(number("size", 0.1), number("radius", 2), 0, 0)
        case "fglass":
            name = "frosted"
            uniforms.params = SIMD4(number("size", 5), 0, 0, 0)
        default:
            name = "copy"
        }
        guard let pipeline = effectPipeline(name) ?? effectPipeline("copy") else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<EffectUniforms>.stride, index: 0)
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentSamplerState(name == "mosaic" ? nearest : linear, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    // MARK: Transitions

    /// Matches `Transition` in the shader source.
    private struct TransitionUniforms {
        var progress: Float
        var vague: Float
        /// 1: through the rule image; 0: a plain crossfade.
        var ruled: Float
        var padding: Float = 0
    }

    /// Draws the old frame over `target` as it dissolves: plainly, or through a greyscale rule
    /// image (darker pixels first, `vague` softening the edge, in 0...255 levels).
    public func dissolve(old: MTLTexture, over target: MTLTexture, progress: Double, rule: CGImage?, vague: Double,
                         commandBuffer: MTLCommandBuffer) {
        if transitionPipeline == nil {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "quad_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "transition_fragment")
            let attachment = descriptor.colorAttachments[0]!
            attachment.pixelFormat = Self.pixelFormat
            attachment.isBlendingEnabled = true
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            transitionPipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
        }
        guard let pipeline = transitionPipeline, let encoder = begin(target, buffer: commandBuffer, load: .load) else { return }
        var uniforms = TransitionUniforms(progress: Float(min(1, max(0, progress))), vague: Float(max(1, vague)) / 255,
                                          ruled: rule == nil ? 0 : 1)
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(Self.fullVertices, length: MemoryLayout<Vertex>.stride * 4, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<TransitionUniforms>.stride, index: 0)
        encoder.setFragmentTexture(old, index: 0)
        encoder.setFragmentTexture(rule.flatMap { texture(for: $0) } ?? whiteTexture, index: 1)
        encoder.setFragmentSamplerState(linear, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }

    /// Copies `source` into `destination` (same size), e.g. to keep the outgoing frame.
    public func copy(_ source: MTLTexture, to destination: MTLTexture, commandBuffer: MTLCommandBuffer) {
        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        blit.copy(from: source, to: destination)
        blit.endEncoding()
    }

    /// Reads a readable target back as an image (CLI snapshots).
    public static func image(from texture: MTLTexture) -> CGImage? {
        let width = texture.width, height = texture.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        // BGRA, premultiplied.
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// The renderer's Metal shaders, compiled when it starts.
enum ArtemisMetalShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Vertex { float2 position; float2 uv; };
    struct VOut { float4 position [[position]]; float2 uv; };

    vertex VOut quad_vertex(uint id [[vertex_id]], const device Vertex *vertices [[buffer(0)]]) {
        VOut out;
        out.position = float4(vertices[id].position, 0, 1);
        out.uv = vertices[id].uv;
        return out;
    }

    struct Uniforms {
        float4 color;
        float4 multiply;
        float4 uvBounds;
        float2 texSize;
        float alpha;
        float textured;
        float grayscale;
        float negative;
        float filterMode;
        float feather;
    };

    struct PresentUniforms {
        float2 texel;
        float sharpness;
        float mode;
    };

    static float4 sampleClamped(texture2d<float> tex, sampler s, float2 uv, float4 bounds) {
        return tex.sample(s, clamp(uv, bounds.xy, bounds.zw));
    }

    static float4 clampPremul(float4 c) {
        c = clamp(c, 0.0, 1.0);
        c.rgb = min(c.rgb, float3(c.a));
        return c;
    }

    static float4 catmullWeights(float f) {
        float f2 = f * f;
        float f3 = f2 * f;
        return float4(
            -0.5 * f + f2 - 0.5 * f3,
            1.0 - 2.5 * f2 + 1.5 * f3,
            0.5 * f + 2.0 * f2 - 1.5 * f3,
            -0.5 * f2 + 0.5 * f3
        );
    }

    static float4 sampleCatmullRom(texture2d<float> tex, sampler s, float2 uv, float2 texSize, float4 bounds) {
        float2 texPos = uv * texSize;
        float2 fPos = floor(texPos - 0.5) + 0.5;
        float2 pp = texPos - fPos;
        float2 invSize = 1.0 / texSize;
        float4 wx = catmullWeights(pp.x);
        float4 wy = catmullWeights(pp.y);
        float4 sum = float4(0.0);
        float totalW = 0.0;
        for (int j = 0; j < 4; j++) {
            float y = (fPos.y + float(j - 1)) * invSize.y;
            float4 row = float4(0.0);
            float rowW = 0.0;
            for (int i = 0; i < 4; i++) {
                float x = (fPos.x + float(i - 1)) * invSize.x;
                float wi = wx[i];
                row += sampleClamped(tex, s, float2(x, y), bounds) * wi;
                rowW += wi;
            }
            sum += row * wy[j];
            totalW += rowW * wy[j];
        }
        return clampPremul(abs(totalW) > 1e-5 ? (sum / totalW) : tex.sample(s, uv));
    }

    static float lanczos2Weight(float x) {
        float ax = fabs(x);
        if (ax < 1e-5) { return 1.0; }
        if (ax >= 2.0) { return 0.0; }
        float pix = M_PI_F * ax;
        return (sin(pix) / pix) * (sin(pix * 0.5) / (pix * 0.5));
    }

    static float4 sampleLanczos2(texture2d<float> tex, sampler s, float2 uv, float2 texSize, float4 bounds) {
        float2 texPos = uv * texSize;
        float2 fPos = floor(texPos - 0.5) + 0.5;
        float2 pp = texPos - fPos;
        float2 invSize = 1.0 / texSize;
        float4 wx = float4(lanczos2Weight(pp.x + 1.0), lanczos2Weight(pp.x),
                           lanczos2Weight(pp.x - 1.0), lanczos2Weight(pp.x - 2.0));
        float4 wy = float4(lanczos2Weight(pp.y + 1.0), lanczos2Weight(pp.y),
                           lanczos2Weight(pp.y - 1.0), lanczos2Weight(pp.y - 2.0));
        float4 sum = float4(0.0);
        float totalW = 0.0;
        for (int j = 0; j < 4; j++) {
            float y = (fPos.y + float(j - 1)) * invSize.y;
            float4 row = float4(0.0);
            float rowW = 0.0;
            for (int i = 0; i < 4; i++) {
                float x = (fPos.x + float(i - 1)) * invSize.x;
                float wi = wx[i];
                row += sampleClamped(tex, s, float2(x, y), bounds) * wi;
                rowW += wi;
            }
            sum += row * wy[j];
            totalW += rowW * wy[j];
        }
        return clampPremul(abs(totalW) > 1e-5 ? (sum / totalW) : tex.sample(s, uv));
    }

    static float easuLuma(float3 c) {
        return c.b * 0.5 + (c.r * 0.5 + c.g);
    }

    static void easuSet(thread float2 &dir, thread float &len, float2 pp,
                        bool biS, bool biT, bool biU, bool biV,
                        float lA, float lB, float lC, float lD, float lE) {
        float w = 0.0;
        if (biS) { w = (1.0 - pp.x) * (1.0 - pp.y); }
        if (biT) { w = pp.x * (1.0 - pp.y); }
        if (biU) { w = (1.0 - pp.x) * pp.y; }
        if (biV) { w = pp.x * pp.y; }
        float lDC = lD - lC;
        float lCB = lC - lB;
        float lX = max(abs(lDC), abs(lCB));
        float dirX = lD - lB;
        dir.x += dirX * w;
        float lenX = (lX > 1e-6) ? clamp(abs(dirX) / lX, 0.0, 1.0) : 0.0;
        len += lenX * lenX * w;
        float lEC = lE - lC;
        float lCA = lC - lA;
        float lY = max(abs(lEC), abs(lCA));
        float dirY = lE - lA;
        dir.y += dirY * w;
        float lenY = (lY > 1e-6) ? clamp(abs(dirY) / lY, 0.0, 1.0) : 0.0;
        len += lenY * lenY * w;
    }

    static void easuTap(thread float4 &aC, thread float &aW, float2 off,
                        float2 dir, float2 len2, float lob, float clp, float4 c) {
        float2 v;
        v.x = (off.x * dir.x) + (off.y * dir.y);
        v.y = (off.x * (-dir.y)) + (off.y * dir.x);
        v *= len2;
        float d2 = min(dot(v, v), clp);
        float wB = 0.4 * d2 - 1.0;
        float wA = lob * d2 - 1.0;
        wB *= wB;
        wA *= wA;
        wB = 1.5625 * wB - 0.5625;
        float w = wB * wA;
        aC += c * w;
        aW += w;
    }

    static float4 sampleFSREASU(texture2d<float> tex, sampler s, float2 uv, float2 texSize, float4 bounds) {
        float2 texPos = uv * texSize;
        float2 fPos = floor(texPos - 0.5) + 0.5;
        float2 pp = texPos - fPos;
        float2 invSize = 1.0 / texSize;

        float4 b = sampleClamped(tex, s, (fPos + float2( 0.0, -1.0)) * invSize, bounds);
        float4 c = sampleClamped(tex, s, (fPos + float2( 1.0, -1.0)) * invSize, bounds);
        float4 e = sampleClamped(tex, s, (fPos + float2(-1.0,  0.0)) * invSize, bounds);
        float4 f = sampleClamped(tex, s, (fPos + float2( 0.0,  0.0)) * invSize, bounds);
        float4 g = sampleClamped(tex, s, (fPos + float2( 1.0,  0.0)) * invSize, bounds);
        float4 h = sampleClamped(tex, s, (fPos + float2( 2.0,  0.0)) * invSize, bounds);
        float4 i = sampleClamped(tex, s, (fPos + float2(-1.0,  1.0)) * invSize, bounds);
        float4 j = sampleClamped(tex, s, (fPos + float2( 0.0,  1.0)) * invSize, bounds);
        float4 k = sampleClamped(tex, s, (fPos + float2( 1.0,  1.0)) * invSize, bounds);
        float4 l = sampleClamped(tex, s, (fPos + float2( 2.0,  1.0)) * invSize, bounds);
        float4 n = sampleClamped(tex, s, (fPos + float2( 0.0,  2.0)) * invSize, bounds);
        float4 o = sampleClamped(tex, s, (fPos + float2( 1.0,  2.0)) * invSize, bounds);

        float bL = easuLuma(b.rgb), cL = easuLuma(c.rgb);
        float eL = easuLuma(e.rgb), fL = easuLuma(f.rgb), gL = easuLuma(g.rgb), hL = easuLuma(h.rgb);
        float iL = easuLuma(i.rgb), jL = easuLuma(j.rgb), kL = easuLuma(k.rgb), lL = easuLuma(l.rgb);
        float nL = easuLuma(n.rgb), oL = easuLuma(o.rgb);

        float2 dir = float2(0.0);
        float len = 0.0;
        easuSet(dir, len, pp, true,  false, false, false, bL, eL, fL, gL, jL);
        easuSet(dir, len, pp, false, true,  false, false, cL, fL, gL, hL, kL);
        easuSet(dir, len, pp, false, false, true,  false, fL, iL, jL, kL, nL);
        easuSet(dir, len, pp, false, false, false, true,  gL, jL, kL, lL, oL);

        float dirR = dot(dir, dir);
        bool zro = dirR < (1.0 / 32768.0);
        dir = zro ? float2(1.0, 0.0) : (dir * rsqrt(dirR));
        len = clamp(len * 0.5, 0.0, 1.0);
        len *= len;
        float stretch = dot(dir, dir) / max(abs(dir.x), abs(dir.y));
        float2 len2 = float2(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);
        float lob = 0.5 + ((0.25 - 0.04) - 0.5) * len;
        float clp = 1.0 / lob;

        float4 aC = float4(0.0);
        float aW = 0.0;
        easuTap(aC, aW, float2( 0.0, -1.0) - pp, dir, len2, lob, clp, b);
        easuTap(aC, aW, float2( 1.0, -1.0) - pp, dir, len2, lob, clp, c);
        easuTap(aC, aW, float2(-1.0,  0.0) - pp, dir, len2, lob, clp, e);
        easuTap(aC, aW, float2( 0.0,  0.0) - pp, dir, len2, lob, clp, f);
        easuTap(aC, aW, float2( 1.0,  0.0) - pp, dir, len2, lob, clp, g);
        easuTap(aC, aW, float2( 2.0,  0.0) - pp, dir, len2, lob, clp, h);
        easuTap(aC, aW, float2(-1.0,  1.0) - pp, dir, len2, lob, clp, i);
        easuTap(aC, aW, float2( 0.0,  1.0) - pp, dir, len2, lob, clp, j);
        easuTap(aC, aW, float2( 1.0,  1.0) - pp, dir, len2, lob, clp, k);
        easuTap(aC, aW, float2( 2.0,  1.0) - pp, dir, len2, lob, clp, l);
        easuTap(aC, aW, float2( 0.0,  2.0) - pp, dir, len2, lob, clp, n);
        easuTap(aC, aW, float2( 1.0,  2.0) - pp, dir, len2, lob, clp, o);

        float4 min4 = min(min(f, g), min(j, k));
        float4 max4 = max(max(f, g), max(j, k));
        float4 res = (abs(aW) > 1e-5) ? (aC / aW) : tex.sample(s, uv);
        return clampPremul(clamp(res, min4, max4));
    }

    // Premultiplied colour in and out; the layer's colour effects in the engine's order.
    fragment float4 quad_fragment(VOut in [[stage_in]], constant Uniforms &u [[buffer(0)]],
                                  texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        // Evaluate derivatives unconditionally before branching so SIMD quad lanes stay valid.
        float2 duv = fwidth(in.uv) * u.texSize;
        float4 c;
        if (u.textured > 0.5) {
            float2 halfTexel = 0.5 / max(u.texSize, float2(1.0));
            bool inBounds = all(in.uv >= u.uvBounds.xy - halfTexel) && all(in.uv <= u.uvBounds.zw + halfTexel);
            bool magnify = (duv.x < 0.98 || duv.y < 0.98);
            if (u.filterMode > 2.5 && inBounds && magnify) {
                c = sampleFSREASU(tex, s, in.uv, u.texSize, u.uvBounds);
            } else if (u.filterMode > 1.5 && inBounds && magnify) {
                c = sampleLanczos2(tex, s, in.uv, u.texSize, u.uvBounds);
            } else if (u.filterMode > 0.5 && inBounds && magnify) {
                c = sampleCatmullRom(tex, s, in.uv, u.texSize, u.uvBounds);
            } else {
                c = tex.sample(s, in.uv);
            }
        } else {
            c = u.color;
        }
        if (u.grayscale > 0.5) { c.rgb = float3(dot(c.rgb, float3(0.299, 0.587, 0.114))); }
        if (u.negative > 0.5) { c.rgb = c.a - c.rgb; }
        c.rgb *= u.multiply.rgb;
        if (u.feather > 0.0) {
            float edge0 = max(u.uvBounds.x, u.uvBounds.z - u.feather);
            if (in.uv.x > edge0) {
                c *= (1.0 - smoothstep(edge0, u.uvBounds.z, in.uv.x));
            }
        }
        return c * u.alpha;
    }

    fragment float4 present_fragment(VOut in [[stage_in]], constant PresentUniforms &p [[buffer(0)]],
                                     texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        float4 b4 = tex.sample(s, in.uv + float2(0.0, -p.texel.y));
        float4 d4 = tex.sample(s, in.uv + float2(-p.texel.x, 0.0));
        float4 e4 = tex.sample(s, in.uv);
        float4 f4 = tex.sample(s, in.uv + float2(p.texel.x, 0.0));
        float4 h4 = tex.sample(s, in.uv + float2(0.0, p.texel.y));
        float3 b = b4.rgb, d = d4.rgb, e = e4.rgb, f = f4.rgb, h = h4.rgb;
        float3 outRGB = e;
        if (p.mode > 1.5) {
            // AMD FidelityFX FSR 1.0 RCAS (robust contrast-adaptive sharpening).
            float bL = b.b * 0.5 + (b.r * 0.5 + b.g);
            float dL = d.b * 0.5 + (d.r * 0.5 + d.g);
            float eL = e.b * 0.5 + (e.r * 0.5 + e.g);
            float fL = f.b * 0.5 + (f.r * 0.5 + f.g);
            float hL = h.b * 0.5 + (h.r * 0.5 + h.g);
            float nz = 0.25 * (bL + dL + fL + hL) - eL;
            float rangeL = max(max(bL, dL), max(eL, max(fL, hL))) - min(min(bL, dL), min(eL, min(fL, hL)));
            nz = clamp(abs(nz) / max(rangeL, 1e-5), 0.0, 1.0);
            nz = -0.5 * nz + 1.0;
            float3 mn4 = min(min(b, d), min(f, h));
            float3 mx4 = max(max(b, d), max(f, h));
            float3 hitMin = mn4 / max(4.0 * mx4, float3(1e-5));
            float3 hitMax = (1.0 - mx4) / min(4.0 * mn4 - 4.0, float3(-1e-5));
            float3 lobeRGB = max(-hitMin, hitMax);
            float stops = (1.0 - p.sharpness) * 1.8;
            float sharp = exp2(-stops);
            float lobe = max(-0.1875, min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0)) * sharp * nz;
            outRGB = (lobe * (b + d + f + h) + e) / (4.0 * lobe + 1.0);
        } else if (p.mode > 0.5) {
            // AMD FidelityFX CAS (5-tap adaptive sharpening).
            float3 mn = min(min(min(b, d), min(f, h)), e);
            float3 mx = max(max(max(b, d), max(f, h)), e);
            float3 amp = sqrt(clamp(min(mn, 1.0 - mx) / max(mx, float3(1e-5)), 0.0, 1.0));
            float peak = -1.0 / mix(8.0, 5.0, p.sharpness);
            float3 w = amp * peak;
            outRGB = (e + w * (b + d + f + h)) / (1.0 + 4.0 * w);
        }
        outRGB = clamp(outRGB, 0.0, max(e4.a, 0.0));
        return float4(outRGB, e4.a);
    }

    struct Effect { float4 color; float2 texel; float2 padding; float4 params; float4 weights0; float4 weights1; };

    static float4 unpremultiply(float4 c) { return c.a > 0 ? float4(c.rgb / c.a, c.a) : float4(0); }
    static float4 premultiply(float4 c) { return float4(c.rgb * c.a, c.a); }

    fragment float4 effect_copy(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        return tex.sample(s, in.uv);
    }
    fragment float4 effect_multiply(VOut in [[stage_in]], constant Effect &e [[buffer(0)]],
                                    texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        float4 c = tex.sample(s, in.uv);
        return float4(c.rgb * e.color.rgb, c.a);
    }
    fragment float4 effect_add(VOut in [[stage_in]], constant Effect &e [[buffer(0)]],
                               texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        float4 c = unpremultiply(tex.sample(s, in.uv));
        return premultiply(float4(clamp(c.rgb + e.color.rgb, 0.0, 1.0), c.a));
    }
    fragment float4 effect_gray(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        float4 c = tex.sample(s, in.uv);
        return float4(float3(dot(c.rgb, float3(0.298912, 0.586611, 0.114478))), c.a);
    }
    fragment float4 effect_sepia(VOut in [[stage_in]], constant Effect &e [[buffer(0)]],
                                 texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        float4 c = tex.sample(s, in.uv);
        float y = dot(c.rgb, float3(0.298912, 0.586611, 0.114478));
        return float4(min(y * e.color.rgb, float3(c.a)), c.a);
    }
    fragment float4 effect_negative(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        float4 c = tex.sample(s, in.uv);
        return float4(c.a - c.rgb, c.a);
    }
    static float4 blur(VOut in, constant Effect &e, texture2d<float> tex, sampler s, float2 step) {
        float w[8] = { e.weights0.x, e.weights0.y, e.weights0.z, e.weights0.w,
                       e.weights1.x, e.weights1.y, e.weights1.z, e.weights1.w };
        float4 sum = tex.sample(s, in.uv) * w[0];
        for (int i = 1; i < 8; i++) {
            sum += (tex.sample(s, in.uv + step * float(i)) + tex.sample(s, in.uv - step * float(i))) * w[i];
        }
        return sum;
    }
    fragment float4 effect_blur_h(VOut in [[stage_in]], constant Effect &e [[buffer(0)]],
                                  texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        return blur(in, e, tex, s, float2(e.texel.x, 0));
    }
    fragment float4 effect_blur_v(VOut in [[stage_in]], constant Effect &e [[buffer(0)]],
                                  texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        return blur(in, e, tex, s, float2(0, e.texel.y));
    }
    fragment float4 effect_mosaic(VOut in [[stage_in]], constant Effect &e [[buffer(0)]],
                                  texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        // size: cells down; ratio: width / height.
        float h = max(e.params.x, 1.0);
        float2 grid = float2(h * max(e.params.y, 0.01), h);
        return tex.sample(s, floor(in.uv * grid) / grid);
    }
    fragment float4 effect_raster(VOut in [[stage_in]], constant Effect &e [[buffer(0)]],
                                  texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        // A sideways wave down the screen: inter (degrees over the screen height) sets the
        // spacing, angle moves it each frame, size the swing.
        float2 uv = in.uv;
        uv.x += sin((uv.y * e.params.y - e.params.x) * M_PI_F / 180.0) * e.params.z;
        return tex.sample(s, uv);
    }
    fragment float4 effect_swirl(VOut in [[stage_in]], constant Effect &e [[buffer(0)]],
                                 texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        float2 d = in.uv - 0.5;
        float r = length(d);
        float a = e.params.x * e.params.y * 10.0 * M_PI_F * max(0.0, 0.5 - r) * 2.0;
        float2 rotated = float2(d.x * cos(a) - d.y * sin(a), d.x * sin(a) + d.y * cos(a));
        return tex.sample(s, rotated + 0.5);
    }
    fragment float4 effect_frosted(VOut in [[stage_in]], constant Effect &e [[buffer(0)]],
                                   texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        float2 noise = fract(sin(float2(dot(in.uv, float2(12.9898, 78.233)), dot(in.uv, float2(39.346, 11.135)))) * 43758.5453);
        return tex.sample(s, in.uv + (noise - 0.5) * e.params.x * e.texel * 2.0);
    }

    struct Transition { float progress; float vague; float ruled; float padding; };

    fragment float4 transition_fragment(VOut in [[stage_in]], constant Transition &t [[buffer(0)]],
                                        texture2d<float> old [[texture(0)]], texture2d<float> rule [[texture(1)]],
                                        sampler s [[sampler(0)]]) {
        float4 c = old.sample(s, in.uv);
        float keep;
        if (t.ruled > 0.5) {
            float value = rule.sample(s, in.uv).r;
            float threshold = t.progress * (1.0 + t.vague) - t.vague;
            keep = clamp((value - threshold) / t.vague, 0.0, 1.0);
        } else {
            keep = 1.0 - t.progress;
        }
        return c * keep;
    }
    """
}
