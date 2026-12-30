#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

enum {
    TABS_EVT_NONE       = 0,
    TABS_EVT_SWAP_PANES = 1,
    TABS_EVT_SET_LAYOUT = 2,
};

typedef struct {
    int32_t kind;
    int32_t arg;
    int32_t cg_wid;
} CpTabsEvent;

static int             g_tabs_pipe[2]    = { -1, -1 };
static BOOL            g_tabs_inited     = NO;
static pthread_mutex_t g_tabs_mu         = PTHREAD_MUTEX_INITIALIZER;
static CpTabsEvent g_tabs_q[64];
static int             g_tabs_head       = 0;
static int             g_tabs_tail       = 0;
static BOOL            g_tabs_can_swap   = NO;
static int32_t         g_tabs_layout_idx = 0;

static void tabs_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static void tabs_signal_pipe(void) {
    int wfd = g_tabs_pipe[1];
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ign = write(wfd, &b, 1);
        (void)_ign;
    }
}

static void tabs_push_event(int32_t kind, int32_t arg, int32_t cg_wid) {
    pthread_mutex_lock(&g_tabs_mu);
    int next = (g_tabs_tail + 1) % 64;
    if (next != g_tabs_head) {
        g_tabs_q[g_tabs_tail].kind = kind;
        g_tabs_q[g_tabs_tail].arg = arg;
        g_tabs_q[g_tabs_tail].cg_wid = cg_wid;
        g_tabs_tail = next;
    }
    pthread_mutex_unlock(&g_tabs_mu);
    tabs_signal_pipe();
}

static int32_t tabs_key_window_cg_id(void) {
    NSWindow *w = [NSApp keyWindow] ?: [NSApp mainWindow];
    return (w != nil) ? (int32_t)w.windowNumber : 0;
}

@interface CpTabsMenuTarget : NSObject <NSMenuItemValidation>
@end

@implementation CpTabsMenuTarget
- (void)onSwapPanes:(id)sender {
    (void)sender;
    tabs_push_event(TABS_EVT_SWAP_PANES, 0, tabs_key_window_cg_id());
}

- (void)onSelectLayout:(id)sender {
    if ([sender isKindOfClass:[NSMenuItem class]]) {
        NSInteger tag = [(NSMenuItem *)sender tag];
        if (tag >= 88961 && tag <= 88966) {
            tabs_push_event(TABS_EVT_SET_LAYOUT, (int32_t)(tag - 88961), tabs_key_window_cg_id());
        }
    }
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    if (menuItem.tag == 88950) {
        return g_tabs_can_swap;
    }
    if (menuItem.tag >= 88961 && menuItem.tag <= 88966) {
        int32_t idx = (int32_t)(menuItem.tag - 88961);
        menuItem.state = (idx == g_tabs_layout_idx) ? NSControlStateValueOn : NSControlStateValueOff;
        return YES;
    }
    return YES;
}
@end

static CpTabsMenuTarget *g_tabs_menu_target = nil;

int32_t cp_tabs_init(void) {
    if (g_tabs_inited) {
        return g_tabs_pipe[0];
    }
    if (pipe(g_tabs_pipe) == 0) {
        tabs_set_nonblock_cloexec(g_tabs_pipe[0]);
        tabs_set_nonblock_cloexec(g_tabs_pipe[1]);
        g_tabs_inited = YES;
        return g_tabs_pipe[0];
    }
    return -1;
}

int32_t cp_tabs_poll_event(int32_t *out_kind, int32_t *out_arg, int32_t *out_cg_wid) {
    int rfd = g_tabs_pipe[0];
    if (rfd >= 0) {
        uint8_t drain[64];
        while (read(rfd, drain, sizeof(drain)) > 0) {}
    }
    int32_t has = 0;
    pthread_mutex_lock(&g_tabs_mu);
    if (g_tabs_head != g_tabs_tail) {
        CpTabsEvent ev = g_tabs_q[g_tabs_head];
        g_tabs_head = (g_tabs_head + 1) % 64;
        if (out_kind != NULL) *out_kind = ev.kind;
        if (out_arg != NULL) *out_arg = ev.arg;
        if (out_cg_wid != NULL) *out_cg_wid = ev.cg_wid;
        has = 1;
    }
    pthread_mutex_unlock(&g_tabs_mu);
    return has;
}

int32_t cp_tabs_ensure_menus(void) {
    @autoreleasepool {
        NSMenu *mainMenu = [NSApp mainMenu];
        if (mainMenu == nil) return 0;
        NSMenuItem *viewItem = [mainMenu itemWithTag:88200];
        if (viewItem == nil || viewItem.submenu == nil) return 0;
        NSMenu *viewMenu = viewItem.submenu;
        if ([viewMenu itemWithTag:88950] != nil) return 1;

        if (g_tabs_menu_target == nil) {
            g_tabs_menu_target = [[CpTabsMenuTarget alloc] init];
        }

        NSEventModifierFlags cmdOpt = NSEventModifierFlagCommand | NSEventModifierFlagOption;

        NSMenuItem *swapItem = [[NSMenuItem alloc] initWithTitle:@"Swap Panes"
                                                          action:@selector(onSwapPanes:)
                                                   keyEquivalent:@"x"];
        [swapItem setTag:88950];
        [swapItem setKeyEquivalentModifierMask:cmdOpt];
        [swapItem setTarget:g_tabs_menu_target];

        NSMenuItem *layoutParent = [[NSMenuItem alloc] initWithTitle:@"Pane Layout"
                                                              action:nil
                                                       keyEquivalent:@""];
        [layoutParent setTag:88951];
        NSMenu *layoutSub = [[NSMenu alloc] initWithTitle:@"Pane Layout"];

        NSArray<NSString *> *titles = @[
            @"One Pane",
            @"Side by Side",
            @"Stacked",
            @"Three Columns",
            @"One Big, Two Small",
            @"Four Panes",
        ];
        NSArray<NSString *> *keys = @[ @"1", @"2", @"3", @"4", @"5", @"6" ];

        for (NSUInteger i = 0; i < titles.count; i++) {
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:titles[i]
                                                        action:@selector(onSelectLayout:)
                                                 keyEquivalent:keys[i]];
            [it setTag:(NSInteger)(88961 + i)];
            [it setKeyEquivalentModifierMask:cmdOpt];
            [it setTarget:g_tabs_menu_target];
            [it setState:((int32_t)i == g_tabs_layout_idx) ? NSControlStateValueOn : NSControlStateValueOff];
            [layoutSub addItem:it];
        }
        [layoutParent setSubmenu:layoutSub];

        NSInteger insertAt = ([viewMenu numberOfItems] >= 1) ? 1 : 0;
        [viewMenu insertItem:layoutParent atIndex:insertAt];
        [viewMenu insertItem:swapItem atIndex:insertAt];
        return 1;
    }
}

int32_t cp_tabs_sync_menus(int32_t can_swap, int32_t layout_idx) {
    g_tabs_can_swap = (can_swap != 0);
    g_tabs_layout_idx = layout_idx;
    @autoreleasepool {
        NSMenu *mainMenu = [NSApp mainMenu];
        if (mainMenu == nil) return 0;
        NSMenuItem *viewItem = [mainMenu itemWithTag:88200];
        if (viewItem == nil || viewItem.submenu == nil) return 0;
        NSMenuItem *layoutParent = [viewItem.submenu itemWithTag:88951];
        if (layoutParent != nil && layoutParent.submenu != nil) {
            for (int32_t i = 0; i < 6; i++) {
                NSMenuItem *it = [layoutParent.submenu itemWithTag:(88961 + i)];
                if (it != nil) {
                    it.state = (i == layout_idx) ? NSControlStateValueOn : NSControlStateValueOff;
                }
            }
        }
        return 1;
    }
}

int32_t cp_tabs_menu_info(uint8_t *out_buf, size_t cap) {
    if (out_buf == NULL || cap == 0) return 0;
    @autoreleasepool {
        NSMenu *mainMenu = [NSApp mainMenu];
        NSMenuItem *viewItem = (mainMenu != nil) ? [mainMenu itemWithTag:88200] : nil;
        NSMenu *viewMenu = (viewItem != nil) ? viewItem.submenu : nil;
        NSMenuItem *swapItem = (viewMenu != nil) ? [viewMenu itemWithTag:88950] : nil;
        NSMenuItem *layoutParent = (viewMenu != nil) ? [viewMenu itemWithTag:88951] : nil;
        NSInteger subCount = (layoutParent != nil && layoutParent.submenu != nil) ? layoutParent.submenu.numberOfItems : 0;
        NSString *summary = [NSString stringWithFormat:@"swap=%@(%@) can_swap=%d layouts=%ld active=%d",
                             swapItem ? swapItem.title : @"missing",
                             swapItem ? swapItem.keyEquivalent : @"",
                             g_tabs_can_swap ? 1 : 0,
                             (long)subCount,
                             g_tabs_layout_idx];
        NSData *data = [summary dataUsingEncoding:NSUTF8StringEncoding];
        size_t n = data.length;
        if (n >= cap) n = cap - 1;
        if (n > 0) memcpy(out_buf, data.bytes, n);
        out_buf[n] = 0;
        return (int32_t)n;
    }
}
