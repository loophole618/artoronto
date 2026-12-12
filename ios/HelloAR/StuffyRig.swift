// A scanned stuffy worn by a person: body joints in, one stretch-and-turn matrix per bone out. Ears and yarn are limp and simulated.
// tools/stuffy_check proves it against recorded numbers.
import Foundation
import simd

private func v3(_ a: [Float]) -> SIMD3<Float> { SIMD3(a[0], a[1], a[2]) }

struct StuffyMeta: Decodable {
    struct Bone: Decodable { let name: String; let head: [Float] }
    struct Chain: Decodable { let name: String; let parent: String; let radius: Float; let joints: [[Float]] }
    struct Ball: Decodable {
        let centre: SIMD3<Float>
        let radius: Float
        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            centre = v3(try c.decode([Float].self))
            radius = try c.decode(Float.self)
        }
    }
    let name: String
    let bones: [Bone]
    let chains: [Chain]
    let balls: [String: [Ball]]
    /// How far each sole is below the paw's last joint when it stands.
    let soles: [String: Float]?
}

final class StuffyRig {
    typealias V = SIMD3<Float>
    typealias M = simd_float3x3

    // Sized from two photos of the same person as creeper and as stuffy (2026-12-12): ARKit's torso is a third of the person's
    // height. The head ends 2 to 3% above theirs, the legs keep their natural length, the floor is `ground` torsos below the toe joint.
    static let roomy: Float = 0.957, neckDrop: Float = 0.0115, footTilt: Float = 0.3, ground: Float = 0.049
    static let knee: Float = 0.6, calf: Float = 1.25
    static let hand: Float = 0.55, gravity: Float = 4.9, thighs: Float = 0.5

    private struct Part {
        var r: M
        var a: M
        var t: V
        var h: V
    }
    private struct Chain {
        let name: String
        let parent: String
        let radius: Float
        let r: [V]
        let first: Int
        let len: [Float]
        let total: Float
        let sole: Float
        var x: [V]
        var v: [V]
    }
    private struct Ball {
        let part: String
        let c: V
        let r: Float
        var w: V
    }

    let boneCount: Int
    private(set) var out: [simd_float4x4]
    private var index: [String: Int] = [:]
    private var heads: [V] = []
    private var chains: [String: Chain] = [:]
    private var balls: [Ball] = []
    private var parts: [String: Part] = [:]
    private var g: Float = 0
    private var torso: Float = 0.5
    private var fresh = true

    init?(_ meta: StuffyMeta) {
        boneCount = meta.bones.count
        out = Array(repeating: matrix_identity_float4x4, count: meta.bones.count)
        for (i, b) in meta.bones.enumerated() { index[b.name] = i; heads.append(v3(b.head)) }
        for c in meta.chains {
            let r = c.joints.map(v3)
            guard let first = index[c.name + "1"] else { return nil }
            var len: [Float] = []
            for k in 1..<r.count { len.append(simd_distance(r[k], r[k - 1])) }
            chains[c.name] = Chain(name: c.name, parent: c.parent, radius: c.radius, r: r, first: first, len: len,
                                   total: len.reduce(0, +), sole: meta.soles?[c.name] ?? 0.0035, x: r, v: Array(repeating: V(0, 0, 0), count: r.count))
        }
        for bone in meta.bones {   // in bone order: a dictionary's own order changes from run to run
            for b in meta.balls[bone.name] ?? [] { balls.append(Ball(part: bone.name, c: b.centre, r: b.radius, w: b.centre)) }
        }
        for n in ["hips", "belly", "chest", "head", "tail"] where index[n] == nil { return nil }
        for n in ["armL", "armR", "legL", "legR", "earL", "earR", "yarn"] where chains[n] == nil { return nil }
        for n in ["armL", "armR"] where chains[n]!.r.count != 6 { return nil }
        for n in ["legL", "legR"] where chains[n]!.r.count != 5 { return nil }
    }

    func reset() { fresh = true; g = 0 }

    // MARK: small sums

    private static func one(_ v: V) -> V { simd_length_squared(v) > 1e-10 ? simd_normalize(v) : V(0, 1, 0) }
    private static func mix(_ a: V, _ b: V, _ t: Float) -> V { a + (b - a) * t }

    private static func basis(_ y: V, _ hint: V) -> M {
        let up = one(y)
        var x = hint - up * simd_dot(hint, up)
        if simd_length(x) < 1e-4 {
            x = abs(up.x) < 0.9 ? V(1, 0, 0) : V(0, 0, 1)
            x -= up * simd_dot(x, up)
        }
        x = simd_normalize(x)
        return M(x, up, simd_cross(x, up))
    }

    private static func hint(_ dir: V, _ facing: V, _ across: V) -> V {
        let h = simd_cross(facing, one(dir))
        let w = min(simd_length(h) / 0.5, 1)
        return h * w + one(across) * (1 - w)
    }

    private static func turn(from a: V, to b: V) -> M {
        let r = simd_dot(a, b) + 1
        if r < 1e-6 {
            let axis = abs(a.x) > abs(a.z) ? V(-a.y, a.x, 0) : V(0, -a.z, a.y)
            return M(simd_quatf(angle: Float.pi, axis: one(axis)))
        }
        let c = simd_cross(a, b)
        return M(simd_normalize(simd_quatf(ix: c.x, iy: c.y, iz: c.z, r: r)))
    }

    private func set(_ i: Int, _ a: M, _ t: V, _ h: V) {
        let p = t - a * h
        out[i] = simd_float4x4(SIMD4<Float>(a.columns.0, 0), SIMD4<Float>(a.columns.1, 0),
                               SIMD4<Float>(a.columns.2, 0), SIMD4<Float>(p, 1))
    }

    private func lump(_ n: String, _ r: M, _ t: V) {
        let i = index[n]!
        let a = r * g
        parts[n] = Part(r: r, a: a, t: t, h: heads[i])
        set(i, a, t, heads[i])
    }

    private func at(_ n: String, _ rest: V) -> V {
        let p = parts[n]!
        return p.a * (rest - p.h) + p.t
    }

    private func head(_ n: String) -> V { heads[index[n]!] }

    // MARK: the fit

    /// The joints are ARKit's body-tracking names in metres, y up. The stuffy keeps its own proportions, like a mascot suit.
    @discardableResult
    func update(_ joints: [String: V], head headR: M, dt: Float) -> Bool {
        guard let hips = joints["hips_joint"], let neck = joints["neck_1_joint"],
              let lArm = joints["left_arm_joint"], let rArm = joints["right_arm_joint"],
              let lHip = joints["left_upLeg_joint"], let rHip = joints["right_upLeg_joint"] else { return false }
        var limbs: [[V]] = []
        for side in ["left", "right"] {
            let names = ["arm", "forearm", "hand", "leg", "foot", "toes"]
            let k = names.compactMap { joints["\(side)_\($0)_joint"] }
            guard k.count == 6 else { return false }
            limbs.append(k)
        }

        let up = Self.one(neck - hips)
        let across = lArm - rArm
        let facing = Self.one(simd_cross(across, up))
        torso = simd_distance(neck, hips)
        let want = Self.roomy * torso / (head("head").y - head("belly").y)
        g = g > 0 ? g + (want - g) * (1 - exp(-dt * 2.5)) : want

        // chest along the person's spine; the hips lean half-way towards their thighs, because the stuffing is thick
        let rc = Self.basis(up, across)
        let knees = Self.mix(limbs[0][3], limbs[1][3], 0.5)
        let low = Self.one(Self.mix(up, Self.one(hips - knees), Self.thighs))
        let rh = Self.basis(low, lHip - rHip)
        let rb = M(simd_slerp(simd_quatf(rc), simd_quatf(rh), 0.35))
        let n: V = neck - up * (Self.neckDrop * g)
        let c: V = n + rc * (head("chest") - head("head")) * g
        let b: V = c + rc * (head("belly") - head("chest")) * g
        let h: V = b + rb * (head("hips") - head("belly")) * g
        lump("head", headR, n)
        lump("chest", rc, c)
        lump("belly", rb, b)
        lump("hips", rh, h)
        set(index["tail"]!, parts["hips"]!.a, at("hips", head("tail")), head("tail"))

        for (side, k) in zip(["L", "R"], limbs) {
            arm(chains["arm" + side]!, k[0], k[1], k[2], facing, across)
            leg(chains["leg" + side]!, k[3], k[4], k[5], facing, across)
        }
        for i in balls.indices { balls[i].w = at(balls[i].part, balls[i].c) }
        for name in ["earL", "earR", "yarn"] { hang(name, dt) }
        fresh = false
        return true
    }

    /// One solid stretch of limb from a to b whose rest is ra to rb; `along` stretches it lengthwise.
    @discardableResult
    private func limb(_ i: Int, _ ra: V, _ rb: V, _ a: V, _ b: V, _ along: Float, _ facing: V, _ across: V, wide: Float = 1) -> M {
        let rd = rb - ra
        let d = b - a
        let rest = Self.basis(rd, Self.hint(rd, V(0, 0, 1), V(1, 0, 0)))
        let live = Self.basis(d, Self.hint(d, facing, across))
        let m = live * M(diagonal: V(g * wide, g * along, g * wide)) * rest.transpose
        set(i, m, a, ra)
        return m
    }

    private func arm(_ c: Chain, _ sh: V, _ el: V, _ wr: V, _ facing: V, _ across: V) {
        let tip = wr + (wr - el) * Self.hand
        let line = [at("chest", c.r[0]), sh, el, wr, tip]
        var seg: [Float] = []
        for k in 1..<line.count { seg.append(simd_distance(line[k], line[k - 1])) }
        let length = seg.reduce(0, +)
        var p: [V] = []
        var run: Float = 0
        for k in c.r.indices {
            var s = run / c.total * length
            var j = 0
            while j < seg.count - 1 && s > seg[j] { s -= seg[j]; j += 1 }
            p.append(Self.mix(line[j], line[j + 1], min(s / max(seg[j], 1e-5), 1)))
            if k < c.len.count { run += c.len[k] }
        }
        for k in 0..<3 {
            limb(c.first + k, c.r[k], c.r[k + 1], p[k], p[k + 1], simd_distance(p[k], p[k + 1]) / (c.len[k] * g), facing, across)
        }
        let a = limb(c.first + 3, c.r[3], c.r[5], p[3], tip, length / (c.total * g), facing, across)   // the paw is one piece
        set(c.first + 4, a, a * (c.r[4] - c.r[3]) + p[3], c.r[4])
    }

    private func leg(_ c: Chain, _ kn: V, _ an: V, _ to: V, _ facing: V, _ across: V) {
        let dn = Self.one(an - kn)
        let flat = to - an
        let fw = Self.one(flat - dn * simd_dot(flat, dn))
        let axis = Self.one(dn * (1 - Self.footTilt * Self.footTilt).squareRoot() + fw * Self.footTilt)
        let rest = simd_distance(c.r[4], c.r[1])
        let mid = Self.mix(to, an, 0.05)
        let toe = mid + dn * (simd_dot(to - mid, dn) + Self.ground * torso - c.sole * g)   // its sole on the floor under theirs
        // its legs start wider apart than a person's: lean the tops towards their knees
        let hip = at("hips", c.r[0])
        var lean = (kn - hip) * Self.knee
        if simd_length(lean) > 0.022 * g { lean *= 0.022 * g / simd_length(lean) }
        let root = hip + lean
        let full = (c.len[0] + rest) * g
        let short = min(1, max(0.45, simd_distance(root, toe) / full))   // a leg with no room squashes
        let top = toe - axis * (rest * g * short)
        limb(c.first, c.r[0], c.r[1], root, top, simd_distance(root, top) / (c.len[0] * g), facing, across, wide: Self.calf)
        let a = limb(c.first + 1, c.r[1], c.r[4], top, toe, short, facing, across)
        for k in [2, 3] { set(c.first + k, a, a * (c.r[k] - c.r[1]) + top, c.r[k]) }
    }

    private static func pull(_ x: inout [V], _ a: Int, _ b: Int, _ lo: Float, _ hi: Float, _ share: Float) {
        let d = x[b] - x[a]
        let l = max(simd_length(d), 1e-6)
        let w = l < lo ? lo : (l > hi ? hi : 0)
        guard w > 0 else { return }
        let move = d * ((l - w) / l)
        x[a] += move * share
        x[b] += move * (share - 1)
    }

    private func hang(_ name: String, _ dt: Float) {
        var c = chains[name]!
        let n = c.r.count
        let root = at(c.parent, c.r[0])
        let yarn = name == "yarn"
        let lim: Float = yarn ? 0.5 : 0.75
        let thick: Float = yarn ? 0.0065 : c.radius * 1.3
        if fresh || simd_distance(c.x[0], root) > 0.6 {
            for k in 0..<n { c.x[k] = at(c.parent, c.r[k]); c.v[k] = V(0, 0, 0) }
        }
        let sub = 4
        let h = dt / Float(sub)
        let from = c.x[0]
        if h > 1e-5 {
            let rate: Float = yarn ? 3 : 1.4
            let drag = exp(-rate * h)
            for z in 1...sub {
                let old = c.x
                for k in 1..<n {
                    c.v[k].y -= Self.gravity * h
                    c.v[k] *= drag
                    c.x[k] += c.v[k] * h
                }
                c.x[0] = Self.mix(from, root, Float(z) / Float(sub))
                for _ in 0..<6 {
                    for k in 1..<n { Self.pull(&c.x, k - 1, k, c.len[k - 1] * g, c.len[k - 1] * g, k == 1 ? 0 : 0.5) }
                    for k in 2..<n { Self.pull(&c.x, k - 2, k, lim * c.len[k - 1] * g, 99, k == 2 ? 0 : 0.5) }
                    for k in (yarn ? 1 : 2)..<n {
                        for b in balls {
                            let r = (b.r + thick) * g
                            let d = c.x[k] - b.w
                            let l = simd_length(d)
                            if l < r && l > 1e-6 { c.x[k] += d * ((r - l) / l) }
                        }
                    }
                }
                for k in 1..<n {
                    var v = (c.x[k] - old[k]) / h
                    let l = simd_length(v)
                    if l > 8 { v *= 8 / l }
                    c.v[k] = v
                }
            }
        }
        var r = parts[c.parent]!.r
        for k in 0..<(n - 1) {
            let was = Self.one(r * (c.r[k + 1] - c.r[k]))
            let now = Self.one(c.x[k + 1] - c.x[k])
            r = Self.turn(from: was, to: now) * r
            set(c.first + k, r * g, c.x[k], c.r[k])
        }
        chains[name] = c
    }
}
