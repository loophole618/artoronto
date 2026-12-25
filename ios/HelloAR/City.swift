// CITY scale: lots and zoning around the phone, from the city's open data (Toronto or Kitchener, picked by where
// the phone is). Point the phone to pick a lot.
import Foundation
import RealityKit
import ARKit
import CoreLocation
import UIKit
import Metal

/// One lot, in metres around the layer's origin: x east, y north.
struct CityLot {
    let id: Int
    let rings: [[SIMD2<Float>]]
    let point: SIMD2<Float>
    var address = ""
    /// The first address on its own (no "+2"), for the front face, and where the City puts it.
    var street = ""
    var addressPoint: SIMD2<Float>?
    var zone = ""
    var zoneText = ""
    var height: Float?
    var heightText = ""
    /// Left out of city-wide By-law 569-2013 ("Zoning Not Part of This By-law"): still under a former by-law.
    var excluded = false
    var formerBylaw = ""   // e.g. "438-86", from "Zoning Former Municipality By-laws"
    var refZone = ""       // what the 569-2013 map shows there for reference, e.g. "R (d1.0) (x810)"
    /// Extra card lines a city adds (Kitchener: the appendix areas that change the parent-zone numbers).
    var notes: [String] = []

    /// The lines a label shows: address, zoning, height (and the 569-2013 reference for an excluded lot).
    var lines: [String] {
        var out = [address.isEmpty ? "lot \(id)" : address]
        if !zoneText.isEmpty {
            out.append(zoneText)
        } else if excluded {
            out.append("NOT IN 569-2013" + (formerBylaw.isEmpty ? "" : " · By-law \(formerBylaw)"))
            if !refZone.isEmpty { out.append("569 map shows \(refZone)") }
        } else {
            out.append(formerBylaw.isEmpty ? "no zoning found" : "By-law \(formerBylaw) only")
        }
        out.append(heightText.isEmpty ? "no height overlay" : heightText)
        return out + notes
    }

    var label: String { lines.joined(separator: " · ") }
}

enum CityError: LocalizedError {
    case bad(String)
    var errorDescription: String? { switch self { case .bad(let s): return s } }
}

/// Whose open data CITY reads. Picked from where the phone is: a rough box around Kitchener, else Toronto
/// (as before: anywhere else asks Toronto and finds no lots).
enum CityRegion: String {
    case toronto = "Toronto", kitchener = "Kitchener"

    static func at(_ c: CLLocationCoordinate2D) -> CityRegion {
        if (43.35...43.52).contains(c.latitude), (-80.60 ... -80.35).contains(c.longitude) { return .kitchener }
        return .toronto
    }
}

/// The City of Toronto's public ArcGIS layers (the same ones Skyewriter's "Toronto Online" provider reads).
/// `query`, `box`, `cover` and the datum shift are shared with Kitchener (KitchenerData).
enum CityData {
    static let root = "https://gis.toronto.ca/arcgis/rest/services"
    static let parcels = root + "/cot_geospatial27/MapServer/36"
    static let zoning = root + "/cot_geospatial11/FeatureServer/3"
    static let heights = root + "/cot_geospatial11/FeatureServer/9"
    static let addresses = root + "/cot_geospatial27/MapServer/101"
    static let notPart = root + "/cot_geospatial11/FeatureServer/12"   // Zoning Not Part of This By-law
    static let former = root + "/cot_geospatial11/FeatureServer/8"     // Zoning Former Municipality By-laws

    /// The City publishes NAD83(CSRS) coordinates as if they were WGS84; Apple's anchors are WGS84 (ITRF2014).
    /// At epoch 2026.9 the shift is 0.81 m west and 1.07 m north (pyproj at 480 Brock, the same to a few cm city-wide).
    /// Kitchener's fabric is NAD83 UTM 17N, reprojected the same way, so the same shift is used there. Not checked
    /// against a survey point in Kitchener; if its NAD83 is the original (not CSRS) it may be out by a further
    /// fraction of a metre, which PIN takes up.
    static let datumShift = SIMD2<Float>(-0.81, 1.07)

    /// Metres per degree of longitude and latitude on the WGS84 ellipsoid.
    static func metresPerDegree(_ lat: Double) -> (lon: Double, lat: Double) {
        let p = lat * .pi / 180
        return (111_412.84 * cos(p) - 93.5 * cos(3 * p),
                111_132.954 - 559.822 * cos(2 * p) + 1.175 * cos(4 * p))
    }

    struct Feature {
        let props: [String: Any]
        let rings: [[[Double]]]   // outer rings of [lon, lat]; for a line, its vertices
        var holes: [[[Double]]] = []
    }

    /// Local metres around an origin: x east, y north, datum-shifted onto Apple's frame.
    struct Frame {
        let o: CLLocationCoordinate2D
        let k: (lon: Double, lat: Double)
        init(_ o: CLLocationCoordinate2D) { self.o = o; k = CityData.metresPerDegree(o.latitude) }
        func local(_ ll: [Double]) -> SIMD2<Float> {
            SIMD2(Float((ll[0] - o.longitude) * k.lon), Float((ll[1] - o.latitude) * k.lat)) + CityData.datumShift
        }
        /// A feature's outer rings, cleaned, in metres.
        func rings(_ f: Feature) -> [[SIMD2<Float>]] {
            f.rings.map { Geo.clean($0.filter { $0.count >= 2 }.map(local)) }.filter { $0.count >= 3 }
        }
    }

    static func box(_ c: CLLocationCoordinate2D, _ r: Double) -> String {
        let k = metresPerDegree(c.latitude)
        let dlon = r / k.lon, dlat = r / k.lat
        return String(format: "%.7f,%.7f,%.7f,%.7f", c.longitude - dlon, c.latitude - dlat, c.longitude + dlon, c.latitude + dlat)
    }

    /// The box that covers every parcel found (a big lot reaches past the search box, and its
    /// address point or zone can lie outside it), capped at `cap` metres around `c`.
    static func cover(_ parcels: [Feature], around c: CLLocationCoordinate2D, radius r: Double, cap: Double) -> String {
        let k = metresPerDegree(c.latitude)
        var lo = (c.longitude - r / k.lon, c.latitude - r / k.lat), hi = (c.longitude + r / k.lon, c.latitude + r / k.lat)
        for f in parcels {
            for ring in f.rings {
                for p in ring where p.count >= 2 {
                    lo = (min(lo.0, p[0]), min(lo.1, p[1]))
                    hi = (max(hi.0, p[0]), max(hi.1, p[1]))
                }
            }
        }
        lo = (max(lo.0, c.longitude - cap / k.lon), max(lo.1, c.latitude - cap / k.lat))
        hi = (min(hi.0, c.longitude + cap / k.lon), min(hi.1, c.latitude + cap / k.lat))
        return String(format: "%.7f,%.7f,%.7f,%.7f", lo.0, lo.1, hi.0, hi.1)
    }

    static func query(_ layer: String, fields: String, box: String,
                      headers: [String: String] = [:], extra: [URLQueryItem] = []) async throws -> [Feature] {
        var u = URLComponents(string: layer + "/query")!
        u.queryItems = [
            URLQueryItem(name: "where", value: "1=1"),
            URLQueryItem(name: "geometry", value: box),
            URLQueryItem(name: "geometryType", value: "esriGeometryEnvelope"),
            URLQueryItem(name: "inSR", value: "4326"),
            URLQueryItem(name: "spatialRel", value: "esriSpatialRelIntersects"),
            URLQueryItem(name: "outFields", value: fields),
            URLQueryItem(name: "outSR", value: "4326"),
            URLQueryItem(name: "returnGeometry", value: "true"),
            URLQueryItem(name: "resultRecordCount", value: "2000"),
            URLQueryItem(name: "f", value: "geojson"),
        ] + extra
        guard let url = u.url else { throw CityError.bad("bad URL") }
        var req = URLRequest(url: url)
        req.timeoutInterval = 25
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CityError.bad("not JSON") }
        if let err = json["error"] as? [String: Any] { throw CityError.bad(err["message"] as? String ?? "server error") }
        let feats = json["features"] as? [[String: Any]] ?? []
        return feats.map { f in
            let props = f["properties"] as? [String: Any] ?? [:]
            var rings: [[[Double]]] = [], holes: [[[Double]]] = []
            if let g = f["geometry"] as? [String: Any] {
                switch g["type"] as? String ?? "" {
                case "Polygon":
                    if let c = g["coordinates"] as? [[[Double]]], let outer = c.first { rings = [outer]; holes = Array(c.dropFirst()) }
                case "MultiPolygon":
                    if let c = g["coordinates"] as? [[[[Double]]]] { rings = c.compactMap { $0.first }; holes = c.flatMap { $0.dropFirst() } }
                case "Point":
                    if let c = g["coordinates"] as? [Double] { rings = [[c]] }
                case "LineString":
                    if let c = g["coordinates"] as? [[Double]] { rings = [c] }
                case "MultiLineString":
                    if let c = g["coordinates"] as? [[[Double]]] { rings = c }
                default: break
                }
            }
            return Feature(props: props, rings: rings, holes: holes)
        }
    }

    /// Lots inside the box around `c`, each tagged with its zone, height and address, from whichever city `c` is in.
    static func load(around c: CLLocationCoordinate2D, radius: Double, origin: CLLocationCoordinate2D? = nil) async throws -> [CityLot] {
        let o = origin ?? c
        switch CityRegion.at(c) {
        case .kitchener: return try await KitchenerData.load(around: c, radius: radius, origin: o)
        case .toronto: return try await loadToronto(around: c, radius: radius, origin: o)
        }
    }

    private static func loadToronto(around c: CLLocationCoordinate2D, radius: Double, origin o: CLLocationCoordinate2D) async throws -> [CityLot] {
        let pf = try await query(parcels, fields: "OBJECTID,PARCELID,FEATURE_TYPE,DATE_EXPIRY", box: box(c, radius))
        let b = cover(pf, around: c, radius: radius, cap: 400)
        async let z = query(zoning, fields: "ZN_ZONE,ZN_STRING", box: b)
        async let h = query(heights, fields: "HT_HEIGHT,HT_STORIES,HT_STRING", box: b)
        async let a = query(addresses, fields: "ADDRESS_FULL,LO_NUM,CLASS_FAMILY_DESC", box: b)
        async let n = query(notPart, fields: "ZN_ZONE,ZN_STRING,ZN_FSI_DENSITY,ZN_EXCPTN_NO", box: b)
        async let fb = query(former, fields: "BL_NO,DISPLAY_LABEL", box: b)
        let zf = (try? await z) ?? []
        let hf = (try? await h) ?? []
        let af = (try? await a) ?? []
        let nf = (try? await n) ?? []
        let ff = (try? await fb) ?? []

        let frame = Frame(o)
        func local(_ ll: [Double]) -> SIMD2<Float> { frame.local(ll) }
        func rings(_ f: Feature) -> [[SIMD2<Float>]] { frame.rings(f) }

        let zones = zf.compactMap { f -> (rings: [[SIMD2<Float>]], area: Float, zone: String, text: String)? in
            let r = rings(f)
            guard !r.isEmpty else { return nil }
            return (r, r.map(Geo.area).reduce(0, +), f.props["ZN_ZONE"] as? String ?? "", f.props["ZN_STRING"] as? String ?? "")
        }
        let overlays = hf.compactMap { f -> (rings: [[SIMD2<Float>]], area: Float, height: Float?, text: String)? in
            let r = rings(f)
            guard !r.isEmpty else { return nil }
            let ht = (f.props["HT_HEIGHT"] as? Double).map { Float($0) }
            var text = f.props["HT_STRING"] as? String ?? ""
            if let st = f.props["HT_STORIES"] as? Double, st > 0 { text += String(format: " · %.0f storeys", st) }
            return (r, r.map(Geo.area).reduce(0, +), ht, text)
        }
        let excluded = nf.compactMap { f -> (rings: [[SIMD2<Float>]], area: Float, ref: String)? in
            let r = rings(f)
            guard !r.isEmpty else { return nil }
            var ref = (f.props["ZN_STRING"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if ref.isEmpty, let zn = f.props["ZN_ZONE"] as? String, !zn.isEmpty {
                ref = zn
                if let d = f.props["ZN_FSI_DENSITY"] as? Double, d > 0 { ref += String(format: " (d%.1f)", d) }
                if let x = f.props["ZN_EXCPTN_NO"] as? Int, x > 0 { ref += " (x\(x))" }
            }
            return (r, r.map(Geo.area).reduce(0, +), ref)
        }
        let formers = ff.compactMap { f -> (rings: [[SIMD2<Float>]], area: Float, bylaw: String)? in
            let r = rings(f)
            guard !r.isEmpty else { return nil }
            return (r, r.map(Geo.area).reduce(0, +), f.props["BL_NO"] as? String ?? "")
        }
        let points = af.compactMap { f -> (p: SIMD2<Float>, name: String, num: Int, land: Bool)? in
            guard let ll = f.rings.first?.first, ll.count >= 2 else { return nil }
            return (local(ll), f.props["ADDRESS_FULL"] as? String ?? "", f.props["LO_NUM"] as? Int ?? 0,
                    (f.props["CLASS_FAMILY_DESC"] as? String ?? "").contains("Land"))
        }

        let now = Date().timeIntervalSince1970 * 1000
        var lots: [CityLot] = []
        for f in pf {
            if let exp = f.props["DATE_EXPIRY"] as? Double, exp < now { continue }
            let r = rings(f)
            guard let biggest = r.max(by: { Geo.area($0) < Geo.area($1) }) else { continue }
            let id = (f.props["PARCELID"] as? Int) ?? (f.props["OBJECTID"] as? Int) ?? lots.count
            var lot = CityLot(id: id, rings: r, point: Geo.inside(biggest))
            if let zn = zones.filter({ $0.rings.contains { Geo.contains($0, lot.point) } }).min(by: { $0.area < $1.area }) {
                lot.zone = zn.zone
                lot.zoneText = zn.text
            }
            if lot.zoneText.isEmpty,
               let ex = excluded.filter({ $0.rings.contains { Geo.contains($0, lot.point) } }).min(by: { $0.area < $1.area }) {
                lot.excluded = true
                lot.refZone = ex.ref
                lot.zone = "EXCLUDED"
            }
            if lot.zoneText.isEmpty,
               let fm = formers.filter({ $0.rings.contains { Geo.contains($0, lot.point) } }).min(by: { $0.area < $1.area }) {
                lot.formerBylaw = fm.bylaw
            }
            if let ht = overlays.filter({ $0.rings.contains { Geo.contains($0, lot.point) } }).min(by: { $0.area < $1.area }) {
                lot.height = ht.height
                lot.heightText = ht.text
            }
            let here = points.filter { pt in r.contains { Geo.contains($0, pt.p) } }
                .sorted { ($0.land ? 0 : 1, $0.num) < ($1.land ? 0 : 1, $1.num) }
            if let first = here.first {
                lot.address = first.name + (here.count > 1 ? " +\(here.count - 1)" : "")
                lot.street = first.name
                lot.addressPoint = first.p
            }
            lots.append(lot)
        }
        return lots
    }
}

/// The City of Kitchener's OnPoint ArcGIS layers (the ones Skyewriter's KitchenerProvider reads). The zoning
/// layer is the parcel fabric: each polygon carries its address, zone label and by-law, so one query does what
/// Toronto takes five for. A lot with two addresses (say 10 and 12 Example St) comes back as two features with
/// the same PARCELID and the same polygon, merged here into one lot. The servers sit behind Esri's proxy, which
/// wants the Experience Builder referer.
enum KitchenerData {
    static let zoningServer = "https://utility.arcgis.com/usrsvcs/servers/771332f76961485098ac5b24d6ec9a5b/rest/services/OnPoint_Int_Ext/Zoning/MapServer"
    static let parcels = zoningServer + "/28"      // Zone by Summary Address
    static let appendices = zoningServer + "/27"   // Zoning Appendices: C Central and D Established Neighbourhoods
    static let roads = "https://utility.arcgis.com/usrsvcs/servers/6e4c002c74c34d04933946fa5c989eda/rest/services/OnPoint_Int_Ext/Map_Labels_and_Property/MapServer/12"
    static let headers = ["Referer": "https://experience.arcgis.com/"]

    /// By-law 2019-051 Table 7-2 (Single Detached Dwellings; a new fourplex counts as a single detached dwelling
    /// with additional units, 4.12.2): RES-1 to RES-5, 11.0 m and 3 storeys. Read from s.7 as amended to
    /// By-law 2026-024 (skyhook-zoning, 2026-12-06). Other zones have no height here yet.
    static let heights: [String: (metres: Float, storeys: Int)] = [
        "RES-1": (11.0, 3), "RES-2": (11.0, 3), "RES-3": (11.0, 3), "RES-4": (11.0, 3), "RES-5": (11.0, 3),
    ]

    /// "RES-4" from "RES-4", "EMP-1 (8H)" or "COM-1; RES-4" (a split-zoned lot goes by its first zone).
    static func baseZone(_ label: String) -> String {
        let s = label.uppercased().trimmingCharacters(in: .whitespaces)
        let end = s.firstIndex(where: { $0 == " " || $0 == ";" || $0 == "(" }) ?? s.endIndex
        return String(s[..<end])
    }

    /// "10 EXAMPLE ST" → (10, "EXAMPLE ST"); no leading number → (0, whole address).
    static func split(_ address: String) -> (num: Int, street: String) {
        let a = address.trimmingCharacters(in: .whitespaces)
        guard let sp = a.firstIndex(of: " "), a.first?.isNumber == true else { return (0, a.uppercased()) }
        let num = Int(a[..<sp].prefix(while: { $0.isNumber })) ?? 0
        return (num, a[sp...].trimmingCharacters(in: .whitespaces).uppercased())
    }

    /// The point on these segments nearest to `p`.
    static func nearest(_ segs: [(SIMD2<Float>, SIMD2<Float>)], to p: SIMD2<Float>) -> SIMD2<Float>? {
        var best: (Float, SIMD2<Float>)?
        for (a, b) in segs {
            let e = b - a
            let t = max(0, min(1, simd_dot(p - a, e) / max(simd_dot(e, e), 1e-6)))
            let q = a + e * t
            let d = simd_distance(p, q)
            if d < (best?.0 ?? .infinity) { best = (d, q) }
        }
        return best?.1
    }

    static func load(around c: CLLocationCoordinate2D, radius: Double, origin o: CLLocationCoordinate2D) async throws -> [CityLot] {
        let pf = try await CityData.query(parcels, fields: "OBJECTID,PARCELID,FULL_ADDRESS,ZONE_LABEL,BASE_BYLAW,STATUS",
                                          box: CityData.box(c, radius), headers: headers)
        let b = CityData.cover(pf, around: c, radius: radius, cap: 400)
        async let rd = CityData.query(roads, fields: "STREET", box: b, headers: headers)
        async let ap = CityData.query(appendices, fields: "SUBCATEGORY", box: b, headers: headers,
                                      extra: [URLQueryItem(name: "maxAllowableOffset", value: "0.00001")])
        let rf = (try? await rd) ?? []
        let af = (try? await ap) ?? []

        let frame = CityData.Frame(o)

        // Street centrelines by name. Kitchener publishes no address points, so a lot's front is the open edge
        // nearest its own street's centreline (FrontFinder reads that as the address point).
        var streets: [String: [(SIMD2<Float>, SIMD2<Float>)]] = [:]
        for f in rf {
            let name = (f.props["STREET"] as? String ?? "").uppercased().trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            for line in f.rings {
                let pts = line.filter { $0.count >= 2 }.map(frame.local)
                for i in pts.indices.dropLast() { streets[name, default: []].append((pts[i], pts[i + 1])) }
            }
        }

        // Appendix areas, uncleaned (big rings) but with their holes.
        let areas = af.map { f -> (name: String, outer: [[SIMD2<Float>]], holes: [[SIMD2<Float>]]) in
            (f.props["SUBCATEGORY"] as? String ?? "",
             f.rings.map { $0.filter { $0.count >= 2 }.map(frame.local) }.filter { $0.count >= 3 },
             f.holes.map { $0.filter { $0.count >= 2 }.map(frame.local) }.filter { $0.count >= 3 })
        }
        func inArea(_ word: String, _ p: SIMD2<Float>) -> Bool {
            areas.contains { a in
                a.name.localizedCaseInsensitiveContains(word)
                    && a.outer.contains { Geo.contains($0, p) } && !a.holes.contains { Geo.contains($0, p) }
            }
        }

        // One lot per PARCELID, in the order the server gave them.
        var groups: [Int: [CityData.Feature]] = [:]
        var order: [Int] = []
        for f in pf {
            if let st = f.props["STATUS"] as? String, !st.isEmpty, st.uppercased() != "ACTIVE" { continue }
            guard let id = (f.props["PARCELID"] as? Int) ?? (f.props["OBJECTID"] as? Int).map({ -$0 }) else { continue }
            if groups[id] == nil { order.append(id) }
            groups[id, default: []].append(f)
        }

        var lots: [CityLot] = []
        for id in order {
            let parts = groups[id] ?? []
            guard let r = parts.map(frame.rings).first(where: { !$0.isEmpty }),
                  let biggest = r.max(by: { Geo.area($0) < Geo.area($1) }) else { continue }
            var lot = CityLot(id: id, rings: r, point: Geo.inside(biggest))

            // Address: "10/12 EXAMPLE ST" when every address is on one street, else the first and "+n".
            let addrs = parts.compactMap { ($0.props["FULL_ADDRESS"] as? String)?.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let named = Array(Set(addrs)).map { ($0, Self.split($0)) }.sorted { ($0.1.num, $0.0) < ($1.1.num, $1.0) }
            if let first = named.first {
                let oneStreet = Set(named.map { $0.1.street }).count == 1 && named.allSatisfy { $0.1.num > 0 }
                if named.count > 1 && named.count <= 3 && oneStreet {
                    lot.street = named.map { String($0.1.num) }.joined(separator: "/") + " " + first.1.street
                    lot.address = lot.street
                } else {
                    lot.street = first.0
                    lot.address = first.0 + (named.count > 1 ? " +\(named.count - 1)" : "")
                }
                if let segs = streets[first.1.street], let q = nearest(segs, to: lot.point), simd_distance(q, lot.point) < 80 {
                    lot.addressPoint = q
                }
            }

            // Zoning, and which of Kitchener's two by-laws the lot is under.
            let label = parts.compactMap { $0.props["ZONE_LABEL"] as? String }
                .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
            let bylaw = (parts.first?.props["BASE_BYLAW"] as? String ?? "")
                .replacingOccurrences(of: "By-Law", with: "", options: .caseInsensitive).trimmingCharacters(in: .whitespaces)
            let in2019 = bylaw.contains("2019-051")
            if !label.isEmpty {
                lot.zone = baseZone(label)
                lot.zoneText = label + (bylaw.isEmpty ? "" : " · By-law \(bylaw)")
            } else {
                lot.formerBylaw = bylaw
            }

            if in2019, let h = heights[lot.zone] {
                lot.height = h.metres
                lot.heightText = String(format: "%.1f m · %d storeys (Table 7-2)", h.metres, h.storeys)
                if inArea("Central Neighbourhood", lot.point) {
                    lot.notes.append("Central Nbhd (Appx C): 9.0 m if both neighbours under 6.5 m (7.5)")
                }
            } else if !lot.zone.isEmpty {
                lot.heightText = in2019 ? "height not loaded for \(lot.zone)" : "By-law \(bylaw): heights not loaded"
            }
            if in2019, lot.zone.hasPrefix("RES"), inArea("Established Neighbourhood", lot.point) {
                lot.notes.append("Established Nbhd (Appx D): front yard per 7.6")
            }
            if label.contains("(") { lot.notes.append("site-specific or holding provision: check s.19 / s.20") }
            lots.append(lot)
        }
        return lots
    }
}

/// Plane geometry for lots, in metres.
enum Geo {
    static func cross(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float { a.x * b.y - a.y * b.x }

    static func signedArea(_ r: [SIMD2<Float>]) -> Float {
        var s: Float = 0
        for i in r.indices { s += cross(r[i], r[(i + 1) % r.count]) }
        return s / 2
    }

    static func area(_ r: [SIMD2<Float>]) -> Float { abs(signedArea(r)) }

    /// Even-odd point in polygon.
    static func contains(_ r: [SIMD2<Float>], _ p: SIMD2<Float>) -> Bool {
        var inside = false
        var j = r.count - 1
        for i in r.indices {
            let a = r[i], b = r[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }

    /// Drops the closing vertex, near-duplicates and straight-through vertices.
    static func clean(_ ring: [SIMD2<Float>]) -> [SIMD2<Float>] {
        var r: [SIMD2<Float>] = []
        for p in ring where r.last.map({ simd_distance($0, p) > 0.02 }) ?? true { r.append(p) }
        if r.count > 1, simd_distance(r[0], r[r.count - 1]) <= 0.02 { r.removeLast() }
        var changed = true
        while changed && r.count > 3 {
            changed = false
            for i in r.indices {
                let a = r[(i + r.count - 1) % r.count], b = r[i], c = r[(i + 1) % r.count]
                if abs(cross(b - a, c - b)) < 0.0005 { r.remove(at: i); changed = true; break }
            }
        }
        return r
    }

    /// A point inside the ring: the centroid if it's inside, else the middle of the first span across the middle.
    static func inside(_ r: [SIMD2<Float>]) -> SIMD2<Float> {
        let a = signedArea(r)
        var c = SIMD2<Float>(0, 0)
        if abs(a) > 1e-4 {
            for i in r.indices {
                let p = r[i], q = r[(i + 1) % r.count]
                c += (p + q) * cross(p, q)
            }
            c /= 6 * a
            if contains(r, c) { return c }
        }
        let ys = r.map { $0.y }
        let y = (ys.min()! + ys.max()!) / 2
        var xs: [Float] = []
        var j = r.count - 1
        for i in r.indices {
            let p = r[i], q = r[j]
            if (p.y > y) != (q.y > y) { xs.append(p.x + (y - p.y) * (q.x - p.x) / (q.y - p.y)) }
            j = i
        }
        xs.sort()
        return xs.count >= 2 ? SIMD2((xs[0] + xs[1]) / 2, y) : r[0]
    }

    /// Ear clipping. Returns triangles as index triples into `r`, counter-clockwise in plan.
    static func triangulate(_ r: [SIMD2<Float>]) -> [Int] {
        var idx = Array(r.indices)
        if signedArea(r) < 0 { idx.reverse() }
        func inTri(_ p: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>) -> Bool {
            cross(b - a, p - a) >= 0 && cross(c - b, p - b) >= 0 && cross(a - c, p - c) >= 0
        }
        var out: [Int] = []
        while idx.count > 3 {
            var clipped = false
            for i in idx.indices {
                let a = idx[(i + idx.count - 1) % idx.count], b = idx[i], c = idx[(i + 1) % idx.count]
                if cross(r[b] - r[a], r[c] - r[b]) <= 0 { continue }
                if idx.contains(where: { $0 != a && $0 != b && $0 != c && inTri(r[$0], r[a], r[b], r[c]) }) { continue }
                out += [a, b, c]
                idx.remove(at: i)
                clipped = true
                break
            }
            if !clipped { break }
        }
        if idx.count == 3 { out += idx } else if idx.count > 3 {
            for i in 1..<(idx.count - 1) { out += [idx[0], idx[i], idx[i + 1]] }
        }
        return out
    }

    /// Distance along the ray to where it first meets the lot's prism (0...h), or nil.
    /// A lot you're standing in only counts where you point down at its ground.
    static func hit(_ lot: CityLot, o: SIMD2<Float>, u0: Float, d: SIMD2<Float>, du: Float, h: Float, maxT: Float) -> Float? {
        var best: Float?
        func take(_ t: Float) { if t > 0.3, t < maxT, t < (best ?? .infinity) { best = t } }
        let standing = lot.rings.contains { contains($0, o) }
        for r in lot.rings {
            if !standing {
                for i in r.indices {
                    let a = r[i], e = r[(i + 1) % r.count] - a
                    let den = cross(d, e)
                    if abs(den) < 1e-6 { continue }
                    let w = a - o
                    let t = cross(w, e) / den, s = cross(w, d) / den
                    if s >= 0, s <= 1 {
                        let u = u0 + du * t
                        if u >= 0, u <= h { take(t) }
                    }
                }
            }
            if abs(du) > 1e-5 {
                for y in standing ? [Float(0)] : [Float(0), h] {
                    let t = (y - u0) / du
                    if t > 0.3, contains(r, o + d * t) { take(t) }
                }
            }
        }
        return best
    }
}

/// Meshes for the city layer. Local frame: x east, y up, z south (plan point (e, n) sits at (e, y, -n)).
enum CityModel {
    static func p3(_ p: SIMD2<Float>, _ y: Float) -> SIMD3<Float> { SIMD3(p.x, y, -p.y) }

    final class Builder {
        var pos: [SIMD3<Float>] = [], nor: [SIMD3<Float>] = [], idx: [UInt32] = []
        /// One triangle, wound so it faces along `n`.
        func tri(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ n: SIMD3<Float>) {
            let (p, q) = simd_dot(simd_cross(b - a, c - a), n) >= 0 ? (b, c) : (c, b)
            let base = UInt32(pos.count)
            pos += [a, p, q]
            nor += [n, n, n]
            idx += [base, base + 1, base + 2]
        }
        func mesh(_ name: String) -> MeshResource? {
            guard !idx.isEmpty else { return nil }
            var d = MeshDescriptor(name: name)
            d.positions = MeshBuffers.Positions(pos)
            d.normals = MeshBuffers.Normals(nor)
            d.primitives = .triangles(idx)
            return try? MeshResource.generate(from: [d])
        }
    }

    /// Every lot line as one flat ribbon mesh on the ground.
    static func lines(_ lots: [CityLot]) -> Entity {
        let b = Builder()
        let up = SIMD3<Float>(0, 1, 0), w: Float = 0.03, y: Float = 0.05
        for lot in lots {
            for r in lot.rings {
                for i in r.indices {
                    let a = r[i], c = r[(i + 1) % r.count]
                    let len = simd_distance(a, c)
                    guard len > 0.05 else { continue }
                    let u = (c - a) / len, s = SIMD2<Float>(-u.y, u.x) * w
                    let p0 = p3(a - s, y), p1 = p3(a + s, y), p2 = p3(c + s, y), q = p3(c - s, y)
                    b.tri(p0, p1, p2, up)
                    b.tri(p0, p2, q, up)
                }
            }
        }
        var m = UnlitMaterial(color: .white)
        m.blending = .transparent(opacity: .init(floatLiteral: 0.55))
        guard let mesh = b.mesh("lot-lines") else { return Entity() }
        return ModelEntity(mesh: mesh, materials: [m])
    }

    /// Toronto zoning-map colours, roughly: residential yellow, mixed-use red, employment purple,
    /// institutional blue, open space green, utility grey. Kitchener's zones fall into the same groups.
    static func colour(_ zone: String) -> UIColor {
        switch group(zone) {
        case "EXCLUDED": return UIColor(red: 1.0, green: 0.25, blue: 0.85, alpha: 1)   // outside 569-2013: magenta
        case "CR": return UIColor(red: 1.0, green: 0.30, blue: 0.35, alpha: 1)
        case "R": return UIColor(red: 1.0, green: 0.80, blue: 0.15, alpha: 1)
        case "E": return UIColor(red: 0.70, green: 0.40, blue: 1.0, alpha: 1)
        case "I": return UIColor(red: 0.30, green: 0.60, blue: 1.0, alpha: 1)
        case "O": return UIColor(red: 0.30, green: 0.85, blue: 0.40, alpha: 1)
        case "U": return UIColor(white: 0.7, alpha: 1)
        default: return UIColor(white: 1.0, alpha: 1)
        }
    }

    static let shaderLibrary: MTLLibrary? = MTLCreateSystemDefaultDevice()?.makeDefaultLibrary()

    /// See-through zone tint that fades out within a few metres of the camera (ZoneBlock.metal);
    /// a plain PhysicallyBasedMaterial if the shader isn't there.
    static func zoneMaterial(_ colour: UIColor, opacity: Float, emissive: Float,
                             cull: PhysicallyBasedMaterial.FaceCulling) -> RealityKit.Material {
        if let lib = shaderLibrary,
           var m = try? CustomMaterial(surfaceShader: CustomMaterial.SurfaceShader(named: "zoneBlockSurface", in: lib),
                                       lightingModel: .lit) {
            m.baseColor = .init(tint: colour)
            m.custom.value = SIMD4<Float>(0, 1000, 0, emissive)   // xyz = camera (set per frame), w = emissive
            m.blending = .transparent(opacity: .init(floatLiteral: opacity))
            m.faceCulling = cull
            return m
        }
        var m = PhysicallyBasedMaterial()
        m.baseColor = .init(tint: colour)
        m.emissiveColor = .init(color: colour)
        m.emissiveIntensity = emissive
        m.blending = .transparent(opacity: .init(floatLiteral: opacity))
        m.faceCulling = cull
        return m
    }

    /// Tells every fading zone material under `root` where the camera is (world space).
    static func setCamera(_ cam: SIMD3<Float>, under root: Entity) {
        for child in root.children {
            if let model = child as? ModelEntity, var comp = model.model {
                var changed = false
                comp.materials = comp.materials.map { (m: RealityKit.Material) -> RealityKit.Material in
                    guard var c = m as? CustomMaterial else { return m }
                    c.custom.value = SIMD4<Float>(cam.x, cam.y, cam.z, c.custom.value.w)
                    changed = true
                    return c
                }
                if changed { model.model = comp }
            }
            setCamera(cam, under: child)
        }
    }

    /// The colour group a zone falls in (one mesh per group for the zone blocks).
    /// Kitchener 2019-051: COM, MIX and SGA are commercial / mixed use, NHC and EUF natural heritage and
    /// floodplain; its older By-law 85-1 writes C-, MU-, D- (downtown), M- (industrial) and P- (open space).
    static func group(_ zone: String) -> String {
        let z = zone.uppercased()
        if z == "EXCLUDED" { return "EXCLUDED" }
        if z.hasPrefix("CR") || z == "CL" { return "CR" }
        for k in ["COM", "MIX", "SGA", "MU-", "C-", "D-"] where z.hasPrefix(k) { return "CR" }
        for k in ["NHC", "EUF", "P-"] where z.hasPrefix(k) { return "O" }
        if z.hasPrefix("M-") { return "E" }
        for k in ["R", "E", "I", "O", "U"] where z.hasPrefix(k) { return k }
        return "-"
    }

    /// Every lot as a faint block in its zone colour, lot outline raised to its height limit
    /// (a 0.3 m slab where there is no height overlay). One mesh per colour group.
    static func blocks(_ lots: [CityLot]) -> Entity {
        let root = Entity()
        var builders: [String: Builder] = [:]
        for lot in lots {
            let key = group(lot.zone)
            let b = builders[key] ?? Builder()
            builders[key] = b
            for r in lot.rings { addPrism(b, r, height: lot.height ?? 0.3) }
        }
        let sort = ModelSortGroup(depthPass: nil)
        for (key, b) in builders {
            guard let mesh = b.mesh("blocks-\(key)") else { continue }
            let colour = colour(key)
            for (order, cull) in [(Int32(0), PhysicallyBasedMaterial.FaceCulling.front), (1, .back)] {
                let m = zoneMaterial(colour, opacity: 0.13, emissive: 0.35, cull: cull)
                let e = ModelEntity(mesh: mesh, materials: [m])
                e.components.set(ModelSortGroupComponent(group: sort, order: order))
                root.addChild(e)
            }
        }
        return root
    }

    /// Each addressed lot's address, standing on its front face. Toronto's parcel fabric has no
    /// road parcels, so an edge with no lot just outside it faces a street or lane; of those, the
    /// front is the one nearest the lot's address point (the City places those at the front).
    static func addressFaces(_ lots: [CityLot], neighbours: [CityLot]? = nil) -> Entity {
        let fronts = FrontFinder(neighbours ?? lots)
        let root = Entity()
        var white = UnlitMaterial(color: .white)
        white.blending = .transparent(opacity: .init(floatLiteral: 0.92))
        for lot in lots {
            guard !lot.street.isEmpty, let f = fronts.front(of: lot) else { continue }

            let mesh = MeshResource.generateText(lot.street, extrusionDepth: 0.01,
                                                 font: .systemFont(ofSize: 0.5, weight: .bold),
                                                 containerFrame: .zero, alignment: .center, lineBreakMode: .byTruncatingTail)
            let text = ModelEntity(mesh: mesh, materials: [white])
            text.position = -mesh.bounds.center
            let holder = Entity()
            holder.addChild(text)
            let width = simd_distance(f.a, f.b)
            let h = lot.height ?? 0.3
            let n = SIMD3<Float>(f.out.x, 0, -f.out.y)
            holder.position = p3((f.a + f.b) / 2 + f.out * 0.08, h > 2 ? min(h * 0.5, 3.5) : 0.9)
            holder.orientation = simd_quatf(angle: atan2(n.x, n.z), axis: SIMD3(0, 1, 0))
            holder.scale = SIMD3(repeating: min(1, 0.85 * width / max(mesh.bounds.extents.x, 0.01)))
            root.addChild(holder)
        }
        return root
    }

    /// The observed lot, bright: its zoning block and edges. Its zoning text goes to the screen
    /// card, not into the scene (David, 2026-11-28: a flat HUD reads better than a label in 3D).
    static func highlight(_ lot: CityLot) -> Entity {
        let root = Entity()
        let colour = colour(lot.zone)
        let h = max(lot.height ?? 0.3, 0.06)
        for r in lot.rings {
            if let mesh = prism(r, height: h) {
                let sort = ModelSortGroup(depthPass: nil)
                for (order, cull) in [(Int32(0), PhysicallyBasedMaterial.FaceCulling.front), (1, .back)] {
                    let m = zoneMaterial(colour, opacity: 0.42, emissive: 0.6, cull: cull)
                    let e = ModelEntity(mesh: mesh, materials: [m])
                    e.components.set(ModelSortGroupComponent(group: sort, order: order))
                    root.addChild(e)
                }
            }
            var edge = UnlitMaterial(color: colour)
            edge.blending = .transparent(opacity: .init(floatLiteral: 0.95))
            for i in r.indices {
                let a = p3(r[i], 0.06), b = p3(r[(i + 1) % r.count], 0.06)
                root.addChild(SiteModel.bar(a, b, 0.07, edge))
                root.addChild(SiteModel.bar(a + [0, h - 0.06, 0], b + [0, h - 0.06, 0], 0.05, edge))
                if r.count <= 24 { root.addChild(SiteModel.bar(a, a + [0, h - 0.06, 0], 0.04, edge)) }
            }
        }
        return root
    }

    /// A closed prism over the ring, 0...h, with proper caps for concave lots.
    /// A selected lot: a white pad on the ground with a bright outline, so an assembled site reads as
    /// one piece of land under the zoning blocks (David, 2026-11-29: Brock lots are too small for a
    /// fourplex alone, so sites are assembled from neighbours).
    static func selected(_ lot: CityLot) -> Entity {
        let root = Entity()
        let white = UIColor.white
        var edge = UnlitMaterial(color: white)
        edge.blending = .transparent(opacity: .init(floatLiteral: 0.95))
        for r in lot.rings {
            if let mesh = prism(r, height: 0.04) {
                root.addChild(ModelEntity(mesh: mesh, materials: [zoneMaterial(white, opacity: 0.3, emissive: 0.5, cull: .back)]))
            }
            for i in r.indices {
                root.addChild(SiteModel.bar(p3(r[i], 0.1), p3(r[(i + 1) % r.count], 0.1), 0.1, edge))
            }
        }
        return root
    }

    static func prism(_ ring: [SIMD2<Float>], height h: Float) -> MeshResource? {
        let b = Builder()
        addPrism(b, ring, height: h)
        return b.mesh("lot")
    }

    /// Adds a closed prism over the ring (0...h) to a builder.
    static func addPrism(_ b: Builder, _ ring: [SIMD2<Float>], height h: Float) {
        let r = Geo.clean(ring)
        guard r.count >= 3 else { return }
        let ccw = Geo.signedArea(r) > 0
        for i in r.indices {
            let a = r[i], c = r[(i + 1) % r.count]
            let e = c - a
            guard simd_length(e) > 1e-4 else { continue }
            let out2 = simd_normalize(ccw ? SIMD2(e.y, -e.x) : SIMD2(-e.y, e.x))
            let n = SIMD3<Float>(out2.x, 0, -out2.y)
            b.tri(p3(a, 0), p3(c, 0), p3(c, h), n)
            b.tri(p3(a, 0), p3(c, h), p3(a, h), n)
        }
        let t = Geo.triangulate(r)
        var i = 0
        while i + 2 < t.count {
            let a = r[t[i]], c = r[t[i + 1]], d = r[t[i + 2]]
            b.tri(p3(a, h), p3(c, h), p3(d, h), SIMD3(0, 1, 0))
            b.tri(p3(a, 0), p3(c, 0), p3(d, 0), SIMD3(0, -1, 0))
            i += 3
        }
    }
}

/// A lot's front edge (metres, x east, y north) and its outward normal, toward the street.
struct FrontEdge {
    let a: SIMD2<Float>
    let b: SIMD2<Float>
    let out: SIMD2<Float>
    var mid: SIMD2<Float> { (a + b) / 2 }
}

/// Finds lots' front edges. Toronto's parcel fabric has no road parcels, so an edge with no lot just
/// outside it faces a street or lane; of those, the front is the one nearest the lot's address point
/// (the City places those at the front), else the longest.
struct FrontFinder {
    let others: [CityLot]
    private let boxes: [(SIMD2<Float>, SIMD2<Float>)]

    init(_ others: [CityLot]) {
        self.others = others
        boxes = others.map { lot in
            let pts = lot.rings.flatMap { $0 }
            return (pts.reduce(SIMD2<Float>(repeating: .infinity)) { simd_min($0, $1) },
                    pts.reduce(SIMD2<Float>(repeating: -.infinity)) { simd_max($0, $1) })
        }
    }

    private func inAnotherLot(_ q: SIMD2<Float>, _ id: Int) -> Bool {
        for (j, lot) in others.enumerated() where lot.id != id {
            let (lo, hi) = boxes[j]
            if q.x < lo.x || q.y < lo.y || q.x > hi.x || q.y > hi.y { continue }
            if lot.rings.contains(where: { Geo.contains($0, q) }) { return true }
        }
        return false
    }

    private static func distance(_ q: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
        let e = b - a
        let t = max(0, min(1, simd_dot(q - a, e) / max(simd_dot(e, e), 1e-6)))
        return simd_distance(q, a + e * t)
    }

    func front(of lot: CityLot) -> FrontEdge? {
        guard let ring = lot.rings.max(by: { Geo.area($0) < Geo.area($1) }).map(Geo.clean), ring.count >= 3 else { return nil }
        let ccw = Geo.signedArea(ring) > 0
        var edges: [(edge: FrontEdge, open: Bool)] = []
        for i in ring.indices {
            let a = ring[i], b = ring[(i + 1) % ring.count], e = b - a
            guard simd_length(e) > 2 else { continue }
            let out = simd_normalize(ccw ? SIMD2(e.y, -e.x) : SIMD2(-e.y, e.x))
            edges.append((FrontEdge(a: a, b: b, out: out), !inAnotherLot((a + b) / 2 + out * 1.5, lot.id)))
        }
        let open = edges.filter { $0.open }
        let pool = (open.isEmpty ? edges : open).map { $0.edge }
        if let q = lot.addressPoint {
            return pool.min { Self.distance(q, $0.a, $0.b) < Self.distance(q, $1.a, $1.b) }
        }
        return pool.max { simd_distance($0.a, $0.b) < simd_distance($1.a, $1.b) }
    }
}

/// Loads the lots around the phone, places them by Apple location anchors (or GPS + compass),
/// and highlights whichever lot the phone is pointing at.
final class CityLayer: NSObject, CLLocationManagerDelegate {
    weak var arView: ARView?
    var onStatus: ((String) -> Void)?
    var onPoint: ((String) -> Void)?
    /// The observed lot for the screen card: its lines (address, zoning, height, distance) and colour.
    var onCard: (([String], UIColor?) -> Void)?
    /// The placement badge: text and level (0 waiting, 1 localizing, 2 localized, 3 approximate, 4 failed).
    var onBadge: ((String, Int) -> Void)?
    let radius: Double = 100
    static let reach: Float = 150
    static let phoneHeight: Float = 1.4
    var linesVisible = true {
        didSet { if linesVisible != oldValue { chunks.forEach { $0.lines.isEnabled = linesVisible } } }
    }
    var blocksVisible = true {
        didSet { if blocksVisible != oldValue { chunks.forEach { $0.blocks.isEnabled = blocksVisible } } }
    }
    /// Walk this far (AR tracking, in metres) from the last load and the lots around you are topped up;
    /// chunks farther than `dropAt` are let go (David, 2026-11-28: the 100 m should move with me).
    static let topUpEvery: Float = 35
    static let dropAt: Float = 250

    /// One load's worth of NEW lots, drawn as one group, dropped as one group.
    private struct Chunk {
        let entity: Entity
        let lines: Entity
        var blocks: Entity
        let ids: Set<Int>
        let centre: SIMD2<Float>
    }
    private var chunks: [Chunk] = []
    /// Holds a building test-fitted on a lot (FitLayer), in the lots' frame; emptied when the origin changes.
    let fitHolder = Entity()
    /// Lots under the FIT building. Their zoning blocks and address faces step aside, so the building
    /// shows in its own colours instead of through a tinted block (David, 2026-11-29: the yellow R block
    /// turned the fourplex olive). The rest of the street keeps its colours for context.
    private var underFit: Set<Int> = []

    /// One chunk's zoning blocks with their address faces.
    private func blocksEntity(_ shown: [CityLot]) -> Entity {
        let b = CityModel.blocks(shown)
        b.addChild(CityModel.addressFaces(shown, neighbours: lots))
        b.isEnabled = blocksVisible
        return b
    }

    /// The FIT building's footprint (lots' frame, x east / y north), or nil when it is taken away.
    /// A lot is under it when any point of a grid laid over the footprint (inset a little, so a
    /// neighbour the wall only grazes keeps its block) falls inside one of the lot's rings.
    func hideUnder(_ footprint: [SIMD2<Float>]?) {
        var ids = Set<Int>()
        if let f = footprint, f.count == 4 {
            let n = 12
            var samples: [SIMD2<Float>] = []
            for i in 0...n {
                for j in 0...n {
                    let u = 0.04 + 0.92 * Float(i) / Float(n), v = 0.04 + 0.92 * Float(j) / Float(n)
                    let a = f[0] + (f[1] - f[0]) * u, b = f[3] + (f[2] - f[3]) * u
                    samples.append(a + (b - a) * v)
                }
            }
            for lot in lots where lot.rings.contains(where: { r in samples.contains { Geo.contains(r, $0) } }) {
                ids.insert(lot.id)
            }
        }
        guard ids != underFit else { return }
        let changed = ids.symmetricDifference(underFit)
        underFit = ids
        for i in chunks.indices where !chunks[i].ids.isDisjoint(with: changed) {
            let shown = lots.filter { chunks[i].ids.contains($0.id) && !ids.contains($0.id) }
            chunks[i].blocks.removeFromParent()
            let b = blocksEntity(shown)
            chunks[i].entity.addChild(b)
            chunks[i].blocks = b
        }
        lastFadeCamera = SIMD3<Float>(repeating: .infinity)   // the near fade re-reaches the new blocks
        // the pointed lot is picked afresh next frame, so its highlight goes or comes back to match
        if let i = pointed, changed.contains(lots[i].id) { highlight?.removeFromParent(); highlight = nil; pointed = nil }
    }

    /// SELECT / DESELECT: lots assembled into one site for FIT. Kept as copies (not indices), so the
    /// selection survives lots loading and dropping as you walk; cleared when the origin changes.
    private var selection: [CityLot] = []
    private let selectionMarks = Entity()
    /// One line for the screen: the assembled site, or "" when nothing is selected.
    var onSelection: ((String, Int) -> Void)?

    // NIGHT and PINS: placing the lots by hand when Apple can't see the street (David, 2026-11-28:
    // "the sync wasn't working very good at night"). See the PINS section below for the reasoning.
    enum PinStep { case none, overlay, world }
    private(set) var pinStep = PinStep.none
    /// Each pin: the same spot on the drawing (root frame, i.e. lot metres) and in the street (anchor frame).
    private var pins: [(map: SIMD3<Float>, real: SIMD3<Float>)] = []
    private var pendingMap: SIMD3<Float>?
    private let pinMarks = Entity()
    private var pendingMark: Entity?
    /// Prompt for the screen, the step, and how many pins hold.
    var onPin: ((String, PinStep, Int) -> Void)?
    /// true in NIGHT (GPS + compass), false with Apple localization.
    var onNight: ((Bool) -> Void)?
    private var geoStartedAt: CFTimeInterval = 0
    private var geoBadgeBase = ("", 0)
    /// ARKit's ambient light estimate, lumens (about 1000 = a well-lit scene). Shown on the HUD so the
    /// dark threshold can be calibrated on a night walk.
    private var ambient: Float?
    private var lastLightText: CFTimeInterval = 0
    /// A guess, to calibrate: below this the badge says "too dark" rather than "not localized yet".
    static let darkLumens: Float = 350
    /// Apple gets this long to localize before the badge offers NIGHT.
    static let offerNightAfter: CFTimeInterval = 30
    var onReset: (() -> Void)?
    private var lastFadeCamera = SIMD3<Float>(repeating: .infinity)
    private var lastLoadAt: SIMD2<Float>?

    private let location = CLLocationManager()
    private var running = false
    private var mode = ""          // "geo" or "compass", once known
    private var placeText = ""
    /// Apple location anchors say "localized". Until then the lots sit where GPS guessed, metres off,
    /// so nothing is picked (David, 2026-11-28: the porch picked the neighbours before localizing).
    private(set) var localized = false
    private var countText = ""
    private var origin: CLLocationCoordinate2D?
    private var bestFix: CLLocation?
    private var compassAccuracy = Double.infinity
    private var lots: [CityLot] = []
    private var anchor: AnchorEntity?
    private var geoAnchor: ARGeoAnchor?
    private var root: Entity?
    private var highlight: Entity?
    private var pointed: Int?
    private var pointedT: Float = 0
    private var fetching = false
    private var failedAt: CFTimeInterval = -100
    private var generation = 0
    private var lastTick: CFTimeInterval = 0
    private var lastPointText: CFTimeInterval = 0

    func start() {
        guard let arView, !running else { return }
        running = true
        generation += 1
        mode = ""; placeText = "checking Apple location anchors…"; countText = "waiting for GPS"
        localized = false
        badge("WAITING FOR GPS", 0)
        lots = []; origin = nil; bestFix = nil; pointed = nil
        arView.environment.sceneUnderstanding.options.remove(.occlusion)
        location.delegate = self
        location.desiredAccuracy = kCLLocationAccuracyBest
        location.requestWhenInUseAuthorization()
        location.startUpdatingLocation()
        checkSiteAnchors()
        refreshStatus()
        onPoint?("nothing yet")
        guard ARGeoTrackingConfiguration.isSupported else { startCompass("no geo tracking on this phone"); return }
        ARGeoTrackingConfiguration.checkAvailability { available, _ in
            DispatchQueue.main.async {
                guard self.running else { return }
                if available { self.startGeo() } else { self.startCompass("Apple has no location anchors here") }
            }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        generation += 1
        fetching = false
        location.stopUpdatingLocation()
        removeAnchor()
        lots = []
        mode = ""
    }

    /// Start over from here: a fresh Apple localization (a new match against its street imagery;
    /// there is no API to ask for a re-match) and the lots reloaded around the phone.
    func resync() {
        guard running, let fix = bestFix else { return }
        checkSiteAnchors()
        removeAnchor()
        lots = []; origin = nil
        generation += 1
        fetching = false
        if mode == "geo" { startGeo() }
        fetch(around: fix.coordinate)
    }

    /// Load again around where the phone is now.
    func reload() {
        guard running, !fetching, let fix = bestFix else { return }
        fetch(around: fix.coordinate)
    }

    private func status(_ s: String) { DispatchQueue.main.async { self.onStatus?(s) } }

    private var lastBadge = ""
    private func badge(_ text: String, _ level: Int) {
        guard text != lastBadge else { return }
        lastBadge = text
        DispatchQueue.main.async { self.onBadge?(text, level) }
    }

    private func refreshStatus() {
        let light = ambient.map { String(format: " · light %.0f lm", $0) } ?? ""
        let pinned = pins.isEmpty ? "" : " · \(pins.count) pin\(pins.count == 1 ? "" : "s")"
        let city = (origin ?? bestFix?.coordinate).map { CityRegion.at($0).rawValue } ?? "CITY"
        let site = siteAnchors.isEmpty ? "" : "\n\(siteAnchors)"   // its own line in the HUD
        status("\(city) · \(placeText)\(pinned) · \(countText)\(light)\(site)")
    }

    /// Whether Apple has location anchors at the Kitchener site, asked once from wherever the phone is, so it
    /// is known before the drive (2026-12-07). Apple's list of
    /// anchor cities is short outside the US; without them CITY there runs on 🌙 NIGHT + 📌 PIN.
    static let kitchenerSite = CLLocationCoordinate2D(latitude: 43.46, longitude: -80.49)   // the neighbourhood, not a lot: this repo is public
    private var siteAnchors = ""
    private var siteAnswered = false
    private func checkSiteAnchors() {
        guard !siteAnswered else { return }
        guard ARGeoTrackingConfiguration.isSupported else {
            siteAnchors = "Kitchener anchors: this phone has no geo tracking"; siteAnswered = true; return
        }
        siteAnchors = "Kitchener anchors: asking Apple…"
        ARGeoTrackingConfiguration.checkAvailability(at: Self.kitchenerSite) { available, error in
            DispatchQueue.main.async {
                if let error {
                    // Shown, not hidden; asked again on the next CITY start or RESYNC.
                    self.siteAnchors = "Kitchener anchors: Apple didn't answer (\(error.localizedDescription))"
                    appLog.info("Kitchener anchor check failed: \(error.localizedDescription, privacy: .public)")
                } else {
                    self.siteAnswered = true
                    self.siteAnchors = available ? "Kitchener anchors: YES" : "Kitchener anchors: NO (NIGHT + PIN there)"
                    appLog.info("\(self.siteAnchors, privacy: .public)")
                }
                self.refreshStatus()
            }
        }
    }

    private func startGeo() {
        guard let arView else { return }
        mode = "geo"
        localized = false
        geoStartedAt = CACurrentMediaTime()
        onNight?(false)
        let config = ARGeoTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        placeText = "Apple anchor, initializing…"
        badge("LOCALIZING… point at the buildings", 1)
        refreshStatus()
        placeAnchor()
    }

    private func startCompass(_ reason: String) {
        guard let arView else { return }
        mode = "compass"
        onNight?(true)
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]
        config.worldAlignment = .gravityAndHeading
        // LiDAR depth works without light, so a pin's street tap can be measured in the dark
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { config.frameSemantics.insert(.sceneDepth) }
        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        placeText = "GPS + compass (\(reason))"
        badge("APPROXIMATE · GPS + compass", 3)
        refreshStatus()
        placeAnchor()
    }

    func geoTrackingChanged(_ s: ARGeoTrackingStatus) {
        guard running, mode == "geo" else { return }
        let state: String
        switch s.state {
        case .localized: state = "localized ✓"
        case .localizing: state = "localizing… point at the buildings"
        case .initializing: state = "initializing…"
        case .notAvailable: state = "not available"
        @unknown default: state = "?"
        }
        let acc: String
        switch s.accuracy {
        case .high: acc = "high"
        case .medium: acc = "medium"
        case .low: acc = "low"
        default: acc = "—"
        }
        placeText = "Apple anchor \(state) · accuracy \(acc)"
        localized = s.state == .localized
        let hint: String
        switch s.stateReason {
        case .devicePointedTooLow: hint = "point the phone up at the buildings"
        case .visualLocalizationFailed: hint = "can't match the street yet: face the buildings"
        case .worldTrackingUnstable: hint = "hold the phone steadier"
        case .geoDataNotLoaded: hint = "loading Apple's street data"
        case .waitingForLocation: hint = "waiting for GPS"
        case .needLocationPermissions: hint = "needs location permission"
        default: hint = "point at the buildings"
        }
        switch s.state {
        case .localized where s.accuracy == .low:
            geoBadgeBase = ("LOCALIZED · accuracy low: face the house fronts, RESYNC, or 📌 PIN", 2)
        case .localized: geoBadgeBase = ("LOCALIZED ✓ · accuracy \(acc)", 2)
        case .notAvailable: geoBadgeBase = ("NO APPLE ANCHORS HERE · 🌙 NIGHT places by GPS + compass", 4)
        default: geoBadgeBase = ("LOCALIZING… \(hint)", 1)
        }
        updateGeoBadge()
        refreshStatus()
    }

    /// Apple's own state, or, once it has had `offerNightAfter` seconds and still not localized, the
    /// NIGHT offer (saying "too dark" when the light estimate is low).
    private func updateGeoBadge() {
        guard mode == "geo" else { return }
        var (text, level) = geoBadgeBase
        if text.isEmpty { return }
        if !localized && CACurrentMediaTime() - geoStartedAt > Self.offerNightAfter {
            let dark = (ambient ?? 1000) < Self.darkLumens
            text = (dark ? "TOO DARK FOR APPLE'S MATCH" : "NOT LOCALIZED YET") + " · tap 🌙 NIGHT, then 📌 PIN"
            level = 3
        }
        badge(text, level)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard running, let fix = locations.last, fix.horizontalAccuracy > 0 else { return }
        if let best = bestFix, fix.horizontalAccuracy > best.horizontalAccuracy, fix.timestamp.timeIntervalSince(best.timestamp) < 10 {
            // keep the sharper fix from a moment ago
        } else {
            bestFix = fix
        }
        let now = CACurrentMediaTime()
        if !fetching, fix.horizontalAccuracy <= 30, now - failedAt > 10 {
            if origin == nil { fetch(around: fix.coordinate) }
        }
        if origin == nil && !fetching {
            countText = "waiting for GPS (±\(Int(fix.horizontalAccuracy)) m)"
            refreshStatus()
        }
        if mode == "compass" { compassPlace(fix) }
    }

    private func fetch(around c: CLLocationCoordinate2D) {
        fetching = true
        let gen = generation
        countText = "loading lots and zoning within \(Int(radius)) m…"
        refreshStatus()
        let r = radius
        Task {
            do {
                let lots = try await CityData.load(around: c, radius: r)
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    self.fetching = false
                    self.install(lots, origin: c)
                }
            } catch {
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    self.fetching = false
                    self.failedAt = CACurrentMediaTime()
                    self.countText = "couldn't load the City's map (\(error.localizedDescription)), retrying"
                    self.refreshStatus()
                }
            }
        }
    }

    private func install(_ lots: [CityLot], origin c: CLLocationCoordinate2D) {
        self.lots = lots
        origin = c
        let zoned = lots.filter { $0.height != nil }.count
        countText = "\(lots.count) lots within \(Int(radius)) m (\(zoned) with a height) · follows you"
        refreshStatus()
        placeAnchor()
    }

    private func removeAnchor() {
        if let anchor { arView?.scene.removeAnchor(anchor) }
        if let geoAnchor { arView?.session.remove(anchor: geoAnchor) }
        anchor = nil; geoAnchor = nil; root = nil; chunks = []; lastLoadAt = nil; highlight = nil; pointed = nil
        fitHolder.removeFromParent()
        onReset?()
        pins = []; pendingMap = nil; pinStep = .none
        selection = []; selectionMarks.children.removeAll(); selectionMarks.removeFromParent()
        underFit = []
        selectionChanged()
        pinMarks.children.removeAll(); pinMarks.removeFromParent(); pendingMark = nil
        pinSay("", .none)
        card([], nil)
    }

    /// Builds the lot lines under a fresh anchor at the load origin, once both the data and the tracking mode are ready.
    private func placeAnchor() {
        guard let arView, let origin, !lots.isEmpty, !mode.isEmpty else { return }
        removeAnchor()
        let r = Entity()
        root = r
        r.addChild(fitHolder)
        r.addChild(pinMarks)
        r.addChild(selectionMarks)
        addChunk(lots)
        lastLoadAt = SIMD2<Float>(0, 0)   // the first load was centred on the origin
        if mode == "geo" {
            let ga = ARGeoAnchor(coordinate: origin)
            arView.session.add(anchor: ga)
            let a = AnchorEntity(anchor: ga)
            a.addChild(r)
            arView.scene.addAnchor(a)
            geoAnchor = ga; anchor = a
        } else {
            let a = AnchorEntity(world: SIMD3<Float>(0, 0, 0))
            a.addChild(r)
            arView.scene.addAnchor(a)
            anchor = a
            compassAccuracy = .infinity
            if let f = bestFix { compassPlace(f) }
        }
        onPoint?("aim the phone at a lot")
    }

    /// Draws `fresh` lots as one chunk; open edges for their address faces are tested against every loaded lot.
    private func addChunk(_ fresh: [CityLot]) {
        guard let root, !fresh.isEmpty else { return }
        let e = Entity()
        let l = CityModel.lines(fresh)
        l.isEnabled = linesVisible
        let b = blocksEntity(fresh.filter { !underFit.contains($0.id) })
        e.addChild(l)
        e.addChild(b)
        root.addChild(e)
        lastFadeCamera = SIMD3<Float>(repeating: .infinity)
        let centre = fresh.map { $0.point }.reduce(SIMD2<Float>(0, 0), +) / Float(fresh.count)
        chunks.append(Chunk(entity: e, lines: l, blocks: b, ids: Set(fresh.map { $0.id }), centre: centre))
    }

    /// Loads the lots around `p` (metres from the origin) and adds the ones not already here;
    /// lets go of chunks left far behind.
    private func topUp(at p: SIMD2<Float>) {
        guard let origin else { return }
        fetching = true
        let gen = generation
        let k = CityData.metresPerDegree(origin.latitude)
        let c = CLLocationCoordinate2D(latitude: origin.latitude + Double(p.y) / k.lat,
                                       longitude: origin.longitude + Double(p.x) / k.lon)
        let r = radius
        Task {
            do {
                let got = try await CityData.load(around: c, radius: r, origin: origin)
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    self.fetching = false
                    self.lastLoadAt = p
                    self.merge(got, phone: p)
                }
            } catch {
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    self.fetching = false
                    self.failedAt = CACurrentMediaTime()
                    self.countText = "\(self.lots.count) lots · couldn't load more (\(error.localizedDescription)), retrying"
                    self.refreshStatus()
                }
            }
        }
    }

    private func merge(_ got: [CityLot], phone p: SIMD2<Float>) {
        var dropped = Set<Int>()
        chunks.removeAll { c in
            guard simd_distance(c.centre, p) > Self.dropAt else { return false }
            c.entity.removeFromParent()
            dropped.formUnion(c.ids)
            return true
        }
        let known = Set(lots.map { $0.id })
        let fresh = got.filter { !known.contains($0.id) }
        if !dropped.isEmpty || !fresh.isEmpty {
            // the lot list changes, so the observed lot's index does too: let tick() pick it again
            highlight?.removeFromParent(); highlight = nil; pointed = nil
        }
        if !dropped.isEmpty { lots.removeAll { dropped.contains($0.id) } }
        lots += fresh
        addChunk(fresh)
        countText = "\(lots.count) lots around you · +\(fresh.count) new, \(dropped.count) let go"
        refreshStatus()
    }

    /// GPS + compass: put the origin where the best fix so far says it is, relative to the phone.
    private func compassPlace(_ fix: CLLocation) {
        // pins outrank GPS: once the lots are pinned to the street, a better fix mustn't drag them off
        guard pins.isEmpty, let anchor, let origin, let cam = arView?.session.currentFrame?.camera.transform,
              fix.horizontalAccuracy < compassAccuracy * 0.8 else { return }
        compassAccuracy = fix.horizontalAccuracy
        let k = CityData.metresPerDegree(fix.coordinate.latitude)
        let e = Float((origin.longitude - fix.coordinate.longitude) * k.lon)
        let n = Float((origin.latitude - fix.coordinate.latitude) * k.lat)
        let phone = SIMD3<Float>(cam.columns.3.x, cam.columns.3.y, cam.columns.3.z)
        anchor.position = phone + SIMD3<Float>(e, -Self.phoneHeight, -n)
        placeText = "GPS ±\(Int(fix.horizontalAccuracy)) m + compass"
        badge("APPROXIMATE · GPS ±\(Int(fix.horizontalAccuracy)) m + compass", 3)
        refreshStatus()
    }

    /// Each frame: cast the phone's line of sight through the lots and highlight the first one it meets.
    func tick(camera: simd_float4x4, light: Float? = nil) {
        guard running, anchor != nil, let root, !lots.isEmpty else { return }
        let o = SIMD3<Float>(camera.columns.3.x, camera.columns.3.y, camera.columns.3.z)
        let d = -SIMD3<Float>(camera.columns.2.x, camera.columns.2.y, camera.columns.2.z)
        // the lots' own frame: the anchor, plus any correction the pins put on root
        let lo = root.convert(position: o, from: nil)
        let ld = simd_normalize(root.convert(direction: d, from: nil))
        let now = CACurrentMediaTime()
        if let light { ambient = light }
        if now - lastLightText > 2 {
            lastLightText = now
            refreshStatus()
            updateGeoBadge()
        }
        if simd_distance(o, lastFadeCamera) > 0.25 {
            lastFadeCamera = o
            for c in chunks { CityModel.setCamera(o, under: c.blocks) }
            if let highlight { CityModel.setCamera(o, under: highlight) }
        }
        guard now - lastTick > 0.1 else { return }
        lastTick = now

        if mode == "geo" && !localized {
            updateGeoBadge()
            if pointed != nil { highlight?.removeFromParent(); highlight = nil; pointed = nil; card([], nil) }
            if now - lastPointText > 0.5 {
                lastPointText = now
                DispatchQueue.main.async { self.onPoint?("waiting for Apple to localize (point at the buildings)") }
            }
            return
        }
        let o2 = SIMD2<Float>(lo.x, -lo.z), d2 = SIMD2<Float>(ld.x, -ld.z)
        if !fetching, let last = lastLoadAt, simd_distance(o2, last) > Self.topUpEvery, now - failedAt > 10 {
            topUp(at: o2)
        }
        var best: (i: Int, t: Float)?
        for (i, lot) in lots.enumerated() {
            let h = max(lot.height ?? 10, 4)
            if let t = Geo.hit(lot, o: o2, u0: lo.y, d: d2, du: ld.y, h: h, maxT: best?.t ?? Self.reach) {
                best = (i, t)
            }
        }
        if best?.i != pointed {
            pointed = best?.i
            highlight?.removeFromParent(); highlight = nil
            if let i = pointed {
                if !underFit.contains(lots[i].id) {   // no bright block over the FIT building; the card still shows
                    let h = CityModel.highlight(lots[i])
                    CityModel.setCamera(o, under: h)
                    root.addChild(h)
                    highlight = h
                }
            } else {
                card([], nil)
            }
            lastPointText = 0
        }
        if let b = best { pointedT = b.t }
        if now - lastPointText > 0.5 {
            lastPointText = now
            let text = pointed.map { String(format: "%@ · %.0f m", lots[$0].label, pointedT) } ?? "nothing (aim at a lot within \(Int(Self.reach)) m)"
            DispatchQueue.main.async { self.onPoint?(text) }
            if let i = pointed {
                card(lots[i].lines + [String(format: "%.0f m away", pointedT)], CityModel.colour(lots[i].zone))
            }
        }
    }

    // MARK: NIGHT and PINS
    //
    // Why Apple's localization fails at night: LOCALIZED comes from matching the camera image against
    // Apple's street imagery, which was captured in daylight. After dark there is less to see, and what
    // the camera does see (lit windows, glare, a black sky where the rooflines were) doesn't look like
    // the reference, so it localizes slowly, at low accuracy, or not at all. GPS alone is 5-10 m out.
    //
    // NIGHT falls back to GPS + compass (world tracking aligned to gravity and heading). That leaves two
    // separate errors, and each pin fixes one:
    //   - position: GPS is off by metres. PIN 1 (one known spot) moves the lots onto it, and sets the
    //     ground height from the real ground.
    //   - heading: the compass is off by degrees, worst near cars and steel. PIN 2 (a second spot, 5 m+
    //     from the first) turns the lots about pin 1 until the line between the pins matches.
    // Two pins are the least that pin a rigid map to the street; a third adds nothing this model can use.
    //
    // What to pin: a LOT CORNER, because the lot lines are what's drawn. Toronto's fences and hedges
    // mostly run on lot lines, and the front lot line usually sits at the back of the sidewalk, so a
    // fence end at the sidewalk is the best corner you can find in the dark. A tap on the drawing snaps
    // to the nearest corner (or else lot line) within 2 m.
    //
    // Measuring the street spot without light: a tap on the camera view is raycast against what ARKit
    // knows (LiDAR depth needs no light). If nothing is found there, walk to the spot and press I'M
    // HERE: the phone's own position, which the motion tracking knows to centimetres over short walks.
    //
    // Pins correct `root` inside the anchor; once pinned, GPS stops moving the anchor (a fix "improving"
    // from 8 m to 5 m would otherwise pull the lots off the street you pinned them to). RESYNC and
    // leaving NIGHT drop the pins. With Apple localized at low accuracy pins also work, but Apple keeps
    // refining its anchor underneath, so they hold best in NIGHT.

    private func pinSay(_ text: String, _ step: PinStep) {
        pinStep = step
        let count = pins.count
        DispatchQueue.main.async { self.onPin?(text, step, count) }
    }

    /// 🌙 NIGHT: place the lots by GPS + compass (the lots already loaded stay); pins do the rest.
    func night() {
        guard running else { return }
        guard mode != "compass" else { return pinSay("already in NIGHT · 📌 PIN a lot corner", .none) }
        startCompass("night: by hand")
        pinSay("NIGHT · lots placed by GPS + compass · now 📌 PIN a lot corner you can find", .none)
    }

    /// Back from NIGHT to Apple localization, starting over from here.
    func apple() {
        guard running, mode == "compass" else { return }
        removeAnchor()
        lots = []; origin = nil
        generation += 1
        fetching = false
        startGeo()
        if let fix = bestFix { fetch(around: fix.coordinate) }
    }

    /// 📌 PIN: step 1, tap the drawing.
    func beginPin() {
        guard running, root != nil, !lots.isEmpty else { return pinSay("no lots yet", .none) }
        if mode == "geo" && !localized { return pinSay("Apple hasn't localized here: tap 🌙 NIGHT first, then 📌 PIN", .none) }
        if pins.count >= 2 {
            // a fresh pair, starting from the fit the last pair left
            pins = []
            pinMarks.children.removeAll()
        }
        pinStep = .overlay
        pinSay("PIN \(pins.count + 1): tap a LOT CORNER on the drawing that you can find in the street (a fence end at the sidewalk is best)", .overlay)
    }

    func cancelPin() {
        pendingMap = nil
        pendingMark?.removeFromParent(); pendingMark = nil
        pinSay(pins.isEmpty ? "" : "\(pins.count) pin\(pins.count == 1 ? "" : "s") holding", .none)
    }

    /// Drops the pins: the lots go back to where GPS + compass (or Apple) put them.
    func clearPins() {
        cancelPin()
        pins = []
        pinMarks.children.removeAll()
        root?.transform = .identity
        compassAccuracy = .infinity
        if mode == "compass", let f = bestFix { compassPlace(f) }
        pinSay("pins cleared", .none)
        refreshStatus()
    }

    /// A tap on the screen while pinning: step 1 picks the spot on the drawing, step 2 the spot in the street.
    func pinTap(at p: CGPoint) {
        guard let arView, let root, let ray = arView.ray(through: p) else { return }
        switch pinStep {
        case .none:
            return
        case .overlay:
            let o = root.convert(position: ray.origin, from: nil)
            let d = root.convert(direction: ray.direction, from: nil)
            guard d.y < -0.02 else { return pinSay("tap lower: on the ground, where the lot lines are drawn", .overlay) }
            let g = o + d * (-o.y / d.y)
            let (q, what) = snap(SIMD2(g.x, -g.z))
            if let first = pins.first, pins.count == 1,
               simd_distance(SIMD2(first.map.x, first.map.z), SIMD2(q.x, -q.y)) < 5 {
                return pinSay("PIN 2 must be 5 m or more from pin 1 (to fix the heading): tap a farther corner", .overlay)
            }
            pendingMap = CityModel.p3(q, 0)
            pendingMark?.removeFromParent()
            let m = Self.pinMark(UIColor.systemYellow)
            m.position = CityModel.p3(q, 0)
            pinMarks.addChild(m)
            pendingMark = m
            pinSay("PIN \(pins.count + 1) on the \(what) (yellow) · now tap THAT SPOT in the camera, or walk to it and press I'M HERE", .world)
        case .world:
            let hits = arView.raycast(from: p, allowing: .estimatedPlane, alignment: .any)
            guard let hit = hits.first else {
                return pinSay("no depth there: tap the spot again, a bit closer, or walk to it and press I'M HERE", .world)
            }
            let c = hit.worldTransform.columns.3
            setPin(real: SIMD3(c.x, c.y, c.z), how: "tapped")
        }
    }

    /// I'M HERE: the street spot is under the phone (motion tracking knows where the phone is, even in the dark).
    func pinHere() {
        guard pinStep == .world, let arView, let cam = arView.session.currentFrame?.camera.transform else { return }
        let phone = SIMD3<Float>(cam.columns.3.x, cam.columns.3.y, cam.columns.3.z)
        // the ground under the phone if ARKit has it, else the usual holding height
        let down = ARRaycastQuery(origin: phone, direction: SIMD3(0, -1, 0), allowing: .estimatedPlane, alignment: .horizontal)
        let ground = arView.session.raycast(down).first.map { $0.worldTransform.columns.3.y } ?? (phone.y - Self.phoneHeight)
        setPin(real: SIMD3(phone.x, ground, phone.z), how: "stood on")
    }

    /// The nearest lot corner within 2 m of a ground point (lot metres), else the nearest point on a lot line within 2 m.
    private func snap(_ g: SIMD2<Float>) -> (SIMD2<Float>, String) {
        var corner: (SIMD2<Float>, Float)?
        var line: (SIMD2<Float>, Float)?
        for lot in lots {
            for ring in lot.rings {
                guard let f = ring.first, simd_distance(f, g) < 150 else { continue }
                for i in ring.indices {
                    let a = ring[i], b = ring[(i + 1) % ring.count]
                    let da = simd_distance(a, g)
                    if da < (corner?.1 ?? 2) { corner = (a, da) }
                    let e = b - a
                    let t = max(0, min(1, simd_dot(g - a, e) / max(simd_dot(e, e), 1e-6)))
                    let q = a + e * t, dq = simd_distance(q, g)
                    if dq < (line?.1 ?? 2) { line = (q, dq) }
                }
            }
        }
        if let c = corner { return (c.0, "lot corner") }
        if let l = line { return (l.0, "lot line") }
        return (g, "ground (no lot line within 2 m)")
    }

    private func setPin(real world: SIMD3<Float>, how: String) {
        guard let anchor, let root, let map = pendingMap else { return }
        let real = anchor.convert(position: world, from: nil)
        let before = root.transform
        pins.append((map, real))
        pendingMap = nil
        pendingMark?.removeFromParent(); pendingMark = nil
        let m = Self.pinMark(UIColor.systemGreen)
        m.position = map
        pinMarks.addChild(m)
        var text: String
        if pins.count == 1 {
            // keep the heading, move the lots so the drawn spot sits on the real one (height included)
            root.position = real - root.orientation.act(map)
            let moved = root.position - before.translation
            text = String(format: "PIN 1 %@ ✓ · lots moved %.1f m, ground %+.1f m · add PIN 2 at another corner 5 m+ away to fix the heading",
                          how, simd_length(SIMD2(moved.x, moved.z)), moved.y)
        } else {
            // turn about pin 1 until the line pin 1 → pin 2 on the drawing lies along the same line in the street
            let (m1, r1) = pins[0], (m2, r2) = pins[1]
            let a = m2 - m1, b = r2 - r1
            let theta = atan2(b.x, b.z) - atan2(a.x, a.z)
            let q = simd_quatf(angle: theta, axis: SIMD3(0, 1, 0))
            func yaw(_ r: simd_quatf) -> Float { let v = r.act(SIMD3(0, 0, 1)); return atan2(v.x, v.z) }
            var turned = (theta - yaw(before.rotation)) * 180 / .pi
            while turned > 180 { turned -= 360 }
            while turned < -180 { turned += 360 }
            root.orientation = q
            root.position = r1 - q.act(m1)
            let onMap = simd_length(SIMD2(a.x, a.z)), inStreet = simd_length(SIMD2(b.x, b.z))
            // the two lengths should agree; a big difference means one pin is on the wrong corner
            text = String(format: "PIN 2 %@ ✓ · heading corrected %.1f° · pins %.1f m apart on the map, %.1f m in the street%@",
                          how, abs(turned), onMap, inStreet,
                          abs(onMap - inStreet) > 1.5 ? " · that's off: one pin may be on the wrong corner" : "")
        }
        // the lot list hasn't changed, but where it sits has: let tick() pick again
        highlight?.removeFromParent(); highlight = nil; pointed = nil
        lastFadeCamera = SIMD3<Float>(repeating: .infinity)
        pinSay(text, .none)
        refreshStatus()
    }

    /// A pin in the drawing: a thin 3 m pole with a ball on top, unlit so it reads at night.
    private static func pinMark(_ colour: UIColor) -> Entity {
        let e = Entity()
        let mat = UnlitMaterial(color: colour)
        let pole = ModelEntity(mesh: .generateBox(size: SIMD3(0.05, 3, 0.05)), materials: [mat])
        pole.position.y = 1.5
        let ball = ModelEntity(mesh: .generateSphere(radius: 0.15), materials: [mat])
        ball.position.y = 3
        e.addChild(pole)
        e.addChild(ball)
        return e
    }

    // MARK: SELECT / DESELECT, assembling a site
    //
    // Brock's lots (about 5-7 m wide) are too narrow for an 8.1 m fourplex, so the test is whether two
    // or three neighbours together could take one. A site's front is assembled from its lots' front
    // edges: the street direction is their length-weighted mean normal, the frontage runs from the
    // first lot's outer corner to the last one's along the street, and its line sits at the mean of
    // the edges (fronts on a block are nearly collinear; where one lot is set back, the mean splits it).

    private static func name(_ lot: CityLot) -> String {
        lot.street.isEmpty ? (lot.address.isEmpty ? "lot \(lot.id)" : lot.address) : lot.street
    }

    /// SELECT: add the lot the phone points at to the site.
    func select() {
        guard let i = pointed, i < lots.count else { return selectionSay("aim at a lot, then SELECT") }
        let lot = lots[i]
        guard !selection.contains(where: { $0.id == lot.id }) else { return selectionSay("\(Self.name(lot)) is already in the site") }
        selection.append(lot)
        let m = CityModel.selected(lot)
        m.name = "lot-\(lot.id)"
        selectionMarks.addChild(m)
        selectionChanged()
    }

    /// DESELECT: take the lot the phone points at out of the site (or, pointing at nothing, the last one added).
    func deselect() {
        var id: Int?
        if let i = pointed, i < lots.count, selection.contains(where: { $0.id == lots[i].id }) {
            id = lots[i].id
        } else if pointed == nil {
            id = selection.last?.id
        }
        guard let id else {
            return selectionSay(selection.isEmpty ? "nothing selected" : "that lot isn't in the site: aim at a white one")
        }
        selection.removeAll { $0.id == id }
        selectionMarks.children.first { $0.name == "lot-\(id)" }?.removeFromParent()
        selectionChanged()
    }

    func clearSelection() {
        selection = []
        selectionMarks.children.removeAll()
        selectionChanged()
    }

    private func selectionSay(_ text: String) {
        let n = selection.count
        DispatchQueue.main.async { self.onSelection?(text, n) }
    }

    private func selectionChanged() {
        guard !selection.isEmpty else { return selectionSay("") }
        let area = selection.reduce(Float(0)) { sum, lot in sum + (lot.rings.map(Geo.area).max() ?? 0) }
        var text = String(format: "SITE · %d lot%@ · %.0f m²", selection.count, selection.count == 1 ? "" : "s", area)
        if let s = assembled() { text += String(format: " · frontage %.1f m · depth %.0f m", s.frontage, s.depth) }
        selectionSay(text)
    }

    /// The selected lots as one site: its front edge (toward the street), frontage and depth.
    private func assembled() -> (front: FrontEdge, frontage: Float, depth: Float)? {
        let finder = FrontFinder(lots + selection.filter { s in !lots.contains { $0.id == s.id } })
        let fronts = selection.compactMap { finder.front(of: $0) }
        guard !fronts.isEmpty else { return nil }
        var nsum = SIMD2<Float>(0, 0)
        for f in fronts { nsum += f.out * simd_distance(f.a, f.b) }
        let n = simd_normalize(nsum)
        let t = SIMD2<Float>(-n.y, n.x)
        let ends = fronts.flatMap { [$0.a, $0.b] }
        let lo = ends.map { simd_dot($0, t) }.min()!, hi = ends.map { simd_dot($0, t) }.max()!
        let weights = fronts.map { simd_distance($0.a, $0.b) }
        let line = zip(fronts, weights).reduce(Float(0)) { $0 + simd_dot($1.0.mid, n) * $1.1 } / weights.reduce(0, +)
        let a = t * lo + n * line, b = t * hi + n * line
        let back = selection.flatMap { $0.rings.flatMap { $0 } }.map { line - simd_dot($0, n) }.max() ?? 0
        // keep a's and b's order so `out` stays on the street side (FrontEdge only uses mid and out)
        return (FrontEdge(a: a, b: b, out: n), hi - lo, back)
    }

    /// Where FIT puts a building: the assembled site if lots are selected, else the lot the phone points at.
    /// What FIT stands the building on: the SELECTed site, else the lot pointed at. `height` is the
    /// height limit (HT); for a site, the lowest of its lots' (nil where no lot has one).
    func fitTarget() -> (name: String, front: FrontEdge, frontage: Float, depth: Float, height: Float?)? {
        if !selection.isEmpty, let s = assembled() {
            let name = selection.count == 1 ? Self.name(selection[0]) : "site of \(selection.count) lots"
            return (name, s.front, s.frontage, s.depth, selection.compactMap { $0.height }.min())
        }
        guard let i = pointed, i < lots.count, let f = FrontFinder(lots).front(of: lots[i]) else { return nil }
        let lot = lots[i]
        let n = f.out
        let line = simd_dot(f.mid, n)
        let depth = lot.rings.flatMap { $0 }.map { line - simd_dot($0, n) }.max() ?? 0
        return (Self.name(lot), f, simd_distance(f.a, f.b), depth, lot.height)
    }

    private var lastCard: [String] = []
    private func card(_ lines: [String], _ colour: UIColor?) {
        guard lines != lastCard else { return }
        lastCard = lines
        DispatchQueue.main.async { self.onCard?(lines, colour) }
    }
}
