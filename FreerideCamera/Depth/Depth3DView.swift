@preconcurrency import AVFoundation
import Metal
import os

/// Draws a video deeper than it was filmed, from how near everything in it is.
/// Used for playing and exporting alike.
enum Depth3DView {
    /// Optional downward camera pitch in 3D view (`Off` by default for all clips so aimed-down wide shots keep their skyline and full width).
    enum Tilt: String, CaseIterable, Codable, Equatable, Sendable {
        case off
        case low
        case high

        var label: String {
            switch self {
            case .off: "Off"
            case .low: "Low"
            case .high: "High"
            }
        }

        /// Virtual downward tilt angle in radians.
        var radians: Float {
            switch self {
            case .off: 0
            case .low: 0.06
            case .high: 0.12
            }
        }
    }

    /// The camera's own movement. It shows places the video didn't, so more of it breaks up trees.
    private static let sway: Float = 1.3
    /// Light and shade that bring out the relief.
    private static let shade: Float = 1.4
    /// Default 3D tilt across all clips (`Off`, 0 rad). `High` (0.12 rad) reproduces the original pitched-down look.
    static let defaultTilt: Tilt = .off
    static let defaultDown: Float = defaultTilt.radians
    /// How much near things streak.
    private static let blur: Float = 0.035
    /// Crisper snow up close. Too much breaks up trees.
    private static let texture: Float = 0.6

    /// Builds rendering geometry & instruction shared by live `AVPlayer` playback and direct `OverlayExporter` GPU pipelines.
    static func instruction(for track: AVAssetTrack, depth: DepthFile?, start: Double = 0, shortSide: CGFloat? = nil,
                            besideOriginal: Bool = false, down: Float = Depth3DView.defaultDown) async throws -> (instruction: Instruction, renderSize: CGSize) {
        let (size, turn) = try await track.load(.naturalSize, .preferredTransform)
        let placement = HUDPlacement(transform: turn, size: size)
        let shown = placement.uprightSize
        let scale = shortSide.map { min(1, $0 / min(shown.width, shown.height)) } ?? 1
        let one = CGSize(width: (shown.width * scale / 2).rounded() * 2, height: (shown.height * scale / 2).rounded() * 2)
        let place = besideOriginal ? secondPlace(one) : .zero
        let renderSize = CGSize(width: one.width + place.x, height: one.height + place.y)
        // Small pictures get smoother edges; 4K has points enough.
        let samples = besideOriginal ? 2 : shortSide == nil && min(shown.width, shown.height) <= 1080 ? 4 : 1
        let inst = Instruction(track: track.trackID, depth: depth, start: start, placement: placement, storedSize: size,
                               samples: samples, size: one, place: place, isNativeScale: scale >= 0.999, down: down)
        return (inst, renderSize)
    }

    /// `start` is where the part that `depth` belongs to begins in `asset`. `shortSide` limits the size.
    /// `besideOriginal` puts the untouched video next to it: on the left of an upright one, above a wide one. Only that works without `depth`.
    static func composition(for asset: AVAsset, depth: DepthFile?, start: Double = 0, shortSide: CGFloat? = nil,
                            besideOriginal: Bool = false, down: Float = Depth3DView.defaultDown) async throws -> AVVideoComposition {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw DepthMaker.Failure.noVideo }
        let (formats, fps) = try await track.load(.formatDescriptions, .nominalFrameRate)
        let (inst, renderSize) = try await instruction(for: track, depth: depth, start: start, shortSide: shortSide,
                                                       besideOriginal: besideOriginal, down: down)

        let result = AVMutableVideoComposition()
        result.renderSize = renderSize
        result.frameDuration = CMTime(value: 1, timescale: fps >= 45 ? 60 : 30)
        result.sourceTrackIDForFrameTiming = track.trackID  // every picture at its own time
        func tag(_ key: CFString) -> String? { formats.first.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) as? String } }
        let transfer = tag(kCMFormatDescriptionExtension_TransferFunction)
        let isHDR = transfer == AVVideoTransferFunction_ITU_R_2100_HLG
        if let primaries = tag(kCMFormatDescriptionExtension_ColorPrimaries), let transfer, let matrix = tag(kCMFormatDescriptionExtension_YCbCrMatrix) {
            // The same colours as the video, so nothing is converted.
            (result.colorPrimaries, result.colorTransferFunction, result.colorYCbCrMatrix) = (primaries, transfer, matrix)
        }
        result.customVideoCompositorClass = isHDR ? HDRCompositor.self : Compositor.self
        result.instructions = [inst]
        return result
    }

    /// Where the second of two videos goes.
    static func secondPlace(_ size: CGSize) -> CGPoint { size.height >= size.width ? CGPoint(x: size.width, y: 0) : CGPoint(x: 0, y: size.height) }

    final class Instruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
        let timeRange = CMTimeRange(start: .zero, duration: .positiveInfinity)
        let enablePostProcessing = false
        let containsTweening = true  // it moves even where the video doesn't
        let requiredSourceTrackIDs: [NSValue]?
        let passthroughTrackID = kCMPersistentTrackID_Invalid
        let track: CMPersistentTrackID
        let depth: DepthFile?
        let start: Double
        /// From upright to stored places in the picture, both from 0 to 1.
        let toStored: CGAffineTransform
        let samples: Int
        /// Of one video, and where it goes. The original fills the rest.
        let size: CGSize, place: CGPoint
        let isNativeScale: Bool
        let down: Float

        init(track: CMPersistentTrackID, depth: DepthFile?, start: Double, placement: HUDPlacement, storedSize: CGSize, samples: Int,
             size: CGSize, place: CGPoint, isNativeScale: Bool = false, down: Float = Depth3DView.defaultDown) {
            (self.track, self.depth, self.start, self.samples, self.size, self.place, self.isNativeScale, self.down) = (
                track, depth, start, samples, size, place, isNativeScale, down)
            requiredSourceTrackIDs = [NSNumber(value: track)]
            toStored = CGAffineTransform(scaleX: placement.uprightSize.width, y: placement.uprightSize.height)
                .concatenating(placement.transform.inverted())
                .concatenating(CGAffineTransform(scaleX: 1 / storedSize.width, y: 1 / storedSize.height))
        }
    }

    class Compositor: NSObject, AVVideoCompositing, @unchecked Sendable {
        class var pixelFormat: OSType { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
        private var attributes: [String: any Sendable] {
            [kCVPixelBufferPixelFormatTypeKey as String: Self.pixelFormat, kCVPixelBufferMetalCompatibilityKey as String: true]
        }
        var sourcePixelBufferAttributes: [String: any Sendable]? { attributes }
        var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] { attributes }
        var supportsHDRSourceFrames: Bool { Self.pixelFormat != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
        var supportsWideColorSourceFrames: Bool { true }

        private let queue = DispatchQueue(label: "depth.view", qos: .userInitiated)
        private let painter = Painter()

        func renderContextChanged(_ context: AVVideoCompositionRenderContext) {}

        func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
            queue.async { [painter] in
                autoreleasepool {
                    guard let instruction = request.videoCompositionInstruction as? Instruction,
                          let source = request.sourceFrame(byTrackID: instruction.track),
                          let target = request.renderContext.newPixelBuffer(), let painter else {
                        return request.finish(with: DepthMaker.Failure.noVideo)
                    }
                    do {
                        nonisolated(unsafe) let src = source
                        nonisolated(unsafe) let dst = target
                        let commands = try painter.draw(src, into: dst, at: request.compositionTime.seconds - instruction.start, instruction)
                        commands.addCompletedHandler { commands in
                            withExtendedLifetime(src) {
                                if let error = commands.error { request.finish(with: error) } else { request.finish(withComposedVideoFrame: dst) }
                            }
                        }
                        commands.commit()
                    } catch {
                        request.finish(with: error)
                    }
                }
            }
        }
    }

    final class HDRCompositor: Compositor, @unchecked Sendable {
        override class var pixelFormat: OSType { kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange }
    }

    /// Drives the 3D and side-by-side Metal kernels on one queue at a time, reusing all GPU textures & MPS blurs.
    /// Used both by `Compositor` (live `AVPlayer` playback) and directly by `OverlayExporter` (zero intermediate 4K buffers).
    final class Painter: @unchecked Sendable {
        private struct Metal: @unchecked Sendable {
            let device: MTLDevice, queue: MTLCommandQueue
            let edgesH, edgesV, grow, shrink, relief, tiles, highest, viewNV12, plainNV12: MTLComputePipelineState
        }
        private static let shared: Metal? = {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: shader, options: nil) else { return nil }
            func pipeline(_ name: String) -> MTLComputePipelineState? {
                library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
            }
            guard let edgesH = pipeline("edgesH"), let edgesV = pipeline("edgesV"),
                  let grow = pipeline("grow"), let shrink = pipeline("shrink"), let relief = pipeline("relief"),
                  let tiles = pipeline("tiles"), let highest = pipeline("highest"),
                  let viewNV12 = pipeline("viewNV12"), let plainNV12 = pipeline("plainNV12") else { return nil }
            return Metal(device: device, queue: queue, edgesH: edgesH, edgesV: edgesV, grow: grow, shrink: shrink,
                         relief: relief, tiles: tiles, highest: highest, viewNV12: viewNV12, plainNV12: plainNV12)
        }()

        private struct Uniforms {
            var move: SIMD3<Float>
            var invZoom: Float
            var blur: Float
            var samples: Int32
            var strength: Float
            var down: Float
            var texture: Float
            var closer: Float
            var cosDown: Float
            var sinDown: Float
            var isHDR: Int32
            var normSize: SIMD2<Float>
            var invNormSize: SIMD2<Float>
            var outSize: SIMD2<Float>
            var invOutSize: SIMD2<Float>
            var toStoredX: SIMD2<Float>
            var toStoredY: SIMD2<Float>
            var toStoredOrigin: SIMD2<Float>
            var ring0: SIMD2<Float>
            var ring1: SIMD2<Float>
            var ring2: SIMD2<Float>
            var ring3: SIMD2<Float>
            var ring4: SIMD2<Float>
            var ring5: SIMD2<Float>
            var ring6: SIMD2<Float>
            var ring7: SIMD2<Float>
            var uvRing0: SIMD2<Float>
            var uvRing1: SIMD2<Float>
            var uvRing2: SIMD2<Float>
            var uvRing3: SIMD2<Float>
            var uvRing4: SIMD2<Float>
            var uvRing5: SIMD2<Float>
            var uvRing6: SIMD2<Float>
            var uvRing7: SIMD2<Float>
            /// In points of the chroma plane (luma = 2x).
            var placeChroma: SIMD2<UInt32>
            var sizeChroma: SIMD2<UInt32>
            var plainNative: Int32
            var pad: Int32 = 0
        }

        /// Textures for one depth picture. Used again once no frame is being drawn from them.
        private final class DepthTextures: @unchecked Sendable {
            /// How many frames under way still read these.
            let users = OSAllocatedUnfairLock(initialState: 0)
            let depthWidth: Int, depthHeight: Int
            let small: MTLTexture
            let edgesTmp: MTLTexture
            let sharp: MTLTexture
            let grown: MTLTexture
            let quarter: MTLTexture
            let relief: MTLTexture
            let tiles: MTLTexture
            let highest: MTLTexture

            init(depthWidth: Int, depthHeight: Int, small: MTLTexture, edgesTmp: MTLTexture, sharp: MTLTexture, grown: MTLTexture,
                 quarter: MTLTexture, relief: MTLTexture, tiles: MTLTexture, highest: MTLTexture) {
                (self.depthWidth, self.depthHeight) = (depthWidth, depthHeight)
                (self.small, self.edgesTmp, self.sharp, self.grown) = (small, edgesTmp, sharp, grown)
                (self.quarter, self.relief, self.tiles, self.highest) = (quarter, relief, tiles, highest)
            }
        }

        private let metal: Metal
        private var cache: CVMetalTextureCache
        private var depthSlots: [DepthTextures] = []
        private var near: (index: Int, slot: DepthTextures)?

        init?() {
            guard let metal = Self.shared else { return nil }
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(nil, nil, metal.device, nil, &cache)
            guard let cache else { return nil }
            self.metal = metal
            self.cache = cache
        }

        func makeCommandBuffer() -> MTLCommandBuffer? {
            metal.queue.makeCommandBuffer()
        }

        private func texture(_ buffer: CVPixelBuffer, plane: Int) throws -> (MTLTexture, CVMetalTexture) {
            let is10Bit = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            let format: MTLPixelFormat = plane == 0 ? (is10Bit ? .r16Unorm : .r8Unorm) : (is10Bit ? .rg16Unorm : .rg8Unorm)
            var made: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format, CVPixelBufferGetWidthOfPlane(buffer, plane),
                                                      CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &made)
            guard let made, let texture = CVMetalTextureGetTexture(made) else { throw VideoRecorder.Failure.cannotWrite }
            return (texture, made)
        }

        private func makeTex(_ format: MTLPixelFormat, _ width: Int, _ height: Int, shared: Bool = false) throws -> MTLTexture {
            let kind = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            kind.usage = shared ? .shaderRead : [.shaderRead, .shaderWrite]
            kind.storageMode = shared ? .shared : .private
            guard let texture = metal.device.makeTexture(descriptor: kind) else { throw VideoRecorder.Failure.cannotWrite }
            return texture
        }

        private func acquireDepthSlot(width: Int, height: Int) throws -> DepthTextures {
            if depthSlots.first?.depthWidth != width || depthSlots.first?.depthHeight != height {
                depthSlots.removeAll()
                near = nil
            }
            // The CPU writes into these, so not while a frame that is still being drawn reads them.
            if let free = depthSlots.first(where: { $0.users.withLock { $0 == 0 } }) { return free }
            let isUpright = height >= width
            let sw = isUpright ? 540 : 960, sh = isUpright ? 960 : 540
            let qw = sw / 4, qh = sh / 4
            let tw = sw / 20, th = sh / 20
            let slot = DepthTextures(
                depthWidth: width, depthHeight: height,
                small: try makeTex(.r8Unorm, width, height, shared: true),
                edgesTmp: try makeTex(.rg16Float, sw, sh),
                sharp: try makeTex(.r16Float, sw, sh),
                grown: try makeTex(.r16Float, sw, sh),
                quarter: try makeTex(.r16Float, qw, qh),
                relief: try makeTex(.rg16Float, qw, qh),
                tiles: try makeTex(.r16Float, tw, th),
                highest: try makeTex(.r16Float, tw, th)
            )
            depthSlots.append(slot)
            return slot
        }

        private func run(_ pipeline: MTLComputePipelineState, _ textures: [MTLTexture], width: Int, height: Int,
                         _ commands: MTLCommandBuffer, _ uniforms: Uniforms? = nil) {
            guard let encoder = commands.makeComputeCommandEncoder() else { return }
            encoder.setComputePipelineState(pipeline)
            for (index, texture) in textures.enumerated() { encoder.setTexture(texture, index: index) }
            if var uniforms { encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0) }
            let tgW = max(1, min(16, pipeline.threadExecutionWidth))
            let tgH = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / tgW))
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1))
            encoder.endEncoding()
        }

        /// Creates a command buffer and encodes 3D/side-by-side rendering (not committed yet; used by `Compositor`).
        func draw(_ source: CVPixelBuffer, into target: CVPixelBuffer, at time: Double, _ instruction: Instruction) throws -> MTLCommandBuffer {
            guard let commands = metal.queue.makeCommandBuffer() else { throw VideoRecorder.Failure.cannotWrite }
            try encode(source, into: target, at: time, instruction, into: commands)
            return commands
        }

        /// Encodes 3D and/or side-by-side rendering directly onto an existing `MTLCommandBuffer` so callers (like `OverlayExporter`)
        /// can chain in-place HUD compositing in the exact same GPU submission with zero intermediate 4K copies.
        func encode(_ source: CVPixelBuffer, into target: CVPixelBuffer, at time: Double, _ instruction: Instruction,
                    into commands: MTLCommandBuffer) throws {
            let is10Bit = CVPixelBufferGetPixelFormatType(target) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            if is10Bit {
                CVBufferSetAttachment(target, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
                CVBufferSetAttachment(target, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
                CVBufferSetAttachment(target, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            }

            if let depth = instruction.depth, case let index = depth.index(at: time), near?.index != index {
                let slot = try acquireDepthSlot(width: depth.width, height: depth.height)
                let bytes = try depth.picture(index)
                bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                    slot.small.replace(region: MTLRegionMake2D(0, 0, depth.width, depth.height),
                                       mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: depth.width)
                }
                let sw = slot.sharp.width, sh = slot.sharp.height
                let qw = slot.quarter.width, qh = slot.quarter.height
                let tw = slot.tiles.width, th = slot.tiles.height
                // Separable 11-tap horizontal + vertical edge sharpening (5.3x fewer texture fetches, exact math).
                run(metal.edgesH, [slot.small, slot.edgesTmp], width: sw, height: sh, commands)
                run(metal.edgesV, [slot.edgesTmp, slot.small, slot.sharp], width: sw, height: sh, commands)
                run(metal.grow, [slot.sharp, slot.grown], width: sw, height: sh, commands)
                run(metal.shrink, [slot.small, slot.quarter], width: qw, height: qh, commands)
                run(metal.relief, [slot.quarter, slot.relief], width: qw, height: qh, commands)
                // No line of sight reaches further than one of these covers, so what is higher needs no looking at.
                run(metal.tiles, [slot.grown, slot.tiles], width: tw, height: th, commands)
                run(metal.highest, [slot.tiles, slot.highest], width: tw, height: th, commands)
                near = (index, slot)
            }

            let sway = Float(time * 2 * .pi / 4), place = instruction.toStored, more = Depth3DView.sway
            let outW = Float(instruction.size.width), outH = Float(instruction.size.height)
            let maxSide = max(outW, outH)
            let normSize = SIMD2<Float>(outW / maxSide, outH / maxSide)
            let invNormSize = SIMD2<Float>(1 / normSize.x, 1 / normSize.y)
            let down = instruction.down
            let focal: Float = 0.42
            let closer = normSize.y * 0.5 / tan(atan(normSize.y * 0.5 / focal) - down)
            let toX = SIMD2<Float>(Float(place.a), Float(place.b))
            let toY = SIMD2<Float>(Float(place.c), Float(place.d))
            let toOrigin = SIMD2<Float>(Float(place.tx), Float(place.ty))
            // Circular aspect-corrected ring (~21 px at 4K, ~10.5 px at 1080p) in both portrait and landscape.
            func ringOffset(_ i: Int) -> (stored: SIMD2<Float>, uv: SIMD2<Float>) {
                let a = Float(i) * 0.78539816
                let r: Float = 0.0055
                let du = cos(a) * r * invNormSize.x, dv = sin(a) * r * invNormSize.y
                return (toX * du + toY * dv, SIMD2<Float>(du, dv))
            }
            let r0 = ringOffset(0), r1 = ringOffset(1), r2 = ringOffset(2), r3 = ringOffset(3)
            let r4 = ringOffset(4), r5 = ringOffset(5), r6 = ringOffset(6), r7 = ringOffset(7)
            let chromaW = UInt32(instruction.size.width / 2), chromaH = UInt32(instruction.size.height / 2)
            var uniforms = Uniforms(
                move: [0.022 * more * sin(sway), 0.010 * more * sin(sway * 0.5), 0.05 + 0.02 * sin(sway * 0.5)],
                invZoom: 1 / (1.03 + 0.045 * more),
                blur: Depth3DView.blur,
                samples: Int32(instruction.samples),
                strength: Depth3DView.shade,
                down: down,
                texture: Depth3DView.texture,
                closer: closer,
                cosDown: cos(down),
                sinDown: sin(down),
                isHDR: is10Bit ? 1 : 0,
                normSize: normSize,
                invNormSize: invNormSize,
                outSize: SIMD2<Float>(outW, outH),
                invOutSize: SIMD2<Float>(1 / outW, 1 / outH),
                toStoredX: toX,
                toStoredY: toY,
                toStoredOrigin: toOrigin,
                ring0: r0.stored, ring1: r1.stored, ring2: r2.stored, ring3: r3.stored,
                ring4: r4.stored, ring5: r5.stored, ring6: r6.stored, ring7: r7.stored,
                uvRing0: r0.uv, uvRing1: r1.uv, uvRing2: r2.uv, uvRing3: r3.uv,
                uvRing4: r4.uv, uvRing5: r5.uv, uvRing6: r6.uv, uvRing7: r7.uv,
                placeChroma: .zero,
                sizeChroma: SIMD2<UInt32>(chromaW, chromaH),
                plainNative: instruction.isNativeScale ? 1 : 0
            )

            let srcY = try texture(source, plane: 0), srcUV = try texture(source, plane: 1)
            let dstY = try texture(target, plane: 0), dstUV = try texture(target, plane: 1)
            let used = [srcY.1, srcUV.1, dstY.1, dstUV.1]

            // Fused NV12 luma+chroma passes: zero duplicate raymarching on chroma plane.
            if instruction.place != .zero {
                uniforms.placeChroma = .zero
                run(metal.plainNV12, [srcY.0, srcUV.0, dstY.0, dstUV.0], width: Int(chromaW), height: Int(chromaH), commands, uniforms)
            }
            uniforms.placeChroma = SIMD2<UInt32>(UInt32(instruction.place.x / 2), UInt32(instruction.place.y / 2))
            if instruction.depth != nil, let slot = near?.slot {
                run(metal.viewNV12, [srcY.0, srcUV.0, slot.grown, slot.relief, slot.highest, dstY.0, dstUV.0],
                    width: Int(chromaW), height: Int(chromaH), commands, uniforms)
            } else {
                run(metal.plainNV12, [srcY.0, srcUV.0, dstY.0, dstUV.0], width: Int(chromaW), height: Int(chromaH), commands, uniforms)
            }
            let depthInUse = instruction.depth == nil ? nil : near?.slot
            depthInUse?.users.withLock { $0 += 1 }
            commands.addCompletedHandler { [used] _ in  // alive until drawn
                _ = used.count
                depthInUse?.users.withLock { $0 -= 1 }
            }
            CVMetalTextureCacheFlush(cache, 0)
        }

        private static let shader = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            float3 move;
            float invZoom;
            float blur;
            int samples;
            float strength;
            float down;
            float texture;
            float closer;
            float cosDown;
            float sinDown;
            int isHDR;
            float2 normSize;
            float2 invNormSize;
            float2 outSize;
            float2 invOutSize;
            float2 toStoredX;
            float2 toStoredY;
            float2 toStoredOrigin;
            float2 ring[8];
            float2 uvRing[8];
            uint2 placeChroma;
            uint2 sizeChroma;
            int plainNative;
            int pad;
        };

        // Separable pass 1 of 11x11 min/max edge sharpening (horizontal 11-tap).
        kernel void edgesH(texture2d<half> depth [[texture(0)]], texture2d<half, access::write> out [[texture(1)]],
                           uint2 id [[thread_position_in_grid]]) {
            uint w = out.get_width(), h = out.get_height();
            if (id.x >= w || id.y >= h) return;
            constexpr sampler smooth(filter::linear, address::clamp_to_edge);
            float2 invSize = 1.0f / float2(w, h);
            float2 at = (float2(id) + 0.5f) * invSize;
            half lo = 1.0h, hi = 0.0h;
            for (int dx = -5; dx <= 5; dx++) {
                half v = depth.sample(smooth, float2(at.x + float(dx) * invSize.x, at.y)).r;
                lo = min(lo, v); hi = max(hi, v);
            }
            out.write(half4(lo, hi, 0.0h, 0.0h), id);
        }

        // Separable pass 2 of 11x11 min/max edge sharpening (vertical 11-tap, exact equivalence to 121-tap 2D box).
        kernel void edgesV(texture2d<half, access::read> horiz [[texture(0)]], texture2d<half> depth [[texture(1)]],
                           texture2d<half, access::write> out [[texture(2)]], uint2 id [[thread_position_in_grid]]) {
            uint w = out.get_width(), h = out.get_height();
            if (id.x >= w || id.y >= h) return;
            constexpr sampler smooth(filter::linear, address::clamp_to_edge);
            int lastY = int(h) - 1;
            half lo = 1.0h, hi = 0.0h;
            for (int dy = -5; dy <= 5; dy++) {
                half2 lh = horiz.read(uint2(id.x, uint(clamp(int(id.y) + dy, 0, lastY)))).rg;
                lo = min(lo, lh.x); hi = max(hi, lh.y);
            }
            half here = depth.sample(smooth, (float2(id) + 0.5f) / float2(w, h)).r;
            half res = (hi - lo > 0.05h) ? (here > lo + 0.35h * (hi - lo) ? hi : lo) : here;
            out.write(half4(res, 0.0h, 0.0h, 0.0h), id);
        }

        // A rim of background that moves with a rock doesn't show. A rim of rock left on the background does.
        kernel void grow(texture2d<half, access::read> depth [[texture(0)]], texture2d<half, access::write> out [[texture(1)]],
                         uint2 id [[thread_position_in_grid]]) {
            int2 dims = int2(out.get_width(), out.get_height());
            if (int(id.x) >= dims.x || int(id.y) >= dims.y) return;
            int2 last = dims - 1;
            half here = depth.read(id).r, high = here;
            for (int y = -3; y <= 3; y++) for (int x = -3; x <= 3; x++)
                if (x * x + y * y <= 10) high = max(high, depth.read(uint2(clamp(int2(id) + int2(x, y), int2(0), last))).r);
            out.write(half4(high - here > 0.03h ? high : here, 0.0h, 0.0h, 0.0h), id);
        }

        kernel void shrink(texture2d<half> depth [[texture(0)]], texture2d<half, access::write> out [[texture(1)]],
                           uint2 id [[thread_position_in_grid]]) {
            uint w = out.get_width(), h = out.get_height();
            if (id.x >= w || id.y >= h) return;
            constexpr sampler smooth(filter::linear, address::clamp_to_edge);
            out.write(half4(depth.sample(smooth, (float2(id) + 0.5f) / float2(w, h)).r, 0.0h, 0.0h, 0.0h), id);
        }

        // Edge-stopping bilateral depth relief on quarter-res depth: sculpts continuous snow rolls and ridges
        // while rejecting depth jumps (trees, rocks, skiers) so foreground silhouettes never bleed halos onto background snow.
        kernel void relief(texture2d<half, access::read> quarter [[texture(0)]],
                           texture2d<half, access::write> out [[texture(1)]], uint2 id [[thread_position_in_grid]]) {
            int2 dims = int2(out.get_width(), out.get_height());
            if (int(id.x) >= dims.x || int(id.y) >= dims.y) return;
            int2 last = dims - 1;
            float center = float(quarter.read(id).r);

            // Tight bilateral smooth (sigma_s = 1.2, sigma_r = 0.022)
            float hSum = 0.0f, hW = 0.0f;
            for (int dy = -2; dy <= 2; dy++) {
                int cy = clamp(int(id.y) + dy, 0, last.y);
                for (int dx = -2; dx <= 2; dx++) {
                    float d = float(quarter.read(uint2(clamp(int(id.x) + dx, 0, last.x), cy)).r);
                    float dd = d - center;
                    float w = exp(-float(dx * dx + dy * dy) / 2.88f - (dd * dd) / 0.00097f);
                    hSum += d * w;
                    hW += w;
                }
            }
            float here = hSum / max(hW, 1e-5f);

            // Broad bilateral surface (stride 2, radius 12 -> sigma_s = 6.5, sigma_r = 0.024)
            float aSum = 0.0f, aW = 0.0f, totalSpatial = 0.0f, edgeEnergy = 0.0f;
            for (int dy = -12; dy <= 12; dy += 2) {
                int cy = clamp(int(id.y) + dy, 0, last.y);
                for (int dx = -12; dx <= 12; dx += 2) {
                    float r2 = float(dx * dx + dy * dy);
                    if (r2 > 144.0f) continue;
                    float ws = exp(-r2 / 84.5f);
                    float d = float(quarter.read(uint2(clamp(int(id.x) + dx, 0, last.x), cy)).r);
                    float dd = d - center;
                    float wr = exp(-(dd * dd) / 0.00115f);
                    float w = ws * wr;
                    aSum += d * w;
                    aW += w;
                    totalSpatial += ws;
                    if (r2 <= 25.0f && abs(dd) > 0.05f) edgeEnergy = max(edgeEnergy, ws);
                }
            }
            float beside = aSum / max(aW, 1e-5f);
            float support = smoothstep(0.18f, 0.45f, aW / max(totalSpatial, 1e-5f));
            float stands = (here - beside) * support;
            float shade = stands * exp(-stands * stands / 0.003f) * (stands > 0.0f ? 0.35f : 1.0f)
                        * (1.0f - smoothstep(0.5f, 0.8f, beside)) * (1.0f - 0.65f * edgeEnergy);
            // Channel g drops on silhouettes so adaptive edge supersampling stays sharp around trees and rocks.
            out.write(half4(half(shade), half(support * (1.0f - edgeEnergy)), 0.0h, 0.0h), id);
        }

        // The nearest thing in each square of 20 points, with the points beside it that blend in.
        kernel void tiles(texture2d<half, access::read> depth [[texture(0)]], texture2d<half, access::write> out [[texture(1)]],
                          uint2 id [[thread_position_in_grid]]) {
            if (id.x >= out.get_width() || id.y >= out.get_height()) return;
            int2 last = int2(depth.get_width(), depth.get_height()) - 1;
            half high = 0.0h;
            int2 base = int2(id) * 20;
            for (int y = -1; y <= 20; y++) {
                int cy = clamp(base.y + y, 0, last.y);
                for (int x = -1; x <= 20; x++) {
                    high = max(high, depth.read(uint2(clamp(base.x + x, 0, last.x), cy)).r);
                }
            }
            out.write(half4(high, 0.0h, 0.0h, 0.0h), id);
        }

        // The same with everything a line of sight can pass on its way, which is less than 0.09 of the picture.
        kernel void highest(texture2d<half, access::read> tiles [[texture(0)]], texture2d<half, access::write> out [[texture(1)]],
                            uint2 id [[thread_position_in_grid]]) {
            int2 size = int2(out.get_width(), out.get_height());
            if (int(id.x) >= size.x || int(id.y) >= size.y) return;
            int2 reach = int2(ceil(0.09f * float2(size)));
            half high = 0.0h;
            for (int y = -reach.y; y <= reach.y; y++) {
                int cy = clamp(int(id.y) + y, 0, size.y - 1);
                for (int x = -reach.x; x <= reach.x; x++) {
                    high = max(high, tiles.read(uint2(clamp(int(id.x) + x, 0, size.x - 1), cy)).r);
                }
            }
            out.write(half4(high, 0.0h, 0.0h, 0.0h), id);
        }

        // 30-step coarse raymarch + midpoint refinement on crossing (matches 60-step 0.01833 precision at half the steps).
        static float2 traceUV(texture2d<half> depth, texture2d<half> highest, constant Uniforms &u, float2 at) {
            constexpr sampler smooth(filter::linear, address::mirrored_repeat);
            constexpr sampler exact(filter::nearest, address::mirrored_repeat);
            if (u.down > 0.0f) {
                float2 rxy = (at - 0.5f) * u.normSize;
                float ahead = u.closer * u.cosDown - rxy.y * u.sinDown;
                at = 0.5f + 0.42f * float2(rxy.x, rxy.y * u.cosDown + u.closer * u.sinDown) / ahead * u.invNormSize;
            }
            float2 p = (at - 0.5f) * u.invZoom;
            float2 uv = p + 0.5f;
            float2 hole = float2(-1.0f);
            bool found = false;
            float before = 0.0f, previous = 1.1f;
            const int steps = 30;
            const float invSteps = 1.1f / float(steps);
            float most = float(highest.sample(exact, uv).r);
            int startI = max(0, int(float(steps) * (1.0f - most / 1.1f)) - 1);
            for (int i = startI; i <= steps; i++) {
                float wStep = 1.1f - float(i) * invSteps;
                float2 place = p * (1.0f - u.move.z * wStep) - u.move.xy * wStep + 0.5f;
                half soft = depth.sample(smooth, place).r;
                half hard = depth.sample(exact, place).r;
                float gapStep = float(abs(soft - hard) > 0.006h ? hard : soft) - wStep;
                if (gapStep >= 0.0f) {
                    float wHit = wStep, gapHit = gapStep;
                    float prevW = previous, prevB = before;
                    if (i > startI) {
                        float wMid = 0.5f * (previous + wStep);
                        float2 placeMid = p * (1.0f - u.move.z * wMid) - u.move.xy * wMid + 0.5f;
                        half softM = depth.sample(smooth, placeMid).r;
                        half hardM = depth.sample(exact, placeMid).r;
                        float gapMid = float(abs(softM - hardM) > 0.006h ? hardM : softM) - wMid;
                        if (gapMid >= 0.0f) {
                            wHit = wMid; gapHit = gapMid;
                        } else {
                            prevW = wMid; prevB = gapMid;
                        }
                    }
                    if (gapHit < 0.035f) {
                        float hit = mix(prevW, wHit, i == 0 ? 0.0f : saturate(prevB / min(prevB - gapHit, -1e-5f)));
                        uv = p * (1.0f - u.move.z * hit) - u.move.xy * hit + 0.5f;
                        found = true;
                        break;
                    } else if (hole.x < 0.0f && i > 0) {
                        float2 edge = p * (1.0f - u.move.z * prevW) - u.move.xy * prevW + 0.5f;
                        float beside = prevW + prevB;
                        hole = 2.0f * edge - (p * (1.0f - u.move.z * beside) - u.move.xy * beside + 0.5f);
                    }
                }
                before = gapStep; previous = wStep;
            }
            if (!found && hole.x >= 0.0f) uv = hole;
            return uv;
        }

        // Fused NV12 3D pass: 1 thread processes a 2x2 luma quad and reuses the raymarched UVs for chroma (zero chroma raymarching).
        kernel void viewNV12(
            texture2d<half> srcY [[texture(0)]],
            texture2d<half> srcUV [[texture(1)]],
            texture2d<half> depth [[texture(2)]],
            texture2d<half> relief [[texture(3)]],
            texture2d<half> highest [[texture(4)]],
            texture2d<half, access::write> dstY [[texture(5)]],
            texture2d<half, access::write> dstUV [[texture(6)]],
            constant Uniforms &u [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= u.sizeChroma.x || gid.y >= u.sizeChroma.y) return;
            constexpr sampler smooth(filter::linear, address::mirrored_repeat);
            constexpr sampler exact(filter::nearest, address::mirrored_repeat);
            const float2 spots[4] = { float2(0.375f, 0.125f), float2(0.625f, 0.875f), float2(0.875f, 0.375f), float2(0.125f, 0.625f) };

            uint2 baseLuma = gid * 2;
            uint2 dstBaseLuma = (gid + u.placeChroma) * 2;

            float2 quadUV[4];
            float2 quadStored[4];
            half quadSpeed = 0.0h;

            for (int dy = 0; dy < 2; dy++) {
                for (int dx = 0; dx < 2; dx++) {
                    int idx = dy * 2 + dx;
                    float2 px = float2(baseLuma + uint2(dx, dy));
                    float2 uv = traceUV(depth, highest, u, (px + 0.5f) * u.invOutSize);
                    float2 stored = uv.x * u.toStoredX + uv.y * u.toStoredY + u.toStoredOrigin;
                    half luma = srcY.sample(smooth, stored).r;
                    half near = depth.sample(smooth, uv).r;
                    half2 around = relief.sample(smooth, uv).rg;

                    // Adaptive edge supersampling for side-by-side (2x) and 1080p (4x): crisp anti-aliased edges, 1x on smooth snow.
                    if (u.samples > 1 && (around.y < 0.88h || abs(depth.sample(exact, uv).r - near) > 0.005h)) {
                        half sumY = 0.0h;
                        for (int s = 0; s < u.samples; s++) {
                            float2 suv = traceUV(depth, highest, u, (px + spots[s]) * u.invOutSize);
                            float2 sStored = suv.x * u.toStoredX + suv.y * u.toStoredY + u.toStoredOrigin;
                            sumY += srcY.sample(smooth, sStored).r;
                        }
                        luma = sumY / half(u.samples);
                    }

                    // Adaptive motion streak on near foreground (taps scale with actual pixel streak length).
                    half speed = smoothstep(0.3h, 1.0h, near);
                    if (speed > 0.01h) {
                        float2 way = (uv - float2(0.5f, 0.42f)) * (u.blur * float(speed));
                        float blurPx = length(way * u.outSize);
                        if (blurPx >= 0.75f) {
                            int taps = clamp(int(ceil(blurPx * 0.5f)), 2, 8);
                            float invTaps = 1.0f / float(taps);
                            float2 stepUV = way * invTaps;
                            float2 stepStored = (stepUV.x * u.toStoredX + stepUV.y * u.toStoredY);
                            half thresh = speed * 0.5h;
                            half all = 1.0h;
                            float2 along = uv;
                            float2 alongStored = stored;
                            for (int i = 1; i <= taps; i++) {
                                along -= stepUV;
                                alongStored -= stepStored;
                                if (smoothstep(0.3h, 1.0h, depth.sample(smooth, along).r) > thresh) {
                                    luma += srcY.sample(smooth, alongStored).r;
                                    all += 1.0h;
                                }
                            }
                            luma /= all;
                        }
                    }

                    if (u.strength > 0.0f) {
                        // Highlight rolloff protects bright snow/sky (especially HLG HDR) from glare while keeping full shadow relief.
                        half hlGuard = 1.0h - smoothstep(0.50h, 0.78h, luma);
                        half nearMask = smoothstep(0.02h, 0.25h, near);
                        if (nearMask > 0.0h) {
                            float wSum = 0.0f, lSum = 0.0f;
                            for (int k = 0; k < 8; k++) {
                                float ny = float(srcY.sample(smooth, stored + u.ring[k]).r);
                                float nd = float(depth.sample(smooth, uv + u.uvRing[k]).r);
                                float dl = ny - float(luma);
                                float dd = nd - float(near);
                                float w = exp(-(dl * dl) / 0.0025f - (dd * dd) / 0.0009f);
                                lSum += ny * w;
                                wSum += w;
                            }
                            if (wSum > 0.5f) {
                                half tex = luma - half(lSum / wSum);
                                half td = tex * half(exp(-float(tex * tex) / 0.006f)) * 0.70h * nearMask * half(u.texture);
                                luma += td > 0.0h ? td * hlGuard : td;
                            }
                        }
                        half relAmt = 3.4h * half(u.strength) * around.x * smoothstep(0.01h, 0.04h, near);
                        if (relAmt > 0.0h) relAmt *= hlGuard;
                        luma = 0.0627h + (luma - 0.0627h) * (1.0h + relAmt);
                        luma = clamp(luma, 0.0625h, u.isHDR != 0 ? 0.9180h : 0.9216h);
                    }

                    dstY.write(half4(luma, 0.0h, 0.0h, 1.0h), dstBaseLuma + uint2(dx, dy));
                    quadUV[idx] = uv;
                    quadStored[idx] = stored;
                    quadSpeed = max(quadSpeed, speed);
                }
            }

            // Chroma reuses the 2x2 quad's raymarched coordinates (zero extra raymarching).
            float2 uvSpread = max(abs(quadUV[1] - quadUV[0]), max(abs(quadUV[2] - quadUV[0]), abs(quadUV[3] - quadUV[0])));
            half2 cbcr;
            float2 uvC = 0.25f * (quadUV[0] + quadUV[1] + quadUV[2] + quadUV[3]);
            float2 storedC = 0.25f * (quadStored[0] + quadStored[1] + quadStored[2] + quadStored[3]);
            if (uvSpread.x < 0.002f && uvSpread.y < 0.002f) {
                cbcr = srcUV.sample(smooth, storedC).rg;
            } else {
                cbcr = 0.25h * (srcUV.sample(smooth, quadStored[0]).rg + srcUV.sample(smooth, quadStored[1]).rg +
                                srcUV.sample(smooth, quadStored[2]).rg + srcUV.sample(smooth, quadStored[3]).rg);
            }
            if (quadSpeed > 0.01h) {
                float2 way = (uvC - float2(0.5f, 0.42f)) * (u.blur * float(quadSpeed));
                float blurPx = length(way * u.outSize);
                if (blurPx >= 1.5f) {
                    int taps = clamp(int(ceil(blurPx * 0.25f)), 2, 4);
                    float invTaps = 1.0f / float(taps);
                    float2 stepUV = way * invTaps;
                    float2 stepStored = stepUV.x * u.toStoredX + stepUV.y * u.toStoredY;
                    half thresh = quadSpeed * 0.5h;
                    half all = 1.0h;
                    float2 along = uvC;
                    float2 alongStored = storedC;
                    for (int i = 1; i <= taps; i++) {
                        along -= stepUV;
                        alongStored -= stepStored;
                        if (smoothstep(0.3h, 1.0h, depth.sample(smooth, along).r) > thresh) {
                            cbcr += srcUV.sample(smooth, alongStored).rg;
                            all += 1.0h;
                        }
                    }
                    cbcr /= all;
                }
            }
            dstUV.write(half4(cbcr, 0.0h, 1.0h), gid + u.placeChroma);
        }

        // Fused NV12 pass for the untouched video (Original half of side-by-side): 1 tap at native scale, 2-tap downscale.
        kernel void plainNV12(
            texture2d<half> srcY [[texture(0)]],
            texture2d<half> srcUV [[texture(1)]],
            texture2d<half, access::write> dstY [[texture(2)]],
            texture2d<half, access::write> dstUV [[texture(3)]],
            constant Uniforms &u [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= u.sizeChroma.x || gid.y >= u.sizeChroma.y) return;
            constexpr sampler smooth(filter::linear, address::clamp_to_edge);
            uint2 baseLuma = gid * 2;
            uint2 dstBaseLuma = (gid + u.placeChroma) * 2;

            if (u.plainNative != 0) {
                for (int dy = 0; dy < 2; dy++) {
                    for (int dx = 0; dx < 2; dx++) {
                        float2 at = (float2(baseLuma + uint2(dx, dy)) + 0.5f) * u.invOutSize;
                        float2 st = at.x * u.toStoredX + at.y * u.toStoredY + u.toStoredOrigin;
                        dstY.write(half4(srcY.sample(smooth, st).r, 0.0h, 0.0h, 1.0h), dstBaseLuma + uint2(dx, dy));
                    }
                }
            } else {
                for (int dy = 0; dy < 2; dy++) {
                    for (int dx = 0; dx < 2; dx++) {
                        float2 px = float2(baseLuma + uint2(dx, dy));
                        float2 a0 = (px + float2(0.25f, 0.25f)) * u.invOutSize;
                        float2 a1 = (px + float2(0.75f, 0.75f)) * u.invOutSize;
                        float2 s0 = a0.x * u.toStoredX + a0.y * u.toStoredY + u.toStoredOrigin;
                        float2 s1 = a1.x * u.toStoredX + a1.y * u.toStoredY + u.toStoredOrigin;
                        half yVal = 0.5h * (srcY.sample(smooth, s0).r + srcY.sample(smooth, s1).r);
                        dstY.write(half4(yVal, 0.0h, 0.0h, 1.0h), dstBaseLuma + uint2(dx, dy));
                    }
                }
            }
            float2 atC = (float2(gid) + 0.5f) / float2(u.sizeChroma);
            float2 stC = atC.x * u.toStoredX + atC.y * u.toStoredY + u.toStoredOrigin;
            dstUV.write(half4(srcUV.sample(smooth, stC).rg, 0.0h, 1.0h), gid + u.placeChroma);
        }
        """
    }
}
