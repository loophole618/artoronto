// SNAP: several phones photograph one person at the same instant. The studio (tools/snap_hub.py) names an instant a few
// seconds ahead on its own clock; each phone knows its offset from that clock and keeps the camera frame nearest to it.
// Shot 1 is front + back, then a quarter turn to the left, shot 2 is both sides. Each phone saves an ordinary scan
// (Scan.swift) and sends it; art-studio's scanner/tools/snap_merge.py makes one four-photo scan of the two.
// The printed floor mark (tools/snap-marker.pdf) tells every phone where it stands relative to the same spot.
import SwiftUI
import RealityKit
import ARKit
import AVFoundation
import Network
import Vision

// MARK: - the line to the studio

final class SnapLink: ObservableObject {
    struct Go {
        let session: String
        let name: String
        let shot: Int
        let shots: Int
        /// The instant on this phone's clock (ARFrame.timestamp's), and on the studio's.
        let local: Double
        let shared: Double
        let offset: Double
        let rtt: Double
    }
    struct Peer: Identifiable {
        let id: String      // its letter
        let device: String
        let marker: Bool
        let az: Double
        let dist: Double
        let body: String    // "whole", "part", "none"; "" from a build before 74
    }

    @Published var connected = false
    @Published var shots = 2        // how many shots make a set, as the studio has it
    @Published var letter = ""
    @Published var peers: [Peer] = []
    @Published var rttMs: Double?
    @Published var message = "looking for the studio…"
    var onGo: ((Go) -> Void)?       // on main
    var onReset: (() -> Void)?      // on main
    /// What the capture sees, sent once a second. Set on main.
    var report: [String: Any] = [:]

    private weak var look: LookClient?
    private var conn: NWConnection?         // main
    private var timer: Timer?
    private var tick = 0
    private var lastHeard = 0.0
    private let queue = DispatchQueue(label: "snap.link", qos: .userInteractive)
    // touched only on `queue`
    private var buffer = Data()
    private var samples: [(t: Double, offset: Double, rtt: Double)] = []

    /// The same clock as ARFrame.timestamp.
    static func clock() -> Double { CACurrentMediaTime() }

    private static var phoneID: String {
        if let s = UserDefaults.standard.string(forKey: "snapPhoneID") { return s }
        let s = UUID().uuidString
        UserDefaults.standard.set(s, forKey: "snapPhoneID")
        return s
    }

    func start(_ look: LookClient) {
        self.look = look
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.beat() }
        beat()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        drop("closed")
    }

    private func beat() {
        if conn != nil && Self.clock() - lastHeard > 5 { drop("lost the studio, trying again…") }
        guard conn != nil else { return open() }
        guard connected else { return }
        send(["op": "ping", "t0": Self.clock()])
        tick += 1
        if tick % 2 == 0 {
            var s = report
            s["op"] = "state"
            s["rtt_ms"] = rttMs.map { $0 as Any } ?? NSNull()
            send(s)
        }
    }

    private func drop(_ why: String) {
        conn?.cancel()
        conn = nil
        connected = false
        peers = []
        rttMs = nil
        message = why
        queue.async { self.buffer = Data(); self.samples = [] }
    }

    private func open() {
        guard let endpoint = look?.studio else { message = look?.state ?? "studio not found"; return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let c = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
        conn = c
        lastHeard = Self.clock()
        c.stateUpdateHandler = { [weak self, weak c] s in
            DispatchQueue.main.async {
                guard let self, let c, self.conn === c else { return }
                switch s {
                case .ready:
                    self.connected = true
                    self.message = "studio connected"
                    c.send(content: Data("GET /snap/link HTTP/1.1\r\nHost: studio\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                    self.send(["op": "hello", "id": Self.phoneID, "device": ScanFiles.device, "build": BuildInfo.label])
                case .failed(let e): self.drop("studio: \(e.localizedDescription)")
                default: break
                }
            }
        }
        read(c)
        c.start(queue: queue)
    }

    func send(_ msg: [String: Any]) {
        guard let conn, let data = try? JSONSerialization.data(withJSONObject: msg) else { return }
        conn.send(content: data + Data("\n".utf8), completion: .contentProcessed { _ in })
    }

    private func read(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak c] data, _, complete, error in
            let t = Self.clock()        // before anything else: this is half of the clock measurement
            guard let self, let c else { return }
            if let data { self.buffer.append(data) }
            while let nl = self.buffer.firstIndex(of: 10) {
                let line = Data(self.buffer[self.buffer.startIndex..<nl])
                self.buffer = Data(self.buffer[self.buffer.index(after: nl)...])
                // the HTTP reply's header lines are not JSON and fall through here
                if let m = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { self.handle(m, at: t) }
            }
            if complete || error != nil {
                DispatchQueue.main.async { if self.conn === c { self.drop("lost the studio, trying again…") } }
                return
            }
            self.read(c)
        }
    }

    /// The offset (studio clock minus ours) from the quickest round trip of the last 20 s: the less time a message
    /// spent travelling, the less it can be wrong, by at most half the trip.
    private var best: (offset: Double, rtt: Double)? {
        samples.min { $0.rtt < $1.rtt }.map { ($0.offset, $0.rtt) }
    }

    private func handle(_ m: [String: Any], at t: Double) {     // on `queue`
        switch m["op"] as? String {
        case "pong":
            guard let t0 = m["t0"] as? Double, let ts = m["t"] as? Double, t >= t0 else { return }
            samples.append((t, ts - (t0 + t) / 2, t - t0))
            samples.removeAll { t - $0.t > 20 }
            let r = best?.rtt
            DispatchQueue.main.async { self.lastHeard = t; self.rttMs = r.map { $0 * 1000 } }
        case "you":
            let l = m["letter"] as? String ?? "x"
            DispatchQueue.main.async { self.letter = l }
        case "peers":
            let list = (m["phones"] as? [[String: Any]] ?? []).map {
                Peer(id: $0["letter"] as? String ?? "?", device: $0["device"] as? String ?? "", marker: $0["marker"] as? Bool ?? false,
                     az: $0["az"] as? Double ?? 0, dist: $0["dist"] as? Double ?? 0, body: $0["body"] as? String ?? "")
            }
            let n = m["shots"] as? Int
            DispatchQueue.main.async { self.peers = list; if let n { self.shots = n } }
        case "go":
            guard let at = m["at"] as? Double, let session = m["session"] as? String else { return }
            guard let b = best else {
                DispatchQueue.main.async { self.message = "missed a shot: the clocks weren't matched yet" }
                return
            }
            let go = Go(session: session, name: m["name"] as? String ?? "", shot: m["shot"] as? Int ?? 1, shots: m["shots"] as? Int ?? 2,
                        local: at - b.offset, shared: at, offset: b.offset, rtt: b.rtt)
            DispatchQueue.main.async { self.onGo?(go) }
        case "reset":
            DispatchQueue.main.async { self.onReset?() }
        case "no":
            let why = m["why"] as? String ?? "no"
            DispatchQueue.main.async { self.message = why }
        default: break
        }
    }
}

// MARK: - beeps (the screen faces away from the person, so they hear the countdown)

final class SnapBeeps {
    private let tick = SnapBeeps.tone(hz: 880, seconds: 0.09)
    private let near = SnapBeeps.tone(hz: 1320, seconds: 0.14)
    private let shot = SnapBeeps.tone(hz: 1976, seconds: 0.45)
    enum Kind { case tick, near, shot }

    func prepare() {
        // .playback sounds even with the ring switch on silent
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        [tick, near, shot].forEach { $0?.prepareToPlay() }
    }

    func play(_ k: Kind) {
        let p = k == .tick ? tick : (k == .near ? near : shot)
        p?.currentTime = 0
        p?.play()
    }

    private static func tone(hz: Double, seconds: Double) -> AVAudioPlayer? {
        let rate = 44100, n = Int(seconds * 44100)
        var d = Data()
        func u32(_ x: Int) { withUnsafeBytes(of: UInt32(x).littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ x: Int) { withUnsafeBytes(of: UInt16(x).littleEndian) { d.append(contentsOf: $0) } }
        d.append(Data("RIFF".utf8)); u32(36 + n * 2); d.append(Data("WAVEfmt ".utf8))
        u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(Data("data".utf8)); u32(n * 2)
        for i in 0..<n {
            let t = Double(i) / Double(rate)
            let fade = min(1, min(t, seconds - t) / 0.008)
            let v = Int16(sin(2 * .pi * hz * t) * fade * 28000)
            withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) }
        }
        return try? AVAudioPlayer(data: d)
    }
}

// MARK: - the body in the live picture

/// Before the shot: is the person in this phone's picture, head to feet? Apple Vision's 2D joints, a few times a second,
/// drawn over the camera view as a stick figure. The saved photo is the whole sensor picture, wider than the screen
/// shows, so "in frame" is judged against the picture and not the screen.
enum SnapBody {
    typealias J = VNHumanBodyPoseObservation.JointName
    static let bones: [(J, J)] = [
        (.nose, .neck), (.neck, .leftShoulder), (.neck, .rightShoulder), (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist),
        (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist), (.neck, .root), (.root, .leftHip), (.root, .rightHip),
        (.leftHip, .leftKnee), (.leftKnee, .leftAnkle), (.rightHip, .rightKnee), (.rightKnee, .rightAnkle),
    ]

    struct Found {
        var joints: [J: CGPoint] = [:]      // on the screen's upright picture: 0..1 across, 0..1 down
        var seen = "none"                   // "whole", "part", "none"
        var note = ""
    }

    static func find(_ pixels: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> Found {
        let request = VNDetectHumanBodyPoseRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: orientation, options: [:])
        guard (try? handler.perform([request])) != nil else { return Found() }
        // the tallest body in the picture is the one on the mark
        var best: [J: CGPoint] = [:]
        var tall: CGFloat = 0
        for obs in request.results ?? [] {
            guard let all = try? obs.recognizedPoints(.all) else { continue }
            let p = all.filter { $0.value.confidence > 0.3 }.mapValues { $0.location }
            let ys = p.values.map(\.y)
            let h = (ys.max() ?? 0) - (ys.min() ?? 0)
            if p.count >= 4 && h > tall { tall = h; best = p }
        }
        guard !best.isEmpty else { return Found() }
        var f = Found()
        f.joints = best.mapValues { onScreen($0, orientation) }
        // Vision's y runs up the upright person. The crown is above the nose, the soles below the ankles.
        let head = best[.nose] ?? best[.leftEye] ?? best[.rightEye] ?? best[.leftEar] ?? best[.rightEar]
        var wrong: [String] = []
        if let head {
            let top = head.y + (best[.neck].map { max(0.03, (head.y - $0.y) * 1.2) } ?? 0.06)
            if top > 0.98 { wrong.append("the head is cut off") }
        } else { wrong.append("the head isn't seen") }
        var feet = 0
        var low = false
        for (ankle, knee) in [(J.leftAnkle, J.leftKnee), (J.rightAnkle, J.rightKnee)] {
            guard let a = best[ankle] else { continue }
            feet += 1
            if a.y - (best[knee].map { max(0.02, ($0.y - a.y) * 0.25) } ?? 0.04) < 0.02 { low = true }
        }
        if feet < 2 { wrong.append("the feet aren't seen") } else if low { wrong.append("the feet are cut off") }
        if best.values.contains(where: { $0.x < 0.02 || $0.x > 0.98 }) { wrong.append("they are off to one side") }
        f.seen = wrong.isEmpty ? "whole" : "part"
        f.note = wrong.joined(separator: ", ")
        return f
    }

    /// A point Vision gave (0..1, y up, in the picture turned by `o`) -> the same point on the screen's picture.
    /// The app is portrait only, so the screen always shows the sensor's picture turned `.right`, however the phone is held.
    private static func onScreen(_ p: CGPoint, _ o: CGImagePropertyOrientation) -> CGPoint {
        // (u, v): on the sensor's own picture, across and down
        switch o {
        case .right: return CGPoint(x: p.x, y: 1 - p.y)         // u = 1 - p.y, v = 1 - p.x
        case .left: return CGPoint(x: 1 - p.x, y: p.y)          // u = p.y, v = p.x
        case .down: return CGPoint(x: 1 - p.y, y: 1 - p.x)      // u = 1 - p.x, v = p.y
        default: return CGPoint(x: p.y, y: p.x)                 // u = p.x, v = 1 - p.y
        }                                                       // screen: across = 1 - v, down = u
    }
}

// MARK: - capture

final class SnapCapture: NSObject, ObservableObject, ARSessionDelegate {
    @Published var marker = false
    @Published var az = 0.0
    @Published var dist = 0.0
    @Published var height = 0.0
    @Published var track = "starting"
    @Published var countdown: Int?
    @Published var shotsTaken = 0
    @Published var shots = 2
    @Published var status = "point at the floor mark until it is found"
    @Published var finished: String?        // the scan id, once every shot is saved
    @Published var body = SnapBody.Found()  // the person in the live picture
    @Published var aspect: CGFloat = 0.75   // the upright picture, width / height

    static let markMetres: CGFloat = 0.18
    let lidar = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    weak var link: SnapLink?
    private weak var arView: ARView?
    private let beeps = SnapBeeps()
    private var countTimer: Timer?
    private var said = Int.max              // the last number counted out loud
    private var current: SnapLink.Go?       // main

    private let queue = DispatchQueue(label: "snap.capture", qos: .userInteractive)
    private let context = CIContext()
    // touched only on `queue`
    private var armed: (go: SnapLink.Go, letter: String)?
    private var before: ARFrame?            // the last frame ahead of the instant
    private var writer: ScanWriter?
    private var writerSession = ""
    private var origin = 0.0
    private var nextIndex = 0
    private var lastNote = 0.0
    private var lastBody = 0.0
    private var bodyBusy = false
    private let bodyQueue = DispatchQueue(label: "snap.body", qos: .utility)

    func start(on view: ARView) {
        arView = view
        view.session.delegate = self
        view.session.delegateQueue = queue
        findMark()
        beeps.prepare()
    }

    /// Start tracking afresh and look for the mark again.
    func findMark() {
        guard let view = arView else { return }
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        if lidar { config.frameSemantics.insert(.sceneDepth) }
        if let image = UIImage(named: "snap-marker.png")?.cgImage {
            let mark = ARReferenceImage(image, orientation: .up, physicalWidth: Self.markMetres)
            mark.name = "snap"
            config.detectionImages = [mark]
        } else {
            status = "this build has no floor mark in it"
        }
        marker = false
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    func pause() {
        countTimer?.invalidate()
        arView?.session.pause()
        close()
    }

    /// The studio named an instant.
    func arm(_ go: SnapLink.Go, letter: String) {
        current = go
        finished = nil
        shots = go.shots
        if go.shot == 1 { shotsTaken = 0 }
        status = go.shot == 1 ? "stand on the mark, look straight ahead" : "quarter turn to YOUR LEFT, then hold still"
        queue.async { self.before = nil; self.armed = (go, letter) }
        countTimer?.invalidate()
        said = Int.max
        let t = Timer(timeInterval: 0.02, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let left = go.local - SnapLink.clock()
            if left <= 0 {
                timer.invalidate()
                self.countdown = nil
                self.beeps.play(.shot)
                return
            }
            let s = Int(left.rounded(.up))
            if s < self.said {
                self.said = s
                self.countdown = s
                self.beeps.play(s <= 3 ? .near : .tick)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        countTimer = t
    }

    func reset() {
        countTimer?.invalidate()
        countdown = nil
        current = nil
        shotsTaken = 0
        finished = nil
        status = marker ? "ready" : "point at the floor mark until it is found"
        close()
    }

    /// Stop writing the scan that is open, if any (it stays on the phone).
    private func close() {
        queue.async {
            self.armed = nil
            self.before = nil
            self.writer?.finish { _ in }
            self.writer = nil
        }
    }

    // MARK: ARSessionDelegate (on `queue`)

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        if let a = armed {
            let left = a.go.local - frame.timestamp
            if left <= 0 {
                armed = nil
                // the nearer of the two frames either side of the instant
                if let b = before, abs(b.timestamp - a.go.local) < -left { take(b, a.go, a.letter) } else { take(frame, a.go, a.letter) }
                before = nil
            } else if left < 0.1 {
                before = frame          // only near the instant: ARKit stalls if frames are held on to
            }
        }
        // the stick figure: about six times a second, on its own queue, and not in the last second before a shot
        if !bodyBusy && frame.timestamp - lastBody > 0.15 && (armed.map { $0.go.local - frame.timestamp > 1 } ?? true) {
            lastBody = frame.timestamp
            bodyBusy = true
            let pixels = frame.capturedImage        // the picture only: ARKit stalls if frames are held on to
            let turn = BodyPose.orientation(frame.camera.transform)
            let res = frame.camera.imageResolution
            bodyQueue.async {
                let found = SnapBody.find(pixels, orientation: turn)
                self.queue.async { self.bodyBusy = false }
                DispatchQueue.main.async { self.body = found; self.aspect = res.height / max(res.width, 1) }
            }
        }
        if frame.timestamp - lastNote > 0.25 {
            lastNote = frame.timestamp
            let m = Self.mark(in: frame)
            let where_ = m.map { Self.place(frame.camera.transform, from: $0) }
            let flat = m.map { $0.columns.1.y > 0.97 } ?? true
            let tr = Self.tracking(frame.camera)
            let hasDepth = frame.sceneDepth != nil
            DispatchQueue.main.async {
                let new = !self.marker && m != nil
                self.marker = m != nil
                self.track = tr
                if let w = where_ { self.az = w.az; self.dist = w.dist; self.height = w.height }
                if new && self.countdown == nil && self.shotsTaken == 0 {
                    self.status = flat ? "mark found. Now put the phone on its tripod" : "found, but the mark isn't lying flat"
                    self.beeps.play(.near)
                }
                self.link?.report = ["marker": self.marker, "az": self.az, "dist": self.dist, "track": tr, "lidar": hasDepth, "body": self.body.seen]
            }
        }
    }

    private func take(_ frame: ARFrame, _ go: SnapLink.Go, _ letter: String) {
        if writer == nil || writerSession != go.session {
            writer?.finish { _ in }
            writer = open(frame, go, letter)
            writerSession = go.session
        }
        guard let w = writer else { return say("couldn't make the scan folder") }
        let seg = "snap-\(go.shot)"
        let error = (frame.timestamp - go.local) * 1000
        var extra: [String: Any] = [
            "track": Self.tracking(frame.camera),
            "t_shared": ScanFiles.dec(frame.timestamp + go.offset, 6),
            "trigger_error_ms": ScanFiles.dec(error, 2),
            "clock_rtt_ms": ScanFiles.dec(go.rtt * 1000, 2),
        ]
        if let m = Self.mark(in: frame) { extra["marker"] = Self.rows(m).map(ScanFiles.round7) }
        guard let f = ScanCapture.record(frame, context: context, i: nextIndex, origin: origin, seg: seg, person: true, extra: extra)
        else { return say("the camera gave no picture") }
        w.beginSegment(seg, first: nextIndex, note: "shot \(go.shot) of \(go.shots), all phones at once")
        nextIndex += 1
        w.write(f)
        let last = go.shot >= go.shots
        if last {
            writer = nil
            w.finish { _ in
                self.finished = w.id
                self.status = "saved"
            }
        }
        DispatchQueue.main.async {
            self.shotsTaken = go.shot
            self.status = last ? "saving…" : "got it. Quarter turn to YOUR LEFT for the sides"
            self.link?.send(["op": "snapped", "shot": go.shot, "error_ms": error])
        }
    }

    private func open(_ frame: ARFrame, _ go: SnapLink.Go, _ letter: String) -> ScanWriter? {
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        let id = "\(go.session)-\(letter)"
        origin = frame.timestamp
        nextIndex = 0
        let c = Self.mark(in: frame)?.columns.3
        var source: [String: Any] = ["app": "ARToronto", "build": BuildInfo.label, "session": go.session, "phone": letter]
        if let c { source["centre"] = [c.x, c.y, c.z].map(ScanFiles.round7) }
        let meta: [String: Any] = [
            "format": "skye-scan", "version": 1, "id": id, "created": iso.string(from: Date()),
            "subject": ["kind": "person", "name": go.name], "operator": "", "protocol": "snap",
            "consent": ["given_by": go.name, "keep": "private"],
            "world": ["units": "m", "up": "+y", "camera": "arkit", "pose": "camera_to_world"],
            "source": source, "streams": ["phone"], "notes": "",
        ]
        let res = frame.camera.imageResolution
        var stream: [String: Any] = [
            "kind": "handheld", "device": ScanFiles.device,
            "clock": ["source": "arkit", "origin": ScanFiles.dec(frame.timestamp, 6), "offset_s": ScanFiles.dec(frame.timestamp + go.offset, 6)],
            "rgb": ["size": [Int(res.width), Int(res.height)], "format": "jpg"],
            "confidence": frame.sceneDepth?.confidenceMap != nil, "mask": NSNull(), "extrinsics": NSNull(), "depth": NSNull(),
        ]
        if let d = frame.sceneDepth?.depthMap {
            stream["depth"] = ["size": [CVPixelBufferGetWidth(d), CVPixelBufferGetHeight(d)], "format": "png16-mm"]
        }
        return ScanWriter(id: id, meta: meta, stream: stream)
    }

    private func say(_ s: String) { DispatchQueue.main.async { self.status = s } }

    // MARK: helpers

    private static func mark(in frame: ARFrame) -> simd_float4x4? {
        frame.anchors.lazy.compactMap { $0 as? ARImageAnchor }.first?.transform
    }

    /// Where the camera stands, seen from the mark: degrees round it, metres away along the floor, metres above it.
    private static func place(_ cam: simd_float4x4, from m: simd_float4x4) -> (az: Double, dist: Double, height: Double) {
        let v = cam.columns.3 - m.columns.3
        let x = m.columns.0
        let az = atan2(v.z, v.x) - atan2(x.z, x.x)
        return ((Double(az) * 180 / .pi + 720).truncatingRemainder(dividingBy: 360), Double((v.x * v.x + v.z * v.z).squareRoot()), Double(v.y))
    }

    private static func rows(_ T: simd_float4x4) -> [Float] {
        var out: [Float] = []
        for r in 0..<4 { for c in 0..<4 { out.append(T[c][r]) } }
        return out
    }

    private static func tracking(_ c: ARCamera) -> String {
        switch c.trackingState {
        case .normal: return "normal"
        case .limited: return "limited"
        case .notAvailable: return "not-available"
        }
    }
}

// MARK: - view

struct SnapARView: UIViewRepresentable {
    let capture: SnapCapture

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        capture.start(on: view)
        return view
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    static func dismantleUIView(_ uiView: ARView, coordinator: ()) { uiView.session.pause() }
}

struct SnapView: View {
    @ObservedObject var look: LookClient
    let exit: () -> Void
    @StateObject private var link = SnapLink()
    @StateObject private var capture = SnapCapture()
    @StateObject private var store = ScanStore()
    @State private var subject = ""
    @FocusState private var typing: Bool

    private var others: [SnapLink.Peer] { link.peers.filter { $0.id != link.letter } }
    private var midSet: Bool { capture.shotsTaken > 0 && capture.shotsTaken < capture.shots }

    var body: some View {
        ZStack {
            SnapARView(capture: capture).ignoresSafeArea()
            skeleton.ignoresSafeArea().allowsHitTesting(false)
            VStack(spacing: 10) {
                checks
                Spacer()
                if let n = capture.countdown {
                    Text("\(n)").font(.system(size: 170, weight: .heavy, design: .rounded)).shadow(radius: 8)
                    Spacer()
                }
                controls
            }
            .foregroundStyle(.white)
            .padding(12)
        }
        .onAppear {
            capture.link = link
            link.onGo = { capture.arm($0, letter: link.letter.isEmpty ? "x" : link.letter) }
            link.onReset = { capture.reset() }
            link.start(look)
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            link.stop()
            capture.pause()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: capture.finished) { _, id in if let id { store.send(id, look: look) } }
    }

    /// Everyone connected sees the mark and the whole person.
    private var ready: Bool {
        link.connected && !others.isEmpty && capture.marker && capture.body.seen == "whole" && others.allSatisfy { $0.marker && $0.body == "whole" }
    }

    /// The stick figure over the camera view: green when the whole body is in the picture, orange when it is not.
    private var skeleton: some View {
        Canvas { ctx, size in
            let j = capture.body.joints
            guard !j.isEmpty else { return }
            // the camera view fills the screen with the picture, cropping what doesn't fit
            let h = max(size.height, size.width / capture.aspect), w = h * capture.aspect
            func at(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - 0.5) * w + size.width / 2, y: (p.y - 0.5) * h + size.height / 2) }
            let colour: Color = capture.body.seen == "whole" ? .green : .orange
            var lines = Path()
            for (a, b) in SnapBody.bones {
                if let p = j[a], let q = j[b] { lines.move(to: at(p)); lines.addLine(to: at(q)) }
            }
            ctx.stroke(lines, with: .color(colour), style: StrokeStyle(lineWidth: 5, lineCap: .round))
            for p in j.values {
                let c = at(p)
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)), with: .color(.white))
            }
        }
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: 5) {
            check(link.connected, link.connected
                  ? "studio connected, this is phone \(link.letter.uppercased())" + (link.rttMs.map { String(format: " · clock ±%.0f ms", $0 / 2) } ?? "")
                  : link.message)
            check(capture.marker, capture.marker
                  ? String(format: "mark found · %.2f m away · lens %.2f m up", capture.dist, capture.height) : "floor mark not found yet")
            check(capture.track == "normal", "tracking \(capture.track)" + (capture.lidar ? " · LiDAR" : " · no LiDAR on this phone"))
            check(capture.body.seen == "whole", capture.body.seen == "whole" ? "whole body in the picture, head to feet"
                  : capture.body.seen == "part" ? "body found, but \(capture.body.note)" : "nobody in the picture yet")
            if others.isEmpty { check(false, "no other phone yet") }
            ForEach(others) { p in
                let apart = abs((p.az - capture.az + 540).truncatingRemainder(dividingBy: 360) - 180)
                let place = p.marker && capture.marker
                    ? String(format: " · %.2f m away from the mark · %.0f° round from this one", p.dist, apart) : " · hasn't found the mark"
                let sees = ["whole": " · whole body", "part": " · body cut off", "none": " · sees nobody"][p.body] ?? ""
                check(p.marker && (p.body.isEmpty || p.body == "whole"), "phone \(p.id.uppercased())" + place + sees)
            }
            if !others.isEmpty {
                check(ready, ready ? "READY: all \(others.count + 1) phones see the mark and the whole body" : "not ready yet")
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
            }
        }
        .font(.system(size: 13, weight: .semibold, design: .rounded))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 16))
    }

    private func check(_ ok: Bool, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(ok ? .green : .orange)
            Text(text)
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Text(capture.status).font(.system(size: 17, weight: .bold, design: .rounded)).multilineTextAlignment(.center)
            if !store.progress.isEmpty { Text(store.progress).font(.system(size: 13, design: .rounded)) }
            if !midSet && capture.countdown == nil {
                TextField("who", text: $subject).textFieldStyle(.roundedBorder).foregroundStyle(.black)
                    .focused($typing).submitLabel(.done).onSubmit { typing = false }
            }
            Button {
                typing = false
                link.send(["op": "fire", "name": subject, "delay": 10])
            } label: {
                Text(midSet ? "SNAP BOTH SIDES" : link.shots < 2 ? "SNAP" : "SNAP FRONT + BACK").font(.system(size: 24, weight: .heavy, design: .rounded))
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(link.connected && capture.countdown == nil ? Color.green : Color.gray, in: RoundedRectangle(cornerRadius: 16))
            }
            .disabled(!link.connected || capture.countdown != nil)
            HStack {
                Button("Back") { exit() }
                Spacer()
                Button("Find mark again") { capture.findMark() }.disabled(midSet || capture.countdown != nil)
                Spacer()
                Button("Start over") { link.send(["op": "reset"]); capture.reset() }
            }
            .font(.system(size: 15, weight: .semibold, design: .rounded))
        }
        .padding(14)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 20))
    }
}
