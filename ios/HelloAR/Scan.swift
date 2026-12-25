// SCAN: photos + LiDAR depth + poses, saved as a scan for the studio to build a form and a splat.
// The format is art-studio's scanner/FORMAT.md (skye-scan v1): one folder per scan in
// Documents/scans/<id>/ (Files: On My iPhone › ARToronto › scans), sent to the studio over Wi-Fi.
import SwiftUI
import RealityKit
import ARKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Vision

// MARK: - files

enum ScanFiles {
    static var root: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let r = docs.appendingPathComponent("scans", isDirectory: true)
        try? FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
        return r
    }

    static func slug(_ s: String) -> String {
        var out = ""
        for c in s.lowercased() {
            let k: Character = (c.isLetter || c.isNumber) && c.isASCII ? c : "-"
            if k == "-" && (out.isEmpty || out.hasSuffix("-")) { continue }
            out.append(k)
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    /// The phone model, e.g. "iPhone16,1".
    static var device: String {
        var u = utsname()
        uname(&u)
        return withUnsafePointer(to: &u.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) } }
    }

    static func jpeg(_ image: CGImage, to url: URL, quality: Double = 0.92) -> Bool {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(d)
    }

    /// Greyscale PNG, 8 or 16 bits (16-bit samples given in host order, little-endian).
    static func png(_ data: Data, width w: Int, height h: Int, bits: Int, to url: URL) -> Bool {
        let info = bits == 16
            ? CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            : CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        guard w > 0, h > 0, data.count == w * h * bits / 8,
              let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: bits, bitsPerPixel: bits, bytesPerRow: w * bits / 8,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: info, provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(d, image, nil)
        return CGImageDestinationFinalize(d)
    }

    /// A number as an exact decimal, so JSON gets 0.0200558, not 0.020055799999999999.
    static func dec(_ x: Double, _ places: Int) -> NSDecimalNumber {
        guard x.isFinite else { return NSDecimalNumber.zero }
        return NSDecimalNumber(string: String(format: "%.\(places)f", x))
    }
    static func round7(_ x: Float) -> NSDecimalNumber { dec(Double(x), 7) }
}

// MARK: - writer (one scan folder; every step leaves it valid)

final class ScanWriter {
    struct Frame {
        let i: Int
        let t: Double
        let seg: String
        let pose: [Float]
        let K: [Float]
        let size: [Int]
        let blur: Double
        let exposure: Double
        let rgb: CGImage
        let depth: [UInt16]?
        let confidence: [UInt8]?
        let depthSize: (Int, Int)
        /// Person scans: run Apple Vision's 3D body pose on the photo, upright as the phone was held.
        let bodyOrientation: CGImagePropertyOrientation?
        /// More fields for this frame's line in frames.jsonl (SNAP: the floor mark, the shared time).
        var extra: [String: Any] = [:]
    }

    let id: String
    let dir: URL
    private let streamDir: URL
    private let queue = DispatchQueue(label: "scan.writer", qos: .userInitiated)
    private var meta: [String: Any]
    private var segments: [[String: Any]] = []
    private var jsonl: FileHandle?
    private let lock = NSLock()
    private var waiting = 0
    private(set) var written = 0
    private(set) var bodies = 0

    /// Frames handed over but not yet on disk (capture skips frames while this is high).
    var pending: Int { lock.lock(); defer { lock.unlock() }; return waiting }

    init?(id: String, meta: [String: Any], stream: [String: Any]) {
        self.id = id
        self.meta = meta
        dir = ScanFiles.root.appendingPathComponent(id, isDirectory: true)
        streamDir = dir.appendingPathComponent("streams/phone", isDirectory: true)
        let fm = FileManager.default
        do {
            for sub in ["rgb", "depth", "confidence"] {
                try fm.createDirectory(at: streamDir.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true)
            }
            try JSONSerialization.data(withJSONObject: stream, options: [.prettyPrinted, .sortedKeys])
                .write(to: streamDir.appendingPathComponent("stream.json"), options: .atomic)
            let lines = streamDir.appendingPathComponent("frames.jsonl")
            fm.createFile(atPath: lines.path, contents: nil)
            jsonl = try FileHandle(forWritingTo: lines)
        } catch {
            return nil
        }
        saveScanJSON()
    }

    func beginSegment(_ seg: String, first: Int, note: String = "", centre: SIMD3<Float>? = nil) {
        queue.async {
            var s: [String: Any] = ["id": seg, "stream": "phone", "first": first, "last": first - 1, "note": note]
            if let c = centre { s["centre"] = [c.x, c.y, c.z].map(ScanFiles.round7) }
            self.segments.append(s)
            self.saveScanJSON()
        }
    }

    func noteSegment(_ seg: String, _ note: String) {
        queue.async {
            if let k = self.segments.lastIndex(where: { $0["id"] as? String == seg }) { self.segments[k]["note"] = note }
            self.saveScanJSON()
        }
    }

    func write(_ f: Frame) {
        lock.lock(); waiting += 1; lock.unlock()
        queue.async {
            defer { self.lock.lock(); self.waiting -= 1; self.lock.unlock() }
            let name = String(format: "%06d", f.i)
            guard ScanFiles.jpeg(f.rgb, to: self.streamDir.appendingPathComponent("rgb/\(name).jpg")) else { return }
            var has = ["rgb"]
            let (dw, dh) = f.depthSize
            if let d = f.depth {
                let data = d.withUnsafeBufferPointer { Data(buffer: $0) }
                if ScanFiles.png(data, width: dw, height: dh, bits: 16, to: self.streamDir.appendingPathComponent("depth/\(name).png")) {
                    has.append("depth")
                }
            }
            if let c = f.confidence {
                if ScanFiles.png(Data(c), width: dw, height: dh, bits: 8, to: self.streamDir.appendingPathComponent("confidence/\(name).png")) {
                    has.append("confidence")
                }
            }
            if let o = f.bodyOrientation, let body = BodyPose.detect(f.rgb, orientation: o),
               let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) {
                let dir = self.streamDir.appendingPathComponent("body", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if (try? data.write(to: dir.appendingPathComponent("\(name).json"), options: .atomic)) != nil {
                    has.append("body")
                    self.bodies += 1
                }
            }
            var rec: [String: Any] = [
                "i": f.i, "t": ScanFiles.dec(f.t, 6), "seg": f.seg,
                "pose": f.pose.map(ScanFiles.round7), "K": f.K.map(ScanFiles.round7), "size": f.size,
                "blur": ScanFiles.dec(f.blur, 1), "exposure_s": ScanFiles.dec(f.exposure, 6), "track": "normal", "has": has,
            ]
            rec.merge(f.extra) { _, new in new }
            if let data = try? JSONSerialization.data(withJSONObject: rec, options: [.sortedKeys]) {
                try? self.jsonl?.write(contentsOf: data + Data("\n".utf8))
            }
            if let k = self.segments.lastIndex(where: { $0["id"] as? String == f.seg }) { self.segments[k]["last"] = f.i }
            self.written += 1
            self.saveScanJSON()
        }
    }

    func finish(_ done: @escaping (Int) -> Void) {
        queue.async {
            try? self.jsonl?.close()
            self.jsonl = nil
            self.saveScanJSON()
            let n = self.written
            DispatchQueue.main.async { done(n) }
        }
    }

    /// Only segments that have frames are written, so scan.json is valid at every moment.
    private func saveScanJSON() {
        var m = meta
        m["segments"] = segments.filter { ($0["last"] as? Int ?? -1) >= ($0["first"] as? Int ?? 0) }
        if let data = try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("scan.json"), options: .atomic)
        }
    }
}

// MARK: - body pose (Apple Vision, iOS 17+)

/// One photo's 3D body pose, as Apple Vision sees it. Saved raw: each joint's place in the image
/// (normalised, Vision's convention: origin bottom-left of the image as turned by `orientation`), its
/// position relative to the root (hips) in metres, Vision's camera-to-root matrix and body height.
/// The studio puts the joints in the room with the LiDAR depth at their image positions (Vision has no
/// depth here, so its own scale is a guess), and checks the image mapping against the subject mask.
enum BodyPose {
    static func detect(_ image: CGImage, orientation: CGImagePropertyOrientation) -> [String: Any]? {
        let request = VNDetectHumanBodyPose3DRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:])
        guard (try? handler.perform([request])) != nil, let obs = request.results?.first else { return nil }
        var root: [String: Any] = [:]
        var image2d: [String: Any] = [:]
        for joint in obs.availableJointNames {
            let name = joint.rawValue.rawValue
            if let p = try? obs.recognizedPoint(joint) {
                let t = p.position.columns.3
                root[name] = [t.x, t.y, t.z].map(ScanFiles.round7)
            }
            if let q = try? obs.pointInImage(joint) {
                image2d[name] = [ScanFiles.dec(Double(q.location.x), 5), ScanFiles.dec(Double(q.location.y), 5)]
            }
        }
        guard !image2d.isEmpty else { return nil }
        let m = obs.cameraOriginMatrix
        var cam: [NSDecimalNumber] = []
        for r in 0..<4 { for c in 0..<4 { cam.append(ScanFiles.round7(m[c][r])) } }
        return [
            "source": "vision-3d",
            "orientation": Int(orientation.rawValue),
            "joints_image": image2d,
            "joints_root": root,
            "camera_origin": cam,
            "body_height_m": ScanFiles.dec(Double(obs.bodyHeight), 4),
            "height_measured": obs.heightEstimation == .measured,
            "confidence": ScanFiles.dec(Double(obs.confidence), 3),
        ]
    }

    /// How the photo must be turned to stand the person up, from how the phone was held:
    /// ARKit's image is always the sensor's landscape; the camera's x axis says which edge is down.
    static func orientation(_ transform: simd_float4x4) -> CGImagePropertyOrientation {
        let x = transform.columns.0, y = transform.columns.1
        if x.y < -0.5 { return .right }   // phone upright (portrait): the image's right edge is down
        if x.y > 0.5 { return .left }     // phone upside down
        return y.y < 0 ? .down : .up      // landscape either way round
    }
}

// MARK: - coverage rings

struct CoverageCell: Equatable {
    let band: Int   // 0 low, 1 level, 2 high
    let sector: Int // 0..<24, 15 degrees each, round the subject
}

struct Coverage: Equatable {
    var cells = Array(repeating: Array(repeating: 0, count: 24), count: 3)
    mutating func add(_ c: CoverageCell) { cells[c.band][c.sector] += 1 }
    var filled: Double { Double(cells.joined().filter { $0 > 0 }.count) / 72 }
}

// MARK: - capture

final class ScanCapture: NSObject, ObservableObject, ARSessionDelegate {
    enum Phase { case setup, capturing, done }

    struct Part {
        let id: String
        let title: String
        let hint: String
    }

    static let personParts = [
        Part(id: "map", title: "WHOLE BODY", hint: "Step back so head to toe fit on screen. Walk all the way round, quickly."),
        Part(id: "head", title: "HEAD", hint: "Close to the head: all round it, and over the top."),
        Part(id: "torso-arms-up", title: "BODY, ARMS UP", hint: "Arms up! Round the body, front, sides and back."),
        Part(id: "arm-left", title: "THEIR LEFT ARM", hint: "Their left arm out (on your right when you face them). Shoulder to fingers, every side."),
        Part(id: "arm-right", title: "THEIR RIGHT ARM", hint: "Their right arm out. Shoulder to fingers, every side."),
        Part(id: "leg-left", title: "THEIR LEFT LEG", hint: "Low down: hip to toes, every side."),
        Part(id: "leg-right", title: "THEIR RIGHT LEG", hint: "Low down: hip to toes, every side."),
    ]
    static let orbitPart = Part(id: "all", title: "ALL ROUND", hint: "Walk slowly round, low, level and high. Fill the rings.")

    @Published var phase = Phase.setup
    @Published var frames = 0
    @Published var seconds = 0.0
    @Published var status = "point at the subject"
    @Published var coverage = Coverage()
    @Published var here: CoverageCell?
    @Published var partIndex = 0
    @Published var parts: [Part] = [ScanCapture.orbitPart]
    @Published var lidar = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    @Published var lastScan = ""
    @Published var bodies = 0
    weak var arView: ARView?

    /// Kept frames: at most this often (s), and only after the phone has moved or turned enough.
    var minInterval = 0.3
    var minMove: Float = 0.04
    var minTurn: Float = 0.10

    private let queue = DispatchQueue(label: "scan.capture", qos: .userInitiated)
    private let context = CIContext()
    private let haptic = UIImpactFeedbackGenerator(style: .light)
    // touched only on `queue`
    private var writer: ScanWriter?
    private var recording = false
    private var nextIndex = 0
    private var origin: TimeInterval = 0
    private var centre: SIMD3<Float>?
    private var seg = "all"
    private var attempts: [String: Int] = [:]
    private var prev: (t: TimeInterval, pos: SIMD3<Float>, fwd: SIMD3<Float>)?
    private var kept: (t: TimeInterval, pos: SIMD3<Float>, fwd: SIMD3<Float>)?
    private var lastNote: TimeInterval = 0
    private var bodyPose = false
    private var lastHere: TimeInterval = 0

    var part: Part { parts[min(partIndex, parts.count - 1)] }

    func start(on view: ARView) {
        arView = view
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { config.frameSemantics.insert(.sceneDepth) }
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
            view.debugOptions.insert(.showSceneUnderstanding)   // the LiDAR form, drawn live over the subject
        }
        view.session.delegate = self
        view.session.delegateQueue = queue
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        let text = lidar ? "point at the middle of the subject, then START" : "no LiDAR on this phone: photos and poses only"
        DispatchQueue.main.async { self.status = text }
    }

    /// START: the subject is what the phone points at now.
    func begin(kind: String, name: String, operatorName: String, protocolName: String) {
        guard let frame = arView?.session.currentFrame else { status = "the camera isn't ready yet"; return }
        guard case .normal = frame.camera.trackingState else { status = "move the phone a little so it can see the room"; return }
        let c = Self.centre(of: frame)
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd-HHmm"
        var id = stamp.string(from: Date())
        if !ScanFiles.slug(name).isEmpty { id += "-" + ScanFiles.slug(name) }
        if !ScanFiles.slug(operatorName).isEmpty { id += "-by-" + ScanFiles.slug(operatorName) }
        var unique = id
        var n = 2
        while FileManager.default.fileExists(atPath: ScanFiles.root.appendingPathComponent(unique).path) { unique = "\(id)-\(n)"; n += 1 }

        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        let useParts = protocolName == "parts" && kind == "person"
        let partList = useParts ? Self.personParts : [Self.orbitPart]
        let meta: [String: Any] = [
            "format": "skye-scan", "version": 1, "id": unique,
            "created": iso.string(from: Date()),
            "subject": ["kind": kind, "name": name],
            "operator": operatorName,
            "protocol": useParts ? "parts" : "orbit",
            "consent": ["given_by": name, "keep": "private"],
            "world": ["units": "m", "up": "+y", "camera": "arkit", "pose": "camera_to_world"],
            "source": ["app": "ARToronto", "build": BuildInfo.label,
                       "centre": [c.x, c.y, c.z].map(ScanFiles.round7)],
            "streams": ["phone"],
            "notes": "",
        ]
        let res = frame.camera.imageResolution
        var stream: [String: Any] = [
            "kind": "handheld", "device": ScanFiles.device,
            "clock": ["source": "arkit", "origin": ScanFiles.dec(frame.timestamp, 6), "offset_s": 0],
            "rgb": ["size": [Int(res.width), Int(res.height)], "format": "jpg"],
            "confidence": frame.sceneDepth?.confidenceMap != nil,
            "mask": NSNull(), "extrinsics": NSNull(),
        ]
        if let d = frame.sceneDepth?.depthMap {
            stream["depth"] = ["size": [CVPixelBufferGetWidth(d), CVPixelBufferGetHeight(d)], "format": "png16-mm"]
        } else {
            stream["depth"] = NSNull()
        }
        guard let w = ScanWriter(id: unique, meta: meta, stream: stream) else { status = "couldn't make the scan folder"; return }
        let first = partList[0].id
        w.beginSegment(first, first: 0, centre: c)
        let t0 = frame.timestamp
        let person = kind == "person"
        queue.async {
            self.bodyPose = person
            self.writer = w
            self.centre = c
            self.origin = t0
            self.nextIndex = 0
            self.seg = first
            self.attempts = [:]
            self.kept = nil
            self.recording = true
        }
        parts = partList
        partIndex = 0
        frames = 0
        seconds = 0
        coverage = Coverage()
        here = nil
        lastScan = unique
        phase = .capturing
        status = "go slowly"
        haptic.prepare()
    }

    /// Where the phone points now: the next part's centre (the rings are round it).
    private func aim() -> SIMD3<Float>? {
        arView?.session.currentFrame.map { Self.centre(of: $0) }
    }

    /// NEXT PART: close this part, start the next one round whatever the phone points at (fresh rings).
    /// After the last part: stop.
    func nextPart() {
        guard partIndex + 1 < parts.count else { stop(); return }
        partIndex += 1
        coverage = Coverage()
        here = nil
        let next = parts[partIndex].id
        let c = aim()
        queue.async {
            if let c { self.centre = c }
            self.seg = next
            self.writer?.beginSegment(next, first: self.nextIndex, centre: c)
        }
    }

    /// REDO: this part again. The old attempt stays in the scan, marked; the new one is <part>#<n>.
    func redo() {
        coverage = Coverage()
        here = nil
        let base = part.id
        let c = aim()
        queue.async {
            if let c { self.centre = c }
            let n = (self.attempts[base] ?? 1) + 1
            self.attempts[base] = n
            let newSeg = "\(base)#\(n)"
            self.writer?.noteSegment(self.seg, "redone: use \(newSeg)")
            self.seg = newSeg
            self.writer?.beginSegment(newSeg, first: self.nextIndex, note: "attempt \(n)", centre: c)
        }
    }

    func stop() {
        queue.async {
            self.recording = false
            guard let w = self.writer else { return }
            self.writer = nil
            w.finish { n in
                self.frames = n
                self.phase = .done
                self.status = "saved \(n) frames"
            }
        }
    }

    func reset() {
        phase = .setup
        frames = 0
        coverage = Coverage()
        here = nil
        status = "point at the middle of the subject, then START"
    }

    // MARK: ARSessionDelegate (on `queue`)

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let T = frame.camera.transform
        let pos = SIMD3<Float>(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        let fwd = -SIMD3<Float>(T.columns.2.x, T.columns.2.y, T.columns.2.z)
        let now = frame.timestamp
        let before = prev
        prev = (now, pos, fwd)
        guard recording, let w = writer else { return }

        if now - lastHere > 0.2, let c = centre {
            lastHere = now
            let cell = Self.cell(camera: pos, centre: c)
            let secs = now - origin
            DispatchQueue.main.async { self.here = cell; self.seconds = secs }
        }
        guard case .normal = frame.camera.trackingState else { note("hold on: finding the room again", now); return }
        if let b = before, now > b.t {
            let dt = Float(now - b.t)
            let speed = simd_length(pos - b.pos) / dt
            let turn = acos(min(1, max(-1, simd_dot(fwd, b.fwd)))) / dt
            if speed > 0.8 || turn > 1.2 { note("slower…", now); return }
        }
        if let k = kept {
            if now - k.t < minInterval { return }
            let moved = simd_length(pos - k.pos)
            let turned = acos(min(1, max(-1, simd_dot(fwd, k.fwd))))
            if moved < minMove && turned < minTurn { return }
        }
        if w.pending > 6 { note("saving…", now); return }
        keep(frame, pos: pos, fwd: fwd, writer: w)
    }

    /// One camera frame as the writer wants it: photo, depth, pose, lens. nil if the photo can't be made.
    static func record(_ frame: ARFrame, context: CIContext, i: Int, origin: TimeInterval, seg: String, person: Bool,
                       extra: [String: Any] = [:]) -> ScanWriter.Frame? {
        let image = CIImage(cvPixelBuffer: frame.capturedImage)
        guard let rgb = context.createCGImage(image, from: image.extent) else { return nil }
        let blur = sharpness(frame.capturedImage)
        var depth: [UInt16]?
        var confidence: [UInt8]?
        var depthSize = (0, 0)
        if let sd = frame.sceneDepth {
            let d = millimetres(sd.depthMap)
            depth = d.values
            depthSize = (d.width, d.height)
            if let cm = sd.confidenceMap { confidence = bytes(cm) }
        }
        let T = frame.camera.transform
        var pose: [Float] = []
        for r in 0..<4 { for c in 0..<4 { pose.append(T[c][r]) } }   // row-major camera-to-world
        let K = frame.camera.intrinsics
        let res = frame.camera.imageResolution
        return ScanWriter.Frame(i: i, t: frame.timestamp - origin, seg: seg, pose: pose,
                     K: [K[0][0], K[1][1], K[2][0], K[2][1]], size: [Int(res.width), Int(res.height)],
                     blur: blur, exposure: frame.camera.exposureDuration, rgb: rgb,
                     depth: depth, confidence: confidence, depthSize: depthSize,
                     bodyOrientation: person ? BodyPose.orientation(T) : nil, extra: extra)
    }

    private func keep(_ frame: ARFrame, pos: SIMD3<Float>, fwd: SIMD3<Float>, writer w: ScanWriter) {
        let i = nextIndex
        guard let f = Self.record(frame, context: context, i: i, origin: origin, seg: seg, person: bodyPose) else { return }
        nextIndex += 1
        w.write(f)
        kept = (frame.timestamp, pos, fwd)
        let cell = centre.map { Self.cell(camera: pos, centre: $0) }
        let found = w.bodies
        DispatchQueue.main.async {
            self.frames = i + 1
            self.bodies = found
            if let cell { self.coverage.add(cell) }
            self.haptic.impactOccurred()
            if self.status != "go slowly" { self.status = "go slowly" }
        }
    }

    private func note(_ text: String, _ now: TimeInterval) {
        guard now - lastNote > 0.5 else { return }
        lastNote = now
        DispatchQueue.main.async { if self.status != text { self.status = text } }
    }

    // MARK: helpers

    static func cell(camera p: SIMD3<Float>, centre c: SIMD3<Float>) -> CoverageCell {
        let v = p - c
        let horizontal = (v.x * v.x + v.z * v.z).squareRoot()
        let azimuth = atan2(v.x, v.z)                       // -pi..pi round the subject
        let elevation = atan2(v.y, max(horizontal, 1e-3))
        let sector = Int(((azimuth + .pi) / (2 * .pi) * 24).rounded(.down)) % 24
        let band = elevation < -0.26 ? 0 : (elevation > 0.35 ? 2 : 1)   // below -15 deg, above +20 deg
        return CoverageCell(band: band, sector: max(0, sector))
    }

    /// The point the phone looks at: the median LiDAR depth at the middle of the view (1 m without LiDAR).
    static func centre(of frame: ARFrame) -> SIMD3<Float> {
        let T = frame.camera.transform
        let pos = SIMD3<Float>(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        let fwd = -SIMD3<Float>(T.columns.2.x, T.columns.2.y, T.columns.2.z)
        var distance: Float = 1
        if let depth = frame.sceneDepth?.depthMap {
            let d = millimetres(depth)
            if d.width > 10 && d.height > 10 {
                var values: [Float] = []
                for y in (d.height / 2 - 4)...(d.height / 2 + 4) {
                    for x in (d.width / 2 - 4)...(d.width / 2 + 4) where d.values[y * d.width + x] > 0 {
                        values.append(Float(d.values[y * d.width + x]) / 1000)
                    }
                }
                if !values.isEmpty { distance = values.sorted()[values.count / 2] }
            }
        }
        return pos + fwd * distance
    }

    /// Variance of the Laplacian on the luma plane at quarter resolution: higher is sharper.
    static func sharpness(_ pb: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pb) > 0, let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return 0 }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = base.assumingMemoryBound(to: UInt8.self)
        let s = 4
        var sum = 0.0, sum2 = 0.0, n = 0.0
        var y = s
        while y < h - s {
            var x = s
            while x < w - s {
                let o = y * row + x
                let l = Int(p[o - s]) + Int(p[o + s]) + Int(p[o - s * row]) + Int(p[o + s * row]) - 4 * Int(p[o])
                let v = Double(l)
                sum += v; sum2 += v * v; n += 1
                x += s
            }
            y += s
        }
        guard n > 0 else { return 0 }
        let m = sum / n
        return sum2 / n - m * m
    }

    static func millimetres(_ pb: CVPixelBuffer) -> (values: [UInt16], width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return ([], 0, 0) }
        var out = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            let line = (base + y * row).assumingMemoryBound(to: Float32.self)
            for x in 0..<w {
                let d = line[x]
                if d.isFinite && d > 0 { out[y * w + x] = UInt16(min(d * 1000, 65535).rounded()) }
            }
        }
        return (out, w, h)
    }

    static func bytes(_ pb: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            let line = (base + y * row).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w { out[y * w + x] = line[x] }
        }
        return out
    }
}

// MARK: - saved scans + sending to the studio

final class ScanStore: ObservableObject {
    struct Item: Identifiable {
        let id: String
        let frames: Int
        let megabytes: Double
        let sent: Bool
    }

    @Published var items: [Item] = []
    @Published var sending: String?
    @Published var progress = ""

    func refresh() {
        let fm = FileManager.default
        let ids = (try? fm.contentsOfDirectory(atPath: ScanFiles.root.path)) ?? []
        items = ids.filter { !$0.hasPrefix(".") }.sorted(by: >).map { id in
            let dir = ScanFiles.root.appendingPathComponent(id)
            let lines = (try? String(contentsOf: dir.appendingPathComponent("streams/phone/frames.jsonl"), encoding: .utf8)) ?? ""
            var bytes = 0
            for rel in fm.subpaths(atPath: dir.path) ?? [] {
                bytes += ((try? fm.attributesOfItem(atPath: dir.appendingPathComponent(rel).path))?[.size] as? Int) ?? 0
            }
            return Item(id: id, frames: lines.split(separator: "\n").count, megabytes: Double(bytes) / 1e6,
                        sent: fm.fileExists(atPath: dir.appendingPathComponent(".sent").path))
        }
    }

    func delete(_ id: String) {
        try? FileManager.default.removeItem(at: ScanFiles.root.appendingPathComponent(id))
        refresh()
    }

    /// Every file of the scan, one POST each, scan.json last (the studio knows the scan is whole when it lands).
    func send(_ id: String, look: LookClient) {
        guard sending == nil else { return }
        let fm = FileManager.default
        let dir = ScanFiles.root.appendingPathComponent(id)
        var files: [String] = []
        for rel in fm.subpaths(atPath: dir.path) ?? [] {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.appendingPathComponent(rel).path, isDirectory: &isDir), !isDir.boolValue else { continue }
            if rel.hasPrefix(".") || rel.hasPrefix("check/") || rel.hasPrefix("export/") || rel == "scan.json" { continue }
            files.append(rel)
        }
        files.sort()
        files.append("scan.json")
        sending = id
        progress = "0 / \(files.count)"

        func step(_ k: Int, retried: Bool) {
            guard k < files.count else {
                fm.createFile(atPath: dir.appendingPathComponent(".sent").path, contents: Data(Date().description.utf8))
                progress = "sent \(files.count) files ✓"
                sending = nil
                refresh()
                return
            }
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(files[k])) else { return step(k + 1, retried: false) }
            look.post("/scan/\(id)/\(files[k])", data: data) { ok in
                if ok {
                    self.progress = "\(k + 1) / \(files.count)"
                    step(k + 1, retried: false)
                } else if !retried {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { step(k, retried: true) }
                } else {
                    self.progress = "stopped at \(k + 1) / \(files.count): \(look.state). Send again to finish."
                    self.sending = nil
                }
            }
        }
        step(0, retried: false)
    }
}

// MARK: - views

struct ScanARView: UIViewRepresentable {
    let capture: ScanCapture

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        capture.start(on: view)
        return view
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    static func dismantleUIView(_ uiView: ARView, coordinator: ()) {
        uiView.session.pause()
    }
}

struct CoverageRings: View {
    let coverage: Coverage
    let here: CoverageCell?

    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let r0 = min(size.width, size.height) / 2
            for band in 0..<3 {   // outer = low, inner = high: a dome seen from above
                let outer = r0 * (1 - CGFloat(band) * 0.31)
                let inner = outer - r0 * 0.27
                for s in 0..<24 {
                    let a0 = Angle.degrees(Double(s) * 15 - 90 + 1.2)
                    let a1 = Angle.degrees(Double(s + 1) * 15 - 90 - 1.2)
                    var p = Path()
                    p.addArc(center: c, radius: outer, startAngle: a0, endAngle: a1, clockwise: false)
                    p.addArc(center: c, radius: inner, startAngle: a1, endAngle: a0, clockwise: true)
                    p.closeSubpath()
                    let n = coverage.cells[band][s]
                    let fill: Color = n == 0 ? Color.white.opacity(0.18) : (n == 1 ? Color.green.opacity(0.55) : Color.green)
                    ctx.fill(p, with: .color(fill))
                    if let h = here, h.band == band, h.sector == s { ctx.stroke(p, with: .color(.yellow), lineWidth: 4) }
                }
            }
        }
    }
}

struct ScanView: View {
    @ObservedObject var look: LookClient
    let exit: () -> Void
    @StateObject private var capture = ScanCapture()
    @StateObject private var store = ScanStore()
    /// Who or what is scanned: typed fresh for every scan (build 69). Remembered, it carried "Ava" onto a scan of someone else.
    @State private var subject = ""
    @AppStorage("scanOperator") private var operatorName = ""
    @AppStorage("scanKind") private var kind = "person"
    @AppStorage("scanProtocol") private var proto = "parts"
    @State private var showScans = false
    @State private var confirmDelete: String?
    @State private var snapping = false

    var body: some View {
        if snapping {
            SnapView(look: look) { snapping = false }     // its own AR session; this one closes meanwhile
        } else {
            scanning
        }
    }

    private var scanning: some View {
        ZStack(alignment: .bottom) {
            ScanARView(capture: capture).ignoresSafeArea()
            switch capture.phase {
            case .setup: setup
            case .capturing: capturing
            case .done: done
            }
        }
        .onAppear { store.refresh() }
        .onDisappear { if capture.phase == .capturing { capture.stop() } }
        .sheet(isPresented: $showScans) { scansList }
    }

    /// The scan's folder and record are named after the subject, so START waits for a name.
    private var named: Bool { !subject.trimmingCharacters(in: .whitespaces).isEmpty }

    private var setup: some View {
        VStack(spacing: 10) {
            Text("SCAN").font(.system(size: 28, weight: .heavy, design: .rounded))
            Text(capture.status).font(.system(size: 14, weight: .semibold, design: .rounded)).multilineTextAlignment(.center)
            Picker("What", selection: $kind) {
                Text("Person").tag("person")
                Text("Stuffy").tag("stuffy")
                Text("Thing").tag("object")
            }
            .pickerStyle(.segmented)
            if kind == "person" {
                Picker("How", selection: $proto) {
                    Text("In parts (fidgety)").tag("parts")
                    Text("All round").tag("orbit")
                }
                .pickerStyle(.segmented)
            }
            HStack {
                TextField("who or what", text: $subject).textFieldStyle(.roundedBorder)
                TextField("scanned by", text: $operatorName).textFieldStyle(.roundedBorder)
            }
            Button {
                capture.begin(kind: kind, name: subject.trimmingCharacters(in: .whitespaces),
                              operatorName: operatorName.trimmingCharacters(in: .whitespaces), protocolName: proto)
            } label: {
                Text(named ? "START" : "TYPE WHO OR WHAT FIRST").font(.system(size: named ? 26 : 18, weight: .heavy, design: .rounded))
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(named ? Color.green : Color.gray, in: RoundedRectangle(cornerRadius: 16)).foregroundStyle(.white)
            }
            .disabled(!named)
            HStack {
                Button("Back") { exit() }
                Spacer()
                Button("SNAP with 2 phones") { snapping = true }
                Spacer()
                Button("Scans (\(store.items.count))") { store.refresh(); showScans = true }
            }
            .font(.system(size: 15, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(.white)
        .padding(16)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 20))
        .padding(12)
    }

    private var capturing: some View {
        VStack(spacing: 10) {
            VStack(spacing: 2) {
                if capture.parts.count > 1 {
                    Text("PART \(capture.partIndex + 1) OF \(capture.parts.count)").font(.system(size: 12, weight: .bold, design: .rounded)).opacity(0.8)
                }
                Text(capture.part.title).font(.system(size: 30, weight: .heavy, design: .rounded))
                Text(capture.part.hint).font(.system(size: 14, design: .rounded)).multilineTextAlignment(.center)
                if capture.partIndex + 1 < capture.parts.count {
                    Text("Point at the next part, then press NEXT. REDO: point at this part again.")
                        .font(.system(size: 12, design: .rounded)).opacity(0.75).multilineTextAlignment(.center)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
            Spacer()
            CoverageRings(coverage: capture.coverage, here: capture.here)
                .frame(width: 170, height: 170)
                .allowsHitTesting(false)
            Text("\(capture.frames) photos\(capture.bodies > 0 ? " · body \(capture.bodies)" : "") · \(Int(capture.seconds)) s · \(Int(capture.coverage.filled * 100))% · \(capture.status)")
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.black.opacity(0.55), in: Capsule())
            HStack(spacing: 10) {
                if capture.parts.count > 1 {
                    bigButton("REDO", .orange) { capture.redo() }
                    bigButton(capture.partIndex + 1 < capture.parts.count ? "NEXT → \(capture.parts[capture.partIndex + 1].title)" : "FINISH", .green) { capture.nextPart() }
                }
                bigButton("STOP", .red) { capture.stop() }
            }
        }
        .foregroundStyle(.white)
        .padding(12)
    }

    private var done: some View {
        VStack(spacing: 10) {
            Text("SAVED").font(.system(size: 28, weight: .heavy, design: .rounded))
            Text("\(capture.frames) photos").font(.system(size: 16, weight: .semibold, design: .rounded))
            Text(capture.lastScan).font(.system(size: 12, design: .monospaced)).opacity(0.8)
            Text(store.progress.isEmpty ? look.state : store.progress).font(.system(size: 13, design: .rounded))
            bigButton(store.sending == nil ? "SEND TO STUDIO" : "SENDING \(store.progress)", .blue) {
                store.send(capture.lastScan, look: look)
            }
            .disabled(store.sending != nil)
            HStack {
                Button("New scan") { store.progress = ""; subject = ""; capture.reset(); store.refresh() }
                Spacer()
                Button("Back") { exit() }
            }
            .font(.system(size: 15, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(.white)
        .padding(16)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 20))
        .padding(12)
    }

    private var scansList: some View {
        NavigationStack {
            List {
                if !store.progress.isEmpty { Text(store.progress).font(.footnote) }
                ForEach(store.items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.id).font(.system(size: 14, weight: .semibold, design: .monospaced))
                        Text("\(item.frames) photos · \(String(format: "%.0f", item.megabytes)) MB · \(item.sent ? "sent ✓" : "not sent")")
                            .font(.footnote).foregroundStyle(.secondary)
                        HStack {
                            Button(store.sending == item.id ? "Sending \(store.progress)" : "Send to studio") { store.send(item.id, look: look) }
                                .disabled(store.sending != nil)
                            Spacer()
                            Button("Delete", role: .destructive) { confirmDelete = item.id }
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            .navigationTitle("Scans")
            .toolbar { Button("Done") { showScans = false } }
            .alert("Delete this scan from the phone?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
                Button("Delete", role: .destructive) { if let id = confirmDelete { store.delete(id) }; confirmDelete = nil }
                Button("Cancel", role: .cancel) { confirmDelete = nil }
            } message: {
                Text(confirmDelete ?? "")
            }
        }
    }

    private func bigButton(_ title: String, _ colour: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 20, weight: .heavy, design: .rounded))
                .lineLimit(1).minimumScaleFactor(0.5)
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(colour, in: RoundedRectangle(cornerRadius: 16)).foregroundStyle(.white)
        }
    }
}
