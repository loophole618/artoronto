// The stuffy costume: loads a .stuffy file from the phone, follows the figure's joints, draws over the camera picture.
import Foundation
import UIKit
import Metal
import RealityKit
import ARKit

final class StuffyLayer {
    /// Set from the buttons: is the figure wearing it?
    var on = false
    weak var arView: ARView?
    var onStatus: ((String) -> Void)?
    private(set) var name = ""
    var loaded: Bool { rig != nil }

    private var rig: StuffyRig?
    private var file: StuffyFile?
    private var renderer: StuffyRenderer?
    private var rendererCount = 0
    private let lock = NSLock()
    private var bones: [simd_float4x4]?
    private var pending: ((CGImage?) -> Void)?
    private var lastUpdate: CFTimeInterval = 0
    private var tint = SIMD3<Float>(1, 1, 1)
    private var lastFrame: CFTimeInterval = 0
    private var frameTime = 1.0 / 60
    private var lastReport: CFTimeInterval = 0

    /// The first .stuffy file in the app's own folder (Files > On My iPhone > ARToronto).
    static func find() -> URL? {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let all = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return all.filter { $0.pathExtension.lowercased() == "stuffy" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.first
    }

    func load(url: URL, done: @escaping (Bool) -> Void) {
        onStatus?("reading \(url.lastPathComponent)…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let f = try? StuffyFile(url: url)
            DispatchQueue.main.async {
                guard let self else { return }
                guard let f, let r = StuffyRig(f.meta) else {
                    self.onStatus?("couldn't read \(url.lastPathComponent)")
                    done(false)
                    return
                }
                self.lock.lock()
                self.file = f
                self.bones = nil
                self.lock.unlock()
                self.rig = r
                self.name = f.meta.name
                self.onStatus?("\(f.meta.name) · \(f.count) splats, ready")
                done(true)
            }
        }
    }

    /// From the figure, with the joints where it wants them drawn. Main thread.
    func follow(_ joints: [String: SIMD3<Float>], head: simd_quatf) {
        guard on, let rig else { return }
        let now = CACurrentMediaTime()
        let dt = Float(min(max(now - lastUpdate, 0), 0.05))
        if now - lastUpdate > 0.5 { rig.reset() }
        lastUpdate = now
        guard rig.update(joints, head: simd_float3x3(head), dt: dt) else { return }
        lock.lock()
        bones = rig.out
        lock.unlock()
    }

    func hide() {
        lock.lock()
        bones = nil
        lock.unlock()
    }

    /// The costume alone, for LOOK and LIVE (ARView.snapshot doesn't include it).
    func captureOverlay(_ done: @escaping (CGImage?) -> Void) {
        lock.lock()
        let showing = on && bones != nil
        if showing { pending = done }
        lock.unlock()
        guard showing else { done(nil); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if let late = self?.takePending() { late(nil) }
        }
    }

    private func takePending() -> ((CGImage?) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        let p = pending
        pending = nil
        return p
    }

    /// Runs after the camera picture and any other splats are in the target texture. Render thread.
    func postProcess(_ ctx: ARView.PostProcessContext) {
        lock.lock()
        let bones = self.bones, file = self.file
        lock.unlock()
        guard on, let bones, let file, let arView, let frame = arView.session.currentFrame else { return }
        if renderer == nil || rendererCount != file.count {
            rendererCount = file.count
            renderer = StuffyRenderer(device: ctx.device, splats: file.splats, count: file.count)
            if renderer == nil { report("\(name): the renderer didn't start"); return }
        }
        guard let renderer else { return }
        let target = ctx.targetColorTexture
        let projection = frame.camera.projectionMatrix(for: .portrait, viewportSize: arView.bounds.size, zNear: 0.05, zFar: 200)
        let view = frame.camera.viewMatrix(for: .portrait)
        light(frame.lightEstimate)
        renderer.bend(bones, into: ctx.commandBuffer)
        renderer.draw(into: target, buffer: ctx.commandBuffer, view: view, projection: projection, tint: tint, clear: false)
        renderer.sortAfter(ctx.commandBuffer, view: view)
        if let done = takePending() { capture(ctx, renderer, view, projection, done) }

        let now = CACurrentMediaTime()
        if lastFrame > 0 { frameTime += (min(now - lastFrame, 0.2) - frameTime) * 0.05 }
        lastFrame = now
        if now - lastReport > 1 {
            lastReport = now
            report(String(format: "%@ · %d splats · %.0f fps · sort %.0f ms · picture %d", name, file.count, 1 / frameTime,
                          renderer.sortMs, Int(target.pixelFormat.rawValue)))
        }
    }

    private func report(_ text: String) {
        appLog.notice("app: stuffy \(text, privacy: .public)")
        DispatchQueue.main.async { self.onStatus?(text) }
    }

    /// It stands in the room's light: dimmer in a dim room, warmer under a lamp.
    private func light(_ e: ARLightEstimate?) {
        guard let e else { return }
        let k = min(max(pow(Float(e.ambientIntensity) / 1000, 0.6), 0.4), 1.15)
        let warm = min(max((6500 - Float(e.ambientColorTemperature)) / 3000, -0.5), 1)
        let want = SIMD3<Float>(1 + 0.08 * warm, 1, 1 - 0.16 * warm) * k
        tint += (want - tint) * 0.05
    }

    private func capture(_ ctx: ARView.PostProcessContext, _ renderer: StuffyRenderer, _ view: simd_float4x4,
                         _ projection: simd_float4x4, _ done: @escaping (CGImage?) -> Void) {
        // not the _srgb kind: the photo is put together in ordinary picture values, and edges blended in linear light left a pale outline
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: ctx.targetColorTexture.width,
                                                         height: ctx.targetColorTexture.height, mipmapped: false)
        d.usage = [.renderTarget]
        d.storageMode = .shared
        guard let tex = ctx.device.makeTexture(descriptor: d) else {
            DispatchQueue.main.async { done(nil) }
            return
        }
        renderer.draw(into: tex, buffer: ctx.commandBuffer, view: view, projection: projection, tint: tint, clear: true)
        ctx.commandBuffer.addCompletedHandler { _ in
            let w = tex.width, h = tex.height, row = w * 4
            var bytes = [UInt8](repeating: 0, count: row * h)
            tex.getBytes(&bytes, bytesPerRow: row, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            let image = CGDataProvider(data: Data(bytes) as CFData).flatMap {
                CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info, provider: $0,
                        decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            }
            DispatchQueue.main.async { done(image) }
        }
    }
}
