#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

// Provided by cp_macos.m / Blood UI shell / drag.blood
extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);
extern void cp_macos_enqueue_drag_wake(int32_t cg_wid);
__attribute__((weak)) extern void cp_drag_pump_cb(uint64_t box_id);

enum {
    DRAG_UI_MOVE   = 3,
    DRAG_UI_DOWN   = 4,
    DRAG_UI_UP     = 5,
    DRAG_UI_LEFT   = 0,
    DRAG_UI_CTRL   = 8,
};

// Target kinds synced from Blood
enum {
    TARGET_NONE         = 0,
    TARGET_FOLDER_ROW   = 1,
    TARGET_FOLDER_CARD  = 2,
    TARGET_SIDEBAR_ITEM = 3,
    TARGET_TAB          = 4,
    TARGET_BREADCRUMB   = 5,
    TARGET_PANE_BG      = 6,
    TARGET_FAV_SECTION   = 7,
    TARGET_PATH_BAR_JUMP = 9,
};

// Drop operation kinds delivered to Blood
enum {
    DROP_OP_NONE       = 0,
    DROP_OP_MOVE       = 1,
    DROP_OP_COPY       = 2,
    DROP_OP_ALIAS      = 3,
    DROP_OP_TRASH      = 4,
    DROP_OP_JUMP_PATH  = 6,
};

// Action kinds delivered to Blood
enum {
    DRAG_ACT_NONE           = 0,
    DRAG_ACT_DROP_FILES     = 1,
    DRAG_ACT_FAV_REORDER    = 2,
    DRAG_ACT_FAV_INSERT     = 3,
    DRAG_ACT_FAV_REMOVE     = 4,
    DRAG_ACT_SPRING_OPEN    = 5,
    DRAG_ACT_ACTIVATE_TAB   = 6,
    DRAG_ACT_AUTOSCROLL     = 7,
    DRAG_ACT_CANCEL         = 8,
    DRAG_ACT_EXTERNAL_MOVED = 9,
};

// Highlight render modes for CpDragOverlayView
enum {
    HL_NONE          = 0,
    HL_VALID_ROW     = 1,
    HL_VALID_PANE    = 2,
    HL_INSERT_LINE   = 3,
    HL_INVALID       = 4,
};

static NSPasteboardType const kCpFavoriteDragType = @"com.crimsonpath.favorite-path";

// ---- Data models -----------------------------------------------------------------------------

@interface CpDropTarget : NSObject
@property (nonatomic, assign) int32_t kind;
@property (nonatomic, assign) NSRect rect;
@property (nonatomic, assign) CGFloat radius;
@property (nonatomic, assign) int32_t paneIdx;
@property (nonatomic, assign) uint64_t tabId;
@property (nonatomic, assign) int32_t favIdx;
@property (nonatomic, assign) BOOL canSpringLoad;
@property (nonatomic, copy) NSString *path;
@end

@implementation CpDropTarget
@end

@interface CpScrollZone : NSObject
@property (nonatomic, assign) int32_t paneIdx;
@property (nonatomic, assign) NSRect rect;
@end

@implementation CpScrollZone
@end

@interface CpWindowDragMap : NSObject
@property (nonatomic, assign) int32_t cgWid;
@property (nonatomic, strong) NSMutableArray<CpDropTarget *> *targets;
@property (nonatomic, strong) NSMutableArray<CpScrollZone *> *scrollZones;
@property (nonatomic, assign) NSRect sidebarRect;
@property (nonatomic, assign) NSRect favSectionRect;
@property (nonatomic, assign) uint64_t activeTabId;
@end

@implementation CpWindowDragMap
- (instancetype)init {
    self = [super init];
    if (self) {
        _targets = [NSMutableArray array];
        _scrollZones = [NSMutableArray array];
        _sidebarRect = NSZeroRect;
        _favSectionRect = NSZeroRect;
    }
    return self;
}
@end

@interface CpDragAction : NSObject
@property (nonatomic, assign) int32_t kind;
@property (nonatomic, assign) int32_t cgWid;
@property (nonatomic, assign) int32_t op;
@property (nonatomic, assign) int32_t i1;
@property (nonatomic, assign) int32_t i2;
@property (nonatomic, assign) uint64_t u1;
@property (nonatomic, assign) float f1;
@property (nonatomic, assign) float f2;
@property (nonatomic, assign) float f3;
@property (nonatomic, copy) NSString *target;
@property (nonatomic, copy) NSString *paths;
@end

@implementation CpDragAction
@end

// ---- Overlay NSView (draws native accent destination highlights above UiMetalView) ------------

@interface CpDragOverlayView : NSView
@property (nonatomic, assign) int32_t hlMode;
@property (nonatomic, assign) NSRect hlRect;
@property (nonatomic, assign) CGFloat hlRadius;
@property (nonatomic, assign) CGFloat insertY;
@property (nonatomic, assign) CGFloat insertX;
@property (nonatomic, assign) CGFloat insertW;
@property (nonatomic, assign) BOOL flashStrong;
@property (nonatomic, copy) NSString *hlPath;
@property (nonatomic, assign) int32_t hlTargetKind;
@property (nonatomic, assign) int32_t hlInsertIdx;
@property (nonatomic, assign) NSDragOperation lastDragOp;
@end

@implementation CpDragOverlayView

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)isOpaque {
    return NO;
}

- (NSView *)hitTest:(NSPoint)point {
    (void)point;
    // Never intercept mouse or drag events; UiMetalView handles all input & NSDraggingDestination.
    return nil;
}

- (void)clearHighlight {
    BOOL had = (self.hlMode != HL_NONE);
    self.hlMode = HL_NONE;
    self.hlRect = NSZeroRect;
    self.hlPath = @"";
    self.hlTargetKind = TARGET_NONE;
    self.hlInsertIdx = -1;
    self.flashStrong = NO;
    self.lastDragOp = NSDragOperationNone;
    self.hidden = YES;
    if (had) {
        [self setNeedsDisplay:YES];
    }
}

- (void)showValidRect:(NSRect)r radius:(CGFloat)rad isPane:(BOOL)isPane path:(NSString *)path targetKind:(int32_t)tk op:(NSDragOperation)op {
    self.hlMode = isPane ? HL_VALID_PANE : HL_VALID_ROW;
    self.hlRect = r;
    self.hlRadius = rad;
    self.hlPath = path ?: @"";
    self.hlTargetKind = tk;
    self.hlInsertIdx = -1;
    self.lastDragOp = op;
    self.hidden = NO;
    [self setNeedsDisplay:YES];
}

- (void)showInvalidRect:(NSRect)r radius:(CGFloat)rad path:(NSString *)path targetKind:(int32_t)tk {
    self.hlMode = HL_INVALID;
    self.hlRect = r;
    self.hlRadius = rad;
    self.hlPath = path ?: @"";
    self.hlTargetKind = tk;
    self.hlInsertIdx = -1;
    self.lastDragOp = NSDragOperationNone;
    self.hidden = NO;
    [self setNeedsDisplay:YES];
}

- (void)showInsertLineAtX:(CGFloat)x y:(CGFloat)y w:(CGFloat)w idx:(int32_t)idx op:(NSDragOperation)op {
    self.hlMode = HL_INSERT_LINE;
    self.insertX = x;
    self.insertY = y;
    self.insertW = w;
    self.hlRect = NSMakeRect(x, y - 3.0, w, 6.0);
    self.hlPath = @"";
    self.hlTargetKind = TARGET_FAV_SECTION;
    self.hlInsertIdx = idx;
    self.lastDragOp = op;
    self.hidden = NO;
    [self setNeedsDisplay:YES];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (self.hlMode == HL_NONE) {
        return;
    }

    NSColor *accent = [NSColor controlAccentColor];
    if (accent == nil) {
        accent = [NSColor systemBlueColor];
    }

    if (self.hlMode == HL_VALID_ROW) {
        NSRect r = NSInsetRect(self.hlRect, 1.0, 1.0);
        if (r.size.width <= 2.0 || r.size.height <= 2.0) return;
        CGFloat rad = MIN(self.hlRadius > 0.0 ? self.hlRadius : 6.0, MIN(r.size.width, r.size.height) * 0.5);
        NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r xRadius:rad yRadius:rad];

        CGFloat fillAlpha = self.flashStrong ? 0.34 : 0.18;
        [[accent colorWithAlphaComponent:fillAlpha] setFill];
        [path fill];

        [[accent colorWithAlphaComponent:0.95] setStroke];
        [path setLineWidth:2.0];
        [path stroke];
    } else if (self.hlMode == HL_VALID_PANE) {
        NSRect r = NSInsetRect(self.hlRect, 3.0, 3.0);
        if (r.size.width <= 4.0 || r.size.height <= 4.0) return;
        CGFloat rad = MIN(self.hlRadius > 0.0 ? self.hlRadius : 8.0, 12.0);
        NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r xRadius:rad yRadius:rad];

        [[accent colorWithAlphaComponent:0.065] setFill];
        [path fill];

        [[accent colorWithAlphaComponent:0.88] setStroke];
        [path setLineWidth:2.25];
        [path stroke];
    } else if (self.hlMode == HL_INSERT_LINE) {
        CGFloat y = floor(self.insertY) + 0.5;
        CGFloat x0 = self.insertX + 5.0;
        CGFloat x1 = self.insertX + MAX(16.0, self.insertW - 4.0);

        [accent setFill];
        [accent setStroke];

        // Finder-style horizontal insertion bar with left circle cap
        NSBezierPath *line = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x0 + 4.0, y - 1.25, MAX(8.0, x1 - x0 - 4.0), 2.5)
                                                             xRadius:1.25 yRadius:1.25];
        [line fill];

        NSRect dotRect = NSMakeRect(x0 - 3.5, y - 3.5, 7.0, 7.0);
        NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:dotRect];
        [[NSColor windowBackgroundColor] setFill];
        [dot fill];
        [dot setLineWidth:2.0];
        [accent setStroke];
        [dot stroke];
    } else if (self.hlMode == HL_INVALID) {
        NSRect r = NSInsetRect(self.hlRect, 1.5, 1.5);
        if (r.size.width <= 4.0 || r.size.height <= 4.0) return;
        CGFloat rad = MIN(self.hlRadius > 0.0 ? self.hlRadius : 6.0, MIN(r.size.width, r.size.height) * 0.5);
        NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r xRadius:rad yRadius:rad];

        NSColor *warn = [NSColor systemRedColor];
        [[warn colorWithAlphaComponent:0.08] setFill];
        [path fill];

        CGFloat dash[2] = { 4.0, 3.0 };
        [path setLineDash:dash count:2 phase:0.0];
        [path setLineWidth:1.5];
        [[warn colorWithAlphaComponent:0.72] setStroke];
        [path stroke];

        // Small prohibited circle-slash badge at trailing edge
        CGFloat d = MIN(15.0, MAX(11.0, r.size.height - 6.0));
        NSRect badge = NSMakeRect(NSMaxX(r) - d - 7.0, NSMidY(r) - d * 0.5, d, d);
        NSBezierPath *circle = [NSBezierPath bezierPathWithOvalInRect:badge];
        [[warn colorWithAlphaComponent:0.88] setFill];
        [circle fill];

        NSBezierPath *slash = [NSBezierPath bezierPath];
        [slash moveToPoint:NSMakePoint(NSMinX(badge) + d * 0.28, NSMinY(badge) + d * 0.28)];
        [slash lineToPoint:NSMakePoint(NSMaxX(badge) - d * 0.28, NSMaxY(badge) - d * 0.28)];
        [[NSColor whiteColor] setStroke];
        [slash setLineWidth:1.8];
        [slash stroke];
    }
}

@end

// ---- Global drag state -----------------------------------------------------------------------

static pthread_mutex_t g_drag_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSNumber *, CpWindowDragMap *> *g_window_maps = nil;
static NSMapTable<NSView *, CpDragOverlayView *> *g_overlays = nil;
static NSMutableArray<CpDragAction *> *g_action_queue = nil;

// Armed drag state (set on LeftMouseDown / Blood arm_drag)
static NSEvent *g_left_down = nil;
static NSPoint g_left_down_pt = { 0, 0 };
static NSArray<NSString *> *g_armed_files = nil;
static NSString *g_armed_fav_path = nil;
static int32_t g_armed_fav_idx = -1;

// Pending drag session waiting for run_desktop_runner top-level turn
static BOOL g_pending_session_start = NO;
static __weak NSView *g_pending_view = nil;
static NSEvent *g_pending_event = nil;
static NSPoint g_pending_pt = { 0, 0 };
static NSArray<NSString *> *g_pending_files = nil;
static NSString *g_pending_fav_path = nil;
static int32_t g_pending_fav_idx = -1;

// Active drag session state
static BOOL g_drag_session_active = NO;
static BOOL g_session_is_favorite = NO;
static NSString *g_session_fav_path = nil;
static int32_t g_session_fav_idx = -1;
static int32_t g_session_source_wid = 0;
static BOOL g_escape_canceled = NO;
static BOOL g_poof_cursor_active = NO;
static BOOL g_spring_opened_any = NO;

// Live pump callback into Blood during internal drag session
static uint64_t g_active_pump_box = 0;
static BOOL g_in_pump_cb = NO;

// Hover timers (spring-load folder, tab hover activation, edge auto-scroll)
static NSString *g_hover_spring_path = nil;
static int32_t g_hover_spring_pane = -1;
static NSTimeInterval g_hover_spring_start = 0;
static BOOL g_hover_spring_fired = NO;

static uint64_t g_hover_tab_id = 0;
static NSTimeInterval g_hover_tab_start = 0;
static BOOL g_hover_tab_fired = NO;

static NSTimeInterval g_last_autoscroll_ts = 0;
static NSTimeInterval g_sim_time_override = 0; // > 0 during deterministic QA tests

// Forward declarations
static NSView *find_blood_view(NSView *view);
static CpDragOverlayView *overlay_for_view(NSView *view);
static CpWindowDragMap *map_for_window(NSWindow *win);
static void clear_all_overlays(void);
static void reset_hover_timers(void);

static NSTimeInterval drag_now(void) {
    if (g_sim_time_override > 0.0) {
        return g_sim_time_override;
    }
    return NSProcessInfo.processInfo.systemUptime;
}

static NSString *drag_str_from_bytes(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s != nil ? s : @"";
}

static NSString *clean_path(NSString *p) {
    if (p == nil || p.length == 0) return @"";
    NSString *std = [p stringByStandardizingPath];
    while (std.length > 1 && [std hasSuffix:@"/"]) {
        std = [std substringToIndex:std.length - 1];
    }
    return std;
}

static BOOL is_virtual_path(NSString *p) {
    if (p == nil || p.length == 0) return YES;
    return [p hasPrefix:@"finder://"] || [p hasPrefix:@"workspace://"];
}

static BOOL is_trash_path(NSString *p) {
    NSString *c = clean_path(p);
    NSString *homeTrash = clean_path([NSHomeDirectory() stringByAppendingPathComponent:@".Trash"]);
    return [c isEqualToString:homeTrash] || [c hasSuffix:@"/.Trash"];
}

static BOOL is_directory_not_package(NSString *p) {
    BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:p isDirectory:&isDir] || !isDir) {
        return NO;
    }
    if ([[NSWorkspace sharedWorkspace] isFilePackageAtPath:p]) {
        return NO;
    }
    return YES;
}

static BOOL is_same_or_descendant_path(NSString *src, NSString *dst) {
    NSString *cs = clean_path(src);
    NSString *cd = clean_path(dst);
    if (cs.length == 0 || cd.length == 0) return NO;
    if ([cd isEqualToString:cs]) return YES;
    if ([cs isEqualToString:@"/"]) return YES;
    NSString *prefix = [cs stringByAppendingString:@"/"];
    if ([cd hasPrefix:prefix]) return YES;

    // Also compare resolved realpaths when both exist on disk
    char rs[PATH_MAX];
    char rd[PATH_MAX];
    if (realpath(cs.fileSystemRepresentation, rs) != NULL && realpath(cd.fileSystemRepresentation, rd) != NULL) {
        NSString *rcs = clean_path([NSString stringWithUTF8String:rs]);
        NSString *rcd = clean_path([NSString stringWithUTF8String:rd]);
        if ([rcd isEqualToString:rcs]) return YES;
        if ([rcs isEqualToString:@"/"]) return YES;
        if ([rcd hasPrefix:[rcs stringByAppendingString:@"/"]]) return YES;
    }
    return NO;
}

static BOOL same_filesystem_volume(NSString *src, NSString *dst) {
    struct stat st_src;
    struct stat st_dst;
    NSString *dstProbe = dst;
    if (lstat(dstProbe.fileSystemRepresentation, &st_dst) != 0) {
        dstProbe = [dst stringByDeletingLastPathComponent];
    }
    if (lstat(src.fileSystemRepresentation, &st_src) == 0 && lstat(dstProbe.fileSystemRepresentation, &st_dst) == 0) {
        return st_src.st_dev == st_dst.st_dev;
    }
    // Fallback string heuristic
    NSString *vs = [src hasPrefix:@"/Volumes/"] ? [[src substringFromIndex:9] componentsSeparatedByString:@"/"].firstObject : @"/";
    NSString *vd = [dst hasPrefix:@"/Volumes/"] ? [[dst substringFromIndex:9] componentsSeparatedByString:@"/"].firstObject : @"/";
    return [vs isEqualToString:vd];
}

static void post_blood_pointer(NSView *view, int kind, int button, int mods, NSPoint p) {
    if (view == nil) return;
    @try {
        uint64_t host = [[view valueForKey:@"shellHandle"] unsignedLongLongValue];
        if (host != 0) {
            blood_ui_post_event(host, (uint64_t)kind, (uint64_t)(mods | (button << 16)), llround(p.x * 16.0), llround(p.y * 16.0));
        }
    } @catch (NSException *ex) {
        (void)ex;
    }
}

static void wake_blood_app(int32_t cg_wid) {
    cp_macos_enqueue_drag_wake(cg_wid);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (NSApp == nil) return;
        NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                           location:NSZeroPoint
                                      modifierFlags:0
                                          timestamp:0
                                       windowNumber:0
                                            context:nil
                                            subtype:0
                                              data1:0
                                              data2:0];
        if (wake != nil) {
            [NSApp postEvent:wake atStart:NO];
        }
    });
}

static void push_drag_action(CpDragAction *act, BOOL pumpNow) {
    pthread_mutex_lock(&g_drag_lock);
    if (g_action_queue == nil) {
        g_action_queue = [NSMutableArray array];
    }
    // Coalesce consecutive autoscroll actions so the queue never backs up
    if (act.kind == DRAG_ACT_AUTOSCROLL && g_action_queue.count > 0) {
        CpDragAction *last = g_action_queue.lastObject;
        if (last.kind == DRAG_ACT_AUTOSCROLL && last.cgWid == act.cgWid) {
            last.f1 = act.f1;
            last.f2 = act.f2;
            last.f3 += act.f3;
            pthread_mutex_unlock(&g_drag_lock);
            goto dispatch_action;
        }
    }
    [g_action_queue addObject:act];
    pthread_mutex_unlock(&g_drag_lock);

dispatch_action:
    if (pumpNow && cp_drag_pump_cb != NULL && g_active_pump_box != 0 && !g_in_pump_cb) {
        g_in_pump_cb = YES;
        cp_drag_pump_cb(g_active_pump_box);
        g_in_pump_cb = NO;
    } else {
        wake_blood_app(act.cgWid);
    }
}

// ---- Drag Preview Renderer (clean translucent icon + filename; stacked + badge for multi) ----

static NSImage *render_drag_preview_image(NSArray<NSString *> *paths, NSString *overrideLabel, BOOL dark) {
    if (paths.count == 0) return nil;
    NSUInteger count = paths.count;
    NSString *firstPath = paths[0];
    NSString *label = (overrideLabel != nil && overrideLabel.length > 0) ? overrideLabel : [firstPath lastPathComponent];
    if (label == nil || label.length == 0) label = firstPath;

    NSFont *font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    para.lineBreakMode = NSLineBreakByTruncatingMiddle;
    para.alignment = NSTextAlignmentLeft;

    NSColor *textColor = dark ? [NSColor colorWithWhite:0.96 alpha:0.98] : [NSColor colorWithWhite:0.08 alpha:0.96];
    NSDictionary *attrs = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: textColor,
        NSParagraphStyleAttributeName: para,
    };

    NSSize textSize = [label sizeWithAttributes:attrs];
    CGFloat maxTextW = 180.0;
    CGFloat textW = MIN(ceil(textSize.width), maxTextW);

    CGFloat iconSize = 30.0;
    CGFloat pillH = 42.0;
    CGFloat padL = 10.0;
    CGFloat gap = 8.0;
    CGFloat padR = 14.0;
    CGFloat pillW = MAX(92.0, padL + iconSize + gap + textW + padR);

    // Extra canvas margin for drop shadow, stacked cards, and item-count badge
    CGFloat shadowPad = 10.0;
    CGFloat stackExtraX = (count > 1) ? 14.0 : 0.0;
    CGFloat stackExtraY = (count > 1) ? 12.0 : 0.0;
    CGFloat badgeExtra = (count > 1) ? 12.0 : 0.0;
    NSSize canvas = NSMakeSize(pillW + shadowPad * 2.0 + stackExtraX + badgeExtra,
                               pillH + shadowPad * 2.0 + stackExtraY + badgeExtra);

    NSColor *pillFill = dark ? [NSColor colorWithCalibratedRed:0.17 green:0.17 blue:0.20 alpha:0.84]
                             : [NSColor colorWithCalibratedWhite:0.99 alpha:0.84];
    NSColor *backFill = dark ? [NSColor colorWithCalibratedRed:0.22 green:0.22 blue:0.26 alpha:0.68]
                             : [NSColor colorWithCalibratedWhite:0.95 alpha:0.74];
    NSColor *pillStroke = dark ? [NSColor colorWithWhite:1.0 alpha:0.20]
                               : [NSColor colorWithWhite:0.0 alpha:0.13];

    NSImage *firstIcon = [[NSWorkspace sharedWorkspace] iconForFile:firstPath];
    NSImage *secondIcon = (count > 1) ? [[NSWorkspace sharedWorkspace] iconForFile:paths[1]] : nil;
    NSImage *thirdIcon = (count > 2) ? [[NSWorkspace sharedWorkspace] iconForFile:paths[2]] : nil;

    NSImage *img = [NSImage imageWithSize:canvas flipped:NO drawingHandler:^BOOL(NSRect dstRect) {
        (void)dstRect;
        NSGraphicsContext *ctx = [NSGraphicsContext currentContext];
        ctx.imageInterpolation = NSImageInterpolationHigh;

        CGFloat baseX = shadowPad + (count > 1 ? 6.0 : 0.0);
        CGFloat baseY = shadowPad + (count > 1 ? 4.0 : 0.0);
        NSRect frontRect = NSMakeRect(baseX, baseY, pillW, pillH);

        // Draw subtle stacked cards behind the front pill for multi-file drags
        if (count > 2) {
            [ctx saveGraphicsState];
            NSAffineTransform *t = [NSAffineTransform transform];
            [t translateXBy:NSMidX(frontRect) + 5.0 yBy:NSMidY(frontRect) + 5.0];
            [t rotateByDegrees:3.0];
            [t translateXBy:-NSMidX(frontRect) yBy:-NSMidY(frontRect)];
            [t concat];
            NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:frontRect xRadius:11.0 yRadius:11.0];
            [backFill setFill];
            [p fill];
            [pillStroke setStroke];
            [p setLineWidth:0.85];
            [p stroke];
            if (thirdIcon != nil) {
                [thirdIcon drawInRect:NSMakeRect(frontRect.origin.x + padL, frontRect.origin.y + (pillH - iconSize) * 0.5, iconSize, iconSize)
                             fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:0.65];
            }
            [ctx restoreGraphicsState];
        }
        if (count > 1) {
            [ctx saveGraphicsState];
            NSAffineTransform *t = [NSAffineTransform transform];
            [t translateXBy:NSMidX(frontRect) - 3.0 yBy:NSMidY(frontRect) + 3.0];
            [t rotateByDegrees:-2.6];
            [t translateXBy:-NSMidX(frontRect) yBy:-NSMidY(frontRect)];
            [t concat];
            NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:frontRect xRadius:11.0 yRadius:11.0];
            [backFill setFill];
            [p fill];
            [pillStroke setStroke];
            [p setLineWidth:0.9];
            [p stroke];
            if (secondIcon != nil) {
                [secondIcon drawInRect:NSMakeRect(frontRect.origin.x + padL, frontRect.origin.y + (pillH - iconSize) * 0.5, iconSize, iconSize)
                              fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:0.78];
            }
            [ctx restoreGraphicsState];
        }

        // Front translucent pill with soft native shadow
        [ctx saveGraphicsState];
        NSShadow *sh = [[NSShadow alloc] init];
        sh.shadowOffset = NSMakeSize(0.0, -2.5);
        sh.shadowBlurRadius = 8.0;
        sh.shadowColor = [NSColor colorWithWhite:0.0 alpha:(dark ? 0.45 : 0.20)];
        [sh set];

        NSBezierPath *frontPath = [NSBezierPath bezierPathWithRoundedRect:frontRect xRadius:11.0 yRadius:11.0];
        [pillFill setFill];
        [frontPath fill];
        [ctx restoreGraphicsState];

        [pillStroke setStroke];
        [frontPath setLineWidth:1.0];
        [frontPath stroke];

        // Crisp native file icon
        NSRect iconRect = NSMakeRect(frontRect.origin.x + padL,
                                     frontRect.origin.y + (pillH - iconSize) * 0.5,
                                     iconSize, iconSize);
        [firstIcon drawInRect:iconRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:0.96];

        // Crisp filename label
        CGFloat textH = ceil(textSize.height);
        NSRect textRect = NSMakeRect(iconRect.origin.x + iconSize + gap,
                                     frontRect.origin.y + (pillH - textH) * 0.5,
                                     textW + 2.0, textH);
        [label drawInRect:textRect withAttributes:attrs];

        // Red circular pill item-count badge at top-right for multi-file drags
        if (count > 1) {
            NSString *badgeText = [NSString stringWithFormat:@"%lu", (unsigned long)count];
            NSFont *bFont = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightBold];
            NSDictionary *bAttrs = @{
                NSFontAttributeName: bFont,
                NSForegroundColorAttributeName: [NSColor whiteColor],
            };
            NSSize bSize = [badgeText sizeWithAttributes:bAttrs];
            CGFloat bH = 22.0;
            CGFloat bW = MAX(bH, ceil(bSize.width) + 12.0);
            NSRect bRect = NSMakeRect(NSMaxX(frontRect) - bW * 0.55,
                                      NSMaxY(frontRect) - bH * 0.55,
                                      bW, bH);

            [ctx saveGraphicsState];
            NSShadow *bsh = [[NSShadow alloc] init];
            bsh.shadowOffset = NSMakeSize(0.0, -1.5);
            bsh.shadowBlurRadius = 4.0;
            bsh.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.28];
            [bsh set];

            NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:bRect xRadius:bH * 0.5 yRadius:bH * 0.5];
            [[NSColor systemRedColor] setFill];
            [bp fill];
            [ctx restoreGraphicsState];

            [[NSColor colorWithWhite:1.0 alpha:0.92] setStroke];
            [bp setLineWidth:1.5];
            [bp stroke];

            NSRect btRect = NSMakeRect(bRect.origin.x + (bW - bSize.width) * 0.5,
                                       bRect.origin.y + (bH - bSize.height) * 0.5 - 0.5,
                                       bSize.width, bSize.height);
            [badgeText drawInRect:btRect withAttributes:bAttrs];
        }
        return YES;
    }];

    return img;
}

// ---- NSDraggingSource ------------------------------------------------------------------------

@interface CpNativeDragSource : NSObject <NSDraggingSource>
@end

@implementation CpNativeDragSource

- (NSDragOperation)draggingSession:(NSDraggingSession *)session sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    (void)session;
    if (g_session_is_favorite) {
        return (context == NSDraggingContextWithinApplication) ? NSDragOperationMove : NSDragOperationNone;
    }
    return NSDragOperationCopy | NSDragOperationMove | NSDragOperationGeneric | NSDragOperationLink;
}

- (BOOL)ignoreModifierKeysForDraggingSession:(NSDraggingSession *)session {
    (void)session;
    return NO;
}

- (void)draggingSession:(NSDraggingSession *)session willBeginAtPoint:(NSPoint)screenPoint {
    (void)session;
    (void)screenPoint;
    g_drag_session_active = YES;
    g_escape_canceled = NO;
    g_poof_cursor_active = NO;
}

- (void)draggingSession:(NSDraggingSession *)session movedToPoint:(NSPoint)screenPoint {
    (void)session;
    if (!g_session_is_favorite) return;

    // Show disappearing-item (poof) cursor when dragging a favorite outside the sidebar
    BOOL insideAnySidebar = NO;
    for (NSWindow *win in NSApp.windows) {
        CpWindowDragMap *map = map_for_window(win);
        NSView *view = find_blood_view(win.contentView);
        if (map == nil || view == nil || NSIsEmptyRect(map.sidebarRect)) continue;
        NSPoint wp = [win convertPointFromScreen:screenPoint];
        NSPoint vp = [view convertPoint:wp fromView:nil];
        if (NSPointInRect(vp, map.sidebarRect)) {
            insideAnySidebar = YES;
            break;
        }
    }
    if (!insideAnySidebar && !g_poof_cursor_active) {
        g_poof_cursor_active = YES;
        [[NSCursor disappearingItemCursor] push];
    } else if (insideAnySidebar && g_poof_cursor_active) {
        g_poof_cursor_active = NO;
        [NSCursor pop];
    }
}

- (void)draggingSession:(NSDraggingSession *)session endedAtPoint:(NSPoint)screenPoint operation:(NSDragOperation)operation {
    (void)session;
    if (g_poof_cursor_active) {
        g_poof_cursor_active = NO;
        [NSCursor pop];
    }

    clear_all_overlays();
    reset_hover_timers();

    BOOL wasFav = g_session_is_favorite;
    NSString *favPath = g_session_fav_path;
    int32_t srcWid = g_session_source_wid;
    BOOL esc = g_escape_canceled;
    BOOL hadSpring = g_spring_opened_any;

    g_drag_session_active = NO;
    g_session_is_favorite = NO;
    g_session_fav_path = nil;
    g_session_fav_idx = -1;
    g_escape_canceled = NO;
    g_spring_opened_any = NO;

    if (wasFav && operation == NSDragOperationNone && !esc && favPath.length > 0) {
        // Released outside sidebar without pressing Escape -> poof and remove favorite (folder stays on disk)
        BOOL insideSidebar = NO;
        for (NSWindow *win in NSApp.windows) {
            CpWindowDragMap *map = map_for_window(win);
            NSView *view = find_blood_view(win.contentView);
            if (map == nil || view == nil || NSIsEmptyRect(map.sidebarRect)) continue;
            NSPoint wp = [win convertPointFromScreen:screenPoint];
            NSPoint vp = [view convertPoint:wp fromView:nil];
            if (NSPointInRect(vp, map.sidebarRect)) {
                insideSidebar = YES;
                break;
            }
        }
        if (!insideSidebar) {
            CpDragAction *act = [[CpDragAction alloc] init];
            act.kind = DRAG_ACT_FAV_REMOVE;
            act.cgWid = srcWid;
            act.target = favPath;
            push_drag_action(act, NO);
            return;
        }
    }

    if (operation == NSDragOperationNone) {
        // Canceled (Escape or dropped nowhere): restore spring-loaded location and clear temporary state
        CpDragAction *act = [[CpDragAction alloc] init];
        act.kind = DRAG_ACT_CANCEL;
        act.cgWid = srcWid;
        act.i1 = (hadSpring || esc) ? 1 : 0;
        push_drag_action(act, NO);
    } else if (!wasFav && (operation & NSDragOperationMove) != 0) {
        // External app (e.g. Finder) may have moved our files out -> refresh panes
        CpDragAction *act = [[CpDragAction alloc] init];
        act.kind = DRAG_ACT_EXTERNAL_MOVED;
        act.cgWid = srcWid;
        push_drag_action(act, NO);
    }
}

@end

static CpNativeDragSource *g_native_drag_source = nil;

// ---- Helpers for view lookup & overlays ------------------------------------------------------

static NSView *find_blood_view(NSView *view) {
    if (view == nil || [NSStringFromClass([view class]) isEqualToString:@"UiMetalView"]) {
        return view;
    }
    for (NSView *sub in view.subviews) {
        NSView *found = find_blood_view(sub);
        if (found != nil) return found;
    }
    return nil;
}

static CpWindowDragMap *map_for_window(NSWindow *win) {
    if (win == nil) return nil;
    NSNumber *key = @((int32_t)win.windowNumber);
    pthread_mutex_lock(&g_drag_lock);
    CpWindowDragMap *map = g_window_maps[key];
    pthread_mutex_unlock(&g_drag_lock);
    return map;
}

static CpDragOverlayView *overlay_for_view(NSView *view) {
    if (view == nil) return nil;
    if (g_overlays == nil) {
        g_overlays = [NSMapTable weakToWeakObjectsMapTable];
    }
    CpDragOverlayView *ov = [g_overlays objectForKey:view];
    if (ov != nil && ov.superview == view.superview) {
        if (!NSEqualRects(ov.frame, view.frame)) {
            ov.frame = view.frame;
        }
        return ov;
    }
    NSView *parent = view.superview;
    if (parent == nil) return nil;
    ov = [[CpDragOverlayView alloc] initWithFrame:view.frame];
    ov.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    ov.wantsLayer = YES;
    ov.layer.backgroundColor = CGColorGetConstantColor(kCGColorClear);
    ov.hidden = YES;
    [parent addSubview:ov positioned:NSWindowAbove relativeTo:view];
    [g_overlays setObject:ov forKey:view];
    return ov;
}

static void clear_all_overlays(void) {
    if (g_overlays == nil) return;
    NSEnumerator *en = [g_overlays objectEnumerator];
    CpDragOverlayView *ov = nil;
    while ((ov = [en nextObject]) != nil) {
        [ov clearHighlight];
    }
}

static void clear_other_overlays(NSView *keepView) {
    if (g_overlays == nil) return;
    CpDragOverlayView *keepOv = [g_overlays objectForKey:keepView];
    NSEnumerator *en = [g_overlays objectEnumerator];
    CpDragOverlayView *ov = nil;
    while ((ov = [en nextObject]) != nil) {
        if (ov != keepOv) {
            [ov clearHighlight];
        }
    }
}

static void reset_hover_timers(void) {
    g_hover_spring_path = nil;
    g_hover_spring_pane = -1;
    g_hover_spring_start = 0;
    g_hover_spring_fired = NO;
    g_hover_tab_id = 0;
    g_hover_tab_start = 0;
    g_hover_tab_fired = NO;
}

// ---- Reading pasteboard payloads -------------------------------------------------------------

static NSArray<NSString *> *pasteboard_file_paths(id<NSDraggingInfo> info) {
    NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[ [NSURL class] ]
                                                                    options:@{ NSPasteboardURLReadingFileURLsOnlyKey : @YES }];
    if (urls.count == 0) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) {
        if (u.path.length > 0 && ![u.path containsString:@"\n"]) {
            [out addObject:u.path];
        }
    }
    return out;
}

static NSString *pasteboard_favorite_path(id<NSDraggingInfo> info) {
    return [info.draggingPasteboard stringForType:kCpFavoriteDragType];
}

// ---- Hit-testing & Finder drop validation ----------------------------------------------------

typedef struct {
    CpDropTarget *target;
    BOOL isFavInsert;
    int32_t favInsertIdx;
    CGFloat favInsertX;
    CGFloat favInsertY;
    CGFloat favInsertW;
    BOOL valid;
    NSDragOperation nsOp;
    int32_t bloodOp;
} ResolvedDrop;

static int32_t compute_fav_insert_slot(CpWindowDragMap *map, NSPoint pt, CGFloat *outX, CGFloat *outY, CGFloat *outW) {
    NSMutableArray<CpDropTarget *> *favs = [NSMutableArray array];
    for (CpDropTarget *t in map.targets) {
        if (t.kind == TARGET_SIDEBAR_ITEM && t.favIdx >= 0) {
            [favs addObject:t];
        }
    }
    [favs sortUsingComparator:^NSComparisonResult(CpDropTarget *a, CpDropTarget *b) {
        if (a.favIdx < b.favIdx) return NSOrderedAscending;
        if (a.favIdx > b.favIdx) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    if (favs.count == 0) {
        *outX = NSMinX(map.favSectionRect) + 4.0;
        *outY = NSMaxY(map.favSectionRect) - 2.0;
        *outW = MAX(40.0, NSWidth(map.favSectionRect) - 8.0);
        return 0;
    }

    for (NSUInteger i = 0; i < favs.count; i++) {
        CpDropTarget *f = favs[i];
        CGFloat mid = NSMidY(f.rect);
        if (pt.y < mid) {
            *outX = NSMinX(f.rect);
            *outY = (i == 0) ? NSMinY(f.rect) : (NSMaxY(favs[i - 1].rect) + NSMinY(f.rect)) * 0.5;
            *outW = NSWidth(f.rect);
            return (int32_t)i;
        }
    }

    CpDropTarget *last = favs.lastObject;
    *outX = NSMinX(last.rect);
    *outY = NSMaxY(last.rect) + 1.0;
    *outW = NSWidth(last.rect);
    return (int32_t)favs.count;
}

static void resolve_file_operation(id<NSDraggingInfo> info, NSArray<NSString *> *srcs, NSString *destPath,
                                   NSDragOperation *outNsOp, int32_t *outBloodOp) {
    NSDragOperation mask = info.draggingSourceOperationMask;
    NSEventModifierFlags mods = [NSEvent modifierFlags];
    BOOL optDown = (mods & NSEventModifierFlagOption) != 0;
    BOOL cmdDown = (mods & NSEventModifierFlagCommand) != 0;

    // Respect mask narrowing (works both for real AppKit modifier updates AND synthetic NSDraggingInfo!)
    if (!optDown && !cmdDown) {
        if (mask == NSDragOperationCopy) optDown = YES;
        else if (mask == NSDragOperationLink) { optDown = YES; cmdDown = YES; }
        else if (mask == NSDragOperationMove) cmdDown = YES;
    }

    if (is_trash_path(destPath)) {
        if ((mask & (NSDragOperationMove | NSDragOperationGeneric | NSDragOperationDelete)) != 0 || mask == NSDragOperationEvery) {
            *outNsOp = NSDragOperationMove;
            *outBloodOp = DROP_OP_TRASH;
        } else {
            *outNsOp = NSDragOperationNone;
            *outBloodOp = DROP_OP_NONE;
        }
        return;
    }

    if (cmdDown && optDown) {
        if ((mask & NSDragOperationLink) != 0) {
            *outNsOp = NSDragOperationLink;
            *outBloodOp = DROP_OP_ALIAS;
            return;
        }
    }
    if (optDown && !cmdDown) {
        if ((mask & NSDragOperationCopy) != 0) {
            *outNsOp = NSDragOperationCopy;
            *outBloodOp = DROP_OP_COPY;
            return;
        }
    }
    if (cmdDown && !optDown) {
        if ((mask & (NSDragOperationMove | NSDragOperationGeneric)) != 0) {
            *outNsOp = NSDragOperationMove;
            *outBloodOp = DROP_OP_MOVE;
            return;
        }
    }

    // Default Finder rule: Move on same volume, Copy across volumes
    BOOL sameVol = (srcs.count > 0) ? same_filesystem_volume(srcs[0], destPath) : YES;
    if (sameVol && (mask & (NSDragOperationMove | NSDragOperationGeneric)) != 0) {
        *outNsOp = NSDragOperationMove;
        *outBloodOp = DROP_OP_MOVE;
    } else if ((mask & NSDragOperationCopy) != 0) {
        *outNsOp = NSDragOperationCopy;
        *outBloodOp = DROP_OP_COPY;
    } else if ((mask & (NSDragOperationMove | NSDragOperationGeneric)) != 0) {
        *outNsOp = NSDragOperationMove;
        *outBloodOp = DROP_OP_MOVE;
    } else if ((mask & NSDragOperationLink) != 0) {
        *outNsOp = NSDragOperationLink;
        *outBloodOp = DROP_OP_ALIAS;
    } else {
        *outNsOp = NSDragOperationNone;
        *outBloodOp = DROP_OP_NONE;
    }
}

static BOOL validate_file_drop(NSArray<NSString *> *srcs, NSString *destPath, int32_t bloodOp) {
    if (srcs.count == 0 || destPath.length == 0 || is_virtual_path(destPath)) return NO;
    if (bloodOp == DROP_OP_NONE) return NO;
    if (bloodOp == DROP_OP_TRASH) {
        NSString *trashClean = clean_path(destPath);
        for (NSString *s in srcs) {
            if ([clean_path(s) isEqualToString:trashClean]) return NO;
            if ([clean_path([s stringByDeletingLastPathComponent]) isEqualToString:trashClean]) return NO;
        }
        return YES;
    }
    NSString *cleanDest = clean_path(destPath);
    BOOL anyActionable = NO;
    for (NSString *s in srcs) {
        // Never allow dropping a folder into itself or its descendants
        if (is_same_or_descendant_path(s, cleanDest)) {
            return NO;
        }
        NSString *parent = clean_path([s stringByDeletingLastPathComponent]);
        if (bloodOp == DROP_OP_MOVE) {
            if (![parent isEqualToString:cleanDest]) {
                anyActionable = YES;
            }
        } else {
            // Copy or Alias is valid even into the same folder (creates "name copy" / "name alias")
            anyActionable = YES;
        }
    }
    return anyActionable;
}

static ResolvedDrop resolve_drop_at(CpWindowDragMap *map, id<NSDraggingInfo> info, NSPoint pt) {
    ResolvedDrop res = {0};
    res.favInsertIdx = -1;
    if (map == nil) return res;

    // Case 1: Dragging a Sidebar Favorite (reorder within Favorites)
    NSString *favDrag = pasteboard_favorite_path(info);
    if (favDrag.length > 0) {
        if (!NSIsEmptyRect(map.favSectionRect) && NSPointInRect(pt, NSInsetRect(map.favSectionRect, -6.0, -8.0))) {
            CGFloat ix = 0, iy = 0, iw = 0;
            int32_t slot = compute_fav_insert_slot(map, pt, &ix, &iy, &iw);
            res.isFavInsert = YES;
            res.favInsertIdx = slot;
            res.favInsertX = ix;
            res.favInsertY = iy;
            res.favInsertW = iw;
            res.valid = YES;
            res.nsOp = NSDragOperationMove;
            res.bloodOp = DROP_OP_MOVE;
        }
        return res;
    }

    // Case 2: Dragging files/folders
    NSArray<NSString *> *srcs = pasteboard_file_paths(info);
    if (srcs.count == 0) return res;

    BOOL allFolders = YES;
    for (NSString *s in srcs) {
        if (!is_directory_not_package(s)) {
            allFolders = NO;
            break;
        }
    }

    // Priority 0: Path bar command field & sidebar Editor drop target (non-destructive open/jump)
    for (CpDropTarget *t in map.targets) {
        if (t.kind == TARGET_PATH_BAR_JUMP && NSPointInRect(pt, t.rect)) {
            NSDragOperation mask = info.draggingSourceOperationMask;
            NSDragOperation op = NSDragOperationNone;
            if ((mask & NSDragOperationGeneric) != 0 || mask == NSDragOperationEvery) {
                op = NSDragOperationGeneric;
            } else if ((mask & NSDragOperationCopy) != 0) {
                op = NSDragOperationCopy;
            } else if ((mask & NSDragOperationLink) != 0) {
                op = NSDragOperationLink;
            }
            if (op != NSDragOperationNone) {
                res.target = t;
                res.valid = YES;
                res.nsOp = op;
                res.bloodOp = DROP_OP_JUMP_PATH;
            }
            return res;
        }
    }

    // Priority 1: Tabs
    for (CpDropTarget *t in map.targets) {
        if (t.kind == TARGET_TAB && NSPointInRect(pt, t.rect)) {
            res.target = t;
            resolve_file_operation(info, srcs, t.path, &res.nsOp, &res.bloodOp);
            res.valid = validate_file_drop(srcs, t.path, res.bloodOp);
            if (!res.valid) { res.nsOp = NSDragOperationNone; res.bloodOp = DROP_OP_NONE; }
            return res;
        }
    }

    // Priority 2: Breadcrumbs
    for (CpDropTarget *t in map.targets) {
        if (t.kind == TARGET_BREADCRUMB && NSPointInRect(pt, t.rect)) {
            res.target = t;
            resolve_file_operation(info, srcs, t.path, &res.nsOp, &res.bloodOp);
            res.valid = validate_file_drop(srcs, t.path, res.bloodOp);
            if (!res.valid) { res.nsOp = NSDragOperationNone; res.bloodOp = DROP_OP_NONE; }
            return res;
        }
    }

    // Priority 3: Sidebar items & Favorites section (supports both dropping INTO a favorite folder AND adding folders INTO Favorites)
    if (!NSIsEmptyRect(map.favSectionRect) && NSPointInRect(pt, map.favSectionRect)) {
        CpDropTarget *hitFav = nil;
        for (CpDropTarget *t in map.targets) {
            if (t.kind == TARGET_SIDEBAR_ITEM && t.favIdx >= 0 && NSPointInRect(pt, t.rect)) {
                hitFav = t;
                break;
            }
        }
        BOOL nearEdge = NO;
        if (hitFav != nil) {
            CGFloat relY = pt.y - NSMinY(hitFav.rect);
            CGFloat edgeBand = MIN(6.5, NSHeight(hitFav.rect) * 0.24);
            nearEdge = (relY <= edgeBand || relY >= (NSHeight(hitFav.rect) - edgeBand));
            // If dragging the favorite's own folder over itself, prefer reorder/insert line
            if (srcs.count == 1 && [clean_path(srcs[0]) isEqualToString:clean_path(hitFav.path)]) {
                nearEdge = YES;
            }
        }
        if (allFolders && (hitFav == nil || nearEdge)) {
            CGFloat ix = 0, iy = 0, iw = 0;
            int32_t slot = compute_fav_insert_slot(map, pt, &ix, &iy, &iw);
            res.isFavInsert = YES;
            res.favInsertIdx = slot;
            res.favInsertX = ix;
            res.favInsertY = iy;
            res.favInsertW = iw;
            res.valid = YES;
            res.nsOp = NSDragOperationCopy;
            res.bloodOp = DROP_OP_COPY;
            return res;
        }
        if (hitFav != nil) {
            res.target = hitFav;
            resolve_file_operation(info, srcs, hitFav.path, &res.nsOp, &res.bloodOp);
            res.valid = validate_file_drop(srcs, hitFav.path, res.bloodOp);
            if (!res.valid) { res.nsOp = NSDragOperationNone; res.bloodOp = DROP_OP_NONE; }
            return res;
        }
        // Non-folders dragged onto Favorites header or gap between favorites -> invalid
        CpDropTarget *secTarget = [[CpDropTarget alloc] init];
        secTarget.kind = TARGET_FAV_SECTION;
        secTarget.rect = map.favSectionRect;
        secTarget.radius = 8.0;
        secTarget.path = @"";
        res.target = secTarget;
        res.valid = NO;
        res.nsOp = NSDragOperationNone;
        res.bloodOp = DROP_OP_NONE;
        return res;
    }

    for (CpDropTarget *t in map.targets) {
        if (t.kind == TARGET_SIDEBAR_ITEM && NSPointInRect(pt, t.rect)) {
            res.target = t;
            resolve_file_operation(info, srcs, t.path, &res.nsOp, &res.bloodOp);
            res.valid = validate_file_drop(srcs, t.path, res.bloodOp);
            if (!res.valid) { res.nsOp = NSDragOperationNone; res.bloodOp = DROP_OP_NONE; }
            return res;
        }
    }

    // Priority 4: Specific folder rows and folder cards inside panes
    for (CpDropTarget *t in map.targets) {
        if ((t.kind == TARGET_FOLDER_ROW || t.kind == TARGET_FOLDER_CARD) && NSPointInRect(pt, t.rect)) {
            res.target = t;
            resolve_file_operation(info, srcs, t.path, &res.nsOp, &res.bloodOp);
            res.valid = validate_file_drop(srcs, t.path, res.bloodOp);
            if (!res.valid) { res.nsOp = NSDragOperationNone; res.bloodOp = DROP_OP_NONE; }
            return res;
        }
    }

    // Priority 5: Pane background (current directory on empty file-list space or over non-folder rows)
    for (CpDropTarget *t in map.targets) {
        if (t.kind == TARGET_PANE_BG && NSPointInRect(pt, t.rect)) {
            res.target = t;
            resolve_file_operation(info, srcs, t.path, &res.nsOp, &res.bloodOp);
            res.valid = validate_file_drop(srcs, t.path, res.bloodOp);
            if (!res.valid) { res.nsOp = NSDragOperationNone; res.bloodOp = DROP_OP_NONE; }
            return res;
        }
    }

    return res;
}

// ---- Spring-load, Tab hover, and Edge Auto-scroll --------------------------------------------

static void tick_drag_hover_and_scroll(NSView *view, CpWindowDragMap *map, CpDragOverlayView *ov,
                                       const ResolvedDrop *res, NSPoint pt) {
    NSTimeInterval now = drag_now();
    int32_t wid = (int32_t)view.window.windowNumber;

    // 1. Edge Auto-scroll inside any pane or sidebar scroll zone
    BOOL scrolling = NO;
    const CGFloat edgeH = 38.0;
    for (CpScrollZone *sz in map.scrollZones) {
        if (!NSPointInRect(pt, sz.rect)) continue;
        CGFloat topDist = pt.y - NSMinY(sz.rect);
        CGFloat botDist = NSMaxY(sz.rect) - pt.y;
        float dy = 0.0f;
        if (topDist >= 0.0 && topDist < edgeH) {
            CGFloat factor = 1.0 - (topDist / edgeH);
            dy = (float)(-(6.0 + 18.0 * factor));
        } else if (botDist >= 0.0 && botDist < edgeH) {
            CGFloat factor = 1.0 - (botDist / edgeH);
            dy = (float)(6.0 + 18.0 * factor);
        }
        if (fabsf(dy) > 0.1f) {
            scrolling = YES;
            if (now - g_last_autoscroll_ts >= 0.025) {
                g_last_autoscroll_ts = now;
                CpDragAction *act = [[CpDragAction alloc] init];
                act.kind = DRAG_ACT_AUTOSCROLL;
                act.cgWid = wid;
                act.f1 = (float)pt.x;
                act.f2 = (float)pt.y;
                act.f3 = dy;
                push_drag_action(act, YES);
            }
            break;
        }
    }
    if (scrolling) {
        reset_hover_timers();
        return;
    }

    // 2. Tab hover activation (0.50s dwell on an inactive tab)
    if (res->target != nil && res->target.kind == TARGET_TAB && res->target.tabId != 0 && res->target.tabId != map.activeTabId) {
        if (g_hover_tab_id != res->target.tabId) {
            g_hover_tab_id = res->target.tabId;
            g_hover_tab_start = now;
            g_hover_tab_fired = NO;
        } else if (!g_hover_tab_fired && (now - g_hover_tab_start) >= 0.50) {
            g_hover_tab_fired = YES;
            CpDragAction *act = [[CpDragAction alloc] init];
            act.kind = DRAG_ACT_ACTIVATE_TAB;
            act.cgWid = wid;
            act.u1 = res->target.tabId;
            push_drag_action(act, YES);
        }
    } else {
        g_hover_tab_id = 0;
        g_hover_tab_fired = NO;
    }

    // 3. Spring-loaded folders (0.75s dwell on a valid spring-loadable folder)
    if (!res->isFavInsert && res->valid && res->target != nil && res->target.canSpringLoad && res->target.path.length > 0 && !is_trash_path(res->target.path)) {
        if (![g_hover_spring_path isEqualToString:res->target.path] || g_hover_spring_pane != res->target.paneIdx) {
            g_hover_spring_path = [res->target.path copy];
            g_hover_spring_pane = res->target.paneIdx;
            g_hover_spring_start = now;
            g_hover_spring_fired = NO;
        } else if (!g_hover_spring_fired) {
            NSTimeInterval elapsed = now - g_hover_spring_start;
            // Subtle Finder-style pulse right before opening (0.58s..0.75s)
            if (elapsed >= 0.58 && elapsed < 0.75) {
                BOOL pulse = ((int)((elapsed - 0.58) / 0.08) % 2) == 0;
                if (ov.flashStrong != pulse) {
                    ov.flashStrong = pulse;
                    [ov setNeedsDisplay:YES];
                }
            }
            if (elapsed >= 0.75) {
                g_hover_spring_fired = YES;
                g_spring_opened_any = YES;
                ov.flashStrong = NO;
                CpDragAction *act = [[CpDragAction alloc] init];
                act.kind = DRAG_ACT_SPRING_OPEN;
                act.cgWid = wid;
                act.i1 = res->target.paneIdx;
                act.target = res->target.path;
                push_drag_action(act, YES);
            }
        }
    } else {
        g_hover_spring_path = nil;
        g_hover_spring_pane = -1;
        g_hover_spring_fired = NO;
        if (ov.flashStrong) {
            ov.flashStrong = NO;
            [ov setNeedsDisplay:YES];
        }
    }
}

// ---- NSDraggingDestination methods installed on UiMetalView ----------------------------------

static BOOL drag_wants_periodic(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return YES;
}

static NSDragOperation drag_handle_move(NSView *view, id<NSDraggingInfo> info) {
    CpWindowDragMap *map = map_for_window(view.window);
    CpDragOverlayView *ov = overlay_for_view(view);
    if (map == nil || ov == nil) {
        return NSDragOperationNone;
    }

    NSPoint pt = [view convertPoint:info.draggingLocation fromView:nil];
    ResolvedDrop res = resolve_drop_at(map, info, pt);

    if (res.isFavInsert && res.valid) {
        [ov showInsertLineAtX:res.favInsertX y:res.favInsertY w:res.favInsertW idx:res.favInsertIdx op:res.nsOp];
    } else if (res.target != nil) {
        if (res.valid) {
            BOOL isPane = (res.target.kind == TARGET_PANE_BG);
            [ov showValidRect:res.target.rect radius:res.target.radius isPane:isPane path:res.target.path targetKind:res.target.kind op:res.nsOp];
        } else {
            // Clearly indicate invalid destination (except empty pane of same folder where move is a no-op; still show invalid outline when hovering a folder into itself/descendant or invalid target)
            if (res.target.kind != TARGET_PANE_BG) {
                [ov showInvalidRect:res.target.rect radius:res.target.radius path:res.target.path targetKind:res.target.kind];
            } else {
                // Over own current directory with no copy/alias modifier -> clear highlight & show no-drop cursor
                [ov clearHighlight];
            }
        }
    } else {
        [ov clearHighlight];
    }

    tick_drag_hover_and_scroll(view, map, ov, &res, pt);
    return res.valid ? res.nsOp : NSDragOperationNone;
}

static NSDragOperation drag_dest_entered(id self, SEL _cmd, id<NSDraggingInfo> info) {
    (void)_cmd;
    clear_other_overlays((NSView *)self);
    reset_hover_timers();
    return drag_handle_move((NSView *)self, info);
}

static NSDragOperation drag_dest_updated(id self, SEL _cmd, id<NSDraggingInfo> info) {
    (void)_cmd;
    return drag_handle_move((NSView *)self, info);
}

static void drag_dest_exited(id self, SEL _cmd, id<NSDraggingInfo> info) {
    (void)_cmd; (void)info;
    NSView *view = (NSView *)self;
    CpDragOverlayView *ov = overlay_for_view(view);
    [ov clearHighlight];
    reset_hover_timers();
}

static BOOL drag_dest_prepare(id self, SEL _cmd, id<NSDraggingInfo> info) {
    (void)self; (void)_cmd; (void)info;
    return YES;
}

static BOOL drag_dest_perform(id self, SEL _cmd, id<NSDraggingInfo> info) {
    (void)_cmd;
    NSView *view = (NSView *)self;
    CpWindowDragMap *map = map_for_window(view.window);
    CpDragOverlayView *ov = overlay_for_view(view);
    NSPoint pt = [view convertPoint:info.draggingLocation fromView:nil];
    ResolvedDrop res = resolve_drop_at(map, info, pt);

    [ov clearHighlight];
    reset_hover_timers();

    if (!res.valid) {
        return NO;
    }

    int32_t wid = (int32_t)view.window.windowNumber;

    // 1. Favorite reorder
    NSString *favDrag = pasteboard_favorite_path(info);
    if (favDrag.length > 0 && res.isFavInsert) {
        CpDragAction *act = [[CpDragAction alloc] init];
        act.kind = DRAG_ACT_FAV_REORDER;
        act.cgWid = wid;
        act.i1 = g_session_fav_idx;
        act.i2 = res.favInsertIdx;
        act.target = favDrag;
        g_spring_opened_any = NO;
        push_drag_action(act, NO);
        return YES;
    }

    NSArray<NSString *> *srcs = pasteboard_file_paths(info);
    if (srcs.count == 0) return NO;

    // 2. Dragging folder(s) into Favorites section
    if (res.isFavInsert) {
        CpDragAction *act = [[CpDragAction alloc] init];
        act.kind = DRAG_ACT_FAV_INSERT;
        act.cgWid = wid;
        act.i1 = res.favInsertIdx;
        act.paths = [srcs componentsJoinedByString:@"\n"];
        g_spring_opened_any = NO;
        push_drag_action(act, NO);
        return YES;
    }

    // 3. File drop onto folder, sidebar item, tab, breadcrumb, or pane background
    if (res.target != nil) {
        CpDragAction *act = [[CpDragAction alloc] init];
        act.kind = DRAG_ACT_DROP_FILES;
        act.cgWid = wid;
        act.op = res.bloodOp;
        act.i1 = res.target.paneIdx;
        act.target = res.target.path ?: @"";
        act.paths = [srcs componentsJoinedByString:@"\n"];
        g_spring_opened_any = NO;
        push_drag_action(act, NO);
        return YES;
    }

    return NO;
}

static void drag_dest_conclude(id self, SEL _cmd, id<NSDraggingInfo> info) {
    (void)_cmd; (void)info;
    CpDragOverlayView *ov = overlay_for_view((NSView *)self);
    [ov clearHighlight];
    reset_hover_timers();
}

static void drag_dest_ended(id self, SEL _cmd, id<NSDraggingInfo> info) {
    (void)_cmd; (void)info;
    CpDragOverlayView *ov = overlay_for_view((NSView *)self);
    [ov clearHighlight];
    reset_hover_timers();
    if (!g_drag_session_active && g_spring_opened_any) {
        // External drag was canceled after spring-opening a folder -> restore previous location
        g_spring_opened_any = NO;
        CpDragAction *act = [[CpDragAction alloc] init];
        act.kind = DRAG_ACT_CANCEL;
        act.cgWid = (int32_t)((NSView *)self).window.windowNumber;
        act.i1 = 1;
        push_drag_action(act, NO);
    }
}

// ---- Mouse & keyboard hooks called from cp_macos.m ---------------------------------------

void cp_drag_on_left_down(NSView *view, NSEvent *event) {
    g_left_down = event;
    g_left_down_pt = [view convertPoint:event.locationInWindow fromView:nil];
    g_armed_files = nil;
    g_armed_fav_path = nil;
    g_armed_fav_idx = -1;

    // Check if the press landed on a Sidebar Favorite row so favorite dragging needs no extra Blood hook
    CpWindowDragMap *map = map_for_window(view.window);
    if (map != nil) {
        for (CpDropTarget *t in map.targets) {
            if (t.kind == TARGET_SIDEBAR_ITEM && t.favIdx >= 0 && NSPointInRect(g_left_down_pt, t.rect)) {
                g_armed_fav_path = [t.path copy];
                g_armed_fav_idx = t.favIdx;
                break;
            }
        }
    }
}

void cp_drag_on_left_up(void) {
    g_left_down = nil;
    g_armed_files = nil;
    g_armed_fav_path = nil;
    g_armed_fav_idx = -1;
}

BOOL cp_drag_on_key_down(NSEvent *event) {
    if (!g_drag_session_active) return NO;
    // Escape (keyCode 53): mark explicitly canceled so favorite drag-out does not remove & spring-load restores
    if (event.keyCode == 53) {
        g_escape_canceled = YES;
        return NO; // Let AppKit's NSDraggingSession receive Escape and cancel natively
    }
    // Spacebar (keyCode 49): immediately spring-open hovered folder (Finder shortcut!)
    if (event.keyCode == 49 && g_hover_spring_path.length > 0 && !g_hover_spring_fired) {
        g_hover_spring_fired = YES;
        g_spring_opened_any = YES;
        CpDragAction *act = [[CpDragAction alloc] init];
        act.kind = DRAG_ACT_SPRING_OPEN;
        act.cgWid = (int32_t)event.window.windowNumber;
        act.i1 = g_hover_spring_pane;
        act.target = g_hover_spring_path;
        push_drag_action(act, YES);
        return YES;
    }
    return NO;
}

BOOL cp_drag_try_begin(NSView *view, NSEvent *event) {
    if (g_left_down == nil || g_drag_session_active || g_pending_session_start) return NO;
    BOOL hasFiles = (g_armed_files != nil && g_armed_files.count > 0);
    BOOL hasFav = (g_armed_fav_path != nil && g_armed_fav_path.length > 0);
    if (!hasFiles && !hasFav) return NO;

    NSPoint p = [view convertPoint:event.locationInWindow fromView:nil];
    if (hypot(p.x - g_left_down_pt.x, p.y - g_left_down_pt.y) <= 4.0) {
        return NO;
    }

    // Defer beginDraggingSessionWithItems to top-level run_desktop_runner so Blood's Runner & State
    // are completely unborrowed and our live pump callback can render spring-load / tab / autoscroll frames!
    g_pending_session_start = YES;
    g_pending_view = view;
    g_pending_event = event;
    g_pending_pt = g_left_down_pt;
    g_pending_files = hasFiles ? g_armed_files : nil;
    g_pending_fav_path = (!hasFiles && hasFav) ? g_armed_fav_path : nil;
    g_pending_fav_idx = (!hasFiles && hasFav) ? g_armed_fav_idx : -1;

    g_armed_files = nil;
    g_armed_fav_path = nil;
    g_armed_fav_idx = -1;
    g_left_down = nil;

    // Tell Blood the press ended without narrowing selection (Ctrl+LeftUp)
    post_blood_pointer(view, DRAG_UI_UP, DRAG_UI_LEFT, DRAG_UI_CTRL, p);
    wake_blood_app((int32_t)view.window.windowNumber);
    return YES;
}

int32_t cp_drag_arm_files(const uint8_t *paths, size_t len) {
    @autoreleasepool {
        if (g_left_down == nil) return 0;
        NSString *joined = drag_str_from_bytes(paths, len);
        if (joined.length == 0) return 0;
        NSMutableArray<NSString *> *list = [NSMutableArray array];
        for (NSString *p in [joined componentsSeparatedByString:@"\n"]) {
            if (p.length > 0 && !is_virtual_path(p)) {
                [list addObject:p];
            }
        }
        if (list.count == 0) return 0;
        g_armed_files = list;
        // File entry press overrides any sidebar favorite press
        g_armed_fav_path = nil;
        g_armed_fav_idx = -1;
        return 1;
    }
}

int32_t cp_drag_install_drop_targets(void) {
    @autoreleasepool {
        static NSHashTable<NSView *> *registered = nil;
        if (registered == nil) {
            registered = [NSHashTable weakObjectsHashTable];
        }
        for (NSWindow *win in NSApp.windows) {
            NSView *view = find_blood_view(win.contentView);
            if (view == nil) continue;
            (void)overlay_for_view(view);
            if ([registered containsObject:view]) continue;

            Class cls = [view class];
            class_replaceMethod(cls, @selector(draggingEntered:), (IMP)drag_dest_entered, "Q@:@");
            class_replaceMethod(cls, @selector(draggingUpdated:), (IMP)drag_dest_updated, "Q@:@");
            class_replaceMethod(cls, @selector(draggingExited:), (IMP)drag_dest_exited, "v@:@");
            class_replaceMethod(cls, @selector(prepareForDragOperation:), (IMP)drag_dest_prepare, "B@:@");
            class_replaceMethod(cls, @selector(performDragOperation:), (IMP)drag_dest_perform, "B@:@");
            class_replaceMethod(cls, @selector(concludeDragOperation:), (IMP)drag_dest_conclude, "v@:@");
            class_replaceMethod(cls, @selector(draggingEnded:), (IMP)drag_dest_ended, "v@:@");
            class_replaceMethod(cls, @selector(wantsPeriodicDraggingUpdates), (IMP)drag_wants_periodic, "B@:");

            [view registerForDraggedTypes:@[ NSPasteboardTypeFileURL, kCpFavoriteDragType ]];
            [registered addObject:view];
        }
        return (int32_t)registered.count;
    }
}

// ---- Public FFI functions called from drag.blood ---------------------------------------------

int32_t cp_drag_has_pending_start(void) {
    return g_pending_session_start ? 1 : 0;
}

int32_t cp_drag_run_session(uint64_t box_id, int32_t dark_theme) {
    @autoreleasepool {
        if (!g_pending_session_start) return 0;
        g_pending_session_start = NO;

        NSView *view = g_pending_view;
        NSEvent *event = g_pending_event;
        NSPoint p = g_pending_pt;
        NSArray<NSString *> *files = g_pending_files;
        NSString *favPath = g_pending_fav_path;
        int32_t favIdx = g_pending_fav_idx;

        g_pending_view = nil;
        g_pending_event = nil;
        g_pending_files = nil;
        g_pending_fav_path = nil;
        g_pending_fav_idx = -1;

        if (view == nil || event == nil) return 0;

        NSMutableArray<NSDraggingItem *> *items = [NSMutableArray array];
        BOOL dark = (dark_theme != 0);

        if (favPath.length > 0) {
            NSPasteboardItem *pbItem = [[NSPasteboardItem alloc] init];
            [pbItem setString:favPath forType:kCpFavoriteDragType];
            NSDraggingItem *di = [[NSDraggingItem alloc] initWithPasteboardWriter:pbItem];
            NSImage *preview = render_drag_preview_image(@[ favPath ], [favPath lastPathComponent], dark);
            NSSize sz = preview.size;
            [di setDraggingFrame:NSMakeRect(p.x - 28.0, p.y - sz.height * 0.5, sz.width, sz.height) contents:preview];
            [items addObject:di];

            g_session_is_favorite = YES;
            g_session_fav_path = favPath;
            g_session_fav_idx = favIdx;
        } else if (files.count > 0) {
            NSImage *preview = render_drag_preview_image(files, nil, dark);
            NSSize sz = preview.size;
            NSRect anchor = NSMakeRect(p.x - 28.0, p.y - sz.height * 0.5, sz.width, sz.height);
            NSImage *blank = [[NSImage alloc] initWithSize:NSMakeSize(1.0, 1.0)];

            for (NSUInteger i = 0; i < files.count; i++) {
                NSURL *url = [NSURL fileURLWithPath:files[i]];
                NSDraggingItem *di = [[NSDraggingItem alloc] initWithPasteboardWriter:url];
                if (i == 0) {
                    [di setDraggingFrame:anchor contents:preview];
                } else {
                    [di setDraggingFrame:NSMakeRect(p.x, p.y, 1.0, 1.0) contents:blank];
                }
                [items addObject:di];
            }

            g_session_is_favorite = NO;
            g_session_fav_path = nil;
            g_session_fav_idx = -1;
        }

        if (items.count == 0) return 0;

        if (g_native_drag_source == nil) {
            g_native_drag_source = [[CpNativeDragSource alloc] init];
        }

        g_session_source_wid = (int32_t)view.window.windowNumber;
        g_active_pump_box = box_id;
        g_drag_session_active = YES;

        NSDraggingSession *session = [view beginDraggingSessionWithItems:items event:event source:g_native_drag_source];
        if (session == nil) {
            g_active_pump_box = 0;
            g_drag_session_active = NO;
            clear_all_overlays();
            reset_hover_timers();
            return 0;
        }
        session.animatesToStartingPositionsOnCancelOrFail = YES;
        session.draggingFormation = NSDraggingFormationNone;

        // Pump AppKit while the native drag session runs so CoreDrag enters & completes cleanly
        // while our cp_drag_pump_cb can render live Blood frames on spring-load / tab hover / autoscroll.
        NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 120.0;
        while (g_drag_session_active && NSProcessInfo.processInfo.systemUptime < deadline) {
            NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                            untilDate:[NSDate dateWithTimeIntervalSinceNow:0.016]
                                               inMode:NSDefaultRunLoopMode
                                              dequeue:YES];
            if (e != nil) {
                [NSApp sendEvent:e];
            }
        }

        g_active_pump_box = 0;
        g_drag_session_active = NO;
        clear_all_overlays();
        reset_hover_timers();
        return 1;
    }
}

int32_t cp_drag_set_targets(int32_t cg_wid, const uint8_t *data, size_t len) {
    @autoreleasepool {
        if (cg_wid <= 0) return 0;
        NSString *text = drag_str_from_bytes(data, len);
        CpWindowDragMap *map = [[CpWindowDragMap alloc] init];
        map.cgWid = cg_wid;

        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            if (line.length == 0) continue;
            NSArray<NSString *> *cols = [line componentsSeparatedByString:@"\t"];
            if (cols.count < 2) continue;
            NSString *tag = cols[0];
            if ([tag isEqualToString:@"T"] && cols.count >= 12) {
                CpDropTarget *t = [[CpDropTarget alloc] init];
                t.kind = [cols[1] intValue];
                t.rect = NSMakeRect([cols[2] doubleValue], [cols[3] doubleValue], [cols[4] doubleValue], [cols[5] doubleValue]);
                t.radius = [cols[6] doubleValue];
                t.paneIdx = [cols[7] intValue];
                t.tabId = (uint64_t)[cols[8] longLongValue];
                t.favIdx = [cols[9] intValue];
                t.canSpringLoad = ([cols[10] intValue] != 0);
                t.path = cols[11];
                [map.targets addObject:t];
            } else if ([tag isEqualToString:@"S"] && cols.count >= 6) {
                CpScrollZone *sz = [[CpScrollZone alloc] init];
                sz.paneIdx = [cols[1] intValue];
                sz.rect = NSMakeRect([cols[2] doubleValue], [cols[3] doubleValue], [cols[4] doubleValue], [cols[5] doubleValue]);
                [map.scrollZones addObject:sz];
            } else if ([tag isEqualToString:@"B"] && cols.count >= 5) {
                map.sidebarRect = NSMakeRect([cols[1] doubleValue], [cols[2] doubleValue], [cols[3] doubleValue], [cols[4] doubleValue]);
            } else if ([tag isEqualToString:@"F"] && cols.count >= 5) {
                map.favSectionRect = NSMakeRect([cols[1] doubleValue], [cols[2] doubleValue], [cols[3] doubleValue], [cols[4] doubleValue]);
            } else if ([tag isEqualToString:@"A"] && cols.count >= 2) {
                map.activeTabId = (uint64_t)[cols[1] longLongValue];
            }
        }

        pthread_mutex_lock(&g_drag_lock);
        if (g_window_maps == nil) {
            g_window_maps = [NSMutableDictionary dictionary];
        }
        g_window_maps[@(cg_wid)] = map;
        pthread_mutex_unlock(&g_drag_lock);
        return (int32_t)map.targets.count;
    }
}

int32_t cp_drag_has_pending_action(void) {
    pthread_mutex_lock(&g_drag_lock);
    int32_t has = (g_action_queue != nil && g_action_queue.count > 0) ? 1 : 0;
    pthread_mutex_unlock(&g_drag_lock);
    return has;
}

int32_t cp_drag_take_action(int32_t *out_kind, int32_t *out_cg_wid, int32_t *out_op,
                                int32_t *out_i1, int32_t *out_i2, uint64_t *out_u1,
                                float *out_f1, float *out_f2, float *out_f3,
                                uint8_t *target_buf, size_t target_cap, int32_t *out_target_len,
                                uint8_t *paths_buf, size_t paths_cap, int32_t *out_paths_len) {
    @autoreleasepool {
        pthread_mutex_lock(&g_drag_lock);
        if (g_action_queue == nil || g_action_queue.count == 0) {
            pthread_mutex_unlock(&g_drag_lock);
            return 0;
        }
        CpDragAction *act = g_action_queue[0];
        [g_action_queue removeObjectAtIndex:0];
        pthread_mutex_unlock(&g_drag_lock);

        *out_kind = act.kind;
        *out_cg_wid = act.cgWid;
        *out_op = act.op;
        *out_i1 = act.i1;
        *out_i2 = act.i2;
        *out_u1 = act.u1;
        *out_f1 = act.f1;
        *out_f2 = act.f2;
        *out_f3 = act.f3;

        NSData *td = [act.target dataUsingEncoding:NSUTF8StringEncoding];
        if (td != nil && td.length > 0 && td.length <= target_cap) {
            memcpy(target_buf, td.bytes, td.length);
            *out_target_len = (int32_t)td.length;
        } else {
            *out_target_len = 0;
        }

        NSData *pd = [act.paths dataUsingEncoding:NSUTF8StringEncoding];
        if (pd != nil && pd.length > 0 && pd.length <= paths_cap) {
            memcpy(paths_buf, pd.bytes, pd.length);
            *out_paths_len = (int32_t)pd.length;
        } else {
            *out_paths_len = 0;
        }

        return 1;
    }
}

int32_t cp_drag_clear_overlay(void) {
    @autoreleasepool {
        clear_all_overlays();
        reset_hover_timers();
        return 1;
    }
}

int32_t cp_drag_same_volume(const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len) {
    @autoreleasepool {
        NSString *sa = drag_str_from_bytes(a, a_len);
        NSString *sb = drag_str_from_bytes(b, b_len);
        return same_filesystem_volume(sa, sb) ? 1 : 0;
    }
}

// Creates a genuine macOS Finder Alias (bookmark file) at dst pointing to src.
int32_t cp_drag_create_alias(const uint8_t *src, size_t src_len, const uint8_t *dst, size_t dst_len) {
    @autoreleasepool {
        NSString *srcPath = drag_str_from_bytes(src, src_len);
        NSString *dstPath = drag_str_from_bytes(dst, dst_len);
        if (srcPath.length == 0 || dstPath.length == 0) return 0;

        struct stat dstSt;
        if (lstat(dstPath.fileSystemRepresentation, &dstSt) == 0) {
            return 0;
        }

        NSURL *srcURL = [NSURL fileURLWithPath:srcPath];
        NSURL *dstURL = [NSURL fileURLWithPath:dstPath];
        NSError *err = nil;
        NSData *bookmark = [srcURL bookmarkDataWithOptions:NSURLBookmarkCreationSuitableForBookmarkFile
                            includingResourceValuesForKeys:nil
                                             relativeToURL:nil
                                                     error:&err];
        if (bookmark == nil) return 0;
        BOOL ok = [NSURL writeBookmarkData:bookmark toURL:dstURL options:0 error:&err];
        return ok ? 1 : 0;
    }
}

// Native macOS conflict dialog: Replace (1), Keep Both (2), Skip (3), Cancel (4).
// Sets *out_apply_all = 1 if user checked "Apply to all".
int32_t cp_drag_confirm_conflict(const uint8_t *name, size_t name_len,
                                     const uint8_t *dest_dir, size_t dest_len,
                                     int32_t op_kind, int32_t remaining, int32_t *out_apply_all) {
    @autoreleasepool {
        *out_apply_all = 0;
        NSString *itemName = drag_str_from_bytes(name, name_len);
        NSString *destName = [drag_str_from_bytes(dest_len > 0 ? dest_dir : NULL, dest_len) lastPathComponent];
        NSString *verb = (op_kind == DROP_OP_COPY) ? @"copying" : (op_kind == DROP_OP_ALIAS ? @"creating an alias for" : @"moving");

        NSAlert *alert = [[NSAlert alloc] init];
        alert.alertStyle = NSAlertStyleWarning;
        alert.messageText = [NSString stringWithFormat:@"An item named “%@” already exists in this location.", itemName];
        alert.informativeText = [NSString stringWithFormat:@"Do you want to replace it in “%@” with the one you’re %@?",
                                 destName.length > 0 ? destName : @"this folder", verb];

        [alert addButtonWithTitle:@"Replace"];
        [alert addButtonWithTitle:@"Keep Both"];
        [alert addButtonWithTitle:@"Skip"];
        [alert addButtonWithTitle:@"Cancel"];

        if (remaining > 1) {
            alert.showsSuppressionButton = YES;
            alert.suppressionButton.title = @"Apply to all";
        }

        NSModalResponse resp = [alert runModal];
        if (remaining > 1 && alert.suppressionButton.state == NSControlStateValueOn) {
            *out_apply_all = 1;
        }
        if (resp == NSAlertFirstButtonReturn) return 1;  // Replace
        if (resp == NSAlertSecondButtonReturn) return 2; // Keep Both
        if (resp == NSAlertThirdButtonReturn) return 3;  // Skip
        return 4;                                         // Cancel
    }
}

// ---- Real <NSDraggingInfo>-conforming test harness for in-process QA & verification ----------

@interface CpSyntheticDraggingInfo : NSObject <NSDraggingInfo>
@property (nonatomic, strong) NSWindow *destWin;
@property (nonatomic, assign) NSPoint loc;
@property (nonatomic, assign) NSDragOperation mask;
@property (nonatomic, strong) NSPasteboard *pboard;
@end

@implementation CpSyntheticDraggingInfo
- (NSWindow *)draggingDestinationWindow { return self.destWin; }
- (NSDragOperation)draggingSourceOperationMask { return self.mask; }
- (NSPoint)draggingLocation { return self.loc; }
- (NSPoint)draggedImageLocation { return self.loc; }
- (NSImage *)draggedImage { return nil; }
- (NSPasteboard *)draggingPasteboard { return self.pboard; }
- (id)draggingSource { return nil; }
- (NSInteger)draggingSequenceNumber { return 1; }
- (void)slideDraggedImageTo:(NSPoint)screenPoint { (void)screenPoint; }
- (NSDraggingFormation)draggingFormation { return NSDraggingFormationNone; }
- (void)setDraggingFormation:(NSDraggingFormation)formation { (void)formation; }
- (BOOL)animatesToDestination { return NO; }
- (void)setAnimatesToDestination:(BOOL)flag { (void)flag; }
- (NSInteger)numberOfValidItemsForDrop { return 1; }
- (void)setNumberOfValidItemsForDrop:(NSInteger)count { (void)count; }
- (void)enumerateDraggingItemsWithOptions:(NSDraggingItemEnumerationOptions)enumOpts
                                  forView:(NSView *)view
                                  classes:(NSArray<Class> *)classArray
                            searchOptions:(NSDictionary<NSPasteboardReadingOptionKey, id> *)searchOptions
                               usingBlock:(void (^)(NSDraggingItem *, NSInteger, BOOL *))block {
    (void)enumOpts; (void)view; (void)classArray; (void)searchOptions; (void)block;
}
- (void)resetSpringLoading {}
- (NSSpringLoadingHighlight)springLoadingHighlight { return NSSpringLoadingHighlightNone; }
@end

// Simulates real NSDraggingDestination selectors on the window's UiMetalView using a real
// unique NSPasteboard and <NSDraggingInfo>-conforming object (never touches user's pasteboard or mouse).
// phase: 1=enter, 2=update, 3=exit, 4=perform, 5=cancel(escape), 6=fav_drag_out_remove
// mods: 0=default(every), 1=Option(copy), 2=Cmd+Option(alias), 3=Cmd(move), 4=favorite_drag
int32_t cp_drag_qa_simulate(int32_t cg_wid, int32_t phase, float x, float y,
                                int32_t mods, float sim_time,
                                const uint8_t *paths, size_t len) {
    @autoreleasepool {
        NSWindow *win = nil;
        NSView *view = nil;
        for (NSWindow *w in NSApp.windows) {
            if (cg_wid <= 0 || (int32_t)w.windowNumber == cg_wid) {
                view = find_blood_view(w.contentView);
                if (view != nil) {
                    win = w;
                    break;
                }
            }
        }
        if (win == nil || view == nil) return -1;

        cp_drag_install_drop_targets();

        NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
        [pb clearContents];
        NSString *raw = drag_str_from_bytes(paths, len);
        if (mods == 4) {
            [pb setString:raw forType:kCpFavoriteDragType];
            g_session_fav_idx = 0;
            CpWindowDragMap *map = map_for_window(win);
            if (map != nil) {
                for (CpDropTarget *t in map.targets) {
                    if (t.kind == TARGET_SIDEBAR_ITEM && t.favIdx >= 0 && [clean_path(t.path) isEqualToString:clean_path(raw)]) {
                        g_session_fav_idx = t.favIdx;
                        break;
                    }
                }
            }
        } else if (raw.length > 0) {
            NSMutableArray<NSURL *> *urls = [NSMutableArray array];
            for (NSString *p in [raw componentsSeparatedByString:@"\n"]) {
                if (p.length > 0) [urls addObject:[NSURL fileURLWithPath:p]];
            }
            [pb writeObjects:urls];
        }

        CpSyntheticDraggingInfo *info = [[CpSyntheticDraggingInfo alloc] init];
        info.destWin = win;
        info.loc = [view convertPoint:NSMakePoint(x, y) toView:nil];
        info.pboard = pb;
        if (mods == 1) info.mask = NSDragOperationCopy;
        else if (mods == 2) info.mask = NSDragOperationLink;
        else if (mods == 3) info.mask = NSDragOperationMove;
        else if (mods == 4) info.mask = NSDragOperationMove;
        else info.mask = NSDragOperationCopy | NSDragOperationMove | NSDragOperationGeneric | NSDragOperationLink;

        g_sim_time_override = (sim_time > 0.0f) ? (NSTimeInterval)sim_time : 0.0;
        int32_t ret = 0;
        id<NSDraggingDestination> dest = (id<NSDraggingDestination>)view;

        if (phase == 1) {
            ret = (int32_t)[dest draggingEntered:info];
        } else if (phase == 2) {
            ret = (int32_t)[dest draggingUpdated:info];
        } else if (phase == 3) {
            [dest draggingExited:info];
            ret = 1;
        } else if (phase == 4) {
            BOOL ok = [dest performDragOperation:info];
            [dest concludeDragOperation:info];
            ret = ok ? 1 : 0;
        } else if (phase == 5) {
            // Simulate Escape cancellation during drag
            g_escape_canceled = YES;
            clear_all_overlays();
            reset_hover_timers();
            CpDragAction *act = [[CpDragAction alloc] init];
            act.kind = DRAG_ACT_CANCEL;
            act.cgWid = (int32_t)win.windowNumber;
            act.i1 = g_spring_opened_any ? 1 : 0;
            g_spring_opened_any = NO;
            push_drag_action(act, NO);
            ret = 1;
        } else if (phase == 6) {
            // Simulate dragging a favorite outside sidebar & releasing (remove favorite without deleting folder)
            clear_all_overlays();
            reset_hover_timers();
            CpDragAction *act = [[CpDragAction alloc] init];
            act.kind = DRAG_ACT_FAV_REMOVE;
            act.cgWid = (int32_t)win.windowNumber;
            act.target = raw;
            push_drag_action(act, NO);
            ret = 1;
        }

        g_sim_time_override = 0.0;
        [pb releaseGlobally];
        return ret;
    }
}

// Exports the real rendered drag preview NSImage to a PNG file for visual QA inspection.
int32_t cp_drag_export_preview_png(const uint8_t *paths, size_t paths_len,
                                       const uint8_t *out_png, size_t out_len, int32_t dark_theme) {
    @autoreleasepool {
        NSString *joined = drag_str_from_bytes(paths, paths_len);
        NSString *outPath = drag_str_from_bytes(out_png, out_len);
        if (joined.length == 0 || outPath.length == 0) return 0;

        NSMutableArray<NSString *> *list = [NSMutableArray array];
        for (NSString *p in [joined componentsSeparatedByString:@"\n"]) {
            if (p.length > 0) [list addObject:p];
        }
        NSImage *img = render_drag_preview_image(list, nil, dark_theme != 0);
        if (img == nil) return 0;

        NSSize sz = img.size;
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                        pixelsWide:(NSInteger)(sz.width * 2.0)
                                                                        pixelsHigh:(NSInteger)(sz.height * 2.0)
                                                                     bitsPerSample:8
                                                                   samplesPerPixel:4
                                                                          hasAlpha:YES
                                                                          isPlanar:NO
                                                                    colorSpaceName:NSCalibratedRGBColorSpace
                                                                       bytesPerRow:0
                                                                      bitsPerPixel:0];
        rep.size = sz;
        [NSGraphicsContext saveGraphicsState];
        [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithBitmapImageRep:rep]];
        [img drawInRect:NSMakeRect(0, 0, sz.width, sz.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        [NSGraphicsContext restoreGraphicsState];

        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (png == nil) return 0;
        return [png writeToFile:outPath atomically:YES] ? 1 : 0;
    }
}

// Returns current overlay highlight state as JSON for deterministic QA verification.
int32_t cp_drag_debug_state(int32_t cg_wid, uint8_t *out_buf, size_t cap) {
    @autoreleasepool {
        NSWindow *win = nil;
        NSView *view = nil;
        for (NSWindow *w in NSApp.windows) {
            if (cg_wid <= 0 || (int32_t)w.windowNumber == cg_wid) {
                view = find_blood_view(w.contentView);
                if (view != nil) {
                    win = w;
                    break;
                }
            }
        }
        CpDragOverlayView *ov = (view != nil) ? overlay_for_view(view) : nil;
        CpWindowDragMap *map = (win != nil) ? map_for_window(win) : nil;

        NSDictionary *d = @{
            @"hl_mode": @(ov ? ov.hlMode : 0),
            @"hl_hidden": @(ov ? ov.isHidden : YES),
            @"hl_target_kind": @(ov ? ov.hlTargetKind : 0),
            @"hl_path": (ov && ov.hlPath) ? ov.hlPath : @"",
            @"hl_insert_idx": @(ov ? ov.hlInsertIdx : -1),
            @"hl_x": @(ov ? ov.hlRect.origin.x : 0.0),
            @"hl_y": @(ov ? ov.hlRect.origin.y : 0.0),
            @"hl_w": @(ov ? ov.hlRect.size.width : 0.0),
            @"hl_h": @(ov ? ov.hlRect.size.height : 0.0),
            @"last_op": @(ov ? (NSInteger)ov.lastDragOp : 0),
            @"target_count": @(map ? map.targets.count : 0),
            @"scroll_zone_count": @(map ? map.scrollZones.count : 0),
            @"spring_opened": @(g_spring_opened_any),
            @"session_active": @(g_drag_session_active),
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
        if (json == nil || json.length > cap) return 0;
        memcpy(out_buf, json.bytes, json.length);
        return (int32_t)json.length;
    }
}

int32_t cp_drag_list_targets(int32_t cg_wid, uint8_t *out_buf, size_t cap) {
    @autoreleasepool {
        NSWindow *win = nil;
        for (NSWindow *w in NSApp.windows) {
            if (cg_wid <= 0 || (int32_t)w.windowNumber == cg_wid) {
                if (find_blood_view(w.contentView) != nil) {
                    win = w;
                    break;
                }
            }
        }
        CpWindowDragMap *map = (win != nil) ? map_for_window(win) : nil;
        NSMutableArray *arr = [NSMutableArray array];
        if (map != nil) {
            for (CpDropTarget *t in map.targets) {
                [arr addObject:@{
                    @"kind": @(t.kind),
                    @"path": t.path ?: @"",
                    @"pane": @(t.paneIdx),
                    @"tab_id": @(t.tabId),
                    @"fav_idx": @(t.favIdx),
                    @"spring": @(t.canSpringLoad),
                    @"x": @(t.rect.origin.x),
                    @"y": @(t.rect.origin.y),
                    @"w": @(t.rect.size.width),
                    @"h": @(t.rect.size.height),
                }];
            }
        }
        NSDictionary *wrap = @{
            @"targets": arr,
            @"fav_section": map ? @{
                @"x": @(map.favSectionRect.origin.x),
                @"y": @(map.favSectionRect.origin.y),
                @"w": @(map.favSectionRect.size.width),
                @"h": @(map.favSectionRect.size.height),
            } : @{},
            @"sidebar": map ? @{
                @"x": @(map.sidebarRect.origin.x),
                @"y": @(map.sidebarRect.origin.y),
                @"w": @(map.sidebarRect.size.width),
                @"h": @(map.sidebarRect.size.height),
            } : @{},
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:wrap options:0 error:nil];
        if (json == nil || json.length > cap) return 0;
        memcpy(out_buf, json.bytes, json.length);
        return (int32_t)json.length;
    }
}

void cp_drag_on_window_will_close(NSWindow *win) {
    if (win == nil) return;
    int32_t wid = (int32_t)win.windowNumber;
    pthread_mutex_lock(&g_drag_lock);
    if (g_window_maps != nil && wid > 0) {
        [g_window_maps removeObjectForKey:@(wid)];
    }
    pthread_mutex_unlock(&g_drag_lock);
    if (g_left_down != nil && g_left_down.window == win) {
        g_left_down = nil;
    }
}
