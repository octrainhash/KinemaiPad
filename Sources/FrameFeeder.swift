import Foundation
import CoreVideo
import OpenGLES
import Libmpv

/// Has mpv draw each frame, at the screen's own resolution, into the smooth renderer's surfaces.
final class FrameFeeder {
    private let renderer: SmoothRenderer
    private let work = DispatchQueue(label: "kinema.video", qos: .userInteractive)
    private var ctx: OpaquePointer?
    private var gl: EAGLContext?
    private var glCache: CVOpenGLESTextureCache?
    private var targets: [SmoothRenderer.Target] = []
    private var glTextures: [CVOpenGLESTexture] = []
    private var fbos: [GLuint] = []
    private var size = (w: 0, h: 0)
    private var paused = false
    private(set) var usesGPU = false
    private var copies = false             // draw on the GPU, then copy, when surfaces can't be shared
    private(set) var note = ""
    private var bad = 0, good = 0
    var onFailure: (() -> Void)?           // GPU drawing doesn't work here
    var mode: String { usesGPU ? (copies ? "GPU, copied" : "GPU") : "software" }

    init(_ r: SmoothRenderer) { renderer = r }

    /// Connects to mpv. Must happen before a file is loaded.
    func attach(_ mpv: OpaquePointer, software: Bool = false) -> Bool {
        work.sync {
            if !software && makeGL(mpv) { usesGPU = true } else if !makeSoftware(mpv) { return false }
            mpv_render_context_set_update_callback(ctx, { p in
                guard let p else { return }
                let me = Unmanaged<FrameFeeder>.fromOpaque(p).takeUnretainedValue()
                me.work.async { me.update() }
            }, Unmanaged.passUnretained(self).toOpaque())
            return true
        }
    }

    private func makeGL(_ mpv: OpaquePointer) -> Bool {
        guard let c = EAGLContext(api: .openGLES3), EAGLContext.setCurrent(c) else { note = "no GL context"; return false }
        var cache: CVOpenGLESTextureCache?
        let made = CVOpenGLESTextureCacheCreate(nil, nil, c, nil, &cache)
        // Check that shared surfaces work here before relying on them.
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](), kCVPixelBufferOpenGLESCompatibilityKey: true] as CFDictionary, &pb)
        if made == kCVReturnSuccess, let cache, let pb, wrap(pb, 64, 64, cache) != nil { copies = false } else { copies = true; note = "surfaces not shared (\(made))" }
        var gi = mpv_opengl_init_params(get_proc_address: { _, name in
            guard let name, let b = CFBundleGetBundleWithIdentifier("com.apple.opengles" as CFString) else { return nil }
            return CFBundleGetFunctionPointerForName(b, String(cString: name) as CFString)
        }, get_proc_address_ctx: nil)
        let ok = withUnsafeMutablePointer(to: &gi) { gi in
            var advanced: CInt = 1
            return withUnsafeMutablePointer(to: &advanced) { adv in
                create(mpv, MPV_RENDER_API_TYPE_OPENGL, [mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: gi),
                                                         mpv_render_param(type: MPV_RENDER_PARAM_ADVANCED_CONTROL, data: adv)])
            }
        }
        if ok { gl = c; glCache = cache } else { note += " renderer refused" }
        return ok
    }

    private func makeSoftware(_ mpv: OpaquePointer) -> Bool { create(mpv, MPV_RENDER_API_TYPE_SW, []) }

    private func create(_ mpv: OpaquePointer, _ api: String, _ extra: [mpv_render_param]) -> Bool {
        let name = strdup(api); defer { Darwin.free(name) }
        var p = [mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: name)] + extra + [mpv_render_param()]
        return mpv_render_context_create(&ctx, mpv, &p) >= 0
    }

    private func wrap(_ pb: CVPixelBuffer, _ w: Int, _ h: Int, _ cache: CVOpenGLESTextureCache) -> (CVOpenGLESTexture, GLuint)? {
        var tex: CVOpenGLESTexture?
        guard CVOpenGLESTextureCacheCreateTextureFromImage(nil, cache, pb, nil, GLenum(GL_TEXTURE_2D), GL_RGBA, GLsizei(w), GLsizei(h),
                                                           GLenum(GL_BGRA_EXT), GLenum(GL_UNSIGNED_BYTE), 0, &tex) == kCVReturnSuccess, let tex else { return nil }
        var fbo: GLuint = 0
        glBindTexture(CVOpenGLESTextureGetTarget(tex), CVOpenGLESTextureGetName(tex))
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MIN_FILTER), GL_LINEAR)
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_WRAP_S), GL_CLAMP_TO_EDGE)
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_WRAP_T), GL_CLAMP_TO_EDGE)
        glGenFramebuffers(1, &fbo)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_2D), CVOpenGLESTextureGetName(tex), 0)
        let ok = glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
        if !ok { glDeleteFramebuffers(1, &fbo); return nil }
        return (tex, fbo)
    }

    private var plain: GLuint = 0
    private func makePlain(_ w: Int, _ h: Int) -> GLuint? {
        if plain != 0 { glDeleteTextures(1, &plain); plain = 0 }
        var fbo: GLuint = 0
        glGenTextures(1, &plain); glBindTexture(GLenum(GL_TEXTURE_2D), plain)
        glTexImage2D(GLenum(GL_TEXTURE_2D), 0, GL_RGBA8, GLsizei(w), GLsizei(h), 0, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), nil)
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MIN_FILTER), GL_LINEAR)
        glGenFramebuffers(1, &fbo); glBindFramebuffer(GLenum(GL_FRAMEBUFFER), fbo)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_2D), plain, 0)
        let ok = glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
        return ok ? fbo : nil
    }

    func resize(_ w: Int, _ h: Int) {
        work.async { [self] in
            guard ctx != nil, w > 1, h > 1, w != size.w || h != size.h else { return }
            if paused { size = (0, 0); return }
            size = (w, h)
            if let gl { EAGLContext.setCurrent(gl) }
            if !fbos.isEmpty { glDeleteFramebuffers(GLsizei(fbos.count), &fbos) }
            fbos = []; glTextures = []
            targets = renderer.resize(w, h)
            if usesGPU, copies {
                if let f = makePlain(w, h) { fbos = [f] } else { targets = []; fail() }
            } else if usesGPU, let glCache {
                CVOpenGLESTextureCacheFlush(glCache, 0)
                for t in targets {
                    guard let (tex, fbo) = wrap(t.buffer, w, h, glCache) else { targets = []; fail(); break }
                    glTextures.append(tex); fbos.append(fbo)
                }
            }
            draw(redraw: true)
        }
    }

    private func fail() { let f = onFailure; onFailure = nil; DispatchQueue.main.async { f?() } }

    private func update() {
        guard let ctx else { return }
        let flags = mpv_render_context_update(ctx)
        if flags & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0 { draw(redraw: false) }
    }

    private func draw(redraw: Bool) {
        guard let ctx else { return }
        var info = mpv_render_frame_info()
        withUnsafeMutablePointer(to: &info) { p in
            _ = mpv_render_context_get_info(ctx, mpv_render_param(type: MPV_RENDER_PARAM_NEXT_FRAME_INFO, data: p))
        }
        let repeated = redraw || info.flags & UInt64(MPV_RENDER_FRAME_INFO_REDRAW.rawValue | MPV_RENDER_FRAME_INFO_REPEAT.rawValue) != 0
        var one: CInt = 1, zero: CInt = 0
        guard !paused, !targets.isEmpty, let i = renderer.acquire(), i < targets.count else {
            // Nothing to draw into right now, but mpv still has to move on.
            withUnsafeMutablePointer(to: &one) { s in
                var p = [mpv_render_param(type: MPV_RENDER_PARAM_SKIP_RENDERING, data: s), mpv_render_param()]
                mpv_render_context_render(ctx, &p)
            }
            return
        }
        if usesGPU, let gl {
            EAGLContext.setCurrent(gl)
            while glGetError() != GLenum(GL_NO_ERROR) {}
            var result: CInt = 0
            let target = fbos[copies ? 0 : i]
            var fbo = mpv_opengl_fbo(fbo: Int32(target), w: Int32(size.w), h: Int32(size.h), internal_format: GL_RGBA8)
            withUnsafeMutablePointer(to: &fbo) { f in withUnsafeMutablePointer(to: &zero) { flip in
                var p = [mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: f),
                         mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: flip), mpv_render_param()]
                result = mpv_render_context_render(ctx, &p)
            } }
            if copies {
                let pb = targets[i].buffer
                CVPixelBufferLockBaseAddress(pb, [])
                glBindFramebuffer(GLenum(GL_FRAMEBUFFER), target)
                glPixelStorei(GLenum(GL_PACK_ROW_LENGTH), GLint(CVPixelBufferGetBytesPerRow(pb) / 4))
                glReadPixels(0, 0, GLsizei(size.w), GLsizei(size.h), GLenum(GL_BGRA_EXT), GLenum(GL_UNSIGNED_BYTE), CVPixelBufferGetBaseAddress(pb))
                glPixelStorei(GLenum(GL_PACK_ROW_LENGTH), 0)
                glBindFramebuffer(GLenum(GL_FRAMEBUFFER), 0)
                CVPixelBufferUnlockBaseAddress(pb, [])
            } else { glFinish() }   // Metal reads this surface next
            if good < 30 {
                let e = glGetError()
                if result < 0 || e != GLenum(GL_NO_ERROR) { bad += 1; note = "GL error \(e), result \(result)"; if bad == 5 { fail() } } else { good += 1 }
            }
        } else {
            let pb = targets[i].buffer
            CVPixelBufferLockBaseAddress(pb, [])
            var dims = [CInt(size.w), CInt(size.h)]
            var stride = CVPixelBufferGetBytesPerRow(pb)
            let format = strdup("bgr0"); defer { Darwin.free(format) }
            dims.withUnsafeMutableBufferPointer { d in withUnsafeMutablePointer(to: &stride) { s in
                var p = [mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE, data: d.baseAddress),
                         mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT, data: format),
                         mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE, data: s),
                         mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER, data: CVPixelBufferGetBaseAddress(pb)), mpv_render_param()]
                mpv_render_context_render(ctx, &p)
            } }
            CVPixelBufferUnlockBaseAddress(pb, [])
        }
        renderer.commit(i, repeated: repeated)
        mpv_render_context_report_swap(ctx)
    }

    /// iOS forbids GPU work in the background, so everything stops before the app is suspended.
    func setPaused(_ p: Bool) {
        renderer.suspended = p
        work.sync {
            paused = p
            if p, let gl { EAGLContext.setCurrent(gl); glFinish() }
        }
    }

    /// Must run before mpv itself is shut down.
    func detach() {
        work.sync {
            guard let c = ctx else { return }
            mpv_render_context_set_update_callback(c, nil, nil)
            if let gl { EAGLContext.setCurrent(gl) }
            mpv_render_context_free(c)
            ctx = nil
            if !fbos.isEmpty { glDeleteFramebuffers(GLsizei(fbos.count), &fbos) }
            fbos = []; glTextures = []; targets = []
            EAGLContext.setCurrent(nil)
        }
        // Lets any update already queued finish while this object still exists.
        work.sync {}
    }
}
