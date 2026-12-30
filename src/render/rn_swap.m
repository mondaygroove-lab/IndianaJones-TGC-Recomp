// id Tech 8's swap chain on Metal (Engine -> Metal, as DOOM Eternal's renderer).
//
//   setup    vkCreateSwapchainKHR / vkGetSwapchainImagesKHR / vkDestroySwapchainKHR are one-off setup natives (as the
//            device's are): the swap chain's images are textures of the renderer's own, and the window's CAMetalLayer
//            is set up for the format, color space and present mode the engine asked for.
//   frame    the engine's acquire sites (F_140c9f0xx) and present sites (F_140c9f5xx) are patched (tools: patches.txt):
//            acquire hands out the next image (nothing to wait for: the queue runs in commit order), present copies
//            the image into the layer's next drawable once the frame's work has run, and presents it.
#include <stdatomic.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <MetalFX/MetalFX.h>
#include <os/proc.h>
#include "rn.h"
#include "rn_objects.h"
#include "rn_mtl.h"

void *rn_dbg_snap_target(void *tex); void rn_dbg_snap_written(void *copy);   // rn_debug.m

#define SWAP_MAX 4
typedef struct RnSwapchain {
    RnSurface *surf;
    uint32_t w, h, n, next;
    VkFormat format;
    RnImage *img[SWAP_MAX];
} RnSwapchain;

static MTLPixelFormat swap_pixel_format(VkFormat f) {
    switch (f) {
    case VK_FORMAT_A2B10G10R10_UNORM_PACK32: case VK_FORMAT_A2R10G10B10_UNORM_PACK32: return MTLPixelFormatRGB10A2Unorm;
    case VK_FORMAT_R16G16B16A16_SFLOAT: return MTLPixelFormatRGBA16Float;
    case VK_FORMAT_B8G8R8A8_SRGB: return MTLPixelFormatBGRA8Unorm_sRGB;
    default: return MTLPixelFormatBGRA8Unorm;
    }
}

static RnImage *swap_image(uint32_t w, uint32_t h, VkFormat format) {
    MTLPixelFormat pf = swap_pixel_format(format);
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    RnImage *im = calloc(1, sizeof *im);
    im->ci = (VkImageCreateInfo){.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = format,
        .extent = {w, h, 1}, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT,
        .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT |
                 VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT};
    im->format = pf;
    im->desc = RN_RETAIN(d);
    im->tex = RN_RETAIN([RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newTextureWithDescriptor:d]);
    rn_resident(im->tex, true);
    return im;
}

// vkCreateSwapchainKHR(device, VkSwapchainCreateInfoKHR*, alloc, *swapchain)
RN_POOLED(I_vulkan_1_dll_vkCreateSwapchainKHR) {
    const VkSwapchainCreateInfoKHR *ci = PTR(A1);
    RnSurface *surf = (RnSurface *)(uintptr_t)ci->surface;
    if (!surf || !surf->layer) { RET(VK_ERROR_SURFACE_LOST_KHR); return; }
    RnSwapchain *s = calloc(1, sizeof *s);
    s->surf = surf; s->w = ci->imageExtent.width; s->h = ci->imageExtent.height; s->format = ci->imageFormat;
    s->n = MIN(MAX(ci->minImageCount, 2u), (uint32_t)SWAP_MAX);
    @autoreleasepool {
        CAMetalLayer *layer = (__bridge CAMetalLayer *)surf->layer;
        bool pq = ci->imageColorSpace == VK_COLOR_SPACE_HDR10_ST2084_EXT;
        bool scrgb = ci->imageColorSpace == VK_COLOR_SPACE_EXTENDED_SRGB_LINEAR_EXT;
        layer.device = RN_OBJ(id<MTLDevice>, rn_gpu.mtl);
        layer.pixelFormat = swap_pixel_format(ci->imageFormat);
        layer.wantsExtendedDynamicRangeContent = pq || scrgb;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(pq ? kCGColorSpaceITUR_2100_PQ : scrgb ? kCGColorSpaceExtendedLinearSRGB : kCGColorSpaceSRGB);
        layer.colorspace = cs; CGColorSpaceRelease(cs);
        // HDR: the brightest and darkest the game's own tone mapping makes (r_hdrDisplayMaxNits 1000, MinNits 0.0001), as the
        // Eternal port says it. Without it nothing is tone mapped: what is brighter than the screen can go is cut off flat.
        // (Not vkSetHdrMetadataEXT's 4000, r_hdrDisplayMaxLuminance: nothing in the picture is that bright.)
        layer.EDRMetadata = pq ? [CAEDRMetadata HDR10MetadataWithMinLuminance:0.0001f maxLuminance:1000 opticalOutputScale:100] : nil;
        if (pq) RN_LOG("swap chain: HDR, tone mapped by iOS from 1000 nits\n");
        layer.framebufferOnly = NO;                      // present copies into the drawable
        layer.drawableSize = CGSizeMake(s->w, s->h);     // Core Animation scales it to the window
        layer.maximumDrawableCount = 3;
        LAYER_SET_VSYNC(layer, ci->presentMode == VK_PRESENT_MODE_FIFO_KHR || ci->presentMode == VK_PRESENT_MODE_FIFO_RELAXED_KHR);
        for (uint32_t i = 0; i < s->n; i++) s->img[i] = swap_image(s->w, s->h, s->format);
        // Cleared to black once: Indy's MOTOR draws its 16:9 picture into part of the image and never writes the rest
        // (the letterbox bars), which on Windows is fresh zeroed memory; a new Metal texture holds anything
        {
            RN_IOS_GATE;
            static id<MTLCommandQueue> clear_queue;
            if (!clear_queue) clear_queue = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newCommandQueue];
            id<MTLCommandBuffer> cb = [clear_queue commandBuffer];
            for (uint32_t i = 0; i < s->n; i++) {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = RN_OBJ(id<MTLTexture>, s->img[i]->tex);
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
            }
            [cb commit];
            [cb waitUntilCompleted];
        }
        RN_LOG("swap chain: %ux%u, %u images, format %d, color space %d, vsync %s\n", s->w, s->h, s->n, ci->imageFormat,
               ci->imageColorSpace, LAYER_VSYNC(layer) ? "on" : "off");
    }
    *(uint64_t *)PTR(A3) = RN_TOKEN(s);
    RET(VK_SUCCESS);
}

// vkGetSwapchainImagesKHR(device, swapchain, *count, images)
RN_POOLED(I_vulkan_1_dll_vkGetSwapchainImagesKHR) {
    RnSwapchain *s = PTR(A1);
    uint32_t *count = PTR(A2);
    uint64_t *out = PTR(A3);
    if (!out) { *count = s->n; RET(VK_SUCCESS); return; }
    uint32_t n = MIN(*count, s->n);
    for (uint32_t i = 0; i < n; i++) out[i] = RN_TOKEN(s->img[i]);
    *count = n;
    RET(n < s->n ? VK_INCOMPLETE : VK_SUCCESS);
}

// vkDestroySwapchainKHR(device, swapchain, alloc): the images may still be named by views the engine holds this
// frame; they are left alive
void I_vulkan_1_dll_vkDestroySwapchainKHR(CPU *c) { free(PTR(A1)); }

// The copies into the drawables run on the present queue, each behind the wait for its own drawable, while the main queue goes
// on: up to three wait there. The game draws into two images in turn, and MetalFX into two outputs, so the picture two frames
// later was drawn over the one still waiting, and the screen showed frames as 3, 2, 3 (16 times in a 20 s recording;
// a light that had just come on blinked). An image is written again only once its last copy is done.
static id<MTLSharedEvent> copied; static uint64_t copy_of[SWAP_MAX];   // by swap chain image: the copy that reads it (0 none)
static void copy_wait(uint64_t v) {
    if (!v || !copied || copied.signaledValue >= v) return;
    uint64_t t0 = rn_now(); bool ok = [copied waitUntilSignaledValue:v timeoutMS:250]; uint64_t dt = rn_now() - t0;   // (never for good: the app may be leaving the front)
    rn_wait_add(RN_WAIT_DRAWABLE, dt);
    static _Atomic uint32_t n; uint32_t k = ++n;
    if (k <= 3 || k % 500 == 0 || !ok) { static _Atomic int late; if (ok || late++ < 10) RN_LOG("present: waited %.1f ms for a copy to the screen (%u times so far)%s\n", dt / 1e6, k, ok ? "" : ": gave up"); }
}

// the engine's vkAcquireNextImageKHR sites (device, swapchain, timeout, semaphore, fence, *index): the next image.
// The queue runs in commit order, so nothing waits on the semaphore; it and the fence are signaled with the work so far.
uint64_t rn_swapchain_acquire(uint64_t swapchain, uint64_t semaphore, uint64_t fence, uint64_t index) {
    RnSwapchain *s = PTR(swapchain);
    if (!s) return (uint64_t)(int64_t)VK_ERROR_OUT_OF_DATE_KHR;
    copy_wait(copy_of[s->next]);
    wr32(index, s->next);
    s->next = (s->next + 1) % s->n;
    RnSync *sem = PTR(semaphore), *f = PTR(fence);
    if (sem) { uint64_t v = ++sem->next; rn_queue_signal(sem->event, v); }
    if (f) { uint64_t v = ++f->next; rn_queue_signal(f->event, v); f->target = v; }
    return VK_SUCCESS;
}

// Frame generation (rn_streamline.m, Metal 4): the frame MetalFX made between the last real frame and this one goes
// into a drawable of its own, presented before the real one. With vsync each takes the next refresh. Without, the real
// one waits until the generated one has been up for half the game's frame time, measured between presents without the
// time spent here waiting for drawables (with that time in, the wait fed back into it and the game slowed down).
static double fg_entry, fg_blocked, fg_frame;   // this present's start, its drawable waits, the frame time (average)
static void fg_time_present(void) {
    double now = CFAbsoluteTimeGetCurrent(), dt = fg_entry ? now - fg_entry - fg_blocked : 0;
    fg_entry = now; fg_blocked = 0;
    if (dt > 0 && dt < 0.25) fg_frame = fg_frame ? fg_frame * 0.9 + dt * 0.1 : dt;
}
// what reaches the screen while frame generation runs, logged every 5 seconds
static _Atomic uint32_t fg_shown[2];   // real, generated
static void fg_count(id<CAMetalDrawable> d, int generated) {
    [d addPresentedHandler:^(id<MTLDrawable> dr) { if (dr.presentedTime > 0) fg_shown[generated]++; }];
    static double t0; double now = CFAbsoluteTimeGetCurrent();
    if (!t0) t0 = now;
    if (now - t0 >= 5) {
        uint32_t r = atomic_exchange(&fg_shown[0], 0), g = atomic_exchange(&fg_shown[1], 0);
        RN_LOG("frame generation: on screen in %.1f s: %u real, %u generated (%.1f fps shown); game frame %.1f ms\n",
               now - t0, r, g, (r + g) / (now - t0), fg_frame * 1000);
        t0 = now;
    }
}
// gen (written by gc's work) into d, then d presented; gc is committed. split: the copy on the present queue
static void present_generated(id<CAMetalDrawable> d, id<MTLTexture> gen, void *gc, bool split) {
    NSUInteger w = MIN(gen.width, d.texture.width), h = MIN(gen.height, d.texture.height);
    id<MTL4CommandQueue> q = (__bridge id<MTL4CommandQueue>)rn_mtl_queue4();
    if (split) {
        static id<MTLSharedEvent> done; static uint64_t at;
        if (!done) done = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newSharedEvent];
        rn_cb_commit(gc);
        [q signalEvent:done value:++at];
        id<MTL4CommandQueue> qp = (__bridge id<MTL4CommandQueue>)rn_mtl_queue4_present();
        void *pc = rn_cb_new();
        id<MTLBlitCommandEncoder> pb = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(pc, RN_ENC_BLIT, nil, NULL);
        [pb copyFromTexture:gen sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                  toTexture:d.texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [pb endEncoding];
        [qp waitForEvent:done value:at];
        [qp waitForDrawable:d];
        rn_cb_commit_present(pc);
        [qp signalDrawable:d];
    } else {
        id<MTLBlitCommandEncoder> b = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(gc, RN_ENC_BLIT, nil, NULL);
        rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
        [b copyFromTexture:gen sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                 toTexture:d.texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        rn_order_end((__bridge void *)b, RN_ENC_BLIT);
        [b endEncoding];
        [q waitForDrawable:d];
        rn_cb_commit(gc);
        [q signalDrawable:d];
    }
    fg_count(d, 1);
    [d present];
}

// MetalFX (the FX button, src/ios/touch_controls.m), as in the DOOM ports: the finished picture upscaled to the pixels the
// game's view covers, with the spatial scaler, instead of stretched by the screen. Encoded with the copy into the drawable,
// on the present queue. Two outputs in turn: one frame's copy may still read its own while the next is written.
_Atomic int ind_fx_on, ind_fx_state; _Atomic uint32_t ind_view_w, ind_view_h;
static struct { __unsafe_unretained id<MTLFXSpatialScalerBase> scaler; void *scaler_obj, *out[2]; uint32_t iw, ih, ow, oh, n; uint64_t used[2]; MTLPixelFormat pf; bool failed; } fx;
// The GPU stood still for seconds in a level (rn_debug.m, freeze_frame): one thing after another that could be the cause is
// left out until the next launch, and the log says which: MetalFX, the textures' second heap, the present copy's own queue.
static _Atomic int stall_step;   // 1: no MetalFX (switching FX off and on tries it again), 2: one queue
void ind_gpu_stalled(double ms) {
    extern bool ind_textures_give(void); static int said;
    const char *what = "nothing left to leave out";
    if (stall_step < 1 && ind_fx_state > 0) { stall_step = 1; what = "MetalFX off from here on"; }
    else if (ind_textures_give()) what = "the textures' second heap goes back";
    else if (stall_step < 2) { stall_step = 2; what = "the present copy goes to the main queue (and no MetalFX)"; }
    if (said++ < 20) RN_LOG("GPU stall: %.0f ms: %s\n", ms, what);
}
static void fx_drop(void) {   // (in flight work may still use them)
    if (fx.scaler_obj) rn_defer_release(fx.scaler_obj);
    for (int i = 0; i < 2; i++) if (fx.out[i]) rn_defer_retire(fx.out[i]);
    memset(&fx, 0, sizeof fx);
}
static id<MTLTexture> fx_output(id<MTLTexture> src) {   // where to upscale src to, nil: shown as it is
    uint32_t vw = ind_view_w, vh = ind_view_h, iw = src ? (uint32_t)src.width : 0, ih = src ? (uint32_t)src.height : 0;
    if (!ind_fx_on && stall_step == 1) stall_step = 0;
    if (stall_step && ind_fx_on) { if (fx.iw) { fx_drop(); RN_LOG("MetalFX: off after a GPU stall\n"); } ind_fx_state = -2; return nil; }
    if (!ind_fx_on || !iw || !vw || !vh) { if (fx.iw) { fx_drop(); RN_LOG("MetalFX: off\n"); } ind_fx_state = 0; return nil; }
    double k = MIN((double)vw / iw, (double)vh / ih);
    if (k <= 1.02) { if (fx.iw) fx_drop(); ind_fx_state = 0; return nil; }   // already the screen's own size
    uint32_t ow = (uint32_t)(iw * k + 0.5), oh = (uint32_t)(ih * k + 0.5);
    if (fx.iw != iw || fx.ih != ih || fx.ow != ow || fx.oh != oh || fx.pf != src.pixelFormat) {
        fx_drop(); fx.iw = iw; fx.ih = ih; fx.ow = ow; fx.oh = oh; fx.pf = src.pixelFormat; fx.failed = true;
        id<MTLDevice> dev = RN_OBJ(id<MTLDevice>, rn_gpu.mtl); id<MTLFXSpatialScalerBase> sc = nil;
        bool room = true;   // its textures and the larger drawables take about 50 MB: not with iOS's limit that close
#if TARGET_OS_IOS
        size_t left = os_proc_available_memory(); room = left > 200u << 20;
        if (!room) RN_LOG("MetalFX: only %zu MB left before iOS's limit\n", left >> 20);
#endif
        if (room && [MTLFXSpatialScalerDescriptor supportsDevice:dev] && [MTLFXSpatialScalerDescriptor supportsMetal4FX:dev]) {
            MTLFXSpatialScalerDescriptor *sd = [MTLFXSpatialScalerDescriptor new];
            sd.inputWidth = iw; sd.inputHeight = ih; sd.outputWidth = ow; sd.outputHeight = oh;
            sd.colorTextureFormat = sd.outputTextureFormat = fx.pf;
            sd.colorProcessingMode = fx.pf == MTLPixelFormatRGBA16Float ? MTLFXSpatialScalerColorProcessingModeHDR
                                                                       : MTLFXSpatialScalerColorProcessingModePerceptual;   // (sRGB or PQ values)
            static id<MTL4Compiler> compiler; if (!compiler) compiler = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:nil];
            @try { if (compiler) sc = (id<MTLFXSpatialScalerBase>)[sd newSpatialScalerWithDevice:dev compiler:compiler]; }
            @catch (NSException *e) { RN_LOG("MetalFX: %s\n", e.reason.UTF8String); }
        }
        if (sc) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fx.pf width:ow height:oh mipmapped:NO];
            td.usage = sc.outputTextureUsage | MTLTextureUsageShaderRead; td.storageMode = MTLStorageModePrivate; td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
            id<MTLTexture> t[2] = { [dev newTextureWithDescriptor:td], [dev newTextureWithDescriptor:td] };
            if (t[0] && t[1]) {
                for (int i = 0; i < 2; i++) { fx.out[i] = RN_RETAIN(t[i]); rn_resident(fx.out[i], true); }
                rn_resident_commit(); fx.scaler_obj = (void *)CFBridgingRetain(sc); fx.scaler = sc; fx.failed = false;
            }
        }
        RN_LOG("MetalFX: %ux%u -> %ux%u, format %lu%s\n", iw, ih, ow, oh, (unsigned long)fx.pf, fx.failed ? ": not possible, shown as it is" : "");
    }
    ind_fx_state = fx.failed ? -1 : 1;
    if (fx.failed) return nil;
    copy_wait(fx.used[fx.n & 1]);
    return (__bridge id<MTLTexture>)fx.out[fx.n++ & 1];
}
// Where MetalFX runs. An A20's GPU (iPhone Duo) stopped for 4 seconds every few seconds with it on the present queue, beside
// the next frame's rendering (IPA 22 and 23; none while it was off): there it goes at the end of the frame on the main queue,
// as in the DOOM ports. An A19 (iPhone Air) never did, and keeps it beside. RT_RN_FX_INLINE=0 / 1 sets it.
static bool fx_inline(void) {
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("RT_RN_FX_INLINE");
        v = e && *e ? *e != '0' : ![RN_OBJ(id<MTLDevice>, rn_gpu.mtl).name containsString:@"A19"];
        RN_LOG("MetalFX: runs %s\n", v ? "at the end of the frame, on the main queue" : "with the present copy, on its queue");
    }
    return v;
}
static id<MTLFence> fx_encode(void *pc, id<MTLTexture> src, id<MTLTexture> out, id<MTLFence> with) {   // the fence the copy waits for
    static id<MTLFence> own; if (!with && !own) own = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newFence];
    id<MTLFence> fence = with ? with : own;
    fx.scaler.colorTexture = src; fx.scaler.outputTexture = out; fx.scaler.fence = fence;
    fx.scaler.inputContentWidth = fx.iw; fx.scaler.inputContentHeight = fx.ih;
    [(id<MTL4FXSpatialScaler>)fx.scaler encodeToCommandBuffer:(__bridge id<MTL4CommandBuffer>)rn_cb_mtl4(pc)];
    return fence;
}

// Each picture goes to the screen from one queue, in order, once its copy is done. With present called right after the copy was
// sent, the screen now and then showed a picture for one refresh before the one it follows (3, 2, 3), and once one from
// 3 seconds earlier (recording of IPA 41). hold: how long the one before stays up at least, kept here by the clock.
static pthread_mutex_t shown_mu = PTHREAD_MUTEX_INITIALIZER;
static void present_in_order(id<CAMetalDrawable> d, id<MTLSharedEvent> ev, uint64_t v, double hold) {
    static dispatch_queue_t q; static uint64_t seq; uint64_t k = ++seq;
    if (!q) q = dispatch_queue_create("rn.present", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    [d addPresentedHandler:^(id<MTLDrawable> dr) {
        static uint64_t last; static double at; static uint32_t n, never, wrong;
        double t = dr.presentedTime;
        pthread_mutex_lock(&shown_mu);
        if (t <= 0) never++;
        else { if (last && (k > last) != (t > at)) wrong++; if (k > last) { last = k; at = t; } }
        if (++n == 600) { RN_LOG("present: of 600 pictures %u never shown, %u out of order\n", never, wrong); n = never = wrong = 0; }
        pthread_mutex_unlock(&shown_mu);
    }];
    dispatch_async(q, ^{ @autoreleasepool {
        static uint64_t before;   // (this queue's own)
        if (![ev waitUntilSignaledValue:v timeoutMS:500]) { static int late; if (late++ < 10) RN_LOG("present: a copy to the screen took over 500 ms\n"); }
        uint64_t now = rn_now(), next = before + (uint64_t)(hold * 1e9);
        if (before && hold > 0 && next > now && next - now < 100000000ull) { struct timespec ts = {0, (long)(next - now)}; nanosleep(&ts, NULL); }
        before = rn_now();
        [d present];
    } });
}

// the engine's vkQueuePresentKHR sites (queue, VkPresentInfoKHR*): each swap chain's image into its layer's next
// drawable, after the work committed so far
uint64_t rn_swapchain_present(uint64_t queue, uint64_t info) {
    (void)queue;
    const VkPresentInfoKHR *pi = PTR(info);
    rn_dbg_frame_presented();
    fg_time_present();
    { extern void ind_pools_hold(void); ind_pools_hold(); }   // (rn_vk_indy.m)
    for (uint32_t i = 0; pi && i < pi->swapchainCount; i++) {
        RnSwapchain *s = (RnSwapchain *)(uintptr_t)pi->pSwapchains[i];
        uint32_t idx = pi->pImageIndices[i];
        if (pi->pResults) pi->pResults[i] = VK_SUCCESS;
        if (!s || idx >= s->n) continue;
        @autoreleasepool {
            CAMetalLayer *layer = (__bridge CAMetalLayer *)s->surf->layer;
            { extern void ind_present_options(uint32_t, uint32_t); ind_present_options(s->w, s->h); }   // (rn_vk_indy.m)
            static int split = -1; if (split < 0) split = rn_mtl_queue4_present() && !getenv("RT_RN_ONE_QUEUE");
            if (split && stall_step >= 2) { (void)fx_output(nil); split = 0; RN_LOG("present copy: on the main queue\n"); }
            id<MTLTexture> up = split && !rn_encode_only() ? fx_output(RN_OBJ(id<MTLTexture>, s->img[idx]->tex)) : nil;
            {   CGSize want = up ? CGSizeMake(up.width, up.height) : CGSizeMake(s->w, s->h);
                if (!CGSizeEqualToSize(layer.drawableSize, want)) layer.drawableSize = want; }
            uint64_t t0_nd = rn_now();
            id<CAMetalDrawable> d = [layer nextDrawable];
            rn_wait_add(RN_WAIT_DRAWABLE, rn_now() - t0_nd);
            fg_blocked += (rn_now() - t0_nd) / 1e9;
            id<MTLTexture> src = RN_OBJ(id<MTLTexture>, s->img[idx]->tex);
            if (!d || !src) {   // nothing to present into: the frame's record buffers are zeroed all the same (rn_draw.m)
                extern void rn_ind_frame_end(void *);
                void *cb = rn_cb_new();
                id<MTLBlitCommandEncoder> b = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
                rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
                rn_ind_frame_end((__bridge void *)b);
                rn_order_guard((__bridge void *)b);
                rn_order_end((__bridge void *)b, RN_ENC_BLIT);
                [b endEncoding];
                rn_cb_commit(cb);
                continue;
            }
            // The queue has to wait for the drawable before the copy into it, and everything committed after
            // that wait (the next frame) waits with it, for as long as the display holds the drawable. The copy
            // therefore goes to a queue of its own, which waits for this frame's work (an event) and the drawable.
            // RT_RN_ONE_QUEUE=1 or the file presentq holding 0: on the main queue, as before.
            static uint32_t polls;
            if (rn_mtl_queue4_present() && ++polls % 120 == 0) {
                static char path[512];
                if (!path[0]) snprintf(path, sizeof path, "%s/Library/Caches/IndianaJonesTGC-recomp/presentq", getenv("HOME") ? getenv("HOME") : "/tmp");
                FILE *pf = fopen(path, "r"); int v;
                if (pf) { if (fscanf(pf, "%d", &v) == 1 && (v != 0) != split && stall_step < 2) { split = v != 0; RN_LOG("present copy: %s (live)\n", split ? "on its own queue" : "on the main queue"); } fclose(pf); }
            }
            // How long the picture before stays up at least: with 30 (or 40) frames a second, an even 33 ms each. One that is
            // late is followed by one on time, not by one 17 ms after it. (And frame generation without vsync, below)
            extern double ind_present_hold(void); double hold = ind_present_hold();
            bool generated = false; uint64_t copy_at = 0;
            {   // frame generation
                extern void *rn_sl_frame_gen(void *cb, void *backbuffer);
                static __weak CAMetalLayer *resident_layer0;
                if (resident_layer0 != layer) { if (@available(macOS 26.0, *)) rn_mtl_residency((__bridge void *)layer.residencySet); resident_layer0 = layer; }
                void *gc = rn_cb_new();
                id<MTLTexture> gen = up ? nil : (__bridge id<MTLTexture>)rn_sl_frame_gen(gc, (__bridge void *)src);   // (its drawable is the game's size)
                if (gen) {
                    generated = true;
                    present_generated(d, gen, gc, split);
                    if (!LAYER_VSYNC(layer)) hold = fg_frame / 2;
                    uint64_t t1 = rn_now();
                    d = [layer nextDrawable];   // (and the real frame into another)
                    fg_blocked += (rn_now() - t1) / 1e9;
                    if (d) fg_count(d, 0);
                    if (!d) {   // as above, with nothing to present into
                        extern void rn_ind_frame_end(void *);
                        void *cb = rn_cb_new();
                        id<MTLBlitCommandEncoder> b = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
                        rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
                        rn_ind_frame_end((__bridge void *)b);
                        rn_order_guard((__bridge void *)b);
                        rn_order_end((__bridge void *)b, RN_ENC_BLIT);
                        [b endEncoding];
                        rn_cb_commit(cb);
                        continue;
                    }
                } else rn_cb_drop(gc);
            }
            id<MTLFence> fx_fence = nil;
            void *cb = rn_cb_new();
            id<MTLBlitCommandEncoder> b = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(cb, RN_ENC_BLIT, nil, NULL);
            rn_order_begin((__bridge void *)b, RN_ENC_BLIT);
            NSUInteger w = MIN(src.width, d.texture.width), h = MIN(src.height, d.texture.height);
            if (!split) [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                     toTexture:d.texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            void *snap = rn_dbg_snap_target((__bridge void *)src);   // snap-now (rn_debug.m)
            if (snap) [b copyFromTexture:src toTexture:(__bridge id<MTLTexture>)snap];
            { extern void rn_dbg_stage_copy(void *); rn_dbg_stage_copy((__bridge void *)b); }   // RT_RN_STAGES (rn_debug.m)
            { extern void rn_ind_frame_end(void *); rn_ind_frame_end((__bridge void *)b); }   // indirect count draws (rn_draw.m)
            rn_order_guard((__bridge void *)b);
            bool fx_fits = up && split && d.texture.width == up.width && d.texture.height == up.height, fx_here = fx_fits && fx_inline();
            // (one pixel of it, so that this encoder has work that waits for the whole frame, and MetalFX, by the fence, for that)
            if (fx_here) [b copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(1, 1, 1)
                                  toTexture:up destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
            rn_order_end((__bridge void *)b, RN_ENC_BLIT);
            [b endEncoding];
            if (fx_here) { fx_encode(cb, src, up, (__bridge id<MTLFence>)rn_order_fence_obj()); src = up; w = up.width; h = up.height; }
            {   // the queue waits for the drawable, signals it after the copy; then it's presented
                static __weak CAMetalLayer *resident_layer;
                if (resident_layer != layer) { if (@available(macOS 26.0, *)) rn_mtl_residency((__bridge void *)layer.residencySet); resident_layer = layer; }
                id<MTL4CommandQueue> q = (__bridge id<MTL4CommandQueue>)rn_mtl_queue4();
                if (split) {
                    static id<MTLSharedEvent> done; static uint64_t at;
                    if (!done) done = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newSharedEvent];
                    rn_cb_commit(cb);
                    [q signalEvent:done value:++at];   // (the frame's image is written)
                    id<MTL4CommandQueue> qp = (__bridge id<MTL4CommandQueue>)rn_mtl_queue4_present();
                    void *pc = rn_cb_new();
                    if (fx_fits && !fx_here) {
                        fx_fence = fx_encode(pc, src, up, nil); src = up; w = up.width; h = up.height;
                    }
                    id<MTLBlitCommandEncoder> pb = (__bridge_transfer id<MTLBlitCommandEncoder>)rn_cb_encoder(pc, RN_ENC_BLIT, nil, NULL);
                    if (fx_fence) [(id<MTL4ComputeCommandEncoder>)pb waitForFence:fx_fence beforeEncoderStages:MTLStageBlit | MTLStageDispatch];
                    [pb copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
                          toTexture:d.texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                    rn_trace_end((__bridge void *)pb);
                    [pb endEncoding];
                    [qp waitForEvent:done value:at];
                    [qp waitForDrawable:d];
                    rn_cb_commit_present(pc);
                    if (!copied) copied = [RN_OBJ(id<MTLDevice>, rn_gpu.mtl) newSharedEvent];
                    [qp signalEvent:copied value:at];
                    copy_at = at;
                    copy_of[idx] = fx_here ? 0 : at;   // (MetalFX on the main queue has read the game's image already)
                    if (fx_fits) fx.used[(fx.n - 1) & 1] = at;
                    [qp signalDrawable:d];
                } else {
                    extern __thread int rn_commit_tag;
                    [q waitForDrawable:d];
                    rn_commit_tag = 1; rn_cb_commit(cb); rn_commit_tag = 0;
                    [q signalDrawable:d];
                }
                if (snap) rn_dbg_snap_written(snap);
                { extern void rn_dbg_stage_written(void); rn_dbg_stage_written(); }
                {   // (slot 7: the present call itself)
                    extern _Atomic uint64_t rn_call_ns[8], rn_call_max[8], rn_call_n[8];
                    uint64_t t0 = rn_now();
                    if (copy_at && !generated) present_in_order(d, copied, copy_at, hold);
                    else if (hold > 0) [d presentAfterMinimumDuration:hold]; else [d present];
                    uint64_t dt = rn_now() - t0;
                    rn_call_ns[7] += dt; rn_call_n[7]++;
                    uint64_t mx = rn_call_max[7]; while (dt > mx && !atomic_compare_exchange_weak(&rn_call_max[7], &mx, dt)) {}
                }
            }
        }
    }
    static _Atomic uint64_t n;
    if (++n % 600 == 1) RN_LOG("present: %llu frames\n", (unsigned long long)n);
    { extern _Atomic uint64_t rn_capture_presents; rn_capture_presents++; }   // the shader capture run (rn_shader.m)
    return VK_SUCCESS;
}
