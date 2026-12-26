#import "VLCFrameTap.h"
#import <dlfcn.h>
#import <objc/runtime.h>

@interface VLCMediaPlayer (KinemaBridge)
@property (readonly) void *libVLCMediaPlayer;
@end

typedef void *(*lock_cb)(void *, void **);
typedef void (*unlock_cb)(void *, void *, void *const *);
typedef void (*display_cb)(void *, void *);
typedef unsigned (*format_cb)(void **, char *, unsigned *, unsigned *, unsigned *, unsigned *);
typedef void (*cleanup_cb)(void *);
typedef void (*set_callbacks_fn)(void *, lock_cb, unlock_cb, display_cb, void *);
typedef void (*set_format_fn)(void *, format_cb, cleanup_cb);

static const unsigned kMaxW = 1920, kMaxH = 1080;

@implementation VLCFrameTap {
    void *_buf;
    unsigned _w, _h, _stride;
}

static void *tap_lock(void *opaque, void **planes) {
    VLCFrameTap *t = (__bridge VLCFrameTap *)opaque;
    planes[0] = t->_buf;
    return NULL;
}

static void tap_unlock(void *opaque, void *pic, void *const *planes) {}

static void tap_display(void *opaque, void *pic) {
    @autoreleasepool {
        VLCFrameTap *t = (__bridge VLCFrameTap *)opaque;
        void (^cb)(const void *, int, int, int) = t.onFrame;
        if (cb && t->_buf) cb(t->_buf, (int)t->_w, (int)t->_h, (int)t->_stride);
    }
}

static unsigned tap_format(void **opaque, char *chroma, unsigned *w, unsigned *h, unsigned *pitches, unsigned *lines) {
    VLCFrameTap *t = (__bridge VLCFrameTap *)*opaque;
    if (*w == 0 || *h == 0) return 0;
    double s = MIN(1.0, MIN((double)kMaxW / *w, (double)kMaxH / *h));
    unsigned nw = MAX(16u, ((unsigned)lround(*w * s)) & ~1u);
    unsigned nh = MAX(16u, ((unsigned)lround(*h * s)) & ~1u);
    unsigned stride = (nw * 4 + 63) & ~63u;
    free(t->_buf);
    t->_buf = NULL;
    // VLC may write whole aligned macroblocks, so leave some spare lines.
    if (posix_memalign(&t->_buf, 64, (size_t)stride * (nh + 32)) != 0) { t->_buf = NULL; return 0; }
    memset(t->_buf, 0, (size_t)stride * (nh + 32));
    t->_w = nw; t->_h = nh; t->_stride = stride;
    memcpy(chroma, "RGBA", 4);
    *w = nw; *h = nh; pitches[0] = stride; lines[0] = nh;
    return 1;
}

static void tap_cleanup(void *opaque) {}

+ (BOOL)isAvailable {
    return dlsym(RTLD_DEFAULT, "libvlc_video_set_callbacks") != NULL
        && dlsym(RTLD_DEFAULT, "libvlc_video_set_format_callbacks") != NULL
        && [VLCMediaPlayer instancesRespondToSelector:@selector(libVLCMediaPlayer)];
}

- (BOOL)attachToPlayer:(VLCMediaPlayer *)player {
    set_callbacks_fn setCallbacks = (set_callbacks_fn)dlsym(RTLD_DEFAULT, "libvlc_video_set_callbacks");
    set_format_fn setFormat = (set_format_fn)dlsym(RTLD_DEFAULT, "libvlc_video_set_format_callbacks");
    if (!setCallbacks || !setFormat || ![player respondsToSelector:@selector(libVLCMediaPlayer)]) return NO;
    void *mp = player.libVLCMediaPlayer;
    if (!mp) return NO;
    // The tap has to outlive the player, whose video thread calls into it.
    static char key;
    objc_setAssociatedObject(player, &key, self, OBJC_ASSOCIATION_RETAIN);
    setCallbacks(mp, tap_lock, tap_unlock, tap_display, (__bridge void *)self);
    setFormat(mp, tap_format, tap_cleanup);
    return YES;
}

- (void)dealloc { free(_buf); }
@end
