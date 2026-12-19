import AfterglowPoseSeam
import CoreVideo
import Metal

/// Metal textures over a camera's bi-planar 4:2:0 pixel buffer, for passthrough: one texture
/// cache and the 8-bit / 10-bit and video / full range rule (PixelLayout), shared by every camera
/// source instead of a copy in each.
final class CameraTextures: @unchecked Sendable {
    private var cache: CVMetalTextureCache?

    init(device: MTLDevice) {
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
    }

    /// The frame to draw, or nil when the buffer cannot be wrapped. Also lets the cache recycle
    /// entries the renderer no longer holds.
    func frame(pose: PoseSample, intrinsics: simd_float3x3, buffer: CVPixelBuffer) -> CapturedFrame? {
        defer { flush() }
        guard let cache else { return nil }
        let layout = PixelLayout(pixelFormat: CVPixelBufferGetPixelFormatType(buffer))
        guard let luma = texture(from: buffer, plane: 0, format: layout.tenBit ? .r16Unorm : .r8Unorm, cache: cache),
              let chroma = texture(from: buffer, plane: 1, format: layout.tenBit ? .rg16Unorm : .rg8Unorm, cache: cache) else { return nil }
        return CapturedFrame(pose: pose, intrinsics: intrinsics, imageWidth: CVPixelBufferGetWidth(buffer), imageHeight: CVPixelBufferGetHeight(buffer),
                             luma: luma.texture, chroma: chroma.texture, lumaRef: luma.ref, chromaRef: chroma.ref,
                             pixelBuffer: buffer, videoRange: layout.videoRange)
    }

    /// One plane of any buffer (depth and confidence maps too) as a texture with its cache entry.
    func texture(from buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> (texture: MTLTexture, ref: CVMetalTexture)? {
        guard let cache else { return nil }
        return texture(from: buffer, plane: plane, format: format, cache: cache)
    }

    func flush() {
        if let cache { CVMetalTextureCacheFlush(cache, 0) }
    }

    private func texture(from buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat,
                         cache: CVMetalTextureCache) -> (texture: MTLTexture, ref: CVMetalTexture)? {
        let width = CVPixelBufferGetWidthOfPlane(buffer, plane)
        let height = CVPixelBufferGetHeightOfPlane(buffer, plane)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format, width, height, plane, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return nil }
        return (texture, cvTexture)
    }
}
