@preconcurrency import AVFoundation
import Metal
import MetalPerformanceShaders

/// Draws a video deeper than it was filmed, from how near everything in it is.
/// Used for playing and exporting alike.
enum Depth3DView {
    /// The camera's own movement. It shows places the video didn't, so more of it breaks up trees.
    private static let sway: Float = 1.3
    /// Light and shade that bring out the relief.
    private static let shade: Float = 1.4
    /// Turns the camera down, in radians, so more of the slope falls away below.
    private static let down: Float = 0.12
    /// How much near things streak.
    private static let blur: Float = 0.035
    /// Crisper snow up close. Too much breaks up trees.
    private static let texture: Float = 0.6

    /// `start` is where the part that `depth` belongs to begins in `asset`. `shortSide` limits the size.
    /// `besideOriginal` puts the untouched video next to it: on the left of an upright one, above a wide one. Only that works without `depth`.
    static func composition(for asset: AVAsset, depth: DepthFile?, start: Double = 0, shortSide: CGFloat? = nil,
                            besideOriginal: Bool = false) async throws -> AVVideoComposition {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw DepthMaker.Failure.noVideo }
        let (size, turn, formats, fps) = try await track.load(.naturalSize, .preferredTransform, .formatDescriptions, .nominalFrameRate)
        let placement = HUDPlacement(transform: turn, size: size)
        let shown = placement.uprightSize
        let scale = shortSide.map { min(1, $0 / min(shown.width, shown.height)) } ?? 1

        let result = AVMutableVideoComposition()
        let one = CGSize(width: (shown.width * scale / 2).rounded() * 2, height: (shown.height * scale / 2).rounded() * 2)
        let place = besideOriginal ? secondPlace(one) : .zero
        result.renderSize = CGSize(width: one.width + place.x, height: one.height + place.y)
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
        // Small pictures get smoother edges; 4K has points enough.
        let samples = besideOriginal ? 2 : shortSide == nil && min(shown.width, shown.height) <= 1080 ? 4 : 1
        result.instructions = [Instruction(track: track.trackID, depth: depth, start: start, placement: placement, storedSize: size, samples: samples,
                                           size: one, place: place)]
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

        init(track: CMPersistentTrackID, depth: DepthFile?, start: Double, placement: HUDPlacement, storedSize: CGSize, samples: Int,
             size: CGSize, place: CGPoint) {
            (self.track, self.depth, self.start, self.samples, self.size, self.place) = (track, depth, start, samples, size, place)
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
                        let commands = try painter.draw(source, into: target, at: request.compositionTime.seconds - instruction.start, instruction)
                        commands.addCompletedHandler { commands in
                            withExtendedLifetime(source) {
                                if let error = commands.error { request.finish(with: error) } else { request.finish(withComposedVideoFrame: target) }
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

    /// Used on one queue at a time.
    private final class Painter: @unchecked Sendable {
        private struct Metal: @unchecked Sendable {
            let device: MTLDevice, queue: MTLCommandQueue
            let edges, grow, shrink, relief, tiles, highest, view, plain: MTLComputePipelineState
        }
        private static let shared: Metal? = {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: shader, options: nil) else { return nil }
            func pipeline(_ name: String) -> MTLComputePipelineState? {
                library.makeFunction(name: name).flatMap { try? device.makeComputePipelineState(function: $0) }
            }
            guard let edges = pipeline("edges"), let grow = pipeline("grow"), let shrink = pipeline("shrink"), let relief = pipeline("relief"),
                  let tiles = pipeline("tiles"), let highest = pipeline("highest"), let view = pipeline("view"), let plain = pipeline("plain") else { return nil }
            return Metal(device: device, queue: queue, edges: edges, grow: grow, shrink: shrink, relief: relief,
                         tiles: tiles, highest: highest, view: view, plain: plain)
        }()

        private struct Uniforms {
            var move: SIMD3<Float>
            var zoom: Float
            var blur: Float
            var samples: Int32
            var strength: Float
            var down: Float
            var texture: Float
            var isLuma: Int32
            var toStoredX, toStoredY, toStoredOrigin: SIMD2<Float>
            /// In points of the plane.
            var place: SIMD2<UInt32> = .zero, size: SIMD2<UInt32> = .zero
        }

        private let metal: Metal
        private var cache: CVMetalTextureCache
        private var near: (index: Int, texture: MTLTexture, relief: MTLTexture, highest: MTLTexture)?

        init?() {
            guard let metal = Self.shared else { return nil }
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(nil, nil, metal.device, nil, &cache)
            guard let cache else { return nil }
            (self.metal, self.cache) = (metal, cache)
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

        private func empty(_ format: MTLPixelFormat, _ width: Int, _ height: Int) throws -> MTLTexture {
            let kind = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            kind.usage = [.shaderRead, .shaderWrite]
            guard let texture = metal.device.makeTexture(descriptor: kind) else { throw VideoRecorder.Failure.cannotWrite }
            return texture
        }

        private func run(_ pipeline: MTLComputePipelineState, _ textures: [MTLTexture], over target: MTLTexture, _ commands: MTLCommandBuffer,
                         _ uniforms: Uniforms? = nil) {
            guard let encoder = commands.makeComputeCommandEncoder() else { return }
            encoder.setComputePipelineState(pipeline)
            for (index, texture) in textures.enumerated() { encoder.setTexture(texture, index: index) }
            if var uniforms { encoder.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0) }
            encoder.dispatchThreads(MTLSize(width: uniforms.map { Int($0.size.x) } ?? target.width, height: uniforms.map { Int($0.size.y) } ?? target.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
        }

        /// Not committed yet.
        func draw(_ source: CVPixelBuffer, into target: CVPixelBuffer, at time: Double, _ instruction: Instruction) throws -> MTLCommandBuffer {
            guard let commands = metal.queue.makeCommandBuffer() else { throw VideoRecorder.Failure.cannotWrite }
            if let depth = instruction.depth, case let index = depth.index(at: time), near?.index != index {
                let small = try empty(.r8Unorm, depth.width, depth.height)
                small.replace(region: MTLRegionMake2D(0, 0, depth.width, depth.height), mipmapLevel: 0, withBytes: try depth.picture(index), bytesPerRow: depth.width)
                let isUpright = depth.height >= depth.width
                let sharp = try empty(.r16Float, isUpright ? 540 : 960, isUpright ? 960 : 540)
                let grown = try empty(.r16Float, sharp.width, sharp.height)
                run(metal.edges, [small, sharp], over: sharp, commands)
                run(metal.grow, [sharp, grown], over: grown, commands)
                let quarter = try empty(.r16Float, sharp.width / 4, sharp.height / 4)
                let around = try empty(.r16Float, quarter.width, quarter.height), here = try empty(.r16Float, quarter.width, quarter.height)
                let relief = try empty(.rg16Float, quarter.width, quarter.height)
                run(metal.shrink, [small, quarter], over: quarter, commands)
                MPSImageGaussianBlur(device: metal.device, sigma: 7).encode(commandBuffer: commands, sourceTexture: quarter, destinationTexture: around)
                MPSImageGaussianBlur(device: metal.device, sigma: 1.2).encode(commandBuffer: commands, sourceTexture: quarter, destinationTexture: here)
                run(metal.relief, [here, around, relief], over: relief, commands)
                // No line of sight reaches further than one of these covers, so what is higher needs no looking at.
                let tiles = try empty(.r16Float, sharp.width / 20, sharp.height / 20), highest = try empty(.r16Float, tiles.width, tiles.height)
                run(metal.tiles, [grown, tiles], over: tiles, commands)
                run(metal.highest, [tiles, highest], over: highest, commands)
                near = (index, grown, relief, highest)
            }

            let sway = Float(time * 2 * .pi / 4), place = instruction.toStored, more = Depth3DView.sway
            var uniforms = Uniforms(
                move: [0.022 * more * sin(sway), 0.010 * more * sin(sway * 0.5), 0.05 + 0.02 * sin(sway * 0.5)], zoom: 1.03 + 0.045 * more, blur: Depth3DView.blur,
                samples: Int32(instruction.samples), strength: Depth3DView.shade, down: Depth3DView.down, texture: Depth3DView.texture, isLuma: 1, toStoredX: [Float(place.a), Float(place.b)], toStoredY: [Float(place.c), Float(place.d)],
                toStoredOrigin: [Float(place.tx), Float(place.ty)])
            var used: [CVMetalTexture] = []
            for plane in 0..<2 {
                let from = try texture(source, plane: plane), to = try texture(target, plane: plane)
                used += [from.1, to.1]
                let part: CGFloat = plane == 0 ? 1 : 2
                uniforms.isLuma = plane == 0 ? 1 : 0
                uniforms.size = [UInt32(instruction.size.width / part), UInt32(instruction.size.height / part)]
                uniforms.place = .zero
                if instruction.place != .zero { run(metal.plain, [from.0, to.0], over: to.0, commands, uniforms) }
                uniforms.place = [UInt32(instruction.place.x / part), UInt32(instruction.place.y / part)]
                if instruction.depth != nil, let near {
                    run(metal.view, [from.0, near.texture, to.0, near.relief, near.highest], over: to.0, commands, uniforms)
                } else {
                    run(metal.plain, [from.0, to.0], over: to.0, commands, uniforms)
                }
            }
            commands.addCompletedHandler { [used] _ in _ = used.count }  // alive until drawn
            CVMetalTextureCacheFlush(cache, 0)
            return commands
        }

        private static let shader = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms { float3 move; float zoom; float blur; int samples; float strength; float down; float texture; int isLuma; float2 toStoredX, toStoredY, toStoredOrigin; uint2 place, size; };

        // The depth is soft at edges. Gives each point there to the near or the far side, so nothing stretches between them.
        kernel void edges(texture2d<float> depth [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 id [[thread_position_in_grid]]) {
            constexpr sampler smooth(filter::linear, address::clamp_to_edge);
            float2 size = float2(out.get_width(), out.get_height()), at = (float2(id) + 0.5) / size;
            float here = depth.sample(smooth, at).r, low = here, high = here;
            for (int y = -5; y <= 5; y++) for (int x = -5; x <= 5; x++) {
                float other = depth.sample(smooth, at + float2(x, y) / size).r;
                low = min(low, other); high = max(high, other);
            }
            out.write(high - low > 0.05 ? (here > low + 0.35 * (high - low) ? high : low) : here, id);
        }

        // A rim of background that moves with a rock doesn't show. A rim of rock left on the background does.
        kernel void grow(texture2d<float, access::read> depth [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 id [[thread_position_in_grid]]) {
            int2 last = int2(out.get_width(), out.get_height()) - 1;
            float here = depth.read(id).r, high = here;
            for (int y = -3; y <= 3; y++) for (int x = -3; x <= 3; x++)
                if (x * x + y * y <= 10) high = max(high, depth.read(uint2(clamp(int2(id) + int2(x, y), int2(0), last))).r);
            out.write(high - here > 0.03 ? high : here, id);
        }

        kernel void shrink(texture2d<float> depth [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 id [[thread_position_in_grid]]) {
            constexpr sampler smooth(filter::linear, address::clamp_to_edge);
            out.write(depth.sample(smooth, (float2(id) + 0.5) / float2(out.get_width(), out.get_height())).r, id);
        }

        // How far a place stands out from what surrounds it (Luft, Colditz, Deussen: unsharp masking the depth buffer).
        // Counts for ridges and rolls. A tree against the sky stands out by itself, and would only get a halo.
        kernel void relief(texture2d<float, access::read> here [[texture(0)]], texture2d<float, access::read> around [[texture(1)]],
                           texture2d<float, access::write> out [[texture(2)]], uint2 id [[thread_position_in_grid]]) {
            float beside = around.read(id).r, stands = here.read(id).r - beside;
            float shade = stands * exp(-stands * stands / 0.003) * (stands > 0 ? 0.4 : 1) * (1 - smoothstep(0.5, 0.8, beside));  // the board would get a ring
            out.write(float4(shade, exp(-stands * stands / 0.0002), 0, 0), id);  // and how even it is here
        }

        // The nearest thing in each square of 20 points, with the points beside it that blend in.
        kernel void tiles(texture2d<float, access::read> depth [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 id [[thread_position_in_grid]]) {
            int2 last = int2(depth.get_width(), depth.get_height()) - 1;
            float high = 0;
            for (int y = -1; y <= 20; y++) for (int x = -1; x <= 20; x++) high = max(high, depth.read(uint2(clamp(int2(id) * 20 + int2(x, y), int2(0), last))).r);
            out.write(high, id);
        }

        // The same with everything a line of sight can pass on its way, which is less than 0.09 of the picture.
        kernel void highest(texture2d<float, access::read> tiles [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 id [[thread_position_in_grid]]) {
            int2 size = int2(out.get_width(), out.get_height()), reach = int2(ceil(0.09 * float2(size)));
            float high = 0;
            for (int y = -reach.y; y <= reach.y; y++) for (int x = -reach.x; x <= reach.x; x++)
                high = max(high, tiles.read(uint2(clamp(int2(id) + int2(x, y), int2(0), size - 1))).r);
            out.write(high, id);
        }

        static float4 look(texture2d<float> picture, texture2d<float> depth, texture2d<float> relief, texture2d<float> highest, constant Uniforms &u, float2 at, float2 out) {
            constexpr sampler smooth(filter::linear, address::mirrored_repeat);
            constexpr sampler exact(filter::nearest, address::mirrored_repeat);
            if (u.down > 0) {
                // As if the camera had been turned further down, by `down` radians. A turn is all it is: stretching or bending
                // the picture makes trees lean to and fro whenever the ride tilts. The bottom edge stays, the top is lost.
                float2 size = out / max(out.x, out.y);
                float focal = 0.42;  // the 0.5x lens, in lengths of the longer side
                float closer = size.y / 2 / tan(atan(size.y / 2 / focal) - u.down);
                float3 ray = float3((at - 0.5) * size, closer);
                float ahead = ray.z * cos(u.down) - ray.y * sin(u.down);
                at = 0.5 + focal * float2(ray.x, ray.y * cos(u.down) + ray.z * sin(u.down)) / ahead / size;
            }
            // Follows the line of sight from near to far until it meets something.
            float2 p = (at - 0.5) / u.zoom, uv = p + 0.5, hole = -1;
            bool found = false;
            float before = 0, previous = 1.1;
            const int steps = 60;
            // Starts just above the highest thing on the way.
            float most = highest.sample(exact, uv).r;
            for (int i = max(0, int(steps * (1 - most / 1.1)) - 1); i <= steps; i++) {
                float w = 1.1 * (1 - float(i) / steps);
                float2 place = p * (1 - u.move.z * w) - u.move.xy * w + 0.5;
                float soft = depth.sample(smooth, place).r, hard = depth.sample(exact, place).r;
                float gap = (abs(soft - hard) > 0.006 ? hard : soft) - w;
                if (gap >= 0) {
                    if (gap < 0.035) {
                        float hit = mix(previous, w, i == 0 ? 0 : saturate(before / min(before - gap, -1e-5f)));
                        uv = p * (1 - u.move.z * hit) - u.move.xy * hit + 0.5;
                        found = true;
                        break;
                    } else if (hole.x < 0 && i > 0) {
                        // Behind an edge, where the video shows nothing: mirrors the background next to it.
                        float2 edge = p * (1 - u.move.z * previous) - u.move.xy * previous + 0.5;
                        float beside = previous + before;
                        hole = 2 * edge - (p * (1 - u.move.z * beside) - u.move.xy * beside + 0.5);
                    }
                }
                before = gap; previous = w;
            }
            if (!found && hole.x >= 0) uv = hole;
            #define PICTURE(at) picture.sample(smooth, (at).x * u.toStoredX + (at).y * u.toStoredY + u.toStoredOrigin)
            float4 color = PICTURE(uv);
            // Near things streak away from where the ride is heading; far ones stay sharp.
            float speed = smoothstep(0.3, 1.0, depth.sample(smooth, uv).r);
            if (speed > 0.01) {
                float2 way = (uv - float2(0.5, 0.42)) * u.blur * speed;
                float all = 1;
                for (int i = 1; i <= 16; i++) {
                    float2 along = uv - way * float(i) / 16;
                    if (smoothstep(0.3, 1.0, depth.sample(smooth, along).r) > speed * 0.5) { color += PICTURE(along); all += 1; }
                }
                color /= all;
            }
            if (u.strength > 0) {
                float2 around = relief.sample(smooth, uv).rg;
                float near = depth.sample(smooth, uv).r, far = 1 - smoothstep(0.02, 0.3, near);
                float haze = far * smoothstep(0.004, 0.02, near) * around.g * u.strength;  // not on the sky, nor along outlines
                if (u.isLuma && far < 1) {
                    // Texture up close: away from the average of what surrounds it. Not at outlines, which would glow.
                    float mean = 0;
                    for (int i = 0; i < 8; i++) { float a = i * 0.785398; mean += PICTURE(uv + float2(cos(a), sin(a) * 0.5625) * 0.02).r; }
                    float texture = color.r - mean / 8;
                    color.r += texture * exp(-texture * texture / 0.006) * 0.6 * (1 - far) * u.texture;
                }
                if (u.isLuma) {
                    color.r = mix(color.r, 0.72, 0.10 * haze);
                    // Light on what stands out, shade behind it.
                    color.r = 0.0627 + (color.r - 0.0627) * (1 + 3.4 * u.strength * around.r * smoothstep(0.01, 0.04, near));
                    color.r = clamp(color.r, 0.0627, 0.9216);
                } else {
                    color.rg = 0.502 + (color.rg - 0.502) * (1 - 0.15 * haze);
                }
            }
            return color;
        }

        kernel void view(texture2d<float> picture [[texture(0)]], texture2d<float> depth [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                         texture2d<float> relief [[texture(3)]], texture2d<float> highest [[texture(4)]],
                         constant Uniforms &u [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            float2 size = float2(u.size);
            const float2 spots[4] = { float2(0.375, 0.125), float2(0.625, 0.875), float2(0.875, 0.375), float2(0.125, 0.625) };
            if (u.samples == 1) return out.write(look(picture, depth, relief, highest, u, (float2(id) + 0.5) / size, size), id + u.place);
            float4 sum = 0;
            for (int i = 0; i < u.samples; i++) sum += look(picture, depth, relief, highest, u, (float2(id) + spots[i]) / size, size);
            out.write(sum / u.samples, id + u.place);
        }

        // The video as it is.
        kernel void plain(texture2d<float> picture [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                          constant Uniforms &u [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
            constexpr sampler smooth(filter::linear, address::clamp_to_edge);
            const float2 spots[4] = { float2(0.375, 0.125), float2(0.875, 0.375), float2(0.125, 0.625), float2(0.625, 0.875) };
            float4 sum = 0;
            for (int i = 0; i < 4; i++) { float2 at = (float2(id) + spots[i]) / float2(u.size); sum += PICTURE(at); }
            out.write(sum / 4, id + u.place);
        }
        """
    }
}
