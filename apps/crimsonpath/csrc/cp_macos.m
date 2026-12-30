#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#import "cp_tags.h"
#import "cp_updater.h"
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <limits.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <unistd.h>

enum {
    CP_EVT_NONE            = 0,
    CP_EVT_OPEN_SETTINGS   = 1,
    CP_EVT_ABOUT_MAC       = 2,
    CP_EVT_NEW_FOLDER      = 3,
    CP_EVT_NEW_WORKSPACE   = 4,
    CP_EVT_TIDY_DOWNLOADS  = 5,
    CP_EVT_TRASH_SELECTED  = 6,
    CP_EVT_UNDO            = 7,
    CP_EVT_TOGGLE_DUAL     = 8,
    CP_EVT_TOGGLE_HIDDEN   = 9,
    CP_EVT_GLOBAL_SEARCH   = 10,
    CP_EVT_GO_PATH         = 11,
    CP_EVT_PEEK            = 12,
    CP_EVT_FS_CHANGED      = 15,
    CP_EVT_SIZES_READY     = 30,
    CP_EVT_NEW_WINDOW        = 16,
    CP_EVT_NEW_TAB           = 17,
    CP_EVT_CLOSE_TAB         = 18,
    CP_EVT_REOPEN_TAB        = 19,
    CP_EVT_NEXT_TAB          = 20,
    CP_EVT_PREV_TAB          = 21,
    CP_EVT_SHOW_ALL_TABS     = 22,
    CP_EVT_GO_DESKTOP        = 23,
    CP_EVT_TOGGLE_TAB_BAR    = 24,
    CP_EVT_MOVE_TAB_NEW_WIN  = 25,
    CP_EVT_MERGE_WINDOWS     = 26,
    CP_EVT_CLOSE_OTHER_TABS  = 27,
    CP_EVT_IPC_OPEN          = 28,
    CP_EVT_CLOSE_WINDOW      = 29,
    CP_EVT_DRAG_WAKE         = 31,
    CP_EVT_RENAME_COMMIT     = 32,
    CP_EVT_RENAME_CANCEL     = 33,
    CP_EVT_MD_IMAGE          = 35,
    CP_EVT_TOGGLE_LIST_COL   = 36,
    CP_EVT_CONNECT_SERVER    = 37,
    CP_EVT_GO_NETWORK        = 38,
    CP_EVT_GET_INFO          = 39,
};

typedef struct {
    int32_t kind;
    float   x;
    float   y;
    int32_t cg_wid;
} CpMacOsEvent;

#define CP_QUEUE_CAP 64

@interface CpDirectoryWatch : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) dispatch_source_t source;
@property (nonatomic) BOOL cancelled;
@end

@implementation CpDirectoryWatch
@end

static pthread_mutex_t  g_lock = PTHREAD_MUTEX_INITIALIZER;
static CpMacOsEvent g_queue[CP_QUEUE_CAP];
static int              g_head = 0;
static int              g_tail = 0;
static int              g_pipe[2] = { -1, -1 };
static BOOL             g_initialized = NO;
static id               g_event_monitor = nil;
static atomic_bool      g_fs_pending = false;
static atomic_bool      g_sizes_pending = false;
static NSMutableDictionary<NSString *, CpDirectoryWatch *> *g_watches = nil;
static NSMutableSet<NSString *> *g_fs_changed_dirs = nil;
static BOOL             g_fs_changed_overflow = NO;
static BOOL             g_fs_debounce_armed = NO;
static dispatch_queue_t g_watch_queue = nil;
static pthread_mutex_t  g_size_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSString *, id> *g_bundle_sizes = nil;
static NSMutableSet<NSString *> *g_bundle_inflight = nil;
static dispatch_queue_t g_size_queue = nil;

static NSString *nsstring_from_bytes(const uint8_t *bytes, size_t len);
static int              g_ipc_listen_fd = -1;
static dispatch_source_t g_ipc_source = nil;
static char             g_ipc_sock_path[104] = { 0 };
static NSMutableArray<NSString *> *g_ipc_paths = nil;
static BOOL             g_reopen_hooked = NO;

static void enqueue_event_wid(int32_t kind, float x, float y, int32_t cg_wid) {
    pthread_mutex_lock(&g_lock);
    int next_tail = (g_tail + 1) % CP_QUEUE_CAP;
    if (next_tail != g_head) {
        g_queue[g_tail].kind   = kind;
        g_queue[g_tail].x      = x;
        g_queue[g_tail].y      = y;
        g_queue[g_tail].cg_wid = cg_wid;
        g_tail = next_tail;
    }
    int write_fd = g_pipe[1];
    pthread_mutex_unlock(&g_lock);

    if (write_fd >= 0) {
        uint8_t b = 1;
        ssize_t _ignored = write(write_fd, &b, 1);
        (void)_ignored;
    }
}

static void enqueue_event(int32_t kind, float x, float y) {
    int32_t kwid = 0;
    if ([NSThread isMainThread] && NSApp != nil) {
        NSWindow *kw = [NSApp keyWindow];
        if (kw != nil) {
            kwid = (int32_t)[kw windowNumber];
        }
    }
    enqueue_event_wid(kind, x, y, kwid);
}

static void enqueue_ipc_path(NSString *path) {
    pthread_mutex_lock(&g_lock);
    if (g_ipc_paths == nil) {
        g_ipc_paths = [[NSMutableArray alloc] init];
    }
    [g_ipc_paths addObject:(path != nil ? path : @"")];
    pthread_mutex_unlock(&g_lock);
    enqueue_event_wid(CP_EVT_IPC_OPEN, 0.0f, 0.0f, 0);
}

@interface CpMenuTarget : NSObject
@end

@implementation CpMenuTarget
- (void)onCheckForUpdates:(id)sender {
    (void)sender;
    cp_updater_request_check();
}

- (void)onToggleAutomaticUpdates:(NSMenuItem *)sender {
    cp_updater_toggle_automatic();
    sender.state = cp_updater_automatic() ? NSControlStateValueOn : NSControlStateValueOff;
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(onToggleAutomaticUpdates:)) {
        item.state = cp_updater_automatic() ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (item.action == @selector(onToggleAutomaticUpdates:) || item.action == @selector(onCheckForUpdates:)) {
        return cp_updater_enabled();
    }
    return YES;
}

- (void)onAboutCrimsonPath:(id)sender {
    (void)sender;
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *shortVer = [info[@"CFBundleShortVersionString"] isKindOfClass:[NSString class]]
        ? info[@"CFBundleShortVersionString"] : @"";
    if (shortVer.length == 0) shortVer = @"0.1.1";
    NSString *buildVer = [info[@"CFBundleVersion"] isKindOfClass:[NSString class]]
        ? info[@"CFBundleVersion"] : @"";
    if (buildVer.length == 0) buildVer = @"1";
    [NSApp orderFrontStandardAboutPanelWithOptions:@{
        NSAboutPanelOptionApplicationName: @"CrimsonPath",
        NSAboutPanelOptionApplicationVersion: shortVer,
        NSAboutPanelOptionVersion: buildVer,
    }];
}
- (void)onOpenSettings:(id)sender { (void)sender; enqueue_event(CP_EVT_OPEN_SETTINGS, 0.0f, 0.0f); }
- (void)onAboutMac:(id)sender { (void)sender; enqueue_event(CP_EVT_ABOUT_MAC, 0.0f, 0.0f); }
- (void)onNewFolder:(id)sender { (void)sender; enqueue_event(CP_EVT_NEW_FOLDER, 0.0f, 0.0f); }
- (void)onNewWorkspace:(id)sender { (void)sender; enqueue_event(CP_EVT_NEW_WORKSPACE, 0.0f, 0.0f); }
- (void)onTidyDownloads:(id)sender { (void)sender; enqueue_event(CP_EVT_TIDY_DOWNLOADS, 0.0f, 0.0f); }
- (void)onTrashSelected:(id)sender { (void)sender; enqueue_event(CP_EVT_TRASH_SELECTED, 0.0f, 0.0f); }
- (void)onUndo:(id)sender { (void)sender; enqueue_event(CP_EVT_UNDO, 0.0f, 0.0f); }
- (void)onToggleDual:(id)sender { (void)sender; enqueue_event(CP_EVT_TOGGLE_DUAL, 0.0f, 0.0f); }
- (void)onToggleHidden:(id)sender { (void)sender; enqueue_event(CP_EVT_TOGGLE_HIDDEN, 0.0f, 0.0f); }
- (void)onGlobalSearch:(id)sender { (void)sender; enqueue_event(CP_EVT_GLOBAL_SEARCH, 0.0f, 0.0f); }
- (void)onGoPath:(id)sender { (void)sender; enqueue_event(CP_EVT_GO_PATH, 0.0f, 0.0f); }
- (void)onPeek:(id)sender { (void)sender; enqueue_event(CP_EVT_PEEK, 0.0f, 0.0f); }
- (void)onNewWindow:(id)sender { (void)sender; enqueue_event(CP_EVT_NEW_WINDOW, 0.0f, 0.0f); }
- (void)onNewTab:(id)sender { (void)sender; enqueue_event(CP_EVT_NEW_TAB, 0.0f, 0.0f); }
- (void)onCloseTab:(id)sender { (void)sender; enqueue_event(CP_EVT_CLOSE_TAB, 0.0f, 0.0f); }
- (void)onCloseWindow:(id)sender { (void)sender; enqueue_event(CP_EVT_CLOSE_WINDOW, 0.0f, 0.0f); }
- (void)onReopenTab:(id)sender { (void)sender; enqueue_event(CP_EVT_REOPEN_TAB, 0.0f, 0.0f); }
- (void)onNextTab:(id)sender { (void)sender; enqueue_event(CP_EVT_NEXT_TAB, 0.0f, 0.0f); }
- (void)onPrevTab:(id)sender { (void)sender; enqueue_event(CP_EVT_PREV_TAB, 0.0f, 0.0f); }
- (void)onShowAllTabs:(id)sender { (void)sender; enqueue_event(CP_EVT_SHOW_ALL_TABS, 0.0f, 0.0f); }
- (void)onGoDesktop:(id)sender { (void)sender; enqueue_event(CP_EVT_GO_DESKTOP, 0.0f, 0.0f); }
- (void)onToggleTabBar:(id)sender { (void)sender; enqueue_event(CP_EVT_TOGGLE_TAB_BAR, 0.0f, 0.0f); }
- (void)onMoveTabNewWin:(id)sender { (void)sender; enqueue_event(CP_EVT_MOVE_TAB_NEW_WIN, 0.0f, 0.0f); }
- (void)onMergeWindows:(id)sender { (void)sender; enqueue_event(CP_EVT_MERGE_WINDOWS, 0.0f, 0.0f); }
- (void)onCloseOtherTabs:(id)sender { (void)sender; enqueue_event(CP_EVT_CLOSE_OTHER_TABS, 0.0f, 0.0f); }
- (void)onConnectServer:(id)sender { (void)sender; enqueue_event(CP_EVT_CONNECT_SERVER, 0.0f, 0.0f); }
- (void)onGoNetwork:(id)sender { (void)sender; enqueue_event(CP_EVT_GO_NETWORK, 0.0f, 0.0f); }
- (void)onGetInfo:(id)sender {
    (void)sender;
    NSWindow *kw = (NSApp != nil) ? [NSApp keyWindow] : nil;
    if (kw != nil && [NSStringFromClass([kw class]) isEqualToString:@"CpGetInfoWindow"]) {
        return;
    }
    enqueue_event(CP_EVT_GET_INFO, 0.0f, 0.0f);
}
- (void)onToggleListColumn:(NSMenuItem *)sender {
    if (sender == nil) return;
    enqueue_event(CP_EVT_TOGGLE_LIST_COL, (float)sender.tag, 0.0f);
}
@end

static CpMenuTarget *g_menu_target = nil;

static void set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) {
        (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    }
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) {
        (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
    }
}

// ---- Right button, drag and drop --------------------------------------------------------------
// Blood's macOS host only forwards the left button and has no drag and drop, so we feed its event
// queue ourselves: the button sits in bits 16..17 of `mods`, coordinates are points * 16.
extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

enum { UI_MOVE = 3, UI_DOWN = 4, UI_UP = 5, UI_LEFT = 0, UI_RIGHT = 1, UI_MIDDLE = 2, UI_CTRL = 8 };

static NSEvent *g_left_down = nil;
static NSString *g_drop_paths = nil;
static int32_t g_drop_copy = 0;
static BOOL g_ctrl_click = NO;

// Provided by cp_drag.m
extern void cp_drag_on_left_down(NSView *view, NSEvent *event);
extern void cp_drag_on_left_up(void);
extern BOOL cp_drag_on_key_down(NSEvent *event);
extern BOOL cp_drag_try_begin(NSView *view, NSEvent *event);
extern int32_t cp_drag_arm_files(const uint8_t *paths, size_t len);
extern int32_t cp_drag_install_drop_targets(void);

void cp_macos_enqueue_drag_wake(int32_t cg_wid) {
    enqueue_event_wid(CP_EVT_DRAG_WAKE, 0.0f, 0.0f, cg_wid);
}

// A web picture for the Markdown preview finished downloading (cp_md.m).
void cp_macos_enqueue_md_wake(void) {
    enqueue_event_wid(CP_EVT_MD_IMAGE, 0.0f, 0.0f, 0);
}

static NSView *blood_view(NSView *view) {
    if (view == nil || [NSStringFromClass([view class]) isEqualToString:@"UiMetalView"]) {
        return view;
    }
    for (NSView *sub in view.subviews) {
        NSView *found = blood_view(sub);
        if (found != nil) {
            return found;
        }
    }
    return nil;
}

static void post_pointer(NSView *view, int kind, int button, int mods, NSPoint p) {
    uint64_t host = [[view valueForKey:@"shellHandle"] unsignedLongLongValue];
    if (host != 0) {
        blood_ui_post_event(host, (uint64_t)kind, (uint64_t)(mods | (button << 16)), llround(p.x * 16.0), llround(p.y * 16.0));
    }
}

static NSEvent *handle_mouse(NSEvent *event) {
    NSView *cv = event.window.contentView;
    NSView *view = blood_view(cv);
    if (view == nil) {
        return event;
    }
    // Let hosted sibling NSViews above UiMetalView (e.g. native toolbar) handle their own mouse/right-click events.
    if (cv != nil) {
        NSPoint cvPt = cv.superview ? [cv.superview convertPoint:event.locationInWindow fromView:nil] : event.locationInWindow;
        NSView *hit = [cv hitTest:cvPt];
        if (hit != nil && hit != view && ![hit isDescendantOf:view]) {
            return event;
        }
    }
    NSPoint p = [view convertPoint:event.locationInWindow fromView:nil];
    NSEventType type = event.type;
    BOOL ctrl_down = type == NSEventTypeLeftMouseDown && (event.modifierFlags & NSEventModifierFlagControl) != 0;
    if (type == NSEventTypeRightMouseDown || ctrl_down) {
        if (!NSPointInRect(p, view.bounds)) {
            return event;
        }
        g_ctrl_click = ctrl_down;
        post_pointer(view, UI_DOWN, UI_RIGHT, 0, p);
        return nil;
    }
    if (type == NSEventTypeRightMouseUp || (type == NSEventTypeLeftMouseUp && g_ctrl_click)) {
        g_ctrl_click = NO;
        post_pointer(view, UI_UP, UI_RIGHT, 0, p);
        return nil;
    }
    if (type == NSEventTypeLeftMouseDown) {
        g_left_down = event;
        cp_drag_on_left_down(view, event);
    } else if (type == NSEventTypeLeftMouseUp) {
        g_left_down = nil;
        cp_drag_on_left_up();
    } else if (type == NSEventTypeLeftMouseDragged) {
        if (cp_drag_try_begin(view, event)) {
            g_left_down = nil;
            return nil;
        }
    }
    return event;
}

// Files for the press Blood just handled; ignored if the button is already up again.
int32_t cp_macos_arm_drag(const uint8_t *paths, size_t len) {
    return cp_drag_arm_files(paths, len);
}

// A middle click at the drop point lets the row under it say which folder it is.
static void deliver_drop(NSView *view, NSString *paths, BOOL copy, NSPoint p) {
    g_drop_paths = paths;
    g_drop_copy = copy ? 1 : 0;
    post_pointer(view, UI_DOWN, UI_MIDDLE, 0, p);
    post_pointer(view, UI_UP, UI_MIDDLE, 0, p);
}

int32_t cp_macos_install_drop_targets(void) {
    return cp_drag_install_drop_targets();
}

int32_t cp_macos_take_drop(uint8_t *out, size_t cap, int32_t *copy) {
    @autoreleasepool {
        NSData *data = [g_drop_paths dataUsingEncoding:NSUTF8StringEncoding];
        g_drop_paths = nil;
        if (data == nil || data.length > cap) {
            return 0;
        }
        memcpy(out, data.bytes, data.length);
        *copy = g_drop_copy;
        return (int32_t)data.length;
    }
}

// ---- Finder-style inline rename ----
// One editor app-wide: a view that clips to the file area, holding a native text field on the item's name.

@interface CpRenameClip : NSView <NSTextFieldDelegate>
@property (strong) NSTextField *field;
@property (copy) NSString *path;
@property int32_t wid;
@property BOOL centered;
@property NSRect anchor; // the drawn name, in this view's coordinates
- (void)layoutField;
@end

static CpRenameClip *g_rename = nil;
static NSString *g_rename_done = nil; // finished path, until the app has applied the result
static NSString *g_rename_text = nil;

static void rename_remove(void) {
    CpRenameClip *c = g_rename;
    if (c == nil) {
        return;
    }
    g_rename = nil; // first, so ending the edit below cannot report a second result
    c.field.delegate = nil;
    NSWindow *win = c.window;
    NSView *metal = win != nil ? blood_view(win.contentView) : nil;
    if (metal != nil) {
        [win makeFirstResponder:metal];
    }
    [c removeFromSuperview];
}

static void rename_finish(BOOL commit) {
    CpRenameClip *c = g_rename;
    if (c == nil) {
        return;
    }
    g_rename_text = [c.field.stringValue stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    g_rename_done = c.path;
    int32_t wid = c.wid;
    rename_remove();
    enqueue_event_wid(commit ? CP_EVT_RENAME_COMMIT : CP_EVT_RENAME_CANCEL, 0.0f, 0.0f, wid);
}

@implementation CpRenameClip
- (BOOL)isFlipped { return YES; }

// Only the text field takes clicks; the rest of the file area stays with the app.
- (NSView *)hitTest:(NSPoint)point {
    NSView *hit = [super hitTest:point];
    return hit == self ? nil : hit;
}

- (void)layoutField {
    NSRect a = self.anchor;
    CGFloat want = ceil([self.field.stringValue sizeWithAttributes:@{ NSFontAttributeName : self.field.font }].width) + 14.0;
    CGFloat w = MIN(MAX(want, 44.0), MAX(a.size.width, 44.0));
    // Icon view wraps a long name onto more lines, list view keeps one line and scrolls.
    CGFloat h = self.centered ? ceil([self.field.cell cellSizeForBounds:NSMakeRect(0, 0, w, 10000)].height) : a.size.height;
    CGFloat x = self.centered ? NSMidX(a) - w / 2.0 : a.origin.x - 3.0;
    self.field.frame = NSMakeRect(x, a.origin.y - 1.0, w, MAX(h, a.size.height) + 2.0);
}

- (void)controlTextDidChange:(NSNotification *)note {
    (void)note;
    [self layoutField];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)sel {
    (void)control;
    (void)textView;
    if (sel == @selector(insertNewline:) || sel == @selector(insertTab:) || sel == @selector(insertBacktab:)) {
        rename_finish(YES);
        return YES;
    }
    if (sel == @selector(cancelOperation:)) {
        rename_finish(NO);
        return YES;
    }
    return NO;
}

- (void)controlTextDidEndEditing:(NSNotification *)note {
    (void)note;
    rename_finish(YES);
}
@end

int32_t cp_macos_rename_show(int32_t cg_wid, const uint8_t *path, size_t len,
                                 float x, float y, float w, float h,
                                 float vx, float vy, float vw, float vh,
                                 int32_t centered, int32_t keep_ext) {
    @autoreleasepool {
        NSString *p = nsstring_from_bytes(path, len);
        if (p.length == 0 || [p isEqualToString:g_rename_done]) {
            return 0;
        }
        NSWindow *win = nil;
        for (NSWindow *it in NSApp.windows) {
            if ((int32_t)it.windowNumber == cg_wid) {
                win = it;
            }
        }
        NSView *metal = win != nil ? blood_view(win.contentView) : nil;
        if (metal == nil) {
            return 0;
        }
        if (g_rename != nil && (g_rename.wid != cg_wid || ![g_rename.path isEqualToString:p])) {
            rename_remove();
        }
        CpRenameClip *c = g_rename;
        BOOL fresh = c == nil;
        if (fresh) {
            c = [[CpRenameClip alloc] initWithFrame:NSZeroRect];
            c.clipsToBounds = YES;
            c.path = p;
            c.wid = cg_wid;
            c.centered = centered != 0;
            NSTextField *f = [[NSTextField alloc] initWithFrame:NSZeroRect];
            f.stringValue = p.lastPathComponent;
            f.font = [NSFont systemFontOfSize:13.0];
            f.alignment = centered ? NSTextAlignmentCenter : NSTextAlignmentLeft;
            f.bezeled = NO;
            f.bordered = YES;
            f.drawsBackground = YES;
            f.backgroundColor = NSColor.textBackgroundColor;
            f.cell.wraps = centered != 0;
            f.cell.scrollable = centered == 0;
            f.cell.lineBreakMode = centered ? NSLineBreakByCharWrapping : NSLineBreakByClipping;
            f.delegate = c;
            c.field = f;
            [c addSubview:f];
            [win.contentView addSubview:c positioned:NSWindowAbove relativeTo:metal];
            g_rename = c;
        }
        c.frame = [metal convertRect:NSMakeRect(vx, vy, vw, vh) toView:win.contentView];
        c.anchor = [c convertRect:[metal convertRect:NSMakeRect(x, y, w, h) toView:nil] fromView:nil];
        [c layoutField];
        if (fresh) {
            [win makeFirstResponder:c.field];
            // Like Finder, select the name and leave the extension alone.
            NSString *name = c.field.stringValue;
            NSUInteger sel = keep_ext ? name.stringByDeletingPathExtension.length : name.length;
            [c.field.currentEditor setSelectedRange:NSMakeRange(0, sel)];
        }
        return 1;
    }
}

int32_t cp_macos_rename_hide(void) {
    @autoreleasepool {
        g_rename_done = nil;
        rename_remove();
        return 1;
    }
}

int32_t cp_macos_rename_take(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSData *data = [g_rename_text dataUsingEncoding:NSUTF8StringEncoding];
        g_rename_text = nil;
        if (data == nil || data.length > cap) {
            return 0;
        }
        memcpy(out, data.bytes, data.length);
        return (int32_t)data.length;
    }
}

// QA only: 1 down, 2 up, 3 drag, 4 right down, 5 right up, 6 key (clicks = key code), 7 drop.
int32_t cp_macos_synth(int32_t kind, float x, float y, int32_t clicks, int32_t mods, const uint8_t *text, size_t len) {
    @autoreleasepool {
        NSWindow *win = nil;
        NSView *view = nil;
        for (NSWindow *w in NSApp.windows) {
            view = blood_view(w.contentView);
            if (view != nil) {
                win = w;
                break;
            }
        }
        if (view == nil) {
            return 0;
        }
        NSString *chars = nsstring_from_bytes(text, len);
        if (kind == 7) {
            deliver_drop(view, chars, mods != 0, NSMakePoint(x, y));
            return 1;
        }
        NSEventModifierFlags flags = ((mods & 1) ? NSEventModifierFlagCommand : 0) | ((mods & 2) ? NSEventModifierFlagShift : 0)
            | ((mods & 8) ? NSEventModifierFlagControl : 0);
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        NSEvent *event;
        if (kind == 6) {
            event = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags timestamp:now
                                 windowNumber:win.windowNumber context:nil characters:chars charactersIgnoringModifiers:chars
                                    isARepeat:NO keyCode:(unsigned short)clicks];
        } else {
            static const NSEventType types[] = { 0, NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp,
                NSEventTypeLeftMouseDragged, NSEventTypeRightMouseDown, NSEventTypeRightMouseUp };
            if (kind < 1 || kind > 5) {
                return 0;
            }
            event = [NSEvent mouseEventWithType:types[kind] location:[view convertPoint:NSMakePoint(x, y) toView:nil]
                                  modifierFlags:flags timestamp:now windowNumber:win.windowNumber context:nil
                                    eventNumber:0 clickCount:clicks pressure:1.0];
        }
        [NSApp postEvent:event atStart:NO];
        return 1;
    }
}

int32_t cp_macos_init(void) {
    if (g_initialized) {
        return g_pipe[0];
    }
    if (pipe(g_pipe) != 0) {
        g_pipe[0] = -1;
        g_pipe[1] = -1;
        return -1;
    }
    set_nonblock_cloexec(g_pipe[0]);
    set_nonblock_cloexec(g_pipe[1]);

    if (g_menu_target == nil) {
        g_menu_target = [[CpMenuTarget alloc] init];
    }

    NSEventMask mask = NSEventMaskRightMouseDown | NSEventMaskRightMouseUp | NSEventMaskLeftMouseDown
        | NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged | NSEventMaskKeyDown;
    g_event_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
        if (event.type != NSEventTypeKeyDown) {
            // A click anywhere outside the rename field commits it, as in Finder.
            if (g_rename != nil && (event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeRightMouseDown)
                && (event.window != g_rename.window
                    || !NSPointInRect([g_rename convertPoint:event.locationInWindow fromView:nil], g_rename.field.frame))) {
                rename_finish(YES);
            }
            return handle_mouse(event);
        }
        if (cp_drag_on_key_down(event)) {
            return nil;
        }
        // Ctrl+Tab never reaches the app as a key, so take it here.
        NSEventModifierFlags flags = event.modifierFlags;
        if (event.keyCode == 48 && (flags & NSEventModifierFlagControl) && !(flags & (NSEventModifierFlagCommand | NSEventModifierFlagOption))) {
            enqueue_event_wid((flags & NSEventModifierFlagShift) ? CP_EVT_PREV_TAB : CP_EVT_NEXT_TAB,
                              0.0f, 0.0f, (int32_t)event.window.windowNumber);
            return nil;
        }
        return event;
    }];

    g_initialized = YES;
    return g_pipe[0];
}


static void report_dir_change(CpDirectoryWatch *watch, dispatch_source_t source) {
    BOOL armTimer = NO;
    pthread_mutex_lock(&g_lock);
    if (!watch.cancelled && watch.source == source) {
        if (g_fs_changed_dirs == nil) {
            g_fs_changed_dirs = [NSMutableSet set];
        }
        if (!g_fs_changed_overflow) {
            if (g_fs_changed_dirs.count >= 64u) {
                g_fs_changed_overflow = YES;
                [g_fs_changed_dirs removeAllObjects];
            } else {
                [g_fs_changed_dirs addObject:watch.path];
            }
        }
        if (!g_fs_debounce_armed) {
            g_fs_debounce_armed = YES;
            armTimer = YES;
        }
    }
    pthread_mutex_unlock(&g_lock);

    if (armTimer) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)), g_watch_queue, ^{
            pthread_mutex_lock(&g_lock);
            g_fs_debounce_armed = NO;
            pthread_mutex_unlock(&g_lock);
            if (!atomic_exchange(&g_fs_pending, true)) {
                enqueue_event(CP_EVT_FS_CHANGED, 0.0f, 0.0f);
            }
        });
    }
}

static void reconcile_dir_watch(CpDirectoryWatch *watch, NSString *observed, dispatch_source_t old, BOOL invalidated);

static BOOL dir_watch_matches(NSString *path, int fd) {
    struct stat opened, current;
    return fstat(fd, &opened) == 0 && stat(path.fileSystemRepresentation, &current) == 0
        && opened.st_dev == current.st_dev && opened.st_ino == current.st_ino;
}

static void bind_dir_watch(CpDirectoryWatch *watch, NSString *observed, int fd, dispatch_source_t old, BOOL recovered) {
    const unsigned long lost = DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE;
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_ATTRIB | lost, g_watch_queue);
    if (source == nil) {
        close(fd);
        return;
    }
    BOOL direct = [observed isEqualToString:watch.path];
    __weak CpDirectoryWatch *weakWatch = watch;
    __weak dispatch_source_t weakSource = source;
    dispatch_source_set_event_handler(source, ^{
        CpDirectoryWatch *w = weakWatch;
        dispatch_source_t src = weakSource;
        if (w == nil || src == nil) return;
        BOOL invalidated = (dispatch_source_get_data(src) & lost) != 0ul;
        if (direct) report_dir_change(w, src);
        if (!direct || invalidated) reconcile_dir_watch(w, observed, src, invalidated);
    });
    dispatch_source_set_registration_handler(source, ^{
        CpDirectoryWatch *w = weakWatch;
        dispatch_source_t src = weakSource;
        if (w == nil || src == nil) return;
        // The path could have changed between open() and kernel registration.
        if (direct) {
            BOOL replaced = !dir_watch_matches(observed, fd);
            if (replaced || recovered) report_dir_change(w, src);
            if (replaced) reconcile_dir_watch(w, observed, src, YES);
        } else {
            reconcile_dir_watch(w, observed, src, NO);
        }
    });
    dispatch_source_set_cancel_handler(source, ^{ close(fd); });

    pthread_mutex_lock(&g_lock);
    if (!watch.cancelled && watch.source == old) {
        watch.source = source;
        if (old != nil) dispatch_source_cancel(old);
    } else {
        dispatch_source_cancel(source);
    }
    pthread_mutex_unlock(&g_lock);
    dispatch_activate(source);
}

static void reconcile_dir_watch(CpDirectoryWatch *watch, NSString *observed, dispatch_source_t old, BOOL invalidated) {
    pthread_mutex_lock(&g_lock);
    BOOL current = !watch.cancelled && watch.source == old;
    if (current && invalidated) {
        dispatch_source_cancel(old);
        watch.source = nil;
        old = nil;
    }
    pthread_mutex_unlock(&g_lock);
    if (!current) return;

    // Use one vnode per requested path: the target or its closest reachable ancestor.
    for (NSString *p = watch.path; p.length > 0;) {
        if (old != nil && [p isEqualToString:observed]
            && dir_watch_matches(p, (int)dispatch_source_get_handle(old))) return;
        int fd = open(p.fileSystemRepresentation, O_EVTONLY | O_DIRECTORY | O_CLOEXEC);
        if (fd >= 0) {
            bind_dir_watch(watch, p, fd, old, YES);
            return;
        }
        NSString *parent = p.stringByDeletingLastPathComponent;
        if ([parent isEqualToString:p]) break;
        p = parent;
    }
}

// Newline-separated folders to watch; the kernel wakes us, so an idle window never redraws.
// Coalesces bursts over 250ms and records changed directory paths so unrelated tabs/windows stay warm.
int32_t cp_macos_watch_dirs(const uint8_t *paths, size_t len) {
    @autoreleasepool {
        NSString *joined = nsstring_from_bytes(paths, len);
        NSSet<NSString *> *want = [NSSet setWithArray:[joined componentsSeparatedByString:@"\n"] ?: @[]];
        if (g_watches == nil) {
            g_watches = [NSMutableDictionary dictionary];
            dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
            attr = dispatch_queue_attr_make_with_autorelease_frequency(attr, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM);
            g_watch_queue = dispatch_queue_create("com.scdozier.crimsonpath.dir_watch", attr);
        }
        for (NSString *p in [g_watches allKeys]) {
            if (![want containsObject:p]) {
                CpDirectoryWatch *watch = g_watches[p];
                pthread_mutex_lock(&g_lock);
                watch.cancelled = YES;
                if (watch.source != nil) dispatch_source_cancel(watch.source);
                watch.source = nil;
                pthread_mutex_unlock(&g_lock);
                [g_watches removeObjectForKey:p];
            }
        }
        for (NSString *p in want) {
            // Our own database lives there; watching it would refresh forever.
            if (p.length == 0 || g_watches[p] != nil || [p containsString:@"/Application Support/CrimsonPath"]) {
                continue;
            }
            CpDirectoryWatch *watch = [CpDirectoryWatch new];
            watch.path = p;
            g_watches[p] = watch;
            int fd = open(p.fileSystemRepresentation, O_EVTONLY | O_DIRECTORY | O_CLOEXEC);
            if (fd >= 0) {
                bind_dir_watch(watch, p, fd, nil, NO);
            } else {
                dispatch_async(g_watch_queue, ^{ reconcile_dir_watch(watch, nil, nil, NO); });
            }
        }
        return (int32_t)g_watches.count;
    }
}

int32_t cp_macos_poll_fs_changed_dirs(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSArray<NSString *> *dirs = nil;
        BOOL overflow = NO;
        pthread_mutex_lock(&g_lock);
        overflow = g_fs_changed_overflow;
        g_fs_changed_overflow = NO;
        if (!overflow && g_fs_changed_dirs != nil && [g_fs_changed_dirs count] > 0u) {
            dirs = [g_fs_changed_dirs allObjects];
        }
        [g_fs_changed_dirs removeAllObjects];
        pthread_mutex_unlock(&g_lock);

        if (overflow || dirs == nil || [dirs count] == 0u || out_buf == NULL || out_cap == 0u) {
            return 0;
        }
        NSString *joined = [dirs componentsJoinedByString:@"\n"];
        NSData *utf8 = [joined dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || [utf8 length] == 0u || [utf8 length] > out_cap) {
            return 0;
        }
        memcpy(out_buf, [utf8 bytes], [utf8 length]);
        return (int32_t)[utf8 length];
    }
}

int32_t cp_macos_ensure_menus(void) {
    @autoreleasepool {
        if (NSApp == nil) {
            return 0;
        }
        if (g_menu_target == nil) {
            g_menu_target = [[CpMenuTarget alloc] init];
        }
        NSMenu *mainMenu = [NSApp mainMenu];
        if (mainMenu == nil) {
            mainMenu = [[NSMenu alloc] initWithTitle:@""];
            [NSApp setMainMenu:mainMenu];
        }

        NSMenuItem *appMenuItem = ([mainMenu numberOfItems] > 0) ? [mainMenu itemAtIndex:0] : nil;
        NSMenu *appMenu = (appMenuItem != nil) ? [appMenuItem submenu] : nil;
        if (appMenu == nil) {
            appMenuItem = [[NSMenuItem alloc] initWithTitle:@"CrimsonPath" action:nil keyEquivalent:@""];
            appMenu = [[NSMenu alloc] initWithTitle:@"CrimsonPath"];
            [appMenuItem setSubmenu:appMenu];
            [mainMenu insertItem:appMenuItem atIndex:0];
        }
        if ([appMenu itemWithTag:88001] == nil) {
            NSMenuItem *aboutAppItem = [[NSMenuItem alloc] initWithTitle:@"About CrimsonPath"
                                                                  action:@selector(onAboutCrimsonPath:)
                                                           keyEquivalent:@""];
            [aboutAppItem setTarget:g_menu_target];
            [aboutAppItem setTag:87999];

            NSMenuItem *aboutItem = [[NSMenuItem alloc] initWithTitle:@"About This Mac"
                                                               action:@selector(onAboutMac:)
                                                        keyEquivalent:@""];
            [aboutItem setTarget:g_menu_target];
            [aboutItem setTag:88000];

            NSMenuItem *settingsItem = [[NSMenuItem alloc] initWithTitle:@"Settings…"
                                                                  action:@selector(onOpenSettings:)
                                                           keyEquivalent:@","];
            [settingsItem setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
            [settingsItem setTarget:g_menu_target];
            [settingsItem setTag:88001];

            NSMenuItem *sep = [NSMenuItem separatorItem];
            [sep setTag:88002];

            [appMenu insertItem:sep atIndex:0];
            [appMenu insertItem:settingsItem atIndex:0];
            NSMenuItem *automatic = [[NSMenuItem alloc] initWithTitle:@"Automatically Check for Updates"
                                                              action:@selector(onToggleAutomaticUpdates:) keyEquivalent:@""];
            automatic.target = g_menu_target;
            automatic.state = cp_updater_automatic() ? NSControlStateValueOn : NSControlStateValueOff;
            automatic.enabled = cp_updater_enabled();
            [appMenu insertItem:automatic atIndex:0];
            NSMenuItem *check = [[NSMenuItem alloc] initWithTitle:@"Check for Updates…"
                                                          action:@selector(onCheckForUpdates:) keyEquivalent:@""];
            check.target = g_menu_target;
            check.enabled = cp_updater_enabled();
            [appMenu insertItem:check atIndex:0];
            [appMenu insertItem:aboutItem atIndex:0];
            [appMenu insertItem:aboutAppItem atIndex:0];
        }

        if ([mainMenu itemWithTag:88100] == nil) {
            NSMenuItem *fileMenuItem = [[NSMenuItem alloc] initWithTitle:@"File" action:nil keyEquivalent:@""];
            [fileMenuItem setTag:88100];
            NSMenu *fileMenu = [[NSMenu alloc] initWithTitle:@"File"];

            NSMenuItem *newWin = [[NSMenuItem alloc] initWithTitle:@"New Window"
                                                            action:@selector(onNewWindow:)
                                                     keyEquivalent:@"n"];
            [newWin setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
            [newWin setTarget:g_menu_target];
            [fileMenu addItem:newWin];

            NSMenuItem *newTab = [[NSMenuItem alloc] initWithTitle:@"New Tab"
                                                            action:@selector(onNewTab:)
                                                     keyEquivalent:@"t"];
            [newTab setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
            [newTab setTarget:g_menu_target];
            [fileMenu addItem:newTab];

            NSMenuItem *reopenTab = [[NSMenuItem alloc] initWithTitle:@"Reopen Closed Tab"
                                                               action:@selector(onReopenTab:)
                                                        keyEquivalent:@"T"];
            [reopenTab setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift)];
            [reopenTab setTarget:g_menu_target];
            [fileMenu addItem:reopenTab];

            NSMenuItem *closeTab = [[NSMenuItem alloc] initWithTitle:@"Close Tab"
                                                              action:@selector(onCloseTab:)
                                                       keyEquivalent:@"w"];
            [closeTab setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
            [closeTab setTarget:g_menu_target];
            [fileMenu addItem:closeTab];

            NSMenuItem *closeWin = [[NSMenuItem alloc] initWithTitle:@"Close Window"
                                                              action:@selector(onCloseWindow:)
                                                       keyEquivalent:@"W"];
            [closeWin setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift)];
            [closeWin setTarget:g_menu_target];
            [fileMenu addItem:closeWin];

            [fileMenu addItem:[NSMenuItem separatorItem]];

            NSMenuItem *newFld = [[NSMenuItem alloc] initWithTitle:@"New Folder"
                                                            action:@selector(onNewFolder:)
                                                     keyEquivalent:@"N"];
            [newFld setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift)];
            [newFld setTarget:g_menu_target];
            [fileMenu addItem:newFld];

            NSMenuItem *newWs = [[NSMenuItem alloc] initWithTitle:@"New Workspace"
                                                           action:@selector(onNewWorkspace:)
                                                    keyEquivalent:@"n"];
            [newWs setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagOption)];
            [newWs setTarget:g_menu_target];
            [fileMenu addItem:newWs];

            [fileMenu addItem:[NSMenuItem separatorItem]];

            NSMenuItem *tidyItem = [[NSMenuItem alloc] initWithTitle:@"Tidy Downloads…"
                                                              action:@selector(onTidyDownloads:)
                                                       keyEquivalent:@"t"];
            [tidyItem setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagOption)];
            [tidyItem setTarget:g_menu_target];
            [fileMenu addItem:tidyItem];

            NSMenuItem *peekItem = [[NSMenuItem alloc] initWithTitle:@"Peek"
                                                              action:@selector(onPeek:)
                                                       keyEquivalent:@"y"];
            [peekItem setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
            [peekItem setTarget:g_menu_target];
            [fileMenu addItem:peekItem];

            NSMenuItem *getInfoItem = [[NSMenuItem alloc] initWithTitle:@"Get Info"
                                                                 action:@selector(onGetInfo:)
                                                          keyEquivalent:@"i"];
            [getInfoItem setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
            [getInfoItem setTarget:g_menu_target];
            [fileMenu addItem:getInfoItem];

            [fileMenuItem setSubmenu:fileMenu];
            NSInteger insertIdx = ([mainMenu numberOfItems] >= 1) ? 1 : 0;
            [mainMenu insertItem:fileMenuItem atIndex:insertIdx];
        }

        if ([mainMenu itemWithTag:88200] == nil) {
            NSMenuItem *viewMenuItem = [[NSMenuItem alloc] initWithTitle:@"View" action:nil keyEquivalent:@""];
            [viewMenuItem setTag:88200];
            NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];

            NSMenuItem *dualItem = [[NSMenuItem alloc] initWithTitle:@"Toggle Dual Pane"
                                                              action:@selector(onToggleDual:)
                                                       keyEquivalent:@"d"];
            [dualItem setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
            [dualItem setTarget:g_menu_target];
            [viewMenu addItem:dualItem];

            NSMenuItem *hidItem = [[NSMenuItem alloc] initWithTitle:@"Show Hidden Files"
                                                             action:@selector(onToggleHidden:)
                                                      keyEquivalent:@"."];
            [hidItem setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift)];
            [hidItem setTarget:g_menu_target];
            [viewMenu addItem:hidItem];

            NSMenuItem *searchItem = [[NSMenuItem alloc] initWithTitle:@"Global Search…"
                                                                action:@selector(onGlobalSearch:)
                                                         keyEquivalent:@"f"];
            [searchItem setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
            [searchItem setTarget:g_menu_target];
            [viewMenu addItem:searchItem];

            NSMenuItem *goItem = [[NSMenuItem alloc] initWithTitle:@"Go to Folder…"
                                                            action:@selector(onGoPath:)
                                                     keyEquivalent:@"l"];
            [goItem setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
            [goItem setTarget:g_menu_target];
            [viewMenu addItem:goItem];

            [viewMenu addItem:[NSMenuItem separatorItem]];

            NSMenuItem *tabBarItem = [[NSMenuItem alloc] initWithTitle:@"Show/Hide Tab Bar"
                                                                action:@selector(onToggleTabBar:)
                                                         keyEquivalent:@""];
            [tabBarItem setTarget:g_menu_target];
            [viewMenu addItem:tabBarItem];

            NSMenuItem *allTabsItem = [[NSMenuItem alloc] initWithTitle:@"Show All Tabs"
                                                                 action:@selector(onShowAllTabs:)
                                                          keyEquivalent:@"\\"];
            [allTabsItem setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift)];
            [allTabsItem setTarget:g_menu_target];
            [viewMenu addItem:allTabsItem];

            [viewMenu addItem:[NSMenuItem separatorItem]];

            NSMenuItem *desktopItem = [[NSMenuItem alloc] initWithTitle:@"Go to Desktop"
                                                                 action:@selector(onGoDesktop:)
                                                          keyEquivalent:@"D"];
            [desktopItem setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift)];
            [desktopItem setTarget:g_menu_target];
            [viewMenu addItem:desktopItem];

            [viewMenuItem setSubmenu:viewMenu];
            NSInteger insertIdx = ([mainMenu numberOfItems] >= 2) ? 2 : [mainMenu numberOfItems];
            [mainMenu insertItem:viewMenuItem atIndex:insertIdx];
        }

        if ([mainMenu itemWithTag:88250] == nil) {
            NSMenuItem *goMenuItem = [[NSMenuItem alloc] initWithTitle:@"Go" action:nil keyEquivalent:@""];
            [goMenuItem setTag:88250];
            NSMenu *goMenu = [[NSMenu alloc] initWithTitle:@"Go"];

            NSMenuItem *netItem = [[NSMenuItem alloc] initWithTitle:@"Network"
                                                             action:@selector(onGoNetwork:)
                                                      keyEquivalent:@"K"];
            [netItem setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift)];
            [netItem setTarget:g_menu_target];
            [goMenu addItem:netItem];

            [goMenu addItem:[NSMenuItem separatorItem]];

            NSMenuItem *connItem = [[NSMenuItem alloc] initWithTitle:@"Connect to Server…"
                                                              action:@selector(onConnectServer:)
                                                       keyEquivalent:@"k"];
            [connItem setKeyEquivalentModifierMask:NSEventModifierFlagCommand];
            [connItem setTarget:g_menu_target];
            [goMenu addItem:connItem];

            [goMenuItem setSubmenu:goMenu];
            NSInteger viewIdx = [mainMenu indexOfItemWithTag:88200];
            NSInteger goInsertIdx = (viewIdx >= 0) ? (viewIdx + 1) : [mainMenu numberOfItems];
            [mainMenu insertItem:goMenuItem atIndex:goInsertIdx];
        }

        NSMenu *winMenu = [NSApp windowsMenu];
        if (winMenu == nil) {
            for (NSMenuItem *item in [mainMenu itemArray]) {
                if ([[item title] isEqualToString:@"Window"] && [item submenu] != nil) {
                    winMenu = [item submenu];
                    break;
                }
            }
        }
        if (winMenu == nil) {
            NSMenuItem *winMenuItem = [[NSMenuItem alloc] initWithTitle:@"Window" action:nil keyEquivalent:@""];
            [winMenuItem setTag:88300];
            winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
            [winMenuItem setSubmenu:winMenu];
            [mainMenu addItem:winMenuItem];
            [NSApp setWindowsMenu:winMenu];
        }
        if ([winMenu itemWithTag:88301] == nil) {
            if ([winMenu numberOfItems] > 0) {
                [winMenu addItem:[NSMenuItem separatorItem]];
            }
            NSMenuItem *prevTab = [[NSMenuItem alloc] initWithTitle:@"Show Previous Tab"
                                                             action:@selector(onPrevTab:)
                                                      keyEquivalent:@""];
            [prevTab setTag:88301];
            [prevTab setTarget:g_menu_target];
            [winMenu addItem:prevTab];

            NSMenuItem *nextTab = [[NSMenuItem alloc] initWithTitle:@"Show Next Tab"
                                                             action:@selector(onNextTab:)
                                                      keyEquivalent:@""];
            [nextTab setTarget:g_menu_target];
            [winMenu addItem:nextTab];

            [winMenu addItem:[NSMenuItem separatorItem]];

            NSMenuItem *moveTab = [[NSMenuItem alloc] initWithTitle:@"Move Tab to New Window"
                                                             action:@selector(onMoveTabNewWin:)
                                                      keyEquivalent:@""];
            [moveTab setTarget:g_menu_target];
            [winMenu addItem:moveTab];

            NSMenuItem *mergeWin = [[NSMenuItem alloc] initWithTitle:@"Merge All Windows"
                                                              action:@selector(onMergeWindows:)
                                                       keyEquivalent:@""];
            [mergeWin setTarget:g_menu_target];
            [winMenu addItem:mergeWin];

            NSMenuItem *closeOthers = [[NSMenuItem alloc] initWithTitle:@"Close Other Tabs"
                                                                 action:@selector(onCloseOtherTabs:)
                                                          keyEquivalent:@""];
            [closeOthers setTarget:g_menu_target];
            [winMenu addItem:closeOthers];
        }
        return 1;
    }
}

int32_t cp_macos_poll_event(CpMacOsEvent *out) {
    if (out == NULL) {
        return 0;
    }
    out->kind = CP_EVT_NONE;
    out->x = 0.0f;
    out->y = 0.0f;
    out->cg_wid = 0;

    if (g_pipe[0] >= 0) {
        uint8_t drain[64];
        while (read(g_pipe[0], drain, sizeof(drain)) > 0) {
        }
    }

    int32_t has = 0;
    pthread_mutex_lock(&g_lock);
    if (g_head != g_tail) {
        *out = g_queue[g_head];
        g_head = (g_head + 1) % CP_QUEUE_CAP;
        has = 1;
        if (out->kind == CP_EVT_FS_CHANGED) {
            atomic_store(&g_fs_pending, false);
        } else if (out->kind == CP_EVT_SIZES_READY) {
            atomic_store(&g_sizes_pending, false);
        }
    }
    pthread_mutex_unlock(&g_lock);
    return has;
}

static NSString *nsstring_from_bytes(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) {
        return nil;
    }
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

int32_t cp_macos_open_file(const uint8_t *path_bytes, size_t path_len) {
    @autoreleasepool {
        NSString *path = nsstring_from_bytes(path_bytes, path_len);
        if (path == nil || [path length] == 0) {
            return -1;
        }
        NSURL *url = ([path hasPrefix:@"http://"] || [path hasPrefix:@"https://"])
            ? [NSURL URLWithString:path]
            : [NSURL fileURLWithPath:path];
        if (url == nil) {
            return -2;
        }
        BOOL ok = [[NSWorkspace sharedWorkspace] openURL:url];
        return ok ? 1 : 0;
    }
}

int32_t cp_macos_open_with_app(
    const uint8_t *path_bytes,
    size_t         path_len,
    const uint8_t *app_bytes,
    size_t         app_len
) {
    @autoreleasepool {
        NSString *path = nsstring_from_bytes(path_bytes, path_len);
        NSString *appName = nsstring_from_bytes(app_bytes, app_len);
        if (path == nil || [path length] == 0 || appName == nil || [appName length] == 0) {
            return -1;
        }
        NSURL *fileUrl = [NSURL fileURLWithPath:path];
        if (fileUrl == nil) {
            return -2;
        }
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        NSURL *appUrl = nil;
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([appName hasPrefix:@"/"]) {
            BOOL isDir = NO;
            if ([appName.lowercaseString hasSuffix:@".app"] && [fm fileExistsAtPath:appName isDirectory:&isDir] && isDir) {
                appUrl = [NSURL fileURLWithPath:appName];
            }
        } else if (![appName containsString:@"/"] && ![appName containsString:@".."]) {
            NSString *cleanName = [appName.lowercaseString hasSuffix:@".app"]
                ? [appName substringToIndex:appName.length - 4]
                : appName;
            NSString *candidate1 = [NSString stringWithFormat:@"/Applications/%@.app", cleanName];
            NSString *candidate2 = [NSString stringWithFormat:@"/System/Applications/Utilities/%@.app", cleanName];
            NSString *candidate3 = [NSString stringWithFormat:@"/System/Applications/%@.app", cleanName];
            if ([fm fileExistsAtPath:candidate1]) {
                appUrl = [NSURL fileURLWithPath:candidate1];
            } else if ([fm fileExistsAtPath:candidate2]) {
                appUrl = [NSURL fileURLWithPath:candidate2];
            } else if ([fm fileExistsAtPath:candidate3]) {
                appUrl = [NSURL fileURLWithPath:candidate3];
            } else if ([cleanName isEqualToString:@"VS Code"] && [fm fileExistsAtPath:@"/Applications/Visual Studio Code.app"]) {
                appUrl = [NSURL fileURLWithPath:@"/Applications/Visual Studio Code.app"];
            }
        }
        if (appUrl != nil) {
            NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
            [ws openURLs:@[fileUrl] withApplicationAtURL:appUrl configuration:cfg completionHandler:nil];
            return 1;
        }
        BOOL ok = [ws openURL:fileUrl];
        return ok ? 1 : 0;
    }
}

int32_t cp_macos_reveal_file(const uint8_t *path_bytes, size_t path_len) {
    @autoreleasepool {
        NSString *path = nsstring_from_bytes(path_bytes, path_len);
        if (path == nil || [path length] == 0) {
            return -1;
        }
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url == nil) {
            return -2;
        }
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
        return 1;
    }
}

int32_t cp_macos_trash_file(
    const uint8_t *path_bytes,
    size_t         path_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        NSString *path = nsstring_from_bytes(path_bytes, path_len);
        if (path == nil || [path length] == 0) {
            return -1;
        }
        NSURL *srcUrl = [NSURL fileURLWithPath:path];
        if (srcUrl == nil) {
            return -2;
        }
        NSURL *resultingUrl = nil;
        NSError *err = nil;
        BOOL ok = [[NSFileManager defaultManager] trashItemAtURL:srcUrl
                                                resultingItemURL:&resultingUrl
                                                           error:&err];
        if (!ok) {
            return -3;
        }
        if (resultingUrl != nil && out_buf != NULL && out_cap > 0) {
            NSData *utf8 = [[resultingUrl path] dataUsingEncoding:NSUTF8StringEncoding];
            if (utf8 != nil && [utf8 length] <= out_cap) {
                memcpy(out_buf, [utf8 bytes], [utf8 length]);
                return (int32_t)[utf8 length];
            }
        }
        return 0;
    }
}

int32_t cp_macos_disk_stats(
    const uint8_t *path_bytes,
    size_t         path_len,
    uint64_t      *out_total,
    uint64_t      *out_free
) {
    @autoreleasepool {
        NSString *path = nsstring_from_bytes(path_bytes, path_len);
        if (path == nil || [path length] == 0) {
            path = @"/";
        }
        NSURL *url = [NSURL fileURLWithPath:path];
        NSDictionary *vals = [url resourceValuesForKeys:@[
            NSURLVolumeTotalCapacityKey,
            NSURLVolumeAvailableCapacityForImportantUsageKey,
            NSURLVolumeAvailableCapacityKey
        ] error:nil];
        uint64_t total = 0;
        uint64_t free_b = 0;
        if (vals != nil) {
            NSNumber *tot = vals[NSURLVolumeTotalCapacityKey];
            NSNumber *imp = vals[NSURLVolumeAvailableCapacityForImportantUsageKey];
            NSNumber *avail = vals[NSURLVolumeAvailableCapacityKey];
            if (tot != nil) {
                total = [tot unsignedLongLongValue];
            }
            if (imp != nil && [imp unsignedLongLongValue] > 0) {
                free_b = [imp unsignedLongLongValue];
            } else if (avail != nil) {
                free_b = [avail unsignedLongLongValue];
            }
        }
        if (total == 0) {
            NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:path error:nil];
            if (attrs != nil) {
                total = [attrs[NSFileSystemSize] unsignedLongLongValue];
                free_b = [attrs[NSFileSystemFreeSize] unsignedLongLongValue];
            }
        }
        if (out_total != NULL) {
            *out_total = total;
        }
        if (out_free != NULL) {
            *out_free = free_b;
        }
        return (total > 0) ? 1 : 0;
    }
}

int32_t cp_macos_sys_model(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        char buf[256];
        size_t sz = sizeof(buf);
        memset(buf, 0, sizeof(buf));
        NSString *label = @"Mac";
        if (sysctlbyname("hw.model", buf, &sz, NULL, 0) == 0 && buf[0] != '\0') {
            NSString *raw = [NSString stringWithUTF8String:buf];
            if ([raw hasPrefix:@"MacBookAir"]) {
                label = @"MacBook Air";
            } else if ([raw hasPrefix:@"MacBookPro"]) {
                label = @"MacBook Pro";
            } else if ([raw hasPrefix:@"Macmini"]) {
                label = @"Mac mini";
            } else if ([raw hasPrefix:@"MacStudio"]) {
                label = @"Mac Studio";
            } else if ([raw hasPrefix:@"iMac"]) {
                label = @"iMac";
            } else if ([raw hasPrefix:@"Mac14"] || [raw hasPrefix:@"Mac15"] || [raw hasPrefix:@"Mac16"]) {
                // Modern Apple Silicon Mac identifiers — check marketing name from System Information if available
                NSString *host = [[NSProcessInfo processInfo] hostName];
                if ([host localizedCaseInsensitiveContainsString:@"Air"]) {
                    label = @"MacBook Air";
                } else if ([host localizedCaseInsensitiveContainsString:@"Pro"]) {
                    label = @"MacBook Pro";
                } else {
                    label = @"Mac";
                }
            } else {
                label = raw;
            }
        }
        NSData *utf8 = [label dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || out_buf == NULL || [utf8 length] > out_cap) {
            return -1;
        }
        memcpy(out_buf, [utf8 bytes], [utf8 length]);
        return (int32_t)[utf8 length];
    }
}

int32_t cp_macos_choose_folder(
    const uint8_t *initial_bytes,
    size_t         initial_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        if (NSApp == nil) {
            return -1;
        }
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        [panel setCanChooseFiles:NO];
        [panel setCanChooseDirectories:YES];
        [panel setAllowsMultipleSelection:NO];
        [panel setCanCreateDirectories:YES];
        [panel setPrompt:@"Choose"];
        NSString *initPath = nsstring_from_bytes(initial_bytes, initial_len);
        if (initPath != nil && [initPath length] > 0) {
            [panel setDirectoryURL:[NSURL fileURLWithPath:initPath]];
        }
        NSModalResponse resp = [panel runModal];
        if (resp != NSModalResponseOK) {
            return 0;
        }
        NSURL *picked = [panel URL];
        if (picked == nil) {
            return 0;
        }
        NSData *utf8 = [[picked path] dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || out_buf == NULL || [utf8 length] > out_cap) {
            return -2;
        }
        memcpy(out_buf, [utf8 bytes], [utf8 length]);
        return (int32_t)[utf8 length];
    }
}

// ImageIO downsamples while decoding, so a 48 MP photo never occupies 190 MB.
static int32_t image_thumb(NSURL *url, uint32_t max_dim, uint8_t *out_rgba, size_t out_cap, uint32_t *out_w, uint32_t *out_h) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (src == NULL) {
        return -3;
    }
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(max_dim),
    };
    CGImageRef img = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (img == NULL) {
        return -4;
    }
    size_t w = CGImageGetWidth(img);
    size_t h = CGImageGetHeight(img);
    size_t need = w * h * 4u;
    if (w == 0 || h == 0 || need > out_cap) {
        CGImageRelease(img);
        return -5;
    }
    memset(out_rgba, 0, need);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(out_rgba, w, h, 8, w * 4u, cs, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (ctx == NULL) {
        CGImageRelease(img);
        return -7;
    }
    CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, (CGFloat)w, (CGFloat)h), img);
    CGContextRelease(ctx);
    CGImageRelease(img);
    *out_w = (uint32_t)w;
    *out_h = (uint32_t)h;
    return (int32_t)need;
}

int32_t cp_macos_pdf_thumb(
    const uint8_t *path_bytes,
    size_t         path_len,
    uint32_t       max_dim,
    uint8_t       *out_rgba,
    size_t         out_cap,
    uint32_t      *out_w,
    uint32_t      *out_h
) {
    @autoreleasepool {
        NSString *path = nsstring_from_bytes(path_bytes, path_len);
        if (path == nil || [path length] == 0 || out_rgba == NULL || max_dim == 0) {
            return -1;
        }
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url == nil) {
            return -2;
        }
        if ([[[path pathExtension] lowercaseString] isEqualToString:@"pdf"] == NO) {
            if (out_w == NULL || out_h == NULL) {
                return -1;
            }
            return image_thumb(url, max_dim, out_rgba, out_cap, out_w, out_h);
        }
        CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL((__bridge CFURLRef)url);
        if (doc == NULL) {
            return -3;
        }
        CGPDFPageRef page = CGPDFDocumentGetPage(doc, 1);
        if (page == NULL) {
            CGPDFDocumentRelease(doc);
            return -4;
        }
        CGRect box = CGPDFPageGetBoxRect(page, kCGPDFCropBox);
        if (CGRectIsEmpty(box)) {
            box = CGPDFPageGetBoxRect(page, kCGPDFMediaBox);
        }
        CGFloat bw = (box.size.width > 1.0) ? box.size.width : 612.0;
        CGFloat bh = (box.size.height > 1.0) ? box.size.height : 792.0;
        CGFloat scale = ((CGFloat)max_dim) / ((bw > bh) ? bw : bh);
        uint32_t rw = (uint32_t)fmax(1.0, round(bw * scale));
        uint32_t rh = (uint32_t)fmax(1.0, round(bh * scale));
        size_t need = (size_t)rw * (size_t)rh * 4u;
        if (need > out_cap) {
            CGPDFDocumentRelease(doc);
            return -5;
        }
        memset(out_rgba, 0xFF, need);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        if (cs == NULL) {
            CGPDFDocumentRelease(doc);
            return -6;
        }
        CGContextRef ctx = CGBitmapContextCreate(
            out_rgba,
            rw,
            rh,
            8,
            (size_t)rw * 4u,
            cs,
            kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
        );
        CGColorSpaceRelease(cs);
        if (ctx == NULL) {
            CGPDFDocumentRelease(doc);
            return -7;
        }
        CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
        CGContextFillRect(ctx, CGRectMake(0.0, 0.0, (CGFloat)rw, (CGFloat)rh));
        CGContextSaveGState(ctx);
        CGAffineTransform xform = CGPDFPageGetDrawingTransform(
            page,
            kCGPDFCropBox,
            CGRectMake(0.0, 0.0, (CGFloat)rw, (CGFloat)rh),
            0,
            true
        );
        CGContextConcatCTM(ctx, xform);
        CGContextDrawPDFPage(ctx, page);
        CGContextRestoreGState(ctx);
        CGContextRelease(ctx);
        CGPDFDocumentRelease(doc);
        if (out_w != NULL) {
            *out_w = rw;
        }
        if (out_h != NULL) {
            *out_h = rh;
        }
        return (int32_t)need;
    }
}

int32_t cp_macos_window_metrics(
    int32_t *out_cg_wid,
    float   *out_close_x,
    float   *out_zoom_right,
    float   *out_max_y
) {
    @autoreleasepool {
        if (NSApp == nil) {
            return 0;
        }
        NSWindow *target = nil;
        for (NSWindow *win in [NSApp windows]) {
            if ([[win title] hasPrefix:@"CrimsonPath"]) {
                target = win;
                break;
            }
        }
        if (target == nil) {
            return 0;
        }
        if (out_cg_wid != NULL) {
            *out_cg_wid = (int32_t)[target windowNumber];
        }
        NSButton *closeBtn = [target standardWindowButton:NSWindowCloseButton];
        NSButton *miniBtn = [target standardWindowButton:NSWindowMiniaturizeButton];
        NSButton *zoomBtn = [target standardWindowButton:NSWindowZoomButton];
        if (closeBtn == nil || miniBtn == nil || zoomBtn == nil || [closeBtn isHidden] || [zoomBtn isHidden]) {
            return 0;
        }
        NSView *cv = [target contentView];
        if (cv == nil) {
            return 0;
        }
        NSRect cb = [cv convertRect:[closeBtn bounds] fromView:closeBtn];
        NSRect zb = [cv convertRect:[zoomBtn bounds] fromView:zoomBtn];
        CGFloat ch = [cv bounds].size.height;
        float cx = (float)cb.origin.x;
        float zr = (float)(zb.origin.x + zb.size.width);
        float max_y = [cv isFlipped]
            ? (float)fmax(cb.origin.y + cb.size.height, zb.origin.y + zb.size.height)
            : (float)fmax(ch - cb.origin.y, ch - zb.origin.y);
        if (out_close_x != NULL) {
            *out_close_x = cx;
        }
        if (out_zoom_right != NULL) {
            *out_zoom_right = zr;
        }
        if (out_max_y != NULL) {
            *out_max_y = max_y;
        }
        return 1;
    }
}

int32_t cp_macos_read_tags(
    const uint8_t *path_bytes,
    size_t         path_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        NSString *path = nsstring_from_bytes(path_bytes, path_len);
        if (path == nil || [path length] == 0) {
            return -1;
        }
        const char *cpath = [path fileSystemRepresentation];
        struct stat lst;
        if (cpath == NULL || lstat(cpath, &lst) != 0) {
            return -2;
        }
        if (S_ISLNK(lst.st_mode)) {
            return 0;
        }
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url == nil) {
            return -2;
        }
        id tagVal = nil;
        NSError *err = nil;
        BOOL ok = [url getResourceValue:&tagVal forKey:NSURLTagNamesKey error:&err];
        if (!ok || tagVal == nil || ![tagVal isKindOfClass:[NSArray class]]) {
            return 0;
        }
        NSArray *arr = (NSArray *)tagVal;
        if ([arr count] == 0) {
            return 0;
        }
        NSString *joined = [arr componentsJoinedByString:@","];
        NSData *utf8 = [joined dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || out_buf == NULL || [utf8 length] > out_cap) {
            return -3;
        }
        memcpy(out_buf, [utf8 bytes], [utf8 length]);
        return (int32_t)[utf8 length];
    }
}

static int32_t macos_default_tag_color(NSString *name) {
    if (name == nil) return 0;
    if ([name caseInsensitiveCompare:@"Gray"] == NSOrderedSame ||
        [name caseInsensitiveCompare:@"Grey"] == NSOrderedSame) return 1;
    if ([name caseInsensitiveCompare:@"Green"] == NSOrderedSame) return 2;
    if ([name caseInsensitiveCompare:@"Purple"] == NSOrderedSame) return 3;
    if ([name caseInsensitiveCompare:@"Blue"] == NSOrderedSame) return 4;
    if ([name caseInsensitiveCompare:@"Yellow"] == NSOrderedSame) return 5;
    if ([name caseInsensitiveCompare:@"Red"] == NSOrderedSame) return 6;
    if ([name caseInsensitiveCompare:@"Orange"] == NSOrderedSame) return 7;
    return 0;
}

int32_t cp_macos_set_tags(
    const uint8_t *path_bytes,
    size_t         path_len,
    const uint8_t *tags_bytes,
    size_t         tags_len
) {
    @autoreleasepool {
        NSString *path = nsstring_from_bytes(path_bytes, path_len);
        NSString *raw = nsstring_from_bytes(tags_bytes, tags_len);
        NSMutableArray<NSString *> *list = [NSMutableArray array];
        int32_t lastColor = 0;
        if (raw != nil && [raw length] > 0) {
            for (NSString *part in [raw componentsSeparatedByString:@","]) {
                NSString *trimmed = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if ([trimmed length] > 0) {
                    int32_t col = macos_default_tag_color(trimmed);
                    if (col >= 1 && col <= 7) {
                        lastColor = col;
                        [list addObject:[NSString stringWithFormat:@"%@\n%d", trimmed, col]];
                    } else {
                        [list addObject:trimmed];
                    }
                }
            }
        }
        return cp_tags_write_entries(path, list, lastColor);
    }
}

int32_t cp_macos_open_special(
    const uint8_t *kind_bytes,
    size_t         kind_len
) {
    @autoreleasepool {
        NSString *kind = nsstring_from_bytes(kind_bytes, kind_len);
        if (kind == nil) {
            return -1;
        }
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        if ([kind isEqualToString:@"airdrop"]) {
            NSURL *ad = [NSURL fileURLWithPath:@"/System/Library/CoreServices/Finder.app/Contents/Applications/AirDrop.app"];
            if (ad != nil) {
                return [ws openURL:ad] ? 1 : 0;
            }
            return 0;
        }
        if ([kind isEqualToString:@"trash"]) {
            NSURL *trash = [[NSFileManager defaultManager] URLForDirectory:NSTrashDirectory
                                                                  inDomain:NSUserDomainMask
                                                         appropriateForURL:nil
                                                                    create:NO
                                                                     error:nil];
            if (trash == nil) {
                NSString *home = NSHomeDirectory();
                if (home.length > 0) {
                    trash = [NSURL fileURLWithPath:[home stringByAppendingPathComponent:@".Trash"]];
                }
            }
            if (trash != nil) {
                return [ws openURL:trash] ? 1 : 0;
            }
            return 0;
        }
        if ([kind isEqualToString:@"network"]) {
            NSURL *net = [NSURL fileURLWithPath:@"/Network"];
            if (net != nil && [ws openURL:net]) {
                return 1;
            }
            NSURL *finder = [NSURL fileURLWithPath:@"/System/Library/CoreServices/Finder.app"];
            return (finder != nil && [ws openURL:finder]) ? 1 : 0;
        }
        if ([kind isEqualToString:@"fda_settings"]) {
            NSURL *u = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"];
            if (u != nil) {
                [ws openURL:u];
                return 1;
            }
        }
        return 0;
    }
}

static void resolve_nscolor_opaque(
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

static void resolve_nscolor_raw_rgb(NSColor *col, uint32_t *out_rgb, float *out_alpha) {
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

int32_t cp_macos_system_palette(
    int32_t   dark,
    uint32_t *out_rgb,
    size_t    out_rgb_len,
    float    *out_alpha,
    size_t    out_alpha_len
) {
    if (out_rgb == NULL || out_alpha == NULL || out_rgb_len < 16u || out_alpha_len < 16u) {
        return 0;
    }
    @autoreleasepool {
        NSAppearanceName appName = dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua;
        NSAppearance *app = [NSAppearance appearanceNamed:appName];
        if (app == nil) {
            return 0;
        }
        [app performAsCurrentDrawingAppearance:^{
            NSColor *win = [[NSColor windowBackgroundColor] colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
            CGFloat br = dark ? 0.11 : 1.0;
            CGFloat bg = dark ? 0.11 : 1.0;
            CGFloat bb = dark ? 0.12 : 1.0;
            if (win != nil) {
                CGFloat a = 1.0;
                [win getRed:&br green:&bg blue:&bb alpha:&a];
            }
            resolve_nscolor_opaque([NSColor controlAccentColor], br, bg, bb, &out_rgb[0], &out_alpha[0]);
            resolve_nscolor_opaque([NSColor labelColor], br, bg, bb, &out_rgb[1], &out_alpha[1]);
            resolve_nscolor_opaque([NSColor secondaryLabelColor], br, bg, bb, &out_rgb[2], &out_alpha[2]);
            resolve_nscolor_opaque([NSColor tertiaryLabelColor], br, bg, bb, &out_rgb[3], &out_alpha[3]);
            resolve_nscolor_opaque([NSColor windowBackgroundColor], br, bg, bb, &out_rgb[4], &out_alpha[4]);
            resolve_nscolor_opaque([NSColor controlBackgroundColor], br, bg, bb, &out_rgb[5], &out_alpha[5]);
            resolve_nscolor_opaque([NSColor underPageBackgroundColor], br, bg, bb, &out_rgb[6], &out_alpha[6]);
            resolve_nscolor_opaque([NSColor separatorColor], br, bg, bb, &out_rgb[7], &out_alpha[7]);
            resolve_nscolor_opaque([NSColor unemphasizedSelectedContentBackgroundColor], br, bg, bb, &out_rgb[8], &out_alpha[8]);
            resolve_nscolor_opaque([NSColor systemBlueColor], br, bg, bb, &out_rgb[9], &out_alpha[9]);
            resolve_nscolor_opaque([NSColor systemGreenColor], br, bg, bb, &out_rgb[10], &out_alpha[10]);
            resolve_nscolor_opaque([NSColor systemOrangeColor], br, bg, bb, &out_rgb[11], &out_alpha[11]);
            resolve_nscolor_opaque([NSColor systemRedColor], br, bg, bb, &out_rgb[12], &out_alpha[12]);
            resolve_nscolor_opaque([NSColor systemIndigoColor], br, bg, bb, &out_rgb[13], &out_alpha[13]);
            resolve_nscolor_opaque([NSColor systemPurpleColor], br, bg, bb, &out_rgb[14], &out_alpha[14]);
            resolve_nscolor_raw_rgb([NSColor controlColor], &out_rgb[15], &out_alpha[15]);
        }];
        return 16;
    }
}

static NSString *sanitize_tsv_field(NSString *s) {
    if (s == nil || [s length] == 0) {
        return @"";
    }
    NSString *clean = [s stringByReplacingOccurrencesOfString:@"\u202F" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\u00A0" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return clean;
}

static NSDateFormatter *shared_finder_date_formatter(void) {
    static NSDateFormatter *df = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        df = [[NSDateFormatter alloc] init];
        [df setLocale:[NSLocale currentLocale]];
        [df setDateStyle:NSDateFormatterMediumStyle];
        [df setTimeStyle:NSDateFormatterShortStyle];
        [df setDoesRelativeDateFormatting:YES];
    });
    return df;
}

static NSByteCountFormatter *shared_finder_byte_formatter(void) {
    static NSByteCountFormatter *bcf = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bcf = [[NSByteCountFormatter alloc] init];
        [bcf setCountStyle:NSByteCountFormatterCountStyleFile];
        [bcf setAllowsNonnumericFormatting:NO];
        [bcf setIncludesActualByteCount:NO];
    });
    return bcf;
}

int32_t cp_macos_format_bytes(
    uint64_t bytes,
    uint8_t *out_buf,
    size_t   out_cap
) {
    @autoreleasepool {
        if (out_buf == NULL || out_cap == 0) {
            return -1;
        }
        NSString *formatted = sanitize_tsv_field([shared_finder_byte_formatter() stringFromByteCount:(long long)bytes]);
        NSData *utf8 = [formatted dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || [utf8 length] > out_cap) {
            return -2;
        }
        memcpy(out_buf, [utf8 bytes], [utf8 length]);
        return (int32_t)[utf8 length];
    }
}

int32_t cp_macos_batch_meta(
    const uint8_t *paths_bytes,
    size_t         paths_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        if (paths_bytes == NULL || paths_len == 0 || out_buf == NULL || out_cap == 0) {
            return -1;
        }
        NSString *joined = nsstring_from_bytes(paths_bytes, paths_len);
        if (joined == nil) {
            return -1;
        }
        NSArray<NSString *> *paths = [joined componentsSeparatedByString:@"\n"];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDateFormatter *df = shared_finder_date_formatter();
        NSByteCountFormatter *bcf = shared_finder_byte_formatter();
        NSArray<NSURLResourceKey> *keys = @[
            NSURLIsApplicationKey,
            NSURLIsPackageKey,
            NSURLIsDirectoryKey,
            NSURLLocalizedTypeDescriptionKey,
            NSURLContentModificationDateKey,
            NSURLFileSizeKey,
        ];
        NSMutableString *out = [NSMutableString stringWithCapacity:[paths count] * 96u];
        for (NSString *p in paths) {
            if ([p length] == 0) {
                [out appendString:@"0\t\t\t\t\n"];
                continue;
            }
            NSURL *url = [NSURL fileURLWithPath:p];
            NSURL *resolved = [url URLByResolvingSymlinksInPath] ?: url;
            NSDictionary<NSURLResourceKey, id> *vals = [resolved resourceValuesForKeys:keys error:nil];
            BOOL is_app = [vals[NSURLIsApplicationKey] boolValue];
            BOOL is_pkg = is_app || [vals[NSURLIsPackageKey] boolValue];
            BOOL is_raw_dir = [vals[NSURLIsDirectoryKey] boolValue];
            BOOL is_dir = is_raw_dir && !is_pkg;

            NSString *disp = [fm displayNameAtPath:p];
            if (disp == nil || [disp length] == 0) {
                disp = [p lastPathComponent] ?: @"";
            }
            if (is_app && [[disp lowercaseString] hasSuffix:@".app"] && [disp length] > 4u) {
                disp = [disp substringToIndex:[disp length] - 4u];
            }
            NSString *kind = vals[NSURLLocalizedTypeDescriptionKey];
            if (kind == nil) {
                kind = is_app ? @"Application" : (is_dir ? @"Folder" : @"");
            }
            NSDate *modDate = vals[NSURLContentModificationDateKey];
            NSString *modStr = (modDate != nil) ? [df stringFromDate:modDate] : @"--";
            NSNumber *fsize = vals[NSURLFileSizeKey];
            NSString *sizeStr = @"";
            if (!is_raw_dir && fsize != nil) {
                sizeStr = [bcf stringFromByteCount:[fsize longLongValue]];
            }
            uint32_t flags = (is_app ? 1u : 0u) | (is_pkg ? 2u : 0u) | (is_dir ? 4u : 0u);
            [out appendFormat:@"%u\t%@\t%@\t%@\t%@\n",
                flags,
                sanitize_tsv_field(disp),
                sanitize_tsv_field(kind),
                sanitize_tsv_field(modStr),
                sanitize_tsv_field(sizeStr)];
        }
        NSData *utf8 = [out dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || [utf8 length] > out_cap) {
            return -2;
        }
        memcpy(out_buf, [utf8 bytes], [utf8 length]);
        return (int32_t)[utf8 length];
    }
}

int32_t cp_macos_sort_order(
    const uint8_t *names_bytes,
    size_t         names_len,
    uint32_t      *out_ranks,
    size_t         out_ranks_len
) {
    @autoreleasepool {
        if (names_bytes == NULL || names_len == 0 || out_ranks == NULL || out_ranks_len == 0) {
            return 0;
        }
        NSString *joined = nsstring_from_bytes(names_bytes, names_len);
        if (joined == nil) {
            return 0;
        }
        NSArray<NSString *> *names = [joined componentsSeparatedByString:@"\n"];
        NSUInteger n = [names count];
        if (n > out_ranks_len) {
            n = out_ranks_len;
        }
        NSMutableArray<NSNumber *> *indices = [NSMutableArray arrayWithCapacity:n];
        for (NSUInteger i = 0; i < n; i++) {
            [indices addObject:@(i)];
        }
        [indices sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
            NSUInteger ia = [a unsignedIntegerValue];
            NSUInteger ib = [b unsignedIntegerValue];
            NSComparisonResult r = [names[ia] localizedStandardCompare:names[ib]];
            if (r != NSOrderedSame) {
                return r;
            }
            return (ia < ib) ? NSOrderedAscending : ((ia > ib) ? NSOrderedDescending : NSOrderedSame);
        }];
        for (NSUInteger rank = 0; rank < n; rank++) {
            NSUInteger orig = [indices[rank] unsignedIntegerValue];
            out_ranks[orig] = (uint32_t)(rank + 1u);
        }
        return (int32_t)n;
    }
}

extern NSData *cp_cloud_render_file_icon_rgba(NSString *path, uint32_t pixel_size);

int32_t cp_macos_file_icon(
    const uint8_t *path_bytes,
    size_t         path_len,
    uint32_t       pixel_size,
    uint8_t       *out_rgba,
    size_t         out_cap,
    uint32_t      *out_w,
    uint32_t      *out_h
) {
    @autoreleasepool {
        if (path_bytes == NULL || path_len == 0 || out_rgba == NULL || pixel_size == 0 || pixel_size > 1024u || out_w == NULL || out_h == NULL) {
            return -1;
        }
        size_t need = (size_t)pixel_size * (size_t)pixel_size * 4u;
        if (need > out_cap) {
            return -2;
        }
        NSString *path = nsstring_from_bytes(path_bytes, path_len);
        if (path == nil || [path length] == 0) {
            return -1;
        }
        NSData *rgba = cp_cloud_render_file_icon_rgba(path, pixel_size);
        if (rgba == nil || rgba.length < need || rgba.bytes == NULL) {
            return -3;
        }
        memcpy(out_rgba, rgba.bytes, need);
        *out_w = pixel_size;
        *out_h = pixel_size;
        return (int32_t)need;
    }
}

static NSNumber *compute_bundle_size_sync(NSString *path) {
    char resolved_buf[PATH_MAX];
    const char *raw = [path fileSystemRepresentation];
    if (raw == NULL) {
        return nil;
    }
    const char *target = realpath(raw, resolved_buf);
    if (target == NULL) {
        target = raw;
    }
    char *argv[2] = { (char *)target, NULL };
    FTS *tree = fts_open(argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
    if (tree == NULL) {
        return nil;
    }
    uint64_t total = 0u;
    uint64_t visited = 0u;
    BOOL complete = NO;
    for (;;) {
        errno = 0;
        FTSENT *ent = fts_read(tree);
        if (ent == NULL) {
            complete = errno == 0;
            break;
        }
        if (++visited > 250000u || ent->fts_info == FTS_DNR || ent->fts_info == FTS_ERR || ent->fts_info == FTS_NS) {
            break;
        }
        if ((ent->fts_info == FTS_D || ent->fts_info == FTS_F) && ent->fts_statp != NULL
            && (ent->fts_statp->st_flags & SF_DATALESS) != 0) {
            break;
        }
        if (ent->fts_info == FTS_F && ent->fts_statp != NULL && ent->fts_statp->st_size > 0) {
            total += (uint64_t)ent->fts_statp->st_size;
        }
    }
    fts_close(tree);
    return complete ? @(total) : nil;
}

int32_t cp_macos_bundle_size(
    const uint8_t *path_bytes,
    size_t         path_len,
    uint64_t      *out_bytes
) {
    @autoreleasepool {
        if (path_bytes == NULL || path_len == 0 || out_bytes == NULL) {
            return -1;
        }
        NSString *path = nsstring_from_bytes(path_bytes, path_len);
        if (path == nil || [path length] == 0) {
            return -1;
        }
        pthread_mutex_lock(&g_size_lock);
        if (g_bundle_sizes == nil) {
            g_bundle_sizes = [NSMutableDictionary dictionary];
            g_bundle_inflight = [NSMutableSet set];
            g_size_queue = dispatch_queue_create("com.scdozier.crimsonpath.bundle_sizes", DISPATCH_QUEUE_SERIAL);
            dispatch_set_target_queue(g_size_queue, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        }
        id cached = g_bundle_sizes[path];
        if (cached != nil) {
            BOOL incomplete = cached == NSNull.null;
            *out_bytes = incomplete ? 0u : [cached unsignedLongLongValue];
            pthread_mutex_unlock(&g_size_lock);
            return incomplete ? 2 : 1;
        }
        if (![g_bundle_inflight containsObject:path]) {
            [g_bundle_inflight addObject:path];
            NSString *pathCopy = [path copy];
            dispatch_async(g_size_queue, ^{
                @autoreleasepool {
                    id result = compute_bundle_size_sync(pathCopy);
                    pthread_mutex_lock(&g_size_lock);
                    if ([g_bundle_sizes count] > 2048u) {
                        [g_bundle_sizes removeAllObjects];
                    }
                    g_bundle_sizes[pathCopy] = result ?: NSNull.null;
                    [g_bundle_inflight removeObject:pathCopy];
                    pthread_mutex_unlock(&g_size_lock);
                    malloc_zone_pressure_relief(NULL, 0);
                    if (!atomic_exchange(&g_sizes_pending, true)) {
                        enqueue_event(CP_EVT_SIZES_READY, 0.0f, 0.0f);
                    }
                }
            });
        }
        pthread_mutex_unlock(&g_size_lock);
        *out_bytes = 0u;
        return 0;
    }
}

// ---------- Single-Instance IPC & AppKit Reopen Hook ----------

static void cleanup_ipc_socket_atexit(void) {
    if (g_ipc_sock_path[0] != '\0') {
        unlink(g_ipc_sock_path);
        g_ipc_sock_path[0] = '\0';
    }
}

int32_t cp_macos_single_instance_try_forward(
    const uint8_t *sock_bytes,
    size_t         sock_len,
    const uint8_t *root_bytes,
    size_t         root_len
) {
    if (sock_bytes == NULL || sock_len == 0 || sock_len >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return 0;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, sock_bytes, sock_len);
    addr.sun_path[sock_len] = '\0';

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return 0;
    }
    int nosig = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return 0;
    }
    if (root_bytes != NULL && root_len > 0) {
        ssize_t _w1 = write(fd, root_bytes, root_len);
        (void)_w1;
    }
    uint8_t nl = '\n';
    ssize_t _w2 = write(fd, &nl, 1);
    (void)_w2;
    close(fd);
    return 1;
}

int32_t cp_macos_single_instance_listen(
    const uint8_t *sock_bytes,
    size_t         sock_len
) {
    if (g_ipc_listen_fd >= 0) {
        return 1;
    }
    if (sock_bytes == NULL || sock_len == 0 || sock_len >= sizeof(g_ipc_sock_path)) {
        return 0;
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, sock_bytes, sock_len);
    addr.sun_path[sock_len] = '\0';

    unlink(addr.sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return 0;
    }
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return 0;
    }
    (void)chmod(addr.sun_path, 0600);
    if (listen(fd, 8) != 0) {
        close(fd);
        unlink(addr.sun_path);
        return 0;
    }
    set_nonblock_cloexec(fd);
    memcpy(g_ipc_sock_path, addr.sun_path, sock_len + 1);
    atexit(cleanup_ipc_socket_atexit);
    g_ipc_listen_fd = fd;

    dispatch_source_t src = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_READ,
        (uintptr_t)fd,
        0,
        dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0)
    );
    if (src == NULL) {
        close(fd);
        unlink(g_ipc_sock_path);
        g_ipc_sock_path[0] = '\0';
        g_ipc_listen_fd = -1;
        return 0;
    }
    dispatch_source_set_event_handler(src, ^{
        for (;;) {
            int cfd = accept(fd, NULL, NULL);
            if (cfd < 0) {
                break;
            }
            uid_t peerUid = (uid_t)-1;
            gid_t peerGid = (gid_t)-1;
            if (getpeereid(cfd, &peerUid, &peerGid) != 0 || peerUid != geteuid()) {
                close(cfd);
                continue;
            }
            int nosig = 1;
            (void)setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
            int cflags = fcntl(cfd, F_GETFL, 0);
            if (cflags >= 0 && (cflags & O_NONBLOCK)) {
                fcntl(cfd, F_SETFL, cflags & ~O_NONBLOCK);
            }
            struct timeval rtv = { .tv_sec = 0, .tv_usec = 250000 };
            setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &rtv, sizeof(rtv));
            char buf[2048];
            size_t total = 0;
            while (total < sizeof(buf) - 1) {
                ssize_t n = read(cfd, buf + total, sizeof(buf) - 1 - total);
                if (n > 0) {
                    total += (size_t)n;
                    if (memchr(buf, '\n', total) != NULL) break;
                } else if (n < 0 && errno == EINTR) {
                    continue;
                } else {
                    break;
                }
            }
            close(cfd);
            buf[total] = '\0';
            while (total > 0 && (buf[total - 1] == '\n' || buf[total - 1] == '\r')) {
                buf[--total] = '\0';
            }
            @autoreleasepool {
                NSString *path = (total > 0) ? [NSString stringWithUTF8String:buf] : @"";
                if (path != nil) {
                    enqueue_ipc_path(path);
                }
            }
        }
    });
    dispatch_resume(src);
    g_ipc_source = src;
    return 1;
}

int32_t cp_macos_poll_ipc_path(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSString *path = nil;
        pthread_mutex_lock(&g_lock);
        if (g_ipc_paths != nil && [g_ipc_paths count] > 0) {
            path = g_ipc_paths[0];
            [g_ipc_paths removeObjectAtIndex:0];
        }
        pthread_mutex_unlock(&g_lock);
        if (path == nil) {
            return -1;
        }
        if ([path length] == 0) {
            return 0;
        }
        NSData *utf8 = [path dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || out_buf == NULL || [utf8 length] > out_cap) {
            return 0;
        }
        memcpy(out_buf, [utf8 bytes], [utf8 length]);
        return (int32_t)[utf8 length];
    }
}

static BOOL (*g_orig_should_reopen)(id, SEL, NSApplication *, BOOL) = NULL;
static void (*g_orig_open_urls)(id, SEL, NSApplication *, NSArray<NSURL *> *) = NULL;
static NSApplicationTerminateReply (*g_orig_should_terminate)(id, SEL, NSApplication *) = NULL;
static int32_t g_editor_has_unsaved = 0;

static NSApplicationTerminateReply cp_should_terminate(id self, SEL _cmd, NSApplication *sender) {
    NSApplicationTerminateReply reply = NSTerminateNow;
    if (g_orig_should_terminate != NULL) {
        reply = g_orig_should_terminate(self, _cmd, sender);
    }
    if (g_editor_has_unsaved != 0 && reply == NSTerminateNow) {
        return NSTerminateCancel;
    }
    return reply;
}

int32_t cp_macos_set_editor_dirty(int32_t dirty) {
    @autoreleasepool {
        g_editor_has_unsaved = (dirty != 0) ? 1 : 0;
        if (NSApp != nil) {
            if (dirty == 0) {
                for (NSWindow *w in [NSApp windows]) {
                    [w setDocumentEdited:NO];
                }
            } else {
                NSWindow *kw = [NSApp keyWindow];
                if (kw == nil) kw = [NSApp mainWindow];
                if (kw != nil) {
                    [kw setDocumentEdited:YES];
                }
            }
        }
        return g_editor_has_unsaved;
    }
}

static BOOL cp_should_reopen(id self, SEL _cmd, NSApplication *sender, BOOL flag) {
    if (!flag) {
        enqueue_ipc_path(@"");
    }
    if (g_orig_should_reopen != NULL) {
        return g_orig_should_reopen(self, _cmd, sender, flag);
    }
    return YES;
}

static void cp_open_urls(id self, SEL _cmd, NSApplication *sender, NSArray<NSURL *> *urls) {
    for (NSURL *u in urls) {
        if ([u isFileURL]) {
            enqueue_ipc_path([u path]);
        }
    }
    if (g_orig_open_urls != NULL) {
        g_orig_open_urls(self, _cmd, sender, urls);
    }
}

int32_t cp_macos_install_reopen_hook(void) {
    @autoreleasepool {
        if (g_reopen_hooked || NSApp == nil) {
            return g_reopen_hooked ? 1 : 0;
        }
        id delegate = [NSApp delegate];
        if (delegate == nil) {
            return 0;
        }
        Class cls = [delegate class];
        SEL reopenSel = @selector(applicationShouldHandleReopen:hasVisibleWindows:);
        Method origReopen = class_getInstanceMethod(cls, reopenSel);
        if (origReopen != NULL) {
            g_orig_should_reopen = (BOOL (*)(id, SEL, NSApplication *, BOOL))method_getImplementation(origReopen);
        }
        if (!class_addMethod(cls, reopenSel, (IMP)cp_should_reopen, "B@:@B") && origReopen != NULL) {
            g_orig_should_reopen = (BOOL (*)(id, SEL, NSApplication *, BOOL))method_setImplementation(origReopen, (IMP)cp_should_reopen);
        }

        SEL openUrlsSel = @selector(application:openURLs:);
        Method origOpenUrls = class_getInstanceMethod(cls, openUrlsSel);
        if (origOpenUrls != NULL) {
            g_orig_open_urls = (void (*)(id, SEL, NSApplication *, NSArray<NSURL *> *))method_getImplementation(origOpenUrls);
        }
        if (!class_addMethod(cls, openUrlsSel, (IMP)cp_open_urls, "v@:@@") && origOpenUrls != NULL) {
            g_orig_open_urls = (void (*)(id, SEL, NSApplication *, NSArray<NSURL *> *))method_setImplementation(origOpenUrls, (IMP)cp_open_urls);
        }

        SEL termSel = @selector(applicationShouldTerminate:);
        Method origTerm = class_getInstanceMethod(cls, termSel);
        if (origTerm != NULL) {
            g_orig_should_terminate = (NSApplicationTerminateReply (*)(id, SEL, NSApplication *))method_getImplementation(origTerm);
        }
        if (!class_addMethod(cls, termSel, (IMP)cp_should_terminate, "Q@:@") && origTerm != NULL) {
            g_orig_should_terminate = (NSApplicationTerminateReply (*)(id, SEL, NSApplication *))method_setImplementation(origTerm, (IMP)cp_should_terminate);
        }
        g_reopen_hooked = YES;
        return 1;
    }
}

int32_t cp_macos_key_window_cg_id(void) {
    @autoreleasepool {
        if (NSApp == nil) {
            return 0;
        }
        NSWindow *kw = [NSApp keyWindow];
        if (kw != nil) {
            return (int32_t)[kw windowNumber];
        }
        return 0;
    }
}

int32_t cp_macos_activate_app(void) {
    @autoreleasepool {
        if (NSApp == nil) {
            return 0;
        }
        [NSApp activateIgnoringOtherApps:YES];
        return 1;
    }
}

void cp_macos_enqueue_external(int32_t kind) {
    enqueue_event(kind, 0.0f, 0.0f);
}

int32_t cp_macos_clear_bundle_size_cache(int32_t aggressive) {
    pthread_mutex_lock(&g_size_lock);
    int32_t cleared = 0;
    if (g_bundle_sizes != nil && (aggressive || [g_bundle_sizes count] > 256u)) {
        cleared = (int32_t)[g_bundle_sizes count];
        [g_bundle_sizes removeAllObjects];
    }
    pthread_mutex_unlock(&g_size_lock);
    return cleared;
}

void cp_macos_on_window_will_close(NSWindow *win) {
    if (win == nil) return;
    if (g_rename != nil && g_rename.window == win) {
        rename_remove();
    }
    if (g_left_down != nil && g_left_down.window == win) {
        g_left_down = nil;
    }
}

static atomic_int g_reduce_motion_cached = -1;
static id g_reduce_motion_obs = nil;

int32_t cp_macos_reduce_motion(void) {
    int cur = atomic_load(&g_reduce_motion_cached);
    if (cur >= 0) {
        return (int32_t)cur;
    }
    @autoreleasepool {
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        if (ws == nil) return 0;
        int val = [ws accessibilityDisplayShouldReduceMotion] ? 1 : 0;
        atomic_store(&g_reduce_motion_cached, val);
        if (g_reduce_motion_obs == nil) {
            g_reduce_motion_obs = [[ws notificationCenter]
                addObserverForName:NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification *note) {
                (void)note;
                NSWorkspace *w = [NSWorkspace sharedWorkspace];
                atomic_store(&g_reduce_motion_cached, (w != nil && [w accessibilityDisplayShouldReduceMotion]) ? 1 : 0);
            }];
        }
        return (int32_t)val;
    }
}

/// Fast in-process hardware/OS/uptime summary (`model\tchip\tmem_bytes\tos_ver\thostname\tuptime_sec`)
/// replacing 7 synchronous startup subprocesses.
int32_t cp_macos_sys_info(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        if (out_buf == NULL || out_cap == 0) return -1;
        char model_buf[256] = { 0 };
        size_t sz = sizeof(model_buf) - 1;
        if (sysctlbyname("hw.model", model_buf, &sz, NULL, 0) != 0) {
            model_buf[0] = '\0';
        }
        char chip_buf[256] = { 0 };
        sz = sizeof(chip_buf) - 1;
        if (sysctlbyname("machdep.cpu.brand_string", chip_buf, &sz, NULL, 0) != 0) {
            chip_buf[0] = '\0';
        }
        uint64_t mem_bytes = 0u;
        sz = sizeof(mem_bytes);
        if (sysctlbyname("hw.memsize", &mem_bytes, &sz, NULL, 0) != 0) {
            mem_bytes = 0u;
        }
        char os_build[64] = { 0 };
        sz = sizeof(os_build) - 1;
        if (sysctlbyname("kern.osversion", os_build, &sz, NULL, 0) != 0) {
            os_build[0] = '\0';
        }
        NSOperatingSystemVersion osv = [[NSProcessInfo processInfo] operatingSystemVersion];
        NSString *osVer = nil;
        if (osv.majorVersion > 0) {
            NSString *verNum = (osv.patchVersion > 0)
                ? [NSString stringWithFormat:@"%ld.%ld.%ld", (long)osv.majorVersion, (long)osv.minorVersion, (long)osv.patchVersion]
                : [NSString stringWithFormat:@"%ld.%ld", (long)osv.majorVersion, (long)osv.minorVersion];
            osVer = (os_build[0] != '\0')
                ? [NSString stringWithFormat:@"macOS %@ (%s)", verNum, os_build]
                : [NSString stringWithFormat:@"macOS %@", verNum];
        } else {
            osVer = @"macOS";
        }
        char host_buf[256] = { 0 };
        if (gethostname(host_buf, sizeof(host_buf) - 1) != 0) {
            host_buf[0] = '\0';
        }
        uint64_t uptime_sec = 0u;
        struct timeval bt;
        memset(&bt, 0, sizeof(bt));
        sz = sizeof(bt);
        if (sysctlbyname("kern.boottime", &bt, &sz, NULL, 0) == 0 && bt.tv_sec > 0) {
            time_t now = time(NULL);
            if (now > bt.tv_sec) {
                uptime_sec = (uint64_t)(now - bt.tv_sec);
            }
        }
        NSString *joined = [NSString stringWithFormat:@"%s\t%s\t%llu\t%@\t%s\t%llu",
            model_buf,
            chip_buf,
            (unsigned long long)mem_bytes,
            osVer,
            host_buf,
            (unsigned long long)uptime_sec];
        NSData *utf8 = [joined dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || utf8.length > out_cap) return -2;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

int32_t cp_macos_show_column_menu(int32_t cg_wid, float x, float y, uint32_t checked_mask) {
    @autoreleasepool {
        if (NSApp == nil) return 0;
        if (g_menu_target == nil) {
            g_menu_target = [[CpMenuTarget alloc] init];
        }
        NSWindow *win = nil;
        if (cg_wid > 0) {
            for (NSWindow *it in [NSApp windows]) {
                if ((int32_t)it.windowNumber == cg_wid) {
                    win = it;
                    break;
                }
            }
        }
        if (win == nil) win = [NSApp keyWindow] ?: [NSApp mainWindow];
        if (win == nil && [NSApp windows].count > 0) win = [NSApp windows][0];
        if (win == nil || win.contentView == nil) return 0;

        NSArray<NSString *> *titles = @[
            @"Date Modified",
            @"Date Created",
            @"Date Last Opened",
            @"Date Added",
            @"Size",
            @"Kind",
            @"Version",
            @"Comments",
            @"Tags",
            @"iCloud Status",
        ];
        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Columns"];
        [menu setAutoenablesItems:NO];
        for (NSUInteger i = 0; i < titles.count; i++) {
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:titles[i]
                                                        action:@selector(onToggleListColumn:)
                                                 keyEquivalent:@""];
            [it setTarget:g_menu_target];
            [it setTag:(NSInteger)(i + 1u)];
            [it setState:((checked_mask & (1u << i)) != 0u) ? NSControlStateValueOn : NSControlStateValueOff];
            [menu addItem:it];
        }

        NSView *mv = blood_view(win.contentView);
        if (mv != nil) {
            [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(x, y) inView:mv];
            return 1;
        }
        NSView *cv = win.contentView;
        CGFloat ay = [cv isFlipped] ? (CGFloat)y : (cv.bounds.size.height - (CGFloat)y);
        [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(x, ay) inView:cv];
        return 1;
    }
}

float cp_macos_backing_scale(int32_t cg_wid) {
    @autoreleasepool {
        if (NSApp != nil) {
            if (cg_wid > 0) {
                for (NSWindow *win in [NSApp windows]) {
                    if ((int32_t)[win windowNumber] == cg_wid) {
                        CGFloat s = [win backingScaleFactor];
                        if (isfinite(s) && s >= 0.5 && s <= 4.0) {
                            return (float)s;
                        }
                    }
                }
            }
            NSWindow *kw = [NSApp keyWindow] ?: [NSApp mainWindow];
            if (kw != nil) {
                CGFloat s = [kw backingScaleFactor];
                if (isfinite(s) && s >= 0.5 && s <= 4.0) {
                    return (float)s;
                }
            }
        }
        NSScreen *mainScreen = [NSScreen mainScreen];
        if (mainScreen != nil) {
            CGFloat s = [mainScreen backingScaleFactor];
            if (isfinite(s) && s >= 0.5 && s <= 4.0) {
                return (float)s;
            }
        }
        return 2.0f;
    }
}
