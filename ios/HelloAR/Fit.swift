// CITY test-fit: a building (Skyewriter's Downtown fourplex, a USDZ) stood on the lot the phone points at,
// its street wall `setback` metres behind the lot's front edge, centred on the frontage, facing the street.
// Colours come from a palette the studio serves (tools/fit_palette.py); while FIT is on the app re-reads it
// every 2 s, so a colour changed at the studio shows on the phone while you look (David, 2026-11-28).
import Foundation
import RealityKit
import UIKit

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

struct FitPalette: Decodable {
    struct Mat: Decodable {
        let name: String
        let tris: Int
        let rgb: [Double]
        let opacity: Double?
        let roughness: Double?
        let metallic: Double?
        let emissive: Double?
    }
    let model: String?
    let sha256: String?
    let anchor: [Double]?
    let look: String?
    let lighting: String?
    let opacity: Double?
    let materials: [Mat]
}

final class FitLayer {
    weak var city: CityLayer?
    var look: LookClient?
    var onStatus: ((String) -> Void)?
    /// Metres from the lot's front edge back to the building's street wall.
    var setback: Float = 4.5 { didSet { if setback != oldValue { place() } } }
    private(set) var on = false

    private var model: Entity?
    private var placed: Entity?
    private var front: FrontEdge?
    private var lotName = ""
    private var frontage: Float = 0
    private var depth: Float = 0
    private var palette: FitPalette?
    private var paletteData: Data?
    private var originals: [ObjectIdentifier: [RealityKit.Material]] = [:]
    private var partTris: [ObjectIdentifier: [Int: Int]] = [:]
    private var matchText = ""
    private var timer: Timer?
    private var loading = false
    private var reported = false

    private static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    static var savedModel: URL { documents.appendingPathComponent("fit.usdz") }
    private static var savedPalette: URL { documents.appendingPathComponent("fit-palette.json") }

    init() {
        if let d = try? Data(contentsOf: Self.savedPalette), let p = try? JSONDecoder().decode(FitPalette.self, from: d) {
            palette = p; paletteData = d
        }
    }

    private func status(_ s: String) { onStatus?(s) }
    /// Puts the current state on the HUD's fit line.
    func report() { refresh() }
    private func refresh() {
        guard on else {
            if model != nil { return status("off (fourplex loaded)") }
            return status(FileManager.default.fileExists(atPath: Self.savedModel.path)
                          ? "off (fourplex on the phone)" : "off · no fourplex yet: home Wi-Fi with the studio on, or ☰ Fourplex")
        }
        // the building's own footprint (width across the street, depth back from the street wall) against the site's
        var fits = ""
        if let model {
            let b = model.visualBounds(relativeTo: model)
            let anchorZ = Float(palette?.anchor?[safe: 2] ?? 1.7272)
            let width = b.extents.x, back = b.max.z - anchorZ
            fits = String(format: " · frontage %.1f m for %.1f m wide%@ · depth %.0f m for %.0f m%@",
                          frontage, width, frontage + 0.05 < width ? " ✗" : " ✓",
                          depth, setback + back, depth + 0.05 < setback + back ? " ✗" : " ✓")
        }
        status("\(lotName) · setback \(String(format: "%.2f", setback)) m\(fits) · \(matchText)")
    }

    /// FIT: put the building on the lot the phone points at; again on the same lot takes it away.
    func toggle() {
        if on { return clear() }
        guard let t = city?.fitTarget() else { return status("SELECT lots, or aim at one, first (after LOCALIZED)") }
        front = t.front; lotName = t.name; frontage = t.frontage; depth = t.depth
        on = true
        startPolling()
        if model != nil { place(); refresh() } else { loadModel() }
    }

    /// The site changed (SELECT / DESELECT) while FIT is on: move the building to the new site.
    func retarget() {
        guard on else { return }
        guard let t = city?.fitTarget() else { return clear() }
        front = t.front; lotName = t.name; frontage = t.frontage; depth = t.depth
        place()
    }

    /// Takes the building off the lot (and stops listening for colours).
    func clear() {
        on = false
        placed?.removeFromParent(); placed = nil
        timer?.invalidate(); timer = nil
        city?.hideUnder(nil)
        refresh()
    }

    /// A model picked from Files (☰ Load fourplex…): drop the loaded one and use the new file.
    func modelReplaced() {
        model = nil; originals = [:]; partTris = [:]; reported = false
        placed?.removeFromParent(); placed = nil
        UserDefaults.standard.set("files", forKey: "fitSha")
        if on { loadModel() } else { refresh() }
    }

    // MARK: model and palette

    /// The studio just came onto the Wi-Fi (or ☰ asked): bring down the palette, and the model if it is
    /// missing or the studio has a newer one. No lot or FIT tap needed. Build 52 fetched only inside FIT,
    /// which needs a localized lot, so a phone that went straight to the street never got the model
    /// (David, 2026-11-29). Once down it is kept in Documents and works off Wi-Fi.
    func prefetch() {
        fetchFromStudio(force: true)
    }

    private func loadModel() {
        guard !loading else { return }
        if FileManager.default.fileExists(atPath: Self.savedModel.path) {
            loading = true
            status("loading the fourplex…")
            Task { @MainActor in
                defer { self.loading = false }
                do {
                    let e = try await Entity(contentsOf: Self.savedModel)
                    self.model = e
                    self.originals = [:]
                    self.partTris = [:]
                    self.reported = false
                    self.applyPalette()
                    self.place()
                    self.refresh()
                } catch {
                    self.status("couldn't open the fourplex: \(error.localizedDescription)")
                }
            }
        } else {
            fetchFromStudio(force: true)
        }
    }

    private func startPolling() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.fetchFromStudio(force: false) }
        fetchFromStudio(force: false)
    }

    /// Reads the palette from the studio; a new colour applies at once, a new model (sha256) downloads.
    private func fetchFromStudio(force: Bool) {
        guard let look else { return }
        look.get("/fit/palette.json") { [weak self] data in
            guard let self else { return }
            guard let data else {
                if self.model == nil && !FileManager.default.fileExists(atPath: Self.savedModel.path) {
                    self.status("no fourplex on the phone yet: at home with the studio on, or ☰ Load fourplex…")
                }
                return
            }
            guard data != self.paletteData || force else { return }
            guard let p = try? JSONDecoder().decode(FitPalette.self, from: data) else {
                return self.status("the studio's palette.json doesn't read (a typo?) — keeping the last one")
            }
            self.palette = p; self.paletteData = data
            try? data.write(to: Self.savedPalette)
            // a model picked from Files ("files") stays until another is picked; else the studio's newer one comes down
            let have = UserDefaults.standard.string(forKey: "fitSha")
            let missing = !FileManager.default.fileExists(atPath: Self.savedModel.path)
            if let sha = p.sha256, missing || (have != "files" && sha != have) {
                self.download(sha: sha)
            } else {
                self.applyPalette()
                self.place()
                self.refresh()
            }
        }
    }

    private func download(sha: String) {
        guard let look, !loading else { return }
        loading = true
        status("downloading the fourplex from the studio…")
        look.get("/fit/model.usdz") { [weak self] data in
            guard let self else { return }
            self.loading = false
            guard let data, data.count > 1000 else { return self.status("the studio didn't send the model") }
            try? FileManager.default.removeItem(at: Self.savedModel)
            do { try data.write(to: Self.savedModel) } catch { return self.status("couldn't save the model") }
            UserDefaults.standard.set(sha, forKey: "fitSha")
            self.model = nil
            self.placed?.removeFromParent(); self.placed = nil
            self.loadModel()
        }
    }

    // MARK: colours

    private func material(_ m: FitPalette.Mat, _ p: FitPalette) -> RealityKit.Material {
        let rgb = m.rgb + [0.8, 0.8, 0.8]
        let colour = UIColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        let opacity = Float((m.opacity ?? 1) * (p.opacity ?? 1))
        if p.lighting == "unlit" {
            var u = UnlitMaterial(color: colour)
            if opacity < 0.999 { u.blending = .transparent(opacity: .init(floatLiteral: opacity)) }
            return u
        }
        var pb = PhysicallyBasedMaterial()
        pb.baseColor = .init(tint: colour)
        pb.roughness = .init(floatLiteral: Float(m.roughness ?? 0.8))
        pb.metallic = .init(floatLiteral: Float(m.metallic ?? 0))
        if let e = m.emissive, e > 0 {
            pb.emissiveColor = .init(color: colour)
            pb.emissiveIntensity = Float(e)
        }
        if opacity < 0.999 { pb.blending = .transparent(opacity: .init(floatLiteral: opacity)) }
        return pb
    }

    /// Recolours every part of the model whose triangle count matches a palette entry.
    private func applyPalette() {
        guard let model else { return }
        var matched = 0, parts = 0
        var report: [String] = []
        let byTris = Dictionary((palette?.materials ?? []).map { ($0.tris, $0) }, uniquingKeysWith: { a, _ in a })
        func visit(_ e: Entity) {
            if var mc = e.components[ModelComponent.self] {
                let id = ObjectIdentifier(e)
                let orig = originals[id] ?? mc.materials
                originals[id] = orig
                let tris: [Int: Int] = partTris[id] ?? {
                    var t: [Int: Int] = [:]
                    for m in mc.mesh.contents.models {
                        for part in m.parts { t[part.materialIndex, default: 0] += (part.triangleIndices?.count ?? 0) / 3 }
                    }
                    partTris[id] = t
                    return t
                }()
                mc.materials = orig.enumerated().map { (i, m) -> RealityKit.Material in
                    parts += 1
                    let hit = byTris[tris[i] ?? -1]
                    if hit != nil { matched += 1 }
                    report.append("\(i) tris \(tris[i] ?? 0) \(type(of: m)) → \(hit?.name ?? "no match")")
                    guard let p = palette, p.look != "modelled", let entry = hit else { return m }
                    return material(entry, p)
                }
                e.components.set(mc)
                e.components.set(GroundingShadowComponent(castsShadow: true))
            }
            for c in e.children { visit(c) }
        }
        visit(model)
        matchText = palette?.look == "modelled" ? "as modelled" : "palette \(matched)/\(parts)" + (palette?.lighting == "unlit" ? " unlit" : "")
        if !reported {
            reported = true
            look?.send(kind: "look", app: "fit", note: "fourplex parts \(matched)/\(parts) matched",
                       info: ["parts": report.joined(separator: "\n"), "build": BuildInfo.label], image: nil, maxWidth: 0)
        }
    }

    // MARK: placement

    /// Street wall `setback` behind the front edge, centred on it, facing out to the street.
    private func place() {
        guard on, let model, let front, let city else { return }
        if placed == nil {
            let p = Entity()
            p.addChild(model)
            city.fitHolder.addChild(p)
            placed = p
        }
        let a = palette?.anchor ?? [3.5052, 0, 1.7272]
        let anchor = SIMD3<Float>(Float(a[0]), Float(a.count > 1 ? a[1] : 0), Float(a.count > 2 ? a[2] : 0))
        let n = SIMD3<Float>(front.out.x, 0, -front.out.y)          // toward the street, in the lots' frame
        let q = simd_quatf(angle: atan2(-n.x, -n.z), axis: SIMD3(0, 1, 0))   // the model's street side is -z
        let wall = SIMD3<Float>(front.mid.x, 0, -front.mid.y) - n * setback
        placed?.orientation = q
        placed?.position = wall - q.act(anchor)
        // the footprint (model bounds turned onto the lot) tells the city which zoning blocks to set aside
        let b = model.visualBounds(relativeTo: model)
        let corners = [(b.min.x, b.min.z), (b.max.x, b.min.z), (b.max.x, b.max.z), (b.min.x, b.max.z)]
        city.hideUnder(corners.map { c -> SIMD2<Float> in
            let w = wall + q.act(SIMD3<Float>(c.0, 0, c.1) - anchor)
            return SIMD2<Float>(w.x, -w.z)
        })
        refresh()
    }
}
