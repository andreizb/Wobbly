// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import CoreVideo
@preconcurrency import Metal
import MetalKit
import WobblyCore
import simd

private let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float2 origin;
    float2 size;
    float2 uvScale;
    float2 uvOffset;
    float shadow;
    uint isTemplate;
    uint hasLiveBody;
};

struct VOut {
    float4 position [[position]];
    float2 uv;
    float2 globalPoint;
};

vertex VOut meshVertex(uint vid [[vertex_id]],
                       const device float4 *vertices [[buffer(0)]],
                       constant Uniforms &u [[buffer(1)]]) {
    float4 v = vertices[vid];
    float2 p = (v.xy - u.origin) / u.size;
    VOut out;
    out.position = float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
    out.uv = v.zw;
    out.globalPoint = v.xy;
    return out;
}

// Two native pixels immediately outside the AX bounds can contain the
// WindowServer stroke. Keep its half-texel filtering footprint too. Only
// the outer shadow fades during handoff.
inline float4 nativeWindow(float2 uv, texture2d<float> image, constant Uniforms &u) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 color = image.sample(s, uv * u.uvScale + u.uvOffset);
    float2 pixels = u.uvScale * float2(float(image.get_width()), float(image.get_height()));
    float2 outside = max(-uv, uv - 1.0f) * pixels;
    float shadow = smoothstep(2.5f, 3.5f, max(outside.x, outside.y));
    return color * mix(1.0f, u.shadow, shadow);
}

inline float4 sampledWindow(float2 uv, texture2d<float> image, texture2d<float> liveBody, constant Uniforms &u) {
    float4 base = nativeWindow(uv, image, u);
    if (u.hasLiveBody == 0u || any(uv < float2(0.0f)) || any(uv > float2(1.0f))) {
        return base;
    }
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 live = liveBody.sample(s, uv);
    if (live.a >= 0.999f) return live;
    // Pure-black rounded-corner shadow pixels from ignoreShadowsDisplay=false
    // fade with u.shadow during handoff so they never double-darken the real shadow.
    float maxRGB = max(live.r, max(live.g, live.b));
    if (maxRGB <= 0.004f && live.a < 0.6f) {
        return float4(0.0f, 0.0f, 0.0f, live.a * u.shadow);
    }
    // Preserve native drop shadow behind transparent rounded-corner cutouts
    // without darkening genuinely translucent interior pixels (where base.a == live.a).
    float extraShadow = max(0.0f, base.a - live.a) * u.shadow;
    float outAlpha = live.a + extraShadow * (1.0f - live.a);
    return float4(live.rgb, outAlpha);
}

fragment float4 windowFragment(VOut in [[stage_in]],
                               texture2d<float> image [[texture(0)]],
                               texture2d<float> liveBody [[texture(4)]],
                               constant Uniforms &u [[buffer(1)]]) {
    return sampledWindow(in.uv, image, liveBody, u);
}

"""

private let materialShaderSource = """
// The plate is a separate, fixed quad underneath the deforming mesh. Its
// bounds and the vertex positions use the same global, top-left CG space.
fragment float4 plateFragment(VOut in [[stage_in]], texture2d<float> image [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return float4(image.sample(s, in.uv).rgb, 1.0f);
}

fragment float4 glassFragment(VOut in [[stage_in]],
                              texture2d<float> image [[texture(0)]],
                              texture2d<float, access::read> lookup [[texture(1)]],
                              texture2d<float> background [[texture(2)]],
                              texture2d<float> mask [[texture(3)]],
                              texture2d<float> liveBody [[texture(4)]],
                              constant Uniforms &u [[buffer(1)]],
                              constant float4 &bounds [[buffer(2)]]) {
    float4 live = sampledWindow(in.uv, image, liveBody, u);
    // Keep actual transparency, native antialiasing and the exterior stroke.
    if (live.a < 1.0f || any(in.uv < float2(0.0f)) || any(in.uv > float2(1.0f))) return live;
    uint3 rgb = uint3(round(saturate(live.rgb) * 255.0f));
    uint key = ((rgb.r >> 3u) << 10u) | ((rgb.g >> 3u) << 5u) | (rgb.b >> 3u);
    float4 fit = lookup.read(uint2(key & 255u, key >> 8u));
    float rimScale = 1.0f;
    float2 maskUV = in.uv;
    if (fit.a <= 0.0f) {
        // Native macOS windows draw a 1pt (2px) bright specular inner rim on top
        // of translucent edges and rounded corners, shifting those pixels out of
        // the body's RGB5 key. Preserve the specular rim while matching its base
        // translucency to the immediately adjacent interior body pixel.
        float2 pixels = u.uvScale * float2(float(image.get_width()), float(image.get_height()));
        float2 fromEdge = min(in.uv, 1.0f - in.uv) * pixels;
        float2 inwardUV = clamp(in.uv, 3.5f / pixels, 1.0f - 3.5f / pixels);
        bool nearBorder = min(fromEdge.x, fromEdge.y) <= 2.5f;
        if (!nearBorder && max(fromEdge.x, fromEdge.y) <= 44.0f) {
            float2 cornerDir = select(float2(-1.0f), float2(1.0f), in.uv > 0.5f);
            float outA = sampledWindow(in.uv + cornerDir * (3.0f / pixels), image, liveBody, u).a;
            if (outA < 0.95f) {
                nearBorder = true;
                inwardUV = clamp(in.uv - cornerDir * (3.5f / pixels), 0.0f, 1.0f);
            }
        }
        if (!nearBorder) return live;
        float4 inLive = sampledWindow(inwardUV, image, liveBody, u);
        if (inLive.a < 0.999f) return live;
        float3 delta = live.rgb - inLive.rgb;
        if (any(delta < float3(-0.01f)) || all(delta <= float3(0.015f)) || any(delta > float3(0.22f))) return live;
        uint3 irgb = uint3(round(saturate(inLive.rgb) * 255.0f));
        uint ikey = ((irgb.r >> 3u) << 10u) | ((irgb.g >> 3u) << 5u) | (irgb.b >> 3u);
        fit = lookup.read(uint2(ikey & 255u, ikey >> 8u));
        if (fit.a <= 0.0f) return live;
        rimScale = 0.85f;
        maskUV = inwardUV;
    }
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float region = mask.sample(s, maskUV, level(0.0f)).a;
    if (region <= 0.004f) return live;

    // Use the screen point after deformation. Outside this sample there
    // is no measured background to use for a fitted correction.
    float2 uv = (in.globalPoint - bounds.xy) / bounds.zw;
    if (any(uv < float2(0.0f)) || any(uv >= float2(1.0f))) return live;
    float3 blurred = background.sample(s, uv, level(0.0f)).rgb;
    float3 bias = fit.rgb * 2.0f - 1.0f;
    float3 glass = saturate(live.rgb + rimScale * (bias + fit.a * blurred));
    return float4(mix(live.rgb, glass, region), 1.0f);
}

// The registered pickup already includes WindowServer's blurred backdrop.
// Blending it a second time would expose sharp content from behind the
// moving panel. Keep native coverage at cutouts and the exterior silhouette.
fragment float4 appearanceFragment(VOut in [[stage_in]],
                                   texture2d<float> image [[texture(0)]],
                                   texture2d<float> appearance [[texture(1)]],
                                   constant Uniforms &u [[buffer(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 source = nativeWindow(in.uv, image, u);
    if (u.isTemplate != 0u) {
        // Only the native rim and shadow carry color. The body is a mask,
        // never a fallback image. The visible capture is premultiplied BGRA.
        float2 pixels = float2(float(appearance.get_width()), float(appearance.get_height()));
        float2 edge = min(in.uv, 1.0f - in.uv) * pixels;
        if (any(edge <= float2(-0.5f))) return source;
        float4 pickup = appearance.sample(s, in.uv, level(0.0f));
        // With no outer ring, clamp_to_edge samples only body texels.
        if (all(edge >= float2(0.5f)) || all(u.uvScale == float2(1.0f))) {
            return pickup * source.a;
        }

        // A bilinear footprint straddling the body contains both native rim
        // and black mask texels. Replace only the latter's contribution.
        float2 weight = saturate(edge + 0.5f);
        float2 halfTexel = 0.5f / pixels;
        float2 bodyUV = clamp(in.uv, halfTexel, 1.0f - halfTexel);
        float4 mask = image.sample(s, bodyUV * u.uvScale + u.uvOffset, level(0.0f));
        return source + (pickup * mask.a - mask) * (weight.x * weight.y);
    }
    if (source.a <= 0.02f || any(in.uv < float2(0.0f)) || any(in.uv > float2(1.0f))) {
        return source;
    }
    float4 pickup = appearance.sample(s, in.uv, level(0.0f));
    if (pickup.a < 0.9999f) return source;

    // Detect the antialiased edge from the native alpha transition itself.
    // No fixed inset or synthetic radius is painted over the window.
    if (source.a < 1.0f) {
        float2 pixels = float2(float(appearance.get_width()), float(appearance.get_height()));
        float2 edge = min(in.uv, 1.0f - in.uv) * pixels;
        if (edge.x + edge.y < min(96.0f, 0.5f * min(pixels.x, pixels.y))) {
            float2 uv = in.uv * u.uvScale + u.uvOffset;
            float2 stepIn = sign(float2(0.5f) - in.uv) * (2.0f * u.uvScale / pixels);
            float outer = image.sample(s, uv - stepIn, level(0.0f)).a;
            float inner = image.sample(s, uv + stepIn, level(0.0f)).a;
            if (outer <= 0.02f || inner - outer > 0.08f) return source;
        }
    }
    return float4(pickup.rgb, 1.0f);
}
"""

private struct Uniforms {
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
    var uvScale: SIMD2<Float>
    var uvOffset: SIMD2<Float>
    var shadow: Float
    var isTemplate: UInt32
    var hasLiveBody: UInt32
}

/// Shared projection for the sampled material outline and the picked point.
/// The outermost ring carries the shadow and is not part of the window UVs.
struct MeshGrip {
    let tilesX: Int
    let tilesY: Int

    @inline(__always)
    private func xy(_ p: SIMD4<Float>) -> SIMD2<Float> { SIMD2(p.x, p.y) }

    /// Interpolate the actual two indexed triangles, including the last row
    /// and column. A smooth Bézier evaluation can differ by several pixels.
    func position(in vertices: [SIMD4<Float>], grid q: SIMD2<Float>) -> SIMD2<Float> {
        let i = min(max(Int(q.x), 0), tilesX - 1), j = min(max(Int(q.y), 0), tilesY - 1)
        let x = q.x - Float(i), y = q.y - Float(j)
        let columns = tilesX + 3
        let index = (j + 1) * columns + i + 1
        let b = xy(vertices[index + 1]), c = xy(vertices[index + columns])
        if x + y <= 1 {
            let a = xy(vertices[index])
            return a + (b - a) * x + (c - a) * y
        }
        let d = xy(vertices[index + columns + 1])
        return d + (c - d) * (1 - x) + (b - d) * (1 - y)
    }

    /// On one triangle the two columns of the displacement gradient are
    /// constant. The signed area relative to rest at gain g is exactly
    /// det(I + gD) = 1 + trace(D) g + det(D) g². Preserve shear and stretch
    /// regardless of magnitude unless the area would fall below 10%.
    @inline(__always)
    private func safeGain(_ limit: Float, _ x: SIMD2<Float>, _ y: SIMD2<Float>) -> Float {
        let trace = x.x + y.y
        let det = x.x * y.y - x.y * y.x
        // Include an interior minimum. Both axes can reverse and leave the
        // endpoint determinant positive even though the mesh folded en route.
        let hasMinimum = trace < 0 && trace + 2 * det * limit > 0
        if !hasMinimum && limit * (trace + det * limit) >= -0.9 { return limit }
        let discriminant = trace * trace - 3.6 * det
        guard discriminant > 0 else { return limit }
        let root = discriminant.squareRoot()
        // First positive root, choosing the form without cancellation.
        let crossing: Float
        if trace < 0 {
            crossing = 1.8 / (root - trace)
        } else if det < 0 {
            crossing = (root + trace) / (-2 * det)
        } else {
            return limit
        }
        return min(limit, crossing * 0.9999)
    }

    /// The actual picked texel stays at the cursor. Only the difference
    /// between each node's displacement and the picked displacement gets
    /// amplified. The upstream simulation and its release timing stay intact.
    @discardableResult
    func pin(_ vertices: inout [SIMD4<Float>], origin: SIMD2<Float>, size: SIMD2<Float>,
             grip: CGPoint) -> Float {
        let columns = tilesX + 3
        guard tilesX > 0, tilesY > 0, vertices.count == columns * (tilesY + 3),
              size.x > 0, size.y > 0, size.x.isFinite, size.y.isFinite,
              grip.x.isFinite, grip.y.isFinite else { return 1 }
        let local = simd_clamp(SIMD2(Float(grip.x), Float(grip.y)), .zero, size)
        let grid = SIMD2(Float(tilesX), Float(tilesY))
        let actual = position(in: vertices, grid: (local / size) * grid)
        let pickedDisplacement = actual - (origin + local)
        var gain: Float = 1.25
        var peakSquared: Float = 0
        let ex = SIMD2<Float>(1, 0), ey = SIMD2<Float>(0, 1)
        for row in 0..<(tilesY + 2) {
            for col in 0..<(tilesX + 2) {
                let k = row * columns + col
                let a = vertices[k], b = vertices[k + 1]
                let c = vertices[k + columns], d = vertices[k + columns + 1]
                let rest = origin + SIMD2(a.z, a.w) * size
                peakSquared = max(peakSquared, simd_length_squared((xy(a) - rest) - pickedDisplacement))

                // Include every actual triangle of the shadow ring. Zero-width
                // outsets make degenerate triangles which Metal never draws.
                let width = (b.z - a.z) * size.x, height = (c.w - a.w) * size.y
                guard width > 0, height > 0 else { continue }
                gain = safeGain(gain, (xy(b) - xy(a)) / width - ex, (xy(c) - xy(a)) / height - ey)
                gain = safeGain(gain, (xy(d) - xy(c)) / width - ex, (xy(d) - xy(b)) / height - ey)
            }
        }

        // Ease the extra gain out over the last few points so a small
        // residual spring vibration cannot turn into a visible release pop.
        let t = min(1, max(0, (peakSquared.squareRoot() - 1) / 8))
        gain = min(gain, 1 + 0.25 * t * t * (3 - 2 * t))
        for k in vertices.indices {
            let v = vertices[k]
            let rest = origin + SIMD2(v.z, v.w) * size
            let p = rest + ((xy(v) - rest) - pickedDisplacement) * gain
            vertices[k].x = p.x
            vertices[k].y = p.y
        }
        return gain
    }
}

/// Measure the exact grid uploaded to the GPU. Its outermost row and column
/// on each side carry the shadow, even when the shadow has zero width.
struct MeshDistortion {
    let points: Float
    let bodyBounds: CGRect
    let sceneBounds: CGRect

    /// Suppress only the part of a shadow that would intrude under the
    /// menu bar. A single body vertex crossing the boundary opens the full
    /// projection on that display. The Metal load-action clear is unaffected.
    func topClipRows(in screen: CGRect, guardHeight: CGFloat, pixelHeight: Int) -> Int {
        guard pixelHeight > 1, guardHeight > 0, guardHeight < screen.height,
              screen.height.isFinite, !bodyBounds.isEmpty,
              bodyBounds.minY >= screen.minY + guardHeight,
              sceneBounds.minY < screen.minY + guardHeight else { return 0 }
        let rows = (guardHeight * (CGFloat(pixelHeight) / screen.height)).rounded(.up)
        return min(pixelHeight - 1, Int(rows))
    }

    init(vertices: [SIMD4<Float>], tilesX: Int, tilesY: Int, size: SIMD2<Float>) {
        let columns = tilesX + 3
        guard tilesX > 0, tilesY > 0, vertices.count == columns * (tilesY + 3) else {
            points = 0
            bodyBounds = .null
            sceneBounds = .null
            return
        }
        let corner = vertices[columns + 1]
        let origin = SIMD2(corner.x, corner.y)
        var minimum = origin, maximum = origin
        var bodyMin = origin, bodyMax = origin
        var squared: Float = 0
        for row in 0..<(tilesY + 3) {
            for col in 0..<columns {
                let v = vertices[row * columns + col]
                let p = SIMD2(v.x, v.y)
                minimum = simd_min(minimum, p)
                maximum = simd_max(maximum, p)
                guard row > 0, row <= tilesY + 1, col > 0, col <= tilesX + 1 else { continue }
                bodyMin = simd_min(bodyMin, p)
                bodyMax = simd_max(bodyMax, p)
                // Relative to the rendered corner, so translating the entire
                // mesh by any distance contributes zero to the warp.
                let expected = origin + SIMD2(v.z, v.w) * size
                squared = max(squared, simd_length_squared(p - expected))
            }
        }
        func bounds(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> CGRect {
            CGRect(x: CGFloat(a.x), y: CGFloat(a.y), width: CGFloat(b.x - a.x), height: CGFloat(b.y - a.y))
        }
        points = squared.squareRoot()
        bodyBounds = bounds(bodyMin, bodyMax)
        sceneBounds = bounds(minimum, maximum)
    }
}

/// Draws the window capture, native shadow included, onto the deformed mesh: the shadow sits on an outer
/// ring of the mesh, so it deforms along with the window. All overlays (one per screen) share the same scene.
@MainActor
final class MeshRenderer {
    let device: MTLDevice
    /// 0 while the real window (with its own shadow) is still underneath, so the two don't add up;
    /// in between while handing over to or from it.
    var shadowOpacity: Float = 1
    private(set) var hasScene = false
    var onPresented: ((CFTimeInterval, Float, CGRect) -> Void)?
    private var geometry: MeshDistortion?
    /// One-shot BGRA readback for the installer's synthetic window (ID 0).
    /// Real captures and normal framebuffer-only overlays are never copied.
    var inspectNextDrawable: ((MTLBuffer, Int, Int, Int) -> Void)?
    private var syntheticFrame = false
    private var templateFrame = false
    /// The fixed plate(s) may remain on a display after the mesh has left it.
    var sceneBounds: CGRect {
        let moving = geometry?.sceneBounds ?? .null
        return plates.reduce(moving) { $0.union($1.bounds) }
    }

    private let queue: MTLCommandQueue
    private let windowPipeline: MTLRenderPipelineState
    private let appearancePipeline: MTLRenderPipelineState?
    private let platePipeline: MTLRenderPipelineState?
    private let glassPipeline: MTLRenderPipelineState?
    private let whiteMask: MTLTexture?
    private typealias Image = (lease: TextureLease?, texture: MTLTexture)
    private typealias Backdrop = (image: Image, bounds: CGRect)
    var hasAppearance: Bool { appearance != nil }
    var hasPlate: Bool { !plates.isEmpty }
    var hasGlass: Bool { glass != nil }
    private var appearance: Image?
    private var plates: [Backdrop] = []
    private var glass: (lookup: Image, mask: Image?, background: Backdrop)?
    private var indexBuffer: MTLBuffer?
    private var indexCount = 0
    private var tiles = (x: 0, y: 0)
    private var textureCache: CVMetalTextureCache?
    private var texture: MTLTexture?
    private var liveTexture: MTLTexture?
    private var initialBodySize = CGSize.zero
    // A Core Video texture must stay alive until GPU sampling completes.
    // The completion handler retains the wrapper and never mutates its contents.
    private struct TextureLease: @unchecked Sendable {
        let texture: CVMetalTexture
    }
    private var cvTexture: TextureLease?
    private var liveLease: TextureLease?
    private var uvScale = SIMD2<Float>(repeating: 1)
    private var uvOffset = SIMD2<Float>.zero
    private var shadowInsets = ShadowInsets()
    private var vertices: [SIMD4<Float>] = []
    private var vertexRing: [MTLBuffer] = []
    private var vertexRingCapacity = 0
    private var vertexRingIndex = 0
    private var vertexBuffer: MTLBuffer?

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue

        do {
            let library: MTLLibrary
            do {
                library = try device.makeLibrary(source: shaderSource + "\n" + materialShaderSource, options: nil)
            } catch {
                // An optional pickup reference must not disable mesh rendering
                // if an older driver rejects the additional fragment function.
                NSLog("Wobbly: material pass unavailable: \(error)")
                library = try device.makeLibrary(source: shaderSource, options: nil)
            }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "meshVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "windowFragment")
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = .bgra8Unorm
            color.isBlendingEnabled = true
            color.rgbBlendOperation = .add
            color.alphaBlendOperation = .add
            color.sourceRGBBlendFactor = .one
            color.sourceAlphaBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            windowPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            func pipeline(_ name: String) -> MTLRenderPipelineState? {
                guard let fragment = library.makeFunction(name: name) else { return nil }
                descriptor.fragmentFunction = fragment
                return try? device.makeRenderPipelineState(descriptor: descriptor)
            }
            appearancePipeline = pipeline("appearanceFragment")
            platePipeline = pipeline("plateFragment")
            glassPipeline = pipeline("glassFragment")
            let maskDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
            maskDesc.storageMode = .shared
            maskDesc.usage = .shaderRead
            if let fallback = device.makeTexture(descriptor: maskDesc) {
                var white: [UInt8] = [255, 255, 255, 255]
                fallback.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &white, bytesPerRow: 4)
                whiteMask = fallback
            } else {
                whiteMask = nil
            }
        } catch {
            NSLog("Wobbly: failed to compile shaders: \(error)")
            return nil
        }

        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    /// Triangles for the (tilesX + 1) × (tilesY + 1) vertex grid; rebuilt only when the tiles change.
    private func prepareIndices(tilesX: Int, tilesY: Int) {
        guard tiles != (tilesX, tilesY) else { return }
        var indices: [UInt16] = []
        indices.reserveCapacity(tilesX * tilesY * 6)
        for j in 0..<tilesY {
            for i in 0..<tilesX {
                let a = UInt16(j * (tilesX + 1) + i)
                let b = a + 1
                let c = a + UInt16(tilesX + 1)
                let d = c + 1
                indices += [a, b, c, b, d, c]
            }
        }
        indexBuffer = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt16>.stride)
        indexCount = indices.count
        tiles = (tilesX, tilesY)
    }

    /// Use the IOSurface directly. CPU-backed auxiliary images can also be
    /// uploaded without holding the pixel buffer locked during GPU work.
    private func prepare(_ buffer: CVPixelBuffer, allowUpload: Bool = true) -> Image? {
        guard let textureCache else { return nil }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let metalFormat: MTLPixelFormat
        if format == kCVPixelFormatType_32BGRA {
            metalFormat = .bgra8Unorm
        } else if format == kCVPixelFormatType_64RGBAHalf {
            metalFormat = .rgba16Float
        } else {
            return nil
        }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        var wrapper: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, textureCache, buffer, nil, metalFormat, width, height, 0, &wrapper)
        if status == kCVReturnSuccess, let wrapper, let texture = CVMetalTextureGetTexture(wrapper) {
            return (TextureLease(texture: wrapper), texture)
        }
        guard allowUpload, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: metalFormat, width: width,
                                                            height: height, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .shaderRead
        guard let data = CVPixelBufferGetBaseAddress(buffer), let texture = device.makeTexture(descriptor: desc) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: data, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer))
        return (nil, texture)
    }

    private func prepareBackdrop(_ sample: BackdropSample) -> Backdrop? {
        let b = sample.bounds
        guard !b.isEmpty, !b.isInfinite, b.minX.isFinite, b.minY.isFinite,
              b.maxX.isFinite, b.maxY.isFinite, let image = prepare(sample.pixelBuffer) else { return nil }
        return (image, b)
    }

    @discardableResult
    func setPlate(_ sample: BackdropSample) -> Bool {
        guard platePipeline != nil, let next = prepareBackdrop(sample) else { return false }
        plates = [next]
        return true
    }

    @discardableResult
    func setPlates(_ samples: [BackdropSample]) -> Bool {
        guard platePipeline != nil, !samples.isEmpty else { return false }
        var prepared: [Backdrop] = []
        prepared.reserveCapacity(samples.count)
        for sample in samples {
            guard let next = prepareBackdrop(sample) else { return false }
            prepared.append(next)
        }
        plates = prepared
        return true
    }

    @discardableResult
    func upsertPlate(_ sample: BackdropSample) -> Bool {
        guard platePipeline != nil, let next = prepareBackdrop(sample) else { return false }
        if let idx = plates.firstIndex(where: { $0.bounds == next.bounds }) {
            plates[idx] = next
        } else {
            plates.append(next)
        }
        if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
        return true
    }

    func clearPlate() { plates.removeAll() }

    @discardableResult
    func setGlass(_ fit: GlassFit, background: BackdropSample) -> Bool {
        guard glassPipeline != nil, whiteMask != nil, CVPixelBufferGetWidth(fit.lookup) == 256,
              CVPixelBufferGetHeight(fit.lookup) == 128, let lookup = prepare(fit.lookup),
              let sample = prepareBackdrop(background) else { return false }
        var preparedMask: Image?
        if let maskBuffer = fit.mask {
            guard let maskImage = prepare(maskBuffer) else { return false }
            preparedMask = maskImage
        }
        glass = (lookup, preparedMask, sample)
        return true
    }

    func clearGlass() { glass = nil }

    func updateBackground(_ sample: BackdropSample) {
        guard glass != nil, let next = prepareBackdrop(sample) else { return }
        glass?.background = next
        if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
    }

    func setFrame(_ frame: CapturedFrame) -> Bool {
        guard let source = prepare(frame.pixelBuffer, allowUpload: false), let lease = source.lease else { return false }
        // A live update discards the cover and keeps its learned glass fit.
        // Never install a template mask without a registered pickup.
        var prepared: Image?
        if let map = frame.appearance, appearancePipeline != nil,
           CGFloat(CVPixelBufferGetWidth(map)) == frame.windowRect.width,
           CGFloat(CVPixelBufferGetHeight(map)) == frame.windowRect.height {
            prepared = prepare(map)
        }
        guard !frame.isTemplate || (prepared != nil && appearancePipeline != nil) else { return false }
        cvTexture = lease
        texture = source.texture
        liveTexture = nil
        liveLease = nil
        initialBodySize = frame.windowRect.size
        appearance = prepared
        templateFrame = frame.isTemplate
        let bufferSize = SIMD2(Float(source.texture.width), Float(source.texture.height))
        uvScale = SIMD2(Float(frame.windowRect.width), Float(frame.windowRect.height)) / bufferSize
        uvOffset = SIMD2(Float(frame.windowRect.minX), Float(frame.windowRect.minY)) / bufferSize
        shadowInsets = frame.shadow
        syntheticFrame = frame.windowID == 0
        return true
    }

    /// Update only the crisp 1:1 window body from a bare LiveCapture stream while
    /// preserving the initial captured shadow ring, exterior rim, and GlassFit.
    func setLiveBody(_ frame: CapturedFrame) -> Bool {
        guard texture != nil, !templateFrame, !frame.isTemplate,
              frame.windowRect.origin == .zero,
              frame.windowRect.size == initialBodySize,
              let source = prepare(frame.pixelBuffer, allowUpload: false),
              let lease = source.lease else { return false }
        liveLease = lease
        liveTexture = source.texture
        appearance = nil
        if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
        return true
    }

    func update(from deformer: WindowDeformer, tilesX: Int, tilesY: Int, grip: CGPoint? = nil) {
        // The shadow ring adds a row and a column of tiles on each side.
        prepareIndices(tilesX: tilesX + 2, tilesY: tilesY + 2)
        let outset = (Float(shadowInsets.left), Float(shadowInsets.top), Float(shadowInsets.right), Float(shadowInsets.bottom))
        deformer.fillVertices(tilesX: tilesX, tilesY: tilesY, outset: outset, into: &vertices)
        if let grip {
            MeshGrip(tilesX: tilesX, tilesY: tilesY).pin(&vertices, origin: deformer.origin,
                                                        size: deformer.size, grip: grip)
        }
        // Rotate through a 3-slot shared buffer ring so 120 Hz updates avoid
        // allocating a new MTLBuffer every tick while never overwriting in-flight GPU reads.
        let byteCount = vertices.count * MemoryLayout<SIMD4<Float>>.stride
        if byteCount > vertexRingCapacity || vertexRing.count < 3 {
            vertexRing = (0..<3).compactMap { _ in
                device.makeBuffer(length: max(byteCount, 4096), options: .storageModeShared)
            }
            vertexRingCapacity = vertexRing.count == 3 ? max(byteCount, 4096) : 0
            vertexRingIndex = 0
        }
        if vertexRing.count == 3 {
            let slot = vertexRing[vertexRingIndex]
            vertexRingIndex = (vertexRingIndex + 1) % 3
            vertices.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    memcpy(slot.contents(), src, byteCount)
                }
            }
            vertexBuffer = slot
        } else {
            vertexBuffer = device.makeBuffer(bytes: vertices, length: byteCount, options: .storageModeShared)
        }

        let current = MeshDistortion(vertices: vertices, tilesX: tilesX, tilesY: tilesY, size: deformer.size)
        geometry = current
        hasScene = texture != nil && vertexBuffer != nil && indexBuffer != nil && !current.bodyBounds.isEmpty
    }

    func clearScene() {
        hasScene = false
        geometry = nil
        onPresented = nil
        inspectNextDrawable = nil
        syntheticFrame = false
        templateFrame = false
        plates.removeAll()
        glass = nil
        texture = nil
        liveTexture = nil
        initialBodySize = .zero
        appearance = nil
        cvTexture = nil
        liveLease = nil
        vertexBuffer = nil
        if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
    }

    func draw(in view: MTKView, screenRect: CGRect, topShadowGuard: CGFloat = 0,
              onClear: (@MainActor @Sendable () -> Void)? = nil,
              onGPUComplete: (@Sendable () -> Void)? = nil) {
        let inspect = inspectNextDrawable
        if inspect != nil { inspectNextDrawable = nil }
        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            onGPUComplete?()
            return
        }

        let rendered = encodeScene(encoder, commandBuffer: commandBuffer, screenRect: screenRect,
                                   width: drawable.texture.width, height: drawable.texture.height,
                                   topShadowGuard: topShadowGuard)
        // Clearing and plate-only passes must never trigger the handoff.
        if rendered, let callback = onPresented, let geometry, geometry.bodyBounds.intersects(screenRect) {
            let warp = geometry.points
            drawable.addPresentedHandler { surface in
                let time = surface.presentedTime
                guard time.isFinite, time > 0 else { return }
                DispatchQueue.main.async { callback(time, warp, screenRect) }
            }
        }
        encoder.endEncoding()
        if let inspect, syntheticFrame, rendered, !view.framebufferOnly {
            readSyntheticDrawable(drawable.texture, commandBuffer: commandBuffer, inspect: inspect)
        }
        if let onGPUComplete {
            commandBuffer.addCompletedHandler { _ in onGPUComplete() }
        }
        if !hasScene, let onClear {
            // Completely transparent layers can be culled by WindowServer.
            // Their GPU completion is a sufficient fence before parking.
            commandBuffer.addCompletedHandler { buffer in
                guard buffer.status == .completed else { return }
                DispatchQueue.main.async(execute: onClear)
            }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func encodeScene(_ encoder: MTLRenderCommandEncoder, commandBuffer: MTLCommandBuffer,
                             screenRect: CGRect, width: Int, height: Int, topShadowGuard: CGFloat) -> Bool {
        guard hasScene, !templateFrame || (appearance != nil && appearancePipeline != nil),
              let texture, let cvTexture, let vertexBuffer, let indexBuffer, let geometry else { return false }
        var leases = [cvTexture]
        var uniforms = Uniforms(
            origin: SIMD2(Float(screenRect.minX), Float(screenRect.minY)),
            size: SIMD2(Float(screenRect.width), Float(screenRect.height)),
            uvScale: uvScale, uvOffset: uvOffset, shadow: shadowOpacity,
            isTemplate: templateFrame ? 1 : 0,
            hasLiveBody: liveTexture != nil ? 1 : 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)

        // The underlay is fixed to the original window and shadow. Draw it
        // before any scissoring intended for the moving shadow alone.
        if let platePipeline {
            for plate in plates where plate.bounds.intersects(screenRect) {
                let x0 = Float(plate.bounds.minX), x1 = Float(plate.bounds.maxX)
                let y0 = Float(plate.bounds.minY), y1 = Float(plate.bounds.maxY)
                let quad = [SIMD4<Float>(x0, y0, 0, 0), SIMD4<Float>(x1, y0, 1, 0),
                            SIMD4<Float>(x0, y1, 0, 1), SIMD4<Float>(x1, y1, 1, 1)]
                encoder.setRenderPipelineState(platePipeline)
                quad.withUnsafeBytes { bytes in
                    encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 0)
                }
                encoder.setFragmentTexture(plate.image.texture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                if let lease = plate.image.lease { leases.append(lease) }
            }
        }

        let skip = geometry.topClipRows(in: screenRect, guardHeight: topShadowGuard, pixelHeight: height)
        if skip > 0 {
            encoder.setScissorRect(MTLScissorRect(x: 0, y: skip, width: width, height: height - skip))
        }
        if let appearance, let appearancePipeline {
            encoder.setRenderPipelineState(appearancePipeline)
            encoder.setFragmentTexture(appearance.texture, index: 1)
            if let lease = appearance.lease { leases.append(lease) }
        } else if let glass, let glassPipeline, let maskTex = glass.mask?.texture ?? whiteMask {
            let b = glass.background.bounds
            var bounds = SIMD4<Float>(Float(b.minX), Float(b.minY), Float(b.width), Float(b.height))
            encoder.setRenderPipelineState(glassPipeline)
            encoder.setFragmentTexture(glass.lookup.texture, index: 1)
            encoder.setFragmentTexture(glass.background.image.texture, index: 2)
            encoder.setFragmentTexture(maskTex, index: 3)
            encoder.setFragmentBytes(&bounds, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
            if let lease = glass.lookup.lease { leases.append(lease) }
            if let lease = glass.mask?.lease { leases.append(lease) }
            if let lease = glass.background.image.lease { leases.append(lease) }
        } else {
            encoder.setRenderPipelineState(windowPipeline)
        }
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentTexture(liveTexture ?? texture, index: 4)
        if let liveLease { leases.append(liveLease) }
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: indexCount, indexType: .uint16,
                                      indexBuffer: indexBuffer, indexBufferOffset: 0)
        commandBuffer.addCompletedHandler { [leases] _ in
            withExtendedLifetime(leases) {}
        }
        return true
    }

    /// Synchronous 1x preflight of the same encoding path, restricted to
    /// the installer's synthetic scene. Real overlays never wait on the CPU.
    func renderSynthetic(in screenRect: CGRect) -> MTLTexture? {
        guard syntheticFrame, hasScene, let width = Int(exactly: screenRect.width),
              let height = Int(exactly: screenRect.height), width > 0, height > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                            height: height, mipmapped: false)
        desc.storageMode = .shared
        desc.usage = .renderTarget
        guard let target = device.makeTexture(descriptor: desc), let command = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        let color = pass.colorAttachments[0]!
        color.texture = target
        color.loadAction = .clear
        color.clearColor = MTLClearColorMake(0, 0, 0, 0)
        color.storeAction = .store
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        let rendered = encodeScene(encoder, commandBuffer: command, screenRect: screenRect,
                                   width: width, height: height, topShadowGuard: 0)
        encoder.endEncoding()
        guard rendered else { return nil }
        command.commit()
        command.waitUntilCompleted()
        return command.status == .completed ? target : nil
    }

    private func readSyntheticDrawable(_ image: MTLTexture, commandBuffer: MTLCommandBuffer,
                                       inspect: @escaping (MTLBuffer, Int, Int, Int) -> Void) {
        let width = image.width, height = image.height
        let stride = ((width * 4 + 255) / 256) * 256
        let length = stride * height
        guard image.pixelFormat == .bgra8Unorm, !image.isFramebufferOnly,
              let buffer = device.makeBuffer(length: length, options: .storageModeShared),
              let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        blit.copy(from: image, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: stride,
                  destinationBytesPerImage: length)
        blit.endEncoding()
        commandBuffer.addCompletedHandler { result in
            guard result.status == .completed else { return }
            DispatchQueue.main.async { inspect(buffer, width, height, stride) }
        }
    }
}
