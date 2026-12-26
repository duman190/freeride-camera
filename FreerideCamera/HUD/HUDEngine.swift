import CoreImage
import CoreVideo
import Foundation
import Metal
import os

/// Renders the HUD off the main thread whenever its data changes and shares the latest result.
final class HUDEngine: Sendable {
    private struct State {
        var data = HUDData()
        var size = CGSize(width: 1080, height: 1920)
        var isScheduled = false
        var frame: HUDFrame?
        var onFrame: (@Sendable (HUDFrame) -> Void)?
    }

    private let queue = DispatchQueue(label: "hud.render", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    /// Touched only on `queue`.
    private nonisolated(unsafe) var renderer: (size: CGSize, renderer: HUDRenderer)?

    /// Always-current HUD values, even when no full-res bitmap frame is needed (e.g. 4K live capture).
    var currentData: HUDData {
        state.withLockUnchecked { $0.data }
    }

    /// The newest HUD for frames of `size` pixels, or nil while the first one of that size is being drawn.
    func frame(for size: CGSize) -> HUDFrame? {
        state.withLockUnchecked { $0.frame?.size == size ? $0.frame : nil }
    }

    /// `handler` runs on the main queue.
    func setHandler(_ handler: @escaping @Sendable (HUDFrame) -> Void) {
        let existing = state.withLockUnchecked { state -> HUDFrame? in
            state.onFrame = handler
            return state.frame
        }
        if let existing {
            DispatchQueue.main.async { handler(existing) }
        } else {
            schedule()
        }
    }

    func update(_ data: HUDData) {
        let changed = state.withLockUnchecked { state -> Bool in
            if state.data == data && state.frame != nil { return false }
            state.data = data
            return true
        }
        if changed { schedule() }
    }

    func setSize(_ size: CGSize) {
        let changed = state.withLockUnchecked { state in
            defer { state.size = size }
            return state.size != size
        }
        if changed { schedule() }
    }

    /// Updates that arrive during a render collapse into one more render.
    private func schedule() {
        let start = state.withLockUnchecked { state in
            defer { state.isScheduled = true }
            return !state.isScheduled
        }
        guard start else { return }
        queue.async { [self] in
            let (data, size) = state.withLockUnchecked { state in
                state.isScheduled = false
                return (state.data, state.size)
            }
            if renderer?.size != size { renderer = (size, HUDRenderer(size: size)) }
            guard let frame = renderer?.renderer.render(data) else { return }
            let handler = state.withLockUnchecked { state in
                state.frame = frame
                return state.onFrame
            }
            if let handler {
                DispatchQueue.main.async { handler(frame) }
            }
        }
    }
}

/// Blends the HUD over camera/video frames directly in NV12 on the GPU via Metal (leaving ~88% of the frame bit-exact).
/// Shares a single compiled Metal pipeline across the process so shader compilation happens at most once.
/// Falls back cleanly to CoreImage if Metal is unavailable or the buffer isn't 8-bit NV12 video-range.
final class HUDCompositor: @unchecked Sendable {
    private struct TileUniforms {
        var tileOrigin: SIMD2<Int32>
        var tileSize: SIMD2<Int32>
        var chromaStart: SIMD2<Int32>
        var videoSize: SIMD2<Int32>
    }

    private struct SharedMetal: @unchecked Sendable {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLComputePipelineState
    }

    /// Compiled lazily on first draw (never during app launch) and reused across live recording & exports.
    private static let sharedMetal: SharedMetal? = {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: shaderSource, options: nil),
              let function = library.makeFunction(name: "compositeHUDTileNV12"),
              let pipeline = try? device.makeComputePipelineState(function: function) else {
            return nil
        }
        return SharedMetal(device: device, queue: queue, pipeline: pipeline)
    }()

    private var textureCache: CVMetalTextureCache?
    private var cacheInitialized = false
    private var fallbackContext: CIContext?
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)!

    /// Caches uploaded GPU textures by `CGImage` identity and recycles evicted textures of matching dimensions
    /// so 15 Hz HUD updates reuse GPU memory with zero `makeTexture` allocations.
    private var tileTextures: [ObjectIdentifier: (image: CGImage, texture: MTLTexture)] = [:]
    private var tileTextureOrder: [ObjectIdentifier] = []
    private struct TextureSize: Hashable { let width: Int; let height: Int }
    private var recycledTextures: [TextureSize: [MTLTexture]] = [:]

    private func ensureTextureCache(for device: MTLDevice) -> CVMetalTextureCache? {
        if !cacheInitialized {
            cacheInitialized = true
            var cache: CVMetalTextureCache?
            if CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess {
                textureCache = cache
            }
        }
        return textureCache
    }

    func draw(_ hud: HUDFrame?, over source: CVPixelBuffer, into target: CVPixelBuffer) {
        draw(tiles: hud?.tiles ?? [], over: source, into: target)
    }

    func draw(tiles: [HUDTile], over source: CVPixelBuffer, into target: CVPixelBuffer) {
        if let commandBuffer = encodeMetal(tiles: tiles, over: source, into: target) {
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            if let cache = textureCache { CVMetalTextureCacheFlush(cache, 0) }
            if commandBuffer.status == .completed { return }
        }
        drawCoreImage(tiles, over: source, into: target)
    }

    /// Commits GPU compositing without blocking the caller, enabling Decoder -> Metal -> Encoder pipelining.
    /// Falls back to synchronous CoreImage and returns `nil` if Metal cannot handle the buffers.
    func enqueue(_ hud: HUDFrame?, over source: CVPixelBuffer, into target: CVPixelBuffer) -> MTLCommandBuffer? {
        let tiles = hud?.tiles ?? []
        if let commandBuffer = encodeMetal(tiles: tiles, over: source, into: target) {
            commandBuffer.commit()
            if let cache = textureCache { CVMetalTextureCacheFlush(cache, 0) }
            return commandBuffer
        }
        drawCoreImage(tiles, over: source, into: target)
        return nil
    }

    private func encodeMetal(tiles: [HUDTile], over source: CVPixelBuffer, into target: CVPixelBuffer) -> MTLCommandBuffer? {
        guard let metal = Self.sharedMetal,
              let cache = ensureTextureCache(for: metal.device),
              CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPixelFormatType(target) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else {
            return nil
        }
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        guard width == CVPixelBufferGetWidth(target), height == CVPixelBufferGetHeight(target) else { return nil }

        var srcYRef: CVMetalTexture?, srcUVRef: CVMetalTexture?
        var dstYRef: CVMetalTexture?, dstUVRef: CVMetalTexture?
        let chromaW = CVPixelBufferGetWidthOfPlane(source, 1)
        let chromaH = CVPixelBufferGetHeightOfPlane(source, 1)

        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, source, nil, .r8Unorm, width, height, 0, &srcYRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, source, nil, .rg8Unorm, chromaW, chromaH, 1, &srcUVRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, target, nil, .r8Unorm, width, height, 0, &dstYRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, target, nil, .rg8Unorm, chromaW, chromaH, 1, &dstUVRef) == kCVReturnSuccess,
              let srcY = srcYRef.flatMap(CVMetalTextureGetTexture),
              let srcUV = srcUVRef.flatMap(CVMetalTextureGetTexture),
              let dstY = dstYRef.flatMap(CVMetalTextureGetTexture),
              let dstUV = dstUVRef.flatMap(CVMetalTextureGetTexture),
              let commandBuffer = metal.queue.makeCommandBuffer() else {
            return nil
        }

        // 1. Hardware DMA copy of the full NV12 planes (zero YUV->RGB->YUV loss on clean pixels).
        if let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.copy(from: srcY, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: dstY, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.copy(from: srcUV, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: chromaW, height: chromaH, depth: 1),
                      to: dstUV, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }

        // 2. Compute-blend ONLY the 4 disjoint corner rectangles reading from `src` and writing to `dst`
        //    (avoids read_write texture cache barriers on Apple Silicon GPUs).
        if !tiles.isEmpty, let compute = commandBuffer.makeComputeCommandEncoder() {
            compute.setComputePipelineState(metal.pipeline)
            compute.setTexture(srcY, index: 0)
            compute.setTexture(srcUV, index: 1)
            compute.setTexture(dstY, index: 2)
            compute.setTexture(dstUV, index: 3)

            let tgW = max(1, metal.pipeline.threadExecutionWidth)
            let tgH = max(1, min(16, metal.pipeline.maxTotalThreadsPerThreadgroup / tgW))
            let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)

            for tile in tiles {
                guard let tileTex = texture(for: tile.image, device: metal.device) else { continue }
                let minX = Int(tile.frame.minX.rounded())
                let minY = Int(tile.frame.minY.rounded())
                let tw = tile.image.width
                let th = tile.image.height
                let clampedMinX = max(0, minX)
                let clampedMinY = max(0, minY)
                let clampedMaxX = min(width, minX + tw)
                let clampedMaxY = min(height, minY + th)
                guard clampedMaxX > clampedMinX, clampedMaxY > clampedMinY else { continue }

                let cxStart = clampedMinX / 2
                let cyStart = clampedMinY / 2
                let cxEnd = (clampedMaxX + 1) / 2
                let cyEnd = (clampedMaxY + 1) / 2
                let gridW = cxEnd - cxStart
                let gridH = cyEnd - cyStart
                guard gridW > 0, gridH > 0 else { continue }

                var uniforms = TileUniforms(
                    tileOrigin: SIMD2<Int32>(Int32(minX), Int32(minY)),
                    tileSize: SIMD2<Int32>(Int32(tw), Int32(th)),
                    chromaStart: SIMD2<Int32>(Int32(cxStart), Int32(cyStart)),
                    videoSize: SIMD2<Int32>(Int32(width), Int32(height))
                )
                compute.setTexture(tileTex, index: 4)
                compute.setBytes(&uniforms, length: MemoryLayout<TileUniforms>.stride, index: 0)
                let groups = MTLSize(width: (gridW + tgW - 1) / tgW, height: (gridH + tgH - 1) / tgH, depth: 1)
                compute.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
            }
            compute.endEncoding()
        }

        // The cache may reuse these for another frame as soon as they are released, so hold them until the GPU is done.
        let inUse = [srcYRef, srcUVRef, dstYRef, dstUVRef]
        commandBuffer.addCompletedHandler { _ in withExtendedLifetime(inUse) {} }
        return commandBuffer
    }

    private func texture(for image: CGImage, device: MTLDevice) -> MTLTexture? {
        let key = ObjectIdentifier(image)
        if let cached = tileTextures[key] { return cached.texture }

        let w = image.width, h = image.height
        let sizeKey = TextureSize(width: w, height: h)
        let tex: MTLTexture
        if var bucket = recycledTextures[sizeKey], let reused = bucket.popLast() {
            recycledTextures[sizeKey] = bucket
            tex = reused
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = .shaderRead
            desc.storageMode = .shared
            guard let created = device.makeTexture(descriptor: desc) else { return nil }
            tex = created
        }

        // Fast zero-conversion path when CGImage is already premultiplied little-endian BGRA8 (as produced by HUDRenderer).
        let isNativeBGRA = image.bitsPerComponent == 8
            && image.bitsPerPixel == 32
            && image.alphaInfo == .premultipliedFirst
            && image.byteOrderInfo == .order32Little

        if isNativeBGRA, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) {
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: image.bytesPerRow)
        } else {
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            rgba.withUnsafeMutableBytes { raw in
                if let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                       bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: info.rawValue) {
                    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: rgba, bytesPerRow: w * 4)
        }

        tileTextures[key] = (image, tex)
        tileTextureOrder.append(key)
        // Keep 16 cached entries (~4 frames of 4 tiles) so in-flight GPU command buffers never race on a recycled texture.
        if tileTextureOrder.count > 16 {
            let evicted = tileTextureOrder.removeFirst()
            if let old = tileTextures.removeValue(forKey: evicted) {
                let oldKey = TextureSize(width: old.texture.width, height: old.texture.height)
                var bucket = recycledTextures[oldKey] ?? []
                if bucket.count < 4 {
                    bucket.append(old.texture)
                    recycledTextures[oldKey] = bucket
                }
            }
        }
        return tex
    }

    private func drawCoreImage(_ tiles: [HUDTile], over source: CVPixelBuffer, into target: CVPixelBuffer) {
        let context = fallbackContext ?? {
            let ctx = CIContext(options: [.cacheIntermediates: false, .name: "hud"])
            fallbackContext = ctx
            return ctx
        }()
        let base = CIImage(cvPixelBuffer: source)
        let image = tiles.reduce(base) { $1.overlay.composited(over: $0) }
        context.render(image, to: target, bounds: base.extent, colorSpace: colorSpace)
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct TileUniforms {
        int2 tileOrigin;
        int2 tileSize;
        int2 chromaStart;
        int2 videoSize;
    };

    kernel void compositeHUDTileNV12(
        texture2d<float, access::read> srcY [[texture(0)]],
        texture2d<float, access::read> srcUV [[texture(1)]],
        texture2d<float, access::write> dstY [[texture(2)]],
        texture2d<float, access::write> dstUV [[texture(3)]],
        texture2d<float, access::read> tileTex [[texture(4)]],
        constant TileUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        int2 chromaPos = u.chromaStart + int2(gid);
        int2 basePx = chromaPos * 2;
        if (basePx.x >= u.videoSize.x || basePx.y >= u.videoSize.y || chromaPos.x < 0 || chromaPos.y < 0) {
            return;
        }

        float4 s[4];
        int2 px[4];
        bool anyVisible = false;

        for (int dy = 0; dy < 2; ++dy) {
            for (int dx = 0; dx < 2; ++dx) {
                int idx = dy * 2 + dx;
                int2 vp = basePx + int2(dx, dy);
                px[idx] = vp;
                int2 tp = vp - u.tileOrigin;
                if (tp.x >= 0 && tp.y >= 0 && tp.x < u.tileSize.x && tp.y < u.tileSize.y) {
                    float4 sample = tileTex.read(uint2(tp));
                    s[idx] = sample;
                    if (sample.a > 0.001f) {
                        anyVisible = true;
                    }
                } else {
                    s[idx] = float4(0.0f);
                }
            }
        }

        if (!anyVisible) {
            return;
        }

        float2 cbcrNorm = srcUV.read(uint2(chromaPos)).rg;
        float cb = (cbcrNorm.x - (128.0f / 255.0f)) * (255.0f / 224.0f);
        float cr = (cbcrNorm.y - (128.0f / 255.0f)) * (255.0f / 224.0f);

        float3 avgRGB = float3(0.0f);
        float count = 0.0f;

        for (int idx = 0; idx < 4; ++idx) {
            int2 vp = px[idx];
            if (vp.x >= u.videoSize.x || vp.y >= u.videoSize.y) {
                continue;
            }
            float yNorm = srcY.read(uint2(vp)).r;
            float y = (yNorm - (16.0f / 255.0f)) * (255.0f / 219.0f);

            float3 dstRGB = saturate(float3(
                y + 1.5748f * cr,
                y - 0.187324f * cb - 0.468124f * cr,
                y + 1.8556f * cb
            ));

            float4 src = s[idx];
            float3 outRGB = saturate(src.rgb + dstRGB * (1.0f - src.a));

            if (src.a > 0.001f) {
                float outY = (16.0f / 255.0f) + (219.0f / 255.0f) * (0.2126f * outRGB.r + 0.7152f * outRGB.g + 0.0722f * outRGB.b);
                dstY.write(float4(outY, 0.0f, 0.0f, 1.0f), uint2(vp));
            }

            avgRGB += outRGB;
            count += 1.0f;
        }

        if (count > 0.0f) {
            avgRGB /= count;
            float outCb = (128.0f / 255.0f) + (224.0f / 255.0f) * (-0.114572f * avgRGB.r - 0.385428f * avgRGB.g + 0.5f * avgRGB.b);
            float outCr = (128.0f / 255.0f) + (224.0f / 255.0f) * (0.5f * avgRGB.r - 0.454153f * avgRGB.g - 0.045847f * avgRGB.b);
            dstUV.write(float4(outCb, outCr, 0.0f, 1.0f), uint2(chromaPos));
        }
    }
    """
}
