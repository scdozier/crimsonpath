// Memory care for the Metal windows. Never resize the layer of an open window: it blanks
// that window on screen, and re-rendering a covered one costs more than it saved.
#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#import <malloc/malloc.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdint.h>

// Implemented in cp_macos.m / cp_drag.m / cp_cloud.m / cp_views.m / cp_md.m
extern void cp_macos_enqueue_external(int32_t kind);
extern int32_t cp_macos_clear_bundle_size_cache(int32_t aggressive);
extern void cp_macos_on_window_will_close(NSWindow *win);
extern void cp_drag_on_window_will_close(NSWindow *win);
extern void cp_cloud_on_memory_pressure(void);
extern int32_t cp_views_trim_cache(int32_t aggressive);
extern void cp_md_trim_caches(int32_t aggressive);

// ObjC runtime autorelease pool push/pop for Blood's main event loop.
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *pool);

#define CP_EVT_MEMORY_PRESSURE 34
#define CP_MAX_TRACKED_LAYERS 64
#define CP_MAX_BACK_SURFACES 1

@interface CpLayerSurfaceSlot : NSObject {
@public
    void *layer_key;
    __weak CAMetalLayer *layer;
    IOSurfaceRef front;
    IOSurfaceRef backs[CP_MAX_BACK_SURFACES];
    int back_count;
    size_t width;
    size_t height;
    uint64_t gen;
}
@end

@implementation CpLayerSurfaceSlot
- (void)dealloc {
    if (front != NULL) {
        CFRelease(front);
        front = NULL;
    }
    for (int i = 0; i < back_count; i++) {
        if (backs[i] != NULL) {
            CFRelease(backs[i]);
            backs[i] = NULL;
        }
    }
    back_count = 0;
}
@end

static dispatch_source_t g_mem_pressure_source = nil;
static atomic_int g_mem_pressure_level = 0;
static id<CAMetalDrawable> (*g_orig_next_drawable)(id, SEL) = NULL;
static Class g_ui_metal_view_cls = Nil;
static pthread_mutex_t g_surface_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<CpLayerSurfaceSlot *> *g_surface_slots = nil;

static void slot_clear_surfaces_locked(CpLayerSurfaceSlot *slot) {
    if (slot == nil) return;
    if (slot->front != NULL) {
        CFRelease(slot->front);
        slot->front = NULL;
    }
    for (int i = 0; i < slot->back_count; i++) {
        if (slot->backs[i] != NULL) {
            CFRelease(slot->backs[i]);
            slot->backs[i] = NULL;
        }
    }
    slot->back_count = 0;
    slot->width = 0;
    slot->height = 0;
}

static void sweep_dead_slots_locked(void) {
    if (g_surface_slots == nil) return;
    for (NSInteger i = (NSInteger)[g_surface_slots count] - 1; i >= 0; i--) {
        CpLayerSurfaceSlot *slot = g_surface_slots[(NSUInteger)i];
        if (slot->layer == nil) {
            slot->gen++;
            slot_clear_surfaces_locked(slot);
            [g_surface_slots removeObjectAtIndex:(NSUInteger)i];
        }
    }
}

static CpLayerSurfaceSlot *slot_find_or_alloc_locked(CAMetalLayer *ml, void *layer_key, BOOL create) {
    if (g_surface_slots == nil) {
        if (!create) return nil;
        g_surface_slots = [[NSMutableArray alloc] initWithCapacity:8u];
    }
    sweep_dead_slots_locked();
    for (CpLayerSurfaceSlot *slot in g_surface_slots) {
        if (slot->layer_key == layer_key && (ml == nil || slot->layer == ml)) {
            return slot;
        }
    }
    if (!create || ml == nil || [g_surface_slots count] >= CP_MAX_TRACKED_LAYERS) {
        return nil;
    }
    CpLayerSurfaceSlot *slot = [[CpLayerSurfaceSlot alloc] init];
    slot->layer_key = layer_key;
    slot->layer = ml;
    [g_surface_slots addObject:slot];
    return slot;
}

static void release_tracked_surfaces_for_layer(CAMetalLayer *ml) {
    if (ml == nil) return;
    void *key = (__bridge void *)ml;
    pthread_mutex_lock(&g_surface_lock);
    CpLayerSurfaceSlot *slot = slot_find_or_alloc_locked(ml, key, NO);
    if (slot != nil) {
        slot->gen++;
        slot_clear_surfaces_locked(slot);
        [g_surface_slots removeObjectIdenticalTo:slot];
    }
    pthread_mutex_unlock(&g_surface_lock);
}

static void purge_idle_back_surfaces(void *layer_key, uint64_t expected_gen, BOOL allow_retry) {
    IOSurfaceRef to_purge[CP_MAX_BACK_SURFACES];
    int purge_n = 0;

    pthread_mutex_lock(&g_surface_lock);
    CpLayerSurfaceSlot *slot = slot_find_or_alloc_locked(nil, layer_key, NO);
    if (slot != nil && slot->gen == expected_gen) {
        for (int i = 0; i < slot->back_count; i++) {
            IOSurfaceRef b = slot->backs[i];
            if (b != NULL && b != slot->front) {
                CFRetain(b);
                to_purge[purge_n++] = b;
            }
        }
    }
    pthread_mutex_unlock(&g_surface_lock);

    BOOL any_busy = NO;
    for (int i = 0; i < purge_n; i++) {
        IOSurfaceRef b = to_purge[i];
        if (!IOSurfaceIsInUse(b)) {
            uint32_t old_state = 0;
            (void)IOSurfaceSetPurgeable(b, kIOSurfacePurgeableVolatile, &old_state);
        } else {
            any_busy = YES;
        }
        CFRelease(b);
    }

    // One-shot retry (never a repeating timer) if the back surface was still finishing GPU presentation.
    if (any_busy && allow_retry) {
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
            dispatch_get_main_queue(),
            ^{
                purge_idle_back_surfaces(layer_key, expected_gen, NO);
            }
        );
    }
}

static void purge_all_idle_back_surfaces(void) {
    IOSurfaceRef to_purge[CP_MAX_TRACKED_LAYERS * CP_MAX_BACK_SURFACES];
    int purge_n = 0;

    pthread_mutex_lock(&g_surface_lock);
    sweep_dead_slots_locked();
    for (CpLayerSurfaceSlot *slot in g_surface_slots) {
        for (int i = 0; i < slot->back_count && purge_n < CP_MAX_TRACKED_LAYERS * CP_MAX_BACK_SURFACES; i++) {
            IOSurfaceRef b = slot->backs[i];
            if (b != NULL && b != slot->front) {
                CFRetain(b);
                to_purge[purge_n++] = b;
            }
        }
    }
    pthread_mutex_unlock(&g_surface_lock);

    for (int i = 0; i < purge_n; i++) {
        IOSurfaceRef b = to_purge[i];
        if (!IOSurfaceIsInUse(b)) {
            uint32_t old_state = 0;
            (void)IOSurfaceSetPurgeable(b, kIOSurfacePurgeableVolatile, &old_state);
        }
        CFRelease(b);
    }
}

// Two frame buffers per window instead of three; only touch UiMetalView's own layers so
// QuickLook/WebKit/PDFKit CAMetalLayers are never mutated or stalled. Restore non-volatile
// before returning any drawable and schedule a one-shot idle purge of the hidden back buffer only.
static id<CAMetalDrawable> cp_swizzled_next_drawable(CAMetalLayer *self, SEL _cmd) {
    if (g_ui_metal_view_cls == Nil) {
        g_ui_metal_view_cls = NSClassFromString(@"UiMetalView");
    }
    BOOL isUiMetal = (g_ui_metal_view_cls != Nil && [self.delegate isKindOfClass:g_ui_metal_view_cls]);
    if (isUiMetal && self.maximumDrawableCount > 2) {
        self.maximumDrawableCount = 2;
    }
    id<CAMetalDrawable> drawable = g_orig_next_drawable(self, _cmd);
    if (drawable == nil || !isUiMetal) {
        return drawable;
    }

    IOSurfaceRef surf = drawable.texture.iosurface;
    if (surf != NULL) {
        // Always restore non-volatile BEFORE Metal renders into this drawable.
        uint32_t old_state = 0;
        (void)IOSurfaceSetPurgeable(surf, kIOSurfacePurgeableNonVolatile, &old_state);

        size_t w = IOSurfaceGetWidth(surf);
        size_t h = IOSurfaceGetHeight(surf);
        void *layer_key = (__bridge void *)self;
        uint64_t scheduled_gen = 0;

        pthread_mutex_lock(&g_surface_lock);
        CpLayerSurfaceSlot *slot = slot_find_or_alloc_locked(self, layer_key, YES);
        if (slot != nil) {
            if (slot->width != 0 && (slot->width != w || slot->height != h)) {
                slot_clear_surfaces_locked(slot);
            }
            slot->width = w;
            slot->height = h;

            // Remove `surf` from backs if it is being promoted to front.
            for (int i = 0; i < slot->back_count; i++) {
                if (slot->backs[i] == surf) {
                    CFRelease(slot->backs[i]);
                    for (int j = i; j + 1 < slot->back_count; j++) {
                        slot->backs[j] = slot->backs[j + 1];
                    }
                    slot->backs[slot->back_count - 1] = NULL;
                    slot->back_count--;
                    break;
                }
            }

            // Demote previous front into backs (capped at CP_MAX_BACK_SURFACES = 1).
            if (slot->front != NULL && slot->front != surf) {
                BOOL exists = NO;
                for (int i = 0; i < slot->back_count; i++) {
                    if (slot->backs[i] == slot->front) {
                        exists = YES;
                        break;
                    }
                }
                if (!exists) {
                    if (slot->back_count >= CP_MAX_BACK_SURFACES) {
                        CFRelease(slot->backs[0]);
                        for (int j = 0; j + 1 < CP_MAX_BACK_SURFACES; j++) {
                            slot->backs[j] = slot->backs[j + 1];
                        }
                        slot->back_count = CP_MAX_BACK_SURFACES - 1;
                    }
                    slot->backs[slot->back_count++] = slot->front;
                    slot->front = NULL;
                } else {
                    CFRelease(slot->front);
                    slot->front = NULL;
                }
            }

            if (slot->front != surf) {
                if (slot->front != NULL) {
                    CFRelease(slot->front);
                }
                CFRetain(surf);
                slot->front = surf;
            }

            scheduled_gen = ++slot->gen;
        }
        pthread_mutex_unlock(&g_surface_lock);

        if (scheduled_gen != 0) {
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                dispatch_get_main_queue(),
                ^{
                    purge_idle_back_surfaces(layer_key, scheduled_gen, YES);
                }
            );
        }
    }
    return drawable;
}

static NSView *find_metal_view(NSView *view) {
    if (view == nil) return nil;
    CALayer *layer = [view layer];
    if (layer != nil && [layer isKindOfClass:[CAMetalLayer class]]) {
        return view;
    }
    for (NSView *sub in [view subviews]) {
        NSView *found = find_metal_view(sub);
        if (found != nil) return found;
    }
    return nil;
}

// Presenting two 1x1 frames makes the layer give up its full-size buffers; only resizing it does not.
static void flush_metal_layer_to_1x1(CAMetalLayer *ml) {
    if (ml == nil || g_orig_next_drawable == NULL) return;
    id<MTLDevice> dev = ml.device;
    if (dev == nil) return;
    @autoreleasepool {
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (q == nil) return;
        ml.drawableSize = CGSizeMake(1.0, 1.0);
        for (int pass = 0; pass < 2; pass++) {
            @autoreleasepool {
                id<CAMetalDrawable> d = g_orig_next_drawable(ml, @selector(nextDrawable));
                if (d == nil) break;
                id<MTLCommandBuffer> cb = [q commandBuffer];
                if (cb == nil) break;
                MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
                rpd.colorAttachments[0].texture = d.texture;
                rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
                rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
                rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rpd];
                [enc endEncoding];
                [cb presentDrawable:d];
                [cb commit];
                [cb waitUntilCompleted];
            }
        }
    }
}

// AppKit keeps a closed window's layers alive; without this each closed window leaked its buffers.
// The window is already leaving the screen, so this is the one place a layer may be emptied.
static void release_metal_layers_in_view(NSView *view) {
    if (view == nil) return;
    CALayer *layer = [view layer];
    if (layer != nil && [layer isKindOfClass:[CAMetalLayer class]]) {
        CAMetalLayer *ml = (CAMetalLayer *)layer;
        release_tracked_surfaces_for_layer(ml);
        flush_metal_layer_to_1x1(ml);
        ml.contents = nil;
    }
    for (NSView *sub in [view subviews]) {
        release_metal_layers_in_view(sub);
    }
}

static void teardown_closed_window_views(NSWindow *win) {
    if (win == nil) return;
    NSView *root = [win contentView];
    if (root != nil) {
        if (root.nextResponder != nil &&
            [NSStringFromClass([root.nextResponder class]) isEqualToString:@"CpImportResponder"]) {
            root.nextResponder = win;
        }
        NSArray<NSView *> *subs = [[root subviews] copy];
        for (NSView *sub in subs) {
            [sub unregisterDraggedTypes];
            for (NSTrackingArea *ta in [[sub trackingAreas] copy]) {
                [sub removeTrackingArea:ta];
            }
            [sub removeFromSuperview];
        }
    }
    [win unregisterDraggedTypes];
    win.toolbar = nil;
}

int32_t cp_macos_window_cg_id_for_handle(uint64_t shell_handle) {
    @autoreleasepool {
        if (shell_handle == 0 || NSApp == nil) return 0;
        for (NSWindow *win in [NSApp windows]) {
            NSView *mv = find_metal_view([win contentView]);
            if (mv != nil) {
                SEL sel = NSSelectorFromString(@"shellHandle");
                if ([mv respondsToSelector:sel]) {
                    id val = [mv valueForKey:@"shellHandle"];
                    if (val != nil && [val unsignedLongLongValue] == shell_handle) {
                        // Prevent orderOut+close from leaving stuck _NSWindowTransformAnimation threads
                        // retaining NSCGSWindow, CAContext, CADisplayLink, and CABackingStore.
                        win.animationBehavior = NSWindowAnimationBehaviorNone;
                        return (int32_t)win.windowNumber;
                    }
                }
            }
        }
        return 0;
    }
}

int32_t cp_macos_memory_init(void) {
    @autoreleasepool {
        if (g_orig_next_drawable == NULL) {
            Method m = class_getInstanceMethod([CAMetalLayer class], @selector(nextDrawable));
            if (m != NULL) {
                g_orig_next_drawable = (id<CAMetalDrawable> (*)(id, SEL))method_getImplementation(m);
                method_setImplementation(m, (IMP)cp_swizzled_next_drawable);
            }
        }

        static BOOL observing = NO;
        if (!observing) {
            observing = YES;
            [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillCloseNotification
                                                              object:nil
                                                               queue:[NSOperationQueue mainQueue]
                                                          usingBlock:^(NSNotification *note) {
                NSWindow *win = [note object];
                // Only the app's own windows: other Metal panels (Quick Look) are reused after closing.
                if (![win isKindOfClass:[NSWindow class]]) return;
                NSView *mv = find_metal_view([win contentView]);
                if (![mv respondsToSelector:NSSelectorFromString(@"shellHandle")]) return;
                cp_macos_on_window_will_close(win);
                cp_drag_on_window_will_close(win);
                release_metal_layers_in_view([win contentView]);
                teardown_closed_window_views(win);
                // Reclaim freed malloc pages after detach_appkit + main-loop autorelease pop complete.
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(),
                    ^{
                        malloc_zone_pressure_relief(NULL, 0);
                    }
                );
            }];
        }

        if (g_mem_pressure_source != nil) {
            return 1;
        }
        dispatch_source_t src = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_MEMORYPRESSURE,
            0,
            DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0)
        );
        if (src == nil) {
            return 0;
        }
        dispatch_source_set_event_handler(src, ^{
            unsigned long mask = dispatch_source_get_data(src);
            int level = (mask & DISPATCH_MEMORYPRESSURE_CRITICAL) ? 2 : 1;
            int prev = atomic_load(&g_mem_pressure_level);
            while (level > prev && !atomic_compare_exchange_weak(&g_mem_pressure_level, &prev, level)) {
            }
            int32_t aggressive = (level >= 2) ? 1 : 0;
            cp_macos_clear_bundle_size_cache(aggressive);
            cp_views_trim_cache(aggressive);
            cp_cloud_on_memory_pressure();
            dispatch_async(dispatch_get_main_queue(), ^{
                cp_md_trim_caches(aggressive);
                purge_all_idle_back_surfaces();
            });
            malloc_zone_pressure_relief(NULL, 0);
            cp_macos_enqueue_external(CP_EVT_MEMORY_PRESSURE);
        });
        g_mem_pressure_source = src;
        dispatch_resume(src);
        return 1;
    }
}

int32_t cp_macos_memory_pressure_take(void) {
    return (int32_t)atomic_exchange(&g_mem_pressure_level, 0);
}

int32_t cp_macos_malloc_trim(void) {
    malloc_zone_pressure_relief(NULL, 0);
    return 1;
}

int32_t cp_macos_trim_native_caches(int32_t aggressive) {
    @autoreleasepool {
        int32_t cleared = cp_macos_clear_bundle_size_cache(aggressive);
        cleared += cp_views_trim_cache(aggressive);
        cp_md_trim_caches(aggressive);
        purge_all_idle_back_surfaces();
        if (aggressive) {
            [[NSURLCache sharedURLCache] removeAllCachedResponses];
        }
        malloc_zone_pressure_relief(NULL, 0);
        return cleared;
    }
}

uint64_t cp_macos_autorelease_push(void) {
    return (uint64_t)(uintptr_t)objc_autoreleasePoolPush();
}

int32_t cp_macos_autorelease_pop(uint64_t token) {
    if (token != 0uLL) {
        objc_autoreleasePoolPop((void *)(uintptr_t)token);
        return 1;
    }
    return 0;
}

