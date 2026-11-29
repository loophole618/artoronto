// CITY FIT, step 3 (David, 2026-11-29): Skyewriter's Downtown building stacked from its block skins,
// as many bays as the site's frontage takes and as many storeys as its height limit allows, instead of
// one baked fourplex.
//
// The studio makes and serves the pieces; nothing here decides a layout itself:
//   /fit/skins/skins.json + DT_*.usdz   the 3 MOD (+ uncut basement) and 9 PORCH skins, each in its own
//                                       block frame (tools/skins_to_usdz.py)
//   /fit/skins/layouts.json             every bays x storeys x foundation layout, placed by Skyewriter's
//                                       own Skyhook.Core (DowntownLayout.Build + BlockPlacement.ForBox,
//                                       tools/layouts)
// Both are kept in Documents/skins, so the stack works on the street once fetched at home.
//
// Frames. A layout is in Revit's frame (x east, y north, z up, metres; the building's top-left corner at
// the origin, the street porch on +y) and a block goes to  origin + Rz(rotation) p. The skins are Y up
// ((x, y, z) Revit = (x, z, -y) here), so a skin entity sits at (ox, oz, -oy) turned by the same angle
// about +Y. tools/skins_check.py checks this exact transform against Skyewriter's own fourplex (3 mm).
import Foundation
import RealityKit
import simd

struct SkinManifest: Decodable {
    struct Skin: Decodable {
        let block: String
        let file: String
        let sha256: String
    }
    let skins: [Skin]
}

struct FitLayouts: Decodable {
    struct Block: Decodable {
        let skin: String
        let porch: String?
        let originM: [Double]
        let rotationDeg: Double
    }
    struct Layout: Decodable {
        let foundation: String
        let bays: Int
        let storeys: Int
        let units: Int
        let widthM: Double
        let topM: Double
        let blocks: [Block]
    }
    let layouts: [Layout]
}

/// What the stack is set to: the foundation ("basement" or "grade"), storeys above it, bays, porch type.
struct FitChoice: Equatable {
    var foundation = "basement"
    var storeys = 2
    var bays = 2
    var porch = 9
    var floors: Int { storeys + (foundation == "basement" ? 1 : 0) }
}

final class SkinStack {
    var look: LookClient?
    var onStatus: ((String) -> Void)?
    /// The skins or layouts changed on the phone (a download finished).
    var onChanged: (() -> Void)?

    private(set) var layouts: FitLayouts?
    private var manifest: SkinManifest?
    private var templates: [String: Entity] = [:]
    private var fetching = false

    /// One bay along the frontage: Skyewriter's module width, 11.5 ft.
    static let bayWidth: Float = 3.5052

    private static var dir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("skins")
    }
    private static var manifestURL: URL { dir.appendingPathComponent("skins.json") }
    private static var layoutsURL: URL { dir.appendingPathComponent("layouts.json") }

    init() {
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: Self.manifestURL) { manifest = try? JSONDecoder().decode(SkinManifest.self, from: d) }
        if let d = try? Data(contentsOf: Self.layoutsURL) { layouts = try? JSONDecoder().decode(FitLayouts.self, from: d) }
    }

    /// Skins and layouts are all on the phone.
    var ready: Bool {
        guard let manifest, layouts != nil else { return false }
        return manifest.skins.allSatisfy { FileManager.default.fileExists(atPath: Self.dir.appendingPathComponent($0.file).path) }
    }

    func layout(_ c: FitChoice) -> FitLayouts.Layout? {
        layouts?.layouts.first { $0.foundation == c.foundation && $0.bays == c.bays && $0.storeys == c.storeys }
    }

    /// The choice for a site: the foundation and storeys giving the most floors under the height limit
    /// (a tie keeps the basement, which has porches), then the most bays whose width, with Skyewriter's
    /// 1.2 m side yards (ProductLine defaults), fits the frontage. No height limit: the fourplex height.
    func auto(frontage: Float, height: Float?, porch: Int) -> FitChoice {
        var best = FitChoice(foundation: "basement", storeys: 2, bays: 2, porch: porch)
        if let h = height, let all = layouts?.layouts {
            var top: (floors: Int, choice: FitChoice)?
            for f in ["basement", "grade"] {
                for s in 1...4 {
                    guard let l = all.first(where: { $0.foundation == f && $0.storeys == s && $0.bays == 1 }),
                          Float(l.topM) <= h + 0.001 else { continue }
                    let c = FitChoice(foundation: f, storeys: s, bays: 1, porch: porch)
                    if top == nil || c.floors > top!.floors { top = (c.floors, c) }
                }
            }
            if let t = top { best = t.choice } else { best = FitChoice(foundation: "grade", storeys: 1, bays: 1, porch: porch) }
        }
        let usable = frontage - 2 * 1.2
        best.bays = 1
        for b in 1...12 {
            var c = best; c.bays = b
            if let l = layout(c), Float(l.widthM) <= usable + 0.001 { best.bays = b }
        }
        return best
    }

    /// The building for a choice: one entity per block, clones of the loaded skins, in a Y-up building
    /// frame. Returns it with its anchor (the street-wall centre at grade) and the layout.
    @MainActor
    func build(_ c: FitChoice) async throws -> (entity: Entity, anchor: SIMD3<Float>, layout: FitLayouts.Layout)? {
        guard let l = layout(c) else { return nil }
        let root = Entity()
        var frontY = -Double.infinity
        for b in l.blocks {
            let name = b.skin == "DT_PCH" ? String(format: "DT_PCH-%02d", c.porch) : b.skin
            let t = try await template(name)
            let e = t.clone(recursive: true)
            let o = b.originM
            e.position = SIMD3<Float>(Float(o[0]), Float(o[2]), Float(-o[1]))
            e.orientation = simd_quatf(angle: Float(b.rotationDeg) * .pi / 180, axis: SIMD3(0, 1, 0))
            root.addChild(e)
            // the street wall: the front modules (turned 180) have their origin on it
            if b.skin.hasPrefix("DT_MOD"), abs(b.rotationDeg - 180) < 0.01 { frontY = max(frontY, o[1]) }
        }
        let anchor = SIMD3<Float>(Float(l.bays) * Self.bayWidth / 2, 0, Float(frontY.isFinite ? -frontY : 0))
        return (root, anchor, l)
    }

    @MainActor
    private func template(_ block: String) async throws -> Entity {
        if let t = templates[block] { return t }
        guard let s = manifest?.skins.first(where: { $0.block == block }) else {
            throw NSError(domain: "fit", code: 1, userInfo: [NSLocalizedDescriptionKey: "no skin \(block)"])
        }
        let e = try await Entity(contentsOf: Self.dir.appendingPathComponent(s.file))
        func shadow(_ x: Entity) {
            if x.components[ModelComponent.self] != nil { x.components.set(GroundingShadowComponent(castsShadow: true)) }
            x.children.forEach(shadow)
        }
        shadow(e)
        templates[block] = e
        return e
    }

    // MARK: fetching from the studio

    /// Brings down the manifest, every skin that is missing or changed (sha256), then the layouts.
    /// `loud`: say on the fit line when the studio can't be reached (asked for; the background retry is quiet).
    func fetch(loud: Bool = false) {
        guard let look, !fetching else { return }
        fetching = true
        look.get("/fit/skins/skins.json") { [weak self] data in
            guard let self else { return }
            guard let data else {
                self.fetching = false
                if loud { self.onStatus?("skins: the studio didn't answer (home Wi-Fi, studio receiver on?)") }
                return
            }
            guard let m = try? JSONDecoder().decode(SkinManifest.self, from: data) else {
                self.fetching = false
                if loud { self.onStatus?("skins: the studio's skins.json doesn't read") }
                return
            }
            let want = m.skins.filter { s in
                UserDefaults.standard.string(forKey: "skinSha." + s.block) != s.sha256
                    || !FileManager.default.fileExists(atPath: Self.dir.appendingPathComponent(s.file).path)
            }
            self.download(want, total: want.count) {
                try? data.write(to: Self.manifestURL)
                self.manifest = m
                look.get("/fit/skins/layouts.json") { ld in
                    self.fetching = false
                    if let ld, let l = try? JSONDecoder().decode(FitLayouts.self, from: ld) {
                        let changed = ld != (try? Data(contentsOf: Self.layoutsURL))
                        try? ld.write(to: Self.layoutsURL)
                        self.layouts = l
                        if changed || !want.isEmpty { self.onChanged?() }
                    } else if !want.isEmpty {
                        self.onChanged?()
                    }
                }
            }
        }
    }

    private func download(_ list: [SkinManifest.Skin], total: Int, done: @escaping () -> Void) {
        guard let s = list.first else { return done() }
        onStatus?("downloading skins \(total - list.count + 1)/\(total) (\(s.block))…")
        look?.get("/fit/skins/" + s.file) { [weak self] data in
            guard let self else { return }
            if let data, data.count > 1000 {
                try? data.write(to: Self.dir.appendingPathComponent(s.file))
                UserDefaults.standard.set(s.sha256, forKey: "skinSha." + s.block)
                self.templates[s.block] = nil
            }
            self.download(Array(list.dropFirst()), total: total, done: done)
        }
    }
}
