// Runs the app's own StuffyRig and StuffyRenderer on a Mac (CI), with a made-up plush of coloured blobs, no phone needed:
//   1. every bone matrix must match fixture.json (recorded from the browser version of the same sums)
//   2. the splats are bent, sorted and drawn by the app's shaders, and the picture is saved to look at
// swiftc -O ios/HelloAR/StuffyRig.swift ios/HelloAR/StuffyRenderer.swift tools/stuffy_check/main.swift -o check && ./check tools/stuffy_check/fixture.json out.png
import Foundation
import CoreGraphics
import ImageIO
import Metal
import simd

struct Fixture: Decodable {
    struct Frame: Decodable { let joints: [String: [Float]]; let head: [Float]; let out: [[Float]]? }
    let meta: StuffyMeta
    let dt: Float
    let frames: [Frame]
}

let args = CommandLine.arguments
let fx = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
guard let rig = StuffyRig(fx.meta) else { print("FAIL: the rig didn't accept the skeleton"); exit(1) }

// 1. numbers
var worst: [String: Float] = [:]
var shots: [[simd_float4x4]] = []
for (i, f) in fx.frames.enumerated() {
    let J = f.joints.mapValues { SIMD3<Float>($0[0], $0[1], $0[2]) }
    let h = f.head
    let head = simd_float3x3(SIMD3(h[0], h[1], h[2]), SIMD3(h[3], h[4], h[5]), SIMD3(h[6], h[7], h[8]))
    guard rig.update(J, head: head, dt: fx.dt) else { print("FAIL: frame \(i) refused"); exit(1) }
    guard let want = f.out else { continue }
    for (b, m) in want.enumerated() {
        let got = rig.out[b], bone = fx.meta.bones[b]
        let w = simd_float4x4(SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                              SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15]))
        // compared where it matters: how far a point near the bone lands from where it should, in millimetres
        for o in [SIMD3<Float>(0, 0, 0), SIMD3<Float>(0.02, 0, 0), SIMD3<Float>(0, 0.02, 0), SIMD3<Float>(0, 0, 0.02)] {
            let p = SIMD4<Float>(bone.head[0] + o.x, bone.head[1] + o.y, bone.head[2] + o.z, 1)
            let d = simd_distance(got * p, w * p) * 1000
            let kind = bone.name.hasPrefix("yarn") ? (i < 40 ? "yarn, first 40 frames" : "") : (bone.name.hasPrefix("ear") ? "ears" : "body")
            if kind.isEmpty { continue }
            worst[kind] = max(worst[kind] ?? 0, d)
        }
    }
    // the yarn, whenever: each piece as long as it should be
    func joint(_ m: simd_float4x4, _ b: Int) -> SIMD3<Float> {
        let h = fx.meta.bones[b].head, p = m * SIMD4<Float>(h[0], h[1], h[2], 1)
        return SIMD3(p.x, p.y, p.z)
    }
    let yarn = fx.meta.bones.indices.filter { fx.meta.bones[$0].name.hasPrefix("yarn") }
    for (a, b) in zip(yarn, yarn.dropFirst()) {
        func matrix(_ k: Int) -> simd_float4x4 {
            let m = want[k]
            return simd_float4x4(SIMD4(m[0], m[1], m[2], m[3]), SIMD4(m[4], m[5], m[6], m[7]),
                                 SIMD4(m[8], m[9], m[10], m[11]), SIMD4(m[12], m[13], m[14], m[15]))
        }
        let got = simd_distance(joint(rig.out[a], a), joint(rig.out[b], b)), should = simd_distance(joint(matrix(a), a), joint(matrix(b), b))
        worst["yarn length"] = max(worst["yarn length"] ?? 0, abs(got - should) * 1000)
    }
    shots.append(rig.out)
}
print("worst difference, mm:", worst)
// The yarn's swing is chaotic: moving the joints by 0.0001 mm moves it by up to 100 mm two seconds later (measured in the browser version),
// while the ears stay within 0.6 mm. So the yarn's place is only compared at the start, and after that its length.
let ok = (worst["body"] ?? 99) < 0.1 && (worst["ears"] ?? 99) < 2 && (worst["yarn, first 40 frames"] ?? 99) < 0.5 && (worst["yarn length"] ?? 99) < 10
print(ok ? "NUMBERS OK" : "NUMBERS WRONG")

// 2. picture: blobs along the bones, random order, coloured by bone
var bytes = Data()
var count = 0
var rng = SystemRandomNumberGenerator()
func rand() -> Float { Float.random(in: -1...1, using: &rng) }
let heads = fx.meta.bones.map { SIMD3<Float>($0.head[0], $0.head[1], $0.head[2]) }
var radius = [Float](repeating: 0.006, count: heads.count)
for (i, b) in fx.meta.bones.enumerated() {
    radius[i] = ["hips": 0.036, "belly": 0.034, "chest": 0.025, "head": 0.03, "tail": 0.012][b.name] ?? (b.name.hasPrefix("leg") ? 0.012 : b.name.hasPrefix("yarn") ? 0.0015 : 0.007)
}
for _ in 0..<120_000 {
    let b = Int.random(in: 0..<heads.count, using: &rng)
    var d = SIMD3<Float>(rand(), rand(), rand())
    d = simd_length(d) > 1e-3 ? simd_normalize(d) : SIMD3(0, 1, 0)
    var p = heads[b] + d * radius[b]
    if fx.meta.bones[b].name == "head" { p.y += 0.03; p.z += 0.005 }
    let hue = Float(b) * 2.4
    let shade = 0.6 + 0.4 * max(0, d.y)
    func c(_ o: Float) -> UInt8 { UInt8((0.55 + 0.4 * cos(hue + o)) * shade * 255) }
    let pos = [p.x, p.y, p.z]
    pos.withUnsafeBytes { bytes.append(contentsOf: $0) }
    bytes.append(contentsOf: [c(0), c(2.1), c(4.2), 240])
    // a flat disc facing out: covariance = s² (I - 0.97 d dᵀ), mm²
    let s: Float = 0.45
    func cov(_ a: Int, _ e: Int) -> Float16 { Float16(s * s * ((a == e ? 1 : 0) - 0.97 * d[a] * d[e])) }
    let cv = [cov(0, 0), cov(0, 1), cov(0, 2), cov(1, 1), cov(1, 2), cov(2, 2)]
    cv.withUnsafeBytes { bytes.append(contentsOf: $0) }
    bytes.append(contentsOf: [0, 0, 0, 0, UInt8(b), 0, 0, 0, 255, 0, 0, 0])
    count += 1
}
guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
    print("no GPU on this machine, so no picture"); exit(ok ? 0 : 1)
}
print("GPU:", device.name)
guard let r = StuffyRenderer(device: device, splats: bytes, count: count) else { print("FAIL: the renderer didn't start"); exit(1) }

func look(from eye: SIMD3<Float>, at target: SIMD3<Float>) -> simd_float4x4 {
    let z = simd_normalize(eye - target), x = simd_normalize(simd_cross(SIMD3(0, 1, 0), z)), y = simd_cross(z, x)
    return simd_float4x4(SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(eye, 1)).inverse
}
let w = 400, h = 600, f: Float = 1 / tan(0.4 / 2 * 1.35)
let proj = simd_float4x4(SIMD4(f * Float(h) / Float(w), 0, 0, 0), SIMD4(0, f, 0, 0), SIMD4(0, 0, -1.0005, -1), SIMD4(0, 0, -0.1, 0))
var sheet = [UInt8](repeating: 0, count: w * shots.count * h * 4)
for (n, bones) in shots.enumerated() {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb, width: w, height: h, mipmapped: false)
    d.usage = [.renderTarget]
    d.storageMode = .shared
    let tex = device.makeTexture(descriptor: d)!
    let hips = bones[0] * SIMD4<Float>(heads[0], 1)
    let target = SIMD3<Float>(hips.x, 0.75, hips.z)
    let view = look(from: target + SIMD3(1.6, 0.5, 4.2), at: target)
    for pass in 0..<2 {      // bend and sort first, then draw in the right order
        let cb = queue.makeCommandBuffer()!
        r.bend(bones, into: cb)
        if pass == 1 { r.draw(into: tex, buffer: cb, view: view, projection: proj, tint: SIMD3(1, 1, 1), clear: true) }
        cb.commit()
        cb.waitUntilCompleted()
        if let e = cb.error { print("FAIL: GPU error", e); exit(1) }
        if pass == 0 { r.sort(view: view) }
    }
    var px = [UInt8](repeating: 0, count: w * h * 4)
    tex.getBytes(&px, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    for y in 0..<h { for x in 0..<(w * 4) { sheet[y * w * shots.count * 4 + n * w * 4 + x] = px[y * w * 4 + x] } }
}
print("sort ms:", r.sortMs, "for", count, "splats")
let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
let image = CGImage(width: w * shots.count, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * shots.count * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info, provider: CGDataProvider(data: Data(sheet) as CFData)!,
                    decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(dest, image, nil)
print(CGImageDestinationFinalize(dest) ? "saved \(args[2])" : "FAIL: couldn't save the picture")
exit(ok ? 0 : 1)
