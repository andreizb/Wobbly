// Wobbly — Compiz-style wobbly windows for macOS
// Copyright (C) 2026 José Gurruchaga
// SPDX-License-Identifier: GPL-3.0-or-later

import os
import CoreVideo
import Metal
import MetalKit
import WobblyCore

private let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float2 origin;
    float2 size;
    float2 uvScale;
    float2 uvOffset;
    float shadow;
    float4 nativeFrame;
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

// `uv` is relative to the window ([0, 1]² is the window, the rest is the shadow ring).
fragment float4 windowFragment(VOut in [[stage_in]],
                               texture2d<float> texture [[texture(0)]],
                               constant Uniforms &u [[buffer(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 color = texture.sample(s, in.uv * u.uvScale + u.uvOffset);
    bool inShadow = any(in.uv < 0.0) || any(in.uv > 1.0);
    if (!inShadow) {
        // Reveal the original when deformation falls below a few points.
        // This leaves the grip and a stationary window fully live.
        float2 rest = u.nativeFrame.xy + in.uv * u.nativeFrame.zw;
        return color * smoothstep(0.35, 3.0, length(in.globalPoint - rest));
    }
    // Keep the system shadow. Add only the part where the moving edge
    // extends beyond it, without reading the desktop or scanning pixels.
    float2 edge = (in.uv - clamp(in.uv, float2(0.0), float2(1.0))) * u.nativeFrame.zw;
    float2 pos = in.globalPoint - u.nativeFrame.xy;
    float2 nativeEdge = pos - clamp(pos, float2(0), u.nativeFrame.zw);
    float alpha = 0.24 * exp(-length(edge) / 10.0) * smoothstep(0.0, 22.0, length(nativeEdge));
    return float4(0.0, 0.0, 0.0, alpha * u.shadow);
}
"""

private struct Uniforms {
    var origin: SIMD2<Float>
    var size: SIMD2<Float>
    var uvScale: SIMD2<Float>
    var uvOffset: SIMD2<Float>
    var shadow: Float
    var nativeFrame: SIMD4<Float>
}

/// Draws the capture on a deformed mesh. The shadow sits on an outer
/// ring of the mesh, so it deforms along with the window. All overlays (one per screen) share the same scene.
@MainActor
final class MeshRenderer {
    let device: MTLDevice
    var shadowOpacity: Float = 1
    private(set) var hasScene = false
    /// Bounding box of the scene (shadow included), in global CG coordinates.
    private(set) var sceneBounds = CGRect.null

    private var nativeFrame = SIMD4<Float>.zero
    private let queue: MTLCommandQueue
    private let windowPipeline: MTLRenderPipelineState
    private var indexBuffer: MTLBuffer?
    private var indexCount = 0
    private var tiles = (x: 0, y: 0)
    private var textureCache: CVMetalTextureCache?
    private var texture: MTLTexture?
    // Only the lifetime is shared with the GPU completion handler.
    private struct TextureLease: @unchecked Sendable {
        let texture: CVMetalTexture
    }
    private var cvTexture: TextureLease?
    private var uvScale = SIMD2<Float>(repeating: 1)
    private var uvOffset = SIMD2<Float>.zero
    private var vertices: [SIMD4<Float>] = []
    // A slot cannot be overwritten until every display using this frame completes.
    // If the GPU is behind, retain the previous mesh rather than blocking input.
    private final class Slot: @unchecked Sendable {
        let buffer: MTLBuffer
        let readers = OSAllocatedUnfairLock(initialState: 0)
        init(_ buffer: MTLBuffer) { self.buffer = buffer }
    }
    private var slots: [Slot] = []
    private var currentSlot: Slot?
    var onPresented: (@Sendable (CFTimeInterval, CGRect, Float, Bool) -> Void)?
    var modifiersReleased = false
    private var peakWarp: Float = 0
    var presentationScreen: CGRect?
    var trackAllPresentations = false

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue

        do {
            let library = try device.makeLibrary(source: shaderSource, options: nil)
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

    /// Wraps the capture's IOSurface in a texture without copying it.
    func setFrame(_ frame: CapturedFrame) -> Bool {
        guard let textureCache else { return false }
        let pixelBuffer = frame.pixelBuffer
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, textureCache, pixelBuffer, nil, .bgra8Unorm,
            CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer), 0, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) else { return false }
        self.cvTexture = TextureLease(texture: cvTexture)
        self.texture = texture
        let bufferSize = SIMD2(Float(CVPixelBufferGetWidth(pixelBuffer)), Float(CVPixelBufferGetHeight(pixelBuffer)))
        uvScale = SIMD2(Float(frame.windowRect.width), Float(frame.windowRect.height)) / bufferSize
        uvOffset = SIMD2(Float(frame.windowRect.minX), Float(frame.windowRect.minY)) / bufferSize
        return true
    }

    func update(from deformer: WindowDeformer, tilesX: Int, tilesY: Int) -> Bool {
        let bytes = (tilesX + 3) * (tilesY + 3) * MemoryLayout<SIMD4<Float>>.stride
        guard let slot = writableSlot(bytes: bytes) else { return false }
        prepareIndices(tilesX: tilesX + 2, tilesY: tilesY + 2)
        let radius: Float = shadowOpacity > 0 ? 40 : 0
        let outset = (radius, radius, radius, radius)
        nativeFrame = SIMD4(deformer.origin.x, deformer.origin.y, deformer.size.x, deformer.size.y)
        deformer.fillVertices(tilesX: tilesX, tilesY: tilesY, outset: outset, into: &vertices)
        NativeMesh.cover(&vertices, columns: tilesX + 3, origin: deformer.origin, size: deformer.size)
        vertices.withUnsafeBytes { data in
            slot.buffer.contents().copyMemory(from: data.baseAddress!, byteCount: bytes)
        }
        currentSlot = slot

        var minP = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
        var maxP = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
        var squared: Float = 0
        for v in vertices {
            if trackAllPresentations && v.z >= 0 && v.z <= 1 && v.w >= 0 && v.w <= 1 {
                let base = deformer.origin + SIMD2(v.z, v.w) * deformer.size
                squared = max(squared, simd_length_squared(SIMD2(v.x, v.y) - base))
            }
            minP = simd_min(minP, SIMD2(v.x, v.y))
            maxP = simd_max(maxP, SIMD2(v.x, v.y))
        }
        peakWarp = sqrt(squared)
        sceneBounds = CGRect(x: CGFloat(minP.x), y: CGFloat(minP.y), width: CGFloat(maxP.x - minP.x), height: CGFloat(maxP.y - minP.y))
        hasScene = texture != nil
        return hasScene
    }

    private func writableSlot(bytes: Int) -> Slot? {
        if let slot = slots.first(where: { $0.buffer.length >= bytes && $0.readers.withLock { $0 == 0 } }) {
            return slot
        }
        slots.removeAll { $0.buffer.length < bytes }
        guard slots.count < 3,
              let buffer = device.makeBuffer(length: bytes, options: .storageModeShared) else { return nil }
        let slot = Slot(buffer)
        slots.append(slot)
        return slot
    }

    func clearScene() {
        hasScene = false
        sceneBounds = .null
        texture = nil
        cvTexture = nil
        currentSlot = nil
        onPresented = nil
        presentationScreen = nil
        trackAllPresentations = false
    }

    func draw(in view: MTKView, screenRect: CGRect) {
        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        if hasScene, let texture, let slot = currentSlot, let indexBuffer {
            var uniforms = Uniforms(
                origin: SIMD2(Float(screenRect.minX), Float(screenRect.minY)),
                size: SIMD2(Float(screenRect.width), Float(screenRect.height)),
                uvScale: uvScale,
                uvOffset: uvOffset,
                shadow: shadowOpacity, nativeFrame: nativeFrame)
            encoder.setRenderPipelineState(windowPipeline)
            encoder.setVertexBuffer(slot.buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            // The stream may recycle this IOSurface as soon as the CV wrapper is released.
            slot.readers.withLock { $0 += 1 }
            commandBuffer.addCompletedHandler { [cvTexture] _ in
                withExtendedLifetime(cvTexture) {}
                slot.readers.withLock { $0 -= 1 }
            }
            // During a display crossing, a clearing drawable on the old
            // screen must not be counted as the first frame on the new one.
            if let callback = onPresented, presentationScreen == screenRect, sceneBounds.intersects(screenRect) {
                if !trackAllPresentations { onPresented = nil }
                // Bind geometry and modifier state at submission, not callback time.
                drawable.addPresentedHandler { [peakWarp, modifiersReleased] surface in
                    callback(surface.presentedTime, screenRect, peakWarp, modifiersReleased)
                }
            }
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: indexCount, indexType: .uint16, indexBuffer: indexBuffer, indexBufferOffset: 0)
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
