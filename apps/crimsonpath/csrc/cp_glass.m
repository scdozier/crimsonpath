#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum {
    CP_GLASS_EVT_NONE                  = 0,
    CP_GLASS_EVT_APPEARANCE_CHANGED    = 1,
    CP_GLASS_EVT_WINDOW_ACTIVE         = 2,
    CP_GLASS_EVT_TOGGLE_SIDEBAR        = 10,
    CP_GLASS_EVT_NAV_BACK              = 11,
    CP_GLASS_EVT_NAV_FWD               = 12,
    CP_GLASS_EVT_SET_VIEW_MODE         = 13,
    CP_GLASS_EVT_TOGGLE_SORT_ASC       = 14,
    CP_GLASS_EVT_SET_SORT_KEY          = 15,
    CP_GLASS_EVT_TOGGLE_LAYOUT_POPOVER = 16,
    CP_GLASS_EVT_TIDY_DOWNLOADS        = 17,
    CP_GLASS_EVT_FILTER_TEXT           = 18,
    CP_GLASS_EVT_GLOBAL_SEARCH         = 19,
    CP_GLASS_EVT_TOGGLE_TAG            = 20,
    CP_GLASS_EVT_NEW_FOLDER            = 21,
    CP_GLASS_EVT_NEW_WORKSPACE         = 22,
    CP_GLASS_EVT_TOGGLE_INSPECTOR      = 23,
    CP_GLASS_EVT_TOGGLE_HIDDEN         = 25,
    CP_GLASS_EVT_TOGGLE_THEME          = 26,
    CP_GLASS_EVT_OPEN_SETTINGS         = 27,
    CP_GLASS_EVT_OPEN_TERMINAL         = 28,
    CP_GLASS_EVT_OPEN_EDITOR           = 29,
    CP_GLASS_EVT_SEARCH_SUBMIT         = 30,
    CP_GLASS_EVT_SEARCH_CLEAR          = 31,
    CP_GLASS_EVT_OPEN_TAGS_POPOVER     = 32,
    CP_GLASS_EVT_TOGGLE_DL_SPACE       = 33,
};

typedef struct {
    int32_t kind;
    int32_t arg1;
    int32_t arg2;
    int32_t cg_wid;
} CpGlassEvent;

#define CP_GLASS_QUEUE_CAP 64

static pthread_mutex_t   g_glass_lock = PTHREAD_MUTEX_INITIALIZER;
static CpGlassEvent  g_glass_queue[CP_GLASS_QUEUE_CAP];
static int               g_glass_head = 0;
static int               g_glass_tail = 0;
static int               g_glass_pipe[2] = { -1, -1 };
static BOOL              g_glass_inited = NO;
static NSString         *g_latest_filter_text = nil;
static NSString         *g_latest_tag_name = nil;
static id                g_glass_mouse_monitor = nil;
static id                g_glass_appearance_observer = nil;
static BOOL              g_glass_kvo_attached = NO;
static int32_t           g_glass_appearance_mode = 0; // 0=System, 1=Light, 2=Dark
static NSMapTable<NSWindow *, id> *g_window_toolbars = nil;

static void glass_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static NSString *glass_str_from_bytes(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static void glass_enqueue_event(int32_t kind, int32_t arg1, int32_t arg2, int32_t cg_wid) {
    pthread_mutex_lock(&g_glass_lock);
    int next_tail = (g_glass_tail + 1) % CP_GLASS_QUEUE_CAP;
    if (next_tail != g_glass_head) {
        g_glass_queue[g_glass_tail].kind   = kind;
        g_glass_queue[g_glass_tail].arg1   = arg1;
        g_glass_queue[g_glass_tail].arg2   = arg2;
        g_glass_queue[g_glass_tail].cg_wid = cg_wid;
        g_glass_tail = next_tail;
    }
    int wfd = g_glass_pipe[1];
    pthread_mutex_unlock(&g_glass_lock);
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ig = write(wfd, &b, 1);
        (void)_ig;
    }
}

static NSView *glass_find_metal_view(NSView *root) {
    if (root == nil) return nil;
    if ([NSStringFromClass([root class]) isEqualToString:@"UiMetalView"]) return root;
    for (NSView *sub in root.subviews) {
        NSView *found = glass_find_metal_view(sub);
        if (found != nil) return found;
    }
    return nil;
}

static NSVisualEffectView *glass_find_sidebar_vev(NSView *root) {
    if (root == nil) return nil;
    NSView *metal = glass_find_metal_view(root);
    for (NSView *sub in root.subviews) {
        if (sub == metal) break;
        if ([sub isKindOfClass:[NSVisualEffectView class]]) {
            return (NSVisualEffectView *)sub;
        }
    }
    return nil;
}

static NSView *glass_find_content_bg(NSView *root) {
    if (root == nil) return nil;
    NSView *metal = glass_find_metal_view(root);
    NSVisualEffectView *vev = glass_find_sidebar_vev(root);
    for (NSView *sub in root.subviews) {
        if (sub == metal) break;
        if (sub != vev && ![sub isKindOfClass:[NSVisualEffectView class]] && sub.wantsLayer) {
            return sub;
        }
    }
    return nil;
}

static NSWindow *glass_find_window(int32_t cg_wid) {
    if (NSApp == nil) return nil;
    if (cg_wid > 0) {
        for (NSWindow *w in NSApp.windows) {
            if ((int32_t)w.windowNumber == cg_wid) return w;
        }
    }
    for (NSWindow *w in NSApp.windows) {
        if (glass_find_metal_view(w.contentView) != nil) return w;
    }
    return nil;
}

static BOOL glass_reduce_transparency(void) {
    return [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceTransparency];
}

static BOOL glass_increase_contrast(void) {
    return [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldIncreaseContrast];
}

static NSAppearance *glass_appearance_for(BOOL dark) {
    BOOL hc = glass_increase_contrast();
    NSAppearanceName name = dark
        ? (hc ? NSAppearanceNameAccessibilityHighContrastDarkAqua : NSAppearanceNameDarkAqua)
        : (hc ? NSAppearanceNameAccessibilityHighContrastAqua : NSAppearanceNameAqua);
    NSAppearance *ap = [NSAppearance appearanceNamed:name];
    if (ap == nil) {
        ap = [NSAppearance appearanceNamed:(dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua)];
    }
    return ap;
}

// ---------- Dynamic Semantic Color Palette ----------

static void glass_resolve_opaque(
    NSColor *col,
    CGFloat bg_r,
    CGFloat bg_g,
    CGFloat bg_b,
    uint32_t *out_rgb,
    float *out_alpha
) {
    NSColor *srgb = [col colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    if (srgb == nil) {
        *out_rgb = 0x808080u;
        *out_alpha = 1.0f;
        return;
    }
    CGFloat r = 0.0, g = 0.0, b = 0.0, a = 1.0;
    [srgb getRed:&r green:&g blue:&b alpha:&a];
    if (a < 0.999) {
        r = r * a + bg_r * (1.0 - a);
        g = g * a + bg_g * (1.0 - a);
        b = b * a + bg_b * (1.0 - a);
    }
    uint32_t ri = (uint32_t)fmin(255.0, fmax(0.0, round(r * 255.0)));
    uint32_t gi = (uint32_t)fmin(255.0, fmax(0.0, round(g * 255.0)));
    uint32_t bi = (uint32_t)fmin(255.0, fmax(0.0, round(b * 255.0)));
    *out_rgb = (ri << 16) | (gi << 8) | bi;
    *out_alpha = 1.0f;
}

static void glass_resolve_raw(NSColor *col, uint32_t *out_rgb, float *out_alpha) {
    NSColor *srgb = [col colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    if (srgb == nil) {
        *out_rgb = 0x808080u;
        *out_alpha = 1.0f;
        return;
    }
    CGFloat r = 0.0, g = 0.0, b = 0.0, a = 1.0;
    [srgb getRed:&r green:&g blue:&b alpha:&a];
    uint32_t ri = (uint32_t)fmin(255.0, fmax(0.0, round(r * 255.0)));
    uint32_t gi = (uint32_t)fmin(255.0, fmax(0.0, round(g * 255.0)));
    uint32_t bi = (uint32_t)fmin(255.0, fmax(0.0, round(b * 255.0)));
    *out_rgb = (ri << 16) | (gi << 8) | bi;
    *out_alpha = (float)a;
}

int32_t cp_glass_palette(
    int32_t   dark,
    uint32_t *out_rgb,
    size_t    out_rgb_len,
    float    *out_alpha,
    size_t    out_alpha_len,
    int32_t  *out_flags
) {
    if (out_rgb == NULL || out_alpha == NULL || out_rgb_len < 22u || out_alpha_len < 22u) {
        return 0;
    }
    @autoreleasepool {
        BOOL isDark = (dark != 0);
        BOOL rt = glass_reduce_transparency();
        BOOL hc = glass_increase_contrast();
        if (out_flags != NULL) {
            *out_flags = (rt ? 1 : 0) | (hc ? 2 : 0);
        }
        NSAppearance *app = glass_appearance_for(isDark);
        if (app == nil) return 0;

        [app performAsCurrentDrawingAppearance:^{
            NSColor *txtBg = [[NSColor textBackgroundColor] colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
            CGFloat br = isDark ? 0.118 : 1.0;
            CGFloat bg = isDark ? 0.118 : 1.0;
            CGFloat bb = isDark ? 0.118 : 1.0;
            if (txtBg != nil) {
                CGFloat a = 1.0;
                [txtBg getRed:&br green:&bg blue:&bb alpha:&a];
            }
            glass_resolve_opaque([NSColor controlAccentColor], br, bg, bb, &out_rgb[0], &out_alpha[0]);
            glass_resolve_opaque([NSColor labelColor], br, bg, bb, &out_rgb[1], &out_alpha[1]);
            glass_resolve_opaque([NSColor secondaryLabelColor], br, bg, bb, &out_rgb[2], &out_alpha[2]);
            glass_resolve_opaque([NSColor tertiaryLabelColor], br, bg, bb, &out_rgb[3], &out_alpha[3]);
            glass_resolve_opaque([NSColor windowBackgroundColor], br, bg, bb, &out_rgb[4], &out_alpha[4]);
            glass_resolve_opaque([NSColor controlBackgroundColor], br, bg, bb, &out_rgb[5], &out_alpha[5]);
            glass_resolve_opaque([NSColor underPageBackgroundColor], br, bg, bb, &out_rgb[6], &out_alpha[6]);
            glass_resolve_opaque([NSColor separatorColor], br, bg, bb, &out_rgb[7], &out_alpha[7]);
            glass_resolve_opaque([NSColor unemphasizedSelectedContentBackgroundColor], br, bg, bb, &out_rgb[8], &out_alpha[8]);
            glass_resolve_opaque([NSColor systemBlueColor], br, bg, bb, &out_rgb[9], &out_alpha[9]);
            glass_resolve_opaque([NSColor systemGreenColor], br, bg, bb, &out_rgb[10], &out_alpha[10]);
            glass_resolve_opaque([NSColor systemOrangeColor], br, bg, bb, &out_rgb[11], &out_alpha[11]);
            glass_resolve_opaque([NSColor systemRedColor], br, bg, bb, &out_rgb[12], &out_alpha[12]);
            glass_resolve_opaque([NSColor systemIndigoColor], br, bg, bb, &out_rgb[13], &out_alpha[13]);
            glass_resolve_opaque([NSColor systemPurpleColor], br, bg, bb, &out_rgb[14], &out_alpha[14]);
            glass_resolve_raw([NSColor controlColor], &out_rgb[15], &out_alpha[15]);
            glass_resolve_opaque([NSColor textBackgroundColor], br, bg, bb, &out_rgb[16], &out_alpha[16]);
            glass_resolve_opaque([NSColor selectedContentBackgroundColor], br, bg, bb, &out_rgb[17], &out_alpha[17]);
            glass_resolve_opaque([NSColor selectedMenuItemTextColor], br, bg, bb, &out_rgb[18], &out_alpha[18]);
            NSArray<NSColor *> *alts = [NSColor alternatingContentBackgroundColors];
            NSColor *alt0 = (alts.count > 0) ? alts[0] : [NSColor textBackgroundColor];
            NSColor *alt1 = (alts.count > 1) ? alts[1] : [NSColor controlBackgroundColor];
            glass_resolve_opaque(alt0, br, bg, bb, &out_rgb[19], &out_alpha[19]);
            glass_resolve_opaque(alt1, br, bg, bb, &out_rgb[20], &out_alpha[20]);
            glass_resolve_opaque([NSColor quaternaryLabelColor], br, bg, bb, &out_rgb[21], &out_alpha[21]);
        }];
        return 22;
    }
}

// ---------- Appearance / Accessibility / Active-State Observer ----------

@interface CpGlassObserver : NSObject
@end

@implementation CpGlassObserver
- (void)start {
    [[NSDistributedNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onSystemAppearanceChanged:)
               name:@"AppleColorPreferencesChangedNotification"
             object:nil];
    [[NSDistributedNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onSystemAppearanceChanged:)
               name:@"AppleInterfaceThemeChangedNotification"
             object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserver:self
           selector:@selector(onSystemAppearanceChanged:)
               name:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onWindowActiveChanged:)
               name:NSWindowDidBecomeKeyNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onWindowActiveChanged:)
               name:NSWindowDidResignKeyNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onWindowWillClose:)
               name:NSWindowWillCloseNotification
             object:nil];
    if (NSApp != nil && !g_glass_kvo_attached) {
        g_glass_kvo_attached = YES;
        [NSApp addObserver:self
                forKeyPath:@"effectiveAppearance"
                   options:NSKeyValueObservingOptionNew
                   context:NULL];
    }
}

- (void)onWindowWillClose:(NSNotification *)n {
    NSWindow *w = (NSWindow *)n.object;
    if (![w isKindOfClass:[NSWindow class]] || g_window_toolbars == nil) return;
    id tb = [g_window_toolbars objectForKey:w];
    if (tb != nil) {
        [g_window_toolbars removeObjectForKey:w];
        if ([tb respondsToSelector:@selector(teardownForWindowClose)]) {
            [tb performSelector:@selector(teardownForWindowClose)];
        }
    }
}

- (void)ensureAppKvo {
    if (NSApp != nil && !g_glass_kvo_attached) {
        g_glass_kvo_attached = YES;
        [NSApp addObserver:self
                forKeyPath:@"effectiveAppearance"
                   options:NSKeyValueObservingOptionNew
                   context:NULL];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    (void)object; (void)change; (void)context;
    if ([keyPath isEqualToString:@"effectiveAppearance"]) {
        [self onSystemAppearanceChanged:nil];
    }
}

- (void)onSystemAppearanceChanged:(NSNotification *)n {
    (void)n;
    glass_enqueue_event(CP_GLASS_EVT_APPEARANCE_CHANGED, 0, 0, 0);
}

- (void)onWindowActiveChanged:(NSNotification *)n {
    NSWindow *w = (NSWindow *)n.object;
    if (![w isKindOfClass:[NSWindow class]]) return;
    NSView *mv = glass_find_metal_view(w.contentView);
    if (mv == nil) return;
    BOOL active = [n.name isEqualToString:NSWindowDidBecomeKeyNotification];
    if (!active && [mv respondsToSelector:@selector(mouseExited:)]) {
        NSEvent *exitEv = [NSEvent enterExitEventWithType:NSEventTypeMouseExited
                                                 location:NSMakePoint(-1.0, -1.0)
                                            modifierFlags:0
                                                timestamp:NSProcessInfo.processInfo.systemUptime
                                             windowNumber:w.windowNumber
                                                  context:nil
                                              eventNumber:0
                                           trackingNumber:0
                                                 userData:NULL];
        if (exitEv != nil) {
            [mv mouseExited:exitEv];
        }
    }
    int32_t wid = (int32_t)w.windowNumber;
    if (g_window_toolbars != nil) {
        id tb = [g_window_toolbars objectForKey:w];
        if (tb != nil && [tb respondsToSelector:@selector(applyWindowActiveNumber:)]) {
            [tb performSelector:@selector(applyWindowActiveNumber:) withObject:@(active)];
        }
    }
    glass_enqueue_event(CP_GLASS_EVT_WINDOW_ACTIVE, active ? 1 : 0, 0, wid);
}

- (void)onMenuCustomizeToolbar:(id)sender {
    (void)sender;
    NSWindow *kw = [NSApp keyWindow];
    if (kw != nil && g_window_toolbars != nil) {
        id tb = [g_window_toolbars objectForKey:kw];
        if (tb != nil && [tb respondsToSelector:@selector(showCustomizePopover)]) {
            [tb performSelector:@selector(showCustomizePopover)];
        }
    }
}
@end

// ---------- Native Toolbar Pill Helper (NSGlassEffectView on macOS 26+) ----------

static const CGFloat kToolbarCapsuleHeight = 36.0;
static const CGFloat kToolbarCapsuleRadius = kToolbarCapsuleHeight / 2.0;
static const CGFloat kToolbarHeight = 52.0;

#if defined(__MAC_26_0) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
static const NSControlSize kCpControlSizeExtraLarge = NSControlSizeExtraLarge;
static const NSBezelStyle kCpBezelStyleGlass = NSBezelStyleGlass;
static const NSInteger kCpGlassStyleRegular = NSGlassEffectViewStyleRegular;
static const NSInteger kCpBorderShapeCapsule = NSControlBorderShapeCapsule;
#else
static const NSControlSize kCpControlSizeExtraLarge = (NSControlSize)4;
static const NSBezelStyle kCpBezelStyleGlass = (NSBezelStyle)16;
static const NSInteger kCpGlassStyleRegular = 0;
static const NSInteger kCpBorderShapeCapsule = 1;
#endif

static Class glass_effect_view_class(void) {
    return NSClassFromString(@"NSGlassEffectView");
}

static Class glass_effect_container_class(void) {
    return NSClassFromString(@"NSGlassEffectContainerView");
}

static inline void glass_set_style(id v, NSInteger style) {
    SEL sel = @selector(setStyle:);
    if ([v respondsToSelector:sel]) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(v, sel, style);
    }
}

static inline void glass_set_corner_radius(id v, CGFloat radius) {
    SEL sel = @selector(setCornerRadius:);
    if ([v respondsToSelector:sel]) {
        ((void (*)(id, SEL, CGFloat))objc_msgSend)(v, sel, radius);
    }
}

static inline void glass_set_tint_color(id v, NSColor *tint) {
    SEL sel = @selector(setTintColor:);
    if ([v respondsToSelector:sel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(v, sel, tint);
    }
}

static inline void glass_set_content_view(id v, NSView *inner) {
    SEL sel = @selector(setContentView:);
    if ([v respondsToSelector:sel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(v, sel, inner);
    }
}

static inline void glass_set_border_shape_capsule(NSControl *ctrl) {
    SEL sel = @selector(setBorderShape:);
    if ([ctrl respondsToSelector:sel]) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(ctrl, sel, kCpBorderShapeCapsule);
    }
}

static NSView *make_native_glass_capsule(void) {
    if (@available(macOS 26.0, *)) {
        Class cls = glass_effect_view_class();
        if (cls != Nil) {
            NSView *glass = [[cls alloc] initWithFrame:NSZeroRect];
            glass_set_style(glass, kCpGlassStyleRegular);
            glass_set_corner_radius(glass, kToolbarCapsuleRadius);
            return glass;
        }
    }
    NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
    vev.material = NSVisualEffectMaterialHeaderView;
    vev.blendingMode = NSVisualEffectBlendingModeWithinWindow;
    vev.state = NSVisualEffectStateFollowsWindowActiveState;
    vev.wantsLayer = YES;
    vev.layer.cornerRadius = kToolbarCapsuleRadius;
    vev.layer.cornerCurve = kCACornerCurveContinuous;
    vev.layer.masksToBounds = YES;
    return vev;
}

static NSView *make_native_glass_container(void) {
    if (@available(macOS 26.0, *)) {
        Class cls = glass_effect_container_class();
        if (cls != Nil) {
            // The default spacing batches the effects without merging adjacent groups.
            return [[cls alloc] initWithFrame:NSZeroRect];
        }
    }
    return [[NSView alloc] initWithFrame:NSZeroRect];
}

static void style_toolbar_glass(NSView *capsule, BOOL dark, BOOL active, BOOL rt, BOOL hc) {
    NSColor *tint = dark
        ? [NSColor.labelColor colorWithAlphaComponent:active ? 0.085 : 0.055]
        : [NSColor.textBackgroundColor colorWithAlphaComponent:active ? 0.25 : 0.16];
    if (@available(macOS 26.0, *)) {
        Class cls = glass_effect_view_class();
        if (cls != Nil && [capsule isKindOfClass:cls]) {
            glass_set_tint_color(capsule, tint);
            return;
        }
    }
    capsule.layer.backgroundColor = rt ? NSColor.controlBackgroundColor.CGColor : tint.CGColor;
    capsule.layer.borderWidth = rt || hc ? 1.0 : 0.0;
    capsule.layer.borderColor = NSColor.separatorColor.CGColor;
}

static NSColor *toolbar_selection_color(BOOL dark, BOOL active) {
    return dark ? [NSColor colorWithWhite:1.0 alpha:active ? 0.12 : 0.08]
                : [NSColor colorWithWhite:0.0 alpha:active ? 0.08 : 0.055];
}

static const NSInteger kViewModeSegmentCount = 4;
static const CGFloat kViewModePillInset      = 3.0;
static const CGFloat kViewModeSegmentWidth   = 44.0;
static const CGFloat kViewModeCapsuleWidth   = kViewModePillInset * 2.0 + kViewModeSegmentWidth * 4.0; // 182.0
static const CGFloat kViewModeCompactWidth   = kViewModePillInset * 2.0 + 38.0 * 4.0;                  // 158.0
static const CGFloat kViewModeIconPointSize  = 16.0;

static NSImageSymbolConfiguration *view_mode_symbol_config(void) {
    return [NSImageSymbolConfiguration configurationWithPointSize:kViewModeIconPointSize
                                                           weight:NSFontWeightRegular];
}

static NSColor *view_mode_pill_color(BOOL dark, BOOL active, BOOL rt, BOOL hc) {
    CGFloat alpha;
    if (dark) {
        if (hc)      alpha = active ? 0.26 : 0.16;
        else if (rt) alpha = active ? 0.20 : 0.12;
        else         alpha = active ? 0.16 : 0.095;
        return [NSColor colorWithWhite:1.0 alpha:alpha];
    }
    if (hc)      alpha = active ? 0.18 : 0.11;
    else if (rt) alpha = active ? 0.13 : 0.08;
    else         alpha = active ? 0.095 : 0.06;
    return [NSColor colorWithWhite:0.0 alpha:alpha];
}

static NSRect toolbar_group_frame(CGFloat width) {
    return NSMakeRect(0, 0, width, kToolbarCapsuleHeight);
}

static NSRect toolbar_item_frame(CGFloat x, CGFloat width) {
    return NSMakeRect(x, 2.0, width, kToolbarCapsuleHeight - 4.0);
}

static NSImage *toolbar_symbol_image(NSString *name, CGFloat pt, NSFontWeight weight, NSString *desc) {
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:(desc ?: name)];
    if (img == nil) return nil;
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:pt weight:weight];
    NSImage *configured = [img imageWithSymbolConfiguration:cfg];
    [configured setTemplate:YES];
    return configured ?: img;
}

static uint32_t tag_hex_for_color_idx(int32_t colorIdx) {
    switch (colorIdx) {
        case 1: return 0x9CA3AF; // Gray
        case 2: return 0x22C55E; // Green
        case 3: return 0xA855F7; // Purple
        case 4: return 0x3B82F6; // Blue
        case 5: return 0xEAB308; // Yellow
        case 6: return 0xEF4444; // Red
        case 7: return 0xF97316; // Orange
        default: return 0;
    }
}

static NSImage *tag_dot_image_for_color(int32_t colorIdx) {
    NSSize sz = NSMakeSize(12.0, 12.0);
    if (colorIdx < 1 || colorIdx > 7) {
        // Untinted tag: Finder-style hollow gray ring
        NSImage *img = [NSImage imageWithSize:sz flipped:NO drawingHandler:^BOOL(NSRect dst) {
            [[NSColor secondaryLabelColor] setStroke];
            NSBezierPath *bp = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(dst, 2.0, 2.0)];
            bp.lineWidth = 1.4;
            [bp stroke];
            return YES;
        }];
        [img setTemplate:YES];
        return img;
    }
    uint32_t hex = tag_hex_for_color_idx(colorIdx);
    NSImage *img = [NSImage imageWithSize:sz flipped:NO drawingHandler:^BOOL(NSRect dst) {
        NSColor *col = [NSColor colorWithSRGBRed:((hex >> 16) & 0xff) / 255.0
                                           green:((hex >> 8) & 0xff) / 255.0
                                            blue:(hex & 0xff) / 255.0
                                           alpha:1.0];
        [col setFill];
        NSBezierPath *bp = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(dst, 1.5, 1.5)];
        [bp fill];
        return YES;
    }];
    [img setTemplate:NO];
    return img;
}

// Interactive hover/pressed button inside a glass capsule
@interface CpCapsuleButton : NSButton
@property (nonatomic, assign) BOOL hovered;
@property (nonatomic, assign) BOOL activeSelection;
@property (nonatomic, strong) NSTrackingArea *hoverArea;
@end

@implementation CpCapsuleButton
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.bordered = NO;
        self.buttonType = NSButtonTypeMomentaryChange;
        self.imagePosition = NSImageOnly;
        self.imageScaling = NSImageScaleNone;
        self.wantsLayer = YES;
        self.layer.cornerRadius = MIN(NSWidth(frame), NSHeight(frame)) / 2.0;
        self.layer.cornerCurve = kCACornerCurveContinuous;
    }
    return self;
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverArea != nil) {
        [self removeTrackingArea:self.hoverArea];
        self.hoverArea = nil;
    }
    NSTrackingAreaOptions opts = NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
    self.hoverArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:self.hoverArea];
}
- (void)viewWillMoveToWindow:(NSWindow *)newWindow {
    [super viewWillMoveToWindow:newWindow];
    if (newWindow == nil && self.hoverArea != nil) {
        [self removeTrackingArea:self.hoverArea];
        self.hoverArea = nil;
    }
}
- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    self.hovered = YES;
    [self refreshVisual];
}
- (void)mouseExited:(NSEvent *)event {
    (void)event;
    self.hovered = NO;
    [self refreshVisual];
}
- (void)highlight:(BOOL)flag {
    [super highlight:flag];
    [self refreshVisual];
}
- (void)setActiveSelection:(BOOL)activeSelection {
    if (_activeSelection != activeSelection) {
        _activeSelection = activeSelection;
        [self refreshVisual];
    }
}
- (void)setEnabled:(BOOL)enabled {
    if (self.isEnabled == enabled) return;
    [super setEnabled:enabled];
    [self refreshVisual];
}
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self refreshVisual];
}
- (void)refreshVisual {
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        BOOL keyWin = (self.window == nil || self.window.isKeyWindow);
        if (!keyWin) {
            self.hovered = NO;
        }
        if (!self.isEnabled) {
            self.layer.backgroundColor = [NSColor clearColor].CGColor;
            self.contentTintColor = NSColor.tertiaryLabelColor;
            return;
        }
        if (self.activeSelection) {
            BOOL dark = [[self.effectiveAppearance bestMatchFromAppearancesWithNames:
                          @[ NSAppearanceNameDarkAqua, NSAppearanceNameAqua ]] isEqualToString:NSAppearanceNameDarkAqua];
            NSColor *fill = toolbar_selection_color(dark, keyWin);
            if (keyWin && (self.isHighlighted || self.hovered)) {
                fill = [fill colorWithAlphaComponent:self.isHighlighted ? 0.19 : 0.14];
            }
            self.layer.backgroundColor = fill.CGColor;
            self.contentTintColor = keyWin ? NSColor.labelColor : NSColor.secondaryLabelColor;
        } else if (keyWin && (self.isHighlighted || self.hovered)) {
            self.layer.backgroundColor = [[NSColor labelColor] colorWithAlphaComponent:self.isHighlighted ? 0.18 : 0.10].CGColor;
            self.contentTintColor = [NSColor labelColor];
        } else {
            self.layer.backgroundColor = [NSColor clearColor].CGColor;
            self.contentTintColor = keyWin ? [NSColor labelColor] : [NSColor secondaryLabelColor];
        }
    }];
}
@end

// Smooth horizontal selected-segment pill rendered behind view-mode icons inside the glass capsule
@interface CpViewModePillView : NSView
@end

@implementation CpViewModePillView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        self.layer.cornerCurve = kCACornerCurveContinuous;
    }
    return self;
}
- (NSView *)hitTest:(NSPoint)point {
    (void)point;
    return nil;
}
@end

@interface CpViewModeSegmentButton : NSButton
@property (nonatomic, assign) BOOL hovered;
@property (nonatomic, assign) BOOL segmentSelected;
@property (nonatomic, assign) BOOL darkMode;
@property (nonatomic, assign) BOOL windowActive;
@property (nonatomic, assign) BOOL reduceTransparency;
@property (nonatomic, assign) BOOL highContrast;
@property (nonatomic, strong) NSTrackingArea *hoverArea;
- (void)refreshVisual;
@end

@implementation CpViewModeSegmentButton
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.bordered = NO;
        self.buttonType = NSButtonTypeMomentaryChange;
        self.imagePosition = NSImageOnly;
        self.imageScaling = NSImageScaleNone;
        self.wantsLayer = YES;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.layer.masksToBounds = YES;
        self.windowActive = YES;
        self.accessibilityRole = NSAccessibilityRadioButtonRole;
    }
    return self;
}
- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    self.layer.cornerRadius = MIN(newSize.width, newSize.height) * 0.5;
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverArea != nil) {
        [self removeTrackingArea:self.hoverArea];
        self.hoverArea = nil;
    }
    NSTrackingAreaOptions opts = NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
    self.hoverArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:self.hoverArea];
}
- (void)viewWillMoveToWindow:(NSWindow *)newWindow {
    [super viewWillMoveToWindow:newWindow];
    if (newWindow == nil && self.hoverArea != nil) {
        [self removeTrackingArea:self.hoverArea];
        self.hoverArea = nil;
    }
}
- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    if (self.window != nil && !self.window.isKeyWindow) return;
    self.hovered = YES;
    [self refreshVisual];
}
- (void)mouseExited:(NSEvent *)event {
    (void)event;
    self.hovered = NO;
    [self refreshVisual];
}
- (void)highlight:(BOOL)flag {
    [super highlight:flag];
    [self refreshVisual];
}
- (void)setSegmentSelected:(BOOL)segmentSelected {
    if (_segmentSelected != segmentSelected) {
        _segmentSelected = segmentSelected;
        self.accessibilityValue = @(segmentSelected);
        [self refreshVisual];
    }
}
- (void)refreshVisual {
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        BOOL active = self.windowActive;
        if (!active) {
            self.hovered = NO;
        }
        BOOL dark = self.darkMode;
        BOOL hc = self.highContrast;
        self.symbolConfiguration = view_mode_symbol_config();
        self.contentTintColor = active ? NSColor.labelColor : NSColor.secondaryLabelColor;
        if (self.segmentSelected) {
            if (active && self.isHighlighted) {
                self.layer.backgroundColor = [NSColor colorWithWhite:(dark ? 1.0 : 0.0)
                                                               alpha:(dark ? 0.06 : 0.04)].CGColor;
            } else {
                self.layer.backgroundColor = NSColor.clearColor.CGColor;
            }
        } else if (active && (self.isHighlighted || self.hovered)) {
            CGFloat alpha;
            if (dark) {
                alpha = self.isHighlighted ? (hc ? 0.20 : 0.14) : (hc ? 0.13 : 0.08);
            } else {
                alpha = self.isHighlighted ? (hc ? 0.15 : 0.10) : (hc ? 0.09 : 0.05);
            }
            self.layer.backgroundColor = [NSColor colorWithWhite:(dark ? 1.0 : 0.0) alpha:alpha].CGColor;
        } else {
            self.layer.backgroundColor = NSColor.clearColor.CGColor;
        }
    }];
}
@end

@interface CpViewModeBar : NSView
@property (nonatomic, weak) id target;
@property (nonatomic, assign) SEL action;
@property (nonatomic, assign) NSInteger selectedSegment;
@property (nonatomic, strong) CpViewModePillView *selectedPill;
@property (nonatomic, strong) NSArray<CpViewModeSegmentButton *> *segmentButtons;
@property (nonatomic, assign) BOOL darkMode;
@property (nonatomic, assign) BOOL windowActive;
@property (nonatomic, assign) BOOL reduceTransparency;
@property (nonatomic, assign) BOOL highContrast;
- (void)setSelectedSegment:(NSInteger)segment animated:(BOOL)animated;
- (void)refreshStylingDark:(BOOL)dark active:(BOOL)active reduceTransparency:(BOOL)rt highContrast:(BOOL)hc;
- (void)teardown;
@end

@implementation CpViewModeBar
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.wantsLayer = YES;
    self.windowActive = YES;
    self.accessibilityRole = NSAccessibilityRadioGroupRole;
    self.accessibilityLabel = @"View Modes";

    self.selectedPill = [[CpViewModePillView alloc] initWithFrame:NSZeroRect];
    [self addSubview:self.selectedPill];

    NSArray<NSString *> *vmSyms = @[
        @"square.grid.2x2",
        @"list.bullet",
        @"square.grid.3x1.below.line.grid.1x2",
        @"calendar",
    ];
    NSArray<NSString *> *vmLabels = @[
        @"Icons",
        @"List",
        @"Group by Kind",
        @"Group by Date",
    ];
    NSArray<NSString *> *vmTips = @[
        @"Icons (⌘1)",
        @"List (⌘2)",
        @"Group by Kind (⌘3)",
        @"Group by Date (⌘4)",
    ];
    NSImageSymbolConfiguration *symCfg = view_mode_symbol_config();
    NSMutableArray<CpViewModeSegmentButton *> *btns = [NSMutableArray arrayWithCapacity:kViewModeSegmentCount];
    for (NSInteger i = 0; i < kViewModeSegmentCount; i++) {
        CpViewModeSegmentButton *btn = [[CpViewModeSegmentButton alloc] initWithFrame:NSZeroRect];
        btn.tag = i;
        btn.image = toolbar_symbol_image(vmSyms[i], kViewModeIconPointSize, NSFontWeightRegular, vmLabels[i]);
        btn.symbolConfiguration = symCfg;
        btn.toolTip = vmTips[i];
        btn.accessibilityLabel = vmLabels[i];
        btn.accessibilityValue = @(i == 0);
        btn.target = self;
        btn.action = @selector(onSegmentButtonClicked:);
        [self addSubview:btn];
        [btns addObject:btn];
    }
    self.segmentButtons = btns;
    _selectedSegment = 0;
    [self updateSegmentStates];
    [self layoutSegmentsAnimated:NO];
    return self;
}

- (NSRect)rectForSegment:(NSInteger)idx {
    CGFloat w = NSWidth(self.bounds);
    CGFloat h = NSHeight(self.bounds);
    CGFloat pillH = fmax(1.0, h - 2.0 * kViewModePillInset);
    CGFloat innerW = fmax(4.0, w - 2.0 * kViewModePillInset);
    CGFloat segW = innerW / (CGFloat)kViewModeSegmentCount;
    return NSMakeRect(kViewModePillInset + (CGFloat)idx * segW, kViewModePillInset, segW, pillH);
}

- (void)updateSegmentStates {
    for (NSInteger i = 0; i < (NSInteger)self.segmentButtons.count; i++) {
        self.segmentButtons[i].segmentSelected = (i == self.selectedSegment);
    }
}

- (void)layoutSegmentsAnimated:(BOOL)animated {
    CGFloat w = NSWidth(self.bounds);
    CGFloat h = NSHeight(self.bounds);
    if (w <= 0.0 || h <= 0.0) return;

    CGFloat pillH = fmax(1.0, h - 2.0 * kViewModePillInset);
    CGFloat radius = pillH * 0.5;
    for (NSInteger i = 0; i < (NSInteger)self.segmentButtons.count; i++) {
        CpViewModeSegmentButton *btn = self.segmentButtons[i];
        btn.frame = [self rectForSegment:i];
        btn.layer.cornerRadius = radius;
    }

    NSInteger sel = self.selectedSegment;
    if (sel < 0 || sel >= (NSInteger)self.segmentButtons.count) sel = 0;
    NSRect pillRect = [self rectForSegment:sel];
    self.selectedPill.layer.cornerRadius = radius;

    BOOL reduceMotion = [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion];
    if (animated && !reduceMotion && !self.inLiveResize && !NSIsEmptyRect(self.selectedPill.frame)) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.18;
            ctx.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.22f :1.0f :0.36f :1.0f];
            ctx.allowsImplicitAnimation = YES;
            self.selectedPill.animator.frame = pillRect;
        } completionHandler:nil];
    } else {
        self.selectedPill.frame = pillRect;
    }
}

- (void)layout {
    [super layout];
    [self layoutSegmentsAnimated:NO];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    if (self.segmentButtons.count > 0) {
        [self layoutSegmentsAnimated:NO];
    }
}

- (void)setSelectedSegment:(NSInteger)segment {
    [self setSelectedSegment:segment animated:NO];
}

- (void)setSelectedSegment:(NSInteger)segment animated:(BOOL)animated {
    if (segment < 0 || segment >= kViewModeSegmentCount) return;
    BOOL changed = (_selectedSegment != segment);
    _selectedSegment = segment;
    [self updateSegmentStates];
    [self layoutSegmentsAnimated:(animated && changed)];
}

- (void)onSegmentButtonClicked:(CpViewModeSegmentButton *)sender {
    NSInteger seg = sender.tag;
    if (seg < 0 || seg >= kViewModeSegmentCount) return;
    [self setSelectedSegment:seg animated:YES];
    id target = self.target;
    if (target != nil && self.action != NULL && [target respondsToSelector:self.action]) {
        ((void (*)(id, SEL, id))objc_msgSend)(target, self.action, self);
    }
}

- (void)refreshStylingDark:(BOOL)dark active:(BOOL)active reduceTransparency:(BOOL)rt highContrast:(BOOL)hc {
    self.darkMode = dark;
    self.windowActive = active;
    self.reduceTransparency = rt;
    self.highContrast = hc;

    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.selectedPill.layer.backgroundColor = view_mode_pill_color(dark, active, rt, hc).CGColor;
        if (hc) {
            self.selectedPill.layer.borderWidth = 1.0;
            self.selectedPill.layer.borderColor = [[NSColor labelColor] colorWithAlphaComponent:active ? 0.42 : 0.26].CGColor;
        } else {
            self.selectedPill.layer.borderWidth = 0.0;
            self.selectedPill.layer.borderColor = NULL;
        }
        for (CpViewModeSegmentButton *btn in self.segmentButtons) {
            btn.darkMode = dark;
            btn.windowActive = active;
            btn.reduceTransparency = rt;
            btn.highContrast = hc;
            [btn refreshVisual];
        }
    }];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    BOOL dark = [[self.effectiveAppearance bestMatchFromAppearancesWithNames:
                  @[ NSAppearanceNameDarkAqua, NSAppearanceNameAqua ]] isEqualToString:NSAppearanceNameDarkAqua];
    [self refreshStylingDark:dark
                      active:self.windowActive
          reduceTransparency:glass_reduce_transparency()
                highContrast:glass_increase_contrast()];
}

- (void)teardown {
    self.target = nil;
    self.action = NULL;
    for (CpViewModeSegmentButton *btn in self.segmentButtons) {
        if (btn.hoverArea != nil) {
            [btn removeTrackingArea:btn.hoverArea];
            btn.hoverArea = nil;
        }
        btn.target = nil;
        btn.action = NULL;
    }
}
@end

// Custom search field subclass that reports focus/blur and handles Escape cleanly
@class CpToolbarView;
@interface CpToolbarSearchField : NSSearchField
@property (nonatomic, weak) CpToolbarView *toolbarOwner;
@property (nonatomic, assign) BOOL fieldFocused;
@end

@interface CpSearchChoiceRow : NSView
@property (nonatomic, weak) CpToolbarView *toolbarOwner;
@property (nonatomic, assign) int32_t matchMode;
@property (nonatomic, assign) BOOL selected;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *labelField;
@property (nonatomic, strong) NSTextField *hintField;
@property (nonatomic, strong) NSTrackingArea *hoverArea;
- (void)configureWithMode:(int32_t)mode owner:(CpToolbarView *)owner;
- (void)setQueryText:(NSString *)query dark:(BOOL)dark;
- (void)refreshAppearance:(BOOL)dark;
@end

@interface CpSearchDropdownView : NSView
@property (nonatomic, weak) CpToolbarView *toolbarOwner;
@property (nonatomic, strong) NSVisualEffectView *effectView;
@property (nonatomic, strong) CpSearchChoiceRow *nameRow;
@property (nonatomic, strong) CpSearchChoiceRow *contentsRow;
@property (nonatomic, assign) NSInteger selectedIndex;
- (instancetype)initWithOwner:(CpToolbarView *)owner;
- (void)updateQuery:(NSString *)query selectedIndex:(NSInteger)idx dark:(BOOL)dark;
@end

@interface CpSearchDropdownMaterial : NSVisualEffectView
@end
@implementation CpSearchDropdownMaterial
- (BOOL)isFlipped { return YES; }
@end

// Toolbar Customization Keys
static NSString *const kToolbarHiddenDefaultsKey = @"CrimsonPathToolbarHiddenItems";
static NSString *const kToolbarLegacyHiddenKey   = @"CrimsonPath.ToolbarHiddenItems";
static NSString *const kToolbarDefaultsVerKey    = @"CrimsonPathToolbarDefaultsVersion";
static const NSInteger kToolbarDefaultsVersion   = 2;

static NSArray<NSString *> *default_hidden_toolbar_items(void) {
    return @[ @"sort", @"actions", @"devtools" ];
}

static NSArray<NSArray<NSString *> *> *toolbar_customization_specs(void) {
    return @[
        @[ @"sidebar", @"Sidebar Toggle" ],
        @[ @"nav", @"Back & Forward" ],
        @[ @"view_modes", @"View Modes" ],
        @[ @"sort", @"Sort & Group" ],
        @[ @"actions", @"Share & Tags" ],
        @[ @"devtools", @"Terminal & Editor" ],
        @[ @"dl_space", @"Storage Overview" ],
        @[ @"more", @"More Options" ],
        @[ @"search", @"Search Field" ],
    ];
}

// ---------- Native AppKit Hosted-Sibling Toolbar View ----------

@interface CpToolbarView : NSView <NSSearchFieldDelegate, NSMenuDelegate, NSPopoverDelegate>
@property (nonatomic, assign) int32_t cgWid;
@property (nonatomic, assign) CGFloat sidebarOffset;
@property (nonatomic, assign) BOOL sidebarHidden;
@property (nonatomic, assign) BOOL isFolder;
@property (nonatomic, assign) BOOL isDownloads;
@property (nonatomic, assign) BOOL dlSpaceOpen;
@property (nonatomic, assign) BOOL canBack;
@property (nonatomic, assign) BOOL canFwd;
@property (nonatomic, assign) int32_t viewMode;
@property (nonatomic, assign) int32_t sortKey;
@property (nonatomic, assign) BOOL sortAsc;
@property (nonatomic, assign) BOOL layoutPopoverOpen;
@property (nonatomic, assign) BOOL hasSelection;
@property (nonatomic, assign) BOOL darkMode;
@property (nonatomic, assign) BOOL modalOpen;
@property (nonatomic, assign) BOOL windowActive;
@property (nonatomic, assign) BOOL syncingFromBlood;
@property (nonatomic, copy) NSString *titleText;
@property (nonatomic, copy) NSArray<NSString *> *selectedPaths;
@property (nonatomic, copy) NSSet<NSString *> *activeTags;
@property (nonatomic, copy) NSArray<NSDictionary *> *tagDefs;
@property (nonatomic, strong) NSMutableSet<NSString *> *hiddenItems;
@property (nonatomic, assign) BOOL styledOnce;
@property (nonatomic, assign) BOOL styledDark;
@property (nonatomic, assign) BOOL styledActive;
@property (nonatomic, assign) BOOL styledRT;
@property (nonatomic, assign) BOOL styledHC;
@property (nonatomic, assign) BOOL matStyledOnce;
@property (nonatomic, assign) BOOL matDark;
@property (nonatomic, assign) BOOL matActive;
@property (nonatomic, assign) BOOL matRT;
@property (nonatomic, assign) BOOL matHC;
@property (nonatomic, assign) CGFloat matSidebarW;
@property (nonatomic, assign) BOOL matSidebarHidden;
@property (nonatomic, assign) NSRect matContentBounds;
@property (nonatomic, copy) NSString *lastSelStr;
@property (nonatomic, copy) NSString *lastTagStr;
@property (nonatomic, copy) NSString *lastTermLabel;
@property (nonatomic, copy) NSString *lastEdLabel;

@property (nonatomic, strong) NSView *glassContainer;
@property (nonatomic, strong) NSView *contentRoot;

@property (nonatomic, strong) NSView *sidebarCap;
@property (nonatomic, strong) CpCapsuleButton *sidebarBtn;

@property (nonatomic, strong) NSView *navCap;
@property (nonatomic, strong) CpCapsuleButton *backBtn;
@property (nonatomic, strong) NSView *navDivider;
@property (nonatomic, strong) CpCapsuleButton *fwdBtn;

@property (nonatomic, strong) NSTextField *titleLabel;

@property (nonatomic, strong) NSView *viewModeCap;
@property (nonatomic, strong) CpViewModeBar *viewModeBar;
@property (nonatomic, assign) BOOL hasSyncedViewMode;

@property (nonatomic, strong) NSView *sortCap;
@property (nonatomic, strong) CpCapsuleButton *sortBtn;
@property (nonatomic, strong) NSView *sortDivider;
@property (nonatomic, strong) CpCapsuleButton *tidyBtn;

@property (nonatomic, strong) NSView *actionsCap;
@property (nonatomic, strong) CpCapsuleButton *shareBtn;
@property (nonatomic, strong) NSView *actionsDivider;
@property (nonatomic, strong) CpCapsuleButton *tagsBtn;

@property (nonatomic, strong) NSView *devCap;
@property (nonatomic, strong) CpCapsuleButton *termBtn;
@property (nonatomic, strong) NSView *devDivider;
@property (nonatomic, strong) CpCapsuleButton *editorBtn;

@property (nonatomic, strong) NSView *dlSpaceCap;
@property (nonatomic, strong) CpCapsuleButton *dlSpaceBtn;

@property (nonatomic, strong) NSView *moreCap;
@property (nonatomic, strong) CpCapsuleButton *moreBtn;

@property (nonatomic, strong) NSView *searchCap;
@property (nonatomic, strong) CpToolbarSearchField *searchField;
@property (nonatomic, strong) CpSearchDropdownView *searchDropdown;
@property (nonatomic, assign) NSInteger searchChoiceIndex;
@property (nonatomic, strong) NSPopover *customizePopover;
@property (nonatomic, strong) NSPopover *tagsPopover;

- (void)onSearchFocusChanged:(BOOL)focused;
- (void)onSearchEscape;
- (void)submitSearchWithMode:(int32_t)mode;
- (void)updateSearchDropdownForQuery:(NSString *)query;
- (void)hideSearchDropdown;
- (void)setSearchChoiceHovered:(NSInteger)idx;
- (void)layoutToolbarAnimated:(BOOL)animated;
- (void)applyWindowActiveNumber:(NSNumber *)activeNum;
- (void)focusSearchField;
- (void)showCustomizePopover;
- (void)teardownForWindowClose;
@end

@implementation CpSearchChoiceRow
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }

- (void)configureWithMode:(int32_t)mode owner:(CpToolbarView *)owner {
    self.matchMode = mode;
    self.toolbarOwner = owner;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 6.0;
    self.layer.masksToBounds = YES;

    NSString *sym = (mode == 0) ? @"magnifyingglass" : @"doc.text.magnifyingglass";
    NSImage *img = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:nil];
    if (img != nil) {
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:12.5 weight:NSFontWeightMedium];
        img = [img imageWithSymbolConfiguration:cfg];
        img.template = YES;
    }
    self.iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(8, 6, 16, 16)];
    self.iconView.image = img;
    self.iconView.imageScaling = NSImageScaleProportionallyDown;
    [self addSubview:self.iconView];

    self.labelField = [NSTextField labelWithString:@""];
    self.labelField.frame = NSMakeRect(28, 5, 210, 18);
    self.labelField.lineBreakMode = NSLineBreakByTruncatingTail;
    self.labelField.usesSingleLineMode = YES;
    self.labelField.autoresizingMask = NSViewWidthSizable;
    [self addSubview:self.labelField];

    self.hintField = [NSTextField labelWithString:@"↵"];
    self.hintField.frame = NSMakeRect(240, 5, 18, 18);
    self.hintField.alignment = NSTextAlignmentRight;
    self.hintField.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    self.hintField.autoresizingMask = NSViewMinXMargin;
    [self addSubview:self.hintField];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverArea != nil) {
        [self removeTrackingArea:self.hoverArea];
    }
    self.hoverArea = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                  options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
                                                    owner:self
                                                 userInfo:nil];
    [self addTrackingArea:self.hoverArea];
}

- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    [self.toolbarOwner setSearchChoiceHovered:(NSInteger)self.matchMode];
}

- (void)mouseDown:(NSEvent *)event {
    (void)event;
    [self.toolbarOwner submitSearchWithMode:self.matchMode];
}

- (void)setQueryText:(NSString *)query dark:(BOOL)dark {
    NSString *prefix = (self.matchMode == 0) ? @"Name Contains " : @"Contains ";
    NSString *quoted = [NSString stringWithFormat:@"\"%@\"", query ?: @""];
    NSColor *primaryCol = self.selected ? [NSColor whiteColor] : [NSColor labelColor];
    NSColor *mutedCol = self.selected ? [[NSColor whiteColor] colorWithAlphaComponent:0.9] : [NSColor secondaryLabelColor];
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] init];
    [attr appendAttributedString:[[NSAttributedString alloc] initWithString:prefix attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: primaryCol,
    }]];
    [attr appendAttributedString:[[NSAttributedString alloc] initWithString:quoted attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: mutedCol,
    }]];
    self.labelField.attributedStringValue = attr;
    [self refreshAppearance:dark];
}

- (void)refreshAppearance:(BOOL)dark {
    (void)dark;
    if (self.selected) {
        self.layer.backgroundColor = [NSColor controlAccentColor].CGColor;
        self.iconView.contentTintColor = [NSColor whiteColor];
        self.hintField.textColor = [[NSColor whiteColor] colorWithAlphaComponent:0.88];
        self.hintField.hidden = NO;
    } else {
        self.layer.backgroundColor = [NSColor clearColor].CGColor;
        self.iconView.contentTintColor = [NSColor secondaryLabelColor];
        self.hintField.textColor = [NSColor tertiaryLabelColor];
        self.hintField.hidden = YES;
    }
}
@end

@implementation CpSearchDropdownView
- (BOOL)isFlipped { return YES; }

- (instancetype)initWithOwner:(CpToolbarView *)owner {
    self = [super initWithFrame:NSMakeRect(0, 0, 276, 68)];
    if (!self) return nil;
    self.toolbarOwner = owner;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 10.0;
    self.layer.masksToBounds = NO;
    self.layer.shadowColor = [NSColor blackColor].CGColor;
    self.layer.shadowOpacity = 0.22f;
    self.layer.shadowRadius = 14.0;
    self.layer.shadowOffset = CGSizeMake(0.0, -5.0);

    self.effectView = [[CpSearchDropdownMaterial alloc] initWithFrame:self.bounds];
    self.effectView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.effectView.material = NSVisualEffectMaterialPopover;
    self.effectView.blendingMode = NSVisualEffectBlendingModeWithinWindow;
    self.effectView.state = NSVisualEffectStateActive;
    self.effectView.wantsLayer = YES;
    self.effectView.layer.cornerRadius = 10.0;
    self.effectView.layer.masksToBounds = YES;
    self.effectView.layer.borderWidth = 0.75;
    [self addSubview:self.effectView];

    self.nameRow = [[CpSearchChoiceRow alloc] initWithFrame:NSMakeRect(6, 6, 264, 28)];
    self.nameRow.autoresizingMask = NSViewWidthSizable;
    [self.nameRow configureWithMode:0 owner:owner];
    [self.effectView addSubview:self.nameRow];

    self.contentsRow = [[CpSearchChoiceRow alloc] initWithFrame:NSMakeRect(6, 34, 264, 28)];
    self.contentsRow.autoresizingMask = NSViewWidthSizable;
    [self.contentsRow configureWithMode:1 owner:owner];
    [self.effectView addSubview:self.contentsRow];

    return self;
}

- (void)updateQuery:(NSString *)query selectedIndex:(NSInteger)idx dark:(BOOL)dark {
    self.selectedIndex = idx;
    self.effectView.layer.borderColor = dark
        ? [[NSColor whiteColor] colorWithAlphaComponent:0.14].CGColor
        : [[NSColor blackColor] colorWithAlphaComponent:0.12].CGColor;
    self.nameRow.selected = (idx == 0);
    self.contentsRow.selected = (idx == 1);
    [self.nameRow setQueryText:query dark:dark];
    [self.contentsRow setQueryText:query dark:dark];
}
@end

@implementation CpToolbarSearchField
- (BOOL)becomeFirstResponder {
    BOOL ok = [super becomeFirstResponder];
    if (ok) {
        self.fieldFocused = YES;
        [self.toolbarOwner onSearchFocusChanged:YES];
    }
    return ok;
}
- (void)textDidEndEditing:(NSNotification *)notification {
    [super textDidEndEditing:notification];
    self.fieldFocused = NO;
    [self.toolbarOwner onSearchFocusChanged:NO];
}
- (void)cancelOperation:(id)sender {
    (void)sender;
    [self.toolbarOwner onSearchEscape];
}
@end

static NSView *wrap_in_capsule(NSView *capsule, NSView *inner) {
    capsule.frame = inner.frame;
    inner.frame = capsule.bounds;
    inner.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    if (@available(macOS 26.0, *)) {
        Class glassCls = glass_effect_view_class();
        if (glassCls != Nil && [capsule isKindOfClass:glassCls]) {
            glass_set_content_view(capsule, inner);
            return capsule;
        }
        Class contCls = glass_effect_container_class();
        if (contCls != Nil && [capsule isKindOfClass:contCls]) {
            glass_set_content_view(capsule, inner);
            return capsule;
        }
    }
    [capsule addSubview:inner];
    return capsule;
}

static NSView *make_hairline_divider(CGFloat x) {
    NSView *d = [[NSView alloc] initWithFrame:NSMakeRect(x, (kToolbarCapsuleHeight - 14.0) / 2.0, 1.0, 14.0)];
    d.wantsLayer = YES;
    return d;
}

@implementation CpToolbarView

- (BOOL)isFlipped { return YES; }

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.wantsLayer = YES;
    self.layer.backgroundColor = [NSColor clearColor].CGColor;
    self.windowActive = YES;
    self.titleText = @"";
    self.selectedPaths = @[];
    self.activeTags = [NSSet set];
    self.tagDefs = @[];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSInteger savedVer = [ud integerForKey:kToolbarDefaultsVerKey];
    NSArray<NSString *> *savedHidden = [ud stringArrayForKey:kToolbarHiddenDefaultsKey];
    if (savedVer >= kToolbarDefaultsVersion && savedHidden != nil) {
        self.hiddenItems = [NSMutableSet setWithArray:savedHidden];
    } else {
        NSArray<NSString *> *legacyHidden = [ud stringArrayForKey:kToolbarLegacyHiddenKey];
        if (savedHidden != nil) {
            self.hiddenItems = [NSMutableSet setWithArray:savedHidden];
        } else if (legacyHidden != nil && legacyHidden.count > 0) {
            self.hiddenItems = [NSMutableSet setWithArray:legacyHidden];
        } else {
            self.hiddenItems = [NSMutableSet setWithArray:default_hidden_toolbar_items()];
        }
        [ud setInteger:kToolbarDefaultsVersion forKey:kToolbarDefaultsVerKey];
        [ud setObject:[self.hiddenItems allObjects] forKey:kToolbarHiddenDefaultsKey];
    }

    // Container for Liquid Glass merging & batching
    self.glassContainer = make_native_glass_container();
    self.glassContainer.frame = self.bounds;
    self.glassContainer.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.contentRoot = [[NSView alloc] initWithFrame:self.bounds];
    self.contentRoot.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    wrap_in_capsule(self.glassContainer, self.contentRoot);
    [self addSubview:self.glassContainer];

    // 1. Sidebar toggle capsule
    self.sidebarBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_group_frame(34)];
    self.sidebarBtn.image = toolbar_symbol_image(@"sidebar.left", 15.0, NSFontWeightMedium, @"Toggle Sidebar");
    self.sidebarBtn.toolTip = @"Hide Sidebar";
    self.sidebarBtn.target = self;
    self.sidebarBtn.action = @selector(onSidebarToggle:);
    self.sidebarCap = wrap_in_capsule(make_native_glass_capsule(), self.sidebarBtn);
    [self.contentRoot addSubview:self.sidebarCap];

    // 2. Back / Forward shared glass capsule
    NSView *navInner = [[NSView alloc] initWithFrame:toolbar_group_frame(66)];
    self.backBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_item_frame(2, 30)];
    self.backBtn.image = toolbar_symbol_image(@"chevron.backward", 14.0, NSFontWeightSemibold, @"Back");
    self.backBtn.toolTip = @"Back (⌘[)";
    self.backBtn.target = self;
    self.backBtn.action = @selector(onBack:);
    self.navDivider = make_hairline_divider(33);
    self.fwdBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_item_frame(35, 30)];
    self.fwdBtn.image = toolbar_symbol_image(@"chevron.forward", 14.0, NSFontWeightSemibold, @"Forward");
    self.fwdBtn.toolTip = @"Forward (⌘])";
    self.fwdBtn.target = self;
    self.fwdBtn.action = @selector(onForward:);
    [navInner addSubview:self.backBtn];
    [navInner addSubview:self.navDivider];
    [navInner addSubview:self.fwdBtn];
    self.navCap = wrap_in_capsule(make_native_glass_capsule(), navInner);
    [self.contentRoot addSubview:self.navCap];

    // 3. Current folder title
    self.titleLabel = [NSTextField labelWithString:@""];
    self.titleLabel.font = [NSFont systemFontOfSize:14.5 weight:NSFontWeightSemibold];
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.titleLabel.maximumNumberOfLines = 1;
    self.titleLabel.selectable = NO;
    self.titleLabel.editable = NO;
    self.titleLabel.drawsBackground = NO;
    self.titleLabel.bordered = NO;
    [self.contentRoot addSubview:self.titleLabel];

    // 4. View Modes Liquid Glass capsule with wide horizontal selected pill
    self.viewModeBar = [[CpViewModeBar alloc] initWithFrame:toolbar_group_frame(kViewModeCapsuleWidth)];
    self.viewModeBar.target = self;
    self.viewModeBar.action = @selector(onViewModeChanged:);
    self.viewModeCap = wrap_in_capsule(make_native_glass_capsule(), self.viewModeBar);
    [self.contentRoot addSubview:self.viewModeCap];

    // 5. Sort / Group (+ contextual Tidy Downloads) glass capsule
    NSView *sortInner = [[NSView alloc] initWithFrame:toolbar_group_frame(36)];
    self.sortBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_item_frame(2, 32)];
    self.sortBtn.image = toolbar_symbol_image(@"arrow.up.arrow.down", 14.5, NSFontWeightMedium, @"Sort & Group");
    self.sortBtn.toolTip = @"Sort & Group";
    self.sortBtn.target = self;
    self.sortBtn.action = @selector(onSortMenu:);
    self.sortDivider = make_hairline_divider(35);
    self.sortDivider.hidden = YES;
    self.tidyBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_item_frame(37, 32)];
    self.tidyBtn.image = toolbar_symbol_image(@"sparkles", 14.5, NSFontWeightMedium, @"Tidy Downloads");
    self.tidyBtn.toolTip = @"Tidy Downloads (⌥⌘T)";
    self.tidyBtn.target = self;
    self.tidyBtn.action = @selector(onTidyDownloads:);
    self.tidyBtn.hidden = YES;
    [sortInner addSubview:self.sortBtn];
    [sortInner addSubview:self.sortDivider];
    [sortInner addSubview:self.tidyBtn];
    self.sortCap = wrap_in_capsule(make_native_glass_capsule(), sortInner);
    [self.contentRoot addSubview:self.sortCap];

    // 6. Actions (Share & Tags) glass capsule
    NSView *actInner = [[NSView alloc] initWithFrame:toolbar_group_frame(68)];
    self.shareBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_item_frame(2, 31)];
    self.shareBtn.image = toolbar_symbol_image(@"square.and.arrow.up", 14.5, NSFontWeightMedium, @"Share");
    self.shareBtn.toolTip = @"Share Selected Items";
    self.shareBtn.target = self;
    self.shareBtn.action = @selector(onShare:);
    self.actionsDivider = make_hairline_divider(34);
    self.tagsBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_item_frame(36, 31)];
    self.tagsBtn.image = toolbar_symbol_image(@"tag", 14.5, NSFontWeightMedium, @"Tags");
    self.tagsBtn.toolTip = @"Edit Tags";
    self.tagsBtn.target = self;
    self.tagsBtn.action = @selector(onTagsMenu:);
    [actInner addSubview:self.shareBtn];
    [actInner addSubview:self.actionsDivider];
    [actInner addSubview:self.tagsBtn];
    self.actionsCap = wrap_in_capsule(make_native_glass_capsule(), actInner);
    [self.contentRoot addSubview:self.actionsCap];

    // 6b. Developer tools (Open in Terminal & Open in Editor — icon-only, drop out first when narrow)
    NSView *devInner = [[NSView alloc] initWithFrame:toolbar_group_frame(68)];
    self.termBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_item_frame(2, 31)];
    self.termBtn.image = toolbar_symbol_image(@"terminal", 14.5, NSFontWeightMedium, @"Open in Terminal");
    self.termBtn.toolTip = @"Open in Terminal (⌥⇧⌘T)";
    self.termBtn.accessibilityLabel = @"Open in Terminal";
    self.termBtn.target = self;
    self.termBtn.action = @selector(onOpenTerminal:);
    self.devDivider = make_hairline_divider(34);
    self.editorBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_item_frame(36, 31)];
    self.editorBtn.image = toolbar_symbol_image(@"chevron.left.forwardslash.chevron.right", 14.5, NSFontWeightMedium, @"Open in Editor");
    self.editorBtn.toolTip = @"Open in Editor (⌥⇧⌘E)";
    self.editorBtn.accessibilityLabel = @"Open in Editor";
    self.editorBtn.target = self;
    self.editorBtn.action = @selector(onOpenEditor:);
    [devInner addSubview:self.termBtn];
    [devInner addSubview:self.devDivider];
    [devInner addSubview:self.editorBtn];
    self.devCap = wrap_in_capsule(make_native_glass_capsule(), devInner);
    [self.contentRoot addSubview:self.devCap];

    // 6c. Storage Overview toggle capsule (contextual when viewing Downloads)
    self.dlSpaceBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_group_frame(34)];
    self.dlSpaceBtn.image = toolbar_symbol_image(@"chart.pie", 14.5, NSFontWeightMedium, @"Storage Overview");
    self.dlSpaceBtn.toolTip = @"Toggle Storage Overview";
    self.dlSpaceBtn.accessibilityLabel = @"Storage Overview";
    self.dlSpaceBtn.target = self;
    self.dlSpaceBtn.action = @selector(onToggleDlSpace:);
    self.dlSpaceCap = wrap_in_capsule(make_native_glass_capsule(), self.dlSpaceBtn);
    self.dlSpaceCap.hidden = YES;
    [self.contentRoot addSubview:self.dlSpaceCap];

    // 7. More / View & Layout capsule
    self.moreBtn = [[CpCapsuleButton alloc] initWithFrame:toolbar_group_frame(34)];
    self.moreBtn.image = toolbar_symbol_image(@"ellipsis", 15.0, NSFontWeightMedium, @"More Options");
    self.moreBtn.toolTip = @"View & Layout Options";
    self.moreBtn.target = self;
    self.moreBtn.action = @selector(onMoreClicked:);
    self.moreCap = wrap_in_capsule(make_native_glass_capsule(), self.moreBtn);
    [self.contentRoot addSubview:self.moreCap];

    // 8. Match the glass bounds to the native rounded search bezel. Keep the
    // bezel enabled: the borderless cell can lose its text inset after clearing.
    self.searchField = [[CpToolbarSearchField alloc] initWithFrame:toolbar_group_frame(154)];
    self.searchField.toolbarOwner = self;
    self.searchField.delegate = self;
    self.searchField.controlSize = NSControlSizeLarge;
    if (@available(macOS 26.0, *)) {
        self.searchField.controlSize = kCpControlSizeExtraLarge;
    }
    self.searchField.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    self.searchField.placeholderAttributedString = [[NSAttributedString alloc] initWithString:@"Search" attributes:@{
        NSForegroundColorAttributeName: NSColor.secondaryLabelColor,
        NSFontAttributeName: self.searchField.font,
    }];
    self.searchField.usesSingleLineMode = YES;
    self.searchField.sendsWholeSearchString = YES;
    self.searchField.sendsSearchStringImmediately = NO;
    self.searchField.bezelStyle = NSTextFieldRoundedBezel;
    self.searchField.bezeled = YES;
    self.searchField.drawsBackground = NO;
    self.searchField.focusRingType = NSFocusRingTypeDefault;
    self.searchField.toolTip = @"Search files by name or contents (⌘F)";
    self.searchField.target = self;
    self.searchField.action = @selector(onSearchAction:);
    self.searchCap = wrap_in_capsule(make_native_glass_capsule(), self.searchField);
    [self.contentRoot addSubview:self.searchCap];

    [self refreshStyling];
    return self;
}

// Empty background space passes left-clicks through for native window dragging & double-click zoom,
// while right-clicks open the Customize Toolbar menu.
- (NSView *)hitTest:(NSPoint)point {
    if (self.hidden || self.modalOpen) return nil;
    NSPoint local = [self convertPoint:point fromView:self.superview];
    if (!NSPointInRect(local, self.bounds)) return nil;

    NSArray<NSView *> *caps = @[ self.sidebarCap, self.navCap, self.viewModeCap, self.sortCap, self.actionsCap, self.devCap, self.dlSpaceCap, self.moreCap, self.searchCap ];
    for (NSView *cap in caps) {
        if (!cap.isHidden && NSPointInRect(local, cap.frame)) {
            NSView *hit = [super hitTest:point];
            if (hit != nil) return hit;
        }
    }
    NSEvent *cur = [NSApp currentEvent];
    if (cur != nil && (cur.type == NSEventTypeRightMouseDown || cur.type == NSEventTypeRightMouseUp ||
                       (cur.type == NSEventTypeLeftMouseDown && (cur.modifierFlags & NSEventModifierFlagControl) != 0))) {
        return self;
    }
    return nil;
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    (void)event;
    NSMenu *m = [[NSMenu alloc] initWithTitle:@"Toolbar"];
    NSArray<NSArray<NSString *> *> *specs = toolbar_customization_specs();
    for (NSArray<NSString *> *sp in specs) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:sp[1] action:@selector(onToggleToolbarItem:) keyEquivalent:@""];
        it.target = self;
        it.representedObject = sp[0];
        it.state = [self.hiddenItems containsObject:sp[0]] ? NSControlStateValueOff : NSControlStateValueOn;
        [m addItem:it];
    }
    [m addItem:[NSMenuItem separatorItem]];
    NSMenuItem *cust = [[NSMenuItem alloc] initWithTitle:@"Customize Toolbar…" action:@selector(onOpenCustomizePopover:) keyEquivalent:@""];
    cust.target = self;
    [m addItem:cust];
    NSMenuItem *rst = [[NSMenuItem alloc] initWithTitle:@"Reset Default Toolbar" action:@selector(onResetToolbar:) keyEquivalent:@""];
    rst.target = self;
    [m addItem:rst];
    return m;
}

- (void)saveHiddenItems {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setInteger:kToolbarDefaultsVersion forKey:kToolbarDefaultsVerKey];
    [ud setObject:[self.hiddenItems allObjects] forKey:kToolbarHiddenDefaultsKey];
}

- (void)onToggleToolbarItem:(NSMenuItem *)sender {
    NSString *key = (NSString *)sender.representedObject;
    if (key == nil) return;
    if ([self.hiddenItems containsObject:key]) [self.hiddenItems removeObject:key];
    else [self.hiddenItems addObject:key];
    [self saveHiddenItems];
    [self layoutToolbarAnimated:YES];
}

- (void)onCustomizeCheckbox:(NSButton *)sender {
    NSString *key = sender.identifier;
    if (key == nil) return;
    if (sender.state == NSControlStateValueOn) [self.hiddenItems removeObject:key];
    else [self.hiddenItems addObject:key];
    [self saveHiddenItems];
    [self layoutToolbarAnimated:YES];
}

- (void)onResetToolbar:(id)sender {
    (void)sender;
    self.hiddenItems = [NSMutableSet setWithArray:default_hidden_toolbar_items()];
    [self saveHiddenItems];
    [self layoutToolbarAnimated:YES];
    if (self.customizePopover.isShown) {
        [self.customizePopover close];
    }
}

- (void)onOpenCustomizePopover:(id)sender {
    (void)sender;
    [self showCustomizePopover];
}

- (void)showCustomizePopover {
    if (self.customizePopover == nil) {
        self.customizePopover = [[NSPopover alloc] init];
        self.customizePopover.behavior = NSPopoverBehaviorTransient;
        self.customizePopover.delegate = self;
    }
    NSViewController *vc = [[NSViewController alloc] init];
    NSArray<NSArray<NSString *> *> *specs = toolbar_customization_specs();
    CGFloat popH = 82.0 + (CGFloat)specs.count * 24.0;
    NSView *v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 236, popH)];
    NSTextField *hdr = [NSTextField labelWithString:@"Customize Toolbar"];
    hdr.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    hdr.frame = NSMakeRect(16, popH - 32.0, 204, 18);
    [v addSubview:hdr];

    CGFloat y = popH - 62.0;
    for (NSArray<NSString *> *sp in specs) {
        NSButton *cb = [NSButton checkboxWithTitle:sp[1] target:self action:@selector(onCustomizeCheckbox:)];
        cb.identifier = sp[0];
        cb.state = [self.hiddenItems containsObject:sp[0]] ? NSControlStateValueOff : NSControlStateValueOn;
        cb.frame = NSMakeRect(16, y, 204, 20);
        [v addSubview:cb];
        y -= 24.0;
    }
    NSButton *rst = [NSButton buttonWithTitle:@"Reset to Default" target:self action:@selector(onResetToolbar:)];
    rst.bezelStyle = NSBezelStyleRounded;
    if (@available(macOS 26.0, *)) {
        rst.bezelStyle = kCpBezelStyleGlass;
        glass_set_border_shape_capsule(rst);
    }
    rst.frame = NSMakeRect(16, 12, 130, 26);
    [v addSubview:rst];
    vc.view = v;
    self.customizePopover.contentViewController = vc;
    NSView *anchor = (!self.moreCap.isHidden) ? self.moreCap : self;
    [self.customizePopover showRelativeToRect:anchor.bounds ofView:anchor preferredEdge:NSRectEdgeMaxY];
}

- (void)refreshStylingIfNeeded {
    BOOL rt = glass_reduce_transparency();
    BOOL hc = glass_increase_contrast();
    if (self.styledOnce
        && self.styledDark == self.darkMode
        && self.styledActive == self.windowActive
        && self.styledRT == rt
        && self.styledHC == hc) {
        return;
    }
    [self refreshStyling];
}

- (void)refreshStyling {
    NSAppearance *ap = self.effectiveAppearance;
    [ap performAsCurrentDrawingAppearance:^{
        BOOL rt = glass_reduce_transparency();
        BOOL hc = glass_increase_contrast();
        BOOL active = self.windowActive;
        self.styledOnce = YES;
        self.styledDark = self.darkMode;
        self.styledActive = active;
        self.styledRT = rt;
        self.styledHC = hc;

        self.titleLabel.textColor = self.darkMode || hc
            ? (active ? NSColor.labelColor : NSColor.secondaryLabelColor)
            : [NSColor colorWithWhite:(active ? 32.0 : 56.0) / 255.0 alpha:1.0];
        NSColor *divider = [[NSColor labelColor] colorWithAlphaComponent:hc ? 0.38 : active ? 0.18 : 0.12];
        self.navDivider.layer.backgroundColor = divider.CGColor;
        self.sortDivider.layer.backgroundColor = divider.CGColor;
        self.actionsDivider.layer.backgroundColor = divider.CGColor;
        self.devDivider.layer.backgroundColor = divider.CGColor;

        NSArray<NSView *> *caps = @[ self.sidebarCap, self.navCap, self.viewModeCap, self.sortCap, self.actionsCap, self.devCap, self.dlSpaceCap, self.moreCap, self.searchCap ];
        for (NSView *cap in caps) {
            style_toolbar_glass(cap, self.darkMode, active, rt, hc);
        }
        [self.viewModeBar refreshStylingDark:self.darkMode active:active reduceTransparency:rt highContrast:hc];
        self.searchField.textColor = active ? NSColor.labelColor : NSColor.secondaryLabelColor;
        [self.sidebarBtn refreshVisual];
        [self.backBtn refreshVisual];
        [self.fwdBtn refreshVisual];
        [self.sortBtn refreshVisual];
        [self.tidyBtn refreshVisual];
        [self.shareBtn refreshVisual];
        [self.tagsBtn refreshVisual];
        [self.termBtn refreshVisual];
        [self.editorBtn refreshVisual];
        [self.dlSpaceBtn refreshVisual];
        [self.moreBtn refreshVisual];
    }];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self refreshStyling];
}

- (void)applyWindowActiveNumber:(NSNumber *)activeNum {
    self.windowActive = [activeNum boolValue];
    [self refreshStyling];
}

- (void)onSearchFocusChanged:(BOOL)focused {
    [self refreshStyling];
    [self layoutToolbarAnimated:YES];
    if (focused) {
        NSString *val = [self.searchField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (val.length > 0) {
            [self updateSearchDropdownForQuery:val];
        }
    } else {
        [self hideSearchDropdown];
    }
}

- (void)hideSearchDropdown {
    if (self.searchDropdown != nil) {
        self.searchDropdown.hidden = YES;
    }
}

- (void)positionSearchDropdown {
    if (self.searchDropdown == nil || self.searchDropdown.hidden || self.window == nil || self.window.contentView == nil) return;
    NSView *root = self.window.contentView;
    NSRect sfInRoot = [root convertRect:self.searchCap.bounds fromView:self.searchCap];
    CGFloat ddW = fmax(276.0, sfInRoot.size.width + 24.0);
    CGFloat ddH = 68.0;
    CGFloat ddX = fmax(8.0, NSMaxX(sfInRoot) - ddW);
    if (ddX + ddW > root.bounds.size.width - 8.0) {
        ddX = fmax(8.0, root.bounds.size.width - ddW - 8.0);
    }
    CGFloat ddY = root.isFlipped ? NSMaxY(sfInRoot) + 5.0 : fmax(8.0, NSMinY(sfInRoot) - ddH - 5.0);
    self.searchDropdown.frame = NSMakeRect(ddX, ddY, ddW, ddH);
}

- (void)updateSearchDropdownForQuery:(NSString *)query {
    if (self.window == nil || self.window.contentView == nil) return;
    NSString *trimmed = [query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || !self.searchField.fieldFocused) {
        [self hideSearchDropdown];
        return;
    }
    if (self.searchDropdown == nil) {
        self.searchDropdown = [[CpSearchDropdownView alloc] initWithOwner:self];
    }
    NSView *root = self.window.contentView;
    if (self.searchDropdown.superview != root) {
        [root addSubview:self.searchDropdown positioned:NSWindowAbove relativeTo:self];
    }
    self.searchDropdown.hidden = NO;
    [self positionSearchDropdown];
    [self.searchDropdown updateQuery:trimmed selectedIndex:self.searchChoiceIndex dark:self.darkMode];
}

- (void)setSearchChoiceHovered:(NSInteger)idx {
    if (idx < 0 || idx > 1 || self.searchChoiceIndex == idx) return;
    self.searchChoiceIndex = idx;
    if (self.searchDropdown != nil && !self.searchDropdown.hidden) {
        NSString *val = [self.searchField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [self.searchDropdown updateQuery:val selectedIndex:self.searchChoiceIndex dark:self.darkMode];
    }
}

- (void)submitSearchWithMode:(int32_t)mode {
    NSString *val = [self.searchField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [self hideSearchDropdown];
    if (val.length == 0) {
        pthread_mutex_lock(&g_glass_lock);
        g_latest_filter_text = @"";
        pthread_mutex_unlock(&g_glass_lock);
        glass_enqueue_event(CP_GLASS_EVT_SEARCH_CLEAR, 0, 0, self.cgWid);
        return;
    }
    pthread_mutex_lock(&g_glass_lock);
    g_latest_filter_text = [val copy];
    pthread_mutex_unlock(&g_glass_lock);
    glass_enqueue_event(CP_GLASS_EVT_SEARCH_SUBMIT, mode, 0, self.cgWid);
    if (self.window != nil) {
        NSView *mv = glass_find_metal_view(self.window.contentView);
        if (mv != nil) {
            [self.window makeFirstResponder:mv];
        } else {
            [self.window makeFirstResponder:nil];
        }
    }
    self.searchField.fieldFocused = NO;
    [self layoutToolbarAnimated:NO];
}

- (void)onSearchEscape {
    [self hideSearchDropdown];
    self.searchChoiceIndex = 0;
    if (self.searchField.stringValue.length > 0) {
        self.syncingFromBlood = YES;
        self.searchField.stringValue = @"";
        self.syncingFromBlood = NO;
    }
    pthread_mutex_lock(&g_glass_lock);
    g_latest_filter_text = @"";
    pthread_mutex_unlock(&g_glass_lock);
    glass_enqueue_event(CP_GLASS_EVT_SEARCH_CLEAR, 0, 0, self.cgWid);
    if (self.window != nil) {
        NSView *mv = glass_find_metal_view(self.window.contentView);
        if (mv != nil) {
            [self.window makeFirstResponder:mv];
        } else {
            [self.window makeFirstResponder:nil];
        }
    }
    self.searchField.fieldFocused = NO;
    [self layoutToolbarAnimated:YES];
}

- (void)focusSearchField {
    if ([self.hiddenItems containsObject:@"search"]) {
        [self.hiddenItems removeObject:@"search"];
        [self saveHiddenItems];
        [self layoutToolbarAnimated:NO];
    }
    if (self.window != nil) {
        [self.window makeFirstResponder:self.searchField];
        self.searchField.fieldFocused = YES;
        [self onSearchFocusChanged:YES];
    }
}

- (void)layout {
    [super layout];
    [self layoutToolbarAnimated:NO];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    if (self.contentRoot != nil) [self layoutToolbarAnimated:NO];
}

- (void)resizeWithOldSuperviewSize:(NSSize)oldSize {
    [super resizeWithOldSuperviewSize:oldSize];
    // A height-only window resize moves the toolbar without changing its size.
    // Re-anchor the sibling dropdown after AppKit applies that new origin.
    [self layoutToolbarAnimated:NO];
}

- (void)layoutToolbarAnimated:(BOOL)animated {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w < 10.0 || h < 10.0) return;

    self.glassContainer.frame = self.bounds;
    self.contentRoot.frame = self.bounds;

    BOOL showSidebar = ![self.hiddenItems containsObject:@"sidebar"];
    BOOL showNav     = ![self.hiddenItems containsObject:@"nav"];
    BOOL showVM      = self.isFolder && ![self.hiddenItems containsObject:@"view_modes"];
    BOOL showSort    = self.isFolder && ![self.hiddenItems containsObject:@"sort"];
    BOOL showActions = self.isFolder && ![self.hiddenItems containsObject:@"actions"];
    BOOL wantDev     = self.isFolder && ![self.hiddenItems containsObject:@"devtools"];
    BOOL showDlSpace = self.isFolder && self.isDownloads && ![self.hiddenItems containsObject:@"dl_space"];
    BOOL showMore    = ![self.hiddenItems containsObject:@"more"];
    BOOL showSearch  = ![self.hiddenItems containsObject:@"search"];

    self.sidebarCap.hidden  = !showSidebar;
    self.navCap.hidden      = !showNav;
    self.viewModeCap.hidden = !showVM;
    self.sortCap.hidden     = !showSort;
    self.actionsCap.hidden  = !showActions;
    self.dlSpaceCap.hidden  = !showDlSpace;
    self.moreCap.hidden     = !showMore;
    self.searchCap.hidden   = !showSearch;

    CGFloat capH = kToolbarCapsuleHeight;
    CGFloat capY = round((h - capH) * 0.5);
    CGFloat gap  = 7.0;

    // Leading edge: clear traffic lights when sidebar is hidden
    CGFloat leftX = self.sidebarHidden ? 84.0 : 12.0;
    if (showSidebar) {
        self.sidebarCap.frame = NSMakeRect(leftX, capY, 34.0, capH);
        leftX += 34.0 + gap;
    }
    if (showNav) {
        self.navCap.frame = NSMakeRect(leftX, capY, 66.0, capH);
        leftX += 66.0 + 12.0;
    }

    // Trailing controls laid out right-to-left
    CGFloat rightX = w - 12.0;

    BOOL searchExpanded = self.searchField.fieldFocused || self.searchField.stringValue.length > 0;
    CGFloat searchW = searchExpanded ? 220.0 : 154.0;
    if (w < 860.0) searchW = searchExpanded ? 176.0 : 124.0;

    CGFloat otherRightNeed = 0.0;
    if (showSearch)  otherRightNeed += searchW + gap;
    if (showMore)    otherRightNeed += 34.0 + gap;
    if (showDlSpace) otherRightNeed += 34.0 + gap;
    if (showActions) otherRightNeed += 68.0 + gap;
    if (showSort)    otherRightNeed += (self.isDownloads ? 70.0 : 36.0) + gap;

    // Terminal & Editor capsule drops out first when the window is narrow.
    CGFloat coreRightNeed = otherRightNeed + (showVM ? (kViewModeCapsuleWidth + gap) : 0.0);
    CGFloat minTitleReserve = 128.0;
    BOOL showDev = wantDev && ((rightX - coreRightNeed - leftX) >= (minTitleReserve + 68.0 + gap));
    self.devCap.hidden = !showDev;

    CGFloat vmW = 0.0;
    if (showVM) {
        CGFloat availForVMAndTitle = rightX - otherRightNeed - (showDev ? (68.0 + gap) : 0.0) - leftX - gap;
        vmW = (availForVMAndTitle < (kViewModeCapsuleWidth + 80.0))
            ? kViewModeCompactWidth
            : kViewModeCapsuleWidth;
    }

    NSRect searchRect = NSZeroRect;
    if (showSearch) {
        rightX -= searchW;
        searchRect = NSMakeRect(rightX, capY, searchW, capH);
        rightX -= gap;
    }
    if (showMore) {
        rightX -= 34.0;
        self.moreCap.frame = NSMakeRect(rightX, capY, 34.0, capH);
        rightX -= gap;
    }
    if (showDlSpace) {
        rightX -= 34.0;
        self.dlSpaceCap.frame = NSMakeRect(rightX, capY, 34.0, capH);
        rightX -= gap;
    }
    if (showDev) {
        rightX -= 68.0;
        self.devCap.frame = NSMakeRect(rightX, capY, 68.0, capH);
        rightX -= gap;
    }
    if (showActions) {
        rightX -= 68.0;
        self.actionsCap.frame = NSMakeRect(rightX, capY, 68.0, capH);
        rightX -= gap;
    }
    if (showSort) {
        BOOL showTidy = self.isDownloads;
        self.sortDivider.hidden = !showTidy;
        self.tidyBtn.hidden = !showTidy;
        CGFloat sw = showTidy ? 70.0 : 36.0;
        rightX -= sw;
        self.sortCap.frame = NSMakeRect(rightX, capY, sw, capH);
        rightX -= gap;
    }
    if (showVM) {
        rightX -= vmW;
        self.viewModeCap.frame = NSMakeRect(rightX, capY, vmW, capH);
        rightX -= gap;
    }

    CGFloat titleW = fmax(40.0, rightX - leftX - 4.0);
    NSRect titleRect = NSMakeRect(leftX, round((h - 20.0) * 0.5), titleW, 20.0);

    if (animated && !self.inLiveResize && showSearch) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.16;
            ctx.allowsImplicitAnimation = YES;
            self.searchCap.animator.frame = searchRect;
            self.titleLabel.animator.frame = titleRect;
        } completionHandler:^{
            [self positionSearchDropdown];
        }];
    } else {
        if (showSearch) self.searchCap.frame = searchRect;
        self.titleLabel.frame = titleRect;
        [self positionSearchDropdown];
    }
}

// ---------- Actions ----------

- (void)onSidebarToggle:(id)sender {
    (void)sender;
    glass_enqueue_event(CP_GLASS_EVT_TOGGLE_SIDEBAR, 0, 0, self.cgWid);
}

- (void)onBack:(id)sender {
    (void)sender;
    if (self.canBack) glass_enqueue_event(CP_GLASS_EVT_NAV_BACK, 0, 0, self.cgWid);
}

- (void)onForward:(id)sender {
    (void)sender;
    if (self.canFwd) glass_enqueue_event(CP_GLASS_EVT_NAV_FWD, 0, 0, self.cgWid);
}

- (void)onViewModeChanged:(CpViewModeBar *)sender {
    int32_t seg = (int32_t)sender.selectedSegment;
    if (seg >= 0 && seg <= 3) {
        self.viewMode = seg;
        glass_enqueue_event(CP_GLASS_EVT_SET_VIEW_MODE, seg, 0, self.cgWid);
    }
}

- (void)onSortMenu:(NSButton *)sender {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Sort"];
    NSArray<NSString *> *keys = @[ @"Name", @"Kind", @"Date Modified", @"Date Added", @"Size" ];
    for (NSInteger i = 0; i < (NSInteger)keys.count; i++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:keys[i] action:@selector(onPickSortKey:) keyEquivalent:@""];
        it.target = self;
        it.tag = i;
        it.state = (self.sortKey == i) ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:it];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *asc = [[NSMenuItem alloc] initWithTitle:@"Ascending" action:@selector(onPickSortOrder:) keyEquivalent:@""];
    asc.target = self;
    asc.tag = 1;
    asc.state = self.sortAsc ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:asc];
    NSMenuItem *desc = [[NSMenuItem alloc] initWithTitle:@"Descending" action:@selector(onPickSortOrder:) keyEquivalent:@""];
    desc.target = self;
    desc.tag = 0;
    desc.state = !self.sortAsc ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:desc];
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, sender.bounds.size.height + 4.0) inView:sender];
}

- (void)onPickSortKey:(NSMenuItem *)sender {
    glass_enqueue_event(CP_GLASS_EVT_SET_SORT_KEY, (int32_t)sender.tag, 0, self.cgWid);
}

- (void)onPickSortOrder:(NSMenuItem *)sender {
    BOOL wantAsc = (sender.tag == 1);
    if (wantAsc != self.sortAsc) {
        glass_enqueue_event(CP_GLASS_EVT_TOGGLE_SORT_ASC, 0, 0, self.cgWid);
    }
}

- (void)onTidyDownloads:(id)sender {
    (void)sender;
    glass_enqueue_event(CP_GLASS_EVT_TIDY_DOWNLOADS, 0, 0, self.cgWid);
}

- (void)onShare:(NSButton *)sender {
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSString *p in self.selectedPaths) {
        if (p.length > 0 && ![p hasPrefix:@"finder://"]) {
            [urls addObject:[NSURL fileURLWithPath:p]];
        }
    }
    if (urls.count == 0) return;
    NSSharingServicePicker *picker = [[NSSharingServicePicker alloc] initWithItems:urls];
    [picker showRelativeToRect:sender.bounds ofView:sender preferredEdge:NSRectEdgeMaxY];
}

- (void)showTagsPopover {
    if (!self.hasSelection) return;
    if (self.tagsPopover == nil) {
        self.tagsPopover = [[NSPopover alloc] init];
        self.tagsPopover.behavior = NSPopoverBehaviorTransient;
        self.tagsPopover.delegate = self;
    }
    NSArray<NSDictionary *> *defs = self.tagDefs;
    NSMutableArray<NSDictionary *> *favs = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *rest = [NSMutableArray array];
    NSMutableSet<NSString *> *knownLower = [NSMutableSet set];
    for (NSDictionary *d in defs) {
        NSString *nm = [d[@"name"] isKindOfClass:[NSString class]] ? d[@"name"] : @"";
        if (nm.length > 0) [knownLower addObject:[nm lowercaseString]];
        if ([d[@"favorite"] boolValue]) [favs addObject:d];
        else [rest addObject:d];
    }
    NSMutableSet<NSString *> *activeLower = [NSMutableSet set];
    for (NSString *at in self.activeTags) {
        NSString *clean = [at stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (clean.length == 0) continue;
        NSString *low = [clean lowercaseString];
        [activeLower addObject:low];
        if (![knownLower containsObject:low]) {
            [knownLower addObject:low];
            [rest addObject:@{ @"name": clean, @"color": @(0), @"favorite": @(NO) }];
        }
    }

    NSViewController *vc = [[NSViewController alloc] init];
    CGFloat rowH = 24.0;
    CGFloat w = 204.0;
    NSInteger sepCount = ((favs.count > 0 && rest.count > 0) ? 1 : 0) + ((favs.count + rest.count > 0) ? 1 : 0);
    CGFloat totalH = 16.0 + 20.0 + (CGFloat)(favs.count + rest.count + 1) * rowH + (CGFloat)sepCount * 9.0;
    if (totalH > 380.0) totalH = 380.0;
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, w, totalH)];
    root.appearance = self.window.appearance;

    NSStackView *stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 2.0;
    stack.edgeInsets = NSEdgeInsetsMake(8.0, 10.0, 8.0, 10.0);
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField *hdr = [NSTextField labelWithString:@"Tags"];
    hdr.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold];
    hdr.textColor = [NSColor secondaryLabelColor];
    [stack addArrangedSubview:hdr];

    void (^addTagBtn)(NSDictionary *) = ^(NSDictionary *d) {
        NSString *nm = [d[@"name"] isKindOfClass:[NSString class]] ? d[@"name"] : @"";
        if (nm.length == 0) return;
        int32_t col = [d[@"color"] intValue];
        BOOL active = [activeLower containsObject:[nm lowercaseString]];
        NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
        row.translatesAutoresizingMaskIntoConstraints = NO;

        NSButton *btn = [NSButton buttonWithTitle:[NSString stringWithFormat:@" %@", nm] target:self action:@selector(onPickTagButton:)];
        btn.identifier = nm;
        btn.bordered = NO;
        btn.alignment = NSTextAlignmentLeft;
        btn.imagePosition = NSImageLeft;
        btn.image = tag_dot_image_for_color(col);
        btn.font = [NSFont systemFontOfSize:12.5 weight:(active ? NSFontWeightMedium : NSFontWeightRegular)];
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:btn];

        if (active) {
            NSTextField *chk = [NSTextField labelWithString:@"✓"];
            chk.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold];
            chk.textColor = [NSColor controlAccentColor];
            chk.translatesAutoresizingMaskIntoConstraints = NO;
            [row addSubview:chk];
            [NSLayoutConstraint activateConstraints:@[
                [chk.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-2.0],
                [chk.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [btn.trailingAnchor constraintLessThanOrEqualToAnchor:chk.leadingAnchor constant:-4.0],
            ]];
        } else {
            [btn.trailingAnchor constraintEqualToAnchor:row.trailingAnchor].active = YES;
        }
        [NSLayoutConstraint activateConstraints:@[
            [btn.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [btn.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [row.widthAnchor constraintEqualToConstant:w - 20.0],
            [row.heightAnchor constraintEqualToConstant:22.0],
        ]];
        [stack addArrangedSubview:row];
    };

    for (NSDictionary *d in favs) addTagBtn(d);
    if (favs.count > 0 && rest.count > 0) {
        NSBox *sep = [[NSBox alloc] initWithFrame:NSZeroRect];
        sep.boxType = NSBoxSeparator;
        sep.translatesAutoresizingMaskIntoConstraints = NO;
        [sep.widthAnchor constraintEqualToConstant:w - 20.0].active = YES;
        [stack addArrangedSubview:sep];
    }
    for (NSDictionary *d in rest) addTagBtn(d);

    if (favs.count + rest.count > 0) {
        NSBox *sep2 = [[NSBox alloc] initWithFrame:NSZeroRect];
        sep2.boxType = NSBoxSeparator;
        sep2.translatesAutoresizingMaskIntoConstraints = NO;
        [sep2.widthAnchor constraintEqualToConstant:w - 20.0].active = YES;
        [stack addArrangedSubview:sep2];
    }

    NSButton *moreBtn = [NSButton buttonWithTitle:@"Tags…" target:self action:@selector(onOpenTagsPopover:)];
    moreBtn.bordered = NO;
    moreBtn.alignment = NSTextAlignmentLeft;
    moreBtn.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    moreBtn.contentTintColor = [NSColor controlAccentColor];
    moreBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [moreBtn.widthAnchor constraintEqualToConstant:w - 20.0].active = YES;
    [stack addArrangedSubview:moreBtn];

    [root addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:root.topAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:root.bottomAnchor],
    ]];

    vc.view = root;
    self.tagsPopover.contentViewController = vc;
    self.tagsPopover.appearance = self.window.appearance;
    NSView *anchor = (!self.tagsBtn.isHidden && !self.actionsCap.isHidden) ? self.tagsBtn : ((!self.moreCap.isHidden) ? self.moreCap : self);
    [self.tagsPopover showRelativeToRect:anchor.bounds ofView:anchor preferredEdge:NSRectEdgeMaxY];
}

- (void)onTagsMenu:(NSButton *)sender {
    (void)sender;
    if (self.tagsPopover != nil && self.tagsPopover.isShown) {
        [self.tagsPopover close];
        return;
    }
    [self showTagsPopover];
}

- (void)onPickTagButton:(NSButton *)sender {
    NSString *nm = sender.identifier ?: @"";
    if (nm.length == 0) return;
    pthread_mutex_lock(&g_glass_lock);
    g_latest_tag_name = [nm copy];
    pthread_mutex_unlock(&g_glass_lock);
    glass_enqueue_event(CP_GLASS_EVT_TOGGLE_TAG, 0, 0, self.cgWid);
    if (self.tagsPopover != nil && self.tagsPopover.isShown) {
        [self.tagsPopover close];
    }
}

- (void)onOpenTagsPopover:(id)sender {
    (void)sender;
    if (self.tagsPopover != nil && self.tagsPopover.isShown) {
        [self.tagsPopover close];
    }
    glass_enqueue_event(CP_GLASS_EVT_OPEN_TAGS_POPOVER, 0, 0, self.cgWid);
}

- (void)onMoreClicked:(NSButton *)sender {
    NSEvent *cur = [NSApp currentEvent];
    BOOL optionHeld = (cur != nil && (cur.modifierFlags & NSEventModifierFlagOption) != 0);
    if (optionHeld) {
        NSMenu *m = [[NSMenu alloc] initWithTitle:@"More"];
        if (self.isFolder) {
            NSMenuItem *sortParent = [[NSMenuItem alloc] initWithTitle:@"Sort & Group" action:nil keyEquivalent:@""];
            NSMenu *sortSub = [[NSMenu alloc] initWithTitle:@"Sort & Group"];
            NSArray<NSString *> *keys = @[ @"Name", @"Kind", @"Date Modified", @"Date Added", @"Size" ];
            for (NSInteger i = 0; i < (NSInteger)keys.count; i++) {
                NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:keys[i] action:@selector(onPickSortKey:) keyEquivalent:@""];
                it.target = self;
                it.tag = i;
                it.state = (self.sortKey == i) ? NSControlStateValueOn : NSControlStateValueOff;
                [sortSub addItem:it];
            }
            [sortSub addItem:[NSMenuItem separatorItem]];
            NSMenuItem *asc = [[NSMenuItem alloc] initWithTitle:@"Ascending" action:@selector(onPickSortOrder:) keyEquivalent:@""];
            asc.target = self;
            asc.tag = 1;
            asc.state = self.sortAsc ? NSControlStateValueOn : NSControlStateValueOff;
            [sortSub addItem:asc];
            NSMenuItem *desc = [[NSMenuItem alloc] initWithTitle:@"Descending" action:@selector(onPickSortOrder:) keyEquivalent:@""];
            desc.target = self;
            desc.tag = 0;
            desc.state = !self.sortAsc ? NSControlStateValueOn : NSControlStateValueOff;
            [sortSub addItem:desc];
            sortParent.submenu = sortSub;
            [m addItem:sortParent];

            if (self.hasSelection) {
                [self addMenu:m title:@"Share…" action:@selector(onMenuShare:)];
                [self addMenu:m title:@"Tags…" action:@selector(onOpenTagsPopover:)];
            }
            [m addItem:[NSMenuItem separatorItem]];
            [self addMenu:m title:(self.termBtn.accessibilityLabel ?: @"Open in Terminal") action:@selector(onOpenTerminal:)];
            [self addMenu:m title:(self.editorBtn.accessibilityLabel ?: @"Open in Editor") action:@selector(onOpenEditor:)];
            if (self.isDownloads) {
                [m addItem:[NSMenuItem separatorItem]];
                NSMenuItem *dlSp = [[NSMenuItem alloc] initWithTitle:@"Storage Overview" action:@selector(onToggleDlSpace:) keyEquivalent:@""];
                dlSp.target = self;
                dlSp.state = self.dlSpaceOpen ? NSControlStateValueOn : NSControlStateValueOff;
                [m addItem:dlSp];
                [self addMenu:m title:@"Tidy Downloads…" action:@selector(onTidyDownloads:)];
            }
            [m addItem:[NSMenuItem separatorItem]];
        }
        [self addMenu:m title:@"New Folder" action:@selector(onMenuNewFolder:)];
        [self addMenu:m title:@"New Workspace…" action:@selector(onMenuNewWorkspace:)];
        [m addItem:[NSMenuItem separatorItem]];
        [self addMenu:m title:@"Toggle Inspector" action:@selector(onMenuInspector:)];
        [self addMenu:m title:@"Show/Hide Hidden Files" action:@selector(onMenuHidden:)];
        [m addItem:[NSMenuItem separatorItem]];
        [self addMenu:m title:@"Customize Toolbar…" action:@selector(onOpenCustomizePopover:)];
        [self addMenu:m title:@"Settings…" action:@selector(onMenuSettings:)];
        extern void cp_import_append_menu_item(NSMenu *menu);
        cp_import_append_menu_item(m);
        [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, sender.bounds.size.height + 4.0) inView:sender];
        return;
    }
    glass_enqueue_event(CP_GLASS_EVT_TOGGLE_LAYOUT_POPOVER, 0, 0, self.cgWid);
}

- (void)addMenu:(NSMenu *)m title:(NSString *)t action:(SEL)act {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:t action:act keyEquivalent:@""];
    it.target = self;
    [m addItem:it];
}
- (void)onMenuShare:(id)s { (void)s; [self onShare:(self.moreBtn ?: self.shareBtn)]; }
- (void)onToggleDlSpace:(id)s { (void)s; glass_enqueue_event(CP_GLASS_EVT_TOGGLE_DL_SPACE, 0, 0, self.cgWid); }
- (void)onMenuNewFolder:(id)s { (void)s; glass_enqueue_event(CP_GLASS_EVT_NEW_FOLDER, 0, 0, self.cgWid); }
- (void)onMenuNewWorkspace:(id)s { (void)s; glass_enqueue_event(CP_GLASS_EVT_NEW_WORKSPACE, 0, 0, self.cgWid); }
- (void)onMenuInspector:(id)s { (void)s; glass_enqueue_event(CP_GLASS_EVT_TOGGLE_INSPECTOR, 0, 0, self.cgWid); }
- (void)onMenuHidden:(id)s { (void)s; glass_enqueue_event(CP_GLASS_EVT_TOGGLE_HIDDEN, 0, 0, self.cgWid); }
- (void)onMenuSettings:(id)s { (void)s; glass_enqueue_event(CP_GLASS_EVT_OPEN_SETTINGS, 0, 0, self.cgWid); }
- (void)onOpenTerminal:(id)s { (void)s; glass_enqueue_event(CP_GLASS_EVT_OPEN_TERMINAL, 0, 0, self.cgWid); }
- (void)onOpenEditor:(id)s { (void)s; glass_enqueue_event(CP_GLASS_EVT_OPEN_EDITOR, 0, 0, self.cgWid); }

- (void)controlTextDidChange:(NSNotification *)obj {
    (void)obj;
    if (self.syncingFromBlood) return;
    NSString *val = self.searchField.stringValue ?: @"";
    NSString *trimmed = [val stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    self.searchChoiceIndex = 0;
    pthread_mutex_lock(&g_glass_lock);
    g_latest_filter_text = [val copy];
    pthread_mutex_unlock(&g_glass_lock);
    if (trimmed.length == 0) {
        [self hideSearchDropdown];
        glass_enqueue_event(CP_GLASS_EVT_SEARCH_CLEAR, 0, 0, self.cgWid);
    } else {
        self.searchField.fieldFocused = YES;
        [self updateSearchDropdownForQuery:trimmed];
        glass_enqueue_event(CP_GLASS_EVT_FILTER_TEXT, 0, 0, self.cgWid);
    }
    [self layoutToolbarAnimated:YES];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    (void)control;
    (void)textView;
    if (commandSelector == @selector(insertNewline:)) {
        NSString *val = [self.searchField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (val.length > 0) {
            [self submitSearchWithMode:(int32_t)self.searchChoiceIndex];
        } else {
            [self onSearchEscape];
        }
        return YES;
    }
    if (commandSelector == @selector(cancelOperation:)) {
        [self onSearchEscape];
        return YES;
    }
    if (commandSelector == @selector(moveDown:)) {
        if (self.searchDropdown != nil && !self.searchDropdown.hidden) {
            [self setSearchChoiceHovered:1];
            return YES;
        }
    }
    if (commandSelector == @selector(moveUp:)) {
        if (self.searchDropdown != nil && !self.searchDropdown.hidden) {
            [self setSearchChoiceHovered:0];
            return YES;
        }
    }
    return NO;
}

- (void)onSearchAction:(NSSearchField *)sender {
    if (self.syncingFromBlood) return;
    NSString *val = [sender.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (val.length == 0) {
        [self hideSearchDropdown];
        pthread_mutex_lock(&g_glass_lock);
        g_latest_filter_text = @"";
        pthread_mutex_unlock(&g_glass_lock);
        glass_enqueue_event(CP_GLASS_EVT_SEARCH_CLEAR, 0, 0, self.cgWid);
    } else {
        [self submitSearchWithMode:(int32_t)self.searchChoiceIndex];
    }
}

- (void)teardownForWindowClose {
    if (self.customizePopover != nil) {
        if (self.customizePopover.isShown) {
            [self.customizePopover close];
        }
        self.customizePopover.delegate = nil;
        self.customizePopover.contentViewController = nil;
        self.customizePopover = nil;
    }
    if (self.tagsPopover != nil) {
        if (self.tagsPopover.isShown) {
            [self.tagsPopover close];
        }
        self.tagsPopover.delegate = nil;
        self.tagsPopover.contentViewController = nil;
        self.tagsPopover = nil;
    }
    NSArray<CpCapsuleButton *> *btns = @[
        self.sidebarBtn, self.backBtn, self.fwdBtn,
        self.sortBtn, self.tidyBtn, self.shareBtn,
        self.tagsBtn, self.termBtn, self.editorBtn, self.dlSpaceBtn, self.moreBtn
    ];
    for (CpCapsuleButton *b in btns) {
        if (b.hoverArea != nil) {
            [b removeTrackingArea:b.hoverArea];
            b.hoverArea = nil;
        }
        b.target = nil;
        b.action = NULL;
    }
    [self.viewModeBar teardown];
    self.viewModeBar = nil;
    if (self.searchField != nil) {
        self.searchField.delegate = nil;
    }
    if (self.searchDropdown != nil) {
        [self.searchDropdown removeFromSuperview];
        self.searchDropdown = nil;
    }
    for (NSView *sub in [[self.contentRoot subviews] copy]) {
        [sub removeFromSuperview];
    }
    [self.glassContainer removeFromSuperview];
    [self removeFromSuperview];
    self.glassContainer = nil;
    self.contentRoot = nil;
    self.sidebarCap = nil;
    self.navCap = nil;
    self.viewModeCap = nil;
    self.sortCap = nil;
    self.actionsCap = nil;
    self.devCap = nil;
    self.dlSpaceCap = nil;
    self.moreCap = nil;
    self.searchCap = nil;
    self.selectedPaths = nil;
    self.activeTags = nil;
}

@end

// ---------- Window Backdrop + Toolbar Sync Entry Points ----------

static CpToolbarView *ensure_toolbar_for_window(NSWindow *win) {
    if (win == nil || win.contentView == nil) return nil;
    if (g_window_toolbars == nil) {
        g_window_toolbars = [NSMapTable weakToStrongObjectsMapTable];
    }
    CpToolbarView *tb = (CpToolbarView *)[g_window_toolbars objectForKey:win];
    if (tb != nil && tb.superview == win.contentView) {
        return tb;
    }
    NSView *root = win.contentView;
    NSView *metal = glass_find_metal_view(root);
    if (metal == nil) return nil;
    CGFloat tbY = root.isFlipped ? 0.0 : NSHeight(root.bounds) - kToolbarHeight;
    tb = [[CpToolbarView alloc] initWithFrame:NSMakeRect(0, tbY, NSWidth(root.bounds), kToolbarHeight)];
    tb.autoresizingMask = NSViewWidthSizable | (root.isFlipped ? NSViewMaxYMargin : NSViewMinYMargin);
    tb.cgWid = (int32_t)win.windowNumber;
    tb.windowActive = win.isKeyWindow;
    [root addSubview:tb positioned:NSWindowAbove relativeTo:metal];
    [g_window_toolbars setObject:tb forKey:win];
    return tb;
}

static void ensure_customize_toolbar_menu_item(void) {
    if (NSApp == nil || NSApp.mainMenu == nil) return;
    NSMenuItem *viewItem = [NSApp.mainMenu itemWithTag:88200];
    if (viewItem == nil || viewItem.submenu == nil) return;
    if ([viewItem.submenu itemWithTag:88290] != nil) return;
    [viewItem.submenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *cust = [[NSMenuItem alloc] initWithTitle:@"Customize Toolbar…"
                                                  action:@selector(onMenuCustomizeToolbar:)
                                           keyEquivalent:@""];
    cust.tag = 88290;
    cust.target = g_glass_appearance_observer;
    [viewItem.submenu addItem:cust];
}

static NSView *glass_find_sidebar_light_tint(NSVisualEffectView *vev) {
    if (vev == nil) return nil;
    for (NSView *sub in vev.subviews) {
        if ([sub.identifier isEqualToString:@"CpSidebarLightTint"]) {
            return sub;
        }
    }
    return nil;
}

static void configure_window_materials(NSWindow *win, BOOL dark, CGFloat sidebarW, BOOL sidebarHidden) {
    ensure_customize_toolbar_menu_item();
    if (g_glass_appearance_observer != nil && !g_glass_kvo_attached) {
        [(CpGlassObserver *)g_glass_appearance_observer ensureAppKvo];
    }
    if (win == nil || win.contentView == nil) return;
        NSAppearance *ap = nil;
    if (g_glass_appearance_mode == 0) {
        if (win.appearance != nil) {
            win.appearance = nil;
        }
        ap = win.effectiveAppearance ?: glass_appearance_for(dark);
    } else {
        ap = glass_appearance_for(g_glass_appearance_mode == 2);
        if (ap != nil && ![win.appearance.name isEqualToString:ap.name]) {
            win.appearance = ap;
        }
    }

    NSView *root = win.contentView;
    BOOL effectiveDark = [[ap bestMatchFromAppearancesWithNames:
                           @[ NSAppearanceNameDarkAqua, NSAppearanceNameAqua ]] isEqualToString:NSAppearanceNameDarkAqua];
    BOOL keyWin = win.isKeyWindow;
    BOOL rt = glass_reduce_transparency();
    BOOL hc = glass_increase_contrast();
    CpToolbarView *cachedTb = (g_window_toolbars != nil) ? (CpToolbarView *)[g_window_toolbars objectForKey:win] : nil;
    if (cachedTb != nil && cachedTb.matStyledOnce
        && cachedTb.matDark == effectiveDark
        && cachedTb.matActive == keyWin
        && cachedTb.matRT == rt
        && cachedTb.matHC == hc
        && fabs(cachedTb.matSidebarW - sidebarW) < 0.25
        && cachedTb.matSidebarHidden == sidebarHidden
        && NSEqualRects(cachedTb.matContentBounds, root.bounds)) {
        return;
    }

    NSVisualEffectView *vev = glass_find_sidebar_vev(root);
    if (vev != nil) {
        // Inherit modern Aqua/DarkAqua (nil appearance) instead of legacy VibrantLight/VibrantDark
        // so macOS 27 Golden Gate renders genuine translucent Liquid Glass behind-window sidebar vibrancy.
        if (vev.appearance != nil) {
            vev.appearance = nil;
        }
        if (vev.material != NSVisualEffectMaterialSidebar) {
            vev.material = NSVisualEffectMaterialSidebar;
        }
        if (vev.blendingMode != NSVisualEffectBlendingModeBehindWindow) {
            vev.blendingMode = NSVisualEffectBlendingModeBehindWindow;
        }
        if (vev.state != NSVisualEffectStateFollowsWindowActiveState) {
            vev.state = NSVisualEffectStateFollowsWindowActiveState;
        }
        CGFloat wantW = sidebarHidden ? 0.0 : sidebarW;
        NSRect wantFrame = NSMakeRect(0.0, 0.0, wantW, root.bounds.size.height);
        vev.autoresizingMask = NSViewHeightSizable;
        if (!NSEqualRects(vev.frame, wantFrame)) {
            vev.frame = wantFrame;
        }
        vev.hidden = sidebarHidden || wantW <= 0.5;

        // Lighten the native material over dark windows without flattening its backdrop.
        NSView *tint = glass_find_sidebar_light_tint(vev);
        if (effectiveDark) {
            if (tint != nil) {
                tint.hidden = YES;
                tint.layer.backgroundColor = NULL;
            }
        } else {
            if (tint == nil) {
                tint = [[NSView alloc] initWithFrame:vev.bounds];
                tint.identifier = @"CpSidebarLightTint";
                tint.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
                tint.wantsLayer = YES;
                [vev addSubview:tint];
            }
            if (!NSEqualRects(tint.frame, vev.bounds)) {
                tint.frame = vev.bounds;
            }
            tint.hidden = vev.hidden;
            if (!tint.hidden) {
                [ap performAsCurrentDrawingAppearance:^{
                    CGFloat alpha = rt ? 1.0 : hc ? 0.84 : keyWin ? 0.66 : 0.74;
                    NSColor *frost = [NSColor.windowBackgroundColor blendedColorWithFraction:0.8
                                                                                     ofColor:NSColor.textBackgroundColor];
                    tint.layer.backgroundColor = [frost colorWithAlphaComponent:alpha].CGColor;
                }];
            }
        }
    }

    NSView *cbg = glass_find_content_bg(root);
    if (cbg != nil) {
        cbg.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        CGFloat wantX = sidebarHidden ? 0.0 : sidebarW;
        NSRect wantCbg = NSMakeRect(wantX, 0.0, fmax(0.0, root.bounds.size.width - wantX), root.bounds.size.height);
        if (!NSEqualRects(cbg.frame, wantCbg)) {
            cbg.frame = wantCbg;
        }
        cbg.layer.backgroundColor = [NSColor colorWithWhite:effectiveDark ? 30.0 / 255.0 : 1.0 alpha:1.0].CGColor;
    }
    if (cachedTb != nil) {
        cachedTb.matStyledOnce = YES;
        cachedTb.matDark = effectiveDark;
        cachedTb.matActive = keyWin;
        cachedTb.matRT = rt;
        cachedTb.matHC = hc;
        cachedTb.matSidebarW = sidebarW;
        cachedTb.matSidebarHidden = sidebarHidden;
        cachedTb.matContentBounds = root.bounds;
    }
}

// ---------- Public C ABI for Blood (`extern service CpGlass`) ----------

int32_t cp_glass_system_is_dark(void) {
    @autoreleasepool {
        if (NSApp != nil && NSApp.appearance == nil) {
            NSAppearance *eff = NSApp.effectiveAppearance;
            if (eff != nil) {
                NSAppearanceName match = [eff bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
                if (match != nil) {
                    return [match isEqualToString:NSAppearanceNameDarkAqua] ? 1 : 0;
                }
            }
        }
        NSString *style = [[NSUserDefaults standardUserDefaults] stringForKey:@"AppleInterfaceStyle"];
        return (style != nil && [style caseInsensitiveCompare:@"Dark"] == NSOrderedSame) ? 1 : 0;
    }
}

int32_t cp_glass_set_appearance_mode(int32_t mode) {
    @autoreleasepool {
        if (mode < 0 || mode > 2) mode = 0;
        g_glass_appearance_mode = mode;
        if (NSApp == nil) return 1;
        NSAppearance *target = (mode == 0) ? nil : glass_appearance_for(mode == 2);
        for (NSWindow *w in NSApp.windows) {
            if (glass_find_metal_view(w.contentView) == nil) continue;
            if (target == nil) {
                if (w.appearance != nil) w.appearance = nil;
            } else if (![w.appearance.name isEqualToString:target.name]) {
                w.appearance = target;
            }
        }
        return 1;
    }
}

int32_t cp_glass_init(void) {
    if (g_glass_inited) return g_glass_pipe[0];
    if (pipe(g_glass_pipe) != 0) {
        g_glass_pipe[0] = -1;
        g_glass_pipe[1] = -1;
        return -1;
    }
    glass_set_nonblock_cloexec(g_glass_pipe[0]);
    glass_set_nonblock_cloexec(g_glass_pipe[1]);

    if (g_glass_appearance_observer == nil) {
        CpGlassObserver *obs = [[CpGlassObserver alloc] init];
        [obs start];
        g_glass_appearance_observer = obs;
    }

    // Resign toolbar search field focus when clicking back into Blood's UiMetalView.
    if (g_glass_mouse_monitor == nil) {
        g_glass_mouse_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown
                                                                      handler:^NSEvent *(NSEvent *event) {
            NSWindow *w = event.window;
            if (w != nil && g_window_toolbars != nil) {
                CpToolbarView *tb = (CpToolbarView *)[g_window_toolbars objectForKey:w];
                if (tb != nil && [w.firstResponder isKindOfClass:[NSView class]]) {
                    NSView *fr = (NSView *)w.firstResponder;
                    if ([fr isDescendantOf:tb]) {
                        NSPoint p = [tb convertPoint:event.locationInWindow fromView:nil];
                        if (!NSPointInRect(p, tb.bounds) || [tb hitTest:[tb.superview convertPoint:event.locationInWindow fromView:nil]] == nil) {
                            NSView *mv = glass_find_metal_view(w.contentView);
                            if (mv != nil) [w makeFirstResponder:mv];
                        }
                    }
                }
            }
            return event;
        }];
    }

    g_glass_inited = YES;
    return g_glass_pipe[0];
}

int32_t cp_glass_poll_event(CpGlassEvent *out) {
    if (out == NULL) return 0;
    out->kind = CP_GLASS_EVT_NONE;
    out->arg1 = 0;
    out->arg2 = 0;
    out->cg_wid = 0;

    if (g_glass_pipe[0] >= 0) {
        uint8_t drain[64];
        while (read(g_glass_pipe[0], drain, sizeof(drain)) > 0) {}
    }

    int32_t has = 0;
    pthread_mutex_lock(&g_glass_lock);
    if (g_glass_head != g_glass_tail) {
        *out = g_glass_queue[g_glass_head];
        g_glass_head = (g_glass_head + 1) % CP_GLASS_QUEUE_CAP;
        has = 1;
    }
    pthread_mutex_unlock(&g_glass_lock);
    return has;
}

int32_t cp_glass_take_filter_text(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSString *s = nil;
        pthread_mutex_lock(&g_glass_lock);
        s = g_latest_filter_text;
        g_latest_filter_text = nil;
        pthread_mutex_unlock(&g_glass_lock);
        if (s == nil) return -1;
        NSData *utf8 = [s dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || out_buf == NULL || utf8.length > out_cap) return 0;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

int32_t cp_glass_sync_window(
    int32_t cg_wid,
    int32_t dark,
    float   sidebar_w,
    int32_t sidebar_hidden,
    int32_t is_folder,
    int32_t is_downloads,
    int32_t dl_space_open,
    int32_t can_back,
    int32_t can_fwd,
    int32_t view_mode,
    int32_t sort_key,
    int32_t sort_asc,
    int32_t layout_popover_open,
    int32_t has_selection,
    int32_t modal_open,
    const uint8_t *title_bytes,
    size_t         title_len,
    const uint8_t *filter_bytes,
    size_t         filter_len,
    const uint8_t *selected_bytes,
    size_t         selected_len,
    const uint8_t *tags_bytes,
    size_t         tags_len
) {
    @autoreleasepool {
        NSWindow *win = glass_find_window(cg_wid);
        if (win == nil || win.contentView == nil) return 0;

        BOOL isDark = (dark != 0);
        BOOL sbHidden = (sidebar_hidden != 0);
        CGFloat sbW = (sidebar_w > 0.0f) ? (CGFloat)sidebar_w : 0.0;

        configure_window_materials(win, isDark, sbW, sbHidden);

        CpToolbarView *tb = ensure_toolbar_for_window(win);
        if (tb == nil) return 1;

        NSView *root = win.contentView;
        CGFloat contentX = sbHidden ? 0.0 : sbW;
        CGFloat tbH = kToolbarHeight;
        CGFloat tbY = [root isFlipped] ? 0.0 : (root.bounds.size.height - tbH);
        NSRect wantFrame = NSMakeRect(contentX, tbY, fmax(0.0, root.bounds.size.width - contentX), tbH);
        BOOL frameChanged = !NSEqualRects(tb.frame, wantFrame);
        if (frameChanged) {
            tb.frame = wantFrame;
        }

        NSString *title = glass_str_from_bytes(title_bytes, title_len);
        NSString *filter = glass_str_from_bytes(filter_bytes, filter_len);
        NSString *selStr = glass_str_from_bytes(selected_bytes, selected_len);
        NSString *tagStr = glass_str_from_bytes(tags_bytes, tags_len);

        BOOL layoutDirty = frameChanged
            || tb.sidebarHidden != sbHidden
            || tb.isFolder != (is_folder != 0)
            || tb.isDownloads != (is_downloads != 0);

        tb.cgWid = (int32_t)win.windowNumber;
        tb.sidebarOffset = contentX;
        tb.sidebarHidden = sbHidden;
        tb.isFolder = (is_folder != 0);
        tb.isDownloads = (is_downloads != 0);
        tb.dlSpaceOpen = (dl_space_open != 0);
        tb.canBack = (can_back != 0);
        tb.canFwd = (can_fwd != 0);
        tb.viewMode = view_mode;
        tb.sortKey = sort_key;
        tb.sortAsc = (sort_asc != 0);
        tb.layoutPopoverOpen = (layout_popover_open != 0);
        tb.hasSelection = (has_selection != 0);
        tb.darkMode = isDark;
        tb.modalOpen = (modal_open != 0);
        tb.windowActive = win.isKeyWindow;

        // Smoothly dim & step aside when a full-window modal scrim is open
        tb.alphaValue = tb.modalOpen ? 0.18 : 1.0;

        tb.sidebarBtn.toolTip = sbHidden ? @"Show Sidebar" : @"Hide Sidebar";
        tb.backBtn.enabled = tb.canBack;
        tb.fwdBtn.enabled = tb.canFwd;
        tb.shareBtn.enabled = tb.hasSelection;
        tb.tagsBtn.enabled = tb.hasSelection;
        tb.dlSpaceBtn.activeSelection = tb.dlSpaceOpen;
        tb.dlSpaceBtn.toolTip = tb.dlSpaceOpen ? @"Hide Storage Overview" : @"Show Storage Overview";
        tb.moreBtn.activeSelection = tb.layoutPopoverOpen;

        if (view_mode >= 0 && view_mode <= 3) {
            BOOL animatePill = tb.hasSyncedViewMode && !tb.viewModeCap.isHidden;
            if (tb.viewModeBar.selectedSegment != view_mode) {
                [tb.viewModeBar setSelectedSegment:view_mode animated:animatePill];
            }
            tb.hasSyncedViewMode = YES;
        }
        if (![tb.titleText isEqualToString:title]) {
            tb.titleText = title;
            tb.titleLabel.stringValue = title;
        }
        if (tb.lastSelStr == nil || ![tb.lastSelStr isEqualToString:selStr]) {
            tb.lastSelStr = selStr;
            tb.selectedPaths = (selStr.length > 0) ? [selStr componentsSeparatedByString:@"\n"] : @[];
        }
        if (tb.lastTagStr == nil || ![tb.lastTagStr isEqualToString:tagStr]) {
            tb.lastTagStr = tagStr;
            if (tagStr.length > 0) {
                tb.activeTags = [NSSet setWithArray:[tagStr componentsSeparatedByString:@","]];
            } else {
                tb.activeTags = [NSSet set];
            }
        }

        // Only push filter text back into NSSearchField when it isn't actively being edited
        if (!tb.searchField.fieldFocused && ![tb.searchField.stringValue isEqualToString:filter]) {
            tb.syncingFromBlood = YES;
            tb.searchField.stringValue = filter;
            tb.syncingFromBlood = NO;
            layoutDirty = YES;
        }

        [tb refreshStylingIfNeeded];
        if (layoutDirty) {
            [tb layoutToolbarAnimated:NO];
        }
        return 1;
    }
}

int32_t cp_glass_focus_search(int32_t cg_wid) {
    @autoreleasepool {
        NSWindow *win = glass_find_window(cg_wid);
        if (win == nil || g_window_toolbars == nil) return 0;
        CpToolbarView *tb = (CpToolbarView *)[g_window_toolbars objectForKey:win];
        if (tb == nil) return 0;
        [tb focusSearchField];
        return 1;
    }
}

int32_t cp_glass_show_sidebar_menu(int32_t cg_wid, float x, float y) {
    @autoreleasepool {
        NSWindow *win = glass_find_window(cg_wid);
        if (win == nil || win.contentView == nil) return 0;
        CpToolbarView *tb = ensure_toolbar_for_window(win);
        NSMenu *m = [[NSMenu alloc] initWithTitle:@"Sidebar"];
        NSMenuItem *nw = [[NSMenuItem alloc] initWithTitle:@"New Workspace…" action:@selector(onMenuNewWorkspace:) keyEquivalent:@""];
        nw.target = tb;
        [m addItem:nw];
        [m addItem:[NSMenuItem separatorItem]];
        NSMenuItem *hs = [[NSMenuItem alloc] initWithTitle:@"Hide Sidebar" action:@selector(onSidebarToggle:) keyEquivalent:@""];
        hs.target = tb;
        [m addItem:hs];
        NSView *mv = glass_find_metal_view(win.contentView);
        if (mv != nil) {
            [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(x, y) inView:mv];
            return 1;
        }
        return 0;
    }
}

int32_t cp_glass_window_is_active(int32_t cg_wid) {
    @autoreleasepool {
        NSWindow *win = glass_find_window(cg_wid);
        if (win == nil) return 1;
        return win.isKeyWindow ? 1 : 0;
    }
}

int32_t cp_glass_customize_toolbar(int32_t cg_wid) {
    @autoreleasepool {
        NSWindow *win = glass_find_window(cg_wid);
        if (win == nil || g_window_toolbars == nil) return 0;
        CpToolbarView *tb = (CpToolbarView *)[g_window_toolbars objectForKey:win];
        if (tb == nil) return 0;
        [tb showCustomizePopover];
        return 1;
    }
}

int32_t cp_glass_set_dev_tooltips(
    int32_t        cg_wid,
    const uint8_t *term_bytes,
    size_t         term_len,
    const uint8_t *ed_bytes,
    size_t         ed_len
) {
    @autoreleasepool {
        NSWindow *win = glass_find_window(cg_wid);
        if (win == nil || g_window_toolbars == nil) return 0;
        CpToolbarView *tb = (CpToolbarView *)[g_window_toolbars objectForKey:win];
        if (tb == nil) return 0;
        NSString *term = (term_bytes != NULL && term_len > 0)
            ? [[NSString alloc] initWithBytes:term_bytes length:term_len encoding:NSUTF8StringEncoding]
            : @"Terminal";
        NSString *ed = (ed_bytes != NULL && ed_len > 0)
            ? [[NSString alloc] initWithBytes:ed_bytes length:ed_len encoding:NSUTF8StringEncoding]
            : @"Editor";
        if (term.length == 0) term = @"Terminal";
        if (ed.length == 0) ed = @"Editor";
        if (tb.lastTermLabel != nil && [tb.lastTermLabel isEqualToString:term]
            && tb.lastEdLabel != nil && [tb.lastEdLabel isEqualToString:ed]) {
            return 1;
        }
        tb.lastTermLabel = term;
        tb.lastEdLabel = ed;
        tb.termBtn.toolTip = [NSString stringWithFormat:@"Open in %@ (⌥⇧⌘T)", term];
        tb.termBtn.accessibilityLabel = [NSString stringWithFormat:@"Open in %@", term];
        tb.editorBtn.toolTip = [NSString stringWithFormat:@"Open in %@ (⌥⇧⌘E)", ed];
        tb.editorBtn.accessibilityLabel = [NSString stringWithFormat:@"Open in %@", ed];
        NSMenu *mainMenu = [NSApp mainMenu];
        NSMenuItem *fileItem = [mainMenu itemWithTag:88100];
        if (fileItem != nil && fileItem.submenu != nil) {
            NSMenuItem *termMenuItem = [fileItem.submenu itemWithTag:88910];
            if (termMenuItem != nil) {
                termMenuItem.title = [NSString stringWithFormat:@"Open in %@", term];
            }
            NSMenuItem *edMenuItem = [fileItem.submenu itemWithTag:88911];
            if (edMenuItem != nil) {
                edMenuItem.title = [NSString stringWithFormat:@"Open in %@", ed];
            }
        }
        return 1;
    }
}

int32_t cp_glass_set_tag_defs(
    int32_t        cg_wid,
    const uint8_t *spec_bytes,
    size_t         spec_len
) {
    @autoreleasepool {
        NSWindow *win = glass_find_window(cg_wid);
        if (win == nil || g_window_toolbars == nil) return 0;
        CpToolbarView *tb = (CpToolbarView *)[g_window_toolbars objectForKey:win];
        if (tb == nil) return 0;
        NSString *spec = glass_str_from_bytes(spec_bytes, spec_len);
        NSMutableArray<NSDictionary *> *defs = [NSMutableArray array];
        if (spec.length > 0) {
            for (NSString *line in [spec componentsSeparatedByString:@"\n"]) {
                if (line.length == 0) continue;
                NSArray<NSString *> *parts = [line componentsSeparatedByString:@"\t"];
                NSString *nm = [parts[0] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (nm.length == 0) continue;
                int32_t col = (parts.count >= 2) ? [parts[1] intValue] : 0;
                BOOL fav = (parts.count >= 3 && [parts[2] intValue] != 0);
                [defs addObject:@{ @"name": nm, @"color": @(col), @"favorite": @(fav) }];
            }
        }
        tb.tagDefs = defs;
        return 1;
    }
}

int32_t cp_glass_take_tag_name(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSString *s = nil;
        pthread_mutex_lock(&g_glass_lock);
        s = g_latest_tag_name;
        g_latest_tag_name = nil;
        pthread_mutex_unlock(&g_glass_lock);
        if (s == nil || s.length == 0) return 0;
        NSData *utf8 = [s dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || out_buf == NULL || utf8.length > out_cap) return -1;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

int32_t cp_glass_show_tags_popover(int32_t cg_wid) {
    @autoreleasepool {
        NSWindow *win = glass_find_window(cg_wid);
        if (win == nil || g_window_toolbars == nil) return 0;
        CpToolbarView *tb = (CpToolbarView *)[g_window_toolbars objectForKey:win];
        if (tb == nil || !tb.hasSelection) return 0;
        [tb showTagsPopover];
        NSWindow *pw = tb.tagsPopover.contentViewController.view.window;
        return (pw != nil) ? (int32_t)pw.windowNumber : 1;
    }
}

int32_t cp_glass_capture_tags_popover_png(int32_t cg_wid, const uint8_t *out_bytes, size_t out_len) {
    @autoreleasepool {
        NSWindow *win = glass_find_window(cg_wid);
        if (win == nil || g_window_toolbars == nil) return 0;
        CpToolbarView *tb = (CpToolbarView *)[g_window_toolbars objectForKey:win];
        if (tb == nil || tb.tagsPopover == nil || !tb.tagsPopover.isShown) return 0;
        NSString *outPath = glass_str_from_bytes(out_bytes, out_len);
        if (outPath.length == 0) return 0;
        NSView *pv = tb.tagsPopover.contentViewController.view;
        NSView *frameView = pv.window.contentView.superview ?: pv;
        if (frameView == nil) return 0;
        [frameView layoutSubtreeIfNeeded];
        [frameView.window displayIfNeeded];
        NSRect b = frameView.bounds;
        if (b.size.width <= 0.0 || b.size.height <= 0.0) return 0;
        NSBitmapImageRep *rep = [frameView bitmapImageRepForCachingDisplayInRect:b];
        if (rep == nil) return 0;
        [frameView cacheDisplayInRect:b toBitmapImageRep:rep];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (png == nil || png.length == 0) return 0;
        return [png writeToFile:outPath atomically:YES] ? 1 : 0;
    }
}
