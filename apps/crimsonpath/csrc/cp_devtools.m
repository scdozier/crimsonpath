#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

enum {
    DEVTOOLS_EVT_NONE          = 0,
    DEVTOOLS_EVT_OPEN_TERMINAL = 1,
    DEVTOOLS_EVT_OPEN_EDITOR   = 2,
};

typedef struct {
    int32_t kind;
    int32_t cg_wid;
} DevtoolsEvent;

static int             g_devtools_pipe[2] = { -1, -1 };
static BOOL            g_devtools_inited  = NO;
static pthread_mutex_t g_devtools_mu      = PTHREAD_MUTEX_INITIALIZER;
static DevtoolsEvent   g_devtools_q[64];
static int             g_devtools_head    = 0;
static int             g_devtools_tail    = 0;

static void dt_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static void dt_signal_pipe(void) {
    int wfd = g_devtools_pipe[1];
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ign = write(wfd, &b, 1);
        (void)_ign;
    }
}

static void dt_push_event(int32_t kind, int32_t cg_wid) {
    pthread_mutex_lock(&g_devtools_mu);
    int next = (g_devtools_tail + 1) % 64;
    if (next != g_devtools_head) {
        g_devtools_q[g_devtools_tail].kind = kind;
        g_devtools_q[g_devtools_tail].cg_wid = cg_wid;
        g_devtools_tail = next;
    }
    pthread_mutex_unlock(&g_devtools_mu);
    dt_signal_pipe();
}

static int32_t dt_key_window_cg_id(void) {
    NSWindow *w = [NSApp keyWindow] ?: [NSApp mainWindow];
    return (w != nil) ? (int32_t)w.windowNumber : 0;
}

@interface CpDevtoolsMenuTarget : NSObject
@end

@implementation CpDevtoolsMenuTarget
- (void)onOpenInTerminal:(id)sender {
    (void)sender;
    dt_push_event(DEVTOOLS_EVT_OPEN_TERMINAL, dt_key_window_cg_id());
}
- (void)onOpenInEditor:(id)sender {
    (void)sender;
    dt_push_event(DEVTOOLS_EVT_OPEN_EDITOR, dt_key_window_cg_id());
}
@end

static CpDevtoolsMenuTarget *g_dt_menu_target = nil;

static NSString *dt_nsstr(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static NSArray<NSString *> *dt_bundle_ids_for_app(NSString *name) {
    if ([name isEqualToString:@"Terminal"])      return @[ @"com.apple.Terminal" ];
    if ([name isEqualToString:@"iTerm"])         return @[ @"com.googlecode.iterm2" ];
    if ([name isEqualToString:@"Warp"])          return @[ @"dev.warp.Warp-Stable", @"dev.warp.Warp-Preview" ];
    if ([name isEqualToString:@"Ghostty"])       return @[ @"com.mitchellh.ghostty" ];
    if ([name isEqualToString:@"VS Code"])       return @[ @"com.microsoft.VSCode", @"com.microsoft.VSCodeInsiders" ];
    if ([name isEqualToString:@"Cursor"])        return @[ @"com.todesktop.230313mzl4w4u92" ];
    if ([name isEqualToString:@"Zed"])           return @[ @"dev.zed.Zed", @"dev.zed.Zed-Preview" ];
    if ([name isEqualToString:@"Xcode"])         return @[ @"com.apple.dt.Xcode" ];
    if ([name isEqualToString:@"Sublime Text"])  return @[ @"com.sublimetext.4", @"com.sublimetext.3" ];
    if ([name isEqualToString:@"Nova"])          return @[ @"com.panic.Nova" ];
    if ([name isEqualToString:@"BBEdit"])        return @[ @"com.barebones.bbedit" ];
    if ([name isEqualToString:@"IntelliJ IDEA"]) return @[ @"com.jetbrains.intellij", @"com.jetbrains.intellij.ce" ];
    if ([name isEqualToString:@"PyCharm"])       return @[ @"com.jetbrains.pycharm", @"com.jetbrains.pycharm.ce" ];
    if ([name isEqualToString:@"WebStorm"])      return @[ @"com.jetbrains.WebStorm" ];
    if ([name isEqualToString:@"GoLand"])        return @[ @"com.jetbrains.goland" ];
    if ([name isEqualToString:@"CLion"])         return @[ @"com.jetbrains.CLion" ];
    if ([name isEqualToString:@"RustRover"])     return @[ @"com.jetbrains.rustrover" ];
    if ([name isEqualToString:@"Rider"])         return @[ @"com.jetbrains.rider" ];
    if ([name isEqualToString:@"PhpStorm"])      return @[ @"com.jetbrains.PhpStorm" ];
    if ([name isEqualToString:@"RubyMine"])      return @[ @"com.jetbrains.rubymine" ];
    if ([name isEqualToString:@"DataGrip"])      return @[ @"com.jetbrains.datagrip" ];
    if ([name isEqualToString:@"Fleet"])         return @[ @"Fleet.app" ];
    return @[];
}

static NSArray<NSString *> *dt_bundle_names_for_app(NSString *name) {
    if ([name isEqualToString:@"VS Code"])       return @[ @"Visual Studio Code.app", @"Visual Studio Code - Insiders.app" ];
    if ([name isEqualToString:@"iTerm"])         return @[ @"iTerm.app", @"iTerm2.app" ];
    if ([name isEqualToString:@"IntelliJ IDEA"]) return @[ @"IntelliJ IDEA.app", @"IntelliJ IDEA Ultimate.app", @"IntelliJ IDEA CE.app" ];
    if ([name isEqualToString:@"PyCharm"])       return @[ @"PyCharm.app", @"PyCharm Professional.app", @"PyCharm CE.app" ];
    return @[ [NSString stringWithFormat:@"%@.app", name] ];
}

static NSURL *dt_resolve_app_url(NSString *appName) {
    if (appName == nil || appName.length == 0) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([appName hasPrefix:@"/"]) {
        BOOL isDir = NO;
        if ([appName.lowercaseString hasSuffix:@".app"] && [fm fileExistsAtPath:appName isDirectory:&isDir] && isDir) {
            return [NSURL fileURLWithPath:appName];
        }
        return nil;
    }
    if ([appName containsString:@"/"] || [appName containsString:@".."]) return nil;
    NSString *home = NSHomeDirectory() ?: @"";
    NSArray<NSString *> *roots = @[
        @"/Applications",
        [home stringByAppendingPathComponent:@"Applications"],
        [home stringByAppendingPathComponent:@"Applications/JetBrains Toolbox"],
        @"/System/Applications/Utilities",
        @"/System/Applications",
    ];
    NSArray<NSString *> *bundleNames = dt_bundle_names_for_app(appName);
    for (NSString *root in roots) {
        if (root.length == 0) continue;
        for (NSString *bn in bundleNames) {
            NSString *full = [root stringByAppendingPathComponent:bn];
            if ([fm fileExistsAtPath:full]) {
                return [NSURL fileURLWithPath:full];
            }
        }
    }
    NSWorkspace *ws = [NSWorkspace sharedWorkspace];
    for (NSString *bid in dt_bundle_ids_for_app(appName)) {
        NSURL *u = [ws URLForApplicationWithBundleIdentifier:bid];
        if (u != nil && [fm fileExistsAtPath:u.path]) {
            return u;
        }
    }
    return nil;
}

int32_t cp_devtools_init(void) {
    if (g_devtools_inited) {
        return g_devtools_pipe[0];
    }
    if (pipe(g_devtools_pipe) == 0) {
        dt_set_nonblock_cloexec(g_devtools_pipe[0]);
        dt_set_nonblock_cloexec(g_devtools_pipe[1]);
        g_devtools_inited = YES;
        return g_devtools_pipe[0];
    }
    return -1;
}

int32_t cp_devtools_wake(void) {
    dt_signal_pipe();
    return 1;
}

int32_t cp_devtools_poll_event(int32_t *out_kind, int32_t *out_cg_wid) {
    int rfd = g_devtools_pipe[0];
    if (rfd >= 0) {
        uint8_t drain[64];
        while (read(rfd, drain, sizeof(drain)) > 0) {}
    }
    int32_t has = 0;
    pthread_mutex_lock(&g_devtools_mu);
    if (g_devtools_head != g_devtools_tail) {
        DevtoolsEvent ev = g_devtools_q[g_devtools_head];
        g_devtools_head = (g_devtools_head + 1) % 64;
        if (out_kind != NULL) *out_kind = ev.kind;
        if (out_cg_wid != NULL) *out_cg_wid = ev.cg_wid;
        has = 1;
    }
    pthread_mutex_unlock(&g_devtools_mu);
    return has;
}

int32_t cp_devtools_ensure_menus(void) {
    @autoreleasepool {
        NSMenu *mainMenu = [NSApp mainMenu];
        if (mainMenu == nil) return 0;
        NSMenuItem *fileItem = [mainMenu itemWithTag:88100];
        if (fileItem == nil || fileItem.submenu == nil) return 0;
        NSMenu *fileMenu = fileItem.submenu;
        if ([fileMenu itemWithTag:88910] != nil) return 1;

        if (g_dt_menu_target == nil) {
            g_dt_menu_target = [[CpDevtoolsMenuTarget alloc] init];
        }

        [fileMenu addItem:[NSMenuItem separatorItem]];

        NSMenuItem *termItem = [[NSMenuItem alloc] initWithTitle:@"Open in Terminal"
                                                          action:@selector(onOpenInTerminal:)
                                                   keyEquivalent:@"T"];
        [termItem setTag:88910];
        [termItem setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift | NSEventModifierFlagOption)];
        [termItem setTarget:g_dt_menu_target];
        [fileMenu addItem:termItem];

        NSMenuItem *edItem = [[NSMenuItem alloc] initWithTitle:@"Open in Editor"
                                                        action:@selector(onOpenInEditor:)
                                                 keyEquivalent:@"E"];
        [edItem setTag:88911];
        [edItem setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift | NSEventModifierFlagOption)];
        [edItem setTarget:g_dt_menu_target];
        [fileMenu addItem:edItem];
        return 1;
    }
}

int32_t cp_devtools_is_app_installed(const uint8_t *name_bytes, size_t name_len) {
    @autoreleasepool {
        NSString *name = dt_nsstr(name_bytes, name_len);
        return (dt_resolve_app_url(name) != nil) ? 1 : 0;
    }
}

int32_t cp_devtools_open_with_app(
    const uint8_t *path_bytes,
    size_t         path_len,
    const uint8_t *app_bytes,
    size_t         app_len
) {
    @autoreleasepool {
        NSString *path = dt_nsstr(path_bytes, path_len);
        NSString *appName = dt_nsstr(app_bytes, app_len);
        if (path.length == 0 || appName.length == 0) return -1;
        NSURL *fileUrl = [NSURL fileURLWithPath:path];
        if (fileUrl == nil) return -2;
        NSURL *appUrl = dt_resolve_app_url(appName);
        if (appUrl == nil) return -3; // Not installed — never fall back to Finder
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        [[NSWorkspace sharedWorkspace] openURLs:@[ fileUrl ]
                           withApplicationAtURL:appUrl
                                  configuration:cfg
                              completionHandler:nil];
        return 1;
    }
}
