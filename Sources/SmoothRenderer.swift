import MetalKit
import QuartzCore
import CoreVideo

/// Shows the frames mpv draws and creates extra in-between ones.
///
/// It only ever adds pictures. Video is shown a fixed `latency` late and mpv delays audio
/// by the same constant amount, so playback speed and audio pitch are never touched.
final class SmoothRenderer {
    static let latency = 0.060

    struct Target { let buffer: CVPixelBuffer; let index: Int; let generation: Int }
    private struct Slot {
        let buffer: CVPixelBuffer
        let keep: CVMetalTexture
        let color: MTLTexture, l4: MTLTexture, l16: MTLTexture
        let coarse: MTLTexture, fine: MTLTexture, motion: MTLTexture
        var time: Double = 0
        var linked = false      // motion from the previous frame is valid
    }
    private struct Uni { var t: Float; var interpolate: UInt32 }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let down, coarse, fine, median: MTLComputePipelineState
    private let pipe: MTLRenderPipelineState
    private var cache: CVMetalTextureCache?
    private let lock = NSLock()
    private var slots: [Slot] = []
    private var order: [Int] = []          // slot indexes, oldest first
    private var free: [Int] = []
    private var prepared = Set<Int>()      // slots whose brightness maps are filled in
    private var generation = 0
    private var interval = 1.0 / 24
    private var lastArrival = 0.0
    private var slowFrames = 0
    private var restUntil = 0.0            // interpolation paused while the GPU can't keep up
    private var stopped = false
    private var shown = 0, made = 0, received = 0

    /// (real frames received, pictures shown, of those created in between)
    var counts: (Int, Int, Int) { lock.withLock { (received, shown, made) } }
    var suspended: Bool {
        get { lock.withLock { stopped } }
        set { lock.withLock { stopped = newValue; lastArrival = 0 } }
    }

    @MainActor init?(view: MTKView) {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(),
              let lib = dev.makeDefaultLibrary() else { return nil }
        func compute(_ n: String) -> MTLComputePipelineState? {
            lib.makeFunction(name: n).flatMap { try? dev.makeComputePipelineState(function: $0) }
        }
        let rd = MTLRenderPipelineDescriptor()
        rd.vertexFunction = lib.makeFunction(name: "quadVertex")
        rd.fragmentFunction = lib.makeFunction(name: "quadFragment")
        rd.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let a = compute("lumaDown4"), let b = compute("motionCoarse"), let c = compute("motionFine"),
              let d = compute("motionMedian"), let r = try? dev.makeRenderPipelineState(descriptor: rd) else { return nil }
        device = dev; queue = q; down = a; coarse = b; fine = c; median = d; pipe = r
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &cache)
        guard cache != nil else { return nil }
        view.device = dev
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = UIScreen.main.maximumFramesPerSecond
    }

    private func texture(_ f: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: max(1, w), height: max(1, h), mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .private
        return device.makeTexture(descriptor: d)
    }

    /// Makes drawing surfaces of the given size. Called on the video thread.
    func resize(_ w: Int, _ h: Int) -> [Target] {
        guard let cache else { return [] }
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
                                      kCVPixelBufferMetalCompatibilityKey: true,
                                      kCVPixelBufferOpenGLESCompatibilityKey: true]
        let w4 = (w + 3) / 4, h4 = (h + 3) / 4, w16 = (w4 + 3) / 4, h16 = (h4 + 3) / 4
        var new: [Slot] = []
        for _ in 0..<7 {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
            guard let pb else { break }
            var ct: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &ct)
            guard let ct, let color = CVMetalTextureGetTexture(ct),
                  let l4 = texture(.r16Float, w4, h4), let l16 = texture(.r16Float, w16, h16),
                  let m1 = texture(.rgba16Float, w16, h16), let m2 = texture(.rgba16Float, w16, h16),
                  let m3 = texture(.rgba16Float, w16, h16) else { break }
            new.append(Slot(buffer: pb, keep: ct, color: color, l4: l4, l16: l16, coarse: m1, fine: m2, motion: m3))
        }
        lock.lock(); defer { lock.unlock() }
        generation += 1
        slots = new.count == 7 ? new : []
        order = []; prepared = []; free = Array(slots.indices); lastArrival = 0
        return slots.indices.map { Target(buffer: slots[$0].buffer, index: $0, generation: generation) }
    }

    /// The surface to draw the next frame into. It isn't on screen or being read.
    func acquire() -> Int? {
        lock.withLock {
            if let i = free.popLast() { return i }
            return order.isEmpty ? nil : order.removeFirst()
        }
    }

    /// Hands over a finished frame. `repeated` means the same picture was redrawn.
    func commit(_ i: Int, repeated: Bool) {
        let now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        guard slots.indices.contains(i) else { return }
        slots[i].linked = false
        if repeated, let last = order.last {
            slots[i].time = slots[last].time + 0.0005
            prepared.remove(i)
            order.append(i)
            return
        }
        received += 1

        // Even out arrival jitter. After a gap, start clean: no catching up, no fast-forward.
        let gap = now - lastArrival
        var stamp = now, continuous = false
        if let last = order.last, gap < 0.15 {
            if gap > 0.004 { interval += (min(max(gap, 1.0 / 125), 0.1) - interval) * 0.08 }
            let predicted = slots[last].time + interval
            let err = now - predicted
            if abs(err) < interval * 0.75 { stamp = predicted + err * 0.12 }
            stamp = max(stamp, slots[last].time + 0.002)
            continuous = true
        }
        lastArrival = now
        slots[i].time = stamp

        // Material already near 60 fps gains nothing from interpolation.
        let wanted = !stopped && interval > 1.0 / 50 && now > restUntil
        if wanted, let cb = queue.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() {
            let s = slots[i]
            run(e, down, [s.color, s.l4], s.l4, 1)
            run(e, down, [s.l4, s.l16], s.l16, 0)
            if continuous, let p = order.last, prepared.contains(p) {
                let a = slots[p]
                run(e, coarse, [a.l16, s.l16, s.coarse], s.coarse, nil)
                run(e, fine, [a.l4, s.l4, s.coarse, s.fine], s.fine, nil)
                run(e, median, [s.fine, s.motion], s.motion, nil)
                slots[i].linked = true
            }
            prepared.insert(i)
            e.endEncoding()
            cb.addCompletedHandler { [weak self] b in self?.measured(b.gpuEndTime - b.gpuStartTime) }
            cb.commit()
        } else {
            prepared.remove(i)
        }
        order.append(i)
    }

    /// If motion search can't keep up, rest for a while instead of stuttering.
    private func measured(_ seconds: Double) {
        lock.withLock {
            slowFrames = seconds > interval * 0.45 ? slowFrames + 1 : max(0, slowFrames - 1)
            if slowFrames > 12 { slowFrames = 0; restUntil = CACurrentMediaTime() + 20 }
        }
    }

    private func run(_ e: MTLComputeCommandEncoder, _ p: MTLComputePipelineState, _ tex: [MTLTexture], _ out: MTLTexture, _ flag: UInt32?) {
        e.setComputePipelineState(p)
        for (i, t) in tex.enumerated() { e.setTexture(t, index: i) }
        if var f = flag { e.setBytes(&f, length: 4, index: 0) }
        // Whole groups work on every GPU; writes past the edge are ignored.
        e.dispatchThreadgroups(MTLSize(width: (out.width + 7) / 8, height: (out.height + 7) / 8, depth: 1),
                               threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    }

    @MainActor func render(in view: MTKView) {
        // Waiting for the screen happens before taking the lock, so it can't hold up the video thread.
        if suspended { return }
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer() else { return }
        lock.lock(); defer { lock.unlock() }
        guard let last = order.last, let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        // Find the pair of real frames around the moment being shown.
        let show = CACurrentMediaTime() - Self.latency
        var a = last, b = last, t: Float = 1
        if let k = order.firstIndex(where: { slots[$0].time > show }) {
            b = order[k]; a = b
            if k > 0 {
                a = order[k - 1]
                t = Float(min(max((show - slots[a].time) / max(slots[b].time - slots[a].time, 0.001), 0), 1))
                if !slots[b].linked { b = a }   // not smoothed: hold the earlier frame
            }
        }
        let mix = a != b
        var u = Uni(t: t, interpolate: mix ? 1 : 0)
        shown += 1
        if mix && t > 0.02 && t < 0.98 { made += 1 }
        e.setRenderPipelineState(pipe)
        e.setFragmentTexture(slots[a].color, index: 0)
        e.setFragmentTexture(slots[b].color, index: 1)
        e.setFragmentTexture(slots[b].motion, index: 2)
        e.setFragmentBytes(&u, length: MemoryLayout<Uni>.stride, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
        cb.present(drawable)
        cb.commit()
    }
}

/// Hooks the renderer up to the screen's refresh.
final class SmoothViewDriver: NSObject, MTKViewDelegate {
    let renderer: SmoothRenderer
    var onResize: ((Int, Int) -> Void)?
    init(_ r: SmoothRenderer) { renderer = r; super.init() }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { onResize?(Int(size.width), Int(size.height)) }
    func draw(in view: MTKView) { renderer.render(in: view) }
}
