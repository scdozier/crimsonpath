#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum {
    CP_SETTINGS_EVT_NONE             = 0,
    CP_SETTINGS_EVT_CLOSED           = 1,
    CP_SETTINGS_EVT_TAB_CHANGED      = 2,
    CP_SETTINGS_EVT_APPEARANCE       = 3,
    CP_SETTINGS_EVT_BOOL             = 4,
    CP_SETTINGS_EVT_DEFAULT_VIEW     = 5,
    CP_SETTINGS_EVT_DEFAULT_SORT     = 6,
    CP_SETTINGS_EVT_ICON_SCALE       = 7,
    CP_SETTINGS_EVT_TEXT_SCALE       = 8,
    CP_SETTINGS_EVT_TERMINAL_APP     = 9,
    CP_SETTINGS_EVT_EDITOR_APP       = 10,
    CP_SETTINGS_EVT_OPEN_WITH_RULE   = 11,
    CP_SETTINGS_EVT_OPEN_WITH_REMOVE = 12,
    CP_SETTINGS_EVT_OPEN_WITH_RESET  = 13,
    CP_SETTINGS_EVT_DOWNLOADS_DIR    = 14,
    CP_SETTINGS_EVT_TIDY_RULE        = 15,
    CP_SETTINGS_EVT_TIDY_SPLIT       = 16,
    CP_SETTINGS_EVT_TIDY_RESET       = 17,
    CP_SETTINGS_EVT_SIDEBAR_ITEM     = 18,
    CP_SETTINGS_EVT_TAG_VISIBLE      = 19,
    CP_SETTINGS_EVT_TAGS_SHOW_ALL    = 20,
    CP_SETTINGS_EVT_CLEAR_CACHES     = 21,
    CP_SETTINGS_EVT_FRAME_MOVED      = 22,
    CP_SETTINGS_EVT_TAG_ADD          = 23,
    CP_SETTINGS_EVT_TAG_REMOVE       = 24,
    CP_SETTINGS_EVT_TAG_COLOR        = 25,
    CP_SETTINGS_EVT_TAG_FAVORITE     = 26,
    CP_SETTINGS_EVT_TINT_FOLDERS     = 27,
};

typedef struct {
    int32_t kind;
    char   *payload;
} SettingsEvent;

#define SETTINGS_QUEUE_CAP 64

static int             g_settings_pipe[2] = { -1, -1 };
static BOOL            g_settings_inited  = NO;
static pthread_mutex_t g_settings_lock    = PTHREAD_MUTEX_INITIALIZER;
static SettingsEvent   g_settings_q[SETTINGS_QUEUE_CAP];
static int             g_settings_head    = 0;
static int             g_settings_tail    = 0;

static void settings_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static void settings_signal_pipe(void) {
    int wfd = g_settings_pipe[1];
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ig = write(wfd, &b, 1);
        (void)_ig;
    }
}

static NSString *settings_clean_field(NSString *s) {
    if (s == nil) return @"";
    NSString *out = [s stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    out = [out stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    out = [out stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return out;
}

static void settings_enqueue(int32_t kind, NSString *payload) {
    const char *utf8 = (payload != nil) ? [payload UTF8String] : "";
    char *copy = (utf8 != NULL) ? strdup(utf8) : strdup("");
    pthread_mutex_lock(&g_settings_lock);
    int next = (g_settings_tail + 1) % SETTINGS_QUEUE_CAP;
    if (next != g_settings_head) {
        g_settings_q[g_settings_tail].kind = kind;
        g_settings_q[g_settings_tail].payload = copy;
        g_settings_tail = next;
    } else {
        free(copy);
    }
    pthread_mutex_unlock(&g_settings_lock);
    settings_signal_pipe();
}

static NSString *settings_nsstr(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static NSAppearance *settings_appearance_for_mode(int32_t mode) {
    if (mode == 0) {
        return nil; // System: inherit NSApp.effectiveAppearance natively
    }
    BOOL hc = [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldIncreaseContrast];
    BOOL dark = (mode == 2);
    NSAppearanceName name = dark
        ? (hc ? NSAppearanceNameAccessibilityHighContrastDarkAqua : NSAppearanceNameDarkAqua)
        : (hc ? NSAppearanceNameAccessibilityHighContrastAqua : NSAppearanceNameAqua);
    NSAppearance *ap = [NSAppearance appearanceNamed:name];
    if (ap == nil) {
        ap = [NSAppearance appearanceNamed:(dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua)];
    }
    return ap;
}

static NSURL *settings_resolve_app_url(NSString *appSpec) {
    if (appSpec == nil || appSpec.length == 0) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([appSpec hasPrefix:@"/"]) {
        BOOL isDir = NO;
        if ([appSpec.lowercaseString hasSuffix:@".app"] && [fm fileExistsAtPath:appSpec isDirectory:&isDir] && isDir) {
            return [NSURL fileURLWithPath:appSpec];
        }
        return nil;
    }
    if ([appSpec containsString:@"/"] || [appSpec containsString:@".."]) return nil;
    NSString *home = NSHomeDirectory() ?: @"";
    NSArray<NSString *> *roots = @[
        @"/Applications",
        [home stringByAppendingPathComponent:@"Applications"],
        [home stringByAppendingPathComponent:@"Applications/JetBrains Toolbox"],
        @"/System/Applications",
        @"/System/Applications/Utilities",
        @"/System/Library/CoreServices/Applications",
    ];
    NSMutableArray<NSString *> *bundleNames = [NSMutableArray array];
    if ([appSpec isEqualToString:@"VS Code"]) {
        [bundleNames addObjectsFromArray:@[ @"Visual Studio Code.app", @"Visual Studio Code - Insiders.app" ]];
    } else if ([appSpec isEqualToString:@"iTerm"]) {
        [bundleNames addObjectsFromArray:@[ @"iTerm.app", @"iTerm2.app" ]];
    } else if ([appSpec isEqualToString:@"IntelliJ IDEA"]) {
        [bundleNames addObjectsFromArray:@[ @"IntelliJ IDEA.app", @"IntelliJ IDEA Ultimate.app", @"IntelliJ IDEA CE.app" ]];
    } else if ([appSpec isEqualToString:@"PyCharm"]) {
        [bundleNames addObjectsFromArray:@[ @"PyCharm.app", @"PyCharm Professional.app", @"PyCharm CE.app" ]];
    } else if ([appSpec hasSuffix:@".app"]) {
        [bundleNames addObject:appSpec];
    } else {
        [bundleNames addObject:[NSString stringWithFormat:@"%@.app", appSpec]];
    }
    for (NSString *root in roots) {
        if (root.length == 0) continue;
        for (NSString *bn in bundleNames) {
            NSString *full = [root stringByAppendingPathComponent:bn];
            if ([fm fileExistsAtPath:full]) {
                return [NSURL fileURLWithPath:full];
            }
        }
    }
    return nil;
}

static NSString *settings_app_display_name(NSString *appSpec) {
    if (appSpec == nil || appSpec.length == 0) return @"System Default";
    if ([appSpec isEqualToString:@"system"]) return @"System Default";
    if ([appSpec isEqualToString:@"builtin"]) return @"Built-in Editor";
    NSString *base = [appSpec hasPrefix:@"/"] ? appSpec.lastPathComponent : appSpec;
    if (base.length > 4 && [[base lowercaseString] hasSuffix:@".app"]) {
        return [base substringToIndex:base.length - 4];
    }
    return base;
}

static NSImage *settings_small_app_icon(NSString *appSpec) {
    NSURL *u = settings_resolve_app_url(appSpec);
    if (u == nil) return nil;
    NSImage *img = [[NSWorkspace sharedWorkspace] iconForFile:u.path];
    if (img == nil) return nil;
    NSImage *copy = [img copy];
    copy.size = NSMakeSize(16.0, 16.0);
    return copy;
}

static NSImage *settings_symbol_icon(NSString *name, CGFloat pt) {
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:name];
    if (img == nil) return nil;
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:pt weight:NSFontWeightRegular];
    NSImage *configured = [img imageWithSymbolConfiguration:cfg];
    [configured setTemplate:YES];
    return configured ?: img;
}

static unsigned int settings_tag_hex_for_color(int32_t colorIdx) {
    switch (colorIdx) {
        case 1: return 0x9CA3AFu; // Gray
        case 2: return 0x22C55Eu; // Green
        case 3: return 0xA855F7u; // Purple
        case 4: return 0x3B82F6u; // Blue
        case 5: return 0xEAB308u; // Yellow
        case 6: return 0xEF4444u; // Red
        case 7: return 0xF97316u; // Orange
        default: return 0u;
    }
}

static NSImage *settings_tag_dot_image_for_color(int32_t colorIdx) {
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
    unsigned int rgb = settings_tag_hex_for_color(colorIdx);
    NSImage *img = [NSImage imageWithSize:sz flipped:NO drawingHandler:^BOOL(NSRect dst) {
        NSColor *col = [NSColor colorWithSRGBRed:((rgb >> 16) & 0xff) / 255.0
                                           green:((rgb >> 8) & 0xff) / 255.0
                                            blue:(rgb & 0xff) / 255.0
                                           alpha:1.0];
        [col setFill];
        NSBezierPath *bp = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(dst, 1.0, 1.0)];
        [bp fill];
        return YES;
    }];
    [img setTemplate:NO];
    return img;
}

static void settings_populate_tag_color_popup(NSPopUpButton *pop, int32_t selectedColor, NSString *tagName) {
    static const int32_t kOrder[8] = { 0, 6, 7, 5, 2, 4, 3, 1 };
    NSArray<NSString *> *labels = @[ @"None", @"Red", @"Orange", @"Yellow", @"Green", @"Blue", @"Purple", @"Gray" ];
    [pop removeAllItems];
    NSMenuItem *selected = nil;
    for (int i = 0; i < 8; i++) {
        int32_t c = kOrder[i];
        NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:labels[i] action:nil keyEquivalent:@""];
        mi.image = settings_tag_dot_image_for_color(c);
        mi.tag = c;
        if (tagName != nil) {
            mi.representedObject = @{ @"name": tagName, @"color": @(c) };
        }
        [pop.menu addItem:mi];
        if (c == selectedColor) selected = mi;
    }
    if (selected != nil) [pop selectItem:selected];
    else [pop selectItemAtIndex:0];
}

static NSBox *settings_make_separator(void) {
    NSBox *sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    sep.boxType = NSBoxSeparator;
    sep.translatesAutoresizingMaskIntoConstraints = NO;
    return sep;
}

static NSTextField *settings_make_label(NSString *text, NSTextAlignment align, NSFont *font, NSColor *color) {
    NSTextField *tf = [NSTextField labelWithString:(text ?: @"")];
    tf.alignment = align;
    tf.font = font ?: [NSFont systemFontOfSize:13.0];
    if (color != nil) tf.textColor = color;
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    return tf;
}

static NSButton *settings_make_checkbox(NSString *title, id target, SEL action) {
    NSButton *btn = [NSButton checkboxWithTitle:(title ?: @"") target:target action:action];
    btn.font = [NSFont systemFontOfSize:13.0];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    return btn;
}

static NSView *settings_make_form_row(NSString *labelText, NSView *control, CGFloat labelW) {
    NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *lbl = settings_make_label(labelText, NSTextAlignmentRight, [NSFont systemFontOfSize:13.0], [NSColor labelColor]);
    [row addSubview:lbl];
    control.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:control];

    [NSLayoutConstraint activateConstraints:@[
        [lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [lbl.widthAnchor constraintEqualToConstant:labelW],
        [lbl.centerYAnchor constraintEqualToAnchor:control.centerYAnchor],
        [control.leadingAnchor constraintEqualToAnchor:lbl.trailingAnchor constant:10.0],
        [control.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
        [control.topAnchor constraintEqualToAnchor:row.topAnchor],
        [control.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
    ]];
    return row;
}

@interface CpFlippedView : NSView
@end

@implementation CpFlippedView
- (BOOL)isFlipped { return YES; }
@end

// ---------- Settings Window Subclass (Cmd+W closes Settings, never main window tab) ----------

@interface CpSettingsWindow : NSWindow
@end

static int32_t         g_settings_live_windows = 0;
static int32_t         g_settings_live_ctrls   = 0;

@implementation CpSettingsWindow
- (instancetype)initWithContentRect:(NSRect)contentRect
                          styleMask:(NSWindowStyleMask)style
                            backing:(NSBackingStoreType)backingStoreType
                              defer:(BOOL)flag {
    self = [super initWithContentRect:contentRect styleMask:style backing:backingStoreType defer:flag];
    if (self != nil) {
        g_settings_live_windows += 1;
    }
    return self;
}
- (void)dealloc {
    g_settings_live_windows -= 1;
}
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (event.type == NSEventTypeKeyDown) {
        NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
        NSString *chars = event.charactersIgnoringModifiers.lowercaseString;
        if (mods == NSEventModifierFlagCommand && [chars isEqualToString:@"w"]) {
            [self performClose:nil];
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}
@end

// ---------- Settings TabViewController Subclass ----------

@class CpSettingsController;

@interface CpSettingsTabVC : NSTabViewController
@property (nonatomic, weak) CpSettingsController *owner;
@property (nonatomic, assign) BOOL suppressTabEvent;
@end

// ---------- Main Settings Controller ----------

@interface CpSettingsController : NSObject <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property (nonatomic, strong) CpSettingsWindow *window;
@property (nonatomic, strong) CpSettingsTabVC *tabVC;
@property (nonatomic, assign) BOOL syncing;
@property (nonatomic, strong) NSDictionary *state;

// Tab 0: General
@property (nonatomic, strong) NSSegmentedControl *appearanceSeg;
@property (nonatomic, strong) NSButton *reopenLastChk;
@property (nonatomic, strong) NSPopUpButton *defaultViewPop;
@property (nonatomic, strong) NSPopUpButton *defaultSortPop;
@property (nonatomic, strong) NSButton *showHiddenChk;
@property (nonatomic, strong) NSButton *showSidebarChk;
@property (nonatomic, strong) NSButton *showPathBarChk;
@property (nonatomic, strong) NSButton *showStatusBarChk;

// Tab 1: Tags
@property (nonatomic, strong) NSTableView *tagsTable;
@property (nonatomic, strong) NSArray<NSDictionary *> *tagsRows;
@property (nonatomic, strong) NSButton *tagRemoveBtn;
@property (nonatomic, strong) NSView *tagAddBar;
@property (nonatomic, strong) NSTextField *addTagNameField;
@property (nonatomic, strong) NSPopUpButton *addTagColorPop;
@property (nonatomic, strong) NSButton *tintFoldersChk;
@property (nonatomic, strong) NSStackView *favTagsStack;

// Tab 2: Sidebar
@property (nonatomic, strong) NSStackView *sidebarStack;

// Tab 3: Apps
@property (nonatomic, strong) NSPopUpButton *terminalPop;
@property (nonatomic, strong) NSPopUpButton *editorPop;
@property (nonatomic, strong) NSTableView *openWithTable;
@property (nonatomic, strong) NSArray<NSDictionary *> *openWithRows;
@property (nonatomic, strong) NSTextField *customExtField;

// Tab 4: Downloads
@property (nonatomic, strong) NSTextField *downloadsPathLabel;
@property (nonatomic, strong) NSTableView *tidyTable;
@property (nonatomic, strong) NSArray<NSDictionary *> *tidyRows;

// Tab 5: Advanced
@property (nonatomic, strong) NSSlider *textScaleSlider;
@property (nonatomic, strong) NSTextField *textScaleLabel;
@property (nonatomic, strong) NSButton *textScaleResetBtn;
@property (nonatomic, strong) NSSegmentedControl *iconScaleSeg;
@property (nonatomic, strong) NSButton *showExtChk;
@property (nonatomic, strong) NSButton *confirmTrashChk;

- (void)handleTabSelected:(NSInteger)index animate:(BOOL)animate;
- (void)applyStateDict:(NSDictionary *)dict;
@end

static CpSettingsController *g_settings_ctrl = nil;

@implementation CpSettingsTabVC
- (void)tabView:(NSTabView *)tabView didSelectTabViewItem:(NSTabViewItem *)tabViewItem {
    [super tabView:tabView didSelectTabViewItem:tabViewItem];
    NSInteger idx = [tabView indexOfTabViewItem:tabViewItem];
    if (idx >= 0 && self.owner != nil) {
        [self.owner handleTabSelected:idx animate:!self.suppressTabEvent];
    }
}
@end

static const CGFloat kSettingsWidth = 520.0;
static const CGFloat kLabelW = 148.0;

@implementation CpSettingsController

- (instancetype)initWithState:(NSDictionary *)dict initialTab:(NSInteger)tabIdx {
    self = [super init];
    if (self == nil) return nil;
    g_settings_live_ctrls += 1;
    self.state = dict ?: @{};

    self.tabVC = [[CpSettingsTabVC alloc] init];
    self.tabVC.owner = self;
    self.tabVC.tabStyle = NSTabViewControllerTabStyleToolbar;
    self.tabVC.transitionOptions = NSViewControllerTransitionNone;
    self.tabVC.suppressTabEvent = YES;

    [self.tabVC addTabViewItem:[self buildGeneralTab]];
    [self.tabVC addTabViewItem:[self buildTagsTab]];
    [self.tabVC addTabViewItem:[self buildSidebarTab]];
    [self.tabVC addTabViewItem:[self buildAppsTab]];
    [self.tabVC addTabViewItem:[self buildDownloadsTab]];
    [self.tabVC addTabViewItem:[self buildAdvancedTab]];

    NSInteger clampedTab = (tabIdx >= 0 && tabIdx < 6) ? tabIdx : 0;
    self.tabVC.selectedTabViewItemIndex = clampedTab;

    NSSize pref = self.tabVC.tabViewItems[clampedTab].viewController.preferredContentSize;
    NSRect contentRect = NSMakeRect(0.0, 0.0, pref.width, pref.height);
    NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    CpSettingsWindow *win = [[CpSettingsWindow alloc] initWithContentRect:contentRect
                                                                        styleMask:mask
                                                                          backing:NSBackingStoreBuffered
                                                                            defer:NO];
    // Under ARC (-fobjc-arc), releasedWhenClosed MUST be NO to avoid double-release;
    // dropping self.window and g_settings_ctrl in windowWillClose: deallocates cleanly.
    win.releasedWhenClosed = NO;
    win.delegate = self;
    win.contentViewController = self.tabVC;
    if (@available(macOS 11.0, *)) {
        win.toolbarStyle = NSWindowToolbarStylePreference;
    }
    win.title = self.tabVC.tabViewItems[clampedTab].label;
    self.window = win;

    [self applyStateDict:self.state];
    [self restoreWindowOriginFromState:self.state];
    self.tabVC.suppressTabEvent = NO;
    return self;
}

- (void)restoreWindowOriginFromState:(NSDictionary *)dict {
    NSString *frameStr = [dict[@"frame"] isKindOfClass:[NSString class]] ? dict[@"frame"] : @"";
    NSArray<NSString *> *parts = [frameStr componentsSeparatedByString:@","];
    if (parts.count == 2) {
        double x = [parts[0] doubleValue];
        double topY = [parts[1] doubleValue];
        if (isfinite(x) && isfinite(topY) && (x != 0.0 || topY != 0.0)) {
            NSScreen *scr = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
            NSRect vis = (scr != nil) ? scr.visibleFrame : NSMakeRect(0, 0, 1440, 900);
            NSRect f = self.window.frame;
            CGFloat clampedX = fmin(fmax(x, vis.origin.x), NSMaxX(vis) - f.size.width);
            CGFloat clampedTop = fmin(fmax(topY, vis.origin.y + f.size.height), NSMaxY(vis));
            [self.window setFrameTopLeftPoint:NSMakePoint(clampedX, clampedTop)];
            return;
        }
    }
    [self.window center];
}

- (void)handleTabSelected:(NSInteger)index animate:(BOOL)animate {
    if (self.window == nil || index < 0 || index >= (NSInteger)self.tabVC.tabViewItems.count) return;
    NSTabViewItem *item = self.tabVC.tabViewItems[index];
    self.window.title = item.label;
    NSSize pref = item.viewController.preferredContentSize;
    NSRect frame = self.window.frame;
    NSRect contentRect = [self.window contentRectForFrameRect:frame];
    CGFloat topY = NSMaxY(frame);
    NSRect newContent = NSMakeRect(contentRect.origin.x, contentRect.origin.y, pref.width, pref.height);
    NSRect newFrame = [self.window frameRectForContentRect:newContent];
    newFrame.origin.x = frame.origin.x;
    newFrame.origin.y = topY - newFrame.size.height;
    [self.window setFrame:newFrame display:YES animate:animate];
    if (!self.tabVC.suppressTabEvent) {
        settings_enqueue(CP_SETTINGS_EVT_TAB_CHANGED, [NSString stringWithFormat:@"%ld", (long)index]);
    }
}

// ---------- Tab 0: General ----------

static NSString *settings_app_version_string(void) {
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *v = [info[@"CFBundleShortVersionString"] isKindOfClass:[NSString class]]
        ? info[@"CFBundleShortVersionString"] : @"";
    if (v.length == 0) v = @"0.1.3";
    return [NSString stringWithFormat:@"CrimsonPath %@", v];
}

static NSTextField *settings_make_version_footer(void) {
    return settings_make_label(
        settings_app_version_string(),
        NSTextAlignmentRight,
        [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular],
        [NSColor tertiaryLabelColor]
    );
}

- (NSTabViewItem *)buildGeneralTab {
    NSViewController *vc = [[NSViewController alloc] init];
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kSettingsWidth, 336.0)];
    vc.view = root;
    vc.preferredContentSize = NSMakeSize(kSettingsWidth, 336.0);

    self.appearanceSeg = [NSSegmentedControl segmentedControlWithLabels:@[ @"System", @"Light", @"Dark" ]
                                                           trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                 target:self
                                                                 action:@selector(onAppearanceChanged:)];
    self.appearanceSeg.segmentStyle = NSSegmentStyleRounded;
    [self.appearanceSeg setWidth:82.0 forSegment:0];
    [self.appearanceSeg setWidth:82.0 forSegment:1];
    [self.appearanceSeg setWidth:82.0 forSegment:2];

    self.reopenLastChk = settings_make_checkbox(@"Reopen last folder on launch", self, @selector(onBoolCheckbox:));
    self.reopenLastChk.identifier = @"start_in_last_folder";

    self.defaultViewPop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.defaultViewPop addItemsWithTitles:@[ @"Icons", @"List", @"Kind", @"Date" ]];
    self.defaultViewPop.target = self;
    self.defaultViewPop.action = @selector(onDefaultViewChanged:);
    [self.defaultViewPop.widthAnchor constraintEqualToConstant:170.0].active = YES;

    self.defaultSortPop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.defaultSortPop addItemsWithTitles:@[ @"Name", @"Kind", @"Date Modified", @"Date Added", @"Size" ]];
    self.defaultSortPop.target = self;
    self.defaultSortPop.action = @selector(onDefaultSortChanged:);
    [self.defaultSortPop.widthAnchor constraintEqualToConstant:170.0].active = YES;

    self.showHiddenChk = settings_make_checkbox(@"Show hidden files", self, @selector(onBoolCheckbox:));
    self.showHiddenChk.identifier = @"show_hidden";
    self.showSidebarChk = settings_make_checkbox(@"Show sidebar", self, @selector(onBoolCheckbox:));
    self.showSidebarChk.identifier = @"show_sidebar";
    self.showPathBarChk = settings_make_checkbox(@"Show path bar", self, @selector(onBoolCheckbox:));
    self.showPathBarChk.identifier = @"show_path_bar";
    self.showStatusBarChk = settings_make_checkbox(@"Show status bar", self, @selector(onBoolCheckbox:));
    self.showStatusBarChk.identifier = @"show_status_bar";

    NSStackView *ifaceStack = [NSStackView stackViewWithViews:@[
        self.showHiddenChk,
        self.showSidebarChk,
        self.showPathBarChk,
        self.showStatusBarChk,
    ]];
    ifaceStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    ifaceStack.alignment = NSLayoutAttributeLeading;
    ifaceStack.spacing = 8.0;
    ifaceStack.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *rAppearance = settings_make_form_row(@"Appearance:", self.appearanceSeg, kLabelW);
    NSBox *sep1 = settings_make_separator();
    NSView *rReopen = settings_make_form_row(@"New windows:", self.reopenLastChk, kLabelW);
    NSView *rView = settings_make_form_row(@"Default view:", self.defaultViewPop, kLabelW);
    NSView *rSort = settings_make_form_row(@"Default sort:", self.defaultSortPop, kLabelW);
    NSBox *sep2 = settings_make_separator();

    // Interface row with top-aligned label
    NSView *rIface = [[NSView alloc] initWithFrame:NSZeroRect];
    rIface.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *ifaceLbl = settings_make_label(@"Interface:", NSTextAlignmentRight, [NSFont systemFontOfSize:13.0], [NSColor labelColor]);
    [rIface addSubview:ifaceLbl];
    [rIface addSubview:ifaceStack];
    [NSLayoutConstraint activateConstraints:@[
        [ifaceLbl.leadingAnchor constraintEqualToAnchor:rIface.leadingAnchor],
        [ifaceLbl.widthAnchor constraintEqualToConstant:kLabelW],
        [ifaceLbl.topAnchor constraintEqualToAnchor:ifaceStack.topAnchor constant:1.0],
        [ifaceStack.leadingAnchor constraintEqualToAnchor:ifaceLbl.trailingAnchor constant:10.0],
        [ifaceStack.trailingAnchor constraintLessThanOrEqualToAnchor:rIface.trailingAnchor],
        [ifaceStack.topAnchor constraintEqualToAnchor:rIface.topAnchor],
        [ifaceStack.bottomAnchor constraintEqualToAnchor:rIface.bottomAnchor],
    ]];

    NSStackView *mainStack = [NSStackView stackViewWithViews:@[
        rAppearance, sep1, rReopen, rView, rSort, sep2, rIface
    ]];
    mainStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    mainStack.alignment = NSLayoutAttributeLeading;
    mainStack.spacing = 12.0;
    mainStack.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:mainStack];

    NSTextField *verLbl = settings_make_version_footer();
    [root addSubview:verLbl];

    [NSLayoutConstraint activateConstraints:@[
        [mainStack.topAnchor constraintEqualToAnchor:root.topAnchor constant:20.0],
        [mainStack.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [mainStack.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [rAppearance.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [sep1.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [rReopen.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [rView.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [rSort.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [sep2.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [rIface.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [verLbl.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [verLbl.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-12.0],
        [verLbl.topAnchor constraintGreaterThanOrEqualToAnchor:mainStack.bottomAnchor constant:8.0],
    ]];

    NSTabViewItem *item = [NSTabViewItem tabViewItemWithViewController:vc];
    item.identifier = @"general";
    item.label = @"General";
    item.image = settings_symbol_icon(@"gearshape", 18.0);
    return item;
}

// ---------- Tab 1: Tags ----------

- (NSTabViewItem *)buildTagsTab {
    NSViewController *vc = [[NSViewController alloc] init];
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kSettingsWidth, 430.0)];
    vc.view = root;
    vc.preferredContentSize = NSMakeSize(kSettingsWidth, 430.0);

    NSTextField *hdr = settings_make_label(@"Show these tags in the sidebar:", NSTextAlignmentLeft, [NSFont systemFontOfSize:13.0], [NSColor labelColor]);

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.borderType = NSBezelBorder;

    NSTableView *tv = [[NSTableView alloc] initWithFrame:NSZeroRect];
    tv.identifier = @"tags_table";
    tv.headerView = nil;
    tv.usesAlternatingRowBackgroundColors = YES;
    tv.rowHeight = 27.0;
    tv.columnAutoresizingStyle = NSTableViewSequentialColumnAutoresizingStyle;
    tv.selectionHighlightStyle = NSTableViewSelectionHighlightStyleRegular;
    tv.allowsEmptySelection = YES;
    tv.allowsMultipleSelection = NO;
    tv.dataSource = self;
    tv.delegate = self;

    NSTableColumn *colVis = [[NSTableColumn alloc] initWithIdentifier:@"tag_vis"];
    colVis.width = 28.0;
    colVis.minWidth = 28.0;
    colVis.maxWidth = 28.0;
    [tv addTableColumn:colVis];

    NSTableColumn *colName = [[NSTableColumn alloc] initWithIdentifier:@"tag_name"];
    colName.width = kSettingsWidth - 220.0;
    colName.minWidth = 140.0;
    colName.resizingMask = NSTableColumnAutoresizingMask;
    [tv addTableColumn:colName];

    NSTableColumn *colColor = [[NSTableColumn alloc] initWithIdentifier:@"tag_color"];
    colColor.width = 104.0;
    colColor.minWidth = 96.0;
    colColor.maxWidth = 114.0;
    [tv addTableColumn:colColor];

    NSTableColumn *colFav = [[NSTableColumn alloc] initWithIdentifier:@"tag_fav"];
    colFav.width = 34.0;
    colFav.minWidth = 34.0;
    colFav.maxWidth = 34.0;
    [tv addTableColumn:colFav];

    scroll.documentView = tv;
    self.tagsTable = tv;

    // Action bar: [+] [−]  ...  [Show All]
    NSButton *addBtn = [NSButton buttonWithTitle:@"+" target:self action:@selector(onToggleAddTagBar:)];
    addBtn.bezelStyle = NSBezelStyleSmallSquare;
    addBtn.toolTip = @"Add a custom tag";
    addBtn.translatesAutoresizingMaskIntoConstraints = NO;

    NSButton *remBtn = [NSButton buttonWithTitle:@"−" target:self action:@selector(onRemoveSelectedTag:)];
    remBtn.bezelStyle = NSBezelStyleSmallSquare;
    remBtn.toolTip = @"Remove tag from list (never removes from files on disk)";
    remBtn.enabled = NO;
    remBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.tagRemoveBtn = remBtn;

    NSButton *showAllBtn = [NSButton buttonWithTitle:@"Show All" target:self action:@selector(onTagsShowAll:)];
    showAllBtn.controlSize = NSControlSizeSmall;
    showAllBtn.translatesAutoresizingMaskIntoConstraints = NO;

    // Inline Add Tag bar: [New tag name…] [Color popup] [Add]
    NSView *addBar = [[NSView alloc] initWithFrame:NSZeroRect];
    addBar.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *nameField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    nameField.placeholderString = @"New tag name…";
    nameField.font = [NSFont systemFontOfSize:12.5];
    nameField.controlSize = NSControlSizeSmall;
    nameField.target = self;
    nameField.action = @selector(onConfirmAddTag:);
    nameField.translatesAutoresizingMaskIntoConstraints = NO;
    self.addTagNameField = nameField;

    NSPopUpButton *colorPop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    colorPop.controlSize = NSControlSizeSmall;
    colorPop.font = [NSFont systemFontOfSize:12.0];
    colorPop.translatesAutoresizingMaskIntoConstraints = NO;
    settings_populate_tag_color_popup(colorPop, 0, nil);
    self.addTagColorPop = colorPop;

    NSButton *confirmAddBtn = [NSButton buttonWithTitle:@"Add Tag" target:self action:@selector(onConfirmAddTag:)];
    confirmAddBtn.controlSize = NSControlSizeSmall;
    confirmAddBtn.bezelStyle = NSBezelStyleRounded;
    confirmAddBtn.translatesAutoresizingMaskIntoConstraints = NO;

    [addBar addSubview:nameField];
    [addBar addSubview:colorPop];
    [addBar addSubview:confirmAddBtn];
    [NSLayoutConstraint activateConstraints:@[
        [nameField.leadingAnchor constraintEqualToAnchor:addBar.leadingAnchor],
        [nameField.centerYAnchor constraintEqualToAnchor:addBar.centerYAnchor],
        [colorPop.leadingAnchor constraintEqualToAnchor:nameField.trailingAnchor constant:6.0],
        [colorPop.widthAnchor constraintEqualToConstant:102.0],
        [colorPop.centerYAnchor constraintEqualToAnchor:addBar.centerYAnchor],
        [confirmAddBtn.leadingAnchor constraintEqualToAnchor:colorPop.trailingAnchor constant:6.0],
        [confirmAddBtn.trailingAnchor constraintEqualToAnchor:addBar.trailingAnchor],
        [confirmAddBtn.centerYAnchor constraintEqualToAnchor:addBar.centerYAnchor],
        [addBar.heightAnchor constraintEqualToConstant:26.0],
    ]];
    self.tagAddBar = addBar;

    NSBox *sep1 = settings_make_separator();

    self.tintFoldersChk = settings_make_checkbox(@"Tint folders based on tags", self, @selector(onTintFoldersToggle:));

    NSBox *sep2 = settings_make_separator();

    NSTextField *favHdr = settings_make_label(@"Favorite Tags:", NSTextAlignmentLeft, [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium], [NSColor labelColor]);
    NSTextField *favSub = settings_make_label(@"Click ★ above to show tags in right-click & toolbar quick menu.", NSTextAlignmentLeft, [NSFont systemFontOfSize:11.0], [NSColor secondaryLabelColor]);

    NSBox *favWell = [[NSBox alloc] initWithFrame:NSZeroRect];
    favWell.boxType = NSBoxCustom;
    favWell.cornerRadius = 6.0;
    favWell.borderWidth = 0.75;
    favWell.borderColor = [NSColor separatorColor];
    favWell.fillColor = [NSColor controlBackgroundColor];
    favWell.contentViewMargins = NSMakeSize(8.0, 5.0);
    favWell.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *favStack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    favStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    favStack.alignment = NSLayoutAttributeCenterY;
    favStack.spacing = 7.0;
    favStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.favTagsStack = favStack;
    [favWell.contentView addSubview:favStack];
    [NSLayoutConstraint activateConstraints:@[
        [favStack.leadingAnchor constraintEqualToAnchor:favWell.contentView.leadingAnchor],
        [favStack.trailingAnchor constraintLessThanOrEqualToAnchor:favWell.contentView.trailingAnchor],
        [favStack.centerYAnchor constraintEqualToAnchor:favWell.contentView.centerYAnchor],
        [favWell.heightAnchor constraintEqualToConstant:30.0],
    ]];

    [root addSubview:hdr];
    [root addSubview:scroll];
    [root addSubview:addBtn];
    [root addSubview:remBtn];
    [root addSubview:showAllBtn];
    [root addSubview:addBar];
    [root addSubview:sep1];
    [root addSubview:self.tintFoldersChk];
    [root addSubview:sep2];
    [root addSubview:favHdr];
    [root addSubview:favSub];
    [root addSubview:favWell];

    [NSLayoutConstraint activateConstraints:@[
        [hdr.topAnchor constraintEqualToAnchor:root.topAnchor constant:14.0],
        [hdr.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],

        [scroll.topAnchor constraintEqualToAnchor:hdr.bottomAnchor constant:8.0],
        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [scroll.heightAnchor constraintEqualToConstant:192.0],

        [addBtn.topAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:6.0],
        [addBtn.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [addBtn.widthAnchor constraintEqualToConstant:24.0],
        [addBtn.heightAnchor constraintEqualToConstant:22.0],

        [remBtn.centerYAnchor constraintEqualToAnchor:addBtn.centerYAnchor],
        [remBtn.leadingAnchor constraintEqualToAnchor:addBtn.trailingAnchor constant:2.0],
        [remBtn.widthAnchor constraintEqualToConstant:24.0],
        [remBtn.heightAnchor constraintEqualToConstant:22.0],

        [showAllBtn.centerYAnchor constraintEqualToAnchor:addBtn.centerYAnchor],
        [showAllBtn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],

        [addBar.topAnchor constraintEqualToAnchor:addBtn.bottomAnchor constant:8.0],
        [addBar.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [addBar.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],

        [sep1.topAnchor constraintEqualToAnchor:addBar.bottomAnchor constant:10.0],
        [sep1.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [sep1.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],

        [self.tintFoldersChk.topAnchor constraintEqualToAnchor:sep1.bottomAnchor constant:10.0],
        [self.tintFoldersChk.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],

        [sep2.topAnchor constraintEqualToAnchor:self.tintFoldersChk.bottomAnchor constant:10.0],
        [sep2.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [sep2.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],

        [favHdr.topAnchor constraintEqualToAnchor:sep2.bottomAnchor constant:10.0],
        [favHdr.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],

        [favSub.centerYAnchor constraintEqualToAnchor:favHdr.centerYAnchor],
        [favSub.leadingAnchor constraintEqualToAnchor:favHdr.trailingAnchor constant:8.0],

        [favWell.topAnchor constraintEqualToAnchor:favHdr.bottomAnchor constant:6.0],
        [favWell.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [favWell.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
    ]];

    NSTabViewItem *item = [NSTabViewItem tabViewItemWithViewController:vc];
    item.identifier = @"tags";
    item.label = @"Tags";
    item.image = settings_symbol_icon(@"tag", 18.0);
    return item;
}

- (void)rebuildFavoriteTagsStrip {
    if (self.favTagsStack == nil) return;
    for (NSView *sub in [self.favTagsStack.arrangedSubviews copy]) {
        [self.favTagsStack removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }
    NSInteger totalFavs = 0;
    for (NSDictionary *tr in self.tagsRows) {
        if ([tr[@"favorite"] boolValue]) totalFavs += 1;
    }
    NSInteger shown = 0;
    NSInteger maxShown = (totalFavs > 7) ? 6 : 7;
    for (NSDictionary *tr in self.tagsRows) {
        if (![tr[@"favorite"] boolValue]) continue;
        if (shown >= maxShown) break;
        NSString *nm = tr[@"name"] ?: @"";
        int32_t col = [tr[@"color"] intValue];
        NSView *chip = [[NSView alloc] initWithFrame:NSZeroRect];
        chip.translatesAutoresizingMaskIntoConstraints = NO;
        NSImageView *dot = [[NSImageView alloc] initWithFrame:NSZeroRect];
        dot.image = settings_tag_dot_image_for_color(col);
        dot.translatesAutoresizingMaskIntoConstraints = NO;
        NSTextField *lbl = settings_make_label(nm, NSTextAlignmentLeft, [NSFont systemFontOfSize:11.0], [NSColor labelColor]);
        [chip addSubview:dot];
        [chip addSubview:lbl];
        [NSLayoutConstraint activateConstraints:@[
            [dot.leadingAnchor constraintEqualToAnchor:chip.leadingAnchor],
            [dot.centerYAnchor constraintEqualToAnchor:chip.centerYAnchor],
            [dot.widthAnchor constraintEqualToConstant:10.0],
            [dot.heightAnchor constraintEqualToConstant:10.0],
            [lbl.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:3.5],
            [lbl.trailingAnchor constraintEqualToAnchor:chip.trailingAnchor],
            [lbl.centerYAnchor constraintEqualToAnchor:chip.centerYAnchor],
            [chip.heightAnchor constraintEqualToConstant:18.0],
        ]];
        [self.favTagsStack addArrangedSubview:chip];
        shown += 1;
    }
    if (totalFavs > shown) {
        NSTextField *more = settings_make_label([NSString stringWithFormat:@"+%ld more", (long)(totalFavs - shown)], NSTextAlignmentLeft, [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium], [NSColor secondaryLabelColor]);
        [self.favTagsStack addArrangedSubview:more];
    }
    if (shown == 0) {
        NSTextField *empty = settings_make_label(@"No favorite tags selected", NSTextAlignmentLeft, [NSFont systemFontOfSize:11.5], [NSColor tertiaryLabelColor]);
        [self.favTagsStack addArrangedSubview:empty];
    }
}

// ---------- Tab 2: Sidebar ----------

- (NSTabViewItem *)buildSidebarTab {
    NSViewController *vc = [[NSViewController alloc] init];
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kSettingsWidth, 430.0)];
    vc.view = root;
    vc.preferredContentSize = NSMakeSize(kSettingsWidth, 430.0);

    NSTextField *hdr = settings_make_label(@"Show these items in the sidebar:", NSTextAlignmentLeft, [NSFont systemFontOfSize:13.0], [NSColor labelColor]);

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.borderType = NSBezelBorder;
    scroll.drawsBackground = YES;
    scroll.backgroundColor = [NSColor controlBackgroundColor];

    CpFlippedView *doc = [[CpFlippedView alloc] initWithFrame:NSMakeRect(0, 0, kSettingsWidth - 44.0, 360.0)];
    doc.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 6.0;
    stack.edgeInsets = NSEdgeInsetsMake(10.0, 12.0, 10.0, 12.0);
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    self.sidebarStack = stack;

    [doc addSubview:stack];
    scroll.documentView = doc;

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:doc.topAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:doc.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:doc.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:doc.bottomAnchor],
        [doc.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
    ]];

    [root addSubview:hdr];
    [root addSubview:scroll];

    [NSLayoutConstraint activateConstraints:@[
        [hdr.topAnchor constraintEqualToAnchor:root.topAnchor constant:18.0],
        [hdr.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [scroll.topAnchor constraintEqualToAnchor:hdr.bottomAnchor constant:10.0],
        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [scroll.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-18.0],
    ]];

    NSTabViewItem *item = [NSTabViewItem tabViewItemWithViewController:vc];
    item.identifier = @"sidebar";
    item.label = @"Sidebar";
    item.image = settings_symbol_icon(@"sidebar.left", 18.0);
    return item;
}

- (void)rebuildSidebarCheckboxes:(NSDictionary *)dict {
    for (NSView *sub in [self.sidebarStack.arrangedSubviews copy]) {
        [self.sidebarStack removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }
    NSArray<NSString *> *hidden = [dict[@"hidden_sidebar_items"] isKindOfClass:[NSArray class]] ? dict[@"hidden_sidebar_items"] : @[];
    NSSet<NSString *> *hiddenSet = [NSSet setWithArray:hidden];
    NSArray<NSDictionary *> *favorites = [dict[@"favorites"] isKindOfClass:[NSArray class]] ? dict[@"favorites"] : @[];

    void (^addHeading)(NSString *) = ^(NSString *title) {
        NSTextField *h = settings_make_label(title, NSTextAlignmentLeft, [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold], [NSColor secondaryLabelColor]);
        [self.sidebarStack addArrangedSubview:h];
    };
    void (^addItem)(NSString *, NSString *, NSString *) = ^(NSString *key, NSString *label, NSString *sym) {
        NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        NSButton *chk = [NSButton checkboxWithTitle:@"" target:self action:@selector(onSidebarItemToggle:)];
        chk.identifier = key;
        chk.state = [hiddenSet containsObject:key] ? NSControlStateValueOff : NSControlStateValueOn;
        chk.translatesAutoresizingMaskIntoConstraints = NO;

        NSImageView *iv = [[NSImageView alloc] initWithFrame:NSZeroRect];
        iv.image = settings_symbol_icon(sym, 13.5);
        iv.contentTintColor = [NSColor controlAccentColor];
        iv.translatesAutoresizingMaskIntoConstraints = NO;

        NSTextField *lbl = settings_make_label(label, NSTextAlignmentLeft, [NSFont systemFontOfSize:13.0], [NSColor labelColor]);

        [row addSubview:chk];
        [row addSubview:iv];
        [row addSubview:lbl];
        [NSLayoutConstraint activateConstraints:@[
            [row.heightAnchor constraintEqualToConstant:22.0],
            [chk.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:4.0],
            [chk.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [iv.leadingAnchor constraintEqualToAnchor:chk.trailingAnchor constant:6.0],
            [iv.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [iv.widthAnchor constraintEqualToConstant:16.0],
            [iv.heightAnchor constraintEqualToConstant:16.0],
            [lbl.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:6.0],
            [lbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [lbl.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
        ]];
        [self.sidebarStack addArrangedSubview:row];
    };

    addHeading(@"Favorites");
    addItem(@"recents", @"Recents", @"clock");
    addItem(@"shared", @"Shared", @"person.2");
    for (NSDictionary *fav in favorites) {
        NSString *path = [fav[@"path"] isKindOfClass:[NSString class]] ? fav[@"path"] : @"";
        NSString *name = [fav[@"name"] isKindOfClass:[NSString class]] ? fav[@"name"] : path.lastPathComponent;
        NSString *sym = @"folder";
        if ([name isEqualToString:@"Applications"]) sym = @"app.badge";
        else if ([name isEqualToString:@"Desktop"]) sym = @"menubar.dock.rectangle";
        else if ([name isEqualToString:@"Documents"]) sym = @"doc.text";
        else if ([name isEqualToString:@"Downloads"]) sym = @"arrow.down.circle";
        if (path.length > 0) {
            addItem([NSString stringWithFormat:@"fav:%@", path], name, sym);
        }
    }

    [self.sidebarStack setCustomSpacing:12.0 afterView:self.sidebarStack.arrangedSubviews.lastObject];
    addHeading(@"Locations");
    addItem(@"icloud", @"iCloud Drive", @"icloud");
    addItem(@"home", @"Home", @"house");
    addItem(@"disk", @"Macintosh HD", @"internaldrive");
    addItem(@"airdrop", @"AirDrop", @"dot.radiowaves.left.and.right");
    addItem(@"network", @"Network", @"network");
    addItem(@"trash", @"Trash", @"trash");

    [self.sidebarStack setCustomSpacing:12.0 afterView:self.sidebarStack.arrangedSubviews.lastObject];
    addHeading(@"Tools");
    addItem(@"clean", @"Free Up Space", @"gauge.with.dots.needle.67percent");
    addItem(@"packages", @"Installed", @"shippingbox");
    addItem(@"agents", @"AI Agents", @"cpu");
    [self.sidebarStack.superview scrollPoint:NSZeroPoint];
}

// ---------- Tab 3: Apps ----------

- (NSTabViewItem *)buildAppsTab {
    NSViewController *vc = [[NSViewController alloc] init];
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kSettingsWidth, 444.0)];
    vc.view = root;
    vc.preferredContentSize = NSMakeSize(kSettingsWidth, 444.0);

    self.terminalPop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.terminalPop.target = self;
    self.terminalPop.action = @selector(onTerminalChanged:);
    [self.terminalPop.widthAnchor constraintEqualToConstant:230.0].active = YES;

    self.editorPop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.editorPop.target = self;
    self.editorPop.action = @selector(onEditorChanged:);
    [self.editorPop.widthAnchor constraintEqualToConstant:230.0].active = YES;

    NSView *rTerm = settings_make_form_row(@"Terminal:", self.terminalPop, kLabelW);
    NSView *rEd = settings_make_form_row(@"Editor:", self.editorPop, kLabelW);
    NSBox *sep = settings_make_separator();
    NSTextField *owHdr = settings_make_label(@"Open with (CrimsonPath only):", NSTextAlignmentLeft, [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium], [NSColor labelColor]);

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.borderType = NSBezelBorder;

    NSTableView *tv = [[NSTableView alloc] initWithFrame:NSZeroRect];
    tv.identifier = @"open_with_table";
    tv.usesAlternatingRowBackgroundColors = YES;
    tv.rowHeight = 28.0;
    tv.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    tv.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    tv.dataSource = self;
    tv.delegate = self;

    NSTableColumn *cType = [[NSTableColumn alloc] initWithIdentifier:@"ow_type"];
    cType.title = @"File Type";
    cType.width = 234.0;
    NSTableColumn *cApp = [[NSTableColumn alloc] initWithIdentifier:@"ow_app"];
    cApp.title = @"Open With";
    cApp.width = 238.0;
    cApp.resizingMask = NSTableColumnAutoresizingMask;
    [tv addTableColumn:cType];
    [tv addTableColumn:cApp];
    scroll.documentView = tv;
    self.openWithTable = tv;

    self.customExtField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    self.customExtField.placeholderString = @".ext (e.g. .csv)";
    self.customExtField.font = [NSFont systemFontOfSize:12.5];
    self.customExtField.translatesAutoresizingMaskIntoConstraints = NO;
    [self.customExtField.widthAnchor constraintEqualToConstant:130.0].active = YES;

    NSButton *addExtBtn = [NSButton buttonWithTitle:@"Add Type" target:self action:@selector(onAddCustomExt:)];
    addExtBtn.translatesAutoresizingMaskIntoConstraints = NO;

    NSButton *resetOwBtn = [NSButton buttonWithTitle:@"Reset" target:self action:@selector(onResetOpenWith:)];
    resetOwBtn.translatesAutoresizingMaskIntoConstraints = NO;

    [root addSubview:rTerm];
    [root addSubview:rEd];
    [root addSubview:sep];
    [root addSubview:owHdr];
    [root addSubview:scroll];
    [root addSubview:self.customExtField];
    [root addSubview:addExtBtn];
    [root addSubview:resetOwBtn];

    [NSLayoutConstraint activateConstraints:@[
        [rTerm.topAnchor constraintEqualToAnchor:root.topAnchor constant:18.0],
        [rTerm.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [rTerm.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [rEd.topAnchor constraintEqualToAnchor:rTerm.bottomAnchor constant:10.0],
        [rEd.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [rEd.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [sep.topAnchor constraintEqualToAnchor:rEd.bottomAnchor constant:14.0],
        [sep.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [sep.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [owHdr.topAnchor constraintEqualToAnchor:sep.bottomAnchor constant:12.0],
        [owHdr.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [scroll.topAnchor constraintEqualToAnchor:owHdr.bottomAnchor constant:8.0],
        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [scroll.bottomAnchor constraintEqualToAnchor:resetOwBtn.topAnchor constant:-10.0],
        [self.customExtField.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [self.customExtField.centerYAnchor constraintEqualToAnchor:resetOwBtn.centerYAnchor],
        [addExtBtn.leadingAnchor constraintEqualToAnchor:self.customExtField.trailingAnchor constant:8.0],
        [addExtBtn.centerYAnchor constraintEqualToAnchor:resetOwBtn.centerYAnchor],
        [resetOwBtn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [resetOwBtn.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-14.0],
    ]];

    NSTabViewItem *item = [NSTabViewItem tabViewItemWithViewController:vc];
    item.identifier = @"apps";
    item.label = @"Apps";
    item.image = settings_symbol_icon(@"square.grid.2x2", 18.0);
    return item;
}

- (void)populateTerminalPopup:(NSDictionary *)dict {
    [self.terminalPop removeAllItems];
    NSArray<NSString *> *installed = [dict[@"installed_terminals"] isKindOfClass:[NSArray class]] ? dict[@"installed_terminals"] : @[];
    NSString *current = [dict[@"terminal_app"] isKindOfClass:[NSString class]] ? dict[@"terminal_app"] : @"Terminal";
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    for (NSString *t in installed) {
        if (t.length > 0 && ![items containsObject:t]) [items addObject:t];
    }
    if (items.count == 0) [items addObject:@"Terminal"];

    BOOL matched = NO;
    for (NSString *app in items) {
        NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:settings_app_display_name(app) action:nil keyEquivalent:@""];
        mi.representedObject = app;
        mi.image = settings_small_app_icon(app);
        [self.terminalPop.menu addItem:mi];
        if ([app isEqualToString:current]) {
            [self.terminalPop selectItem:mi];
            matched = YES;
        }
    }
    if (!matched && current.length > 0) {
        NSMenuItem *custom = [[NSMenuItem alloc] initWithTitle:settings_app_display_name(current) action:nil keyEquivalent:@""];
        custom.representedObject = current;
        custom.image = settings_small_app_icon(current);
        [self.terminalPop.menu addItem:custom];
        [self.terminalPop selectItem:custom];
    }
    [self.terminalPop.menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *other = [[NSMenuItem alloc] initWithTitle:@"Other…" action:nil keyEquivalent:@""];
    other.representedObject = @"__other__";
    [self.terminalPop.menu addItem:other];
}

- (void)populateEditorPopup:(NSDictionary *)dict {
    [self.editorPop removeAllItems];
    NSArray<NSString *> *installed = [dict[@"installed_editors"] isKindOfClass:[NSArray class]] ? dict[@"installed_editors"] : @[];
    NSString *current = [dict[@"editor_app"] isKindOfClass:[NSString class]] ? dict[@"editor_app"] : @"";
    BOOL currentIsBuiltin = [current isEqualToString:@"builtin"] || (current.length == 0 && installed.count == 0);

    NSMenuItem *bi = [[NSMenuItem alloc] initWithTitle:@"Built-in Editor" action:nil keyEquivalent:@""];
    bi.representedObject = @"builtin";
    bi.image = settings_symbol_icon(@"doc.text", 14.0);
    [self.editorPop.menu addItem:bi];

    BOOL matched = NO;
    if (currentIsBuiltin) {
        [self.editorPop selectItem:bi];
        matched = YES;
    }

    if (installed.count > 0) {
        [self.editorPop.menu addItem:[NSMenuItem separatorItem]];
        for (NSString *app in installed) {
            NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:settings_app_display_name(app) action:nil keyEquivalent:@""];
            mi.representedObject = app;
            mi.image = settings_small_app_icon(app);
            [self.editorPop.menu addItem:mi];
            if (!matched && ([app isEqualToString:current] || (current.length == 0 && app == installed.firstObject))) {
                [self.editorPop selectItem:mi];
                matched = YES;
            }
        }
    }
    if (!matched && current.length > 0 && ![current isEqualToString:@"builtin"]) {
        NSMenuItem *custom = [[NSMenuItem alloc] initWithTitle:settings_app_display_name(current) action:nil keyEquivalent:@""];
        custom.representedObject = current;
        custom.image = settings_small_app_icon(current);
        [self.editorPop.menu addItem:custom];
        [self.editorPop selectItem:custom];
    }
    [self.editorPop.menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *other = [[NSMenuItem alloc] initWithTitle:@"Other…" action:nil keyEquivalent:@""];
    other.representedObject = @"__other__";
    [self.editorPop.menu addItem:other];
}

// ---------- Tab 4: Downloads ----------

- (NSTabViewItem *)buildDownloadsTab {
    NSViewController *vc = [[NSViewController alloc] init];
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kSettingsWidth, 424.0)];
    vc.view = root;
    vc.preferredContentSize = NSMakeSize(kSettingsWidth, 424.0);

    self.downloadsPathLabel = settings_make_label(@"~/Downloads", NSTextAlignmentLeft, [NSFont systemFontOfSize:13.0], [NSColor labelColor]);
    self.downloadsPathLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.downloadsPathLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSButton *chooseBtn = [NSButton buttonWithTitle:@"Choose…" target:self action:@selector(onChooseDownloadsFolder:)];
    chooseBtn.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *dlCtrl = [NSStackView stackViewWithViews:@[ self.downloadsPathLabel, chooseBtn ]];
    dlCtrl.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    dlCtrl.alignment = NSLayoutAttributeCenterY;
    dlCtrl.spacing = 10.0;
    dlCtrl.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *rDl = settings_make_form_row(@"Downloads folder:", dlCtrl, kLabelW);
    NSBox *sep = settings_make_separator();
    NSTextField *tidyHdr = settings_make_label(@"Tidy Downloads rules:", NSTextAlignmentLeft, [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium], [NSColor labelColor]);

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.borderType = NSBezelBorder;

    NSTableView *tv = [[NSTableView alloc] initWithFrame:NSZeroRect];
    tv.identifier = @"tidy_table";
    tv.usesAlternatingRowBackgroundColors = YES;
    tv.rowHeight = 28.0;
    tv.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    tv.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    tv.dataSource = self;
    tv.delegate = self;

    NSTableColumn *cType = [[NSTableColumn alloc] initWithIdentifier:@"tidy_type"];
    cType.title = @"File Type";
    cType.width = 196.0;
    NSTableColumn *cDest = [[NSTableColumn alloc] initWithIdentifier:@"tidy_dest"];
    cDest.title = @"Destination";
    cDest.width = 276.0;
    cDest.resizingMask = NSTableColumnAutoresizingMask;
    [tv addTableColumn:cType];
    [tv addTableColumn:cDest];
    scroll.documentView = tv;
    self.tidyTable = tv;

    NSButton *splitBtn = [NSButton buttonWithTitle:@"Split Documents" target:self action:@selector(onTidySplitPreset:)];
    splitBtn.translatesAutoresizingMaskIntoConstraints = NO;
    NSButton *resetBtn = [NSButton buttonWithTitle:@"Reset Rules" target:self action:@selector(onTidyResetRules:)];
    resetBtn.translatesAutoresizingMaskIntoConstraints = NO;

    [root addSubview:rDl];
    [root addSubview:sep];
    [root addSubview:tidyHdr];
    [root addSubview:scroll];
    [root addSubview:splitBtn];
    [root addSubview:resetBtn];

    [NSLayoutConstraint activateConstraints:@[
        [rDl.topAnchor constraintEqualToAnchor:root.topAnchor constant:18.0],
        [rDl.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [rDl.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [dlCtrl.trailingAnchor constraintEqualToAnchor:rDl.trailingAnchor],
        [sep.topAnchor constraintEqualToAnchor:rDl.bottomAnchor constant:14.0],
        [sep.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [sep.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [tidyHdr.topAnchor constraintEqualToAnchor:sep.bottomAnchor constant:12.0],
        [tidyHdr.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [scroll.topAnchor constraintEqualToAnchor:tidyHdr.bottomAnchor constant:8.0],
        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [scroll.bottomAnchor constraintEqualToAnchor:resetBtn.topAnchor constant:-10.0],
        [splitBtn.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [splitBtn.centerYAnchor constraintEqualToAnchor:resetBtn.centerYAnchor],
        [resetBtn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [resetBtn.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-14.0],
    ]];

    NSTabViewItem *item = [NSTabViewItem tabViewItemWithViewController:vc];
    item.identifier = @"downloads";
    item.label = @"Downloads";
    item.image = settings_symbol_icon(@"arrow.down.circle", 18.0);
    return item;
}

// ---------- Tab 5: Advanced ----------

- (NSTabViewItem *)buildAdvancedTab {
    NSViewController *vc = [[NSViewController alloc] init];
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, kSettingsWidth, 280.0)];
    vc.view = root;
    vc.preferredContentSize = NSMakeSize(kSettingsWidth, 280.0);

    self.textScaleSlider = [NSSlider sliderWithValue:1.0 minValue:0.85 maxValue:1.35 target:self action:@selector(onTextScaleChanged:)];
    self.textScaleSlider.numberOfTickMarks = 11;
    self.textScaleSlider.allowsTickMarkValuesOnly = NO;
    self.textScaleSlider.continuous = YES;
    self.textScaleSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [self.textScaleSlider.widthAnchor constraintEqualToConstant:190.0].active = YES;

    self.textScaleLabel = settings_make_label(@"100%", NSTextAlignmentLeft, [NSFont monospacedDigitSystemFontOfSize:12.5 weight:NSFontWeightRegular], [NSColor secondaryLabelColor]);
    [self.textScaleLabel.widthAnchor constraintEqualToConstant:42.0].active = YES;

    self.textScaleResetBtn = [NSButton buttonWithTitle:@"Reset" target:self action:@selector(onResetTextScale:)];
    self.textScaleResetBtn.controlSize = NSControlSizeSmall;
    self.textScaleResetBtn.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *scaleCtrl = [NSStackView stackViewWithViews:@[ self.textScaleSlider, self.textScaleLabel, self.textScaleResetBtn ]];
    scaleCtrl.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    scaleCtrl.alignment = NSLayoutAttributeCenterY;
    scaleCtrl.spacing = 8.0;
    scaleCtrl.translatesAutoresizingMaskIntoConstraints = NO;

    self.iconScaleSeg = [NSSegmentedControl segmentedControlWithLabels:@[ @"Small", @"Medium", @"Large" ]
                                                          trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                target:self
                                                                action:@selector(onIconScaleChanged:)];
    self.iconScaleSeg.segmentStyle = NSSegmentStyleRounded;
    [self.iconScaleSeg setWidth:74.0 forSegment:0];
    [self.iconScaleSeg setWidth:74.0 forSegment:1];
    [self.iconScaleSeg setWidth:74.0 forSegment:2];

    self.showExtChk = settings_make_checkbox(@"Show all filename extensions", self, @selector(onBoolCheckbox:));
    self.showExtChk.identifier = @"show_extensions";
    self.confirmTrashChk = settings_make_checkbox(@"Warn before emptying Trash", self, @selector(onBoolCheckbox:));
    self.confirmTrashChk.identifier = @"confirm_empty_trash";

    NSStackView *filesStack = [NSStackView stackViewWithViews:@[ self.showExtChk, self.confirmTrashChk ]];
    filesStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    filesStack.alignment = NSLayoutAttributeLeading;
    filesStack.spacing = 8.0;
    filesStack.translatesAutoresizingMaskIntoConstraints = NO;

    NSButton *clearCacheBtn = [NSButton buttonWithTitle:@"Clear Thumbnail & Icon Caches" target:self action:@selector(onClearCaches:)];
    clearCacheBtn.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *rText = settings_make_form_row(@"Text size:", scaleCtrl, kLabelW);
    NSView *rIcon = settings_make_form_row(@"Icon size:", self.iconScaleSeg, kLabelW);
    NSBox *sep1 = settings_make_separator();

    NSView *rFiles = [[NSView alloc] initWithFrame:NSZeroRect];
    rFiles.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *filesLbl = settings_make_label(@"Files:", NSTextAlignmentRight, [NSFont systemFontOfSize:13.0], [NSColor labelColor]);
    [rFiles addSubview:filesLbl];
    [rFiles addSubview:filesStack];
    [NSLayoutConstraint activateConstraints:@[
        [filesLbl.leadingAnchor constraintEqualToAnchor:rFiles.leadingAnchor],
        [filesLbl.widthAnchor constraintEqualToConstant:kLabelW],
        [filesLbl.topAnchor constraintEqualToAnchor:filesStack.topAnchor constant:1.0],
        [filesStack.leadingAnchor constraintEqualToAnchor:filesLbl.trailingAnchor constant:10.0],
        [filesStack.trailingAnchor constraintLessThanOrEqualToAnchor:rFiles.trailingAnchor],
        [filesStack.topAnchor constraintEqualToAnchor:rFiles.topAnchor],
        [filesStack.bottomAnchor constraintEqualToAnchor:rFiles.bottomAnchor],
    ]];

    NSBox *sep2 = settings_make_separator();
    NSView *rCache = settings_make_form_row(@"Caches:", clearCacheBtn, kLabelW);

    NSStackView *mainStack = [NSStackView stackViewWithViews:@[ rText, rIcon, sep1, rFiles, sep2, rCache ]];
    mainStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    mainStack.alignment = NSLayoutAttributeLeading;
    mainStack.spacing = 12.0;
    mainStack.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:mainStack];

    NSTextField *verLbl = settings_make_version_footer();
    [root addSubview:verLbl];

    [NSLayoutConstraint activateConstraints:@[
        [mainStack.topAnchor constraintEqualToAnchor:root.topAnchor constant:20.0],
        [mainStack.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.0],
        [mainStack.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [rText.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [rIcon.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [sep1.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [rFiles.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [sep2.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [rCache.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor],
        [verLbl.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.0],
        [verLbl.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-12.0],
        [verLbl.topAnchor constraintGreaterThanOrEqualToAnchor:mainStack.bottomAnchor constant:8.0],
    ]];

    NSTabViewItem *item = [NSTabViewItem tabViewItemWithViewController:vc];
    item.identifier = @"advanced";
    item.label = @"Advanced";
    item.image = settings_symbol_icon(@"slider.horizontal.3", 18.0);
    return item;
}

// ---------- State Sync ----------

- (void)applyStateDict:(NSDictionary *)dict {
    if (dict == nil) return;
    self.syncing = YES;
    self.state = dict;

    int32_t appMode = [dict[@"appearance_mode"] intValue]; // 0=System, 1=Light, 2=Dark
    NSAppearance *ap = settings_appearance_for_mode(appMode);
    if (ap == nil) {
        if (self.window.appearance != nil) self.window.appearance = nil;
    } else if (![self.window.appearance.name isEqualToString:ap.name]) {
        self.window.appearance = ap;
    }

    // General
    if (appMode >= 0 && appMode <= 2) self.appearanceSeg.selectedSegment = appMode;
    self.reopenLastChk.state = [dict[@"start_in_last_folder"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    NSInteger dv = [dict[@"default_view"] integerValue];
    if (dv >= 0 && dv < self.defaultViewPop.numberOfItems) [self.defaultViewPop selectItemAtIndex:dv];
    NSInteger ds = [dict[@"default_sort_key"] integerValue];
    if (ds >= 0 && ds < self.defaultSortPop.numberOfItems) [self.defaultSortPop selectItemAtIndex:ds];
    self.showHiddenChk.state = [dict[@"show_hidden"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    self.showSidebarChk.state = [dict[@"sidebar_hidden"] boolValue] ? NSControlStateValueOff : NSControlStateValueOn;
    self.showPathBarChk.state = [dict[@"show_path_bar"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    self.showStatusBarChk.state = [dict[@"show_status_bar"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;

    // Tags
    NSInteger prevSel = self.tagsTable.selectedRow;
    self.tagsRows = [dict[@"tags"] isKindOfClass:[NSArray class]] ? dict[@"tags"] : @[];
    [self.tagsTable reloadData];
    if (prevSel >= 0 && prevSel < (NSInteger)self.tagsRows.count) {
        [self.tagsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)prevSel] byExtendingSelection:NO];
    }
    self.tagRemoveBtn.enabled = (self.tagsTable.selectedRow >= 0 && self.tagsTable.selectedRow < (NSInteger)self.tagsRows.count);
    self.tintFoldersChk.state = [dict[@"tint_folders_by_tag"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    [self rebuildFavoriteTagsStrip];

    // Sidebar
    [self rebuildSidebarCheckboxes:dict];

    // Apps
    [self populateTerminalPopup:dict];
    [self populateEditorPopup:dict];
    self.openWithRows = [dict[@"open_with_rows"] isKindOfClass:[NSArray class]] ? dict[@"open_with_rows"] : @[];
    [self.openWithTable reloadData];

    // Downloads
    NSString *dlDisp = [dict[@"downloads_display"] isKindOfClass:[NSString class]] ? dict[@"downloads_display"] : @"~/Downloads";
    self.downloadsPathLabel.stringValue = dlDisp;
    self.tidyRows = [dict[@"tidy_rows"] isKindOfClass:[NSArray class]] ? dict[@"tidy_rows"] : @[];
    [self.tidyTable reloadData];

    // Advanced
    double ts = [dict[@"text_scale"] doubleValue];
    if (ts < 0.85 || ts > 1.35) ts = 1.0;
    self.textScaleSlider.doubleValue = ts;
    int pct = (int)llround(ts * 100.0);
    self.textScaleLabel.stringValue = [NSString stringWithFormat:@"%d%%", pct];
    self.textScaleResetBtn.hidden = (pct == 100);

    NSInteger isc = [dict[@"icon_scale"] integerValue];
    if (isc >= 0 && isc <= 2) self.iconScaleSeg.selectedSegment = isc;
    self.showExtChk.state = [dict[@"show_extensions"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    self.confirmTrashChk.state = [dict[@"confirm_empty_trash"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;

    self.syncing = NO;
}

// ---------- NSTableViewDataSource / Delegate ----------

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    if (tableView == self.tagsTable) return (NSInteger)self.tagsRows.count;
    if (tableView == self.openWithTable) return (NSInteger)self.openWithRows.count;
    if (tableView == self.tidyTable) return (NSInteger)self.tidyRows.count;
    return 0;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    if (notification.object == self.tagsTable) {
        NSInteger row = self.tagsTable.selectedRow;
        self.tagRemoveBtn.enabled = (row >= 0 && row < (NSInteger)self.tagsRows.count);
    }
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    if (tableView == self.tagsTable && row >= 0 && row < (NSInteger)self.tagsRows.count) {
        NSDictionary *tr = self.tagsRows[row];
        NSString *name = tr[@"name"] ?: @"";
        int32_t colorIdx = [tr[@"color"] intValue];
        BOOL visible = [tr[@"visible"] boolValue];
        BOOL favorite = [tr[@"favorite"] boolValue];

        NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        if ([tableColumn.identifier isEqualToString:@"tag_vis"]) {
            NSButton *chk = [NSButton checkboxWithTitle:@"" target:self action:@selector(onTagCheckbox:)];
            chk.identifier = name;
            chk.state = visible ? NSControlStateValueOn : NSControlStateValueOff;
            chk.toolTip = @"Show in Sidebar";
            chk.translatesAutoresizingMaskIntoConstraints = NO;
            [cell addSubview:chk];
            [NSLayoutConstraint activateConstraints:@[
                [chk.centerXAnchor constraintEqualToAnchor:cell.centerXAnchor],
                [chk.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            ]];
            return cell;
        }
        if ([tableColumn.identifier isEqualToString:@"tag_name"]) {
            NSImageView *dot = [[NSImageView alloc] initWithFrame:NSZeroRect];
            dot.image = settings_tag_dot_image_for_color(colorIdx);
            dot.translatesAutoresizingMaskIntoConstraints = NO;
            NSTextField *lbl = settings_make_label(name, NSTextAlignmentLeft, [NSFont systemFontOfSize:13.0], [NSColor labelColor]);
            lbl.lineBreakMode = NSLineBreakByTruncatingTail;
            [cell addSubview:dot];
            [cell addSubview:lbl];
            [NSLayoutConstraint activateConstraints:@[
                [dot.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4.0],
                [dot.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                [dot.widthAnchor constraintEqualToConstant:12.0],
                [dot.heightAnchor constraintEqualToConstant:12.0],
                [lbl.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:8.0],
                [lbl.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4.0],
                [lbl.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            ]];
            return cell;
        }
        if ([tableColumn.identifier isEqualToString:@"tag_color"]) {
            NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
            pop.controlSize = NSControlSizeSmall;
            pop.font = [NSFont systemFontOfSize:11.5];
            pop.target = self;
            pop.action = @selector(onTagColorChanged:);
            pop.translatesAutoresizingMaskIntoConstraints = NO;
            settings_populate_tag_color_popup(pop, colorIdx, name);
            [cell addSubview:pop];
            [NSLayoutConstraint activateConstraints:@[
                [pop.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2.0],
                [pop.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2.0],
                [pop.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            ]];
            return cell;
        }
        NSButton *favBtn = [NSButton buttonWithImage:settings_symbol_icon(favorite ? @"star.fill" : @"star", 13.0)
                                              target:self
                                              action:@selector(onTagFavoriteToggle:)];
        favBtn.bordered = NO;
        favBtn.identifier = name;
        favBtn.tag = favorite ? 1 : 0;
        favBtn.contentTintColor = favorite ? [NSColor systemYellowColor] : [NSColor tertiaryLabelColor];
        favBtn.toolTip = favorite ? @"Remove from Favorite Tags (quick menu)" : @"Add to Favorite Tags (quick menu)";
        favBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:favBtn];
        [NSLayoutConstraint activateConstraints:@[
            [favBtn.centerXAnchor constraintEqualToAnchor:cell.centerXAnchor],
            [favBtn.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
        return cell;
    }

    if (tableView == self.openWithTable && row >= 0 && row < (NSInteger)self.openWithRows.count) {
        NSDictionary *orow = self.openWithRows[row];
        NSString *ftKey = orow[@"key"] ?: @"";
        NSString *label = orow[@"label"] ?: ftKey;
        NSString *target = orow[@"target"] ?: @"";
        BOOL allowBuiltin = [orow[@"allow_builtin"] boolValue];
        BOOL removable = [orow[@"removable"] boolValue];

        NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        if ([tableColumn.identifier isEqualToString:@"ow_type"]) {
            NSTextField *lbl = settings_make_label(label, NSTextAlignmentLeft, [NSFont systemFontOfSize:12.5], [NSColor labelColor]);
            lbl.lineBreakMode = NSLineBreakByTruncatingTail;
            [cell addSubview:lbl];
            if (removable) {
                NSButton *rm = [NSButton buttonWithTitle:@"−" target:self action:@selector(onRemoveOpenWithRow:)];
                rm.identifier = ftKey;
                rm.bezelStyle = NSBezelStyleInline;
                rm.controlSize = NSControlSizeSmall;
                rm.translatesAutoresizingMaskIntoConstraints = NO;
                [cell addSubview:rm];
                [NSLayoutConstraint activateConstraints:@[
                    [lbl.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:6.0],
                    [lbl.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                    [rm.leadingAnchor constraintGreaterThanOrEqualToAnchor:lbl.trailingAnchor constant:4.0],
                    [rm.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4.0],
                    [rm.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                ]];
            } else {
                [NSLayoutConstraint activateConstraints:@[
                    [lbl.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:6.0],
                    [lbl.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-6.0],
                    [lbl.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                ]];
            }
            return cell;
        }

        NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        pop.controlSize = NSControlSizeSmall;
        pop.font = [NSFont systemFontOfSize:12.0];
        pop.target = self;
        pop.action = @selector(onOpenWithPopupChanged:);
        pop.translatesAutoresizingMaskIntoConstraints = NO;

        NSMenuItem *sysItem = [[NSMenuItem alloc] initWithTitle:@"System Default" action:nil keyEquivalent:@""];
        sysItem.representedObject = @{ @"key": ftKey, @"target": @"system" };
        [pop.menu addItem:sysItem];

        NSMenuItem *selectedItem = sysItem;
        if (allowBuiltin) {
            NSMenuItem *bi = [[NSMenuItem alloc] initWithTitle:@"Built-in Editor" action:nil keyEquivalent:@""];
            bi.representedObject = @{ @"key": ftKey, @"target": @"builtin" };
            bi.image = settings_symbol_icon(@"doc.text", 13.0);
            [pop.menu addItem:bi];
            if ([target isEqualToString:@"builtin"]) selectedItem = bi;
        }

        NSArray<NSString *> *cands = [orow[@"candidates"] isKindOfClass:[NSArray class]] ? orow[@"candidates"] : @[];
        if (cands.count > 0) {
            [pop.menu addItem:[NSMenuItem separatorItem]];
            for (NSString *cand in cands) {
                NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:settings_app_display_name(cand) action:nil keyEquivalent:@""];
                mi.representedObject = @{ @"key": ftKey, @"target": cand };
                mi.image = settings_small_app_icon(cand);
                [pop.menu addItem:mi];
                if ([target isEqualToString:cand]) selectedItem = mi;
            }
        }
        if (target.length > 0 && ![target isEqualToString:@"system"] && ![target isEqualToString:@"builtin"] && ![cands containsObject:target]) {
            NSMenuItem *custom = [[NSMenuItem alloc] initWithTitle:settings_app_display_name(target) action:nil keyEquivalent:@""];
            custom.representedObject = @{ @"key": ftKey, @"target": target };
            custom.image = settings_small_app_icon(target);
            [pop.menu addItem:custom];
            selectedItem = custom;
        }
        [pop.menu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *other = [[NSMenuItem alloc] initWithTitle:@"Other…" action:nil keyEquivalent:@""];
        other.representedObject = @{ @"key": ftKey, @"target": @"__other__" };
        [pop.menu addItem:other];
        [pop selectItem:selectedItem];

        [cell addSubview:pop];
        [NSLayoutConstraint activateConstraints:@[
            [pop.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4.0],
            [pop.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4.0],
            [pop.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
        return cell;
    }

    if (tableView == self.tidyTable && row >= 0 && row < (NSInteger)self.tidyRows.count) {
        NSDictionary *trow = self.tidyRows[row];
        NSString *catKey = trow[@"cat"] ?: @"";
        NSString *label = trow[@"label"] ?: catKey;
        NSString *kind = trow[@"kind"] ?: @"default";
        NSString *target = trow[@"target"] ?: @"";
        NSString *defSub = trow[@"default_sub"] ?: @"";
        NSString *ownSub = trow[@"own_sub"] ?: @"";

        NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        if ([tableColumn.identifier isEqualToString:@"tidy_type"]) {
            NSTextField *lbl = settings_make_label(label, NSTextAlignmentLeft, [NSFont systemFontOfSize:12.5], [NSColor labelColor]);
            [cell addSubview:lbl];
            [NSLayoutConstraint activateConstraints:@[
                [lbl.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:6.0],
                [lbl.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-6.0],
                [lbl.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            ]];
            return cell;
        }

        NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        pop.controlSize = NSControlSizeSmall;
        pop.font = [NSFont systemFontOfSize:12.0];
        pop.target = self;
        pop.action = @selector(onTidyPopupChanged:);
        pop.translatesAutoresizingMaskIntoConstraints = NO;

        NSMenuItem *defItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Default (%@)", defSub] action:nil keyEquivalent:@""];
        defItem.representedObject = @{ @"cat": catKey, @"kind": @"default", @"target": @"" };
        [pop.menu addItem:defItem];
        NSMenuItem *sel = defItem;

        if (ownSub.length > 0 && ![ownSub isEqualToString:defSub]) {
            NSMenuItem *ownItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Subfolder (%@)", ownSub] action:nil keyEquivalent:@""];
            ownItem.representedObject = @{ @"cat": catKey, @"kind": @"subfolder", @"target": ownSub };
            [pop.menu addItem:ownItem];
            if ([kind isEqualToString:@"subfolder"] && ([target isEqualToString:ownSub] || target.length == 0)) sel = ownItem;
        }
        if ([kind isEqualToString:@"subfolder"] && target.length > 0 && ![target isEqualToString:ownSub]) {
            NSMenuItem *cSub = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Subfolder (%@)", target] action:nil keyEquivalent:@""];
            cSub.representedObject = @{ @"cat": catKey, @"kind": @"subfolder", @"target": target };
            [pop.menu addItem:cSub];
            sel = cSub;
        }
        if ([kind isEqualToString:@"folder"] && target.length > 0) {
            NSMenuItem *cDir = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Folder (%@)", target.lastPathComponent] action:nil keyEquivalent:@""];
            cDir.representedObject = @{ @"cat": catKey, @"kind": @"folder", @"target": target };
            [pop.menu addItem:cDir];
            sel = cDir;
        }

        NSMenuItem *leaveItem = [[NSMenuItem alloc] initWithTitle:@"Leave in Downloads" action:nil keyEquivalent:@""];
        leaveItem.representedObject = @{ @"cat": catKey, @"kind": @"leave", @"target": @"" };
        [pop.menu addItem:leaveItem];
        if ([kind isEqualToString:@"leave"]) sel = leaveItem;

        [pop.menu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *chooseItem = [[NSMenuItem alloc] initWithTitle:@"Choose Folder…" action:nil keyEquivalent:@""];
        chooseItem.representedObject = @{ @"cat": catKey, @"kind": @"__choose__", @"target": @"" };
        [pop.menu addItem:chooseItem];
        [pop selectItem:sel];

        [cell addSubview:pop];
        [NSLayoutConstraint activateConstraints:@[
            [pop.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4.0],
            [pop.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4.0],
            [pop.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
        return cell;
    }

    return [[NSTableCellView alloc] initWithFrame:NSZeroRect];
}

// ---------- Actions ----------

- (void)onAppearanceChanged:(NSSegmentedControl *)sender {
    if (self.syncing) return;
    NSInteger idx = sender.selectedSegment;
    NSString *val = (idx == 1) ? @"light" : ((idx == 2) ? @"dark" : @"system");
    settings_enqueue(CP_SETTINGS_EVT_APPEARANCE, val);
}

- (void)onBoolCheckbox:(NSButton *)sender {
    if (self.syncing || sender.identifier == nil) return;
    BOOL on = (sender.state == NSControlStateValueOn);
    settings_enqueue(CP_SETTINGS_EVT_BOOL, [NSString stringWithFormat:@"%@=%d", sender.identifier, on ? 1 : 0]);
}

- (void)onDefaultViewChanged:(NSPopUpButton *)sender {
    if (self.syncing) return;
    settings_enqueue(CP_SETTINGS_EVT_DEFAULT_VIEW, [NSString stringWithFormat:@"%ld", (long)sender.indexOfSelectedItem]);
}

- (void)onDefaultSortChanged:(NSPopUpButton *)sender {
    if (self.syncing) return;
    settings_enqueue(CP_SETTINGS_EVT_DEFAULT_SORT, [NSString stringWithFormat:@"%ld", (long)sender.indexOfSelectedItem]);
}

- (void)onTagCheckbox:(NSButton *)sender {
    if (self.syncing || sender.identifier == nil) return;
    BOOL on = (sender.state == NSControlStateValueOn);
    settings_enqueue(CP_SETTINGS_EVT_TAG_VISIBLE, [NSString stringWithFormat:@"%@=%d", sender.identifier, on ? 1 : 0]);
}

- (void)onTagsShowAll:(id)sender {
    (void)sender;
    settings_enqueue(CP_SETTINGS_EVT_TAGS_SHOW_ALL, @"");
}

- (void)onToggleAddTagBar:(id)sender {
    (void)sender;
    if (self.window != nil && self.addTagNameField != nil) {
        [self.window makeFirstResponder:self.addTagNameField];
    }
}

- (void)onConfirmAddTag:(id)sender {
    (void)sender;
    NSString *nm = settings_clean_field([self.addTagNameField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]);
    if (nm.length == 0) return;
    int32_t col = (int32_t)self.addTagColorPop.selectedItem.tag;
    self.addTagNameField.stringValue = @"";
    settings_enqueue(CP_SETTINGS_EVT_TAG_ADD, [NSString stringWithFormat:@"%@\t%d", nm, col]);
}

- (void)onRemoveSelectedTag:(id)sender {
    (void)sender;
    NSInteger row = self.tagsTable.selectedRow;
    if (row < 0 || row >= (NSInteger)self.tagsRows.count) return;
    NSString *nm = settings_clean_field(self.tagsRows[row][@"name"] ?: @"");
    if (nm.length == 0) return;
    settings_enqueue(CP_SETTINGS_EVT_TAG_REMOVE, nm);
}

- (void)onTagColorChanged:(NSPopUpButton *)sender {
    if (self.syncing) return;
    NSDictionary *rep = [sender.selectedItem.representedObject isKindOfClass:[NSDictionary class]] ? sender.selectedItem.representedObject : nil;
    if (rep == nil) return;
    NSString *nm = settings_clean_field(rep[@"name"] ?: @"");
    int32_t col = [rep[@"color"] intValue];
    if (nm.length == 0) return;
    settings_enqueue(CP_SETTINGS_EVT_TAG_COLOR, [NSString stringWithFormat:@"%@\t%d", nm, col]);
}

- (void)onTagFavoriteToggle:(NSButton *)sender {
    if (self.syncing || sender.identifier.length == 0) return;
    BOOL nextFav = (sender.tag == 0);
    settings_enqueue(CP_SETTINGS_EVT_TAG_FAVORITE, [NSString stringWithFormat:@"%@=%d", sender.identifier, nextFav ? 1 : 0]);
}

- (void)onTintFoldersToggle:(NSButton *)sender {
    if (self.syncing) return;
    BOOL on = (sender.state == NSControlStateValueOn);
    settings_enqueue(CP_SETTINGS_EVT_TINT_FOLDERS, on ? @"1" : @"0");
}

- (void)onSidebarItemToggle:(NSButton *)sender {
    if (self.syncing || sender.identifier == nil) return;
    BOOL on = (sender.state == NSControlStateValueOn);
    settings_enqueue(CP_SETTINGS_EVT_SIDEBAR_ITEM, [NSString stringWithFormat:@"%@=%d", sender.identifier, on ? 1 : 0]);
}

- (void)openAppBundlePickerWithCompletion:(void (^)(NSString *appPath))completion {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.treatsFilePackagesAsDirectories = NO;
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
    panel.prompt = @"Choose";
    if (@available(macOS 11.0, *)) {
        panel.allowedContentTypes = @[ UTTypeApplicationBundle ];
    }
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse resp) {
        if (resp == NSModalResponseOK && panel.URL != nil && panel.URL.path.length > 0) {
            completion(panel.URL.path);
        } else {
            completion(nil);
        }
    }];
}

- (void)onTerminalChanged:(NSPopUpButton *)sender {
    if (self.syncing) return;
    NSString *rep = [sender.selectedItem.representedObject isKindOfClass:[NSString class]] ? sender.selectedItem.representedObject : @"";
    if ([rep isEqualToString:@"__other__"]) {
        __weak CpSettingsController *weakSelf = self;
        [self openAppBundlePickerWithCompletion:^(NSString *appPath) {
            if (appPath != nil) {
                settings_enqueue(CP_SETTINGS_EVT_TERMINAL_APP, appPath);
            } else {
                [weakSelf applyStateDict:weakSelf.state];
            }
        }];
    } else if (rep.length > 0) {
        settings_enqueue(CP_SETTINGS_EVT_TERMINAL_APP, rep);
    }
}

- (void)onEditorChanged:(NSPopUpButton *)sender {
    if (self.syncing) return;
    NSString *rep = [sender.selectedItem.representedObject isKindOfClass:[NSString class]] ? sender.selectedItem.representedObject : @"";
    if ([rep isEqualToString:@"__other__"]) {
        __weak CpSettingsController *weakSelf = self;
        [self openAppBundlePickerWithCompletion:^(NSString *appPath) {
            if (appPath != nil) {
                settings_enqueue(CP_SETTINGS_EVT_EDITOR_APP, appPath);
            } else {
                [weakSelf applyStateDict:weakSelf.state];
            }
        }];
    } else if (rep.length > 0) {
        settings_enqueue(CP_SETTINGS_EVT_EDITOR_APP, rep);
    }
}

- (void)onOpenWithPopupChanged:(NSPopUpButton *)sender {
    if (self.syncing) return;
    NSDictionary *rep = [sender.selectedItem.representedObject isKindOfClass:[NSDictionary class]] ? sender.selectedItem.representedObject : nil;
    if (rep == nil) return;
    NSString *key = rep[@"key"] ?: @"";
    NSString *tgt = rep[@"target"] ?: @"";
    if (key.length == 0) return;
    if ([tgt isEqualToString:@"__other__"]) {
        __weak CpSettingsController *weakSelf = self;
        [self openAppBundlePickerWithCompletion:^(NSString *appPath) {
            if (appPath != nil) {
                settings_enqueue(CP_SETTINGS_EVT_OPEN_WITH_RULE, [NSString stringWithFormat:@"%@\t%@", key, appPath]);
            } else {
                [weakSelf applyStateDict:weakSelf.state];
            }
        }];
    } else {
        settings_enqueue(CP_SETTINGS_EVT_OPEN_WITH_RULE, [NSString stringWithFormat:@"%@\t%@", key, tgt]);
    }
}

- (void)onAddCustomExt:(id)sender {
    (void)sender;
    NSString *raw = [self.customExtField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
    if (raw.length == 0) return;
    if (![raw hasPrefix:@"."]) raw = [@"." stringByAppendingString:raw];
    if (raw.length <= 1) return;
    self.customExtField.stringValue = @"";
    settings_enqueue(CP_SETTINGS_EVT_OPEN_WITH_RULE, [NSString stringWithFormat:@"%@\tbuiltin", raw]);
}

- (void)onRemoveOpenWithRow:(NSButton *)sender {
    if (sender.identifier.length == 0) return;
    settings_enqueue(CP_SETTINGS_EVT_OPEN_WITH_REMOVE, sender.identifier);
}

- (void)onResetOpenWith:(id)sender {
    (void)sender;
    settings_enqueue(CP_SETTINGS_EVT_OPEN_WITH_RESET, @"");
}

- (void)onChooseDownloadsFolder:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.prompt = @"Choose";
    NSString *cur = [self.state[@"downloads_dir"] isKindOfClass:[NSString class]] ? self.state[@"downloads_dir"] : @"";
    if (cur.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:cur]) {
        panel.directoryURL = [NSURL fileURLWithPath:cur];
    }
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse resp) {
        if (resp == NSModalResponseOK && panel.URL != nil && panel.URL.path.length > 0) {
            settings_enqueue(CP_SETTINGS_EVT_DOWNLOADS_DIR, panel.URL.path);
        }
    }];
}

- (void)onTidyPopupChanged:(NSPopUpButton *)sender {
    if (self.syncing) return;
    NSDictionary *rep = [sender.selectedItem.representedObject isKindOfClass:[NSDictionary class]] ? sender.selectedItem.representedObject : nil;
    if (rep == nil) return;
    NSString *cat = rep[@"cat"] ?: @"";
    NSString *kind = rep[@"kind"] ?: @"default";
    NSString *tgt = rep[@"target"] ?: @"";
    if (cat.length == 0) return;
    if ([kind isEqualToString:@"__choose__"]) {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = NO;
        panel.canChooseDirectories = YES;
        panel.canCreateDirectories = YES;
        panel.allowsMultipleSelection = NO;
        panel.prompt = @"Choose";
        NSString *cur = [self.state[@"downloads_dir"] isKindOfClass:[NSString class]] ? self.state[@"downloads_dir"] : @"";
        if (cur.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:cur]) {
            panel.directoryURL = [NSURL fileURLWithPath:cur];
        }
        __weak CpSettingsController *weakSelf = self;
        [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse resp) {
            if (resp == NSModalResponseOK && panel.URL != nil && panel.URL.path.length > 0) {
                settings_enqueue(CP_SETTINGS_EVT_TIDY_RULE, [NSString stringWithFormat:@"%@\tfolder\t%@", cat, panel.URL.path]);
            } else {
                [weakSelf applyStateDict:weakSelf.state];
            }
        }];
    } else {
        settings_enqueue(CP_SETTINGS_EVT_TIDY_RULE, [NSString stringWithFormat:@"%@\t%@\t%@", cat, kind, tgt]);
    }
}

- (void)onTidySplitPreset:(id)sender {
    (void)sender;
    settings_enqueue(CP_SETTINGS_EVT_TIDY_SPLIT, @"");
}

- (void)onTidyResetRules:(id)sender {
    (void)sender;
    settings_enqueue(CP_SETTINGS_EVT_TIDY_RESET, @"");
}

- (void)onTextScaleChanged:(NSSlider *)sender {
    if (self.syncing) return;
    double v = round(sender.doubleValue * 20.0) / 20.0;
    int pct = (int)llround(v * 100.0);
    self.textScaleLabel.stringValue = [NSString stringWithFormat:@"%d%%", pct];
    self.textScaleResetBtn.hidden = (pct == 100);
    settings_enqueue(CP_SETTINGS_EVT_TEXT_SCALE, [NSString stringWithFormat:@"%.2f", v]);
}

- (void)onResetTextScale:(id)sender {
    (void)sender;
    settings_enqueue(CP_SETTINGS_EVT_TEXT_SCALE, @"1.00");
}

- (void)onIconScaleChanged:(NSSegmentedControl *)sender {
    if (self.syncing) return;
    settings_enqueue(CP_SETTINGS_EVT_ICON_SCALE, [NSString stringWithFormat:@"%ld", (long)sender.selectedSegment]);
}

- (void)onClearCaches:(id)sender {
    (void)sender;
    settings_enqueue(CP_SETTINGS_EVT_CLEAR_CACHES, @"");
}

// ---------- NSWindowDelegate ----------

- (void)windowDidMove:(NSNotification *)notification {
    (void)notification;
    if (self.window == nil) return;
    NSRect f = self.window.frame;
    settings_enqueue(CP_SETTINGS_EVT_FRAME_MOVED, [NSString stringWithFormat:@"%.0f,%.0f", f.origin.x, NSMaxY(f)]);
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    if (self.window != nil) {
        NSRect f = self.window.frame;
        settings_enqueue(CP_SETTINGS_EVT_FRAME_MOVED, [NSString stringWithFormat:@"%.0f,%.0f", f.origin.x, NSMaxY(f)]);
    }
    self.tagsTable.dataSource = nil;
    self.tagsTable.delegate = nil;
    self.openWithTable.dataSource = nil;
    self.openWithTable.delegate = nil;
    self.tidyTable.dataSource = nil;
    self.tidyTable.delegate = nil;
    self.tabVC.owner = nil;
    self.window.delegate = nil;
    self.window.contentViewController = nil;
    self.window = nil;
    self.tabVC = nil;
    self.state = nil;
    self.tagsRows = nil;
    self.openWithRows = nil;
    self.tidyRows = nil;
    if (g_settings_ctrl == self) {
        g_settings_ctrl = nil;
    }
    settings_enqueue(CP_SETTINGS_EVT_CLOSED, @"");
}

- (void)dealloc {
    g_settings_live_ctrls -= 1;
}

@end

// ---------- Public C ABI (`extern service CpSettings`) ----------

static NSDictionary *settings_parse_json(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return nil;
    NSData *data = [NSData dataWithBytes:bytes length:len];
    if (data == nil) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

int32_t cp_settings_init(void) {
    if (g_settings_inited) return g_settings_pipe[0];
    if (pipe(g_settings_pipe) != 0) {
        g_settings_pipe[0] = -1;
        g_settings_pipe[1] = -1;
        return -1;
    }
    settings_set_nonblock_cloexec(g_settings_pipe[0]);
    settings_set_nonblock_cloexec(g_settings_pipe[1]);
    g_settings_inited = YES;
    return g_settings_pipe[0];
}

int32_t cp_settings_open(const uint8_t *json_bytes, size_t json_len, int32_t tab_idx) {
    @autoreleasepool {
        if (NSApp == nil) return 0;
        NSDictionary *dict = settings_parse_json(json_bytes, json_len);
        if (g_settings_ctrl == nil || g_settings_ctrl.window == nil) {
            g_settings_ctrl = [[CpSettingsController alloc] initWithState:dict initialTab:tab_idx];
        } else {
            if (dict != nil) [g_settings_ctrl applyStateDict:dict];
            if (tab_idx >= 0 && tab_idx < 6 && g_settings_ctrl.tabVC.selectedTabViewItemIndex != tab_idx) {
                g_settings_ctrl.tabVC.suppressTabEvent = YES;
                g_settings_ctrl.tabVC.selectedTabViewItemIndex = tab_idx;
                g_settings_ctrl.tabVC.suppressTabEvent = NO;
            }
        }
        [g_settings_ctrl.window makeKeyAndOrderFront:nil];
        return (int32_t)g_settings_ctrl.window.windowNumber;
    }
}

int32_t cp_settings_sync(const uint8_t *json_bytes, size_t json_len) {
    @autoreleasepool {
        if (g_settings_ctrl == nil || g_settings_ctrl.window == nil) return 0;
        NSDictionary *dict = settings_parse_json(json_bytes, json_len);
        if (dict != nil) {
            [g_settings_ctrl applyStateDict:dict];
        }
        return (int32_t)g_settings_ctrl.window.windowNumber;
    }
}

int32_t cp_settings_close(void) {
    @autoreleasepool {
        if (g_settings_ctrl == nil || g_settings_ctrl.window == nil) return 0;
        [g_settings_ctrl.window close];
        return 1;
    }
}

int32_t cp_settings_is_open(void) {
    return (g_settings_ctrl != nil && g_settings_ctrl.window != nil && g_settings_ctrl.window.isVisible) ? 1 : 0;
}

int32_t cp_settings_cg_wid(void) {
    if (g_settings_ctrl == nil || g_settings_ctrl.window == nil) return 0;
    return (int32_t)g_settings_ctrl.window.windowNumber;
}

int32_t cp_settings_live_count(void) {
    return g_settings_live_windows + g_settings_live_ctrls;
}

int32_t cp_settings_capture_png(const uint8_t *out_bytes, size_t out_len) {
    @autoreleasepool {
        if (g_settings_ctrl == nil || g_settings_ctrl.window == nil) return 0;
        NSString *outPath = settings_nsstr(out_bytes, out_len);
        if (outPath.length == 0) return 0;
        NSWindow *win = g_settings_ctrl.window;
        NSView *frameView = win.contentView.superview ?: win.contentView;
        if (frameView == nil) return 0;
        [frameView layoutSubtreeIfNeeded];
        [win displayIfNeeded];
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

int32_t cp_settings_select_tab(int32_t tab_idx) {
    @autoreleasepool {
        if (g_settings_ctrl == nil || g_settings_ctrl.tabVC == nil) return 0;
        if (tab_idx < 0 || tab_idx >= (int32_t)g_settings_ctrl.tabVC.tabViewItems.count) return 0;
        g_settings_ctrl.tabVC.selectedTabViewItemIndex = tab_idx;
        return 1;
    }
}

int32_t cp_settings_get_frame(float *out_x, float *out_y, float *out_w, float *out_h) {
    if (g_settings_ctrl == nil || g_settings_ctrl.window == nil) return 0;
    NSRect f = g_settings_ctrl.window.frame;
    if (out_x != NULL) *out_x = (float)f.origin.x;
    if (out_y != NULL) *out_y = (float)f.origin.y;
    if (out_w != NULL) *out_w = (float)f.size.width;
    if (out_h != NULL) *out_h = (float)f.size.height;
    return 1;
}

int32_t cp_settings_move(float x, float y) {
    @autoreleasepool {
        if (g_settings_ctrl == nil || g_settings_ctrl.window == nil) return 0;
        [g_settings_ctrl.window setFrameOrigin:NSMakePoint((CGFloat)x, (CGFloat)y)];
        return 1;
    }
}

int32_t cp_settings_set_active(int32_t active) {
    @autoreleasepool {
        if (g_settings_ctrl == nil || g_settings_ctrl.window == nil) return 0;
        if (active != 0) {
            [g_settings_ctrl.window makeKeyAndOrderFront:nil];
            return 1;
        }
        // Focus a non-Settings main window so Settings displays genuine inactive macOS chrome
        for (NSWindow *w in NSApp.windows) {
            if (w != g_settings_ctrl.window && w.isVisible && w.canBecomeKeyWindow) {
                [w makeKeyAndOrderFront:nil];
                return 1;
            }
        }
        [g_settings_ctrl.window resignKeyWindow];
        return 1;
    }
}

int32_t cp_settings_has_pending_event(void) {
    if (g_settings_pipe[0] >= 0) {
        uint8_t drain[64];
        while (read(g_settings_pipe[0], drain, sizeof(drain)) > 0) {}
    }
    pthread_mutex_lock(&g_settings_lock);
    int32_t has = (g_settings_head != g_settings_tail) ? 1 : 0;
    pthread_mutex_unlock(&g_settings_lock);
    return has;
}

int32_t cp_settings_poll_event(int32_t *out_kind, uint8_t *out_buf, size_t out_cap) {
    if (g_settings_pipe[0] >= 0) {
        uint8_t drain[64];
        while (read(g_settings_pipe[0], drain, sizeof(drain)) > 0) {}
    }
    SettingsEvent ev = { CP_SETTINGS_EVT_NONE, NULL };
    int has = 0;
    pthread_mutex_lock(&g_settings_lock);
    if (g_settings_head != g_settings_tail) {
        ev = g_settings_q[g_settings_head];
        g_settings_head = (g_settings_head + 1) % SETTINGS_QUEUE_CAP;
        has = 1;
    }
    pthread_mutex_unlock(&g_settings_lock);
    if (!has) return -1;

    if (out_kind != NULL) *out_kind = ev.kind;
    int32_t n = 0;
    if (ev.payload != NULL) {
        size_t len = strlen(ev.payload);
        if (out_buf != NULL && out_cap > 0) {
            size_t copy_len = (len < out_cap) ? len : out_cap;
            memcpy(out_buf, ev.payload, copy_len);
            n = (int32_t)copy_len;
        }
        free(ev.payload);
    }
    return n;
}

int32_t cp_settings_open_with_app(
    const uint8_t *path_bytes,
    size_t         path_len,
    const uint8_t *app_bytes,
    size_t         app_len
) {
    @autoreleasepool {
        NSString *path = settings_nsstr(path_bytes, path_len);
        NSString *appSpec = settings_nsstr(app_bytes, app_len);
        if (path.length == 0 || appSpec.length == 0) return -1;
        NSURL *fileUrl = [NSURL fileURLWithPath:path];
        if (fileUrl == nil) return -2;
        NSURL *appUrl = settings_resolve_app_url(appSpec);
        if (appUrl == nil) return -3;
        // Opens only this file in CrimsonPath — NEVER calls LSSetDefaultRoleHandlerForContentType.
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        [[NSWorkspace sharedWorkspace] openURLs:@[ fileUrl ]
                           withApplicationAtURL:appUrl
                                  configuration:cfg
                              completionHandler:nil];
        return 1;
    }
}
