// Native macOS Quick Look (QLPreviewView), Finder-style Open With (NSMenu + File menu),
// and off-UI-thread Compress for CrimsonPath.
//
// Heavy frameworks (QuickLookUI / Quartz) are loaded lazily on first preview via dlopen()
// so app launch memory footprint is unaffected.

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <malloc/malloc.h>
#include <objc/message.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

enum {
    PREVIEW_EVT_CLOSE = 1,
    PREVIEW_EVT_STEP_PREV = 2,
    PREVIEW_EVT_STEP_NEXT = 3,
    PREVIEW_EVT_OPENWITH_LAUNCHED = 4,
    PREVIEW_EVT_COMPRESS_DONE = 5,
    PREVIEW_EVT_OPEN_IN_EDITOR = 6,
};

typedef struct {
    int32_t kind;
    int32_t job_id;
    int32_t ok;
    char *payload;
    size_t payload_len;
} PreviewEventNode;

#define PREVIEW_EVENT_CAP 128

static int g_preview_pipe[2] = {-1, -1};
static pthread_mutex_t g_preview_mu = PTHREAD_MUTEX_INITIALIZER;
static PreviewEventNode g_preview_queue[PREVIEW_EVENT_CAP];
static int g_preview_q_head = 0;
static int g_preview_q_tail = 0;
static int32_t g_qa_mode = 0;

static void preview_wake_pipe(void) {
    if (g_preview_pipe[1] >= 0) {
        uint8_t b = 1;
        ssize_t _ign = write(g_preview_pipe[1], &b, 1);
        (void)_ign;
    }
}

static void enqueue_preview_event(int32_t kind, int32_t job_id, int32_t ok, NSString *payload) {
    NSData *utf8 = (payload != nil && payload.length > 0)
        ? [payload dataUsingEncoding:NSUTF8StringEncoding]
        : nil;
    char *copy = NULL;
    size_t len = 0;
    if (utf8 != nil && utf8.length > 0) {
        len = utf8.length;
        copy = (char *)malloc(len);
        if (copy != NULL) {
            memcpy(copy, utf8.bytes, len);
        } else {
            len = 0;
        }
    }

    pthread_mutex_lock(&g_preview_mu);
    int next_tail = (g_preview_q_tail + 1) % PREVIEW_EVENT_CAP;
    if (next_tail == g_preview_q_head) {
        free(g_preview_queue[g_preview_q_head].payload);
        g_preview_queue[g_preview_q_head].payload = NULL;
        g_preview_q_head = (g_preview_q_head + 1) % PREVIEW_EVENT_CAP;
    }
    g_preview_queue[g_preview_q_tail].kind = kind;
    g_preview_queue[g_preview_q_tail].job_id = job_id;
    g_preview_queue[g_preview_q_tail].ok = ok;
    g_preview_queue[g_preview_q_tail].payload = copy;
    g_preview_queue[g_preview_q_tail].payload_len = len;
    g_preview_q_tail = next_tail;
    pthread_mutex_unlock(&g_preview_mu);

    preview_wake_pipe();
}

static NSString *preview_nsstring(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static NSArray<NSString *> *preview_split_paths(const uint8_t *bytes, size_t len) {
    NSString *raw = preview_nsstring(bytes, len);
    if (raw.length == 0) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        if (trimmed.length > 0) {
            [out addObject:trimmed];
        }
    }
    return out;
}

static NSView *preview_find_metal_view(NSView *root) {
    if (root == nil) return nil;
    if ([NSStringFromClass([root class]) isEqualToString:@"UiMetalView"]) {
        return root;
    }
    for (NSView *sub in root.subviews) {
        NSView *found = preview_find_metal_view(sub);
        if (found != nil) return found;
    }
    return nil;
}

static NSWindow *preview_find_window(int32_t cg_wid) {
    if (cg_wid > 0) {
        for (NSWindow *w in NSApp.windows) {
            if ((int32_t)w.windowNumber == cg_wid && preview_find_metal_view(w.contentView) != nil) {
                return w;
            }
        }
    }
    NSWindow *kw = NSApp.keyWindow;
    if (kw != nil && preview_find_metal_view(kw.contentView) != nil) return kw;
    for (NSWindow *w in NSApp.windows) {
        if (preview_find_metal_view(w.contentView) != nil) return w;
    }
    return nil;
}

static int32_t preview_write_json_out(id obj, uint8_t *out_buf, size_t out_cap) {
    if (out_buf == NULL || out_cap == 0) return 0;
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:&err];
    if (data == nil || err != nil) return -1;
    size_t n = data.length;
    if (n > out_cap) n = out_cap;
    memcpy(out_buf, data.bytes, n);
    return (int32_t)n;
}

// ============================================================================
// 1. Lazy Quick Look (QLPreviewView) hosting
// ============================================================================

@interface CpQLPreviewItem : NSObject
@property (nonatomic, strong) NSURL *previewItemURL;
@property (nonatomic, copy) NSString *previewItemTitle;
@end

@implementation CpQLPreviewItem
@end

@interface CpQLHostView : NSView
@property (nonatomic, assign) int32_t slot;
@end

@implementation CpQLHostView
- (BOOL)isOpaque {
    return NO;
}
- (NSString *)accessibilityLabel {
    return self.slot == 0 ? @"Quick Look Preview" : @"Inspector Quick Look Preview";
}
- (NSAccessibilityRole)accessibilityRole {
    return NSAccessibilityGroupRole;
}
@end

typedef struct {
    BOOL active;
    int32_t cgWid;
    __strong NSString *path;
    __strong CpQLHostView *hostView;
    __strong NSView *qlView;
    __strong id keyMonitor;
    NSRect logicalRect;
} CpQLSlot;

static CpQLSlot g_ql_slots[2];
static Class g_ql_preview_class = Nil;
static BOOL g_ql_load_attempted = NO;

static Class ensure_ql_preview_class(void) {
    if (g_ql_preview_class != Nil) return g_ql_preview_class;
    if (g_ql_load_attempted) return Nil;
    g_ql_load_attempted = YES;
    dlopen("/System/Library/Frameworks/Quartz.framework/Frameworks/QuickLookUI.framework/QuickLookUI",
           RTLD_LAZY | RTLD_LOCAL);
    g_ql_preview_class = NSClassFromString(@"QLPreviewView");
    if (g_ql_preview_class == Nil) {
        dlopen("/System/Library/Frameworks/Quartz.framework/Quartz", RTLD_LAZY | RTLD_LOCAL);
        g_ql_preview_class = NSClassFromString(@"QLPreviewView");
    }
    return g_ql_preview_class;
}

static void teardown_ql_slot(int slot) {
    if (slot < 0 || slot > 1) return;
    CpQLSlot *s = &g_ql_slots[slot];
    if (slot == 0 && s->keyMonitor != nil) {
        [NSEvent removeMonitor:s->keyMonitor];
        s->keyMonitor = nil;
    }
    NSView *ql = s->qlView;
    CpQLHostView *host = s->hostView;
    NSWindow *win = host.window;

    s->qlView = nil;
    s->hostView = nil;
    s->path = nil;
    s->cgWid = 0;
    s->active = NO;
    s->logicalRect = NSZeroRect;

    if (ql != nil) {
        SEL setItemSel = NSSelectorFromString(@"setPreviewItem:");
        if ([ql respondsToSelector:setItemSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(ql, setItemSel, nil);
        }
        SEL closeSel = NSSelectorFromString(@"close");
        if ([ql respondsToSelector:closeSel]) {
            ((void (*)(id, SEL))objc_msgSend)(ql, closeSel);
        }
        [ql removeFromSuperview];
    }
    if (host != nil) {
        BOOL hadFocus = NO;
        if (win != nil && [win.firstResponder isKindOfClass:[NSView class]]) {
            NSView *fr = (NSView *)win.firstResponder;
            hadFocus = (fr == host || [fr isDescendantOf:host]);
        }
        [host removeFromSuperview];
        if (hadFocus && win != nil) {
            NSView *metal = preview_find_metal_view(win.contentView);
            if (metal != nil) {
                [win makeFirstResponder:metal];
            }
        }
    }
    if (ql != nil || host != nil) {
        malloc_zone_pressure_relief(NULL, 0);
        int checkSlot = slot;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            if (!g_ql_slots[checkSlot].active) {
                malloc_zone_pressure_relief(NULL, 0);
            }
        });
    }
}

static void install_peek_key_monitor(void) {
    if (g_ql_slots[0].keyMonitor != nil) return;
    g_ql_slots[0].keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                                     handler:^NSEvent *(NSEvent *event) {
        if (!g_ql_slots[0].active || g_ql_slots[0].hostView == nil) return event;
        NSWindow *evWin = event.window;
        NSWindow *hostWin = g_ql_slots[0].hostView.window;
        if (evWin != nil && hostWin != nil && evWin != hostWin) return event;
        NSEventModifierFlags mods = event.modifierFlags
            & (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl | NSEventModifierFlagShift);
        unsigned short kc = event.keyCode;
        if (kc == 53) { // Escape
            enqueue_preview_event(PREVIEW_EVT_CLOSE, 0, 1, @"");
            return nil;
        }
        if (mods == 0) {
            if (kc == 49) { // Space
                enqueue_preview_event(PREVIEW_EVT_CLOSE, 0, 1, @"");
                return nil;
            }
            if (kc == 123 || kc == 126) { // Left / Up
                enqueue_preview_event(PREVIEW_EVT_STEP_PREV, 0, 1, @"");
                return nil;
            }
            if (kc == 124 || kc == 125) { // Right / Down
                enqueue_preview_event(PREVIEW_EVT_STEP_NEXT, 0, 1, @"");
                return nil;
            }
        }
        return event;
    }];
}

int32_t cp_preview_ql_show(
    int32_t slot,
    int32_t cg_wid,
    const uint8_t *path_bytes,
    size_t path_len,
    float x,
    float y,
    float w,
    float h,
    int32_t dark
) {
    @autoreleasepool {
        if (slot < 0 || slot > 1) return 0;
        if (w < 20.0f || h < 20.0f) {
            teardown_ql_slot(slot);
            return 0;
        }
        NSString *path = preview_nsstring(path_bytes, path_len);
        if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            teardown_ql_slot(slot);
            return 0;
        }
        NSWindow *win = preview_find_window(cg_wid);
        NSView *metal = (win != nil) ? preview_find_metal_view(win.contentView) : nil;
        if (win == nil || metal == nil || win.contentView == nil) {
            return 0;
        }
        Class qlClass = ensure_ql_preview_class();
        if (qlClass == Nil) {
            return 0;
        }

        // Never play two Quick Look views simultaneously: Space Peek supersedes Inspector.
        if (slot == 0 && g_ql_slots[1].active) {
            teardown_ql_slot(1);
        }

        CpQLSlot *s = &g_ql_slots[slot];
        int32_t actualWid = (int32_t)win.windowNumber;
        if (s->hostView != nil && (s->hostView.superview != win.contentView || s->cgWid != actualWid)) {
            teardown_ql_slot(slot);
        }

        NSRect frame = [metal convertRect:NSMakeRect((CGFloat)x, (CGFloat)y, (CGFloat)w, (CGFloat)h)
                                   toView:win.contentView];
        if (frame.size.width < 10.0 || frame.size.height < 10.0) {
            return 0;
        }

        BOOL created = NO;
        if (s->hostView == nil || s->qlView == nil) {
            CpQLHostView *host = [[CpQLHostView alloc] initWithFrame:frame];
            host.slot = slot;
            host.wantsLayer = YES;
            host.layer.cornerRadius = (slot == 0) ? 8.0 : 7.0;
            host.layer.masksToBounds = YES;
            host.clipsToBounds = YES;

            NSUInteger style = (slot == 0) ? 0 : 1; // Normal vs Compact
            typedef id (*CpQLInitStyleFn)(id __attribute__((ns_consumed)), SEL, NSRect, NSUInteger) __attribute__((ns_returns_retained));
            id qlAlloc = [qlClass alloc];
            id ql = nil;
            SEL initSel = NSSelectorFromString(@"initWithFrame:style:");
            if ([qlAlloc respondsToSelector:initSel]) {
                ql = ((CpQLInitStyleFn)objc_msgSend)(qlAlloc, initSel, host.bounds, style);
            } else {
                ql = [(NSView *)qlAlloc initWithFrame:host.bounds];
            }
            if (ql == nil || ![ql isKindOfClass:[NSView class]]) {
                return 0;
            }
            NSView *qlv = (NSView *)ql;
            qlv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            qlv.frame = host.bounds;

            SEL scwwSel = NSSelectorFromString(@"setShouldCloseWithWindow:");
            if ([qlv respondsToSelector:scwwSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(qlv, scwwSel, NO);
            }
            SEL autoSel = NSSelectorFromString(@"setAutostarts:");
            if ([qlv respondsToSelector:autoSel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(qlv, autoSel, (slot == 0) ? YES : NO);
            }

            [host addSubview:qlv];
            [win.contentView addSubview:host positioned:NSWindowAbove relativeTo:metal];
            s->hostView = host;
            s->qlView = qlv;
            s->cgWid = actualWid;
            s->active = YES;
            created = YES;
        }

        if (dark < 0) {
            s->hostView.appearance = nil;
        } else {
            NSAppearance *app = [NSAppearance appearanceNamed:(dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua)];
            if (app != nil) {
                s->hostView.appearance = app;
            }
        }

        if (!NSEqualRects(s->hostView.frame, frame)) {
            s->hostView.frame = frame;
            s->qlView.frame = s->hostView.bounds;
        }
        s->logicalRect = NSMakeRect((CGFloat)x, (CGFloat)y, (CGFloat)w, (CGFloat)h);

        if (created || s->path == nil || ![s->path isEqualToString:path]) {
            s->path = [path copy];
            CpQLPreviewItem *item = [[CpQLPreviewItem alloc] init];
            item.previewItemURL = [NSURL fileURLWithPath:path];
            item.previewItemTitle = path.lastPathComponent;
            SEL setItemSel = NSSelectorFromString(@"setPreviewItem:");
            if ([s->qlView respondsToSelector:setItemSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(s->qlView, setItemSel, item);
            }
        }

        if (slot == 0) {
            install_peek_key_monitor();
        }
        return 1;
    }
}

int32_t cp_preview_ql_hide(int32_t slot) {
    @autoreleasepool {
        teardown_ql_slot(slot);
        return 1;
    }
}

int32_t cp_preview_ql_debug_state(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSMutableDictionary *root = [NSMutableDictionary dictionary];
        root[@"framework_loaded"] = @((BOOL)(g_ql_preview_class != Nil));
        NSArray<NSString *> *names = @[@"peek", @"inspector"];
        for (int i = 0; i < 2; i++) {
            CpQLSlot *s = &g_ql_slots[i];
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            d[@"active"] = @((BOOL)s->active);
            d[@"path"] = s->path ?: @"";
            d[@"has_ql_view"] = @((BOOL)(s->qlView != nil));
            d[@"in_window"] = @((BOOL)(s->hostView != nil && s->hostView.window != nil));
            d[@"visible"] = @((BOOL)(s->hostView != nil && !s->hostView.isHidden && s->hostView.superview != nil));
            d[@"x"] = @(s->logicalRect.origin.x);
            d[@"y"] = @(s->logicalRect.origin.y);
            d[@"w"] = @(s->logicalRect.size.width);
            d[@"h"] = @(s->logicalRect.size.height);
            if (i == 0) {
                d[@"key_monitor_active"] = @((BOOL)(s->keyMonitor != nil));
            }
            root[names[i]] = d;
        }
        return preview_write_json_out(root, out_buf, out_cap);
    }
}

// ============================================================================
// 2. Native Open With (NSWorkspace + NSMenu + File Menu)
// ============================================================================

@interface CpAppChoice : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, assign) BOOL isDefault;
@end

@implementation CpAppChoice
@end

static NSString *app_canonical_key(NSURL *appURL) {
    if (appURL == nil) return @"";
    NSDictionary *info = (__bridge_transfer NSDictionary *)CFBundleCopyInfoDictionaryForURL((__bridge CFURLRef)appURL);
    if ([info isKindOfClass:[NSDictionary class]]) {
        NSString *bid = info[(__bridge NSString *)kCFBundleIdentifierKey];
        if ([bid isKindOfClass:[NSString class]] && bid.length > 0) {
            return bid.lowercaseString;
        }
    }
    NSString *std = appURL.URLByResolvingSymlinksInPath.URLByStandardizingPath.path;
    return (std ?: appURL.path).lowercaseString;
}

static NSString *app_display_name(NSURL *appURL) {
    if (appURL == nil) return @"";
    NSString *disp = [[NSFileManager defaultManager] displayNameAtPath:appURL.path];
    if (disp.length > 0) {
        if ([disp.lowercaseString hasSuffix:@".app"] && disp.length > 4) {
            return [disp substringToIndex:disp.length - 4];
        }
        return disp;
    }
    return appURL.URLByDeletingPathExtension.lastPathComponent ?: @"";
}

static int app_location_rank(NSURL *appURL) {
    NSString *p = appURL.path ?: @"";
    if ([p hasPrefix:@"/Applications/"]) return 0;
    if ([p hasPrefix:@"/System/Applications/"]) return 1;
    if ([p hasPrefix:@"/System/Library/CoreServices/"]) return 2;
    return 3;
}

static NSArray<CpAppChoice *> *build_openwith_model(
    NSArray<NSURL *> *fileURLs,
    CpAppChoice **outDefault
) {
    if (outDefault != NULL) *outDefault = nil;
    if (fileURLs.count == 0) return @[];

    NSWorkspace *ws = [NSWorkspace sharedWorkspace];

    // Determine common default app across all selected files.
    NSURL *commonDefaultURL = nil;
    NSString *commonDefaultKey = nil;
    BOOL defaultAgreed = YES;
    for (NSURL *furl in fileURLs) {
        NSURL *du = [ws URLForApplicationToOpenURL:furl];
        if (du == nil) {
            defaultAgreed = NO;
            break;
        }
        NSString *dk = app_canonical_key(du);
        if (commonDefaultKey == nil) {
            commonDefaultKey = dk;
            commonDefaultURL = du;
        } else if (![commonDefaultKey isEqualToString:dk]) {
            defaultAgreed = NO;
            break;
        }
    }
    if (!defaultAgreed) {
        commonDefaultURL = nil;
        commonDefaultKey = nil;
    }

    // Intersect candidate apps across all selected files.
    NSMutableDictionary<NSString *, NSURL *> *intersection = nil;
    for (NSURL *furl in fileURLs) {
        NSArray<NSURL *> *cands = [ws URLsForApplicationsToOpenURL:furl];
        NSMutableDictionary<NSString *, NSURL *> *cur = [NSMutableDictionary dictionary];
        for (NSURL *au in cands) {
            if (au == nil || au.path.length == 0) continue;
            NSString *k = app_canonical_key(au);
            if (k.length == 0) continue;
            NSURL *existing = cur[k];
            if (existing == nil || app_location_rank(au) < app_location_rank(existing)) {
                cur[k] = au;
            }
        }
        // Ensure each file's default app is included in its candidate set.
        NSURL *du = [ws URLForApplicationToOpenURL:furl];
        if (du != nil && du.path.length > 0) {
            NSString *dk = app_canonical_key(du);
            if (dk.length > 0) cur[dk] = du;
        }

        if (intersection == nil) {
            intersection = cur;
        } else {
            NSMutableArray<NSString *> *toRemove = [NSMutableArray array];
            for (NSString *k in intersection) {
                if (cur[k] == nil) {
                    [toRemove addObject:k];
                }
            }
            [intersection removeObjectsForKeys:toRemove];
        }
    }

    if (intersection == nil) return @[];

    CpAppChoice *defChoice = nil;
    if (commonDefaultKey != nil && commonDefaultURL != nil) {
        defChoice = [[CpAppChoice alloc] init];
        defChoice.key = commonDefaultKey;
        defChoice.url = commonDefaultURL;
        defChoice.path = commonDefaultURL.path ?: @"";
        defChoice.name = app_display_name(commonDefaultURL);
        defChoice.isDefault = YES;
        if (outDefault != NULL) *outDefault = defChoice;
    }

    NSMutableArray<CpAppChoice *> *others = [NSMutableArray array];
    NSMutableSet<NSString *> *seenNames = [NSMutableSet set];
    if (defChoice != nil && defChoice.name.length > 0) {
        [seenNames addObject:defChoice.name.lowercaseString];
    }

    // Sort keys deterministically before name dedup so /Applications wins consistently.
    NSArray<NSString *> *sortedKeys = [[intersection allKeys] sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        int ra = app_location_rank(intersection[a]);
        int rb = app_location_rank(intersection[b]);
        if (ra != rb) return (ra < rb) ? NSOrderedAscending : NSOrderedDescending;
        return [a compare:b];
    }];

    for (NSString *k in sortedKeys) {
        if (defChoice != nil && [k isEqualToString:defChoice.key]) continue;
        NSURL *au = intersection[k];
        NSString *nm = app_display_name(au);
        if (nm.length == 0) continue;
        NSString *low = nm.lowercaseString;
        if ([seenNames containsObject:low]) continue;
        [seenNames addObject:low];

        CpAppChoice *ch = [[CpAppChoice alloc] init];
        ch.key = k;
        ch.url = au;
        ch.path = au.path ?: @"";
        ch.name = nm;
        ch.isDefault = NO;
        [others addObject:ch];
    }

    [others sortUsingComparator:^NSComparisonResult(CpAppChoice *a, CpAppChoice *b) {
        return [a.name localizedStandardCompare:b.name];
    }];
    return others;
}

static NSImage *app_icon_16pt(NSString *appPath) {
    if (appPath.length == 0) return nil;
    NSImage *ic = [[[NSWorkspace sharedWorkspace] iconForFile:appPath] copy];
    if (ic != nil) {
        [ic setSize:NSMakeSize(16.0, 16.0)];
    }
    return ic;
}

static BOOL is_editor_supported_url(NSURL *u) {
    if (u == nil || u.path.length == 0) return NO;
    BOOL isDir = NO;
    if ([[NSFileManager defaultManager] fileExistsAtPath:u.path isDirectory:&isDir] && isDir) {
        return NO;
    }
    NSString *ext = u.pathExtension.lowercaseString ?: @"";
    static NSSet<NSString *> *kEditorExts = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        kEditorExts = [NSSet setWithArray:@[
            @"md", @"markdown", @"mdx",
            @"txt", @"text", @"log", @"ini", @"conf", @"cfg", @"env", @"gitignore",
            @"xml", @"csv", @"tsv", @"diff", @"patch",
            @"blood", @"rs", @"ts", @"tsx", @"js", @"jsx", @"mjs", @"cjs", @"mts", @"cts",
            @"py", @"py3", @"swift", @"go", @"c", @"h", @"m", @"mm", @"cpp", @"cc", @"cxx",
            @"hpp", @"hxx", @"kt", @"kts", @"java", @"rb", @"php", @"lua", @"zig", @"hs",
            @"ml", @"ex", @"exs", @"erl", @"clj", @"scala", @"r", @"jl",
            @"json", @"jsonc", @"json5", @"toml", @"yaml", @"yml",
            @"sh", @"bash", @"zsh", @"fish", @"ksh",
            @"html", @"htm", @"css", @"scss", @"less", @"sql", @"graphql", @"proto",
            @"cmake", @"nix", @"vim", @"el", @"lisp", @"scm",
        ]];
    });
    if (ext.length > 0 && [kEditorExts containsObject:ext]) {
        return YES;
    }
    NSString *base = u.lastPathComponent.lowercaseString ?: @"";
    if ([base isEqualToString:@"makefile"] || [base isEqualToString:@"dockerfile"] ||
        [base isEqualToString:@"readme"] || [base isEqualToString:@"license"] ||
        [base isEqualToString:@".gitignore"] || [base isEqualToString:@".env"] ||
        [base isEqualToString:@".editorconfig"] || [base isEqualToString:@".zshrc"] ||
        [base isEqualToString:@".bashrc"]) {
        return YES;
    }
    if (ext.length > 0) {
        UTType *ut = [UTType typeWithFilenameExtension:ext];
        if (ut != nil && ([ut conformsToType:UTTypePlainText] || [ut conformsToType:UTTypeSourceCode])) {
            return YES;
        }
    }
    return NO;
}

static BOOL all_urls_editor_supported(NSArray<NSURL *> *fileURLs) {
    if (fileURLs.count == 0) return NO;
    for (NSURL *u in fileURLs) {
        if (!is_editor_supported_url(u)) return NO;
    }
    return YES;
}

static NSImage *crimsonpath_icon_16pt(void) {
    NSImage *ic = [NSApp.applicationIconImage copy];
    if (ic != nil) [ic setSize:NSMakeSize(16.0, 16.0)];
    return ic;
}

// Last recorded launch (used in QA mode so no real app is ever launched).
static int64_t g_last_launch_seq = 0;
static NSString *g_last_launch_kind = @"";
static NSString *g_last_launch_app_name = @"";
static NSString *g_last_launch_app_path = @"";
static NSArray<NSString *> *g_last_launch_files = @[];

static void record_launch(NSString *kind, NSString *appName, NSString *appPath, NSArray<NSURL *> *fileURLs) {
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:fileURLs.count];
    for (NSURL *u in fileURLs) {
        if (u.path.length > 0) [paths addObject:u.path];
    }
    g_last_launch_seq += 1;
    g_last_launch_kind = kind ?: @"";
    g_last_launch_app_name = appName ?: @"";
    g_last_launch_app_path = appPath ?: @"";
    g_last_launch_files = paths;
}

static void perform_openwith_crimsonpath_editor(NSArray<NSURL *> *fileURLs) {
    if (fileURLs.count == 0) return;
    record_launch(@"builtin_editor", @"CrimsonPath Editor", @"crimsonpath://editor", fileURLs);
    NSString *firstPath = fileURLs[0].path ?: @"";
    if (firstPath.length > 0) {
        enqueue_preview_event(PREVIEW_EVT_OPEN_IN_EDITOR, 0, 1, firstPath);
    }
}

static void perform_openwith_launch(NSArray<NSURL *> *fileURLs, NSURL *appURL, NSString *appName) {
    if (fileURLs.count == 0 || appURL == nil) return;
    NSString *nm = (appName.length > 0) ? appName : app_display_name(appURL);
    record_launch(@"app", nm, appURL.path ?: @"", fileURLs);
    if (g_qa_mode != 0) {
        enqueue_preview_event(PREVIEW_EVT_OPENWITH_LAUNCHED, 0, 1,
                              [NSString stringWithFormat:@"Recorded Open With %@", nm]);
        return;
    }
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    [[NSWorkspace sharedWorkspace] openURLs:fileURLs
                       withApplicationAtURL:appURL
                              configuration:cfg
                          completionHandler:nil];
    enqueue_preview_event(PREVIEW_EVT_OPENWITH_LAUNCHED, 0, 1,
                          [NSString stringWithFormat:@"Opened with %@", nm]);
}

static void perform_openwith_app_store(NSArray<NSURL *> *fileURLs) {
    NSString *ext = (fileURLs.count > 0) ? (fileURLs[0].pathExtension ?: @"") : @"";
    record_launch(@"app_store", @"App Store", ext, fileURLs);
    if (g_qa_mode != 0) {
        enqueue_preview_event(PREVIEW_EVT_OPENWITH_LAUNCHED, 0, 1, @"Recorded App Store search");
        return;
    }
    NSString *q = [ext stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]] ?: @"";
    NSString *urlStr = (q.length > 0)
        ? [NSString stringWithFormat:@"macappstore://ax.search.itunes.apple.com/WebObjects/MZSearch.woa/wa/search?q=%@", q]
        : @"macappstore://";
    NSURL *storeURL = [NSURL URLWithString:urlStr];
    if (storeURL != nil) {
        [[NSWorkspace sharedWorkspace] openURL:storeURL];
    }
}

static void perform_openwith_other(NSArray<NSURL *> *fileURLs) {
    record_launch(@"other", @"Other…", @"/Applications", fileURLs);
    if (g_qa_mode != 0) {
        enqueue_preview_event(PREVIEW_EVT_OPENWITH_LAUNCHED, 0, 1, @"Recorded Other… chooser");
        return;
    }
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
    panel.allowedContentTypes = @[UTTypeApplicationBundle];
    panel.allowsMultipleSelection = NO;
    panel.canChooseDirectories = NO;
    panel.canChooseFiles = YES;
    panel.title = @"Choose Application";
    panel.prompt = @"Open";
    [panel beginWithCompletionHandler:^(NSModalResponse resp) {
        if (resp == NSModalResponseOK && panel.URL != nil) {
            perform_openwith_launch(fileURLs, panel.URL, app_display_name(panel.URL));
        }
    }];
}

@interface CpOpenWithTarget : NSObject <NSMenuDelegate>
@property (nonatomic, copy) NSArray<NSString *> *fileMenuPaths;
@end

static CpOpenWithTarget *g_openwith_target = nil;

static void populate_openwith_menu(NSMenu *menu, NSArray<NSURL *> *fileURLs, CpOpenWithTarget *target) {
    [menu removeAllItems];
    [menu setAutoenablesItems:NO];

    CpAppChoice *defChoice = nil;
    NSArray<CpAppChoice *> *others = build_openwith_model(fileURLs, &defChoice);
    BOOL offerBuiltinEditor = all_urls_editor_supported(fileURLs);

    if (defChoice != nil) {
        NSString *title = [NSString stringWithFormat:@"%@ (default)", defChoice.name];
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title
                                                    action:@selector(onPickApp:)
                                             keyEquivalent:@""];
        it.target = target;
        it.image = app_icon_16pt(defChoice.path);
        it.representedObject = @{@"url": defChoice.url, @"name": defChoice.name, @"files": fileURLs};
        it.enabled = YES;
        [menu addItem:it];
        [menu addItem:[NSMenuItem separatorItem]];
    }

    if (offerBuiltinEditor) {
        NSMenuItem *edItem = [[NSMenuItem alloc] initWithTitle:@"CrimsonPath Editor"
                                                        action:@selector(onPickCrimsonPathEditor:)
                                                 keyEquivalent:@""];
        edItem.target = target;
        edItem.image = crimsonpath_icon_16pt();
        edItem.representedObject = fileURLs;
        edItem.enabled = YES;
        [menu addItem:edItem];
    }

    if (others.count > 0) {
        for (CpAppChoice *ch in others) {
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:ch.name
                                                        action:@selector(onPickApp:)
                                                 keyEquivalent:@""];
            it.target = target;
            it.image = app_icon_16pt(ch.path);
            it.representedObject = @{@"url": ch.url, @"name": ch.name, @"files": fileURLs};
            it.enabled = YES;
            [menu addItem:it];
        }
    } else if (defChoice == nil && !offerBuiltinEditor) {
        NSMenuItem *none = [[NSMenuItem alloc] initWithTitle:@"<None>" action:nil keyEquivalent:@""];
        none.enabled = NO;
        [menu addItem:none];
    }

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *store = [[NSMenuItem alloc] initWithTitle:@"App Store…"
                                                   action:@selector(onPickAppStore:)
                                            keyEquivalent:@""];
    store.target = target;
    store.representedObject = fileURLs;
    store.enabled = YES;
    [menu addItem:store];

    NSMenuItem *other = [[NSMenuItem alloc] initWithTitle:@"Other…"
                                                   action:@selector(onPickOther:)
                                            keyEquivalent:@""];
    other.target = target;
    other.representedObject = fileURLs;
    other.enabled = YES;
    [menu addItem:other];
}

@implementation CpOpenWithTarget

- (void)onPickApp:(NSMenuItem *)sender {
    NSDictionary *info = sender.representedObject;
    if (![info isKindOfClass:[NSDictionary class]]) return;
    NSURL *appURL = info[@"url"];
    NSString *name = info[@"name"];
    NSArray<NSURL *> *files = info[@"files"];
    perform_openwith_launch(files, appURL, name);
}

- (void)onPickCrimsonPathEditor:(NSMenuItem *)sender {
    NSArray<NSURL *> *files = sender.representedObject;
    if ([files isKindOfClass:[NSArray class]]) {
        perform_openwith_crimsonpath_editor(files);
    }
}

- (void)onPickAppStore:(NSMenuItem *)sender {
    NSArray<NSURL *> *files = sender.representedObject;
    if ([files isKindOfClass:[NSArray class]]) {
        perform_openwith_app_store(files);
    }
}

- (void)onPickOther:(NSMenuItem *)sender {
    NSArray<NSURL *> *files = sender.representedObject;
    if ([files isKindOfClass:[NSArray class]]) {
        perform_openwith_other(files);
    }
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSString *p in self.fileMenuPaths) {
        if (p.length > 0) [urls addObject:[NSURL fileURLWithPath:p]];
    }
    populate_openwith_menu(menu, urls, self);
}

@end

static CpOpenWithTarget *ensure_openwith_target(void) {
    if (g_openwith_target == nil) {
        g_openwith_target = [[CpOpenWithTarget alloc] init];
        g_openwith_target.fileMenuPaths = @[];
    }
    return g_openwith_target;
}

static NSMenuItem *ensure_file_menu_openwith_item(void) {
    NSMenu *mainMenu = NSApp.mainMenu;
    if (mainMenu == nil) return nil;
    NSMenuItem *fileTop = [mainMenu itemWithTag:88100];
    NSMenu *fileMenu = fileTop.submenu;
    if (fileMenu == nil) {
        for (NSMenuItem *it in mainMenu.itemArray) {
            if ([it.title isEqualToString:@"File"] && it.submenu != nil) {
                fileMenu = it.submenu;
                break;
            }
        }
    }
    if (fileMenu == nil) return nil;

    NSMenuItem *existing = [fileMenu itemWithTag:88150];
    if (existing != nil) return existing;

    CpOpenWithTarget *target = ensure_openwith_target();
    NSMenuItem *owItem = [[NSMenuItem alloc] initWithTitle:@"Open With" action:nil keyEquivalent:@""];
    owItem.tag = 88150;
    NSMenu *sub = [[NSMenu alloc] initWithTitle:@"Open With"];
    sub.delegate = target;
    sub.autoenablesItems = NO;
    owItem.submenu = sub;

    // Place before "Tidy Downloads…" / "Peek" section, or at end of File menu.
    NSInteger insertAt = fileMenu.numberOfItems;
    for (NSInteger i = 0; i < fileMenu.numberOfItems; i++) {
        NSMenuItem *mi = [fileMenu itemAtIndex:i];
        if ([mi.title hasPrefix:@"Tidy Downloads"] || [mi.title isEqualToString:@"Peek"]) {
            insertAt = i;
            break;
        }
    }
    [fileMenu insertItem:owItem atIndex:insertAt];
    return owItem;
}

int32_t cp_preview_openwith_sync_file_menu(
    const uint8_t *paths_bytes,
    size_t paths_len,
    int32_t enabled
) {
    @autoreleasepool {
        CpOpenWithTarget *target = ensure_openwith_target();
        target.fileMenuPaths = preview_split_paths(paths_bytes, paths_len);
        NSMenuItem *owItem = ensure_file_menu_openwith_item();
        if (owItem == nil) return 0;
        owItem.enabled = (enabled != 0 && target.fileMenuPaths.count > 0);
        return 1;
    }
}

int32_t cp_preview_openwith_popup(
    int32_t cg_wid,
    const uint8_t *paths_bytes,
    size_t paths_len,
    float x,
    float y
) {
    @autoreleasepool {
        NSArray<NSString *> *paths = preview_split_paths(paths_bytes, paths_len);
        if (paths.count == 0) return 0;
        NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:paths.count];
        for (NSString *p in paths) {
            [urls addObject:[NSURL fileURLWithPath:p]];
        }
        CpOpenWithTarget *target = ensure_openwith_target();
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Open With"];
        populate_openwith_menu(menu, urls, target);

        if (g_qa_mode != 0) {
            return (int32_t)menu.numberOfItems;
        }

        NSWindow *win = preview_find_window(cg_wid);
        NSView *metal = (win != nil) ? preview_find_metal_view(win.contentView) : nil;
        if (metal == nil) return 0;
        NSPoint loc = NSMakePoint((CGFloat)x, (CGFloat)y);
        [menu popUpMenuPositioningItem:nil atLocation:loc inView:metal];
        return 1;
    }
}

int32_t cp_preview_openwith_model_json(
    const uint8_t *paths_bytes,
    size_t paths_len,
    uint8_t *out_buf,
    size_t out_cap
) {
    @autoreleasepool {
        NSArray<NSString *> *paths = preview_split_paths(paths_bytes, paths_len);
        NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:paths.count];
        for (NSString *p in paths) {
            [urls addObject:[NSURL fileURLWithPath:p]];
        }
        CpAppChoice *defChoice = nil;
        NSArray<CpAppChoice *> *others = build_openwith_model(urls, &defChoice);

        NSMutableArray<NSDictionary *> *appsArr = [NSMutableArray array];
        if (defChoice != nil) {
            NSImage *ic = app_icon_16pt(defChoice.path);
            [appsArr addObject:@{
                @"name": defChoice.name ?: @"",
                @"path": defChoice.path ?: @"",
                @"label": [NSString stringWithFormat:@"%@ (default)", defChoice.name ?: @""],
                @"is_default": @YES,
                @"icon_pt": @(ic != nil ? ic.size.width : 0.0),
            }];
        }
        if (all_urls_editor_supported(urls)) {
            [appsArr addObject:@{
                @"name": @"CrimsonPath Editor",
                @"path": @"crimsonpath://editor",
                @"label": @"CrimsonPath Editor",
                @"is_default": @NO,
                @"icon_pt": @(16.0),
            }];
        }
        for (CpAppChoice *ch in others) {
            NSImage *ic = app_icon_16pt(ch.path);
            [appsArr addObject:@{
                @"name": ch.name ?: @"",
                @"path": ch.path ?: @"",
                @"label": ch.name ?: @"",
                @"is_default": @NO,
                @"icon_pt": @(ic != nil ? ic.size.width : 0.0),
            }];
        }

        NSMenuItem *fmItem = ensure_file_menu_openwith_item();
        NSMutableDictionary *res = [NSMutableDictionary dictionary];
        res[@"paths"] = paths;
        if (defChoice != nil) {
            res[@"default_app"] = @{
                @"name": defChoice.name ?: @"",
                @"path": defChoice.path ?: @"",
                @"label": [NSString stringWithFormat:@"%@ (default)", defChoice.name ?: @""],
            };
        } else {
            res[@"default_app"] = [NSNull null];
        }
        res[@"apps"] = appsArr;
        res[@"has_app_store"] = @YES;
        res[@"has_other"] = @YES;
        res[@"file_menu_present"] = @((BOOL)(fmItem != nil));
        res[@"file_menu_enabled"] = @((BOOL)(fmItem != nil && fmItem.enabled));

        return preview_write_json_out(res, out_buf, out_cap);
    }
}

int32_t cp_preview_openwith_launch(
    const uint8_t *paths_bytes,
    size_t paths_len,
    const uint8_t *app_bytes,
    size_t app_len,
    int32_t kind
) {
    @autoreleasepool {
        NSArray<NSString *> *paths = preview_split_paths(paths_bytes, paths_len);
        if (paths.count == 0) return 0;
        NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:paths.count];
        for (NSString *p in paths) {
            [urls addObject:[NSURL fileURLWithPath:p]];
        }
        if (kind == 1) {
            perform_openwith_app_store(urls);
            return 1;
        }
        if (kind == 2) {
            perform_openwith_other(urls);
            return 1;
        }

        NSString *spec = preview_nsstring(app_bytes, app_len);
        if ([spec caseInsensitiveCompare:@"CrimsonPath Editor"] == NSOrderedSame ||
            [spec isEqualToString:@"crimsonpath://editor"]) {
            if (!all_urls_editor_supported(urls)) return 0;
            perform_openwith_crimsonpath_editor(urls);
            return 1;
        }
        CpAppChoice *defChoice = nil;
        NSArray<CpAppChoice *> *others = build_openwith_model(urls, &defChoice);

        NSURL *chosenURL = nil;
        NSString *chosenName = nil;

        if (spec.length == 0 && defChoice != nil) {
            chosenURL = defChoice.url;
            chosenName = defChoice.name;
        } else if ([spec hasPrefix:@"/"] && [spec.lowercaseString hasSuffix:@".app"]) {
            BOOL isDir = NO;
            if ([[NSFileManager defaultManager] fileExistsAtPath:spec isDirectory:&isDir] && isDir) {
                chosenURL = [NSURL fileURLWithPath:spec];
                chosenName = app_display_name(chosenURL);
            }
        } else if (defChoice != nil && [defChoice.name caseInsensitiveCompare:spec] == NSOrderedSame) {
            chosenURL = defChoice.url;
            chosenName = defChoice.name;
        } else {
            for (CpAppChoice *ch in others) {
                if ([ch.name caseInsensitiveCompare:spec] == NSOrderedSame ||
                    [ch.path isEqualToString:spec]) {
                    chosenURL = ch.url;
                    chosenName = ch.name;
                    break;
                }
            }
        }
        if (chosenURL == nil) return 0;
        perform_openwith_launch(urls, chosenURL, chosenName);
        return 1;
    }
}

int32_t cp_preview_openwith_last_launch_json(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSDictionary *d = @{
            @"seq": @(g_last_launch_seq),
            @"kind": g_last_launch_kind ?: @"",
            @"app_name": g_last_launch_app_name ?: @"",
            @"app_path": g_last_launch_app_path ?: @"",
            @"files": g_last_launch_files ?: @[],
        };
        return preview_write_json_out(d, out_buf, out_cap);
    }
}

// ============================================================================
// 3. Background Compress (off the UI thread, never overwriting)
// ============================================================================

static dispatch_queue_t g_compress_queue = nil;

static dispatch_queue_t ensure_compress_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        g_compress_queue = dispatch_queue_create("com.crimsonpath.compress", attr);
    });
    return g_compress_queue;
}

static BOOL publish_zip_no_overwrite(NSString *tmpPath, NSString *desiredDest, NSString **outActual) {
    NSString *parent = desiredDest.stringByDeletingLastPathComponent;
    NSString *fileName = desiredDest.lastPathComponent;
    NSString *stem = [fileName.lowercaseString hasSuffix:@".zip"]
        ? [fileName substringToIndex:fileName.length - 4]
        : fileName;

    const char *srcC = tmpPath.fileSystemRepresentation;
    for (int attempt = 0; attempt < 1000; attempt++) {
        NSString *candidate = (attempt == 0)
            ? desiredDest
            : [parent stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ %d.zip", stem, attempt + 1]];
        const char *dstC = candidate.fileSystemRepresentation;
        if (renamex_np(srcC, dstC, RENAME_EXCL) == 0) {
            if (outActual != NULL) *outActual = candidate;
            return YES;
        }
        if (errno != EEXIST) {
            return NO;
        }
    }
    return NO;
}

int32_t cp_preview_compress_start(
    int32_t job_id,
    const uint8_t *paths_bytes,
    size_t paths_len,
    const uint8_t *dest_bytes,
    size_t dest_len
) {
    @autoreleasepool {
        NSArray<NSString *> *paths = preview_split_paths(paths_bytes, paths_len);
        NSString *destZip = preview_nsstring(dest_bytes, dest_len);
        if (paths.count == 0 || destZip.length == 0) return 0;

        dispatch_queue_t q = ensure_compress_queue();
        dispatch_async(q, ^{
            @autoreleasepool {
                NSString *parent = destZip.stringByDeletingLastPathComponent;
                NSString *stageTmpl = [parent stringByAppendingPathComponent:@".cp-compress-XXXXXX"];
                char *tmplBuf = strdup(stageTmpl.fileSystemRepresentation);
                if (tmplBuf == NULL) {
                    enqueue_preview_event(PREVIEW_EVT_COMPRESS_DONE, job_id, 0, @"Out of memory");
                    return;
                }
                char *stageDirC = mkdtemp(tmplBuf);
                if (stageDirC == NULL) {
                    free(tmplBuf);
                    enqueue_preview_event(PREVIEW_EVT_COMPRESS_DONE, job_id, 0, @"Could not create staging directory");
                    return;
                }
                (void)chmod(stageDirC, 0700);
                NSString *stageDir = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:stageDirC length:strlen(stageDirC)];
                free(tmplBuf);
                NSString *tmpPath = [stageDir stringByAppendingPathComponent:@"archive.zip"];

                NSTask *task = [[NSTask alloc] init];
                NSPipe *errPipe = [NSPipe pipe];
                task.standardError = errPipe;
                task.standardOutput = [NSFileHandle fileHandleWithNullDevice];

                if (paths.count == 1) {
                    struct stat st;
                    BOOL hasStat = (lstat(paths[0].fileSystemRepresentation, &st) == 0);
                    BOOL isSymlink = hasStat && S_ISLNK(st.st_mode);
                    BOOL isDir = hasStat && S_ISDIR(st.st_mode);
                    if (isSymlink) {
                        NSString *itemParent = paths[0].stringByDeletingLastPathComponent;
                        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/zip"];
                        task.currentDirectoryURL = [NSURL fileURLWithPath:(itemParent.length > 0 ? itemParent : parent)];
                        NSString *rel = paths[0].lastPathComponent;
                        if ([rel hasPrefix:@"-"]) rel = [@"./" stringByAppendingString:rel];
                        task.arguments = @[@"-r", @"-y", @"-q", @"--", tmpPath, rel];
                    } else {
                        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
                        NSString *srcPath = paths[0];
                        if ([srcPath hasPrefix:@"-"]) srcPath = [@"./" stringByAppendingString:srcPath];
                        if (isDir) {
                            task.arguments = @[@"-c", @"-k", @"--sequesterRsrc", @"--keepParent", srcPath, tmpPath];
                        } else {
                            task.arguments = @[@"-c", @"-k", @"--sequesterRsrc", srcPath, tmpPath];
                        }
                    }
                } else {
                    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/zip"];
                    task.currentDirectoryURL = [NSURL fileURLWithPath:parent];
                    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObjects:@"-r", @"-y", @"-q", @"--", tmpPath, nil];
                    NSString *prefix = [parent hasSuffix:@"/"] ? parent : [parent stringByAppendingString:@"/"];
                    for (NSString *p in paths) {
                        NSString *rel = [p hasPrefix:prefix] ? [p substringFromIndex:prefix.length] : p;
                        if ([rel hasPrefix:@"-"]) {
                            rel = [@"./" stringByAppendingString:rel];
                        }
                        [args addObject:rel];
                    }
                    task.arguments = args;
                }

                NSError *launchErr = nil;
                if (![task launchAndReturnError:&launchErr]) {
                    unlink(tmpPath.fileSystemRepresentation);
                    rmdir(stageDir.fileSystemRepresentation);
                    enqueue_preview_event(PREVIEW_EVT_COMPRESS_DONE, job_id, 0,
                                          launchErr.localizedDescription ?: @"Could not launch archiver");
                    return;
                }

                // Close parent write-end and drain stderr concurrently before waitUntilExit
                // so verbose archiver stderr (>64 KiB pipe buffer) can never deadlock the child.
                [[errPipe fileHandleForWriting] closeFile];
                __block NSData *errData = nil;
                dispatch_group_t errGrp = dispatch_group_create();
                dispatch_group_async(errGrp, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    errData = [[errPipe fileHandleForReading] readDataToEndOfFile];
                });

                [task waitUntilExit];
                dispatch_group_wait(errGrp, DISPATCH_TIME_FOREVER);

                if (task.terminationStatus != 0) {
                    NSString *errMsg = errData != nil
                        ? [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding]
                        : @"";
                    errMsg = [errMsg stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    unlink(tmpPath.fileSystemRepresentation);
                    rmdir(stageDir.fileSystemRepresentation);
                    enqueue_preview_event(PREVIEW_EVT_COMPRESS_DONE, job_id, 0,
                                          (errMsg.length > 0) ? errMsg : @"Compression failed");
                    return;
                }

                NSString *actualDest = nil;
                BOOL ok = publish_zip_no_overwrite(tmpPath, destZip, &actualDest);
                if (!ok) {
                    unlink(tmpPath.fileSystemRepresentation);
                    rmdir(stageDir.fileSystemRepresentation);
                    enqueue_preview_event(PREVIEW_EVT_COMPRESS_DONE, job_id, 0, @"Could not finalize archive");
                    return;
                }
                rmdir(stageDir.fileSystemRepresentation);

                enqueue_preview_event(PREVIEW_EVT_COMPRESS_DONE, job_id, 1, actualDest);
            }
        });
        return 1;
    }
}

// ============================================================================
// 4. Bridge lifecycle & polling
// ============================================================================

int32_t cp_preview_init(void) {
    if (g_preview_pipe[0] >= 0) return g_preview_pipe[0];
    if (pipe(g_preview_pipe) != 0) {
        g_preview_pipe[0] = -1;
        g_preview_pipe[1] = -1;
        return -1;
    }
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(g_preview_pipe[i], F_GETFL, 0);
        if (fl >= 0) fcntl(g_preview_pipe[i], F_SETFL, fl | O_NONBLOCK);
        fcntl(g_preview_pipe[i], F_SETFD, FD_CLOEXEC);
    }
    return g_preview_pipe[0];
}

int32_t cp_preview_set_qa_mode(int32_t enabled) {
    g_qa_mode = (enabled != 0) ? 1 : 0;
    return 1;
}

int32_t cp_preview_has_pending_event(void) {
    if (g_preview_pipe[0] >= 0) {
        uint8_t drain[64];
        while (read(g_preview_pipe[0], drain, sizeof(drain)) > 0) {}
    }
    pthread_mutex_lock(&g_preview_mu);
    int32_t has = (g_preview_q_head != g_preview_q_tail) ? 1 : 0;
    pthread_mutex_unlock(&g_preview_mu);
    return has;
}

int32_t cp_preview_poll_event(
    int32_t *out_kind,
    int32_t *out_job_id,
    int32_t *out_ok,
    uint8_t *out_buf,
    size_t out_cap
) {
    if (g_preview_pipe[0] >= 0) {
        uint8_t drain[64];
        while (read(g_preview_pipe[0], drain, sizeof(drain)) > 0) {}
    }

    pthread_mutex_lock(&g_preview_mu);
    if (g_preview_q_head == g_preview_q_tail) {
        pthread_mutex_unlock(&g_preview_mu);
        return -1;
    }
    PreviewEventNode ev = g_preview_queue[g_preview_q_head];
    g_preview_queue[g_preview_q_head].payload = NULL;
    g_preview_queue[g_preview_q_head].payload_len = 0;
    g_preview_q_head = (g_preview_q_head + 1) % PREVIEW_EVENT_CAP;
    pthread_mutex_unlock(&g_preview_mu);

    if (out_kind != NULL) *out_kind = ev.kind;
    if (out_job_id != NULL) *out_job_id = ev.job_id;
    if (out_ok != NULL) *out_ok = ev.ok;

    size_t n = 0;
    if (ev.payload != NULL && ev.payload_len > 0 && out_buf != NULL && out_cap > 0) {
        n = (ev.payload_len < out_cap) ? ev.payload_len : out_cap;
        memcpy(out_buf, ev.payload, n);
    }
    free(ev.payload);
    return (int32_t)n;
}
