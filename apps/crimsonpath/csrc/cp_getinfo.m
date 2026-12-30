// Native macOS Finder-style Get Info window (Cmd+I / right-click -> Get Info) for CrimsonPath.
// Loaded and instantiated lazily only when the user opens Get Info, so launch footprint is zero.

#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <QuickLookThumbnailing/QuickLookThumbnailing.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <grp.h>
#include <pthread.h>
#include <pwd.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#ifndef SF_DATALESS
#define SF_DATALESS 0x40000000u
#endif

#ifndef UF_IMMUTABLE
#define UF_IMMUTABLE 0x00000002u
#endif

enum {
    GETINFO_EVT_NONE             = 0,
    GETINFO_EVT_CLOSED           = 1,
    GETINFO_EVT_RENAMED          = 2,
    GETINFO_EVT_TAGS_CHANGED     = 3,
    GETINFO_EVT_ATTR_CHANGED     = 4,
    GETINFO_EVT_OPEN_WITH_CHANGED = 5,
    GETINFO_EVT_REVEAL           = 6,
};

typedef struct {
    int32_t kind;
    char   *payload;
} GetInfoEvent;

#define GETINFO_QUEUE_CAP 64

static const char *kGetInfoTagsXattr       = "com.apple.metadata:_kMDItemUserTags";
static const char *kGetInfoCommentXattr    = "com.apple.metadata:kMDItemFinderComment";
static const char *kGetInfoFinderInfoXattr = "com.apple.FinderInfo";

static int             g_getinfo_pipe[2] = { -1, -1 };
static BOOL            g_getinfo_inited  = NO;
static int32_t         g_getinfo_qa_mode = 0;
static int32_t         g_getinfo_appearance = 0; // 0=System, 1=Light, 2=Dark
static pthread_mutex_t g_getinfo_lock    = PTHREAD_MUTEX_INITIALIZER;
static GetInfoEvent    g_getinfo_q[GETINFO_QUEUE_CAP];
static int             g_getinfo_head    = 0;
static int             g_getinfo_tail    = 0;

static NSMutableDictionary<NSString *, id> *g_getinfo_ctrls = nil;
static NSMutableArray<NSString *> *g_getinfo_order = nil;
static NSArray<NSDictionary *> *g_getinfo_tag_registry = nil;
static int32_t g_getinfo_live_windows = 0;
static int32_t g_getinfo_live_ctrls   = 0;

static void getinfo_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static void getinfo_signal_pipe(void) {
    int wfd = g_getinfo_pipe[1];
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ig = write(wfd, &b, 1);
        (void)_ig;
    }
}

static void getinfo_enqueue(int32_t kind, NSString *payload) {
    const char *utf8 = (payload != nil) ? [payload UTF8String] : "";
    char *copy = (utf8 != NULL) ? strdup(utf8) : strdup("");
    pthread_mutex_lock(&g_getinfo_lock);
    int next = (g_getinfo_tail + 1) % GETINFO_QUEUE_CAP;
    if (next != g_getinfo_head) {
        g_getinfo_q[g_getinfo_tail].kind = kind;
        g_getinfo_q[g_getinfo_tail].payload = copy;
        g_getinfo_tail = next;
    } else {
        free(copy);
    }
    pthread_mutex_unlock(&g_getinfo_lock);
    getinfo_signal_pipe();
}

static NSString *getinfo_nsstr(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static NSString *getinfo_clean_tsv(NSString *s) {
    if (s == nil) return @"";
    NSString *c = [s stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    c = [c stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    c = [c stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return c;
}

static NSAppearance *getinfo_appearance_for_mode(int32_t mode) {
    if (mode == 0) return nil;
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

static unsigned int getinfo_tag_hex(int32_t colorIdx) {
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

static int32_t getinfo_default_tag_color(NSString *name) {
    if (name == nil) return 0;
    if ([name caseInsensitiveCompare:@"Gray"] == NSOrderedSame ||
        [name caseInsensitiveCompare:@"Grey"] == NSOrderedSame) return 1;
    if ([name caseInsensitiveCompare:@"Green"] == NSOrderedSame) return 2;
    if ([name caseInsensitiveCompare:@"Purple"] == NSOrderedSame) return 3;
    if ([name caseInsensitiveCompare:@"Blue"] == NSOrderedSame) return 4;
    if ([name caseInsensitiveCompare:@"Yellow"] == NSOrderedSame) return 5;
    if ([name caseInsensitiveCompare:@"Red"] == NSOrderedSame) return 6;
    if ([name caseInsensitiveCompare:@"Orange"] == NSOrderedSame) return 7;
    if (g_getinfo_tag_registry != nil) {
        for (NSDictionary *entry in g_getinfo_tag_registry) {
            NSString *rn = [entry[@"name"] isKindOfClass:[NSString class]] ? entry[@"name"] : @"";
            if ([rn caseInsensitiveCompare:name] == NSOrderedSame) {
                NSNumber *col = [entry[@"color"] isKindOfClass:[NSNumber class]] ? entry[@"color"] : nil;
                return col != nil ? [col intValue] : 0;
            }
        }
    }
    return 0;
}

static NSImage *getinfo_tag_dot_image(int32_t colorIdx, CGFloat size) {
    NSSize sz = NSMakeSize(size, size);
    if (colorIdx < 1 || colorIdx > 7) {
        NSImage *img = [NSImage imageWithSize:sz flipped:NO drawingHandler:^BOOL(NSRect dst) {
            [[NSColor secondaryLabelColor] setStroke];
            NSBezierPath *bp = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(dst, 2.0, 2.0)];
            bp.lineWidth = 1.3;
            [bp stroke];
            return YES;
        }];
        [img setTemplate:YES];
        return img;
    }
    unsigned int rgb = getinfo_tag_hex(colorIdx);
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

static NSArray<NSDictionary *> *getinfo_read_tags(NSString *path) {
    if (path == nil || path.length == 0) return @[];
    const char *cpath = path.fileSystemRepresentation;
    NSMutableArray<NSString *> *rawEntries = [NSMutableArray array];
    if (cpath != NULL) {
        ssize_t sz = getxattr(cpath, kGetInfoTagsXattr, NULL, 0, 0, XATTR_NOFOLLOW);
        if (sz > 0 && sz <= (ssize_t)(512 * 1024)) {
            NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)sz];
            ssize_t got = getxattr(cpath, kGetInfoTagsXattr, buf.mutableBytes, (size_t)sz, 0, XATTR_NOFOLLOW);
            if (got > 0) {
                [buf setLength:(NSUInteger)got];
                id plist = [NSPropertyListSerialization propertyListWithData:buf options:NSPropertyListImmutable format:NULL error:nil];
                if ([plist isKindOfClass:[NSArray class]]) {
                    for (id item in (NSArray *)plist) {
                        if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length > 0) {
                            [rawEntries addObject:(NSString *)item];
                        }
                    }
                }
            }
        }
    }
    if (rawEntries.count == 0) {
        struct stat lst;
        if (lstat([path fileSystemRepresentation], &lst) == 0 && !S_ISLNK(lst.st_mode)) {
            NSURL *u = [NSURL fileURLWithPath:path];
            id val = nil;
            if (u != nil && [u getResourceValue:&val forKey:NSURLTagNamesKey error:nil] && [val isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)val) {
                    if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length > 0) {
                        [rawEntries addObject:(NSString *)item];
                    }
                }
            }
        }
    }
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    for (NSString *raw in rawEntries) {
        NSRange nl = [raw rangeOfString:@"\n"];
        NSString *name = nil;
        int32_t color = 0;
        if (nl.location != NSNotFound) {
            name = [[raw substringToIndex:nl.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            color = [[[raw substringFromIndex:nl.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] intValue];
        } else {
            name = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            color = getinfo_default_tag_color(name);
        }
        if (color < 0 || color > 7) color = 0;
        if (name.length > 0) {
            [out addObject:@{ @"name": name, @"color": @(color) }];
        }
    }
    return out;
}

static BOOL getinfo_sync_finder_info_label(const char *cpath, int32_t labelColor) {
    int32_t clamped = (labelColor >= 1 && labelColor <= 7) ? labelColor : 0;
    uint8_t info[32];
    memset(info, 0, sizeof(info));
    ssize_t got = getxattr(cpath, kGetInfoFinderInfoXattr, info, sizeof(info), 0, XATTR_NOFOLLOW);
    if (got < 0) {
        if (errno == ENOATTR || errno == ENOENT) {
            if (clamped == 0) return YES;
            info[9] = (uint8_t)((clamped & 0x7) << 1);
            int wrc = setxattr(cpath, kGetInfoFinderInfoXattr, info, sizeof(info), 0, XATTR_NOFOLLOW);
            return (wrc == 0 || errno == ENOTSUP || errno == EOPNOTSUPP);
        }
        return (errno == ENOTSUP || errno == EOPNOTSUPP);
    }
    uint8_t prev_b9 = info[9];
    uint8_t next_b9 = (uint8_t)((prev_b9 & ~0x0Eu) | (uint8_t)((clamped & 0x7) << 1));
    info[9] = next_b9;
    BOOL allZero = YES;
    for (size_t i = 0; i < sizeof(info); i++) {
        if (info[i] != 0) {
            allZero = NO;
            break;
        }
    }
    if (allZero) {
        int rrc = removexattr(cpath, kGetInfoFinderInfoXattr, XATTR_NOFOLLOW);
        return (rrc == 0 || errno == ENOATTR || errno == ENOENT || errno == ENOTSUP || errno == EOPNOTSUPP);
    }
    if (got == (ssize_t)sizeof(info) && prev_b9 == next_b9) return YES;
    int wrc = setxattr(cpath, kGetInfoFinderInfoXattr, info, sizeof(info), 0, XATTR_NOFOLLOW);
    return (wrc == 0 || errno == ENOTSUP || errno == EOPNOTSUPP);
}

static BOOL getinfo_write_tags(NSString *path, NSArray<NSDictionary *> *tags) {
    if (path == nil || path.length == 0) return NO;
    const char *cpath = path.fileSystemRepresentation;
    if (cpath == NULL) return NO;
    if (tags.count == 0) {
        int rc = removexattr(cpath, kGetInfoTagsXattr, XATTR_NOFOLLOW);
        if (rc != 0 && errno != ENOATTR && errno != ENOENT) return NO;
        return getinfo_sync_finder_info_label(cpath, 0);
    }
    NSMutableArray<NSString *> *plist = [NSMutableArray arrayWithCapacity:tags.count];
    int32_t lastColor = 0;
    for (NSDictionary *t in tags) {
        NSString *name = [t[@"name"] isKindOfClass:[NSString class]] ? t[@"name"] : @"";
        int32_t c = [t[@"color"] intValue];
        if (name.length == 0) continue;
        if (c >= 1 && c <= 7) {
            lastColor = c;
            [plist addObject:[NSString stringWithFormat:@"%@\n%d", name, c]];
        } else {
            [plist addObject:name];
        }
    }
    if (plist.count == 0) {
        int rc = removexattr(cpath, kGetInfoTagsXattr, XATTR_NOFOLLOW);
        if (rc != 0 && errno != ENOATTR && errno != ENOENT) return NO;
        return getinfo_sync_finder_info_label(cpath, 0);
    }
    NSData *bin = [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (bin == nil || bin.length == 0) return NO;
    if (setxattr(cpath, kGetInfoTagsXattr, bin.bytes, bin.length, 0, XATTR_NOFOLLOW) != 0) return NO;
    return getinfo_sync_finder_info_label(cpath, lastColor);
}

static NSString *getinfo_read_comment(NSString *path) {
    if (path == nil || path.length == 0) return @"";
    const char *cpath = path.fileSystemRepresentation;
    if (cpath == NULL) return @"";
    ssize_t sz = getxattr(cpath, kGetInfoCommentXattr, NULL, 0, 0, XATTR_NOFOLLOW);
    if (sz <= 0 || sz > (ssize_t)(512 * 1024)) return @"";
    NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)sz];
    ssize_t got = getxattr(cpath, kGetInfoCommentXattr, buf.mutableBytes, (size_t)sz, 0, XATTR_NOFOLLOW);
    if (got <= 0) return @"";
    [buf setLength:(NSUInteger)got];
    id plist = [NSPropertyListSerialization propertyListWithData:buf options:NSPropertyListImmutable format:NULL error:nil];
    if ([plist isKindOfClass:[NSString class]]) {
        return (NSString *)plist;
    }
    NSString *utf8 = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding];
    return utf8 ?: @"";
}

static BOOL getinfo_write_comment(NSString *path, NSString *comment) {
    if (path == nil || path.length == 0) return NO;
    const char *cpath = path.fileSystemRepresentation;
    if (cpath == NULL) return NO;
    NSString *val = comment ?: @"";
    if (val.length == 0) {
        int rc = removexattr(cpath, kGetInfoCommentXattr, XATTR_NOFOLLOW);
        return (rc == 0 || errno == ENOATTR || errno == ENOENT);
    }
    NSData *bin = [NSPropertyListSerialization dataWithPropertyList:val format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (bin == nil || bin.length == 0) return NO;
    return setxattr(cpath, kGetInfoCommentXattr, bin.bytes, bin.length, 0, XATTR_NOFOLLOW) == 0;
}

static BOOL getinfo_read_stationery(NSString *path) {
    if (path == nil || path.length == 0) return NO;
    const char *cpath = path.fileSystemRepresentation;
    if (cpath == NULL) return NO;
    uint8_t info[32];
    memset(info, 0, sizeof(info));
    ssize_t got = getxattr(cpath, kGetInfoFinderInfoXattr, info, sizeof(info), 0, XATTR_NOFOLLOW);
    if (got < 10) return NO;
    uint16_t flags = ((uint16_t)info[8] << 8) | (uint16_t)info[9];
    return (flags & 0x0800u) != 0;
}

static BOOL getinfo_write_stationery(NSString *path, BOOL on) {
    if (path == nil || path.length == 0) return NO;
    const char *cpath = path.fileSystemRepresentation;
    if (cpath == NULL) return NO;
    uint8_t info[32];
    memset(info, 0, sizeof(info));
    ssize_t got = getxattr(cpath, kGetInfoFinderInfoXattr, info, sizeof(info), 0, XATTR_NOFOLLOW);
    if (got < 0 && errno != ENOATTR) return NO;
    uint16_t flags = ((uint16_t)info[8] << 8) | (uint16_t)info[9];
    if (on) {
        flags |= 0x0800u;
    } else {
        flags &= (uint16_t)~0x0800u;
    }
    info[8] = (uint8_t)((flags >> 8) & 0xffu);
    info[9] = (uint8_t)(flags & 0xffu);
    BOOL allZero = YES;
    for (int i = 0; i < 32; i++) {
        if (info[i] != 0) {
            allZero = NO;
            break;
        }
    }
    if (allZero) {
        int rc = removexattr(cpath, kGetInfoFinderInfoXattr, XATTR_NOFOLLOW);
        return (rc == 0 || errno == ENOATTR || errno == ENOENT);
    }
    return setxattr(cpath, kGetInfoFinderInfoXattr, info, sizeof(info), 0, XATTR_NOFOLLOW) == 0;
}

static NSString *getinfo_friendly_where(NSString *path) {
    NSString *parent = [path stringByDeletingLastPathComponent];
    if (parent.length == 0) return @"/";
    NSString *home = NSHomeDirectory() ?: @"";
    NSString *icloud = [home stringByAppendingPathComponent:@"Library/Mobile Documents/com~apple~CloudDocs"];
    if ([parent isEqualToString:icloud]) return @"iCloud Drive";
    if ([parent hasPrefix:[icloud stringByAppendingString:@"/"]]) {
        NSString *rel = [parent substringFromIndex:icloud.length + 1];
        return [@"iCloud Drive/" stringByAppendingString:rel];
    }
    return parent;
}

static NSString *getinfo_format_date(NSDate *date) {
    if (date == nil) return @"--";
    static NSDateFormatter *df = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        df = [[NSDateFormatter alloc] init];
        df.locale = [NSLocale currentLocale];
        df.dateStyle = NSDateFormatterLongStyle;
        df.timeStyle = NSDateFormatterShortStyle;
    });
    NSString *s = [df stringFromDate:date];
    s = [s stringByReplacingOccurrencesOfString:@"\u202F" withString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"\u00A0" withString:@" "];
    return s ?: @"--";
}

static NSString *getinfo_format_decimal(uint64_t val) {
    static NSNumberFormatter *nf = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nf = [[NSNumberFormatter alloc] init];
        nf.locale = [NSLocale currentLocale];
        nf.numberStyle = NSNumberFormatterDecimalStyle;
    });
    return [nf stringFromNumber:@(val)] ?: [NSString stringWithFormat:@"%llu", (unsigned long long)val];
}

static NSString *getinfo_format_bytes_short(uint64_t val) {
    static NSByteCountFormatter *bcf = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bcf = [[NSByteCountFormatter alloc] init];
        bcf.countStyle = NSByteCountFormatterCountStyleFile;
        bcf.allowsNonnumericFormatting = NO;
        bcf.includesActualByteCount = NO;
    });
    return [bcf stringFromByteCount:(long long)val] ?: @"0 bytes";
}

static NSString *getinfo_format_duration(double secs) {
    if (secs <= 0.0) return @"";
    long long total = llround(secs);
    long long h = total / 3600;
    long long m = (total % 3600) / 60;
    long long s = total % 60;
    if (h > 0) return [NSString stringWithFormat:@"%lld:%02lld:%02lld", h, m, s];
    return [NSString stringWithFormat:@"%02lld:%02lld", m, s];
}

static NSString *getinfo_perm_label(int mode3) {
    BOOL r = (mode3 & 4) != 0;
    BOOL w = (mode3 & 2) != 0;
    if (r && w) return @"Read & Write";
    if (r) return @"Read only";
    if (w) return @"Write only";
    return @"No Access";
}

static int getinfo_perm_bits_for_label(NSString *lbl) {
    if ([lbl isEqualToString:@"Read & Write"]) return 6;
    if ([lbl isEqualToString:@"Read only"]) return 4;
    if ([lbl isEqualToString:@"Write only"]) return 2;
    return 0;
}

// ---------- UI Helper Views ----------

@interface CpGetInfoFlippedView : NSView
@end
@implementation CpGetInfoFlippedView
- (BOOL)isFlipped { return YES; }
@end

@interface CpGetInfoScrollView : NSScrollView
@end
@implementation CpGetInfoScrollView
- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self != nil) {
        [super setScrollerStyle:NSScrollerStyleOverlay];
        self.autohidesScrollers = YES;
        self.scrollerKnobStyle = NSScrollerKnobStyleDefault;
    }
    return self;
}
- (NSScrollerStyle)scrollerStyle {
    return NSScrollerStyleOverlay;
}
- (void)setScrollerStyle:(NSScrollerStyle)newStyle {
    (void)newStyle;
    [super setScrollerStyle:NSScrollerStyleOverlay];
}
- (void)tile {
    [super tile];
}
@end

@interface CpGetInfoWellView : NSView
@end
@implementation CpGetInfoWellView
- (BOOL)isOpaque { return NO; }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect r = NSInsetRect(self.bounds, 0.5, 0.5);
    if (r.size.width <= 1.0 || r.size.height <= 1.0) return;
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r xRadius:6.0 yRadius:6.0];
    [[NSColor textBackgroundColor] setFill];
    [path fill];
    [[NSColor separatorColor] setStroke];
    path.lineWidth = 1.0;
    [path stroke];
}
@end

@interface CpGetInfoTagPillView : NSView
@end
@implementation CpGetInfoTagPillView
- (BOOL)isOpaque { return NO; }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect r = NSInsetRect(self.bounds, 0.5, 0.5);
    if (r.size.width <= 1.0 || r.size.height <= 1.0) return;
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r xRadius:8.0 yRadius:8.0];
    [[NSColor controlBackgroundColor] setFill];
    [path fill];
    [[NSColor separatorColor] setStroke];
    path.lineWidth = 0.75;
    [path stroke];
}
@end

@interface CpGetInfoSection : NSObject
@property (nonatomic, strong) NSView *headerView;
@property (nonatomic, strong) NSView *contentView;
@property (nonatomic, strong) NSButton *toggleBtn;
@property (nonatomic, strong) NSImageView *chevronView;
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, strong) NSView *containerView;
@end

@implementation CpGetInfoSection
- (instancetype)initWithTitle:(NSString *)title content:(NSView *)content expanded:(BOOL)expanded {
    self = [super init];
    if (self == nil) return nil;
    _expanded = expanded;
    _contentView = content;

    NSView *wrap = [[NSView alloc] initWithFrame:NSZeroRect];
    wrap.translatesAutoresizingMaskIntoConstraints = NO;
    _containerView = wrap;

    NSBox *sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    sep.boxType = NSBoxSeparator;
    sep.translatesAutoresizingMaskIntoConstraints = NO;
    [wrap addSubview:sep];

    NSView *hdr = [[NSView alloc] initWithFrame:NSZeroRect];
    hdr.translatesAutoresizingMaskIntoConstraints = NO;
    _headerView = hdr;
    [wrap addSubview:hdr];

    NSImageView *chev = [[NSImageView alloc] initWithFrame:NSZeroRect];
    chev.translatesAutoresizingMaskIntoConstraints = NO;
    chev.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:9.5 weight:NSFontWeightBold];
    chev.contentTintColor = [NSColor secondaryLabelColor];
    _chevronView = chev;
    [hdr addSubview:chev];

    NSTextField *lbl = [NSTextField labelWithString:(title ?: @"")];
    lbl.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold];
    lbl.textColor = [NSColor labelColor];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    [hdr addSubview:lbl];

    NSButton *btn = [[NSButton alloc] initWithFrame:NSZeroRect];
    btn.title = @"";
    btn.bordered = NO;
    btn.transparent = YES;
    btn.target = self;
    btn.action = @selector(onToggle:);
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    _toggleBtn = btn;
    [hdr addSubview:btn];

    content.translatesAutoresizingMaskIntoConstraints = NO;
    NSStackView *secStack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    secStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    secStack.alignment = NSLayoutAttributeLeading;
    secStack.spacing = 0.0;
    secStack.detachesHiddenViews = YES;
    secStack.translatesAutoresizingMaskIntoConstraints = NO;
    [secStack addArrangedSubview:hdr];
    [secStack addArrangedSubview:content];
    [wrap addSubview:secStack];

    [NSLayoutConstraint activateConstraints:@[
        [sep.topAnchor constraintEqualToAnchor:wrap.topAnchor],
        [sep.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor constant:12.0],
        [sep.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor constant:-12.0],

        [secStack.topAnchor constraintEqualToAnchor:sep.bottomAnchor constant:2.0],
        [secStack.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor],
        [secStack.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor],
        [secStack.bottomAnchor constraintEqualToAnchor:wrap.bottomAnchor constant:-6.0],

        [hdr.heightAnchor constraintEqualToConstant:23.0],
        [hdr.widthAnchor constraintEqualToAnchor:secStack.widthAnchor],
        [content.widthAnchor constraintEqualToAnchor:secStack.widthAnchor],

        [chev.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor constant:11.0],
        [chev.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],
        [chev.widthAnchor constraintEqualToConstant:11.0],
        [chev.heightAnchor constraintEqualToConstant:11.0],

        [lbl.leadingAnchor constraintEqualToAnchor:chev.trailingAnchor constant:4.0],
        [lbl.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor],
        [lbl.trailingAnchor constraintLessThanOrEqualToAnchor:hdr.trailingAnchor constant:-12.0],

        [btn.topAnchor constraintEqualToAnchor:hdr.topAnchor],
        [btn.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor],
        [btn.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor],
        [btn.bottomAnchor constraintEqualToAnchor:hdr.bottomAnchor],
    ]];

    [self applyExpanded:expanded];
    return self;
}

- (void)applyExpanded:(BOOL)exp {
    _expanded = exp;
    _contentView.hidden = !exp;
    NSString *sym = exp ? @"chevron.down" : @"chevron.right";
    _chevronView.image = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:nil];
}

- (void)onToggle:(id)sender {
    (void)sender;
    [self applyExpanded:!_expanded];
}
@end

// ---------- Get Info Window Subclass (Cmd+W closes only this Get Info window) ----------

@interface CpGetInfoWindow : NSWindow
@property (nonatomic, copy) NSString *targetPath;
@end

@implementation CpGetInfoWindow
- (instancetype)initWithContentRect:(NSRect)contentRect
                          styleMask:(NSWindowStyleMask)style
                            backing:(NSBackingStoreType)backingStoreType
                              defer:(BOOL)flag {
    self = [super initWithContentRect:contentRect styleMask:style backing:backingStoreType defer:flag];
    if (self != nil) {
        g_getinfo_live_windows += 1;
    }
    return self;
}
- (void)dealloc {
    g_getinfo_live_windows -= 1;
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

// ---------- Get Info Window Controller ----------

@interface CpGetInfoController : NSObject <NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property (nonatomic, copy) NSString *path;
@property (nonatomic, strong) CpGetInfoWindow *window;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSStackView *rootStack;

// Header
@property (nonatomic, strong) NSImageView *headerIconView;
@property (nonatomic, strong) NSTextField *headerTitleField;
@property (nonatomic, strong) NSTextField *headerSizeField;
@property (nonatomic, strong) NSTextField *headerModifiedField;

// Tags
@property (nonatomic, strong) NSStackView *tagsRowsStack;
@property (nonatomic, strong) NSTextField *tagInputField;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *currentTags;

// General
@property (nonatomic, strong) NSTextField *genKindVal;
@property (nonatomic, strong) NSTextField *genSizeVal;
@property (nonatomic, strong) NSTextField *genWhereVal;
@property (nonatomic, strong) NSTextField *genCreatedVal;
@property (nonatomic, strong) NSTextField *genModifiedVal;
@property (nonatomic, strong) NSView *genOriginalRow;
@property (nonatomic, strong) NSTextField *genOriginalVal;
@property (nonatomic, strong) NSView *genVersionRow;
@property (nonatomic, strong) NSTextField *genVersionVal;
@property (nonatomic, strong) NSButton *stationeryCheck;
@property (nonatomic, strong) NSButton *lockedCheck;

// Sections
@property (nonatomic, strong) CpGetInfoSection *generalSection;
@property (nonatomic, strong) CpGetInfoSection *moreInfoSection;
@property (nonatomic, strong) NSStackView *moreInfoRowsStack;
@property (nonatomic, strong) CpGetInfoSection *nameExtSection;
@property (nonatomic, strong) NSTextField *nameField;
@property (nonatomic, strong) NSButton *hideExtCheck;
@property (nonatomic, strong) CpGetInfoSection *commentsSection;
@property (nonatomic, strong) NSTextView *commentsView;
@property (nonatomic, strong) CpGetInfoSection *openWithSection;
@property (nonatomic, strong) NSPopUpButton *openWithPopup;
@property (nonatomic, strong) NSButton *changeAllBtn;
@property (nonatomic, strong) NSURL *selectedOpenWithAppURL;
@property (nonatomic, strong) CpGetInfoSection *previewSection;
@property (nonatomic, strong) NSImageView *previewImageView;
@property (nonatomic, strong) NSLayoutConstraint *previewHeightConstraint;
@property (nonatomic, strong) CpGetInfoSection *permsSection;
@property (nonatomic, strong) NSTextField *permsSummaryField;
@property (nonatomic, strong) NSTableView *permsTable;
@property (nonatomic, strong) NSButton *permsLockBtn;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *permRows;
@property (nonatomic, assign) BOOL permsUnlocked;
@property (nonatomic, assign) BOOL isOwner;
@property (nonatomic, assign) BOOL isSymlinkItem;
@property (nonatomic, assign) mode_t currentModeBits;
@property (atomic, assign) uint64_t calcToken;
@property (nonatomic, assign) BOOL syncingUI;
@property (nonatomic, copy) NSString *savedComment;
@end

@implementation CpGetInfoController {
    _Atomic uint64_t _calcSeq;
}

- (uint64_t)calcToken {
    return atomic_load(&_calcSeq);
}
- (void)setCalcToken:(uint64_t)calcToken {
    atomic_store(&_calcSeq, calcToken);
}

- (instancetype)initWithPath:(NSString *)path cascadeIndex:(NSUInteger)cascadeIdx {
    self = [super init];
    if (self == nil) return nil;
    g_getinfo_live_ctrls += 1;
    _path = [path copy];
    _currentTags = [NSMutableArray array];
    _permRows = [NSMutableArray array];
    atomic_store(&_calcSeq, 1);

    NSScreen *scr = [NSScreen mainScreen] ?: [[NSScreen screens] firstObject];
    NSRect vis = scr ? scr.visibleFrame : NSMakeRect(0, 0, 1280, 800);
    CGFloat w = 310.0;
    CGFloat h = MIN(770.0, MAX(480.0, vis.size.height - 56.0));
    CGFloat step = (CGFloat)(cascadeIdx % 8) * 26.0;
    CGFloat x = vis.origin.x + MAX(24.0, (vis.size.width - w) * 0.25) + step;
    CGFloat y = vis.origin.y + MAX(24.0, vis.size.height - h - 28.0 - step);
    if (x + w > NSMaxX(vis) - 12.0) x = NSMaxX(vis) - w - 12.0;
    if (y < vis.origin.y + 12.0) y = vis.origin.y + 12.0;

    NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable;
    _window = [[CpGetInfoWindow alloc] initWithContentRect:NSMakeRect(x, y, w, h)
                                                     styleMask:mask
                                                       backing:NSBackingStoreBuffered
                                                         defer:NO];
    _window.targetPath = _path;
    _window.releasedWhenClosed = NO;
    _window.minSize = NSMakeSize(280.0, 380.0);
    _window.maxSize = NSMakeSize(520.0, 2000.0);
    _window.delegate = self;
    _window.appearance = getinfo_appearance_for_mode(g_getinfo_appearance);

    [self buildUI];
    [self reloadAllFromDisk];
    return self;
}

- (void)dealloc {
    g_getinfo_live_ctrls -= 1;
}

- (NSTextField *)makeFactLabel:(NSString *)key {
    NSTextField *tf = [NSTextField labelWithString:(key ?: @"")];
    tf.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    tf.textColor = [NSColor secondaryLabelColor];
    tf.alignment = NSTextAlignmentRight;
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    return tf;
}

- (NSTextField *)makeFactValue {
    NSTextField *tf = [NSTextField wrappingLabelWithString:@""];
    tf.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    tf.textColor = [NSColor labelColor];
    tf.selectable = YES;
    tf.allowsEditingTextAttributes = NO;
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    return tf;
}

- (NSView *)makeFactRowWithKey:(NSString *)key valueField:(NSTextField * __strong *)outVal {
    NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *k = [self makeFactLabel:key];
    NSTextField *v = [self makeFactValue];
    if (outVal != NULL) *outVal = v;
    [row addSubview:k];
    [row addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [k.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:12.0],
        [k.widthAnchor constraintEqualToConstant:92.0],
        [k.topAnchor constraintEqualToAnchor:row.topAnchor constant:1.0],
        [v.leadingAnchor constraintEqualToAnchor:k.trailingAnchor constant:8.0],
        [v.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-14.0],
        [v.topAnchor constraintEqualToAnchor:row.topAnchor constant:1.0],
        [v.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-1.0],
    ]];
    return row;
}

- (void)buildUI {
    NSView *root = [[NSView alloc] initWithFrame:NSZeroRect];
    _window.contentView = root;

    // 1. Pinned Top Header (never covered or clipped by the scroll bar)
    NSView *hdr = [[NSView alloc] initWithFrame:NSZeroRect];
    hdr.translatesAutoresizingMaskIntoConstraints = NO;

    NSImageView *iconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
    iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.wantsLayer = YES;
    iconView.layer.cornerRadius = 5.0;
    iconView.layer.masksToBounds = YES;
    _headerIconView = iconView;

    NSTextField *titleFld = [NSTextField labelWithString:@""];
    titleFld.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightBold];
    titleFld.textColor = [NSColor labelColor];
    titleFld.lineBreakMode = NSLineBreakByTruncatingMiddle;
    titleFld.selectable = YES;
    titleFld.translatesAutoresizingMaskIntoConstraints = NO;
    [titleFld setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    _headerTitleField = titleFld;

    NSTextField *sizeFld = [NSTextField labelWithString:@""];
    sizeFld.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightSemibold];
    sizeFld.textColor = [NSColor labelColor];
    sizeFld.alignment = NSTextAlignmentRight;
    sizeFld.translatesAutoresizingMaskIntoConstraints = NO;
    [sizeFld setContentCompressionResistancePriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [sizeFld setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    _headerSizeField = sizeFld;

    NSTextField *modFld = [NSTextField labelWithString:@""];
    modFld.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
    modFld.textColor = [NSColor secondaryLabelColor];
    modFld.lineBreakMode = NSLineBreakByTruncatingTail;
    modFld.selectable = YES;
    modFld.translatesAutoresizingMaskIntoConstraints = NO;
    _headerModifiedField = modFld;

    [hdr addSubview:iconView];
    [hdr addSubview:titleFld];
    [hdr addSubview:sizeFld];
    [hdr addSubview:modFld];

    [NSLayoutConstraint activateConstraints:@[
        [iconView.leadingAnchor constraintEqualToAnchor:hdr.leadingAnchor constant:14.0],
        [iconView.topAnchor constraintEqualToAnchor:hdr.topAnchor constant:8.0],
        [iconView.widthAnchor constraintEqualToConstant:38.0],
        [iconView.heightAnchor constraintEqualToConstant:38.0],
        [iconView.bottomAnchor constraintEqualToAnchor:hdr.bottomAnchor constant:-8.0],

        [titleFld.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:10.0],
        [titleFld.topAnchor constraintEqualToAnchor:hdr.topAnchor constant:9.0],
        [sizeFld.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleFld.trailingAnchor constant:8.0],
        [sizeFld.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor constant:-14.0],
        [sizeFld.firstBaselineAnchor constraintEqualToAnchor:titleFld.firstBaselineAnchor],

        [modFld.leadingAnchor constraintEqualToAnchor:titleFld.leadingAnchor],
        [modFld.topAnchor constraintEqualToAnchor:titleFld.bottomAnchor constant:2.0],
        [modFld.trailingAnchor constraintEqualToAnchor:hdr.trailingAnchor constant:-14.0],
        [modFld.bottomAnchor constraintLessThanOrEqualToAnchor:hdr.bottomAnchor constant:-8.0],
    ]];

    NSBox *hdrSep = [[NSBox alloc] initWithFrame:NSZeroRect];
    hdrSep.boxType = NSBoxSeparator;
    hdrSep.translatesAutoresizingMaskIntoConstraints = NO;

    CpGetInfoScrollView *scroll = [[CpGetInfoScrollView alloc] initWithFrame:NSZeroRect];
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.drawsBackground = NO;
    scroll.borderType = NSNoBorder;
    scroll.autohidesScrollers = YES;
    scroll.scrollerStyle = NSScrollerStyleOverlay;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView = scroll;

    [root addSubview:hdr];
    [root addSubview:hdrSep];
    [root addSubview:scroll];

    CpGetInfoFlippedView *doc = [[CpGetInfoFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 310, 800)];
    doc.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = doc;

    NSStackView *stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 4.0;
    stack.detachesHiddenViews = YES;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    _rootStack = stack;
    [doc addSubview:stack];

    NSView *content = scroll.contentView;
    [NSLayoutConstraint activateConstraints:@[
        [hdr.topAnchor constraintEqualToAnchor:root.topAnchor],
        [hdr.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [hdr.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],

        [hdrSep.topAnchor constraintEqualToAnchor:hdr.bottomAnchor],
        [hdrSep.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [hdrSep.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [hdrSep.heightAnchor constraintEqualToConstant:1.0],

        [scroll.topAnchor constraintEqualToAnchor:hdrSep.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],

        [doc.topAnchor constraintEqualToAnchor:content.topAnchor],
        [doc.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [doc.widthAnchor constraintEqualToAnchor:content.widthAnchor],

        [stack.topAnchor constraintEqualToAnchor:doc.topAnchor constant:6.0],
        [stack.leadingAnchor constraintEqualToAnchor:doc.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:doc.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:doc.bottomAnchor constant:-12.0],
        [stack.widthAnchor constraintEqualToAnchor:doc.widthAnchor],
    ]];

    // 2. Tags box (Finder "Add Tags..." token bar)
    NSView *tagsBoxWrap = [[NSView alloc] initWithFrame:NSZeroRect];
    tagsBoxWrap.translatesAutoresizingMaskIntoConstraints = NO;
    CpGetInfoWellView *tagsWell = [[CpGetInfoWellView alloc] initWithFrame:NSZeroRect];
    tagsWell.translatesAutoresizingMaskIntoConstraints = NO;
    [tagsBoxWrap addSubview:tagsWell];

    NSStackView *tagsRows = [[NSStackView alloc] initWithFrame:NSZeroRect];
    tagsRows.orientation = NSUserInterfaceLayoutOrientationVertical;
    tagsRows.alignment = NSLayoutAttributeLeading;
    tagsRows.spacing = 4.0;
    tagsRows.translatesAutoresizingMaskIntoConstraints = NO;
    _tagsRowsStack = tagsRows;
    [tagsWell addSubview:tagsRows];

    NSTextField *tagInput = [[NSTextField alloc] initWithFrame:NSZeroRect];
    tagInput.placeholderString = @"Add Tags...";
    tagInput.bordered = NO;
    tagInput.drawsBackground = NO;
    tagInput.focusRingType = NSFocusRingTypeNone;
    tagInput.font = [NSFont systemFontOfSize:11.5];
    tagInput.target = self;
    tagInput.action = @selector(onTagInputSubmit:);
    tagInput.translatesAutoresizingMaskIntoConstraints = NO;
    _tagInputField = tagInput;
    [tagsWell addSubview:tagInput];

    NSButton *tagMenuBtn = [NSButton buttonWithTitle:@"+" target:self action:@selector(onOpenTagMenu:)];
    tagMenuBtn.bezelStyle = NSBezelStyleInline;
    tagMenuBtn.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    tagMenuBtn.toolTip = @"Choose a Finder tag";
    tagMenuBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [tagsWell addSubview:tagMenuBtn];

    [NSLayoutConstraint activateConstraints:@[
        [tagsWell.topAnchor constraintEqualToAnchor:tagsBoxWrap.topAnchor constant:4.0],
        [tagsWell.leadingAnchor constraintEqualToAnchor:tagsBoxWrap.leadingAnchor constant:12.0],
        [tagsWell.trailingAnchor constraintEqualToAnchor:tagsBoxWrap.trailingAnchor constant:-12.0],
        [tagsWell.bottomAnchor constraintEqualToAnchor:tagsBoxWrap.bottomAnchor constant:-4.0],

        [tagsRows.topAnchor constraintEqualToAnchor:tagsWell.topAnchor constant:4.0],
        [tagsRows.leadingAnchor constraintEqualToAnchor:tagsWell.leadingAnchor constant:6.0],
        [tagsRows.trailingAnchor constraintEqualToAnchor:tagMenuBtn.leadingAnchor constant:-4.0],

        [tagInput.topAnchor constraintEqualToAnchor:tagsRows.bottomAnchor constant:2.0],
        [tagInput.leadingAnchor constraintEqualToAnchor:tagsWell.leadingAnchor constant:6.0],
        [tagInput.trailingAnchor constraintEqualToAnchor:tagMenuBtn.leadingAnchor constant:-4.0],
        [tagInput.bottomAnchor constraintEqualToAnchor:tagsWell.bottomAnchor constant:-4.0],
        [tagInput.heightAnchor constraintGreaterThanOrEqualToConstant:18.0],

        [tagMenuBtn.trailingAnchor constraintEqualToAnchor:tagsWell.trailingAnchor constant:-5.0],
        [tagMenuBtn.bottomAnchor constraintEqualToAnchor:tagsWell.bottomAnchor constant:-4.0],
        [tagMenuBtn.widthAnchor constraintEqualToConstant:20.0],
        [tagMenuBtn.heightAnchor constraintEqualToConstant:18.0],
    ]];
    [stack addArrangedSubview:tagsBoxWrap];
    [tagsBoxWrap.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    // 3. General section
    NSStackView *genStack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    genStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    genStack.alignment = NSLayoutAttributeLeading;
    genStack.spacing = 3.0;
    genStack.detachesHiddenViews = YES;
    genStack.translatesAutoresizingMaskIntoConstraints = NO;

    NSTextField *kVal = nil, *sVal = nil, *wVal = nil, *cVal = nil, *mVal = nil, *oVal = nil, *vVal = nil;
    NSView *rKind = [self makeFactRowWithKey:@"Kind:" valueField:&kVal]; _genKindVal = kVal;
    NSView *rSize = [self makeFactRowWithKey:@"Size:" valueField:&sVal]; _genSizeVal = sVal;
    NSView *rWhere = [self makeFactRowWithKey:@"Where:" valueField:&wVal]; _genWhereVal = wVal;
    NSView *rCreated = [self makeFactRowWithKey:@"Created:" valueField:&cVal]; _genCreatedVal = cVal;
    NSView *rMod = [self makeFactRowWithKey:@"Modified:" valueField:&mVal]; _genModifiedVal = mVal;
    NSView *rOrig = [self makeFactRowWithKey:@"Original:" valueField:&oVal]; _genOriginalVal = oVal; _genOriginalRow = rOrig;
    NSView *rVer = [self makeFactRowWithKey:@"Version:" valueField:&vVal]; _genVersionVal = vVal; _genVersionRow = rVer;

    for (NSView *r in @[ rKind, rSize, rWhere, rCreated, rMod, rOrig, rVer ]) {
        [genStack addArrangedSubview:r];
        [r.widthAnchor constraintEqualToAnchor:genStack.widthAnchor].active = YES;
    }

    NSView *chkWrap = [[NSView alloc] initWithFrame:NSZeroRect];
    chkWrap.translatesAutoresizingMaskIntoConstraints = NO;
    NSButton *statChk = [NSButton checkboxWithTitle:@"Stationery pad" target:self action:@selector(onStationeryToggled:)];
    statChk.font = [NSFont systemFontOfSize:11.5];
    statChk.translatesAutoresizingMaskIntoConstraints = NO;
    _stationeryCheck = statChk;
    NSButton *lockChk = [NSButton checkboxWithTitle:@"Locked" target:self action:@selector(onLockedToggled:)];
    lockChk.font = [NSFont systemFontOfSize:11.5];
    lockChk.translatesAutoresizingMaskIntoConstraints = NO;
    _lockedCheck = lockChk;
    [chkWrap addSubview:statChk];
    [chkWrap addSubview:lockChk];
    [NSLayoutConstraint activateConstraints:@[
        [statChk.leadingAnchor constraintEqualToAnchor:chkWrap.leadingAnchor constant:112.0],
        [statChk.topAnchor constraintEqualToAnchor:chkWrap.topAnchor constant:4.0],
        [lockChk.leadingAnchor constraintEqualToAnchor:statChk.leadingAnchor],
        [lockChk.topAnchor constraintEqualToAnchor:statChk.bottomAnchor constant:4.0],
        [lockChk.bottomAnchor constraintEqualToAnchor:chkWrap.bottomAnchor constant:-2.0],
    ]];
    [genStack addArrangedSubview:chkWrap];
    [chkWrap.widthAnchor constraintEqualToAnchor:genStack.widthAnchor].active = YES;

    _generalSection = [[CpGetInfoSection alloc] initWithTitle:@"General:" content:genStack expanded:YES];
    [stack addArrangedSubview:_generalSection.containerView];
    [_generalSection.containerView.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    // 4. More Info section
    NSStackView *moreStack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    moreStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    moreStack.alignment = NSLayoutAttributeLeading;
    moreStack.spacing = 3.0;
    moreStack.translatesAutoresizingMaskIntoConstraints = NO;
    _moreInfoRowsStack = moreStack;
    _moreInfoSection = [[CpGetInfoSection alloc] initWithTitle:@"More Info:" content:moreStack expanded:YES];
    [stack addArrangedSubview:_moreInfoSection.containerView];
    [_moreInfoSection.containerView.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    // 5. Name & Extension section
    NSView *nameContent = [[NSView alloc] initWithFrame:NSZeroRect];
    nameContent.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *nameFld = [[NSTextField alloc] initWithFrame:NSZeroRect];
    nameFld.font = [NSFont systemFontOfSize:12.0];
    nameFld.bezelStyle = NSTextFieldRoundedBezel;
    nameFld.delegate = self;
    nameFld.target = self;
    nameFld.action = @selector(onNameCommit:);
    nameFld.translatesAutoresizingMaskIntoConstraints = NO;
    _nameField = nameFld;
    NSButton *hideExt = [NSButton checkboxWithTitle:@"Hide extension" target:self action:@selector(onHideExtToggled:)];
    hideExt.font = [NSFont systemFontOfSize:11.5];
    hideExt.translatesAutoresizingMaskIntoConstraints = NO;
    _hideExtCheck = hideExt;
    [nameContent addSubview:nameFld];
    [nameContent addSubview:hideExt];
    [NSLayoutConstraint activateConstraints:@[
        [nameFld.topAnchor constraintEqualToAnchor:nameContent.topAnchor constant:2.0],
        [nameFld.leadingAnchor constraintEqualToAnchor:nameContent.leadingAnchor constant:16.0],
        [nameFld.trailingAnchor constraintEqualToAnchor:nameContent.trailingAnchor constant:-14.0],
        [hideExt.topAnchor constraintEqualToAnchor:nameFld.bottomAnchor constant:6.0],
        [hideExt.leadingAnchor constraintEqualToAnchor:nameFld.leadingAnchor],
        [hideExt.bottomAnchor constraintEqualToAnchor:nameContent.bottomAnchor constant:-2.0],
    ]];
    _nameExtSection = [[CpGetInfoSection alloc] initWithTitle:@"Name & Extension:" content:nameContent expanded:YES];
    [stack addArrangedSubview:_nameExtSection.containerView];
    [_nameExtSection.containerView.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    // 6. Comments section
    NSView *commContent = [[NSView alloc] initWithFrame:NSZeroRect];
    commContent.translatesAutoresizingMaskIntoConstraints = NO;
    CpGetInfoWellView *commWell = [[CpGetInfoWellView alloc] initWithFrame:NSZeroRect];
    commWell.translatesAutoresizingMaskIntoConstraints = NO;
    CpGetInfoScrollView *commScroll = [[CpGetInfoScrollView alloc] initWithFrame:NSZeroRect];
    commScroll.hasVerticalScroller = YES;
    commScroll.drawsBackground = NO;
    commScroll.borderType = NSNoBorder;
    commScroll.autohidesScrollers = YES;
    commScroll.scrollerStyle = NSScrollerStyleOverlay;
    commScroll.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextView *commTV = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 260, 58)];
    commTV.richText = NO;
    commTV.font = [NSFont systemFontOfSize:11.5];
    commTV.textColor = [NSColor textColor];
    commTV.drawsBackground = NO;
    commTV.textContainerInset = NSMakeSize(4.0, 4.0);
    commTV.delegate = self;
    commTV.autoresizingMask = NSViewWidthSizable;
    commScroll.documentView = commTV;
    _commentsView = commTV;
    [commWell addSubview:commScroll];
    [commContent addSubview:commWell];
    [NSLayoutConstraint activateConstraints:@[
        [commWell.topAnchor constraintEqualToAnchor:commContent.topAnchor constant:2.0],
        [commWell.leadingAnchor constraintEqualToAnchor:commContent.leadingAnchor constant:14.0],
        [commWell.trailingAnchor constraintEqualToAnchor:commContent.trailingAnchor constant:-14.0],
        [commWell.heightAnchor constraintEqualToConstant:62.0],
        [commWell.bottomAnchor constraintEqualToAnchor:commContent.bottomAnchor constant:-2.0],

        [commScroll.topAnchor constraintEqualToAnchor:commWell.topAnchor constant:1.0],
        [commScroll.leadingAnchor constraintEqualToAnchor:commWell.leadingAnchor constant:1.0],
        [commScroll.trailingAnchor constraintEqualToAnchor:commWell.trailingAnchor constant:-1.0],
        [commScroll.bottomAnchor constraintEqualToAnchor:commWell.bottomAnchor constant:-1.0],
    ]];
    _commentsSection = [[CpGetInfoSection alloc] initWithTitle:@"Comments:" content:commContent expanded:YES];
    [stack addArrangedSubview:_commentsSection.containerView];
    [_commentsSection.containerView.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    // 7. Open with section
    NSView *owContent = [[NSView alloc] initWithFrame:NSZeroRect];
    owContent.translatesAutoresizingMaskIntoConstraints = NO;
    NSPopUpButton *owPop = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    owPop.font = [NSFont systemFontOfSize:12.0];
    owPop.target = self;
    owPop.action = @selector(onOpenWithChanged:);
    owPop.translatesAutoresizingMaskIntoConstraints = NO;
    _openWithPopup = owPop;
    NSTextField *owNote = [NSTextField wrappingLabelWithString:@"Use this application to open all documents like this one."];
    owNote.font = [NSFont systemFontOfSize:11.0];
    owNote.textColor = [NSColor secondaryLabelColor];
    owNote.translatesAutoresizingMaskIntoConstraints = NO;
    NSButton *changeAll = [NSButton buttonWithTitle:@"Change All…" target:self action:@selector(onChangeAllClicked:)];
    changeAll.bezelStyle = NSBezelStyleRounded;
    changeAll.font = [NSFont systemFontOfSize:11.5];
    changeAll.translatesAutoresizingMaskIntoConstraints = NO;
    _changeAllBtn = changeAll;
    [owContent addSubview:owPop];
    [owContent addSubview:owNote];
    [owContent addSubview:changeAll];
    [NSLayoutConstraint activateConstraints:@[
        [owPop.topAnchor constraintEqualToAnchor:owContent.topAnchor constant:2.0],
        [owPop.leadingAnchor constraintEqualToAnchor:owContent.leadingAnchor constant:16.0],
        [owPop.trailingAnchor constraintEqualToAnchor:owContent.trailingAnchor constant:-14.0],
        [owNote.topAnchor constraintEqualToAnchor:owPop.bottomAnchor constant:6.0],
        [owNote.leadingAnchor constraintEqualToAnchor:owPop.leadingAnchor],
        [owNote.trailingAnchor constraintEqualToAnchor:owPop.trailingAnchor],
        [changeAll.topAnchor constraintEqualToAnchor:owNote.bottomAnchor constant:6.0],
        [changeAll.leadingAnchor constraintEqualToAnchor:owPop.leadingAnchor],
        [changeAll.trailingAnchor constraintEqualToAnchor:owPop.trailingAnchor],
        [changeAll.bottomAnchor constraintEqualToAnchor:owContent.bottomAnchor constant:-2.0],
    ]];
    _openWithSection = [[CpGetInfoSection alloc] initWithTitle:@"Open with:" content:owContent expanded:YES];
    [stack addArrangedSubview:_openWithSection.containerView];
    [_openWithSection.containerView.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    // 8. Preview section
    NSView *prevContent = [[NSView alloc] initWithFrame:NSZeroRect];
    prevContent.translatesAutoresizingMaskIntoConstraints = NO;
    NSImageView *prevImg = [[NSImageView alloc] initWithFrame:NSZeroRect];
    prevImg.imageScaling = NSImageScaleProportionallyUpOrDown;
    prevImg.translatesAutoresizingMaskIntoConstraints = NO;
    _previewImageView = prevImg;
    [prevContent addSubview:prevImg];
    NSLayoutConstraint *ph = [prevImg.heightAnchor constraintEqualToConstant:160.0];
    _previewHeightConstraint = ph;
    [NSLayoutConstraint activateConstraints:@[
        [prevImg.topAnchor constraintEqualToAnchor:prevContent.topAnchor constant:4.0],
        [prevImg.centerXAnchor constraintEqualToAnchor:prevContent.centerXAnchor],
        [prevImg.leadingAnchor constraintGreaterThanOrEqualToAnchor:prevContent.leadingAnchor constant:14.0],
        [prevImg.trailingAnchor constraintLessThanOrEqualToAnchor:prevContent.trailingAnchor constant:-14.0],
        ph,
        [prevImg.bottomAnchor constraintEqualToAnchor:prevContent.bottomAnchor constant:-4.0],
    ]];
    _previewSection = [[CpGetInfoSection alloc] initWithTitle:@"Preview:" content:prevContent expanded:YES];
    [stack addArrangedSubview:_previewSection.containerView];
    [_previewSection.containerView.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    // 9. Sharing & Permissions section
    NSView *permContent = [[NSView alloc] initWithFrame:NSZeroRect];
    permContent.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *permSummary = [NSTextField labelWithString:@"You can read and write"];
    permSummary.font = [NSFont systemFontOfSize:11.5];
    permSummary.textColor = [NSColor labelColor];
    permSummary.translatesAutoresizingMaskIntoConstraints = NO;
    _permsSummaryField = permSummary;

    CpGetInfoScrollView *permScroll = [[CpGetInfoScrollView alloc] initWithFrame:NSZeroRect];
    permScroll.borderType = NSBezelBorder;
    permScroll.hasVerticalScroller = NO;
    permScroll.autohidesScrollers = YES;
    permScroll.scrollerStyle = NSScrollerStyleOverlay;
    permScroll.translatesAutoresizingMaskIntoConstraints = NO;

    NSTableView *tbl = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 280, 96)];
    tbl.rowHeight = 22.0;
    tbl.intercellSpacing = NSMakeSize(6.0, 2.0);
    tbl.usesAlternatingRowBackgroundColors = NO;
    tbl.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    tbl.dataSource = self;
    tbl.delegate = self;

    NSTableColumn *colName = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    colName.title = @"Name";
    colName.width = 148.0;
    [tbl addTableColumn:colName];

    NSTableColumn *colPriv = [[NSTableColumn alloc] initWithIdentifier:@"priv"];
    colPriv.title = @"Privilege";
    colPriv.width = 122.0;
    [tbl addTableColumn:colPriv];

    permScroll.documentView = tbl;
    _permsTable = tbl;

    NSButton *lockBtn = [[NSButton alloc] initWithFrame:NSZeroRect];
    lockBtn.bordered = NO;
    lockBtn.bezelStyle = NSBezelStyleInline;
    lockBtn.target = self;
    lockBtn.action = @selector(onPermsLockClicked:);
    lockBtn.translatesAutoresizingMaskIntoConstraints = NO;
    _permsLockBtn = lockBtn;

    [permContent addSubview:permSummary];
    [permContent addSubview:permScroll];
    [permContent addSubview:lockBtn];
    [NSLayoutConstraint activateConstraints:@[
        [permSummary.topAnchor constraintEqualToAnchor:permContent.topAnchor constant:2.0],
        [permSummary.leadingAnchor constraintEqualToAnchor:permContent.leadingAnchor constant:14.0],
        [permSummary.trailingAnchor constraintEqualToAnchor:permContent.trailingAnchor constant:-14.0],

        [permScroll.topAnchor constraintEqualToAnchor:permSummary.bottomAnchor constant:6.0],
        [permScroll.leadingAnchor constraintEqualToAnchor:permContent.leadingAnchor constant:14.0],
        [permScroll.trailingAnchor constraintEqualToAnchor:permContent.trailingAnchor constant:-14.0],
        [permScroll.heightAnchor constraintEqualToConstant:92.0],

        [lockBtn.topAnchor constraintEqualToAnchor:permScroll.bottomAnchor constant:5.0],
        [lockBtn.trailingAnchor constraintEqualToAnchor:permScroll.trailingAnchor],
        [lockBtn.widthAnchor constraintEqualToConstant:22.0],
        [lockBtn.heightAnchor constraintEqualToConstant:22.0],
        [lockBtn.bottomAnchor constraintEqualToAnchor:permContent.bottomAnchor constant:-2.0],
    ]];
    _permsSection = [[CpGetInfoSection alloc] initWithTitle:@"Sharing & Permissions:" content:permContent expanded:YES];
    [stack addArrangedSubview:_permsSection.containerView];
    [_permsSection.containerView.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
}

- (void)reloadTagsUI {
    for (NSView *sub in [[_tagsRowsStack arrangedSubviews] copy]) {
        [_tagsRowsStack removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }
    if (_currentTags.count == 0) {
        _tagsRowsStack.hidden = YES;
        return;
    }
    _tagsRowsStack.hidden = NO;
    NSStackView *row = nil;
    CGFloat rowWidth = 0.0;
    for (NSUInteger i = 0; i < _currentTags.count; i++) {
        NSDictionary *td = _currentTags[i];
        NSString *name = td[@"name"] ?: @"";
        int32_t color = [td[@"color"] intValue];
        CGFloat estW = MIN(160.0, MAX(54.0, [name sizeWithAttributes:@{ NSFontAttributeName: [NSFont systemFontOfSize:11.0] }].width + 38.0));
        if (row == nil || rowWidth + estW > 246.0) {
            row = [[NSStackView alloc] initWithFrame:NSZeroRect];
            row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
            row.alignment = NSLayoutAttributeCenterY;
            row.spacing = 4.0;
            row.translatesAutoresizingMaskIntoConstraints = NO;
            [_tagsRowsStack addArrangedSubview:row];
            rowWidth = 0.0;
        }
        CpGetInfoTagPillView *pill = [[CpGetInfoTagPillView alloc] initWithFrame:NSZeroRect];
        pill.translatesAutoresizingMaskIntoConstraints = NO;

        NSImageView *dot = [[NSImageView alloc] initWithFrame:NSZeroRect];
        dot.image = getinfo_tag_dot_image(color, 10.0);
        dot.translatesAutoresizingMaskIntoConstraints = NO;

        NSTextField *tl = [NSTextField labelWithString:name];
        tl.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
        tl.lineBreakMode = NSLineBreakByTruncatingTail;
        tl.translatesAutoresizingMaskIntoConstraints = NO;
        [tl setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];

        NSButton *rm = [NSButton buttonWithTitle:@"×" target:self action:@selector(onRemoveTagPill:)];
        rm.tag = (NSInteger)i;
        rm.bordered = NO;
        rm.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
        rm.translatesAutoresizingMaskIntoConstraints = NO;

        [pill addSubview:dot];
        [pill addSubview:tl];
        [pill addSubview:rm];
        [NSLayoutConstraint activateConstraints:@[
            [pill.heightAnchor constraintEqualToConstant:18.0],
            [dot.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:5.0],
            [dot.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
            [dot.widthAnchor constraintEqualToConstant:10.0],
            [dot.heightAnchor constraintEqualToConstant:10.0],
            [tl.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:4.0],
            [tl.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
            [rm.leadingAnchor constraintEqualToAnchor:tl.trailingAnchor constant:2.0],
            [rm.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-4.0],
            [rm.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
            [rm.widthAnchor constraintEqualToConstant:13.0],
        ]];
        [row addArrangedSubview:pill];
        rowWidth += estW + 4.0;
    }
}

- (void)addTagNamed:(NSString *)rawName color:(int32_t)colorOverride {
    NSString *clean = [rawName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (clean.length == 0) return;
    for (NSDictionary *td in _currentTags) {
        if ([td[@"name"] caseInsensitiveCompare:clean] == NSOrderedSame) {
            return;
        }
    }
    int32_t col = (colorOverride >= 0 && colorOverride <= 7) ? colorOverride : getinfo_default_tag_color(clean);
    [_currentTags addObject:@{ @"name": clean, @"color": @(col) }];
    if (getinfo_write_tags(_path, _currentTags)) {
        [self reloadTagsUI];
        [self notifyTagsChanged];
    }
}

- (void)notifyTagsChanged {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSDictionary *td in _currentTags) {
        if ([td[@"name"] isKindOfClass:[NSString class]]) [names addObject:td[@"name"]];
    }
    getinfo_enqueue(GETINFO_EVT_TAGS_CHANGED, [NSString stringWithFormat:@"%@\t%@",
        getinfo_clean_tsv(_path), getinfo_clean_tsv([names componentsJoinedByString:@","])]);
}

- (void)onTagInputSubmit:(id)sender {
    (void)sender;
    NSString *raw = _tagInputField.stringValue ?: @"";
    _tagInputField.stringValue = @"";
    for (NSString *part in [raw componentsSeparatedByString:@","]) {
        [self addTagNamed:part color:-1];
    }
}

- (void)onRemoveTagPill:(NSButton *)sender {
    NSInteger idx = sender.tag;
    if (idx < 0 || (NSUInteger)idx >= _currentTags.count) return;
    [_currentTags removeObjectAtIndex:(NSUInteger)idx];
    if (getinfo_write_tags(_path, _currentTags)) {
        [self reloadTagsUI];
        [self notifyTagsChanged];
    }
}

- (void)onOpenTagMenu:(NSButton *)sender {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Tags"];
    NSArray<NSDictionary *> *choices = (g_getinfo_tag_registry.count > 0)
        ? g_getinfo_tag_registry
        : @[
            @{ @"name": @"Red", @"color": @(6) },
            @{ @"name": @"Orange", @"color": @(7) },
            @{ @"name": @"Yellow", @"color": @(5) },
            @{ @"name": @"Green", @"color": @(2) },
            @{ @"name": @"Blue", @"color": @(4) },
            @{ @"name": @"Purple", @"color": @(3) },
            @{ @"name": @"Gray", @"color": @(1) },
        ];
    for (NSDictionary *td in choices) {
        NSString *name = [td[@"name"] isKindOfClass:[NSString class]] ? td[@"name"] : @"";
        int32_t c = [td[@"color"] intValue];
        if (name.length == 0) continue;
        BOOL has = NO;
        for (NSDictionary *cur in _currentTags) {
            if ([cur[@"name"] caseInsensitiveCompare:name] == NSOrderedSame) {
                has = YES;
                break;
            }
        }
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:name action:@selector(onPickRegistryTag:) keyEquivalent:@""];
        it.target = self;
        it.image = getinfo_tag_dot_image(c, 12.0);
        it.state = has ? NSControlStateValueOn : NSControlStateValueOff;
        it.representedObject = @{ @"name": name, @"color": @(c) };
        [menu addItem:it];
    }
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, sender.bounds.size.height + 2.0) inView:sender];
}

- (void)onPickRegistryTag:(NSMenuItem *)sender {
    NSDictionary *rep = [sender.representedObject isKindOfClass:[NSDictionary class]] ? sender.representedObject : nil;
    if (rep == nil) return;
    NSString *name = rep[@"name"] ?: @"";
    int32_t c = [rep[@"color"] intValue];
    NSInteger existingIdx = -1;
    for (NSUInteger i = 0; i < _currentTags.count; i++) {
        if ([_currentTags[i][@"name"] caseInsensitiveCompare:name] == NSOrderedSame) {
            existingIdx = (NSInteger)i;
            break;
        }
    }
    if (existingIdx >= 0) {
        [_currentTags removeObjectAtIndex:(NSUInteger)existingIdx];
        if (getinfo_write_tags(_path, _currentTags)) {
            [self reloadTagsUI];
            [self notifyTagsChanged];
        }
    } else {
        [self addTagNamed:name color:c];
    }
}

- (void)addMoreInfoRowKey:(NSString *)key value:(NSString *)val {
    if (val == nil || val.length == 0) return;
    NSTextField *vFld = nil;
    NSView *r = [self makeFactRowWithKey:key valueField:&vFld];
    vFld.stringValue = val;
    [_moreInfoRowsStack addArrangedSubview:r];
    [r.widthAnchor constraintEqualToAnchor:_moreInfoRowsStack.widthAnchor].active = YES;
}

- (void)reloadAllFromDisk {
    _syncingUI = YES;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *url = [NSURL fileURLWithPath:_path];
    struct stat lst;
    BOOL exists = (lstat(_path.fileSystemRepresentation, &lst) == 0);
    if (!exists) {
        _syncingUI = NO;
        [_window close];
        return;
    }

    BOOL isSymlink = S_ISLNK(lst.st_mode);
    BOOL isDataless = (lst.st_flags & SF_DATALESS) != 0;
    BOOL isLocked = (lst.st_flags & UF_IMMUTABLE) != 0;

    NSURL *statURL = isSymlink ? url : ([url URLByResolvingSymlinksInPath] ?: url);
    NSArray<NSURLResourceKey> *keys = @[
        NSURLIsDirectoryKey,
        NSURLIsPackageKey,
        NSURLIsApplicationKey,
        NSURLIsSymbolicLinkKey,
        NSURLIsAliasFileKey,
        NSURLLocalizedTypeDescriptionKey,
        NSURLCreationDateKey,
        NSURLContentModificationDateKey,
        NSURLContentAccessDateKey,
        NSURLFileSizeKey,
        NSURLFileAllocatedSizeKey,
        NSURLTotalFileSizeKey,
        NSURLTotalFileAllocatedSizeKey,
        NSURLHasHiddenExtensionKey,
        NSURLIsWritableKey,
    ];
    NSDictionary<NSURLResourceKey, id> *rv = [statURL resourceValuesForKeys:keys error:nil] ?: @{};
    BOOL isApp = [rv[NSURLIsApplicationKey] boolValue];
    BOOL isPkg = isApp || [rv[NSURLIsPackageKey] boolValue];
    BOOL isRawDir = [rv[NSURLIsDirectoryKey] boolValue];
    BOOL isPlainDir = isRawDir && !isPkg && !isSymlink;
    BOOL isAlias = [rv[NSURLIsAliasFileKey] boolValue];

    NSString *baseName = [_path lastPathComponent] ?: _path;
    NSString *dispName = [fm displayNameAtPath:_path];
    if (dispName.length == 0) dispName = baseName;

    _window.representedURL = url;
    _window.title = [NSString stringWithFormat:@"%@ Info", dispName];

    NSImage *baseIcon = [[NSWorkspace sharedWorkspace] iconForFile:_path];
    baseIcon.size = NSMakeSize(38.0, 38.0);
    _headerIconView.image = baseIcon;
    _headerTitleField.stringValue = baseName;

    NSDate *modDate = rv[NSURLContentModificationDateKey];
    NSDate *creDate = rv[NSURLCreationDateKey];
    NSString *modStr = getinfo_format_date(modDate);
    NSString *creStr = getinfo_format_date(creDate);
    _headerModifiedField.stringValue = [NSString stringWithFormat:@"Modified: %@", modStr];

    NSString *kindStr = rv[NSURLLocalizedTypeDescriptionKey];
    if (kindStr.length == 0) {
        if (isSymlink) kindStr = @"Symbolic Link";
        else if (isAlias) kindStr = @"Alias";
        else if (isApp) kindStr = @"Application";
        else if (isPlainDir) kindStr = @"Folder";
        else kindStr = @"Document";
    }
    _genKindVal.stringValue = kindStr;
    _genWhereVal.stringValue = getinfo_friendly_where(_path);
    _genCreatedVal.stringValue = creStr;
    _genModifiedVal.stringValue = modStr;

    // Original path for symlinks/aliases
    NSString *origTarget = nil;
    if (isSymlink) {
        origTarget = [fm destinationOfSymbolicLinkAtPath:_path error:nil];
    } else if (isAlias) {
        NSURL *resolved = [NSURL URLByResolvingAliasFileAtURL:url options:NSURLBookmarkResolutionWithoutUI error:nil];
        if (resolved != nil && resolved.path.length > 0 && ![resolved.path isEqualToString:_path]) {
            origTarget = resolved.path;
        }
    }
    if (origTarget.length > 0) {
        _genOriginalRow.hidden = NO;
        _genOriginalVal.stringValue = origTarget;
    } else {
        _genOriginalRow.hidden = YES;
    }

    // Version for bundles/apps
    NSString *bundleVer = nil;
    if (isPkg) {
        NSBundle *b = [NSBundle bundleWithPath:_path];
        NSString *sv = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        NSString *bv = [b objectForInfoDictionaryKey:@"CFBundleVersion"];
        if (sv.length > 0 && bv.length > 0 && ![sv isEqualToString:bv]) {
            bundleVer = [NSString stringWithFormat:@"%@ (%@)", sv, bv];
        } else if (sv.length > 0) {
            bundleVer = sv;
        } else if (bv.length > 0) {
            bundleVer = bv;
        }
    }
    if (bundleVer.length > 0) {
        _genVersionRow.hidden = NO;
        _genVersionVal.stringValue = bundleVer;
    } else {
        _genVersionRow.hidden = YES;
    }

    // Size + async recursive size calculation for folders & packages
    uint64_t myToken = atomic_fetch_add(&_calcSeq, 1) + 1;
    if (!isRawDir || isSymlink) {
        uint64_t logicalBytes = (uint64_t)MAX((off_t)0, lst.st_size);
        if (rv[NSURLTotalFileSizeKey] != nil) {
            logicalBytes = [rv[NSURLTotalFileSizeKey] unsignedLongLongValue];
        }
        uint64_t diskBytes = (uint64_t)MAX((blkcnt_t)0, lst.st_blocks) * 512ull;
        if (rv[NSURLTotalFileAllocatedSizeKey] != nil) {
            diskBytes = [rv[NSURLTotalFileAllocatedSizeKey] unsignedLongLongValue];
        }
        NSString *shortSz = isDataless ? @"Zero bytes (iCloud)" : getinfo_format_bytes_short(logicalBytes);
        _headerSizeField.stringValue = isDataless ? @"iCloud" : getinfo_format_bytes_short(logicalBytes);
        if (isDataless) {
            _genSizeVal.stringValue = [NSString stringWithFormat:@"%@ bytes (Zero bytes on disk — in iCloud)",
                getinfo_format_decimal(logicalBytes)];
        } else {
            _genSizeVal.stringValue = [NSString stringWithFormat:@"%@ bytes (%@ on disk)",
                getinfo_format_decimal(logicalBytes), getinfo_format_bytes_short(diskBytes)];
        }
        (void)shortSz;
    } else {
        _headerSizeField.stringValue = @"--";
        _genSizeVal.stringValue = @"Calculating size…";
        NSString *calcPath = [_path copy];
        __weak CpGetInfoController *weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            uint64_t totalLogical = 0;
            uint64_t totalDisk = 0;
            uint64_t itemCount = 0;
            char *paths_argv[2] = { (char *)calcPath.fileSystemRepresentation, NULL };
            if (paths_argv[0] != NULL) {
                FTS *fts = fts_open(paths_argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
                if (fts != NULL) {
                    FTSENT *ent = NULL;
                    while ((ent = fts_read(fts)) != NULL) {
                        if (weakSelf == nil || weakSelf.calcToken != myToken) break;
                        if (ent->fts_level == 0) continue;
                        if (ent->fts_info == FTS_D && ent->fts_statp != NULL && (ent->fts_statp->st_flags & SF_DATALESS) != 0) {
                            itemCount += 1;
                            fts_set(fts, ent, FTS_SKIP);
                            continue;
                        }
                        if (ent->fts_info == FTS_D || ent->fts_info == FTS_F || ent->fts_info == FTS_SL || ent->fts_info == FTS_SLNONE) {
                            itemCount += 1;
                            if (ent->fts_statp != NULL) {
                                BOOL entDataless = (ent->fts_statp->st_flags & SF_DATALESS) != 0;
                                if (!entDataless && S_ISREG(ent->fts_statp->st_mode)) {
                                    totalLogical += (uint64_t)MAX((off_t)0, ent->fts_statp->st_size);
                                    totalDisk += (uint64_t)MAX((blkcnt_t)0, ent->fts_statp->st_blocks) * 512ull;
                                }
                            }
                        }
                    }
                    fts_close(fts);
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                CpGetInfoController *strongSelf = weakSelf;
                if (strongSelf == nil || strongSelf.calcToken != myToken) return;
                strongSelf.headerSizeField.stringValue = getinfo_format_bytes_short(totalLogical);
                strongSelf.genSizeVal.stringValue = [NSString stringWithFormat:@"%@ bytes (%@ on disk) for %@ %@",
                    getinfo_format_decimal(totalLogical),
                    getinfo_format_bytes_short(totalDisk),
                    getinfo_format_decimal(itemCount),
                    itemCount == 1 ? @"item" : @"items"];
            });
        });
    }

    // Checkboxes
    _isOwner = (geteuid() == lst.st_uid || geteuid() == 0);
    _isSymlinkItem = isSymlink;
    if (isSymlink) _permsUnlocked = NO;
    _stationeryCheck.hidden = isPlainDir || isSymlink;
    _stationeryCheck.state = (!isPlainDir && !isSymlink && getinfo_read_stationery(_path)) ? NSControlStateValueOn : NSControlStateValueOff;
    _stationeryCheck.enabled = _isOwner && !isPlainDir && !isSymlink && !isLocked;
    _lockedCheck.state = isLocked ? NSControlStateValueOn : NSControlStateValueOff;
    _lockedCheck.enabled = _isOwner && !isSymlink;

    // Tags
    [_currentTags setArray:getinfo_read_tags(_path)];
    [self reloadTagsUI];

    // More Info (MDItem + ImageIO/CGPDF fallbacks without downloading iCloud files)
    for (NSView *sub in [[_moreInfoRowsStack arrangedSubviews] copy]) {
        [_moreInfoRowsStack removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }
    NSDate *lastUsed = nil;
    NSNumber *pxW = nil, *pxH = nil, *hasAlpha = nil, *pageCnt = nil, *durSec = nil;
    NSString *colorSpace = nil, *profileName = nil, *descText = nil;
    NSArray *whereFroms = nil, *authors = nil, *codecs = nil;

    MDItemRef mdItem = MDItemCreateWithURL(kCFAllocatorDefault, (__bridge CFURLRef)url);
    if (mdItem != NULL) {
        id vLast = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemLastUsedDate));
        if ([vLast isKindOfClass:[NSDate class]]) lastUsed = (NSDate *)vLast;

        id vWhere = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemWhereFroms));
        if ([vWhere isKindOfClass:[NSArray class]]) whereFroms = (NSArray *)vWhere;

        id vW = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemPixelWidth));
        if ([vW isKindOfClass:[NSNumber class]]) pxW = (NSNumber *)vW;
        id vH = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemPixelHeight));
        if ([vH isKindOfClass:[NSNumber class]]) pxH = (NSNumber *)vH;

        id vCS = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemColorSpace));
        if ([vCS isKindOfClass:[NSString class]]) colorSpace = (NSString *)vCS;
        id vProf = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemProfileName));
        if ([vProf isKindOfClass:[NSString class]]) profileName = (NSString *)vProf;
        id vAlpha = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemHasAlphaChannel));
        if ([vAlpha isKindOfClass:[NSNumber class]]) hasAlpha = (NSNumber *)vAlpha;

        id vDesc = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemDescription));
        if (![vDesc isKindOfClass:[NSString class]] || ((NSString *)vDesc).length == 0) {
            vDesc = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemTitle));
        }
        if ([vDesc isKindOfClass:[NSString class]]) descText = (NSString *)vDesc;

        id vPages = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemNumberOfPages));
        if ([vPages isKindOfClass:[NSNumber class]]) pageCnt = (NSNumber *)vPages;

        id vDur = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemDurationSeconds));
        if ([vDur isKindOfClass:[NSNumber class]]) durSec = (NSNumber *)vDur;

        id vAuth = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemAuthors));
        if ([vAuth isKindOfClass:[NSArray class]]) authors = (NSArray *)vAuth;

        id vCodecs = CFBridgingRelease(MDItemCopyAttribute(mdItem, kMDItemCodecs));
        if ([vCodecs isKindOfClass:[NSArray class]]) codecs = (NSArray *)vCodecs;

        CFRelease(mdItem);
    }

    if (!isDataless && !isRawDir && !isSymlink) {
        NSString *ext = [_path pathExtension].lowercaseString;
        if (pxW == nil || pxH == nil || colorSpace == nil) {
            CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
            if (src != NULL) {
                NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
                if ([props isKindOfClass:[NSDictionary class]]) {
                    if (pxW == nil && [props[(id)kCGImagePropertyPixelWidth] isKindOfClass:[NSNumber class]]) {
                        pxW = props[(id)kCGImagePropertyPixelWidth];
                    }
                    if (pxH == nil && [props[(id)kCGImagePropertyPixelHeight] isKindOfClass:[NSNumber class]]) {
                        pxH = props[(id)kCGImagePropertyPixelHeight];
                    }
                    if (colorSpace == nil && [props[(id)kCGImagePropertyColorModel] isKindOfClass:[NSString class]]) {
                        colorSpace = props[(id)kCGImagePropertyColorModel];
                    }
                    if (profileName == nil && [props[(id)kCGImagePropertyProfileName] isKindOfClass:[NSString class]]) {
                        profileName = props[(id)kCGImagePropertyProfileName];
                    }
                    if (hasAlpha == nil && [props[(id)kCGImagePropertyHasAlpha] isKindOfClass:[NSNumber class]]) {
                        hasAlpha = props[(id)kCGImagePropertyHasAlpha];
                    }
                }
                CFRelease(src);
            }
        }
        if (pageCnt == nil && [ext isEqualToString:@"pdf"]) {
            CGPDFDocumentRef pdf = CGPDFDocumentCreateWithURL((__bridge CFURLRef)url);
            if (pdf != NULL) {
                size_t pages = CGPDFDocumentGetNumberOfPages(pdf);
                if (pages > 0) pageCnt = @(pages);
                CGPDFDocumentRelease(pdf);
            }
        }
    }
    if (lastUsed == nil && [rv[NSURLContentAccessDateKey] isKindOfClass:[NSDate class]]) {
        lastUsed = rv[NSURLContentAccessDateKey];
    }

    if (lastUsed != nil) [self addMoreInfoRowKey:@"Last opened:" value:getinfo_format_date(lastUsed)];
    if (pxW != nil && pxH != nil && [pxW intValue] > 0 && [pxH intValue] > 0) {
        [self addMoreInfoRowKey:@"Dimensions:" value:[NSString stringWithFormat:@"%d × %d", [pxW intValue], [pxH intValue]]];
    }
    if (pageCnt != nil && [pageCnt intValue] > 0) {
        [self addMoreInfoRowKey:@"Pages:" value:[NSString stringWithFormat:@"%d", [pageCnt intValue]]];
    }
    if (colorSpace.length > 0) [self addMoreInfoRowKey:@"Color space:" value:colorSpace];
    if (profileName.length > 0) [self addMoreInfoRowKey:@"Color profile:" value:profileName];
    if (descText.length > 0) [self addMoreInfoRowKey:@"Description:" value:descText];
    if (hasAlpha != nil) [self addMoreInfoRowKey:@"Alpha channel:" value:[hasAlpha boolValue] ? @"Yes" : @"No"];
    if (durSec != nil && [durSec doubleValue] > 0.0) {
        NSString *ds = getinfo_format_duration([durSec doubleValue]);
        if (ds.length > 0) [self addMoreInfoRowKey:@"Duration:" value:ds];
    }
    if (authors.count > 0) [self addMoreInfoRowKey:@"Authors:" value:[authors componentsJoinedByString:@", "]];
    if (codecs.count > 0) [self addMoreInfoRowKey:@"Codecs:" value:[codecs componentsJoinedByString:@", "]];
    if (whereFroms.count > 0) {
        NSMutableArray<NSString *> *wfStrs = [NSMutableArray array];
        for (id it in whereFroms) {
            if ([it isKindOfClass:[NSString class]] && ((NSString *)it).length > 0) [wfStrs addObject:(NSString *)it];
        }
        if (wfStrs.count > 0) [self addMoreInfoRowKey:@"Where from:" value:[wfStrs componentsJoinedByString:@"\n"]];
    }
    _moreInfoSection.containerView.hidden = (_moreInfoRowsStack.arrangedSubviews.count == 0);

    // Name & Extension
    _nameField.stringValue = baseName;
    _nameField.enabled = _isOwner && !isLocked && ![_path isEqualToString:@"/"];
    BOOL extHidden = [rv[NSURLHasHiddenExtensionKey] boolValue];
    _hideExtCheck.state = extHidden ? NSControlStateValueOn : NSControlStateValueOff;
    _hideExtCheck.enabled = _isOwner && !isPlainDir && !isLocked && baseName.pathExtension.length > 0;

    // Comments
    _savedComment = getinfo_read_comment(_path);
    _commentsView.string = _savedComment ?: @"";
    _commentsView.editable = _isOwner && !isLocked;

    // Open with (only files/non-plain-dirs)
    if (isPlainDir) {
        _openWithSection.containerView.hidden = YES;
    } else {
        _openWithSection.containerView.hidden = NO;
        [self reloadOpenWithMenuForURL:url locked:isLocked];
    }

    // Preview
    NSImage *fallbackIcon = [[NSWorkspace sharedWorkspace] iconForFile:_path];
    fallbackIcon.size = NSMakeSize(112.0, 112.0);
    _previewImageView.image = fallbackIcon;
    _previewHeightConstraint.constant = 112.0;

    if (!isDataless && !isPlainDir && !isSymlink) {
        if (@available(macOS 10.15, *)) {
            CGFloat scale = _window.backingScaleFactor > 0.0 ? _window.backingScaleFactor : 2.0;
            QLThumbnailGenerationRequest *req = [[QLThumbnailGenerationRequest alloc]
                initWithFileAtURL:url
                             size:NSMakeSize(260.0, 210.0)
                            scale:scale
              representationTypes:(QLThumbnailGenerationRequestRepresentationTypeThumbnail | QLThumbnailGenerationRequestRepresentationTypeIcon)];
            NSString *expectedPath = [_path copy];
            __weak CpGetInfoController *weakSelf = self;
            [[QLThumbnailGenerator sharedGenerator] generateBestRepresentationForRequest:req completionHandler:^(QLThumbnailRepresentation * _Nullable rep, NSError * _Nullable err) {
                (void)err;
                if (rep == nil || rep.NSImage == nil) return;
                NSImage *img = rep.NSImage;
                dispatch_async(dispatch_get_main_queue(), ^{
                    CpGetInfoController *strongSelf = weakSelf;
                    if (strongSelf == nil || ![strongSelf.path isEqualToString:expectedPath]) return;
                    NSSize sz = img.size;
                    CGFloat dispH = 112.0;
                    if (rep.type == QLThumbnailRepresentationTypeThumbnail && sz.width > 1.0 && sz.height > 1.0) {
                        CGFloat maxW = 264.0;
                        CGFloat maxH = 210.0;
                        CGFloat s = MIN(maxW / sz.width, maxH / sz.height);
                        dispH = MAX(72.0, MIN(maxH, sz.height * s));
                        // Also show thumbnail in the small header icon just like Finder!
                        NSImage *hdrThumb = [img copy];
                        hdrThumb.size = NSMakeSize(38.0, 38.0);
                        strongSelf.headerIconView.image = hdrThumb;
                    }
                    strongSelf.previewImageView.image = img;
                    strongSelf.previewHeightConstraint.constant = dispH;
                });
            }];
        }
    }

    // Sharing & Permissions
    [self reloadPermissionsFromStat:&lst];
    _syncingUI = NO;
}

- (void)reloadOpenWithMenuForURL:(NSURL *)url locked:(BOOL)isLocked {
    [_openWithPopup removeAllItems];
    NSWorkspace *ws = [NSWorkspace sharedWorkspace];
    NSURL *defApp = [ws URLForApplicationToOpenURL:url];
    NSArray<NSURL *> *allApps = [ws URLsForApplicationsToOpenURL:url] ?: @[];

    NSMutableArray<NSURL *> *unique = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    if (defApp != nil && defApp.path.length > 0) {
        [seen addObject:defApp.path];
        [unique addObject:defApp];
    }
    NSArray<NSURL *> *sorted = [allApps sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent localizedCaseInsensitiveCompare:b.lastPathComponent];
    }];
    for (NSURL *appURL in sorted) {
        if (appURL.path.length > 0 && ![seen containsObject:appURL.path]) {
            [seen addObject:appURL.path];
            [unique addObject:appURL];
        }
    }

    if (unique.count == 0) {
        NSMenuItem *noneItem = [[NSMenuItem alloc] initWithTitle:@"None" action:nil keyEquivalent:@""];
        [_openWithPopup.menu addItem:noneItem];
        _selectedOpenWithAppURL = nil;
        _openWithPopup.enabled = NO;
        _changeAllBtn.enabled = NO;
        return;
    }

    for (NSUInteger i = 0; i < unique.count; i++) {
        NSURL *appURL = unique[i];
        NSString *appName = [[NSFileManager defaultManager] displayNameAtPath:appURL.path] ?: appURL.lastPathComponent;
        if ([appName hasSuffix:@".app"] && appName.length > 4) {
            appName = [appName substringToIndex:appName.length - 4];
        }
        BOOL isDef = (defApp != nil && [appURL.path isEqualToString:defApp.path]);
        NSString *title = isDef ? [NSString stringWithFormat:@"%@ (default)", appName] : appName;
        NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
        NSImage *ic = [ws iconForFile:appURL.path];
        ic.size = NSMakeSize(16.0, 16.0);
        mi.image = ic;
        mi.representedObject = appURL;
        [_openWithPopup.menu addItem:mi];
        if (i == 0 && defApp != nil) {
            [_openWithPopup.menu addItem:[NSMenuItem separatorItem]];
        }
    }
    [_openWithPopup.menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *other = [[NSMenuItem alloc] initWithTitle:@"Other…" action:nil keyEquivalent:@""];
    other.representedObject = @"__other__";
    [_openWithPopup.menu addItem:other];

    [_openWithPopup selectItemAtIndex:0];
    _selectedOpenWithAppURL = unique[0];
    _openWithPopup.enabled = !isLocked;
    _changeAllBtn.enabled = !isLocked && (_selectedOpenWithAppURL != nil);
}

- (void)reloadPermissionsFromStat:(const struct stat *)st {
    _currentModeBits = st->st_mode & 07777;
    int uPerm = (st->st_mode >> 6) & 7;
    int gPerm = (st->st_mode >> 3) & 7;
    int oPerm = st->st_mode & 7;

    BOOL canR = (access(_path.fileSystemRepresentation, R_OK) == 0);
    BOOL canW = (access(_path.fileSystemRepresentation, W_OK) == 0);
    if (canR && canW) {
        _permsSummaryField.stringValue = @"You can read and write";
    } else if (canR) {
        _permsSummaryField.stringValue = @"You can only read";
    } else if (canW) {
        _permsSummaryField.stringValue = @"You can write only";
    } else {
        _permsSummaryField.stringValue = @"You have no access";
    }

    struct passwd *pw = getpwuid(st->st_uid);
    NSString *ownerName = (pw && pw->pw_name) ? [NSString stringWithUTF8String:pw->pw_name] : [NSString stringWithFormat:@"%u", (unsigned)st->st_uid];
    if (st->st_uid == geteuid()) {
        ownerName = [NSString stringWithFormat:@"%@ (Me)", ownerName];
    }
    struct group *gr = getgrgid(st->st_gid);
    NSString *groupName = (gr && gr->gr_name) ? [NSString stringWithUTF8String:gr->gr_name] : [NSString stringWithFormat:@"%u", (unsigned)st->st_gid];

    [_permRows removeAllObjects];
    [_permRows addObject:[@{ @"role": @"owner", @"name": ownerName, @"bits": @(uPerm & 6) } mutableCopy]];
    [_permRows addObject:[@{ @"role": @"group", @"name": groupName, @"bits": @(gPerm & 6) } mutableCopy]];
    [_permRows addObject:[@{ @"role": @"other", @"name": @"everyone", @"bits": @(oPerm & 6) } mutableCopy]];

    NSString *lockSym = _permsUnlocked ? @"lock.open.fill" : @"lock.fill";
    _permsLockBtn.image = [NSImage imageWithSystemSymbolName:lockSym accessibilityDescription:nil];
    _permsLockBtn.contentTintColor = _permsUnlocked ? [NSColor controlAccentColor] : [NSColor secondaryLabelColor];
    _permsLockBtn.enabled = _isOwner && !_isSymlinkItem;
    _permsLockBtn.toolTip = _isSymlinkItem
        ? @"Permissions are inherited from the symlink target"
        : (_isOwner
            ? (_permsUnlocked ? @"Click the lock to prevent further changes" : @"Click the lock to make changes")
            : @"Owned by another user");
    [_permsTable reloadData];
}

// ---------- Actions ----------

- (void)onStationeryToggled:(NSButton *)sender {
    if (_syncingUI) return;
    BOOL want = (sender.state == NSControlStateValueOn);
    if (!getinfo_write_stationery(_path, want)) {
        _syncingUI = YES;
        sender.state = want ? NSControlStateValueOff : NSControlStateValueOn;
        _syncingUI = NO;
        return;
    }
    getinfo_enqueue(GETINFO_EVT_ATTR_CHANGED, _path);
}

- (void)onLockedToggled:(NSButton *)sender {
    if (_syncingUI) return;
    BOOL want = (sender.state == NSControlStateValueOn);
    NSURL *url = [NSURL fileURLWithPath:_path];
    NSError *err = nil;
    if (![url setResourceValue:@(want) forKey:NSURLIsUserImmutableKey error:&err]) {
        _syncingUI = YES;
        sender.state = want ? NSControlStateValueOff : NSControlStateValueOn;
        _syncingUI = NO;
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"Could Not Change Locked Flag";
        a.informativeText = err.localizedDescription ?: @"You may not have permission to lock or unlock this item.";
        [a beginSheetModalForWindow:_window completionHandler:nil];
        return;
    }
    [self reloadAllFromDisk];
    getinfo_enqueue(GETINFO_EVT_ATTR_CHANGED, _path);
}

- (void)commitRenameIfNeeded {
    if (_syncingUI) return;
    NSString *newBase = [_nameField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSString *oldBase = [_path lastPathComponent] ?: @"";
    if (newBase.length == 0 || [newBase isEqualToString:oldBase]) {
        _syncingUI = YES;
        _nameField.stringValue = oldBase;
        _syncingUI = NO;
        return;
    }
    if ([newBase containsString:@"/"] || [newBase isEqualToString:@"."] || [newBase isEqualToString:@".."]) {
        _syncingUI = YES;
        _nameField.stringValue = oldBase;
        _syncingUI = NO;
        return;
    }
    NSString *parent = [_path stringByDeletingLastPathComponent];
    NSString *newPath = [parent stringByAppendingPathComponent:newBase];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:newPath]) {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = [NSString stringWithFormat:@"The name \"%@\" is already taken.", newBase];
        a.informativeText = @"Please choose a different name.";
        [a beginSheetModalForWindow:_window completionHandler:nil];
        _syncingUI = YES;
        _nameField.stringValue = oldBase;
        _syncingUI = NO;
        return;
    }
    NSError *err = nil;
    if (![fm moveItemAtPath:_path toPath:newPath error:&err]) {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"Could Not Rename Item";
        a.informativeText = err.localizedDescription ?: @"Permission denied or operation failed.";
        [a beginSheetModalForWindow:_window completionHandler:nil];
        _syncingUI = YES;
        _nameField.stringValue = oldBase;
        _syncingUI = NO;
        return;
    }
    NSString *oldPath = [_path copy];
    CpGetInfoController *keepAlive = self;
    if (g_getinfo_ctrls != nil) {
        g_getinfo_ctrls[newPath] = keepAlive;
        [g_getinfo_ctrls removeObjectForKey:oldPath];
        NSUInteger idx = [g_getinfo_order indexOfObject:oldPath];
        if (idx != NSNotFound) {
            [g_getinfo_order replaceObjectAtIndex:idx withObject:newPath];
        }
    }
    _path = [newPath copy];
    _window.targetPath = _path;
    [self reloadAllFromDisk];
    getinfo_enqueue(GETINFO_EVT_RENAMED, [NSString stringWithFormat:@"%@\t%@", getinfo_clean_tsv(oldPath), getinfo_clean_tsv(newPath)]);
}

- (void)onNameCommit:(id)sender {
    (void)sender;
    [self commitRenameIfNeeded];
}

- (void)controlTextDidEndEditing:(NSNotification *)obj {
    if (obj.object == _nameField) {
        [self commitRenameIfNeeded];
    }
}

- (void)onHideExtToggled:(NSButton *)sender {
    if (_syncingUI) return;
    BOOL hide = (sender.state == NSControlStateValueOn);
    NSURL *url = [NSURL fileURLWithPath:_path];
    NSError *err = nil;
    if (![url setResourceValue:@(hide) forKey:NSURLHasHiddenExtensionKey error:&err]) {
        _syncingUI = YES;
        sender.state = hide ? NSControlStateValueOff : NSControlStateValueOn;
        _syncingUI = NO;
        return;
    }
    getinfo_enqueue(GETINFO_EVT_ATTR_CHANGED, _path);
}

- (void)commitCommentsIfChanged {
    NSString *cur = _commentsView.string ?: @"";
    if ([cur isEqualToString:(_savedComment ?: @"")]) return;
    if (getinfo_write_comment(_path, cur)) {
        _savedComment = [cur copy];
        getinfo_enqueue(GETINFO_EVT_ATTR_CHANGED, _path);
    }
}

- (void)textDidEndEditing:(NSNotification *)notification {
    if (notification.object == _commentsView) {
        [self commitCommentsIfChanged];
    }
}

- (void)onOpenWithChanged:(NSPopUpButton *)sender {
    if (_syncingUI) return;
    id rep = sender.selectedItem.representedObject;
    NSURL *fileURL = [NSURL fileURLWithPath:_path];
    if ([rep isKindOfClass:[NSString class]] && [rep isEqualToString:@"__other__"]) {
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = NO;
        panel.allowsMultipleSelection = NO;
        if (@available(macOS 11.0, *)) {
            panel.allowedContentTypes = @[ UTTypeApplicationBundle ];
        }
        panel.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
        __weak CpGetInfoController *weakSelf = self;
        [panel beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
            CpGetInfoController *strongSelf = weakSelf;
            if (strongSelf == nil) return;
            if (resp == NSModalResponseOK && panel.URL != nil) {
                [strongSelf applyPerFileOpenWithAppURL:panel.URL fileURL:fileURL];
            } else {
                [strongSelf reloadOpenWithMenuForURL:fileURL locked:(strongSelf.lockedCheck.state == NSControlStateValueOn)];
            }
        }];
    } else if ([rep isKindOfClass:[NSURL class]]) {
        [self applyPerFileOpenWithAppURL:(NSURL *)rep fileURL:fileURL];
    }
}

- (void)applyPerFileOpenWithAppURL:(NSURL *)appURL fileURL:(NSURL *)fileURL {
    _selectedOpenWithAppURL = appURL;
    if (g_getinfo_qa_mode) {
        getinfo_enqueue(GETINFO_EVT_OPEN_WITH_CHANGED, [NSString stringWithFormat:@"%@\t%@",
            getinfo_clean_tsv(_path), getinfo_clean_tsv(appURL.path ?: @"")]);
        return;
    }
    if (@available(macOS 12.0, *)) {
        __weak CpGetInfoController *weakSelf = self;
        [[NSWorkspace sharedWorkspace] setDefaultApplicationAtURL:appURL
                                                  toOpenFileAtURL:fileURL
                                                completionHandler:^(NSError * _Nullable err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                CpGetInfoController *strongSelf = weakSelf;
                if (strongSelf == nil) return;
                if (err != nil) {
                    NSAlert *a = [[NSAlert alloc] init];
                    a.messageText = @"Could Not Change Default Application";
                    a.informativeText = err.localizedDescription ?: @"Unable to assign application.";
                    [a beginSheetModalForWindow:strongSelf.window completionHandler:nil];
                } else {
                    getinfo_enqueue(GETINFO_EVT_OPEN_WITH_CHANGED, [NSString stringWithFormat:@"%@\t%@",
                        getinfo_clean_tsv(strongSelf.path), getinfo_clean_tsv(appURL.path ?: @"")]);
                }
                [strongSelf reloadOpenWithMenuForURL:fileURL locked:(strongSelf.lockedCheck.state == NSControlStateValueOn)];
            });
        }];
    }
}

- (void)onChangeAllClicked:(id)sender {
    (void)sender;
    NSURL *appURL = _selectedOpenWithAppURL;
    if (appURL == nil) return;
    NSString *appName = [[NSFileManager defaultManager] displayNameAtPath:appURL.path] ?: appURL.lastPathComponent;
    if ([appName hasSuffix:@".app"] && appName.length > 4) appName = [appName substringToIndex:appName.length - 4];

    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = [NSString stringWithFormat:@"Are you sure you want to change all similar documents to open with the application \"%@\"?", appName];
    a.informativeText = @"This change will apply to all documents with the same type.";
    [a addButtonWithTitle:@"Continue"];
    [a addButtonWithTitle:@"Cancel"];
    __weak CpGetInfoController *weakSelf = self;
    [a beginSheetModalForWindow:_window completionHandler:^(NSModalResponse resp) {
        if (resp != NSAlertFirstButtonReturn) return;
        CpGetInfoController *strongSelf = weakSelf;
        if (strongSelf == nil) return;
        if (g_getinfo_qa_mode) return;
        NSURL *fileURL = [NSURL fileURLWithPath:strongSelf.path];
        if (@available(macOS 12.0, *)) {
            [[NSWorkspace sharedWorkspace] setDefaultApplicationAtURL:appURL
                                        toOpenContentTypeOfFileAtURL:fileURL
                                                   completionHandler:^(NSError * _Nullable err) {
                (void)err;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [strongSelf reloadOpenWithMenuForURL:fileURL locked:(strongSelf.lockedCheck.state == NSControlStateValueOn)];
                });
            }];
        }
    }];
}

- (void)onPermsLockClicked:(id)sender {
    (void)sender;
    if (_isSymlinkItem) return;
    if (!_isOwner) {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"Owned by Another User";
        a.informativeText = @"Only the owner or an administrator can modify permissions on this item.";
        [a beginSheetModalForWindow:_window completionHandler:nil];
        return;
    }
    _permsUnlocked = !_permsUnlocked;
    struct stat lst;
    if (lstat(_path.fileSystemRepresentation, &lst) == 0) {
        [self reloadPermissionsFromStat:&lst];
    }
}

- (void)onPermRowPopupChanged:(NSPopUpButton *)sender {
    NSInteger rowIdx = sender.tag;
    if (rowIdx < 0 || (NSUInteger)rowIdx >= _permRows.count || !_permsUnlocked || !_isOwner || _isSymlinkItem) return;
    int bits = getinfo_perm_bits_for_label(sender.titleOfSelectedItem ?: @"");
    struct stat lst;
    if (lstat(_path.fileSystemRepresentation, &lst) != 0) return;
    if (S_ISLNK(lst.st_mode)) {
        _isSymlinkItem = YES;
        _permsUnlocked = NO;
        [self reloadPermissionsFromStat:&lst];
        return;
    }

    int xBit = 0;
    mode_t m = lst.st_mode;
    if (rowIdx == 0) {
        xBit = (m >> 6) & 1;
        m = (mode_t)((m & ~(0700)) | ((bits | xBit) << 6));
    } else if (rowIdx == 1) {
        xBit = (m >> 3) & 1;
        m = (mode_t)((m & ~(0070)) | ((bits | xBit) << 3));
    } else {
        xBit = m & 1;
        m = (mode_t)((m & ~(0007)) | (bits | xBit));
    }
    if (chmod(_path.fileSystemRepresentation, m & 07777) == 0) {
        if (lstat(_path.fileSystemRepresentation, &lst) == 0) {
            [self reloadPermissionsFromStat:&lst];
        }
        getinfo_enqueue(GETINFO_EVT_ATTR_CHANGED, _path);
    } else {
        [self reloadPermissionsFromStat:&lst];
    }
}

// ---------- NSTableViewDataSource / NSTableViewDelegate (Sharing & Permissions) ----------

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    (void)tableView;
    return (NSInteger)_permRows.count;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    (void)tableView;
    if (row < 0 || (NSUInteger)row >= _permRows.count) return nil;
    NSDictionary *rd = _permRows[(NSUInteger)row];
    if ([tableColumn.identifier isEqualToString:@"name"]) {
        NSTextField *tf = [NSTextField labelWithString:(rd[@"name"] ?: @"")];
        tf.font = [NSFont systemFontOfSize:11.5];
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        return tf;
    }
    NSPopUpButton *pop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 118, 20) pullsDown:NO];
    pop.bordered = NO;
    pop.font = [NSFont systemFontOfSize:11.5];
    [pop addItemsWithTitles:@[ @"Read & Write", @"Read only", @"Write only", @"No Access" ]];
    NSString *lbl = getinfo_perm_label([rd[@"bits"] intValue]);
    [pop selectItemWithTitle:lbl];
    pop.tag = row;
    pop.target = self;
    pop.action = @selector(onPermRowPopupChanged:);
    pop.enabled = _permsUnlocked && _isOwner && !_isSymlinkItem;
    return pop;
}

// ---------- NSWindowDelegate ----------

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    CpGetInfoController *keepAlive = self;
    [keepAlive commitCommentsIfChanged];
    (void)atomic_fetch_add(&_calcSeq, 1);
    _permsTable.dataSource = nil;
    _permsTable.delegate = nil;
    _nameField.delegate = nil;
    _commentsView.delegate = nil;
    _window.delegate = nil;
    _window = nil;
    NSString *closedPath = [_path copy];
    if (g_getinfo_ctrls != nil && closedPath != nil) {
        [g_getinfo_ctrls removeObjectForKey:closedPath];
        [g_getinfo_order removeObject:closedPath];
    }
    if (closedPath != nil) {
        getinfo_enqueue(GETINFO_EVT_CLOSED, closedPath);
    }
    (void)keepAlive;
}

@end

// ---------- Public C ABI (`extern service CpGetInfo`) ----------

int32_t cp_getinfo_init(void) {
    if (g_getinfo_inited) return g_getinfo_pipe[0];
    if (pipe(g_getinfo_pipe) != 0) {
        g_getinfo_pipe[0] = -1;
        g_getinfo_pipe[1] = -1;
        return -1;
    }
    getinfo_set_nonblock_cloexec(g_getinfo_pipe[0]);
    getinfo_set_nonblock_cloexec(g_getinfo_pipe[1]);
    g_getinfo_ctrls = [[NSMutableDictionary alloc] init];
    g_getinfo_order = [[NSMutableArray alloc] init];
    g_getinfo_inited = YES;
    return g_getinfo_pipe[0];
}

int32_t cp_getinfo_set_qa_mode(int32_t qa_mode) {
    g_getinfo_qa_mode = qa_mode ? 1 : 0;
    return 1;
}

static void getinfo_mark_subtree_needs_display(NSView *v) {
    if (v == nil) return;
    v.needsDisplay = YES;
    for (NSView *sub in v.subviews) {
        getinfo_mark_subtree_needs_display(sub);
    }
}

int32_t cp_getinfo_set_appearance(int32_t mode) {
    g_getinfo_appearance = mode;
    @autoreleasepool {
        if (g_getinfo_ctrls != nil) {
            NSAppearance *ap = getinfo_appearance_for_mode(mode);
            for (NSString *key in g_getinfo_ctrls) {
                CpGetInfoController *c = g_getinfo_ctrls[key];
                if (c.window != nil) {
                    c.window.appearance = ap;
                    getinfo_mark_subtree_needs_display(c.window.contentView);
                }
            }
        }
    }
    return 1;
}

int32_t cp_getinfo_sync_tags(const uint8_t *json_bytes, size_t json_len) {
    @autoreleasepool {
        if (json_bytes == NULL || json_len == 0) return 0;
        NSData *data = [NSData dataWithBytes:json_bytes length:json_len];
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([obj isKindOfClass:[NSArray class]]) {
            g_getinfo_tag_registry = (NSArray *)obj;
            return (int32_t)g_getinfo_tag_registry.count;
        }
        return 0;
    }
}

int32_t cp_getinfo_open_paths(const uint8_t *paths_bytes, size_t paths_len) {
    @autoreleasepool {
        if (NSApp == nil || paths_bytes == NULL || paths_len == 0) return 0;
        if (g_getinfo_ctrls == nil) g_getinfo_ctrls = [[NSMutableDictionary alloc] init];
        if (g_getinfo_order == nil) g_getinfo_order = [[NSMutableArray alloc] init];

        NSString *joined = getinfo_nsstr(paths_bytes, paths_len);
        NSArray<NSString *> *paths = [joined componentsSeparatedByString:@"\n"];
        int32_t opened = 0;
        for (NSString *raw in paths) {
            NSString *p = [raw stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
            if (p.length == 0) continue;
            struct stat lst;
            if (lstat(p.fileSystemRepresentation, &lst) != 0) continue;

            CpGetInfoController *ctrl = g_getinfo_ctrls[p];
            if (ctrl == nil || ctrl.window == nil) {
                ctrl = [[CpGetInfoController alloc] initWithPath:p cascadeIndex:g_getinfo_order.count];
                g_getinfo_ctrls[p] = ctrl;
                [g_getinfo_order addObject:p];
            } else {
                [ctrl reloadAllFromDisk];
            }
            [ctrl.window makeKeyAndOrderFront:nil];
            opened += 1;
        }
        return opened;
    }
}

int32_t cp_getinfo_close_all(void) {
    @autoreleasepool {
        if (g_getinfo_ctrls == nil) return 0;
        NSArray<CpGetInfoController *> *all = [g_getinfo_ctrls allValues];
        for (CpGetInfoController *c in all) {
            if (c.window != nil) {
                [c.window close];
            }
        }
        [g_getinfo_ctrls removeAllObjects];
        [g_getinfo_order removeAllObjects];
        return (int32_t)all.count;
    }
}

int32_t cp_getinfo_poll_event(int32_t *out_kind, uint8_t *out_buf, size_t out_cap) {
    if (out_kind != NULL) *out_kind = GETINFO_EVT_NONE;
    if (g_getinfo_pipe[0] >= 0) {
        uint8_t drain[64];
        while (read(g_getinfo_pipe[0], drain, sizeof(drain)) > 0) {}
    }
    GetInfoEvent ev = { GETINFO_EVT_NONE, NULL };
    pthread_mutex_lock(&g_getinfo_lock);
    if (g_getinfo_head != g_getinfo_tail) {
        ev = g_getinfo_q[g_getinfo_head];
        g_getinfo_q[g_getinfo_head].kind = GETINFO_EVT_NONE;
        g_getinfo_q[g_getinfo_head].payload = NULL;
        g_getinfo_head = (g_getinfo_head + 1) % GETINFO_QUEUE_CAP;
    }
    pthread_mutex_unlock(&g_getinfo_lock);
    if (ev.kind == GETINFO_EVT_NONE) return -1;
    if (out_kind != NULL) *out_kind = ev.kind;
    int32_t len = 0;
    if (ev.payload != NULL) {
        size_t slen = strlen(ev.payload);
        if (out_buf != NULL && out_cap > 0) {
            size_t copy_n = (slen > out_cap) ? out_cap : slen;
            memcpy(out_buf, ev.payload, copy_n);
            len = (int32_t)copy_n;
        }
        free(ev.payload);
    }
    return len;
}

int32_t cp_getinfo_is_open_for(const uint8_t *path_bytes, size_t path_len) {
    @autoreleasepool {
        NSString *p = getinfo_nsstr(path_bytes, path_len);
        if (p.length == 0 || g_getinfo_ctrls == nil) return 0;
        CpGetInfoController *c = g_getinfo_ctrls[p];
        return (c != nil && c.window != nil && c.window.isVisible) ? 1 : 0;
    }
}

int32_t cp_getinfo_open_count(void) {
    return (g_getinfo_ctrls != nil) ? (int32_t)g_getinfo_ctrls.count : 0;
}

int32_t cp_getinfo_cg_wid_for(const uint8_t *path_bytes, size_t path_len) {
    @autoreleasepool {
        if (g_getinfo_ctrls == nil || g_getinfo_ctrls.count == 0) return 0;
        NSString *p = getinfo_nsstr(path_bytes, path_len);
        CpGetInfoController *c = (p.length > 0) ? g_getinfo_ctrls[p] : nil;
        if (c == nil && g_getinfo_order.count > 0) {
            c = g_getinfo_ctrls[g_getinfo_order.lastObject];
        }
        return (c != nil && c.window != nil) ? (int32_t)c.window.windowNumber : 0;
    }
}

int32_t cp_getinfo_live_count(void) {
    return g_getinfo_live_windows + g_getinfo_live_ctrls;
}

int32_t cp_getinfo_capture_png_for(const uint8_t *path_bytes, size_t path_len, const uint8_t *out_bytes, size_t out_len) {
    @autoreleasepool {
        if (g_getinfo_ctrls == nil || g_getinfo_ctrls.count == 0) return 0;
        NSString *p = getinfo_nsstr(path_bytes, path_len);
        NSString *outPath = getinfo_nsstr(out_bytes, out_len);
        if (outPath.length == 0) return 0;
        CpGetInfoController *c = (p.length > 0) ? g_getinfo_ctrls[p] : nil;
        if (c == nil && g_getinfo_order.count > 0) {
            c = g_getinfo_ctrls[g_getinfo_order.lastObject];
        }
        if (c == nil || c.window == nil) return 0;
        NSWindow *win = c.window;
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
