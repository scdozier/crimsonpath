#import <CoreServices/CoreServices.h>
#import "cp_tags.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

static const char *kUserTagsXattr   = "com.apple.metadata:_kMDItemUserTags";
static const char *kFinderInfoXattr = "com.apple.FinderInfo";

static int             g_tags_pipe[2]        = { -1, -1 };
static BOOL            g_tags_inited         = NO;
static atomic_bool     g_spotlight_started   = false;
static atomic_bool     g_spotlight_done      = false;
static pthread_mutex_t g_tags_disc_lock      = PTHREAD_MUTEX_INITIALIZER;
static NSData         *g_tags_disc_ready     = nil;

static void tags_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static void tags_signal_pipe(void) {
    int wfd = g_tags_pipe[1];
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ig = write(wfd, &b, 1);
        (void)_ig;
    }
}

static NSString *tags_nsstr(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static NSString *tags_clean_name(NSString *raw) {
    if (raw == nil) return @"";
    NSString *s = [raw stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@""];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@""];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static int32_t tags_clamp_color(int32_t c) {
    return (c >= 1 && c <= 7) ? c : 0;
}

static int32_t tags_default_color_for_name(NSString *name) {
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

/// Reads raw plist tag strings ("Name\n<colorIdx>" or "Name") from xattr, falling back to NSURLTagNamesKey.
/// Never downloads cloud files and never modifies the file.
NSArray<NSString *> *cp_tags_read_entries(NSString *path) {
    const char *cpath = path.fileSystemRepresentation;
    if (cpath == NULL) return nil;
    ssize_t sz = getxattr(cpath, kUserTagsXattr, NULL, 0, 0, XATTR_NOFOLLOW);
    if (sz < 0 && errno != ENOATTR && errno != ENOTSUP && errno != EOPNOTSUPP) return nil;
    if (sz > (ssize_t)(512 * 1024)) return nil;
    if (sz > 0) {
        NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)sz];
        ssize_t got = getxattr(cpath, kUserTagsXattr, buf.mutableBytes, (size_t)sz, 0, XATTR_NOFOLLOW);
        if (got < 0 && errno != ENOATTR) return nil;
        if (got > 0) {
            [buf setLength:(NSUInteger)got];
            id plist = [NSPropertyListSerialization propertyListWithData:buf
                                                                 options:NSPropertyListImmutable
                                                                  format:NULL
                                                                   error:NULL];
            if ([plist isKindOfClass:[NSArray class]]) {
                NSMutableArray<NSString *> *out = [NSMutableArray array];
                for (id item in (NSArray *)plist) {
                    if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length > 0) {
                        [out addObject:(NSString *)item];
                    }
                }
                if (out.count > 0) return out;
            }
        }
    }
    struct stat lst;
    if (lstat(cpath, &lst) != 0) return nil;
    if (!S_ISLNK(lst.st_mode)) {
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url != nil) {
            [url removeCachedResourceValueForKey:NSURLTagNamesKey];
            id val = nil;
            if (![url getResourceValue:&val forKey:NSURLTagNamesKey error:NULL]) return nil;
            if ([val isKindOfClass:[NSArray class]]) {
                NSMutableArray<NSString *> *out = [NSMutableArray array];
                for (id item in (NSArray *)val) {
                    if ([item isKindOfClass:[NSString class]] && ((NSString *)item).length > 0) {
                        NSString *nm = tags_clean_name((NSString *)item);
                        if (nm.length == 0) continue;
                        int32_t col = tags_default_color_for_name(nm);
                        if (col >= 1 && col <= 7) {
                            [out addObject:[NSString stringWithFormat:@"%@\n%d", nm, col]];
                        } else {
                            [out addObject:nm];
                        }
                    }
                }
                return out;
            }
        }
    }
    return @[];
}

static void tags_parse_raw_entry(NSString *raw, NSString **outName, int32_t *outColor) {
    NSRange nl = [raw rangeOfString:@"\n"];
    if (nl.location != NSNotFound) {
        NSString *nm = tags_clean_name([raw substringToIndex:nl.location]);
        NSString *cs = [[raw substringFromIndex:nl.location + 1]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        int32_t c = tags_clamp_color([cs intValue]);
        *outName = nm;
        *outColor = c;
    } else {
        *outName = tags_clean_name(raw);
        *outColor = 0;
    }
}

static NSString *tags_format_raw_entry(NSString *name, int32_t colorIdx) {
    NSString *clean = tags_clean_name(name);
    if (clean.length == 0) return nil;
    int32_t c = tags_clamp_color(colorIdx);
    if (c >= 1 && c <= 7) {
        return [NSString stringWithFormat:@"%@\n%d", clean, c];
    }
    return clean;
}

/// Synchronizes macOS's legacy 3-bit Finder label color in `com.apple.FinderInfo` (bits 1..3 of byte 9)
/// so `NSURLTagNamesKey` and Finder stay consistent when tags are updated or removed.
/// Preserves all other FinderInfo bytes/flags (custom icon, stationery, invisible, type/creator)
/// and removes `com.apple.FinderInfo` if all 32 bytes become zero.
static BOOL tags_sync_finder_info_label(const char *cpath, int32_t labelColor) {
    uint8_t info[32] = { 0 };
    uint8_t label = (uint8_t)(tags_clamp_color(labelColor) << 1);
    ssize_t got = getxattr(cpath, kFinderInfoXattr, info, sizeof(info), 0, XATTR_NOFOLLOW);
    if (got < 0) {
        if (errno == ENOTSUP || errno == EOPNOTSUPP) return YES;
        if (errno != ENOATTR) return NO;
        if (label == 0) return YES;
        info[9] = label;
        return setxattr(cpath, kFinderInfoXattr, info, sizeof(info), 0, XATTR_NOFOLLOW | XATTR_CREATE) == 0
            || errno == ENOTSUP || errno == EOPNOTSUPP;
    }
    if (got != (ssize_t)sizeof(info)) return NO;
    uint8_t prev_b9 = info[9];
    info[9] = (uint8_t)((prev_b9 & ~0x0Eu) | label);
    const uint8_t zero[32] = { 0 };
    if (memcmp(info, zero, sizeof(info)) == 0) {
        return removexattr(cpath, kFinderInfoXattr, XATTR_NOFOLLOW) == 0 || errno == ENOATTR;
    }
    return prev_b9 == info[9] || setxattr(cpath, kFinderInfoXattr, info, sizeof(info), 0, XATTR_NOFOLLOW) == 0;
}

static int32_t tags_primary_color_from_plist(NSArray<NSString *> *plistEntries) {
    int32_t lastColor = 0;
    for (NSString *raw in plistEntries) {
        NSString *nm = nil;
        int32_t col = 0;
        tags_parse_raw_entry(raw, &nm, &col);
        if (col >= 1 && col <= 7) {
            lastColor = col;
        }
    }
    return lastColor;
}

int32_t cp_tags_write_entries(NSString *path, NSArray<NSString *> *entries, int32_t labelColor) {
    if (path.length == 0) return -1;
    const char *cpath = path.fileSystemRepresentation;
    if (cpath == NULL || cpath[0] == '\0') return -2;

    NSData *next = nil;
    if (entries.count > 0) {
        next = [NSPropertyListSerialization dataWithPropertyList:entries
                                                         format:NSPropertyListBinaryFormat_v1_0
                                                        options:0
                                                          error:NULL];
        if (next.length == 0) return -4;
    }

    // Snapshot bytes, not parsed tags: an empty or unparseable attribute is still present.
    NSMutableData *previous = nil;
    ssize_t size = getxattr(cpath, kUserTagsXattr, NULL, 0, 0, XATTR_NOFOLLOW);
    if (size >= 0) {
        previous = [NSMutableData dataWithLength:(NSUInteger)MAX(size, 1)];
        ssize_t got = getxattr(cpath, kUserTagsXattr, previous.mutableBytes, previous.length, 0, XATTR_NOFOLLOW);
        if (got < 0) return CP_TAGS_ERR_READ;
        previous.length = (NSUInteger)got;
    } else if (errno != ENOATTR) {
        return CP_TAGS_ERR_READ;
    }

    BOOL changed = NO;
    if (next != nil && (previous == nil || ![next isEqualToData:previous])) {
        if (setxattr(cpath, kUserTagsXattr, next.bytes, next.length, 0, XATTR_NOFOLLOW) != 0) return -5;
        changed = YES;
    } else if (next == nil && previous != nil) {
        changed = removexattr(cpath, kUserTagsXattr, XATTR_NOFOLLOW) == 0;
        if (!changed && errno != ENOATTR) return -3;
    }
    if (tags_sync_finder_info_label(cpath, labelColor)) return 1;
    if (changed) {
        BOOL restored = previous != nil
            ? setxattr(cpath, kUserTagsXattr, previous.bytes, previous.length, 0, XATTR_NOFOLLOW) == 0
            : (removexattr(cpath, kUserTagsXattr, XATTR_NOFOLLOW) == 0 || errno == ENOATTR);
        if (!restored) return CP_TAGS_ERR_ROLLBACK;
    }
    return CP_TAGS_ERR_FINDERINFO;
}

int32_t cp_tags_init(void) {
    if (g_tags_inited) return g_tags_pipe[0];
    if (pipe(g_tags_pipe) != 0) {
        g_tags_pipe[0] = -1;
        g_tags_pipe[1] = -1;
        return -1;
    }
    tags_set_nonblock_cloexec(g_tags_pipe[0]);
    tags_set_nonblock_cloexec(g_tags_pipe[1]);
    g_tags_inited = YES;
    return g_tags_pipe[0];
}

/// Reads tags on `path` as lines of `Name\t<colorIdx>\n`.
int32_t cp_tags_read_raw(
    const uint8_t *path_bytes,
    size_t         path_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        NSString *path = tags_nsstr(path_bytes, path_len);
        if (path.length == 0) return -1;
        NSArray<NSString *> *entries = cp_tags_read_entries(path);
        if (entries == nil) return CP_TAGS_ERR_READ;
        if (entries.count == 0) return 0;

        NSMutableString *out = [NSMutableString string];
        for (NSString *raw in entries) {
            NSString *nm = nil;
            int32_t col = 0;
            tags_parse_raw_entry(raw, &nm, &col);
            if (nm.length > 0) {
                [out appendFormat:@"%@\t%d\n", nm, col];
            }
        }
        NSData *utf8 = [out dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || utf8.length == 0) return 0;
        if (out_buf == NULL || utf8.length > out_cap) return -3;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

/// Overwrites tags on `path` from newline-separated `Name\t<colorIdx>` lines.
int32_t cp_tags_write_raw(
    const uint8_t *path_bytes,
    size_t         path_len,
    const uint8_t *spec_bytes,
    size_t         spec_len
) {
    @autoreleasepool {
        NSString *path = tags_nsstr(path_bytes, path_len);
        if (path.length == 0) return -1;
        NSString *spec = tags_nsstr(spec_bytes, spec_len);

        NSMutableArray<NSString *> *plistEntries = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        if (spec.length > 0) {
            for (NSString *line in [spec componentsSeparatedByString:@"\n"]) {
                if (line.length == 0) continue;
                NSArray<NSString *> *parts = [line componentsSeparatedByString:@"\t"];
                NSString *nm = tags_clean_name(parts[0]);
                if (nm.length == 0 || [seen containsObject:nm]) continue;
                int32_t col = (parts.count >= 2) ? tags_clamp_color([parts[1] intValue]) : 0;
                NSString *fmt = tags_format_raw_entry(nm, col);
                if (fmt != nil) {
                    [seen addObject:nm];
                    [plistEntries addObject:fmt];
                }
            }
        }
        return cp_tags_write_entries(path, plistEntries, tags_primary_color_from_plist(plistEntries));
    }
}

/// Updates tags on `path`, preserving unrelated existing tags and their colors.
/// `add_spec`: newline-separated `Name\t<colorIdx>` entries to add or update color.
/// `remove_spec`: newline-separated `Name` entries to remove.
int32_t cp_tags_apply_op(
    const uint8_t *path_bytes,
    size_t         path_len,
    const uint8_t *add_bytes,
    size_t         add_len,
    const uint8_t *rem_bytes,
    size_t         rem_len
) {
    @autoreleasepool {
        NSString *path = tags_nsstr(path_bytes, path_len);
        if (path.length == 0) return -1;

        NSString *addSpec = tags_nsstr(add_bytes, add_len);
        NSString *remSpec = tags_nsstr(rem_bytes, rem_len);

        NSMutableSet<NSString *> *removeSet = [NSMutableSet set];
        if (remSpec.length > 0) {
            for (NSString *line in [remSpec componentsSeparatedByString:@"\n"]) {
                NSString *nm = tags_clean_name(line);
                if (nm.length > 0) [removeSet addObject:[nm lowercaseString]];
            }
        }

        NSMutableArray<NSString *> *addOrder = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSString *> *addNames = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSNumber *> *addColors = [NSMutableDictionary dictionary];
        if (addSpec.length > 0) {
            for (NSString *line in [addSpec componentsSeparatedByString:@"\n"]) {
                if (line.length == 0) continue;
                NSArray<NSString *> *parts = [line componentsSeparatedByString:@"\t"];
                NSString *nm = tags_clean_name(parts[0]);
                if (nm.length == 0) continue;
                NSString *low = [nm lowercaseString];
                int32_t col = (parts.count >= 2) ? tags_clamp_color([parts[1] intValue]) : 0;
                if (addColors[low] == nil) [addOrder addObject:low];
                addNames[low] = nm;
                addColors[low] = @(col);
            }
        }

        NSArray<NSString *> *existing = cp_tags_read_entries(path);
        if (existing == nil) return CP_TAGS_ERR_READ;
        NSMutableArray<NSString *> *result = [NSMutableArray arrayWithCapacity:existing.count + addOrder.count];
        NSMutableSet<NSString *> *emitted = [NSMutableSet set];

        for (NSString *raw in existing) {
            NSString *nm = nil;
            int32_t col = 0;
            tags_parse_raw_entry(raw, &nm, &col);
            if (nm.length == 0) continue;
            NSString *low = [nm lowercaseString];
            if ([removeSet containsObject:low]) continue;
            if ([emitted containsObject:low]) continue;
            NSNumber *overrideCol = addColors[low];
            int32_t finalCol = (overrideCol != nil) ? tags_clamp_color([overrideCol intValue]) : col;
            NSString *fmt = tags_format_raw_entry(nm, finalCol);
            if (fmt != nil) {
                [emitted addObject:low];
                [result addObject:fmt];
            }
        }

        for (NSString *low in addOrder) {
            if ([emitted containsObject:low]) continue;
            NSString *nm = addNames[low];
            int32_t col = tags_clamp_color([addColors[low] intValue]);
            NSString *fmt = tags_format_raw_entry(nm, col);
            if (fmt != nil) {
                [emitted addObject:low];
                [result addObject:fmt];
            }
        }

        return cp_tags_write_entries(path, result, tags_primary_color_from_plist(result));
    }
}

/// Read-only verification helper: returns comma-separated tag names as reported by macOS NSURLTagNamesKey.
int32_t cp_tags_read_nsurl_names(
    const uint8_t *path_bytes,
    size_t         path_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        NSString *path = tags_nsstr(path_bytes, path_len);
        if (path.length == 0) return -1;
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url == nil) return -2;
        [url removeCachedResourceValueForKey:NSURLTagNamesKey];
        id val = nil;
        if (![url getResourceValue:&val forKey:NSURLTagNamesKey error:nil] || ![val isKindOfClass:[NSArray class]]) {
            return 0;
        }
        NSArray *arr = (NSArray *)val;
        if (arr.count == 0) return 0;
        NSString *joined = [arr componentsJoinedByString:@","];
        NSData *utf8 = [joined dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || out_buf == NULL || utf8.length > out_cap) return -3;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

/// Synchronous read-only discovery from Finder defaults & SyncedPreferences plist.
/// Emits `Name\t<colorIdx>\t<favorite:0|1>\t<visible:0|1>\n`. Never modifies any file or preference.
int32_t cp_tags_discover_sync(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSMutableArray<NSString *> *order = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSMutableDictionary *> *byLower = [NSMutableDictionary dictionary];

        void (^recordTag)(NSString *, int32_t, BOOL, BOOL) = ^(NSString *rawName, int32_t col, BOOL fav, BOOL vis) {
            NSString *nm = tags_clean_name(rawName);
            if (nm.length == 0) return;
            NSString *low = nm.lowercaseString;
            NSMutableDictionary *rec = byLower[low];
            if (rec == nil) {
                int32_t c = (col >= 1 && col <= 7) ? col : tags_default_color_for_name(nm);
                rec = [@{
                    @"name": nm,
                    @"color": @(c),
                    @"fav": @(fav ? 1 : 0),
                    @"vis": @(vis ? 1 : 0),
                } mutableCopy];
                byLower[low] = rec;
                [order addObject:low];
            } else {
                if ([rec[@"color"] intValue] == 0 && col >= 1 && col <= 7) {
                    rec[@"color"] = @(col);
                }
                if (fav) rec[@"fav"] = @(1);
                if (vis) rec[@"vis"] = @(1);
            }
        };

        // 1. Read-only Finder FavoriteTagNames preference
        id favPref = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("FavoriteTagNames"), CFSTR("com.apple.finder")));
        if ([favPref isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)favPref) {
                if ([item isKindOfClass:[NSString class]]) {
                    NSString *nm = tags_clean_name((NSString *)item);
                    if (nm.length > 0) {
                        recordTag(nm, tags_default_color_for_name(nm), YES, YES);
                    }
                }
            }
        }

        // 2. Read-only SyncedPreferences Finder tag dictionary (if present)
        NSString *home = NSHomeDirectory() ?: @"";
        NSArray<NSString *> *plistPaths = @[
            [home stringByAppendingPathComponent:@"Library/SyncedPreferences/com.apple.finder.plist"],
            [home stringByAppendingPathComponent:@"Library/SyncedPreferences/com.apple.finder-com.apple.finder.plist"],
        ];
        for (NSString *pp in plistPaths) {
            NSData *pdata = [NSData dataWithContentsOfFile:pp];
            if (pdata == nil || pdata.length == 0) continue;
            id plist = [NSPropertyListSerialization propertyListWithData:pdata
                                                                 options:NSPropertyListImmutable
                                                                  format:NULL
                                                                   error:nil];
            if (![plist isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *vals = plist[@"values"];
            NSDictionary *tagDict = [vals isKindOfClass:[NSDictionary class]] ? vals[@"FinderTagDict"] : nil;
            NSDictionary *inner = [tagDict isKindOfClass:[NSDictionary class]] ? tagDict[@"value"] : nil;
            NSArray *ftags = [inner isKindOfClass:[NSDictionary class]] ? inner[@"FinderTags"] : nil;
            if (![ftags isKindOfClass:[NSArray class]]) continue;
            for (id entry in ftags) {
                if (![entry isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *td = (NSDictionary *)entry;
                NSString *nm = [td[@"n"] isKindOfClass:[NSString class]] ? td[@"n"] : @"";
                int32_t col = [td[@"l"] isKindOfClass:[NSNumber class]] ? tags_clamp_color([td[@"l"] intValue]) : 0;
                BOOL vis = [td[@"v"] isKindOfClass:[NSNumber class]] ? [td[@"v"] boolValue] : YES;
                recordTag(nm, col, NO, vis);
            }
        }

        if (order.count == 0) return 0;
        NSMutableString *out = [NSMutableString string];
        for (NSString *low in order) {
            NSDictionary *rec = byLower[low];
            [out appendFormat:@"%@\t%d\t%d\t%d\n",
                rec[@"name"],
                [rec[@"color"] intValue],
                [rec[@"fav"] intValue],
                [rec[@"vis"] intValue]];
        }
        NSData *utf8 = [out dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || utf8.length == 0) return 0;
        if (out_buf == NULL || utf8.length > out_cap) return -3;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

/// One-shot bounded background read-only Spotlight discovery of `kMDItemUserTags` across this Mac.
/// Runs once off the main thread, caps at 200 items / 64 tags, never modifies any file, and wakes the pipe.
int32_t cp_tags_discover_spotlight_start(void) {
    BOOL expected = false;
    if (!atomic_compare_exchange_strong(&g_spotlight_started, &expected, true)) {
        return 0;
    }
    if (!g_tags_inited) (void)cp_tags_init();

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            MDQueryRef q = MDQueryCreate(kCFAllocatorDefault, CFSTR("kMDItemUserTags == \"*\""), NULL, NULL);
            if (q == NULL) {
                atomic_store(&g_spotlight_done, true);
                tags_signal_pipe();
                return;
            }
            MDQuerySetMaxCount(q, 200);
            BOOL ok = MDQueryExecute(q, kMDQuerySynchronous);
            NSMutableArray<NSString *> *found = [NSMutableArray array];
            NSMutableSet<NSString *> *seen = [NSMutableSet set];
            if (ok) {
                CFIndex cnt = MDQueryGetResultCount(q);
                if (cnt > 200) cnt = 200;
                for (CFIndex i = 0; i < cnt && found.count < 64; i++) {
                    MDItemRef item = (MDItemRef)MDQueryGetResultAtIndex(q, i);
                    if (item == NULL) continue;
                    id attr = CFBridgingRelease(MDItemCopyAttribute(item, CFSTR("kMDItemUserTags")));
                    if ([attr isKindOfClass:[NSArray class]]) {
                        for (id t in (NSArray *)attr) {
                            if (![t isKindOfClass:[NSString class]]) continue;
                            NSString *nm = tags_clean_name((NSString *)t);
                            if (nm.length == 0) continue;
                            NSString *low = nm.lowercaseString;
                            if (![seen containsObject:low]) {
                                [seen addObject:low];
                                [found addObject:nm];
                                if (found.count >= 64) break;
                            }
                        }
                    }
                }
            }
            CFRelease(q);

            if (found.count > 0) {
                NSMutableString *out = [NSMutableString string];
                for (NSString *nm in found) {
                    int32_t c = tags_default_color_for_name(nm);
                    [out appendFormat:@"%@\t%d\t0\t1\n", nm, c];
                }
                NSData *utf8 = [out dataUsingEncoding:NSUTF8StringEncoding];
                pthread_mutex_lock(&g_tags_disc_lock);
                g_tags_disc_ready = utf8;
                pthread_mutex_unlock(&g_tags_disc_lock);
            }
            atomic_store(&g_spotlight_done, true);
            tags_signal_pipe();
        }
    });
    return 1;
}

/// 0 = still running, 1 = results ready to poll, 2 = completed with no remaining results.
int32_t cp_tags_discover_spotlight_state(void) {
    if (g_tags_pipe[0] >= 0) {
        uint8_t drain[32];
        while (read(g_tags_pipe[0], drain, sizeof(drain)) > 0) {}
    }
    pthread_mutex_lock(&g_tags_disc_lock);
    BOOL hasData = (g_tags_disc_ready != nil && g_tags_disc_ready.length > 0);
    pthread_mutex_unlock(&g_tags_disc_lock);
    if (hasData) return 1;
    return atomic_load(&g_spotlight_done) ? 2 : 0;
}

int32_t cp_tags_discover_spotlight_poll(uint8_t *out_buf, size_t out_cap) {
    if (g_tags_pipe[0] >= 0) {
        uint8_t drain[32];
        while (read(g_tags_pipe[0], drain, sizeof(drain)) > 0) {}
    }
    NSData *ready = nil;
    pthread_mutex_lock(&g_tags_disc_lock);
    ready = g_tags_disc_ready;
    g_tags_disc_ready = nil;
    pthread_mutex_unlock(&g_tags_disc_lock);
    if (ready == nil || ready.length == 0) return 0;
    if (out_buf == NULL || ready.length > out_cap) return -3;
    memcpy(out_buf, ready.bytes, ready.length);
    return (int32_t)ready.length;
}
