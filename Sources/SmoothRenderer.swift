import MetalKit
import QuartzCore

/// Draws VLC's frames and creates extra in-between ones.
///
/// It only ever adds pictures. Video is shown a fixed `latency` late and the player
/// delays audio by the same constant amount from the start, so neither the playback
/// speed nor the audio is touched while a film is running.
final class SmoothRenderer {
    static let latency = 0.060

    private struct Slot {
        let color: MTLTexture, l4: MTLTexture, l16: MTLTexture
        let coarse: MTLTexture, fine: MTLTexture, motion: MTLTexture
        var time: Double = 0
        var linked = false   // motion from the previous frame is valid
    }
    private struct Uni { var t: Float; var interpolate: UInt32 }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let down, coarse, fine, median: MTLComputePipelineState
    private let pipe: MTLRenderPipelineState
    private let lock = NSLock()
    private var slots: [Slot] = []
    private var order: [Int] = []          // slot indexes, oldest first
    private var size = (w: 0, h: 0)
    private var interval = 1.0 / 24
    private var lastArrival = 0.0
    private var slowFrames = 0
    private var restUntil = 0.0            // interpolation paused while the GPU cools off
    private var _enabled = true

    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue } }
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
        view.device = dev
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = UIScreen.main.maximumFramesPerSecond
    }

    private func texture(_ f: MTLPixelFormat, _ w: Int, _ h: Int, cpu: Bool = false) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: max(1, w), height: max(1, h), mipmapped: false)
        d.usage = cpu ? [.shaderRead] : [.shaderRead, .shaderWrite]
        d.storageMode = cpu ? .shared : .private
        return device.makeTexture(descriptor: d)
    }

    private func rebuild(_ w: Int, _ h: Int) {
        slots = []; order = []; prepared = []; size = (w, h)
        let w4 = (w + 3) / 4, h4 = (h + 3) / 4, w16 = (w4 + 3) / 4, h16 = (h4 + 3) / 4
        for _ in 0..<7 {
            guard let c = texture(.rgba8Unorm, w, h, cpu: true), let l4 = texture(.r16Float, w4, h4),
                  let l16 = texture(.r16Float, w16, h16), let m1 = texture(.rgba16Float, w16, h16),
                  let m2 = texture(.rgba16Float, w16, h16), let m3 = texture(.rgba16Float, w16, h16)
            else { slots = []; return }
            slots.append(Slot(color: c, l4: l4, l16: l16, coarse: m1, fine: m2, motion: m3))
        }
    }

    /// Called on VLC's video thread.
    func push(_ pixels: UnsafeRawPointer, width: Int, height: Int, stride: Int) {
        let now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        if size.w != width || size.h != height || slots.isEmpty { rebuild(width, height) }
        guard !slots.isEmpty else { return }

        // Even out arrival jitter. After a gap, start clean: no catching up, no fast-forward.
        let gap = now - lastArrival
        var stamp = now, continuous = false
        if let last = order.last, gap < 0.15 {
            if gap > 0.008 { interval += (min(max(gap, 1.0 / 65), 0.1) - interval) * 0.08 }
            let predicted = slots[last].time + interval
            let err = now - predicted
            if abs(err) < interval * 0.75 { stamp = predicted + err * 0.12 }
            stamp = max(stamp, slots[last].time + 0.002)
            continuous = true
        }
        lastArrival = now

        // Keep a few frames of history so the GPU never reads a texture being overwritten.
        let i = order.count < slots.count ? order.count : order.removeFirst()
        slots[i].color.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels, bytesPerRow: stride)
        slots[i].time = stamp
        slots[i].linked = false

        // Material already near the display rate gains nothing from interpolation.
        let wanted = _enabled && interval > 1.0 / 50 && now > restUntil
        if wanted, let cb = queue.makeCommandBuffer(), let e = cb.makeComputeCommandEncoder() {
            let s = slots[i]
            var color: UInt32 = 1
            run(e, down, [s.color, s.l4], s.l4, &color)
            color = 0
            run(e, down, [s.l4, s.l16], s.l16, &color)
            if continuous, let p = order.last {
                let a = slots[p]
                if prepared.contains(p) {
                    run(e, coarse, [a.l16, s.l16, s.coarse], s.coarse, nil)
                    run(e, fine, [a.l4, s.l4, s.coarse, s.fine], s.fine, nil)
                    run(e, median, [s.fine, s.motion], s.motion, nil)
                    slots[i].linked = true
                }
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
    private var prepared = Set<Int>()      // slots whose brightness maps are filled in

    /// If motion search can't keep up, rest for a while instead of stuttering.
    private func measured(_ seconds: Double) {
        lock.withLock {
            slowFrames = seconds > interval * 0.45 ? slowFrames + 1 : max(0, slowFrames - 1)
            if slowFrames > 12 { slowFrames = 0; restUntil = CACurrentMediaTime() + 20 }
        }
    }

    private func run(_ e: MTLComputeCommandEncoder, _ p: MTLComputePipelineState, _ tex: [MTLTexture],
                     _ out: MTLTexture, _ flag: UnsafeMutablePointer<UInt32>?) {
        e.setComputePipelineState(p)
        for (i, t) in tex.enumerated() { e.setTexture(t, index: i) }
        if let flag { e.setBytes(flag, length: 4, index: 0) }
        let w = p.threadExecutionWidth
        e.dispatchThreads(MTLSize(width: out.width, height: out.height, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: w, height: max(1, p.maxTotalThreadsPerThreadgroup / w), depth: 1))
    }

    func reset() { lock.withLock { order = []; prepared = []; slots = []; lastArrival = 0 } }

    @MainActor func render(in view: MTKView) {
        lock.lock(); defer { lock.unlock() }
        guard let last = order.last, let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable, let cb = queue.makeCommandBuffer(),
              let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        // Find the pair of real frames around the moment being shown.
        let show = CACurrentMediaTime() - Self.latency
        var b = last, a = last, t: Float = 1
        if let k = order.firstIndex(where: { slots[$0].time > show }) {
            b = order[k]
            if k > 0 {
                a = order[k - 1]
                let span = slots[b].time - slots[a].time
                t = Float(min(max((show - slots[a].time) / max(span, 0.001), 0), 1))
                if !slots[b].linked { b = a }   // not smoothed: hold the earlier frame
            }
        }
        var u = Uni(t: t, interpolate: a != b && slots[b].linked && _enabled ? 1 : 0)
        let vw = Float(view.drawableSize.width), vh = Float(max(view.drawableSize.height, 1))
        let va = vw / vh, fa = Float(size.w) / Float(max(size.h, 1))
        var scale = fa > va ? SIMD2<Float>(1, va / fa) : SIMD2<Float>(fa / va, 1)
        e.setRenderPipelineState(pipe)
        e.setVertexBytes(&scale, length: 8, index: 0)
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
    init(_ r: SmoothRenderer) { renderer = r; super.init() }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) { renderer.render(in: view) }
}
