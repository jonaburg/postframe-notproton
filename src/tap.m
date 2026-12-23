// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Jonathan Burga
//
// PostframeNotProton: the NotProton plugin that hands a game's frames to Postframe.app. NotProton loads it into the
// processes of a game's launch; in the one that presents the game's Metal frames it copies each finished frame into
// one of a few IOSurfaces that Postframe.app lent it, and tells the app (tap_protocol.h). It contains no frame
// generation: Postframe.app does everything else. Active whenever loaded; POSTFRAME_TAP=0 turns it off.
//
// The render-size redirect. A game that renders below its window's size draws its 3D world small (Elden Ring:
// 1024x576 in a 2048x1326 window) and enlarges it in its last pass into its full-size buffer, together with its HUD,
// menus and fades. Anything that takes the finished frame gets the enlarged picture. While Postframe takes frames,
// this tap gives that last pass a target of the game's render size (in the window's shape) instead of the full-size
// buffer, and scales the pass's viewports and scissors as they come. The game's own last pass then draws its complete
// picture at its own resolution; nothing of it has to be understood or replayed, and the full-size pass isn't drawn.
// The render size is that of the largest picture the game drew earlier in the frame with a depth buffer (a scene).
//
// Threads: the game's (the present and pass hooks: a slot check and a copy appended to the game's own work), Metal's
// completion threads (the frame message), and one serial queue of our own (connection, the app's messages, the
// periodic log line). Nothing here ever waits on the app.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <IOSurface/IOSurface.h>
#import <CoreGraphics/CoreGraphics.h>
#import <crt_externs.h>
#import <mach/mach.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <pwd.h>
#import <servers/bootstrap.h>
#import <stdatomic.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <time.h>

#include "tap_protocol.h"

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

// ---------------------------------------------------------------- log

static FILE *g_log;
static os_unfair_lock g_log_lock = OS_UNFAIR_LOCK_INIT;

// ~/Library/Logs/PostframeTap.log, or POSTFRAME_TAP_LOG=<path> (empty, "off" or "0": none). Emptied past 1 MB.
static void log_open(void) {
    const char *p = getenv("POSTFRAME_TAP_LOG");
    if (p && (!*p || !strcmp(p, "off") || !strcmp(p, "0"))) return;
    char path[PATH_MAX];
    if (p) {
        snprintf(path, sizeof path, "%s", p);
    } else {
        const char *home = getenv("HOME");
        struct passwd *pw = home ? NULL : getpwuid(getuid());
        if (!home && pw) home = pw->pw_dir;
        if (!home) return;
        snprintf(path, sizeof path, "%s/Library/Logs/PostframeTap.log", home);
    }
    struct stat st;
    if (stat(path, &st) == 0 && st.st_size > (1 << 20)) truncate(path, 0);
    g_log = fopen(path, "a");
}

__attribute__((format(printf, 1, 2)))
static void tlog(const char *fmt, ...) {
    if (!g_log) return;
    char msg[640];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm;
    localtime_r(&ts.tv_sec, &tm);
    os_unfair_lock_lock(&g_log_lock);
    fprintf(g_log, "%04d-%02d-%02d %02d:%02d:%02d.%03ld [%d] %s\n", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
            tm.tm_hour, tm.tm_min, tm.tm_sec, ts.tv_nsec / 1000000, getpid(), msg);
    fflush(g_log);
    os_unfair_lock_unlock(&g_log_lock);
}

// ---------------------------------------------------------------- state

// What a session is for: the game's frames as they are now. A change starts a new session.
typedef struct {
    uint32_t w, h, fmt, edr;
    char cs[64];
} desc_t;

enum { S_IDLE, S_HELLO, S_LIVE };

static const void *kDrawableTexKey = &kDrawableTexKey;   // on a drawable's texture: it is one
static const void *kPassTargetKey = &kPassTargetKey;     // on a command buffer: the target of the pass being watched
static const void *kSeenKey = &kSeenKey;                 // on a drawable: its present was handled
static const void *kPresentKey = &kPresentKey;           // on a command buffer: the present it carries

static __thread int tl_internal;    // our own Metal work is running on this thread (set only for the call)
static __thread int tl_depth;       // a hook is already running on this thread

// The game's full-size buffer: the picture a presenter (D3DMetal's) copies into the drawable. Followed by object
// (a swap chain rotates through several) and by what it is (a presenter may make a new texture object over the same
// buffer every frame).
static __weak id g_backbuffers[6];
static struct { unsigned long w, h, fmt, type; int set; } g_bb_sig;

// The redirect (g_lock unless noted).
static int g_redirect_on = 1;                         // POSTFRAME_TAP_REDIRECT=0: never (the presented picture goes over)
static __unsafe_unretained id g_redirect_enc;         // the game's pass drawing into our target (its thread only)
static double g_redirect_sx = 1, g_redirect_sy = 1;   // its viewports and scissors are scaled by these
static uint32_t g_redirect_w, g_redirect_h;           // its target's size
static NSMutableDictionary *g_targets;                // our targets by attachment, set, format and size
static unsigned g_set;                                // four sets of targets, one per frame in turn
static id g_frame;                                    // this frame's picture from the redirect
static uint32_t g_frame_w, g_frame_h;
static int g_frame_passes;                            // redirected passes into it this frame
// The game's render size: the largest picture of the window's kind drawn this frame (display formats first; then any
// format: Elden Ring's world is HDR), and the last size found for the same buffer when a frame has none.
static uint32_t g_disp_w, g_disp_h, g_any_w, g_any_h;
static uint32_t g_size_w, g_size_h, g_size_bw, g_size_bh;
static int g_full_scene;   // a scene as large as the window's picture was drawn this frame: nothing is enlarged
static char g_redirect_said[160];

// The connection.
static const char *g_service = TAP_SERVICE;
static id<MTLDevice> g_device;
static id<MTLCommandQueue> g_queue;  // ours: copies of drawables presented on their own
static dispatch_queue_t g_ctl;       // ours: connection, the app's messages, the log timer

// g_port_lock guards g_sp's lifetime (taken before g_lock); g_lock everything else below and above.
static os_unfair_lock g_port_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static int g_state;
static uint64_t g_gen;               // bumped on every session change: late completions of an old ring are ignored
static mach_port_t g_rp;             // our receive port for this session (the app's messages, dead-name notices)
static mach_port_t g_sp;             // the app's session port (send right)
static dispatch_source_t g_src;      // receives on g_rp (ctl queue only)
static NSArray<id<MTLTexture>> *g_ring;
static uint32_t g_count, g_free, g_active;
static desc_t g_sdesc;               // the session's (or the pending hello's) frames
static desc_t g_want;                // the game's frames now
static int g_have_want, g_kicked, g_renew_pending, g_readable;
static uint64_t g_sent_at[TAP_MAX_RING];
static uint64_t g_last_present;      // for the retry: only while the game presents
static uint64_t g_retry_at, g_hello_at;
static int64_t g_index;              // presents of the game's layer so far

// The present hooks' bookkeeping.
static __weak CAMetalLayer *g_target;
static uint64_t g_target_seen;
static id<MTLCommandBuffer> g_last_cb;   // the game's command buffer last committed...
static int g_last_cb_done;               // ... and whether it has completed
static NSMutableArray *g_after_last_cb;  // copies waiting for it (drawables presented on their own)
static id<MTLEvent> g_mtl4_event;
static uint64_t g_mtl4_value;

// Counters: every present of the game's layer ends in exactly one of copied / skipped.
enum { N_PRESENTED, N_COPIED, N_NOSLOT, N_INACTIVE, N_NOSESSION, N_UNREADABLE, N_SENT, N_LOST, N_COUNT };
static atomic_ullong g_n[N_COUNT];
#define COUNT(c) atomic_fetch_add_explicit(&g_n[c], 1, memory_order_relaxed)

// Hand-off samples for the periodic log line, in us: present -> frame message sent (the game's GPU work and our
// copy), and frame message sent -> slot released (the app's side).
#define NSAMP 2048
static os_unfair_lock g_samp_lock = OS_UNFAIR_LOCK_INIT;
static uint32_t g_samp_send[NSAMP], g_samp_turn[NSAMP];
static int g_nsend, g_nturn;

static void sample(uint32_t *arr, int *n, uint64_t ns) {
    os_unfair_lock_lock(&g_samp_lock);
    if (*n < NSAMP) arr[(*n)++] = (uint32_t)(ns / 1000);
    os_unfair_lock_unlock(&g_samp_lock);
}

static void ctl_renew(void);
static void ctl_connect(void);
static void ctl_drop(const char *why, int bye, uint64_t retry_ns);

// ---------------------------------------------------------------- the game's frames

static int translated(void) {
    int t = 0;
    size_t n = sizeof t;
    return sysctlbyname("sysctl.proc_translated", &t, &n, NULL, 0) == 0 && t;
}

// The executable's name, as Postframe shows it and names the game's profile by (Wine passes the Windows path).
static void exe_name(char *out, size_t size) {
    const char *a = *_NSGetArgv() && (*_NSGetArgv())[0] ? (*_NSGetArgv())[0] : getprogname();
    const char *b = a;
    for (const char *p = a; *p; p++)
        if (*p == '/' || *p == '\\') b = p + 1;
    snprintf(out, size, "%s", *b ? b : getprogname());
}

static os_unfair_lock g_cs_lock = OS_UNFAIR_LOCK_INIT;
static CGColorSpaceRef g_cs;
static char g_cs_name[64];

static void make_desc(id<MTLTexture> tex, CAMetalLayer *layer, desc_t *d) {
    memset(d, 0, sizeof *d);
    d->w = (uint32_t)tex.width;
    d->h = (uint32_t)tex.height;
    d->fmt = (uint32_t)tex.pixelFormat;
    // 8-bit RGBA pictures go over as BGRA8, the format Postframe captures in; they are drawn into the frame by a pass.
    if (d->fmt == MTLPixelFormatRGBA8Unorm) d->fmt = MTLPixelFormatBGRA8Unorm;
    else if (d->fmt == MTLPixelFormatRGBA8Unorm_sRGB) d->fmt = MTLPixelFormatBGRA8Unorm_sRGB;
    if (!layer) return;
    d->edr = layer.wantsExtendedDynamicRangeContent ? 1 : 0;
    CGColorSpaceRef cs = layer.colorspace;
    os_unfair_lock_lock(&g_cs_lock);
    if (cs != g_cs) {
        if (g_cs) CGColorSpaceRelease(g_cs);
        g_cs = cs ? CGColorSpaceRetain(cs) : NULL;
        g_cs_name[0] = 0;
        CFStringRef name = cs ? CGColorSpaceCopyName(cs) : NULL;
        if (name) {
            CFStringGetCString(name, g_cs_name, sizeof g_cs_name, kCFStringEncodingUTF8);
            CFRelease(name);
        }
    }
    memcpy(d->cs, g_cs_name, sizeof d->cs);
    os_unfair_lock_unlock(&g_cs_lock);
}

// A picture of another shape than the window, placed as the game places it (centred, bars around): the frame handed
// over has the window's shape at the picture's resolution, so Postframe never stretches it.
typedef struct { uint32_t fw, fh, x, y, w, h; } lb_t;
static lb_t letterbox(id<MTLTexture> pic, id<MTLTexture> out) {
    lb_t r = { (uint32_t)pic.width, (uint32_t)pic.height, 0, 0, (uint32_t)pic.width, (uint32_t)pic.height };
    if (!pic || !out) return r;
    double ap = (double)pic.width / pic.height, ao = (double)out.width / out.height;
    if (fabs(ap - ao) / ao < 0.03) return r;
    if (ap > ao) { r.fh = ((uint32_t)lround(pic.width / ao) + 1) & ~1u; r.y = (r.fh - (uint32_t)pic.height) / 2; }
    else { r.fw = ((uint32_t)lround(pic.height * ao) + 1) & ~1u; r.x = (r.fw - (uint32_t)pic.width) / 2; }
    return r;
}

// Every present of the game's layer comes here once: either a slot is taken for its copy (1) or why not is counted.
static int reserve(id<MTLTexture> src, CAMetalLayer *layer, uint32_t *slot, id<MTLTexture> *dst, uint64_t *gen,
                   uint32_t w, uint32_t h) {
    desc_t d;
    make_desc(src, layer, &d);
    if (w && h) { d.w = w; d.h = h; }
    int r = 0, renew = 0, kick = 0;
    COUNT(N_PRESENTED);
    os_unfair_lock_lock(&g_lock);
    g_want = d;
    g_have_want = 1;
    g_last_present = now_ns();
    if (g_state == S_IDLE && !g_kicked) g_kicked = kick = 1;
    if (g_state != S_LIVE) {
        COUNT(N_NOSESSION);
    } else if (memcmp(&d, &g_sdesc, sizeof d)) {
        COUNT(N_NOSESSION);
        if (!g_renew_pending) g_renew_pending = renew = 1;
    } else if (!g_active) {
        COUNT(N_INACTIVE);
    } else if (src.framebufferOnly || src.device != g_device) {
        COUNT(N_UNREADABLE);
    } else if (!g_free) {
        COUNT(N_NOSLOT);
    } else {
        uint32_t s = (uint32_t)__builtin_ctz(g_free);
        g_free &= ~(1u << s);
        *slot = s;
        *dst = g_ring[s];
        *gen = g_gen;
        COUNT(N_COPIED);
        r = 1;
    }
    os_unfair_lock_unlock(&g_lock);
    if (renew) dispatch_async(g_ctl, ^{ ctl_renew(); });
    if (kick) dispatch_async(g_ctl, ^{ ctl_connect(); });
    return r;
}

static void free_slot(uint64_t gen, uint32_t slot) {
    os_unfair_lock_lock(&g_lock);
    if (gen == g_gen && slot < g_count) g_free |= 1u << slot;
    os_unfair_lock_unlock(&g_lock);
}

// A copy finished on the GPU (Metal's completion thread): tell the app.
static void copied(uint64_t gen, uint32_t slot, uint64_t index, uint64_t t_present, int ok, double gpu_end) {
    if (!ok) {
        free_slot(gen, slot);
        COUNT(N_LOST);
        static atomic_int n;
        if (atomic_fetch_add(&n, 1) < 5) tlog("a copy failed on the GPU");
        return;
    }
    tap_msg_frame_t m = {0};
    m.hdr.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    m.hdr.msgh_size = sizeof m;
    m.hdr.msgh_id = TAP_MSG_FRAME;
    m.f.slot = slot;
    m.f.index = index;
    m.f.t_present = t_present;
    m.f.t_gpu_end = gpu_end > 0 ? (uint64_t)(gpu_end * 1e9) : 0;
    kern_return_t kr = MACH_SEND_INVALID_DEST;
    os_unfair_lock_lock(&g_port_lock);
    os_unfair_lock_lock(&g_lock);
    int live = gen == g_gen && g_state == S_LIVE && g_sp != MACH_PORT_NULL && slot < g_count;
    mach_port_t sp = g_sp;
    uint64_t t = now_ns();
    if (live) g_sent_at[slot] = t;
    os_unfair_lock_unlock(&g_lock);
    if (live) {
        m.hdr.msgh_remote_port = sp;
        m.f.t_send = t;
        kr = mach_msg(&m.hdr, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m, 0, MACH_PORT_NULL, 0, MACH_PORT_NULL);
    }
    os_unfair_lock_unlock(&g_port_lock);
    if (kr == KERN_SUCCESS) {
        COUNT(N_SENT);
        sample(g_samp_send, &g_nsend, t - t_present);
        return;
    }
    // Not delivered: the app never heard of this slot being written, so it is free again.
    free_slot(gen, slot);
    COUNT(N_LOST);
    if (live && kr == MACH_SEND_INVALID_DEST)
        dispatch_async(g_ctl, ^{
            if (gen == g_gen) ctl_drop("Postframe went away", 0, 2000000000ull);
        });
}

// A picture drawn into the frame opaque (the game's own target can carry any alpha: Elden Ring's menu is 0
// everywhere), at the letterbox's place. Pipelines per target format and kind of source.
static id<MTLRenderPipelineState> copy_pipeline(MTLPixelFormat target, int array) {
    static NSMutableDictionary *pipes;
    if (!pipes) pipes = [NSMutableDictionary new];
    NSNumber *key = @(target * 2 + array);
    id<MTLRenderPipelineState> p = pipes[key];
    if (p) return p;
    NSString *src = [NSString stringWithFormat:@
        "#include <metal_stdlib>\nusing namespace metal;\n#define SA %d\n"
        "struct V { float4 pos [[position]]; };\n"
        "vertex V cv(uint id [[vertex_id]]) { float2 q = float2((id << 1) & 2, id & 2); V v; v.pos = float4(q * 2 - 1, 0, 1); return v; }\n"
        "#if SA\nfragment float4 cf(V in [[stage_in]], texture2d_array<float> s [[texture(0)]], constant float2 &org [[buffer(0)]]) { float4 c = s.read(uint2(in.pos.xy - org), 0);\n"
        "#else\nfragment float4 cf(V in [[stage_in]], texture2d<float> s [[texture(0)]], constant float2 &org [[buffer(0)]]) { float4 c = s.read(uint2(in.pos.xy - org));\n#endif\n"
        "  return float4(saturate(c.rgb), 1); }\n", array];
    NSError *e = nil;
    id<MTLLibrary> lib = [g_device newLibraryWithSource:src options:nil error:&e];
    if (!lib) { tlog("copy: no shader (%s)", e.localizedDescription.UTF8String); return nil; }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"cv"];
    d.fragmentFunction = [lib newFunctionWithName:@"cf"];
    d.colorAttachments[0].pixelFormat = target;
    p = [g_device newRenderPipelineStateWithDescriptor:d error:&e];
    if (!p) { tlog("copy: no pipeline (%s)", e.localizedDescription.UTF8String); return nil; }
    pipes[key] = p;
    return p;
}

// The frame into the ring slot `dst`, at the end of `cb` (the game's own command buffer before its commit, or ours).
// The presented picture in the slot's format is a plain blit; anything else (the redirect's picture) a pass.
static int encode_copy(id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst, uint32_t slot, uint64_t gen,
                       uint64_t index, uint64_t t_present, lb_t lb) {
    int own = !objc_getAssociatedObject(src, kDrawableTexKey) || src.pixelFormat != dst.pixelFormat;
    id<MTLRenderPipelineState> cp = own ? copy_pipeline(dst.pixelFormat, src.textureType == MTLTextureType2DArray) : nil;
    if (cp) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dst;
        int bars = lb.w != dst.width || lb.h != dst.height;
        rp.colorAttachments[0].loadAction = bars ? MTLLoadActionClear : MTLLoadActionDontCare;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
        if (!e) return 0;
        [e setRenderPipelineState:cp];
        [e setViewport:(MTLViewport){ lb.x, lb.y, lb.w, lb.h, 0, 1 }];
        float org[2] = { (float)lb.x, (float)lb.y };
        [e setFragmentBytes:org length:sizeof org atIndex:0];
        [e setFragmentTexture:src atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
    } else {
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        if (!b) return 0;
        [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                sourceSize:MTLSizeMake(src.width, src.height, 1) toTexture:dst destinationSlice:0 destinationLevel:0
         destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b endEncoding];
    }
    [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
        (void)dst;   // held until the GPU is done with it, whatever the game's command buffer retains
        copied(gen, slot, index, t_present, c.status == MTLCommandBufferStatusCompleted, c.GPUEndTime);
    }];
    return 1;
}

// ---------------------------------------------------------------- the game's buffer and the redirect

// The texture under any view of it (D3DMetal renders into format views of its buffers).
static id<MTLTexture> root_of(id<MTLTexture> t) {
    while (t.parentTexture) t = t.parentTexture;
    return t;
}

static int is_backbuffer(id<MTLTexture> t) {
    if (!t) return 0;
    // The window's own drawable is never the game's buffer, even when it has the same size and format.
    if (objc_getAssociatedObject(t, kDrawableTexKey) || objc_getAssociatedObject(root_of(t), kDrawableTexKey)) return 0;
    id r = root_of(t);
    for (int i = 0; i < 6; i++) { id b = g_backbuffers[i]; if (b && b == r) return 1; }
    id<MTLTexture> rt = r;
    return g_bb_sig.set && rt.width == g_bb_sig.w && rt.height == g_bb_sig.h && rt.pixelFormat == g_bb_sig.fmt &&
           rt.textureType == g_bb_sig.type;
}

// Follows one more of the game's buffers; 1 if it is new (by object and by what it is).
static int follow_backbuffer(id<MTLTexture> t) {
    if (is_backbuffer(t)) return 0;
    static int next;
    id<MTLTexture> r = root_of(t);
    g_backbuffers[next++ % 6] = r;
    g_bb_sig.w = r.width; g_bb_sig.h = r.height; g_bb_sig.fmt = r.pixelFormat; g_bb_sig.type = r.textureType; g_bb_sig.set = 1;
    return 1;
}

// Device objects can differ for the same GPU (the presenter's own device object): compare the GPU.
static int same_gpu(id<MTLDevice> a, id<MTLDevice> b) { return a == b || (a && b && a.registryID == b.registryID); }

// A plain picture: 2D, or a 2D array of one layer (Direct3D buffers through D3DMetal).
static int flat(id<MTLTexture> t) {
    return t.textureType == MTLTextureType2D || (t.textureType == MTLTextureType2DArray && t.arrayLength == 1);
}

static int display_format(MTLPixelFormat f) {
    switch (f) {
        case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatBGR10A2Unorm: return 1;
        default: return 0;
    }
}

// Our target for attachment `key` (colour 0-7, depth 8, stencil 9) of the redirected pass. Colour targets come in four
// sets used a frame each in turn, so a frame's picture is never drawn over before its copy has read it.
static id<MTLTexture> redirect_target(int key, MTLPixelFormat fmt, uint32_t w, uint32_t h, NSUInteger samples, int depth) {
    os_unfair_lock_lock(&g_lock);
    unsigned set = depth || samples > 1 ? 0 : g_set & 3;   // depth and multisampled ones don't outlive the pass
    if (!g_targets) g_targets = [NSMutableDictionary new];
    NSString *k = [NSString stringWithFormat:@"%d/%u/%lu/%ux%u/%lu", key, set, (unsigned long)fmt, w, h, (unsigned long)samples];
    id<MTLTexture> t = g_targets[k];
    os_unfair_lock_unlock(&g_lock);
    if (t) return t;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    if (samples > 1) { d.textureType = MTLTextureType2DMultisample; d.sampleCount = samples; }
    d.usage = MTLTextureUsageRenderTarget | (depth || samples > 1 ? 0 : MTLTextureUsageShaderRead);
    d.storageMode = MTLStorageModePrivate;
    t = [g_device newTextureWithDescriptor:d];
    if (!t) return nil;
    os_unfair_lock_lock(&g_lock);
    if (g_targets.count > 64) [g_targets removeAllObjects];   // sizes changed: let the old ones go
    g_targets[k] = t;
    os_unfair_lock_unlock(&g_lock);
    return t;
}

// A render target the game drew this frame (not its buffer): a candidate for its render size, if it was drawn with a
// depth buffer (`depth`): a scene drawn at that size. A game that draws its scene straight into its full-size buffer
// draws only effects into smaller targets (Roguelands: a 640x360 glow buffer and its 320x180 blur in a 1280x720
// window), and taking the largest of those for its render size gave its last pass, the whole scene, a 640x360 target:
// a picture at half size that barely changed (2026-12-18). Without such a pass the presented picture goes over.
// A scene at the full size of the buffer (or larger) means the game runs at the window's own resolution: the smaller
// ones with a depth buffer are its half-size effects then (Elden Ring at 1920x1080: 960x540; its last pass went into an
// empty target of that size: black, 2026-12-22), and the presented picture goes over.
static void note_drawn(id<MTLTexture> r, int depth) {
    if (!depth || !g_bb_sig.set || is_backbuffer(r)) return;
    if (r.width >= g_bb_sig.w && r.height >= g_bb_sig.h) {
        double a = (double)r.width / r.height, b = (double)g_bb_sig.w / g_bb_sig.h;
        if (fabs(a - b) / b < 0.03) {   // the window's shape: not a shadow map
            os_unfair_lock_lock(&g_lock);
            g_full_scene = 1;
            os_unfair_lock_unlock(&g_lock);
        }
        return;
    }
    if (r.width >= g_bb_sig.w || r.height >= g_bb_sig.h) return;
    if (r.width * 4 < g_bb_sig.w || r.width < 320) return;
    double shape = (double)r.width / r.height;
    if (shape <= 1.0 || shape >= 3.0) return;
    NSUInteger area = r.width * r.height;
    os_unfair_lock_lock(&g_lock);
    if (area > (NSUInteger)g_any_w * g_any_h) { g_any_w = (uint32_t)r.width; g_any_h = (uint32_t)r.height; }
    if (flat(r) && display_format(r.pixelFormat) && !r.framebufferOnly && area > (NSUInteger)g_disp_w * g_disp_h) {
        g_disp_w = (uint32_t)r.width;
        g_disp_h = (uint32_t)r.height;
    }
    os_unfair_lock_unlock(&g_lock);
}

// The game's render size in the shape of its buffer `r` (0 if none known yet): the size already redirected this frame,
// else the largest picture drawn this frame, else the last size found for this buffer.
static void render_size(id<MTLTexture> r, uint32_t *rw, uint32_t *rh) {
    os_unfair_lock_lock(&g_lock);
    uint32_t cw = g_disp_w ? g_disp_w : g_any_w, ch = g_disp_w ? g_disp_h : g_any_h;
    *rw = g_frame_passes ? g_frame_w : 0;
    *rh = g_frame_passes ? g_frame_h : 0;
    int full = g_full_scene && !g_frame_passes;
    os_unfair_lock_unlock(&g_lock);
    if (full) {   // and the size remembered for this buffer is no longer the game's
        g_size_w = g_size_h = g_size_bw = g_size_bh = 0;
        return;
    }
    if (!*rw && cw) {
        double as = (double)cw / ch, ao = (double)r.width / r.height;
        *rw = cw; *rh = ch;
        if (fabs(as - ao) / ao >= 0.03) {
            if (as > ao) *rh = ((uint32_t)lround(cw / ao) + 1) & ~1u;
            else *rw = ((uint32_t)lround(ch * ao) + 1) & ~1u;
        }
    }
    if (*rw) { g_size_w = *rw; g_size_h = *rh; g_size_bw = (uint32_t)r.width; g_size_bh = (uint32_t)r.height; }
    else if (g_size_bw == r.width && g_size_bh == r.height) { *rw = g_size_w; *rh = g_size_h; }
}

// The redirect's pass descriptor for the game's pass `d` into its full-size buffer, or nil (not now: Postframe isn't
// taking frames, or no render size is known yet). Everything the pass draws into becomes ours, of the render size:
// colour (resolved into ours when multisampled), depth and stencil of the same formats (cleared: a last pass doesn't
// carry them over). A rate map only saves shading work: dropped. Occlusion queries stay (they count our samples).
static MTLRenderPassDescriptor *redirect_desc(MTLRenderPassDescriptor *d, uint32_t *rw, uint32_t *rh) {
    *rw = *rh = 0;
    if (!g_redirect_on || g_state != S_LIVE || !g_active) return nil;
    id<MTLTexture> t0 = d.colorAttachments[0].texture;
    if (!t0 || !is_backbuffer(root_of(t0))) return nil;
    render_size(root_of(t0), rw, rh);
    if (!*rw) return nil;
    MTLRenderPassDescriptor *rp = [d copy];
    for (int i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *a = rp.colorAttachments[i];
        id<MTLTexture> ot = a.texture;
        if (!ot) continue;
        id<MTLTexture> out = redirect_target(i, ot.pixelFormat, *rw, *rh, 1, 0);
        if (!out) return nil;
        MTLLoadAction la = a.loadAction;
        if (ot.sampleCount > 1) {
            id<MTLTexture> ms = redirect_target(i, ot.pixelFormat, *rw, *rh, ot.sampleCount, 0);
            if (!ms) return nil;
            a.texture = ms;
            a.resolveTexture = out;
            a.resolveLevel = 0; a.resolveSlice = 0; a.resolveDepthPlane = 0;
            a.storeAction = MTLStoreActionMultisampleResolve;
        } else {
            a.texture = out;
            a.resolveTexture = nil;
            a.storeAction = MTLStoreActionStore;
        }
        a.level = 0; a.slice = 0; a.depthPlane = 0;
        a.loadAction = MTLLoadActionClear;
        if (la != MTLLoadActionClear) a.clearColor = MTLClearColorMake(0, 0, 0, 1);
    }
    id<MTLTexture> dt = d.depthAttachment.texture, st = d.stencilAttachment.texture;
    if (dt) {
        id<MTLTexture> t = redirect_target(8, dt.pixelFormat, *rw, *rh, dt.sampleCount, 1);
        if (!t) return nil;
        rp.depthAttachment.texture = t;
        rp.depthAttachment.level = 0; rp.depthAttachment.slice = 0; rp.depthAttachment.depthPlane = 0;
        rp.depthAttachment.resolveTexture = nil;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
        if (st == dt) {
            rp.stencilAttachment.texture = t;
            rp.stencilAttachment.level = 0; rp.stencilAttachment.slice = 0; rp.stencilAttachment.depthPlane = 0;
            rp.stencilAttachment.resolveTexture = nil;
            rp.stencilAttachment.loadAction = MTLLoadActionClear;
            rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
        }
    }
    if (st && st != dt) {
        id<MTLTexture> t = redirect_target(9, st.pixelFormat, *rw, *rh, st.sampleCount, 1);
        if (!t) return nil;
        rp.stencilAttachment.texture = t;
        rp.stencilAttachment.level = 0; rp.stencilAttachment.slice = 0; rp.stencilAttachment.depthPlane = 0;
        rp.stencilAttachment.resolveTexture = nil;
        rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
    }
    rp.rasterizationRateMap = nil;
    rp.renderTargetArrayLength = 0;
    rp.renderTargetWidth = *rw;
    rp.renderTargetHeight = *rh;
    return rp;
}

static MTLViewport redirect_viewport(MTLViewport v) {
    return (MTLViewport){ v.originX * g_redirect_sx, v.originY * g_redirect_sy, v.width * g_redirect_sx,
                          v.height * g_redirect_sy, v.znear, v.zfar };
}

static MTLScissorRect redirect_scissor(MTLScissorRect r) {
    uint32_t W = g_redirect_w, H = g_redirect_h;
    NSUInteger x = (NSUInteger)floor(r.x * g_redirect_sx), y = (NSUInteger)floor(r.y * g_redirect_sy);
    NSUInteger x2 = (NSUInteger)ceil((r.x + r.width) * g_redirect_sx), y2 = (NSUInteger)ceil((r.y + r.height) * g_redirect_sy);
    if (x > W) x = W;
    if (y > H) y = H;
    if (x2 > W) x2 = W;
    if (y2 > H) y2 = H;
    return (MTLScissorRect){ x, y, x2 > x ? x2 - x : 0, y2 > y ? y2 - y : 0 };
}

// This frame's redirected picture (nil if none), taken at its present; the next frame draws into the next set.
static id<MTLTexture> take_redirected(void) {
    os_unfair_lock_lock(&g_lock);
    id<MTLTexture> t = g_frame_passes ? g_frame : nil;
    if (g_frame_passes) g_set++;
    g_frame = nil;
    g_frame_passes = 0;
    os_unfair_lock_unlock(&g_lock);
    return t;
}

// ---------------------------------------------------------------- copying a presented frame

static void note_handover(id<MTLTexture> pic, id<MTLTexture> out) {
    static unsigned long said_w, said_h;
    if (pic.width == said_w && pic.height == said_h) return;
    said_w = pic.width;
    said_h = pic.height;
    tlog("frames: handing over the game's %lux%lu picture, before its enlarging to %lux%lu", said_w, said_h,
         (unsigned long)out.width, (unsigned long)out.height);
}

// A frame presented with a command buffer: the copy goes into that command buffer, before the game commits it.
// Nothing is asked of the game's queue (D3DMetal's has few command buffers; asking it for one can block the game).
static void capture_into(id<MTLCommandBuffer> cb, id<CAMetalDrawable> drawable, uint64_t index, uint64_t t_present) {
    uint32_t slot;
    id<MTLTexture> dst = nil;
    uint64_t gen;
    id<MTLTexture> pic = take_redirected(), src = pic ? pic : drawable.texture;
    if (pic) note_handover(pic, drawable.texture);
    lb_t lb = pic ? letterbox(pic, drawable.texture)
                  : (lb_t){ (uint32_t)src.width, (uint32_t)src.height, 0, 0, (uint32_t)src.width, (uint32_t)src.height };
    if (!reserve(src, drawable.layer, &slot, &dst, &gen, lb.fw, lb.fh)) return;
    tl_internal++;
    int ok = encode_copy(cb, src, dst, slot, gen, index, t_present, lb);
    tl_internal--;
    if (!ok) { free_slot(gen, slot); COUNT(N_LOST); }
}

// A frame drawn already (or to be drawn once `event` reaches `value`): copied on our own queue.
static void capture_own(id<CAMetalDrawable> drawable, uint64_t index, uint64_t t_present, id<MTLEvent> event, uint64_t value) {
    uint32_t slot;
    id<MTLTexture> dst = nil;
    uint64_t gen;
    tl_internal++;
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    if (cb && event) [cb encodeWaitForEvent:event value:value];
    id<MTLTexture> pic = take_redirected(), src = pic ? pic : drawable.texture;
    if (pic) note_handover(pic, drawable.texture);
    lb_t lb = pic ? letterbox(pic, drawable.texture)
                  : (lb_t){ (uint32_t)src.width, (uint32_t)src.height, 0, 0, (uint32_t)src.width, (uint32_t)src.height };
    if (!reserve(src, drawable.layer, &slot, &dst, &gen, lb.fw, lb.fh)) { [cb commit]; tl_internal--; return; }
    int ok = 0;
    if (cb) {
        ok = encode_copy(cb, src, dst, slot, gen, index, t_present, lb);
        [cb commit];
    }
    tl_internal--;
    if (!ok) { free_slot(gen, slot); COUNT(N_LOST); }
}

// ---------------------------------------------------------------- the connection (ctl queue)

static void send_simple(mach_port_t port, int id) {
    tap_msg_bye_t m = {0};
    m.hdr.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    m.hdr.msgh_size = sizeof m;
    m.hdr.msgh_remote_port = port;
    m.hdr.msgh_id = id;
    mach_msg(&m.hdr, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m, 0, MACH_PORT_NULL, 0, MACH_PORT_NULL);
}

// Ends the session or the attempt: the ring is let go at once (in-flight copies hold their own texture until done).
static void ctl_drop(const char *why, int bye, uint64_t retry_ns) {
    os_unfair_lock_lock(&g_port_lock);
    os_unfair_lock_lock(&g_lock);
    int was = g_state;
    mach_port_t sp = g_sp;
    dispatch_source_t src = g_src;
    NSArray *ring = g_ring;
    g_gen++;
    g_state = S_IDLE;
    g_sp = MACH_PORT_NULL;
    g_rp = MACH_PORT_NULL;
    g_src = nil;
    g_ring = nil;
    g_count = g_free = 0;
    os_unfair_lock_unlock(&g_lock);
    if (sp) {
        if (bye) send_simple(sp, TAP_MSG_BYE);
        mach_port_deallocate(mach_task_self(), sp);
    }
    os_unfair_lock_unlock(&g_port_lock);
    if (src) dispatch_source_cancel(src);   // its cancel handler destroys the receive right
    (void)ring;   // released here, outside the locks
    g_retry_at = now_ns() + retry_ns;
    if (why && was != S_IDLE) tlog("%s; disconnected", why);
}

static void ctl_ring(tap_msg_ring_t *m) {
    mach_port_t sp = m->session.name;
    uint32_t count = m->count;
    int ok_shape = (m->hdr.msgh_bits & MACH_MSGH_BITS_COMPLEX) && m->hdr.msgh_size >= sizeof *m &&
                   m->body.msgh_descriptor_count == 1 + TAP_MAX_RING;
    if (!ok_shape) {
        mach_msg_destroy(&m->hdr);
        ctl_drop("Postframe sent a malformed answer", 0, 10000000000ull);
        return;
    }
    if (m->error || count < 1 || count > TAP_MAX_RING || sp == MACH_PORT_NULL) {
        int err = m->error;
        mach_msg_destroy(&m->hdr);
        static int last_err = -1;
        if (err != last_err)
            tlog("Postframe declined the frames (%s)", err == TAP_ERR_VERSION ? "version" : err == TAP_ERR_FORMAT ? "format"
                 : err == TAP_ERR_BUSY ? "busy" : err == TAP_ERR_NOT_ALLOWED ? "not allowed" : "no ring");
        last_err = err;
        ctl_drop(NULL, 0, err == TAP_ERR_BUSY ? 2000000000ull : 10000000000ull);
        return;
    }
    os_unfair_lock_lock(&g_lock);
    desc_t d = g_sdesc;
    os_unfair_lock_unlock(&g_lock);
    NSMutableArray *ring = [NSMutableArray array];
    const char *bad = NULL;
    tl_internal++;
    for (uint32_t i = 0; i < TAP_MAX_RING; i++) {
        mach_port_t p = m->surf[i].name;
        if (i < count && !bad) {
            IOSurfaceRef s = p ? IOSurfaceLookupFromMachPort(p) : NULL;
            if (!s) bad = "a frame buffer could not be opened";
            else if (IOSurfaceGetWidth(s) != d.w || IOSurfaceGetHeight(s) != d.h) bad = "a frame buffer has the wrong size";
            if (!bad) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(MTLPixelFormat)d.fmt
                                                                                               width:d.w height:d.h
                                                                                           mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                id<MTLTexture> t = [g_device newTextureWithDescriptor:td iosurface:s plane:0];
                if (!t) bad = "a frame buffer does not fit the game's format";
                else [ring addObject:t];
            }
            if (s) CFRelease(s);
        }
        if (p) mach_port_deallocate(mach_task_self(), p);   // the surface holds its own reference
    }
    tl_internal--;
    mach_port_t prev = MACH_PORT_NULL;
    if (!bad && mach_port_request_notification(mach_task_self(), sp, MACH_NOTIFY_DEAD_NAME, 0, g_rp,
                                               MACH_MSG_TYPE_MAKE_SEND_ONCE, &prev) != KERN_SUCCESS)
        bad = "Postframe went away";
    if (prev) mach_port_deallocate(mach_task_self(), prev);
    os_unfair_lock_lock(&g_port_lock);
    os_unfair_lock_lock(&g_lock);
    g_sp = sp;
    g_state = S_LIVE;
    if (!bad) {
        g_ring = ring;
        g_count = count;
        g_free = (1u << count) - 1;
        g_active = 1;
        g_readable = 1;
    }
    int stale = memcmp(&g_sdesc, &g_want, sizeof g_sdesc) != 0;
    os_unfair_lock_unlock(&g_lock);
    os_unfair_lock_unlock(&g_port_lock);
    if (bad) {
        tlog("%s", bad);
        ctl_drop(NULL, 1, 10000000000ull);
        return;
    }
    tlog("connected: %u buffers, %ux%u format %u%s%s%s", count, d.w, d.h, d.fmt, d.cs[0] ? ", " : "", d.cs,
         d.edr ? ", EDR" : "");
    if (stale) ctl_renew();
}

static void ctl_receive(mach_port_t rp) {
    for (;;) {
        union {
            mach_msg_header_t hdr;
            tap_msg_ring_t ring;
            tap_msg_release_t rel;
            tap_msg_active_t act;
            mach_dead_name_notification_t dead;
            uint8_t space[1024];
        } m;
        kern_return_t kr = mach_msg(&m.hdr, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof m, rp, 0, MACH_PORT_NULL);
        if (kr == MACH_RCV_TOO_LARGE) continue;   // dequeued and destroyed by the kernel
        if (kr != KERN_SUCCESS) return;
        if (rp != g_rp) { mach_msg_destroy(&m.hdr); continue; }
        switch (m.hdr.msgh_id) {
        case TAP_MSG_RING:
            if (g_state == S_HELLO) ctl_ring(&m.ring);
            else mach_msg_destroy(&m.hdr);
            break;
        case TAP_MSG_RELEASE:
            if (m.hdr.msgh_size >= sizeof m.rel) {
                uint64_t t = now_ns(), sent = 0;
                os_unfair_lock_lock(&g_lock);
                uint32_t s = m.rel.slot;
                if (g_state == S_LIVE && s < g_count && !(g_free & (1u << s))) {
                    g_free |= 1u << s;
                    sent = g_sent_at[s];
                }
                os_unfair_lock_unlock(&g_lock);
                if (sent && t > sent) sample(g_samp_turn, &g_nturn, t - sent);
            }
            mach_msg_destroy(&m.hdr);
            break;
        case TAP_MSG_ACTIVE:
            if (m.hdr.msgh_size >= sizeof m.act) {
                os_unfair_lock_lock(&g_lock);
                int was = g_active;
                if (g_state == S_LIVE) g_active = m.act.active ? 1 : 0;
                int now = g_active;
                os_unfair_lock_unlock(&g_lock);
                if (was != now) tlog("Postframe %s frames", now ? "wants" : "doesn't want");
            }
            mach_msg_destroy(&m.hdr);
            break;
        case TAP_MSG_BYE:
            mach_msg_destroy(&m.hdr);
            ctl_drop("Postframe ended the session", 0, 2000000000ull);
            return;
        case MACH_NOTIFY_DEAD_NAME: {
            mach_port_t dead = m.dead.not_port;
            int ours = dead != MACH_PORT_NULL && dead == g_sp;
            if (dead) mach_port_deallocate(mach_task_self(), dead);   // the notice's own reference
            if (ours) { ctl_drop("Postframe went away", 0, 2000000000ull); return; }
            break;
        }
        default:
            mach_msg_destroy(&m.hdr);
        }
    }
}

static void ctl_connect(void) {
    os_unfair_lock_lock(&g_lock);
    int go = g_state == S_IDLE && g_have_want;
    desc_t d = g_want;
    os_unfair_lock_unlock(&g_lock);
    if (!go || now_ns() < g_retry_at) return;
    mach_port_t svc = MACH_PORT_NULL;
    static kern_return_t last_lookup = -1;
    kern_return_t kr = bootstrap_look_up(bootstrap_port, g_service, &svc);
    if (kr != last_lookup) {
        if (kr != KERN_SUCCESS) tlog("Postframe is not running (will keep looking)");
        last_lookup = kr;
    }
    if (kr != KERN_SUCCESS) return;
    mach_port_t rp = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &rp) != KERN_SUCCESS) {
        mach_port_deallocate(mach_task_self(), svc);
        return;
    }
    tap_msg_hello_t m = {0};
    m.hdr.msgh_bits = MACH_MSGH_BITS_SET(MACH_MSG_TYPE_COPY_SEND, 0, 0, MACH_MSGH_BITS_COMPLEX);
    m.hdr.msgh_size = sizeof m;
    m.hdr.msgh_remote_port = svc;
    m.hdr.msgh_id = TAP_MSG_HELLO;
    m.body.msgh_descriptor_count = 1;
    m.reply = (mach_msg_port_descriptor_t){ .name = rp, .disposition = MACH_MSG_TYPE_MAKE_SEND,
                                            .type = MACH_MSG_PORT_DESCRIPTOR };
    m.hello.version = TAP_VERSION;
    m.hello.pid = getpid();
    m.hello.width = d.w;
    m.hello.height = d.h;
    m.hello.pixel_format = d.fmt;
    m.hello.translated = (uint32_t)translated();
    m.hello.edr = d.edr;
    memcpy(m.hello.colorspace, d.cs, sizeof m.hello.colorspace);
    exe_name(m.hello.exe, sizeof m.hello.exe);
    kr = mach_msg(&m.hdr, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m, 0, MACH_PORT_NULL, 200, MACH_PORT_NULL);
    mach_port_deallocate(mach_task_self(), svc);
    if (kr != KERN_SUCCESS) {
        // The send right made from rp went nowhere: destroying the receive right takes it with it.
        mach_port_mod_refs(mach_task_self(), rp, MACH_PORT_RIGHT_RECEIVE, -1);
        tlog("could not reach Postframe (%#x)", kr);
        g_retry_at = now_ns() + 2000000000ull;
        return;
    }
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_MACH_RECV, rp, 0, g_ctl);
    dispatch_source_set_event_handler(src, ^{ ctl_receive(rp); });
    dispatch_source_set_cancel_handler(src, ^{ mach_port_mod_refs(mach_task_self(), rp, MACH_PORT_RIGHT_RECEIVE, -1); });
    os_unfair_lock_lock(&g_lock);
    g_gen++;
    uint64_t gen = g_gen;
    g_state = S_HELLO;
    g_rp = rp;
    g_src = src;
    g_sdesc = d;
    os_unfair_lock_unlock(&g_lock);
    g_hello_at = now_ns();
    dispatch_resume(src);
    // No answer: give up on this attempt (the app may be hung or starting); the timer tries again.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), g_ctl, ^{
        if (g_gen == gen && g_state == S_HELLO) {
            tlog("Postframe did not answer");
            ctl_drop(NULL, 0, 2000000000ull);
        }
    });
}

// The game's frames changed size, format or colour: a new session for them (at most four a second).
static void ctl_renew(void) {
    os_unfair_lock_lock(&g_lock);
    g_renew_pending = 0;
    int state = g_state, stale = memcmp(&g_sdesc, &g_want, sizeof g_sdesc) != 0;
    desc_t d = g_want;
    os_unfair_lock_unlock(&g_lock);
    if (state == S_IDLE) { g_retry_at = 0; ctl_connect(); return; }
    if (!stale) return;
    uint64_t now = now_ns(), gap = 250000000ull;
    if (state == S_HELLO || now - g_hello_at < gap) {
        os_unfair_lock_lock(&g_lock);
        int again = !g_renew_pending;
        g_renew_pending = 1;
        os_unfair_lock_unlock(&g_lock);
        uint64_t wait = now - g_hello_at < gap ? gap - (now - g_hello_at) : gap;
        if (again) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)wait), g_ctl, ^{ ctl_renew(); });
        return;
    }
    tlog("the game's frames are now %ux%u format %u%s%s%s: new session", d.w, d.h, d.fmt, d.cs[0] ? ", " : "", d.cs,
         d.edr ? ", EDR" : "");
    ctl_drop(NULL, 1, 0);
    ctl_connect();
}

// ---------------------------------------------------------------- the periodic log line

static uint32_t median(uint32_t *a, int n, uint32_t *max) {
    *max = 0;
    if (!n) return 0;
    for (int i = 1; i < n; i++) {   // insertion sort: at most a few thousand, once every ten seconds
        uint32_t v = a[i];
        int j = i - 1;
        while (j >= 0 && a[j] > v) { a[j + 1] = a[j]; j--; }
        a[j + 1] = v;
    }
    *max = a[n - 1];
    return a[n / 2];
}

static unsigned long long g_last_n[N_COUNT];

static void log_counts(const char *what, unsigned long long *n, const char *extra) {
    tlog("%s: presented %llu, copied %llu (sent %llu, lost %llu), skipped: no free buffer %llu, not wanted %llu, "
         "not connected %llu, unreadable %llu%s", what, n[N_PRESENTED], n[N_COPIED], n[N_SENT], n[N_LOST], n[N_NOSLOT],
         n[N_INACTIVE], n[N_NOSESSION], n[N_UNREADABLE], extra);
}

// Once a second (ctl queue): looks for the app while the game presents and isn't connected; every ten seconds, the
// counts and the hand-off times.
static void ctl_tick(void) {
    static unsigned ticks;
    ticks++;
    if (ticks % 2 == 0 && g_state == S_IDLE) {
        os_unfair_lock_lock(&g_lock);
        uint64_t last = g_last_present;
        os_unfair_lock_unlock(&g_lock);
        if (last && now_ns() - last < 10000000000ull) ctl_connect();
    }
    if (ticks % 10) return;
    unsigned long long cur[N_COUNT], d[N_COUNT];
    for (int i = 0; i < N_COUNT; i++) {
        cur[i] = atomic_load(&g_n[i]);
        d[i] = cur[i] - g_last_n[i];
        g_last_n[i] = cur[i];
    }
    static uint32_t send[NSAMP], turn[NSAMP];
    os_unfair_lock_lock(&g_samp_lock);
    int ns = g_nsend, nt = g_nturn;
    memcpy(send, g_samp_send, ns * sizeof *send);
    memcpy(turn, g_samp_turn, nt * sizeof *turn);
    g_nsend = g_nturn = 0;
    os_unfair_lock_unlock(&g_samp_lock);
    if (!d[N_PRESENTED] && !d[N_SENT] && !d[N_LOST]) return;
    uint32_t smax, tmax, smed = median(send, ns, &smax), tmed = median(turn, nt, &tmax);
    char hand[160] = "";
    if (ns || nt)
        snprintf(hand, sizeof hand, "; present->sent %.2f ms (max %.2f), sent->released %.2f ms (max %.2f)",
                 smed / 1e3, smax / 1e3, tmed / 1e3, tmax / 1e3);
    log_counts("10 s", d, hand);
}

__attribute__((destructor)) static void tap_fini(void) {
    if (!g_log || !atomic_load(&g_n[N_PRESENTED])) return;
    unsigned long long n[N_COUNT];
    for (int i = 0; i < N_COUNT; i++) n[i] = atomic_load(&g_n[i]);
    log_counts("total", n, "");
}

// ---------------------------------------------------------------- hooks

static NSMutableSet *g_hooked;

// Replaces `sel` on exactly `cls`: its own method, or an override calling the inherited one.
static void hook(Class cls, SEL sel, id (^make)(IMP orig)) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    NSString *key = [NSString stringWithFormat:@"%s %s", class_getName(cls), sel_getName(sel)];
    @synchronized(g_hooked) {
        if ([g_hooked containsObject:key]) return;
        [g_hooked addObject:key];
    }
    unsigned n = 0;
    Method *list = class_copyMethodList(cls, &n);
    int own = 0;
    for (unsigned i = 0; i < n; i++)
        if (list[i] == m) own = 1;
    free(list);
    IMP imp = imp_implementationWithBlock(make(method_getImplementation(m)));
    if (own) method_setImplementation(m, imp);
    else class_addMethod(cls, sel, imp, method_getTypeEncoding(m));
}

// The game's layer: the one presenting now (another takes over after a second without presents).
static int is_target(CAMetalLayer *layer) {
    if (!layer) return 0;
    uint64_t now = now_ns();
    int changed = 0;
    os_unfair_lock_lock(&g_lock);
    CAMetalLayer *t = g_target;
    if (t != layer && (!t || now - g_target_seen > 1000000000ull)) {
        g_target = layer;
        t = layer;
        changed = 1;
    }
    if (t == layer) g_target_seen = now;
    os_unfair_lock_unlock(&g_lock);
    if (changed) tlog("the game presents on a %.0fx%.0f layer", layer.drawableSize.width, layer.drawableSize.height);
    return t == layer;
}

// A present of one of the game's frames, seen for the first time since its nextDrawable: its number and time.
// Returns nil for anything else.
static NSArray *note_present(id<CAMetalDrawable> drawable) {
    if (!drawable || objc_getAssociatedObject(drawable, kSeenKey)) return nil;
    objc_setAssociatedObject(drawable, kSeenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (![drawable respondsToSelector:@selector(layer)] || !is_target(drawable.layer)) return nil;
    uint64_t t = now_ns();
    os_unfair_lock_lock(&g_lock);
    int64_t index = g_index++;
    os_unfair_lock_unlock(&g_lock);
    return @[ drawable, @(index), @(t) ];
}

static void cb_present(id cb, id drawable) {
    if (tl_internal || tl_depth || !drawable) return;
    tl_depth++;
    NSArray *p = note_present(drawable);
    if (p) objc_setAssociatedObject(cb, kPresentKey, p, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    tl_depth--;
}

// ---------------------------------------------------------------- finding the game's buffer
// D3DMetal (and other presenters) draw the game into a full-size buffer of their own and copy that into the window's
// drawable at present: with a render pass that reads it, a blit, or a compute pass. The pass into the drawable is
// watched; a full-size picture it reads is the game's buffer, and its passes are the ones redirected.

static __thread __unsafe_unretained id tl_final_enc;     // the encoder writing the drawable, on this thread
static __thread __unsafe_unretained id tl_final_cb;      // its command buffer (holds the target: kPassTargetKey)
static __thread CFMutableArrayRef tl_final_tex;          // the textures it was given

static void note_tex(id t) {
    if (tl_final_tex && t && [t conformsToProtocol:@protocol(MTLTexture)]) CFArrayAppendValue(tl_final_tex, (__bridge const void *)t);
}

static void final_pass_ended(void) {
    id<MTLTexture> out = tl_final_cb ? objc_getAssociatedObject(tl_final_cb, kPassTargetKey) : nil;
    if (out && objc_getAssociatedObject(out, kDrawableTexKey)) {
        CFIndex count = tl_final_tex ? CFArrayGetCount(tl_final_tex) : 0;
        for (CFIndex i = 0; i < count; i++) {
            id<MTLTexture> t = (__bridge id<MTLTexture>)CFArrayGetValueAtIndex(tl_final_tex, i);
            if (!flat(t) || !same_gpu(t.device, out.device) || t.width != out.width || t.height != out.height ||
                !(t.usage & MTLTextureUsageRenderTarget))
                continue;
            if (follow_backbuffer(t))
                tlog("frames: the game draws into its own %lux%lu buffer, copied to the window by its presenter: following that",
                     (unsigned long)t.width, (unsigned long)t.height);
            break;
        }
    }
    if (tl_final_tex) CFRelease(tl_final_tex);
    tl_final_tex = NULL;
    tl_final_enc = nil;
    tl_final_cb = nil;
}

// A presenter that copies the game's buffer into the drawable with a blit: that buffer is followed.
static void blit_into(id src, id dst) {
    if (tl_internal || !src || !dst || !objc_getAssociatedObject(dst, kDrawableTexKey)) return;
    id<MTLTexture> s = src, d = dst;
    if (!flat(s) || !follow_backbuffer(s)) return;
    tlog("frames: the game's %lux%lu buffer (format %lu) is copied into the %lux%lu drawable: following that",
         (unsigned long)s.width, (unsigned long)s.height, (unsigned long)s.pixelFormat, (unsigned long)d.width, (unsigned long)d.height);
}

static void hook_blit_class(Class cls) {
    SEL b1 = @selector(copyFromTexture:toTexture:);
    hook(cls, b1, ^id(IMP orig) {
        return ^(id self, id src, id dst) {
            blit_into(src, dst);
            ((void (*)(id, SEL, id, id))orig)(self, b1, src, dst);
        };
    });
    SEL b2 = @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:);
    hook(cls, b2, ^id(IMP orig) {
        return ^(id self, id src, NSUInteger ss, NSUInteger sl, MTLOrigin so, MTLSize sz, id dst, NSUInteger ds, NSUInteger dl, MTLOrigin dor) {
            blit_into(src, dst);
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin))orig)(self, b2, src, ss, sl, so, sz, dst, ds, dl, dor);
        };
    });
    SEL b3 = @selector(copyFromTexture:sourceSlice:sourceLevel:toTexture:destinationSlice:destinationLevel:sliceCount:levelCount:);
    hook(cls, b3, ^id(IMP orig) {
        return ^(id self, id src, NSUInteger ss, NSUInteger sl, id dst, NSUInteger ds, NSUInteger dl, NSUInteger sc, NSUInteger lc) {
            blit_into(src, dst);
            ((void (*)(id, SEL, id, NSUInteger, NSUInteger, id, NSUInteger, NSUInteger, NSUInteger, NSUInteger))orig)(self, b3, src, ss, sl, dst, ds, dl, sc, lc);
        };
    });
}

// A presenter that writes the drawable from a compute pass: the textures that pass is given are noted as a render
// pass's are.
static __thread __unsafe_unretained id tl_compute_enc;
static __thread CFMutableArrayRef tl_compute_tex;
static __thread __unsafe_unretained id tl_compute_cb;
static __thread __unsafe_unretained id tl_compute_target;

static void compute_note(id enc, id t) {
    if (tl_internal || enc != tl_compute_enc || !t || ![t conformsToProtocol:@protocol(MTLTexture)]) return;
    if (objc_getAssociatedObject(t, kDrawableTexKey)) tl_compute_target = t;
    else if (tl_compute_tex) CFArrayAppendValue(tl_compute_tex, (__bridge const void *)t);
}

static void compute_ended(void) {
    if (tl_compute_target && tl_compute_cb) {
        if (tl_final_enc) final_pass_ended();
        tl_final_cb = tl_compute_cb;
        objc_setAssociatedObject(tl_compute_cb, kPassTargetKey, tl_compute_target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        tl_final_tex = tl_compute_tex;
        tl_compute_tex = NULL;
        final_pass_ended();
    }
    if (tl_compute_tex) CFRelease(tl_compute_tex);
    tl_compute_tex = NULL;
    tl_compute_enc = nil;
    tl_compute_cb = nil;
    tl_compute_target = nil;
}

static void hook_compute_class(Class cls) {
    SEL c1 = @selector(setTexture:atIndex:);
    hook(cls, c1, ^id(IMP orig) {
        return ^(id self, id t, NSUInteger i) {
            compute_note(self, t);
            ((void (*)(id, SEL, id, NSUInteger))orig)(self, c1, t, i);
        };
    });
    SEL c2 = @selector(setTextures:withRange:);
    hook(cls, c2, ^id(IMP orig) {
        return ^(id self, const id __unsafe_unretained *ts, NSRange r) {
            if (ts) for (NSUInteger i = 0; i < r.length; i++) compute_note(self, ts[i]);
            ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))orig)(self, c2, ts, r);
        };
    });
    SEL c3 = @selector(useResource:usage:);
    hook(cls, c3, ^id(IMP orig) {
        return ^(id self, id res, MTLResourceUsage u) {
            compute_note(self, res);
            ((void (*)(id, SEL, id, MTLResourceUsage))orig)(self, c3, res, u);
        };
    });
    SEL c4 = @selector(useResources:count:usage:);
    hook(cls, c4, ^id(IMP orig) {
        return ^(id self, const id __unsafe_unretained *rs, NSUInteger n, MTLResourceUsage u) {
            if (rs) for (NSUInteger i = 0; i < n; i++) compute_note(self, rs[i]);
            ((void (*)(id, SEL, const id __unsafe_unretained *, NSUInteger, MTLResourceUsage))orig)(self, c4, rs, n, u);
        };
    });
    SEL c5 = @selector(endEncoding);
    hook(cls, c5, ^id(IMP orig) {
        return ^(id self) {
            if (self == tl_compute_enc) compute_ended();
            ((void (*)(id, SEL))orig)(self, c5);
        };
    });
}

// The render encoder: the textures a pass into the drawable reads (to find the game's buffer), and the redirected
// pass's viewports and scissors, scaled to our target as they come.
static void hook_render_class(Class cls) {
    SEL ft = @selector(setFragmentTexture:atIndex:);
    hook(cls, ft, ^id(IMP orig) {
        return ^(id self, id t, NSUInteger i) {
            if (self == tl_final_enc) note_tex(t);
            ((void (*)(id, SEL, id, NSUInteger))orig)(self, ft, t, i);
        };
    });
    SEL fts = @selector(setFragmentTextures:withRange:);
    hook(cls, fts, ^id(IMP orig) {
        return ^(id self, const id __unsafe_unretained *ts, NSRange r) {
            if (self == tl_final_enc && ts) for (NSUInteger k = 0; k < r.length; k++) note_tex(ts[k]);
            ((void (*)(id, SEL, const id __unsafe_unretained *, NSRange))orig)(self, fts, ts, r);
        };
    });
    // Bindless (argument buffers): what a pass reads is only seen here.
    SEL ur = @selector(useResource:usage:stages:);
    hook(cls, ur, ^id(IMP orig) {
        return ^(id self, id res, MTLResourceUsage u, MTLRenderStages st) {
            if (self == tl_final_enc) note_tex(res);
            ((void (*)(id, SEL, id, MTLResourceUsage, MTLRenderStages))orig)(self, ur, res, u, st);
        };
    });
    SEL urs = @selector(useResources:count:usage:stages:);
    hook(cls, urs, ^id(IMP orig) {
        return ^(id self, const id __unsafe_unretained *rs, NSUInteger n, MTLResourceUsage u, MTLRenderStages st) {
            if (self == tl_final_enc && rs) for (NSUInteger k = 0; k < n; k++) note_tex(rs[k]);
            ((void (*)(id, SEL, const id __unsafe_unretained *, NSUInteger, MTLResourceUsage, MTLRenderStages))orig)(self, urs, rs, n, u, st);
        };
    });
    SEL vp = @selector(setViewport:);
    hook(cls, vp, ^id(IMP orig) {
        return ^(id self, MTLViewport v) {
            if (self == g_redirect_enc) v = redirect_viewport(v);
            ((void (*)(id, SEL, MTLViewport))orig)(self, vp, v);
        };
    });
    SEL vps = @selector(setViewports:count:);
    hook(cls, vps, ^id(IMP orig) {
        return ^(id self, const MTLViewport *v, NSUInteger n) {
            if (self == g_redirect_enc && v && n && n <= 16) {
                MTLViewport w[16];
                for (NSUInteger k = 0; k < n; k++) w[k] = redirect_viewport(v[k]);
                ((void (*)(id, SEL, const MTLViewport *, NSUInteger))orig)(self, vps, w, n);
                return;
            }
            ((void (*)(id, SEL, const MTLViewport *, NSUInteger))orig)(self, vps, v, n);
        };
    });
    SEL sc = @selector(setScissorRect:);
    hook(cls, sc, ^id(IMP orig) {
        return ^(id self, MTLScissorRect r) {
            if (self == g_redirect_enc) r = redirect_scissor(r);
            ((void (*)(id, SEL, MTLScissorRect))orig)(self, sc, r);
        };
    });
    SEL scs = @selector(setScissorRects:count:);
    hook(cls, scs, ^id(IMP orig) {
        return ^(id self, const MTLScissorRect *r, NSUInteger n) {
            if (self == g_redirect_enc && r && n && n <= 16) {
                MTLScissorRect w[16];
                for (NSUInteger k = 0; k < n; k++) w[k] = redirect_scissor(r[k]);
                ((void (*)(id, SEL, const MTLScissorRect *, NSUInteger))orig)(self, scs, w, n);
                return;
            }
            ((void (*)(id, SEL, const MTLScissorRect *, NSUInteger))orig)(self, scs, r, n);
        };
    });
    SEL end = @selector(endEncoding);
    hook(cls, end, ^id(IMP orig) {
        return ^(id self) {
            if (self == tl_final_enc) final_pass_ended();
            if (self == g_redirect_enc) g_redirect_enc = nil;
            ((void (*)(id, SEL))orig)(self, end);
        };
    });
}

// The render encoder's class (D3DMetal's), hooked once when first seen.
static void render_class_seen(id enc) {
    static Class last;
    Class c = [enc class];
    if (c != last) { hook_render_class(c); last = c; }
}

// A render pass begins. Into the game's buffer while Postframe takes frames: redirected (see the top of this file).
// Into anything else: a candidate for the game's render size, or (into the drawable) watched for the game's buffer.
static id render_pass(id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *d, IMP orig, SEL sel) {
    if (tl_internal || tl_depth) return ((id (*)(id, SEL, id))orig)(cb, sel, d);
    uint32_t rw = 0, rh = 0;
    MTLRenderPassDescriptor *rd = g_bb_sig.set ? redirect_desc(d, &rw, &rh) : nil;
    if (rd) {
        id<MTLTexture> b0 = root_of(d.colorAttachments[0].texture);
        id enc = ((id (*)(id, SEL, id))orig)(cb, sel, rd);
        if (enc) {
            render_class_seen(enc);
            g_redirect_w = rw;
            g_redirect_h = rh;
            g_redirect_sx = (double)rw / b0.width;
            g_redirect_sy = (double)rh / b0.height;
            g_redirect_enc = enc;
            os_unfair_lock_lock(&g_lock);
            g_frame = rd.colorAttachments[0].resolveTexture ?: rd.colorAttachments[0].texture;
            g_frame_w = rw;
            g_frame_h = rh;
            g_frame_passes++;
            g_disp_w = g_disp_h = g_any_w = g_any_h = 0;
            g_full_scene = 0;
            os_unfair_lock_unlock(&g_lock);
            char said[160];
            snprintf(said, sizeof said, "%ux%u %lux%lu", rw, rh, (unsigned long)b0.width, (unsigned long)b0.height);
            if (strcmp(said, g_redirect_said)) {
                strcpy(g_redirect_said, said);
                tlog("frames: the game's last pass draws at %ux%u, its own size, instead of %lux%lu", rw, rh,
                     (unsigned long)b0.width, (unsigned long)b0.height);
            }
            return enc;
        }
        // refused: the game's own pass as it asked
    }
    id enc = ((id (*)(id, SEL, id))orig)(cb, sel, d);
    id<MTLTexture> t = d.colorAttachments[0].texture;
    if (!enc || !t) return enc;
    id<MTLTexture> r = root_of(t);
    if (is_backbuffer(r)) {
        // The game's buffer, not redirected (Postframe isn't taking frames): the frame's candidates start again.
        os_unfair_lock_lock(&g_lock);
        g_disp_w = g_disp_h = g_any_w = g_any_h = 0;
            g_full_scene = 0;
        os_unfair_lock_unlock(&g_lock);
    } else {
        note_drawn(r, d.depthAttachment.texture != nil || d.stencilAttachment.texture != nil);
    }
    if (objc_getAssociatedObject(t, kDrawableTexKey)) {
        render_class_seen(enc);
        if (tl_final_enc) final_pass_ended();
        tl_final_enc = enc;
        tl_final_cb = cb;
        objc_setAssociatedObject(cb, kPassTargetKey, t, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        tl_final_tex = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    }
    return enc;
}

static void compute_pass(id<MTLCommandBuffer> cb, id enc) {
    if (!enc || tl_internal || tl_depth) return;
    static Class hooked;
    if ([enc class] != hooked) { hook_compute_class([enc class]); hooked = [enc class]; }
    if (tl_compute_tex) CFRelease(tl_compute_tex);
    tl_compute_enc = enc;
    tl_compute_cb = cb;
    tl_compute_target = nil;
    tl_compute_tex = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
}

static void hook_command_buffer_class(Class cls) {
    SEL sel_cmp = @selector(computeCommandEncoder);
    hook(cls, sel_cmp, ^id(IMP orig) {
        return ^id(id self) {
            id enc = ((id (*)(id, SEL))orig)(self, sel_cmp);
            compute_pass(self, enc);
            return enc;
        };
    });
    SEL sel_cmpd = @selector(computeCommandEncoderWithDescriptor:);
    hook(cls, sel_cmpd, ^id(IMP orig) {
        return ^id(id self, id d) {
            id enc = ((id (*)(id, SEL, id))orig)(self, sel_cmpd, d);
            compute_pass(self, enc);
            return enc;
        };
    });
    SEL sel_blit = @selector(blitCommandEncoder);
    hook(cls, sel_blit, ^id(IMP orig) {
        return ^id(id self) {
            id enc = ((id (*)(id, SEL))orig)(self, sel_blit);
            static Class hooked;
            if (enc && [enc class] != hooked) { hook_blit_class([enc class]); hooked = [enc class]; }
            return enc;
        };
    });
    SEL sel_enc = @selector(renderCommandEncoderWithDescriptor:);
    hook(cls, sel_enc, ^id(IMP orig) {
        return ^id(id self, MTLRenderPassDescriptor *d) { return render_pass(self, d, orig, sel_enc); };
    });
    SEL sel = @selector(presentDrawable:);
    hook(cls, sel, ^id(IMP orig) {
        return ^(id self, id drawable) {
            cb_present(self, drawable);
            ((void (*)(id, SEL, id))orig)(self, sel, drawable);
        };
    });
    SEL sel_at = @selector(presentDrawable:atTime:);
    hook(cls, sel_at, ^id(IMP orig) {
        return ^(id self, id drawable, CFTimeInterval at) {
            cb_present(self, drawable);
            ((void (*)(id, SEL, id, CFTimeInterval))orig)(self, sel_at, drawable, at);
        };
    });
    SEL sel_min = @selector(presentDrawable:afterMinimumDuration:);
    hook(cls, sel_min, ^id(IMP orig) {
        return ^(id self, id drawable, CFTimeInterval dur) {
            cb_present(self, drawable);
            ((void (*)(id, SEL, id, CFTimeInterval))orig)(self, sel_min, drawable, dur);
        };
    });
    SEL sel_commit = @selector(commit);
    hook(cls, sel_commit, ^id(IMP orig) {
        return ^(id<MTLCommandBuffer> self) {
            if (tl_internal || tl_depth) {
                ((void (*)(id, SEL))orig)(self, sel_commit);
                return;
            }
            tl_depth++;
            NSArray *p = objc_getAssociatedObject(self, kPresentKey);
            if (p) objc_setAssociatedObject(self, kPresentKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            os_unfair_lock_lock(&g_lock);
            g_last_cb = self;
            g_last_cb_done = 0;
            os_unfair_lock_unlock(&g_lock);
            // Handlers can only be added before commit: this one runs the copies of drawables presented on their own
            // after this command buffer, once it has completed.
            [self addCompletedHandler:^(id<MTLCommandBuffer> b) {
                NSArray *run = nil;
                os_unfair_lock_lock(&g_lock);
                if (g_last_cb == b) {
                    g_last_cb_done = 1;
                    if (g_after_last_cb.count) {
                        run = [g_after_last_cb copy];
                        [g_after_last_cb removeAllObjects];
                    }
                }
                os_unfair_lock_unlock(&g_lock);
                for (void (^copy)(void) in run) copy();
            }];
            // The copy goes at the end of the game's own command buffer: after the frame is drawn, before it shows.
            if (p) capture_into(self, p[0], [p[1] unsignedLongLongValue], [p[2] unsignedLongLongValue]);
            ((void (*)(id, SEL))orig)(self, sel_commit);
            tl_depth--;
        };
    });
}

static void hook_drawable_class(Class cls) {
    // Present after commit: the frame was drawn by the command buffer the game committed last. Never ask the game's
    // queue for a command buffer here: copy on our own queue once that command buffer has completed.
    void (^direct)(id) = ^(id self) {
        NSArray *p = note_present(self);
        if (!p) return;
        id<CAMetalDrawable> drawable = p[0];
        uint64_t index = [p[1] unsignedLongLongValue], t = [p[2] unsignedLongLongValue];
        void (^copy)(void) = ^{ capture_own(drawable, index, t, nil, 0); };
        int later = 0, overflow = 0;
        os_unfair_lock_lock(&g_lock);
        if (g_last_cb && !g_last_cb_done) {
            if (!g_after_last_cb) g_after_last_cb = [NSMutableArray new];
            if (g_after_last_cb.count < 4) [g_after_last_cb addObject:copy];   // more waiting would be stale frames
            else overflow = 1;
            later = 1;
        }
        os_unfair_lock_unlock(&g_lock);
        if (overflow) { COUNT(N_PRESENTED); COUNT(N_NOSLOT); }
        if (!later) copy();
    };
    SEL sel = @selector(present);
    hook(cls, sel, ^id(IMP orig) {
        return ^(id self) {
            if (!tl_internal && !tl_depth) { tl_depth++; direct(self); tl_depth--; }
            ((void (*)(id, SEL))orig)(self, sel);
        };
    });
    SEL sel_at = @selector(presentAtTime:);
    hook(cls, sel_at, ^id(IMP orig) {
        return ^(id self, CFTimeInterval at) {
            if (!tl_internal && !tl_depth) { tl_depth++; direct(self); tl_depth--; }
            ((void (*)(id, SEL, CFTimeInterval))orig)(self, sel_at, at);
        };
    });
    SEL sel_min = @selector(presentAfterMinimumDuration:);
    hook(cls, sel_min, ^id(IMP orig) {
        return ^(id self, CFTimeInterval dur) {
            if (!tl_internal && !tl_depth) { tl_depth++; direct(self); tl_depth--; }
            ((void (*)(id, SEL, CFTimeInterval))orig)(self, sel_min, dur);
        };
    });
}

// Metal 4: waitForDrawable, commit:count:, signalDrawable:, then present. Our copy runs on our own queue after an
// event the game's queue signals once the frame's work is done.
static void hook_mtl4_queue_class(Class cls) {
    SEL sel = NSSelectorFromString(@"signalDrawable:");
    SEL sel_signal = NSSelectorFromString(@"signalEvent:value:");
    hook(cls, sel, ^id(IMP orig) {
        return ^(id self, id drawable) {
            if (!tl_internal && !tl_depth && drawable) {
                tl_depth++;
                NSArray *p = note_present(drawable);
                if (p && g_mtl4_event) {
                    os_unfair_lock_lock(&g_lock);
                    uint64_t v = ++g_mtl4_value;
                    os_unfair_lock_unlock(&g_lock);
                    // Signalled whether or not we copy, so our queue's waits always end.
                    ((void (*)(id, SEL, id, uint64_t))objc_msgSend)(self, sel_signal, g_mtl4_event, v);
                    capture_own(p[0], [p[1] unsignedLongLongValue], [p[2] unsignedLongLongValue], g_mtl4_event, v);
                }
                tl_depth--;
            }
            ((void (*)(id, SEL, id))orig)(self, sel, drawable);
        };
    });
}

// The first drawable this process asks for: everything is set up here, once.
static void setup(CAMetalLayer *layer) {
    tl_internal++;
    id<MTLDevice> device = layer.device;
    log_open();
    const char *svc = getenv("POSTFRAME_TAP_SERVICE");   // another Mach name (the tests' host)
    if (svc && *svc) g_service = svc;
    char exe[64];
    exe_name(exe, sizeof exe);
    tlog("Postframe tap %d in %s (%s%s)", TAP_VERSION, exe,
#if defined(__arm64__)
         "arm64",
#else
         "x86_64",
#endif
         translated() ? ", Rosetta" : "");
    g_device = device;
    g_queue = [device newCommandQueue];
    g_ctl = dispatch_queue_create("tap", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                                QOS_CLASS_USER_INTERACTIVE, 0));
    // The classes this device's command buffers really are.
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    hook_command_buffer_class([cb class]);
    id<MTLCommandBuffer> cbu = [g_queue commandBufferWithUnretainedReferences];
    if ([cbu class] != [cb class]) hook_command_buffer_class([cbu class]);
    if (@available(macOS 26.0, *)) {
        SEL mk4 = NSSelectorFromString(@"newMTL4CommandQueue");
        if ([device respondsToSelector:mk4]) {
            id q4 = ((id (*)(id, SEL))objc_msgSend)(device, mk4);
            if (q4) hook_mtl4_queue_class([q4 class]);
            g_mtl4_event = [device newEvent];
        }
    }
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_ctl);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 20);
    dispatch_source_set_event_handler(t, ^{ ctl_tick(); });
    static dispatch_source_t timer __attribute__((unused));
    timer = t;
    dispatch_resume(t);
    tl_internal--;
}

static IMP g_orig_next_drawable;

static id hooked_next_drawable(CAMetalLayer *self, SEL _cmd) {
    id<CAMetalDrawable> d = ((id (*)(id, SEL))g_orig_next_drawable)(self, _cmd);
    if (!d || tl_internal || !self.device) return d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ setup(self); });
    static Class last_drawable_class;
    Class dc = [(id)d class];
    if (dc != last_drawable_class) {
        hook_drawable_class(dc);
        last_drawable_class = dc;
    }
    // Copies need readable frames: once Postframe has taken frames, the game's layer stops being framebufferOnly
    // (from its next drawable on).
    if (g_readable && self.framebufferOnly && self == g_target) {
        self.framebufferOnly = NO;
        tlog("the game's layer made readable");
    }
    objc_setAssociatedObject(d.texture, kDrawableTexKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // A layer may hand out the same drawable object again (D3DMetal's do): each nextDrawable is a new frame.
    objc_setAssociatedObject(d, kSeenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return d;
}

// Loading costs one method swap; nothing else happens until the process asks for a drawable (so a process that never
// presents a Metal frame is untouched).
__attribute__((constructor)) static void tap_init(void) {
    const char *on = getenv("POSTFRAME_TAP");
    if (on && !strcmp(on, "0")) return;
    Class cls = objc_getClass("CAMetalLayer");
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, @selector(nextDrawable));
    if (!m) return;
    g_hooked = [NSMutableSet new];
    const char *rd = getenv("POSTFRAME_TAP_REDIRECT");
    g_redirect_on = !(rd && !strcmp(rd, "0"));
    g_orig_next_drawable = method_getImplementation(m);
    method_setImplementation(m, (IMP)hooked_next_drawable);
}
