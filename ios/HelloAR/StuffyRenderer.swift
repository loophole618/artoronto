// Draws a skinned Gaussian-splat body: the GPU bends every splat to its bones, a background sort keeps them back to front.
import Foundation
import Metal
import simd

/// A .stuffy file: "STF1", JSON length, JSON (StuffyMeta), splat count, then 40 bytes per splat (Rest, in the shader below).
/// The splats are in random order, so the first N are an even sample of the whole body.
struct StuffyFile {
    let meta: StuffyMeta
    let count: Int
    let splats: Data

    enum LoadError: Error { case notStuffy }

    init(url: URL) throws {
        let d = try Data(contentsOf: url)
        func u32(_ o: Int) throws -> Int {
            guard d.count >= o + 4 else { throw LoadError.notStuffy }
            return Int(d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) })
        }
        guard d.count > 12, d.prefix(4) == Data("STF1".utf8) else { throw LoadError.notStuffy }
        let j = try u32(4)
        guard d.count >= 12 + j else { throw LoadError.notStuffy }
        meta = try JSONDecoder().decode(StuffyMeta.self, from: d.subdata(in: 8..<(8 + j)))
        count = try u32(8 + j)
        let bytes = count * StuffyRenderer.stride
        guard count > 0, d.count >= 12 + j + bytes else { throw LoadError.notStuffy }
        splats = d.subdata(in: (12 + j)..<(12 + j + bytes))
    }
}

final class StuffyRenderer {
    static let stride = 40

    private struct View {
        var view: simd_float4x4
        var projection: simd_float4x4
        var size: SIMD2<Float>
        var linear: UInt32
        var pad: UInt32 = 0
        var tint: SIMD4<Float>
    }

    let count: Int
    private let device: MTLDevice
    private let library: MTLLibrary
    private let skin: MTLComputePipelineState
    private let rest: MTLBuffer
    private let posed: MTLBuffer
    private let orders: [MTLBuffer]
    private var pipes: [UInt: MTLRenderPipelineState] = [:]
    private let sortQueue = DispatchQueue(label: "stuffy.sort", qos: .userInteractive)
    private let lock = NSLock()
    private var current = 0
    private var sorting = false
    private var lastSort: Double = 0
    private let keys: UnsafeMutablePointer<UInt16>

    var sortMs: Double { lock.lock(); defer { lock.unlock() }; return lastSort }

    init?(device: MTLDevice, splats: Data, count: Int) {
        let bytes = count * Self.stride
        guard let lib = try? device.makeLibrary(source: Self.shader, options: nil),
              let f = lib.makeFunction(name: "stuffySkin"),
              let pipe = try? device.makeComputePipelineState(function: f),
              let r = device.makeBuffer(length: bytes, options: .storageModeShared),
              let p = device.makeBuffer(length: bytes, options: .storageModeShared) else { return nil }
        splats.withUnsafeBytes { r.contents().copyMemory(from: $0.baseAddress!, byteCount: bytes) }
        var o: [MTLBuffer] = []
        for _ in 0..<4 {
            guard let b = device.makeBuffer(length: count * 4, options: .storageModeShared) else { return nil }
            let q = b.contents().bindMemory(to: UInt32.self, capacity: count)
            for i in 0..<count { q[i] = UInt32(i) }
            o.append(b)
        }
        self.device = device
        self.count = count
        library = lib
        skin = pipe
        rest = r
        posed = p
        orders = o
        keys = UnsafeMutablePointer<UInt16>.allocate(capacity: count)
    }

    deinit { keys.deallocate() }

    /// Does this picture format store linear light (so the GPU blends in linear)?
    static func isLinear(_ f: MTLPixelFormat) -> Bool {
        switch f {
        case .bgra8Unorm_srgb, .rgba8Unorm_srgb, .bgra10_xr_srgb, .bgr10_xr_srgb, .rgba16Float, .rg11b10Float: return true
        default: return false
        }
    }

    private func pipeline(_ format: MTLPixelFormat) -> MTLRenderPipelineState? {
        if let p = pipes[format.rawValue] { return p }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "stuffyVertex")
        d.fragmentFunction = library.makeFunction(name: "stuffyFragment")
        let c = d.colorAttachments[0]!
        c.pixelFormat = format
        c.isBlendingEnabled = true
        c.sourceRGBBlendFactor = .one
        c.sourceAlphaBlendFactor = .one
        c.destinationRGBBlendFactor = .oneMinusSourceAlpha
        c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let p = try? device.makeRenderPipelineState(descriptor: d)
        pipes[format.rawValue] = p
        return p
    }

    func bend(_ bones: [simd_float4x4], into buffer: MTLCommandBuffer) {
        let bytes = bones.count * MemoryLayout<simd_float4x4>.stride
        guard let b = device.makeBuffer(bytes: bones, length: bytes, options: .storageModeShared),
              let e = buffer.makeComputeCommandEncoder() else { return }
        e.setComputePipelineState(skin)
        e.setBuffer(rest, offset: 0, index: 0)
        e.setBuffer(posed, offset: 0, index: 1)
        e.setBuffer(b, offset: 0, index: 2)
        e.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: min(skin.maxTotalThreadsPerThreadgroup, 256), height: 1, depth: 1))
        e.endEncoding()
    }

    /// Draws over what is in `target`, or on an empty picture when `clear` is set. Colours come out premultiplied.
    func draw(into target: MTLTexture, buffer: MTLCommandBuffer, view: simd_float4x4, projection: simd_float4x4,
              tint: SIMD3<Float>, clear: Bool) {
        guard let pipe = pipeline(target.pixelFormat) else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = clear ? .clear : .load
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let e = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = View(view: view, projection: projection, size: SIMD2<Float>(Float(target.width), Float(target.height)),
                     linear: Self.isLinear(target.pixelFormat) ? 1 : 0, tint: SIMD4<Float>(tint, 1))
        lock.lock()
        let order = orders[current]
        lock.unlock()
        e.setRenderPipelineState(pipe)
        e.setVertexBuffer(posed, offset: 0, index: 0)
        e.setVertexBuffer(order, offset: 0, index: 1)
        e.setVertexBytes(&u, length: MemoryLayout<View>.stride, index: 2)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
        e.endEncoding()
    }

    /// Sort for this camera once the GPU has finished the frame. One sort at a time; the picture uses the newest finished one.
    func sortAfter(_ buffer: MTLCommandBuffer, view: simd_float4x4) {
        buffer.addCompletedHandler { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            let busy = self.sorting
            self.sorting = true
            self.lock.unlock()
            if !busy { self.sortQueue.async { self.sort(view: view) } }
        }
    }

    /// Farthest first, by counting sort on 16-bit depth.
    func sort(view: simd_float4x4) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let words = posed.contents().bindMemory(to: Float.self, capacity: count * 10)
        // distance in front of the camera: minus the z of view * p
        let a = -view.columns.0.z, b = -view.columns.1.z, c = -view.columns.2.z
        var lo = Float.greatestFiniteMagnitude, hi = -Float.greatestFiniteMagnitude
        var s = 0
        while s < count {
            let d = a * words[s * 10] + b * words[s * 10 + 1] + c * words[s * 10 + 2]
            if d < lo { lo = d }
            if d > hi { hi = d }
            s += 7
        }
        let pad = max((hi - lo) * 0.02, 1e-4)
        hi += pad
        lo -= pad
        let scale: Float = 65535 / (hi - lo)
        lock.lock()
        let next = (current + 1) % orders.count
        lock.unlock()
        let out = orders[next].contents().bindMemory(to: UInt32.self, capacity: count)
        let key = keys
        var counts = [Int32](repeating: 0, count: 65537)
        counts.withUnsafeMutableBufferPointer { n in
            for i in 0..<count {
                let d = a * words[i * 10] + b * words[i * 10 + 1] + c * words[i * 10 + 2]
                let f = (hi - d) * scale
                let k: UInt16 = f > 0 ? (f < 65535 ? UInt16(f) : 65535) : 0   // a NaN falls to 0
                key[i] = k
                n[Int(k) + 1] += 1
            }
            for k in 1..<65537 { n[k] += n[k - 1] }
            for i in 0..<count {
                let k = Int(key[i])
                out[Int(n[k])] = UInt32(i)
                n[k] += 1
            }
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        lock.lock()
        current = next
        lastSort = ms
        sorting = false
        lock.unlock()
    }

    static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    // cov: xx xy xz yy yz zz, in square millimetres
    struct Rest { packed_float3 p; uchar4 colour; half cov[6]; ushort pad[2]; uchar4 bone; uchar4 weight; };
    struct Posed { packed_float3 p; uchar4 colour; float cov[6]; };
    struct View { float4x4 view; float4x4 projection; float2 size; uint linear; uint pad; float4 tint; };
    struct Out { float4 position [[position]]; float2 uv; float4 colour; };

    kernel void stuffySkin(device const Rest *rest [[buffer(0)]], device Posed *out [[buffer(1)]],
                           device const float4x4 *bones [[buffer(2)]], uint i [[thread_position_in_grid]]) {
        Rest r = rest[i];
        float4 w = float4(r.weight) / 255.0;
        float4x4 m = bones[r.bone.x] * w.x + bones[r.bone.y] * w.y + bones[r.bone.z] * w.z + bones[r.bone.w] * w.w;
        float3x3 a = float3x3(m[0].xyz, m[1].xyz, m[2].xyz);
        float3x3 s = float3x3(float3(r.cov[0], r.cov[1], r.cov[2]), float3(r.cov[1], r.cov[3], r.cov[4]), float3(r.cov[2], r.cov[4], r.cov[5]));
        float3x3 c = a * s * transpose(a);
        Posed o;
        o.p = packed_float3((m * float4(float3(r.p), 1)).xyz);
        o.colour = r.colour;
        o.cov[0] = c[0][0]; o.cov[1] = c[1][0]; o.cov[2] = c[2][0]; o.cov[3] = c[1][1]; o.cov[4] = c[2][1]; o.cov[5] = c[2][2];
        out[i] = o;
    }

    vertex Out stuffyVertex(uint v [[vertex_id]], uint n [[instance_id]], device const Posed *splats [[buffer(0)]],
                            device const uint *order [[buffer(1)]], constant View &u [[buffer(2)]]) {
        Posed s = splats[order[n]];
        Out o;
        o.position = float4(2, 2, 2, 1); o.uv = float2(0); o.colour = float4(0);
        float3 c = (u.view * float4(float3(s.p), 1)).xyz;
        if (c.z > -0.05) return o;
        float4 clip = u.projection * float4(c, 1);
        float3x3 V = float3x3(u.view[0].xyz, u.view[1].xyz, u.view[2].xyz);
        float3x3 S = float3x3(float3(s.cov[0], s.cov[1], s.cov[2]), float3(s.cov[1], s.cov[3], s.cov[4]), float3(s.cov[2], s.cov[4], s.cov[5])) * 1e-6;
        float3x3 C = V * S * transpose(V);
        float2 f = float2(u.projection[0][0], u.projection[1][1]) * u.size * 0.5;   // pixels per unit at depth 1
        float iz = -1.0 / c.z;
        float3 jx = float3(f.x * iz, 0, f.x * c.x * iz * iz), jy = float3(0, f.y * iz, f.y * c.y * iz * iz);
        float3 cx = C * jx, cy = C * jy;
        float a = dot(jx, cx) + 0.15, b = dot(jx, cy), d = dot(jy, cy) + 0.15;
        float mid = 0.5 * (a + d), rad = length(float2(0.5 * (a - d), b));
        float l1 = mid + rad, l2 = max(mid - rad, 0.1);
        float2 e = abs(b) > 1e-6 ? normalize(float2(b, l1 - a)) : (a >= d ? float2(1, 0) : float2(0, 1));
        float2 corner = float2((v & 1) ? 1.0 : -1.0, (v & 2) ? 1.0 : -1.0) * 2.83;
        float2 px = e * (corner.x * min(sqrt(l1), 400.0)) + float2(-e.y, e.x) * (corner.y * min(sqrt(l2), 400.0));
        o.position = float4(clip.xy + px * 2.0 / u.size * clip.w, 0.5 * clip.w, clip.w);
        o.uv = corner;
        float4 k = float4(s.colour) / 255.0;
        float3 lin = select(pow((k.rgb + 0.055) / 1.055, float3(2.4)), k.rgb / 12.92, k.rgb <= 0.04045) * u.tint.rgb;
        float3 enc = select(1.055 * pow(lin, float3(1.0 / 2.4)) - 0.055, lin * 12.92, lin <= 0.0031308);
        o.colour = float4(u.linear ? lin : enc, k.a);
        return o;
    }

    fragment float4 stuffyFragment(Out in [[stage_in]]) {
        float r = dot(in.uv, in.uv);
        if (r > 8.0) discard_fragment();
        float a = in.colour.a * exp(-0.5 * r);
        return float4(in.colour.rgb * a, a);
    }
    """
}
