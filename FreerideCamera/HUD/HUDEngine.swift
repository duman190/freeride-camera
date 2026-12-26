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
        var onData: [ObjectIdentifier: @Sendable (HUDData) -> Void] = [:]
    }

    private let queue = DispatchQueue(label: "hud.render", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    /// Touched only on `queue`.
    private nonisolated(unsafe) var renderer: (size: CGSize, renderer: HUDRenderer)?

    /// Always-current HUD values, even when no full-res bitmap frame is needed (e.g. 4K live capture).
    var currentData: HUDData {
        state.withLockUnchecked { $0.data }
    }

    /// Event-driven data listener used by `MovieRide` so 4K logging avoids a 30 Hz polling timer.
    /// Two cameras make two rides, so there can be one per `owner`.
    func setDataListener(for owner: AnyObject, _ listener: (@Sendable (HUDData) -> Void)?) {
        state.withLockUnchecked { $0.onData[ObjectIdentifier(owner)] = listener }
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
        let (changed, listeners) = state.withLockUnchecked { state -> (Bool, [@Sendable (HUDData) -> Void]) in
            if state.data == data && state.frame != nil { return (false, []) }
            state.data = data
            return (true, Array(state.onData.values))
        }
        if changed {
            for listener in listeners { listener(data) }
            schedule()
        }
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

/// How an upright HUD lies on a frame that is stored turned or mirrored.
struct HUDPlacement {
    /// Of the video as the viewer sees it.
    let uprightSize: CGSize
    /// From stored to upright pixels: quarter turns and mirroring only.
    let transform: CGAffineTransform

    init(transform: CGAffineTransform = .identity, size: CGSize) {
        let shown = CGRect(origin: .zero, size: size).applying(transform)
        uprightSize = shown.size
        self.transform = transform.concatenating(CGAffineTransform(translationX: -shown.minX, y: -shown.minY))
    }
}

/// Blends the HUD over camera/video frames directly in NV12 on the GPU via Metal (leaving ~88% of the frame bit-exact).
/// Shares a single compiled Metal pipeline across the process so shader compilation happens at most once.
/// Falls back cleanly to CoreImage if Metal is unavailable or the buffer isn't 8-bit (SDR) or 10-bit (HLG) NV12 video-range.
final class HUDCompositor: @unchecked Sendable {
    private struct TileUniforms {
        var tileOrigin: SIMD2<Int32>
        var tileSize: SIMD2<Int32>
        var chromaStart: SIMD2<Int32>
        var videoSize: SIMD2<Int32>
        /// Stored to upright pixels: `x * uprightX + y * uprightY + uprightOrigin`.
        var uprightX: SIMD2<Int32>
        var uprightY: SIMD2<Int32>
        var uprightOrigin: SIMD2<Int32>
        var isHDR: Int32
    }

    private struct SharedMetal: @unchecked Sendable {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let pipeline: MTLComputePipelineState
        let inPlacePipeline: MTLComputePipelineState?
        let hlgTilePipeline: MTLComputePipelineState
    }

    /// Compiled lazily on first draw (never during app launch) and reused across live recording & exports.
    private static let sharedMetal: SharedMetal? = {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: shaderSource, options: nil),
              let function = library.makeFunction(name: "compositeHUDTileNV12"),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let hlgFn = library.makeFunction(name: "convertHUDTileToHLG"),
              let hlgPipeline = try? device.makeComputePipelineState(function: hlgFn) else {
            return nil
        }
        let inPlacePipeline: MTLComputePipelineState? = if device.readWriteTextureSupport == .tier2,
            let fn = library.makeFunction(name: "compositeHUDTileNV12InPlace") {
            try? device.makeComputePipelineState(function: fn)
        } else {
            nil
        }
        return SharedMetal(device: device, queue: queue, pipeline: pipeline,
                           inPlacePipeline: inPlacePipeline, hlgTilePipeline: hlgPipeline)
    }()

    private var textureCache: CVMetalTextureCache?
    private var cacheInitialized = false
    private var fallbackContext: CIContext?
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)!

    /// Caches uploaded GPU textures by (`CGImage` identity, HDR) and recycles evicted textures of matching dimensions
    /// so 15 Hz HUD updates reuse GPU memory with zero `makeTexture` allocations and zero per-frame HDR pow/log math.
    private struct TileCacheKey: Hashable { let id: ObjectIdentifier; let isHDR: Bool }
    private var tileTextures: [TileCacheKey: (image: CGImage, texture: MTLTexture)] = [:]
    private var tileTextureOrder: [TileCacheKey] = []
    private struct TextureKey: Hashable { let width: Int; let height: Int; let isHDR: Bool }
    private var recycledTextures: [TextureKey: [MTLTexture]] = [:]
    /// Reusable private scratch planes used only on Tier-1 GPUs (iOS Simulator) where `rg` `read_write` isn't supported.
    private var scratchPlanes: (key: TextureKey, y: MTLTexture, uv: MTLTexture)?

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
    func enqueue(_ hud: HUDFrame?, over source: CVPixelBuffer, into target: CVPixelBuffer,
                 placement: HUDPlacement? = nil) -> MTLCommandBuffer? {
        let tiles = hud?.tiles ?? []
        if let commandBuffer = encodeMetal(tiles: tiles, over: source, into: target, placement: placement) {
            commandBuffer.commit()
            if let cache = textureCache { CVMetalTextureCacheFlush(cache, 0) }
            return commandBuffer
        }
        drawCoreImage(tiles, over: source, into: target, placement: placement)
        return nil
    }

    /// Blends HUD tiles in-place onto `target` inside an existing `MTLCommandBuffer` (zero 12 MB blit copy on real iPhones,
    /// pure-Metal scratch copy on Tier-1 Simulator GPUs so there is never a CoreImage color-range shift).
    func encodeOverlayInPlace(_ hud: HUDFrame?, into target: CVPixelBuffer, placement: HUDPlacement? = nil,
                              commandBuffer: MTLCommandBuffer) -> Bool {
        let tiles = hud?.tiles ?? []
        guard !tiles.isEmpty else { return true }
        guard let metal = Self.sharedMetal,
              metal.device === commandBuffer.device,
              let cache = ensureTextureCache(for: metal.device) else { return false }
        let pixelFormat = CVPixelBufferGetPixelFormatType(target)
        let isHDR = pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        guard isHDR || pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return false }
        let lumaFormat: MTLPixelFormat = isHDR ? .r16Unorm : .r8Unorm
        let chromaFormat: MTLPixelFormat = isHDR ? .rg16Unorm : .rg8Unorm
        if isHDR { Self.tagHLG(target) }
        let width = CVPixelBufferGetWidth(target), height = CVPixelBufferGetHeight(target)
        let chromaW = CVPixelBufferGetWidthOfPlane(target, 1), chromaH = CVPixelBufferGetHeightOfPlane(target, 1)

        var dstYRef: CVMetalTexture?, dstUVRef: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, target, nil, lumaFormat, width, height, 0, &dstYRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, target, nil, chromaFormat, chromaW, chromaH, 1, &dstUVRef) == kCVReturnSuccess,
              let dstY = dstYRef.flatMap(CVMetalTextureGetTexture),
              let dstUV = dstUVRef.flatMap(CVMetalTextureGetTexture) else { return false }

        var resolvedTiles: [(tile: HUDTile, texture: MTLTexture)] = []
        resolvedTiles.reserveCapacity(tiles.count)
        for tile in tiles {
            if let tileTex = texture(for: tile.image, isHDR: isHDR, metal: metal, commandBuffer: commandBuffer) {
                resolvedTiles.append((tile, tileTex))
            }
        }
        guard !resolvedTiles.isEmpty else { return true }
        let placement = placement ?? HUDPlacement(size: CGSize(width: width, height: height))

        let useInPlace = metal.inPlacePipeline != nil
        var srcYForFallback: MTLTexture?
        var srcUVForFallback: MTLTexture?
        if !useInPlace {
            let key = TextureKey(width: width, height: height, isHDR: isHDR)
            let scratch: (y: MTLTexture, uv: MTLTexture)
            if let existing = scratchPlanes, existing.key == key {
                scratch = (existing.y, existing.uv)
            } else {
                let yDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: lumaFormat, width: width, height: height, mipmapped: false)
                yDesc.usage = .shaderRead; yDesc.storageMode = .private
                let uvDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: chromaFormat, width: chromaW, height: chromaH, mipmapped: false)
                uvDesc.usage = .shaderRead; uvDesc.storageMode = .private
                guard let sy = metal.device.makeTexture(descriptor: yDesc),
                      let suv = metal.device.makeTexture(descriptor: uvDesc) else { return false }
                scratchPlanes = (key, sy, suv)
                scratch = (sy, suv)
            }
            if let blit = commandBuffer.makeBlitCommandEncoder() {
                blit.copy(from: dstY, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: width, height: height, depth: 1),
                          to: scratch.y, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.copy(from: dstUV, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: chromaW, height: chromaH, depth: 1),
                          to: scratch.uv, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.endEncoding()
            }
            srcYForFallback = scratch.y
            srcUVForFallback = scratch.uv
        }

        guard let compute = commandBuffer.makeComputeCommandEncoder() else { return true }
        let activePipeline = metal.inPlacePipeline ?? metal.pipeline
        compute.setComputePipelineState(activePipeline)
        if useInPlace {
            compute.setTexture(dstY, index: 0)
            compute.setTexture(dstUV, index: 1)
        } else {
            compute.setTexture(srcYForFallback, index: 0)
            compute.setTexture(srcUVForFallback, index: 1)
            compute.setTexture(dstY, index: 2)
            compute.setTexture(dstUV, index: 3)
        }

        let tgW = max(1, activePipeline.threadExecutionWidth)
        let tgH = max(1, min(16, activePipeline.maxTotalThreadsPerThreadgroup / tgW))
        let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)
        let tileTexIndex = useInPlace ? 2 : 4

        for (tile, tileTex) in resolvedTiles {
            let tw = tile.image.width, th = tile.image.height
            let origin = SIMD2<Int32>(Int32(tile.frame.minX.rounded()), Int32(tile.frame.minY.rounded()))
            let place = placement.transform
            let stored = CGRect(x: Int(origin.x), y: Int(origin.y), width: tw, height: th).applying(place.inverted())
            let clampedMinX = max(0, Int(stored.minX.rounded()))
            let clampedMinY = max(0, Int(stored.minY.rounded()))
            let clampedMaxX = min(width, Int(stored.maxX.rounded()))
            let clampedMaxY = min(height, Int(stored.maxY.rounded()))
            guard clampedMaxX > clampedMinX, clampedMaxY > clampedMinY else { continue }

            let cxStart = clampedMinX / 2, cyStart = clampedMinY / 2
            let gridW = (clampedMaxX + 1) / 2 - cxStart, gridH = (clampedMaxY + 1) / 2 - cyStart
            guard gridW > 0, gridH > 0 else { continue }

            var uniforms = TileUniforms(
                tileOrigin: origin,
                tileSize: SIMD2<Int32>(Int32(tw), Int32(th)),
                chromaStart: SIMD2<Int32>(Int32(cxStart), Int32(cyStart)),
                videoSize: SIMD2<Int32>(Int32(width), Int32(height)),
                uprightX: SIMD2<Int32>(Int32(place.a.rounded()), Int32(place.b.rounded())),
                uprightY: SIMD2<Int32>(Int32(place.c.rounded()), Int32(place.d.rounded())),
                uprightOrigin: SIMD2<Int32>(Int32((place.tx + (place.a + place.c - 1) / 2).rounded()),
                                            Int32((place.ty + (place.b + place.d - 1) / 2).rounded())),
                isHDR: isHDR ? 1 : 0
            )
            compute.setTexture(tileTex, index: tileTexIndex)
            compute.setBytes(&uniforms, length: MemoryLayout<TileUniforms>.stride, index: 0)
            let groups = MTLSize(width: (gridW + tgW - 1) / tgW, height: (gridH + tgH - 1) / tgH, depth: 1)
            compute.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
        }
        compute.endEncoding()

        let inUse = [dstYRef, dstUVRef]
        commandBuffer.addCompletedHandler { _ in withExtendedLifetime(inUse) {} }
        CVMetalTextureCacheFlush(cache, 0)
        return true
    }

    private func encodeMetal(tiles: [HUDTile], over source: CVPixelBuffer, into target: CVPixelBuffer,
                             placement: HUDPlacement? = nil) -> MTLCommandBuffer? {
        guard let metal = Self.sharedMetal,
              let cache = ensureTextureCache(for: metal.device),
              CVPixelBufferGetPixelFormatType(source) == CVPixelBufferGetPixelFormatType(target) else { return nil }
        let isHDR = CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        guard isHDR || CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return nil }
        let lumaFormat: MTLPixelFormat = isHDR ? .r16Unorm : .r8Unorm
        let chromaFormat: MTLPixelFormat = isHDR ? .rg16Unorm : .rg8Unorm
        if isHDR { Self.tagHLG(target) }
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        guard width == CVPixelBufferGetWidth(target), height == CVPixelBufferGetHeight(target) else { return nil }

        var srcYRef: CVMetalTexture?, srcUVRef: CVMetalTexture?
        var dstYRef: CVMetalTexture?, dstUVRef: CVMetalTexture?
        let chromaW = CVPixelBufferGetWidthOfPlane(source, 1)
        let chromaH = CVPixelBufferGetHeightOfPlane(source, 1)

        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, source, nil, lumaFormat, width, height, 0, &srcYRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, source, nil, chromaFormat, chromaW, chromaH, 1, &srcUVRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, target, nil, lumaFormat, width, height, 0, &dstYRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, target, nil, chromaFormat, chromaW, chromaH, 1, &dstUVRef) == kCVReturnSuccess,
              let srcY = srcYRef.flatMap(CVMetalTextureGetTexture),
              let srcUV = srcUVRef.flatMap(CVMetalTextureGetTexture),
              let dstY = dstYRef.flatMap(CVMetalTextureGetTexture),
              let dstUV = dstUVRef.flatMap(CVMetalTextureGetTexture),
              let commandBuffer = metal.queue.makeCommandBuffer() else {
            return nil
        }

        let placement = placement ?? HUDPlacement(size: CGSize(width: width, height: height))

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

        // 2. Prepare cached tile textures (for HDR, any brand-new tile runs a one-time sRGB -> HLG pass right here,
        //    so repeated 60 fps frames never recompute pow/log/sqrt per pixel).
        var resolvedTiles: [(tile: HUDTile, texture: MTLTexture)] = []
        resolvedTiles.reserveCapacity(tiles.count)
        for tile in tiles {
            if let tileTex = texture(for: tile.image, isHDR: isHDR, metal: metal, commandBuffer: commandBuffer) {
                resolvedTiles.append((tile, tileTex))
            }
        }

        // 3. Compute-blend ONLY the 4 disjoint corner rectangles reading from `src` and writing to `dst`
        //    (avoids read_write texture cache barriers on Apple Silicon GPUs).
        if !resolvedTiles.isEmpty, let compute = commandBuffer.makeComputeCommandEncoder() {
            compute.setComputePipelineState(metal.pipeline)
            compute.setTexture(srcY, index: 0)
            compute.setTexture(srcUV, index: 1)
            compute.setTexture(dstY, index: 2)
            compute.setTexture(dstUV, index: 3)

            let tgW = max(1, metal.pipeline.threadExecutionWidth)
            let tgH = max(1, min(16, metal.pipeline.maxTotalThreadsPerThreadgroup / tgW))
            let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)

            for (tile, tileTex) in resolvedTiles {
                let tw = tile.image.width
                let th = tile.image.height
                let origin = SIMD2<Int32>(Int32(tile.frame.minX.rounded()), Int32(tile.frame.minY.rounded()))
                // Where the tile lies on the stored picture.
                let place = placement.transform
                let stored = CGRect(x: Int(origin.x), y: Int(origin.y), width: tw, height: th).applying(place.inverted())
                let minX = Int(stored.minX.rounded()), minY = Int(stored.minY.rounded())
                let maxX = Int(stored.maxX.rounded()), maxY = Int(stored.maxY.rounded())
                let clampedMinX = max(0, minX)
                let clampedMinY = max(0, minY)
                let clampedMaxX = min(width, maxX)
                let clampedMaxY = min(height, maxY)
                guard clampedMaxX > clampedMinX, clampedMaxY > clampedMinY else { continue }

                let cxStart = clampedMinX / 2
                let cyStart = clampedMinY / 2
                let cxEnd = (clampedMaxX + 1) / 2
                let cyEnd = (clampedMaxY + 1) / 2
                let gridW = cxEnd - cxStart
                let gridH = cyEnd - cyStart
                guard gridW > 0, gridH > 0 else { continue }

                var uniforms = TileUniforms(
                    tileOrigin: origin,
                    tileSize: SIMD2<Int32>(Int32(tw), Int32(th)),
                    chromaStart: SIMD2<Int32>(Int32(cxStart), Int32(cyStart)),
                    videoSize: SIMD2<Int32>(Int32(width), Int32(height)),
                    uprightX: SIMD2<Int32>(Int32(place.a.rounded()), Int32(place.b.rounded())),
                    uprightY: SIMD2<Int32>(Int32(place.c.rounded()), Int32(place.d.rounded())),
                    // From pixel centre to pixel centre.
                    uprightOrigin: SIMD2<Int32>(Int32((place.tx + (place.a + place.c - 1) / 2).rounded()),
                                                Int32((place.ty + (place.b + place.d - 1) / 2).rounded())),
                    isHDR: isHDR ? 1 : 0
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

    private func uploadBGRA(_ image: CGImage, into tex: MTLTexture) {
        let w = image.width, h = image.height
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
    }

    private func texture(for image: CGImage, isHDR: Bool, metal: SharedMetal, commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        let key = TileCacheKey(id: ObjectIdentifier(image), isHDR: isHDR)
        if let cached = tileTextures[key] { return cached.texture }

        let w = image.width, h = image.height
        let sizeKey = TextureKey(width: w, height: h, isHDR: isHDR)
        let tex: MTLTexture
        if var bucket = recycledTextures[sizeKey], let reused = bucket.popLast() {
            recycledTextures[sizeKey] = bucket
            tex = reused
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: isHDR ? .rgba16Unorm : .bgra8Unorm, width: w, height: h, mipmapped: false)
            desc.usage = isHDR ? [.shaderRead, .shaderWrite] : .shaderRead
            desc.storageMode = isHDR ? .private : .shared
            guard let created = metal.device.makeTexture(descriptor: desc) else { return nil }
            tex = created
        }

        if isHDR {
            // Upload BGRA8 into a fresh staging texture and convert once to premultiplied HLG on GPU.
            let sDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            sDesc.usage = .shaderRead
            sDesc.storageMode = .shared
            guard let staging = metal.device.makeTexture(descriptor: sDesc),
                  let enc = commandBuffer.makeComputeCommandEncoder() else { return nil }
            uploadBGRA(image, into: staging)
            enc.setComputePipelineState(metal.hlgTilePipeline)
            enc.setTexture(staging, index: 0)
            enc.setTexture(tex, index: 1)
            let tgW = max(1, metal.hlgTilePipeline.threadExecutionWidth)
            let tgH = max(1, min(16, metal.hlgTilePipeline.maxTotalThreadsPerThreadgroup / tgW))
            enc.dispatchThreadgroups(
                MTLSize(width: (w + tgW - 1) / tgW, height: (h + tgH - 1) / tgH, depth: 1),
                threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1))
            enc.endEncoding()
            commandBuffer.addCompletedHandler { _ in withExtendedLifetime(staging) {} }
        } else {
            uploadBGRA(image, into: tex)
        }

        tileTextures[key] = (image, tex)
        tileTextureOrder.append(key)
        // Keep 16 cached entries (~4 frames of 4 tiles) so in-flight GPU command buffers never race on a recycled texture.
        if tileTextureOrder.count > 16 {
            let evicted = tileTextureOrder.removeFirst()
            if let old = tileTextures.removeValue(forKey: evicted) {
                let oldKey = TextureKey(width: old.texture.width, height: old.texture.height, isHDR: evicted.isHDR)
                var bucket = recycledTextures[oldKey] ?? []
                if bucket.count < 4 {
                    bucket.append(old.texture)
                    recycledTextures[oldKey] = bucket
                }
            }
        }
        return tex
    }

    private static func tagHLG(_ buffer: CVPixelBuffer) {
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
    }

    func drawCoreImage(_ tiles: [HUDTile], over source: CVPixelBuffer, into target: CVPixelBuffer, placement: HUDPlacement? = nil) {
        let context = fallbackContext ?? {
            let ctx = CIContext(options: [.cacheIntermediates: false, .name: "hud"])
            fallbackContext = ctx
            return ctx
        }()
        let base = CIImage(cvPixelBuffer: source)
        let isHDR = CVPixelBufferGetPixelFormatType(target) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        if isHDR { Self.tagHLG(target) }
        let placement = placement ?? HUDPlacement(size: base.extent.size)
        // Core Image counts from the bottom, the placement from the top.
        func flip(_ height: CGFloat) -> CGAffineTransform { CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height) }
        let turn = flip(base.extent.height).concatenating(placement.transform).concatenating(flip(placement.uprightSize.height))
        let image = tiles.reduce(base) { $1.overlay.transformed(by: turn.inverted()).composited(over: $0) }
        context.render(image, to: target, bounds: base.extent,
                       colorSpace: isHDR ? CGColorSpace(name: CGColorSpace.itur_2100_HLG) : colorSpace)
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct TileUniforms {
        int2 tileOrigin;
        int2 tileSize;
        int2 chromaStart;
        int2 videoSize;
        int2 uprightX;
        int2 uprightY;
        int2 uprightOrigin;
        int isHDR;
    };

    // The HUD is sRGB. Its white becomes 500 nits, or 89% HLG: ordinary HDR white (203 nits) looks grey beside sunlit snow.
    static float3 hudToHLG(float3 c) {
        float3 l = select(pow((c + 0.055f) / 1.055f, 2.4f), c / 12.92f, c <= 0.04045f);
        l = float3(dot(l, float3(0.6274f, 0.3293f, 0.0433f)),
                   dot(l, float3(0.0691f, 0.9195f, 0.0114f)),
                   dot(l, float3(0.0164f, 0.0880f, 0.8956f)));
        l = pow(max(l, 0.0f) * 0.5f, 1.0f / 1.2f);
        return select(0.17883277f * log(max(12.0f * l - 0.28466892f, 1e-6f)) + 0.55991073f, sqrt(3.0f * l), l <= 1.0f / 12.0f);
    }

    /// Pre-converts one sRGB premultiplied BGRA8 HUD tile to premultiplied HLG RGBA16 once on tile upload
    /// so 60 fps HDR video compositing skips per-pixel pow/log/sqrt completely.
    kernel void convertHUDTileToHLG(
        texture2d<float, access::read> srcTile [[texture(0)]],
        texture2d<float, access::write> dstHLG [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= dstHLG.get_width() || gid.y >= dstHLG.get_height()) { return; }
        float4 s = srcTile.read(gid);
        if (s.a > 0.001f) {
            s.rgb = hudToHLG(saturate(s.rgb / s.a)) * s.a;
        } else {
            s = float4(0.0f);
        }
        dstHLG.write(s, gid);
    }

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
                int2 tp = vp.x * u.uprightX + vp.y * u.uprightY + u.uprightOrigin - u.tileOrigin;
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
        bool hdr = u.isHDR != 0;
        // 10-bit values sit in the upper bits of 16.
        float full = hdr ? 65535.0f / 64.0f : 255.0f;
        float black = hdr ? 64.0f : 16.0f, lumaRange = hdr ? 876.0f : 219.0f;
        float grey = hdr ? 512.0f : 128.0f, chromaRange = hdr ? 896.0f : 224.0f;
        // Red and blue weights of BT.2020 or BT.709.
        float kr = hdr ? 0.2627f : 0.2126f, kb = hdr ? 0.0593f : 0.0722f, kg = 1.0f - kr - kb;
        float crToR = 2.0f * (1.0f - kr), cbToB = 2.0f * (1.0f - kb);
        float cb = (cbcrNorm.x * full - grey) / chromaRange;
        float cr = (cbcrNorm.y * full - grey) / chromaRange;

        float3 avgRGB = float3(0.0f);
        float count = 0.0f;

        for (int idx = 0; idx < 4; ++idx) {
            int2 vp = px[idx];
            if (vp.x >= u.videoSize.x || vp.y >= u.videoSize.y) {
                continue;
            }
            float yNorm = srcY.read(uint2(vp)).r;
            float y = (yNorm * full - black) / lumaRange;

            float3 dstRGB = float3(
                y + crToR * cr,
                y - (kb * cbToB * cb + kr * crToR * cr) / kg,
                y + cbToB * cb
            );

            float4 src = s[idx];
            if (!hdr) {
                dstRGB = saturate(dstRGB);
            }
            float3 outRGB = src.rgb + dstRGB * (1.0f - src.a);
            if (!hdr) { outRGB = saturate(outRGB); }

            if (src.a > 0.001f) {
                float outY = (black + lumaRange * dot(outRGB, float3(kr, kg, kb))) / full;
                dstY.write(float4(outY, 0.0f, 0.0f, 1.0f), uint2(vp));
            }

            avgRGB += outRGB;
            count += 1.0f;
        }

        if (count > 0.0f) {
            avgRGB /= count;
            float luma = dot(avgRGB, float3(kr, kg, kb));
            float outCb = (grey + chromaRange * (avgRGB.b - luma) / cbToB) / full;
            float outCr = (grey + chromaRange * (avgRGB.r - luma) / crToR) / full;
            dstUV.write(float4(outCb, outCr, 0.0f, 1.0f), uint2(chromaPos));
        }
    }

    /// Blends one HUD tile in-place over an already-rendered NV12 target (avoids a full 4K blit copy in fused 3D/side-by-side exports).
    kernel void compositeHUDTileNV12InPlace(
        texture2d<float, access::read_write> yTex [[texture(0)]],
        texture2d<float, access::read_write> uvTex [[texture(1)]],
        texture2d<float, access::read> tileTex [[texture(2)]],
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
                int2 tp = vp.x * u.uprightX + vp.y * u.uprightY + u.uprightOrigin - u.tileOrigin;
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

        float2 cbcrNorm = uvTex.read(uint2(chromaPos)).rg;
        bool hdr = u.isHDR != 0;
        float full = hdr ? 65535.0f / 64.0f : 255.0f;
        float black = hdr ? 64.0f : 16.0f, lumaRange = hdr ? 876.0f : 219.0f;
        float grey = hdr ? 512.0f : 128.0f, chromaRange = hdr ? 896.0f : 224.0f;
        float kr = hdr ? 0.2627f : 0.2126f, kb = hdr ? 0.0593f : 0.0722f, kg = 1.0f - kr - kb;
        float crToR = 2.0f * (1.0f - kr), cbToB = 2.0f * (1.0f - kb);
        float cb = (cbcrNorm.x * full - grey) / chromaRange;
        float cr = (cbcrNorm.y * full - grey) / chromaRange;

        float3 avgRGB = float3(0.0f);
        float count = 0.0f;

        for (int idx = 0; idx < 4; ++idx) {
            int2 vp = px[idx];
            if (vp.x >= u.videoSize.x || vp.y >= u.videoSize.y) {
                continue;
            }
            float yNorm = yTex.read(uint2(vp)).r;
            float y = (yNorm * full - black) / lumaRange;

            float3 dstRGB = float3(
                y + crToR * cr,
                y - (kb * cbToB * cb + kr * crToR * cr) / kg,
                y + cbToB * cb
            );

            float4 src = s[idx];
            if (!hdr) {
                dstRGB = saturate(dstRGB);
            }
            float3 outRGB = src.rgb + dstRGB * (1.0f - src.a);
            if (!hdr) { outRGB = saturate(outRGB); }

            if (src.a > 0.001f) {
                float outY = (black + lumaRange * dot(outRGB, float3(kr, kg, kb))) / full;
                yTex.write(float4(outY, 0.0f, 0.0f, 1.0f), uint2(vp));
            }

            avgRGB += outRGB;
            count += 1.0f;
        }

        if (count > 0.0f) {
            avgRGB /= count;
            float luma = dot(avgRGB, float3(kr, kg, kb));
            float outCb = (grey + chromaRange * (avgRGB.b - luma) / cbToB) / full;
            float outCr = (grey + chromaRange * (avgRGB.r - luma) / crToR) / full;
            uvTex.write(float4(outCb, outCr, 0.0f, 1.0f), uint2(chromaPos));
        }
    }
    """
}
