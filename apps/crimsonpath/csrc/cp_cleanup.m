#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

#ifndef SF_DATALESS
#define SF_DATALESS 0x40000000
#endif

static _Atomic uint64_t g_cleanup_active_gen = 0;

int32_t cp_cleanup_set_active_gen(uint64_t gen) {
    atomic_store_explicit(&g_cleanup_active_gen, gen, memory_order_relaxed);
    return 0;
}

int32_t cp_cleanup_is_active_gen(uint64_t gen) {
    return (atomic_load_explicit(&g_cleanup_active_gen, memory_order_relaxed) == gen) ? 1 : 0;
}

static NSString *cl_nsstr(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static int32_t cl_write_utf8(NSString *s, uint8_t *out_buf, size_t out_cap) {
    if (s == nil || out_buf == NULL || out_cap == 0) return 0;
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (d == nil || d.length == 0) return 0;
    size_t n = d.length;
    if (n > out_cap) {
        // Truncate cleanly on a newline boundary when writing newline-separated lists.
        const uint8_t *p = (const uint8_t *)d.bytes;
        size_t cut = out_cap;
        while (cut > 0 && p[cut - 1] != '\n') {
            cut--;
        }
        n = cut;
    }
    if (n > 0) {
        memcpy(out_buf, d.bytes, n);
    }
    return (int32_t)n;
}

static BOOL cl_is_real_dir(NSString *path) {
    if (path == nil || path.length == 0) return NO;
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return NO;
    return S_ISDIR(st.st_mode);
}

static NSString *cl_read_bundle_id_from_dir(NSString *bundlePath) {
    if (bundlePath == nil || bundlePath.length == 0) return nil;
    NSString *p1 = [bundlePath stringByAppendingPathComponent:@"Contents/Info.plist"];
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:p1];
    if (dict == nil) {
        NSString *p2 = [bundlePath stringByAppendingPathComponent:@"Info.plist"];
        dict = [NSDictionary dictionaryWithContentsOfFile:p2];
    }
    if (![dict isKindOfClass:[NSDictionary class]]) return nil;
    id raw = dict[@"CFBundleIdentifier"];
    if ([raw isKindOfClass:[NSString class]]) {
        NSString *trimmed = [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length > 0) return trimmed;
    }
    return nil;
}

static BOOL cl_is_bundle_name(NSString *name) {
    NSString *low = name.lowercaseString;
    return [low hasSuffix:@".app"]
        || [low hasSuffix:@".prefpane"]
        || [low hasSuffix:@".saver"]
        || [low hasSuffix:@".qlgenerator"]
        || [low hasSuffix:@".mdimporter"]
        || [low hasSuffix:@".appex"]
        || [low hasSuffix:@".xpc"]
        || [low hasSuffix:@".systemextension"]
        || [low hasSuffix:@".plugin"]
        || [low hasSuffix:@".bundle"]
        || [low hasSuffix:@".framework"];
}

static void cl_collect_nested_bundles_rec(NSString *dir, int depth, int *budget, NSMutableSet<NSString *> *outSet, NSFileManager *fm) {
    if (depth > 3 || *budget <= 0 || !cl_is_real_dir(dir)) return;
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *name in items) {
        if (*budget <= 0) break;
        (*budget)--;
        if ([name hasPrefix:@"."] || [name isEqualToString:@"Resources"] || [name isEqualToString:@"_CodeSignature"] || [name isEqualToString:@"node_modules"] || [name hasSuffix:@".lproj"]) {
            continue;
        }
        NSString *full = [dir stringByAppendingPathComponent:name];
        if (!cl_is_real_dir(full)) continue;
        if (cl_is_bundle_name(name)) {
            NSString *bid = cl_read_bundle_id_from_dir(full);
            if (bid.length > 0) {
                [outSet addObject:bid.lowercaseString];
            }
        }
        if (depth < 3) {
            cl_collect_nested_bundles_rec(full, depth + 1, budget, outSet, fm);
        }
    }
}

static void cl_collect_nested_bundles(NSString *appPath, NSMutableSet<NSString *> *outSet) {
    NSString *contents = [appPath stringByAppendingPathComponent:@"Contents"];
    if (!cl_is_real_dir(contents)) return;
    int budget = 500;
    cl_collect_nested_bundles_rec(contents, 0, &budget, outSet, [NSFileManager defaultManager]);
}

int32_t cp_cleanup_read_bundle_id(
    const uint8_t *path_bytes,
    size_t         path_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        NSString *path = cl_nsstr(path_bytes, path_len);
        if (path.length == 0) return 0;
        NSString *bid = cl_read_bundle_id_from_dir(path);
        if (bid == nil || bid.length == 0) return 0;
        return cl_write_utf8(bid, out_buf, out_cap);
    }
}

int32_t cp_cleanup_collect_bundle_ids(
    const uint8_t *roots_bytes,
    size_t         roots_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        NSMutableSet<NSString *> *ids = [NSMutableSet setWithCapacity:256];
        NSFileManager *fm = [NSFileManager defaultManager];

        // Include every currently running application's bundle identifier.
        for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
            if (app.bundleIdentifier.length > 0) {
                [ids addObject:app.bundleIdentifier.lowercaseString];
            }
        }

        NSString *rootsStr = cl_nsstr(roots_bytes, roots_len);
        NSArray<NSString *> *roots = [rootsStr componentsSeparatedByString:@"\n"];
        for (NSString *rawRoot in roots) {
            NSString *root = [rawRoot stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (root.length == 0 || !cl_is_real_dir(root)) continue;
            NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:root error:nil];
            for (NSString *name in items) {
                if ([name hasPrefix:@"."]) continue;
                NSString *full = [root stringByAppendingPathComponent:name];
                if (!cl_is_real_dir(full)) continue;
                if (cl_is_bundle_name(name)) {
                    NSString *bid = cl_read_bundle_id_from_dir(full);
                    if (bid.length > 0) [ids addObject:bid.lowercaseString];
                    if ([name.lowercaseString hasSuffix:@".app"]) {
                        cl_collect_nested_bundles(full, ids);
                    }
                } else {
                    // One level of organization subfolder (e.g. /Applications/Cisco)
                    NSArray<NSString *> *sub = [fm contentsOfDirectoryAtPath:full error:nil];
                    for (NSString *sname in sub) {
                        if ([sname hasPrefix:@"."] || !cl_is_bundle_name(sname)) continue;
                        NSString *sfull = [full stringByAppendingPathComponent:sname];
                        if (!cl_is_real_dir(sfull)) continue;
                        NSString *bid = cl_read_bundle_id_from_dir(sfull);
                        if (bid.length > 0) [ids addObject:bid.lowercaseString];
                        if ([sname.lowercaseString hasSuffix:@".app"]) {
                            cl_collect_nested_bundles(sfull, ids);
                        }
                    }
                }
            }
        }

        NSString *joined = [[ids allObjects] componentsJoinedByString:@"\n"];
        return cl_write_utf8(joined, out_buf, out_cap);
    }
}

static NSString *cl_extract_enclosing_app_path(NSString *execPath) {
    if (execPath == nil || execPath.length == 0) return nil;
    NSRange r = [execPath rangeOfString:@".app/" options:NSCaseInsensitiveSearch];
    if (r.location == NSNotFound) return nil;
    return [execPath substringToIndex:(r.location + 4)];
}

int32_t cp_cleanup_collect_helper_ids(
    const uint8_t *roots_bytes,
    size_t         roots_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        NSMutableSet<NSString *> *ids = [NSMutableSet setWithCapacity:128];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *rootsStr = cl_nsstr(roots_bytes, roots_len);
        NSArray<NSString *> *roots = [rootsStr componentsSeparatedByString:@"\n"];

        for (NSString *rawRoot in roots) {
            NSString *root = [rawRoot stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (root.length == 0 || !cl_is_real_dir(root)) continue;
            NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:root error:nil];
            for (NSString *name in items) {
                if ([name hasPrefix:@"."]) continue;
                NSString *full = [root stringByAppendingPathComponent:name];
                NSString *low = name.lowercaseString;
                if ([low hasSuffix:@".plist"] && low.length > 6) {
                    [ids addObject:[low substringToIndex:(low.length - 6)]];
                    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:full];
                    if ([dict isKindOfClass:[NSDictionary class]]) {
                        id lbl = dict[@"Label"];
                        if ([lbl isKindOfClass:[NSString class]] && [(NSString *)lbl length] > 0) {
                            [ids addObject:[(NSString *)lbl lowercaseString]];
                        }
                        id assoc = dict[@"AssociatedBundleIdentifiers"];
                        if ([assoc isKindOfClass:[NSString class]] && [(NSString *)assoc length] > 0) {
                            [ids addObject:[(NSString *)assoc lowercaseString]];
                        } else if ([assoc isKindOfClass:[NSArray class]]) {
                            for (id el in (NSArray *)assoc) {
                                if ([el isKindOfClass:[NSString class]] && [(NSString *)el length] > 0) {
                                    [ids addObject:[(NSString *)el lowercaseString]];
                                }
                            }
                        }
                        id mach = dict[@"MachServices"];
                        if ([mach isKindOfClass:[NSDictionary class]]) {
                            for (id k in [(NSDictionary *)mach allKeys]) {
                                if ([k isKindOfClass:[NSString class]] && [(NSString *)k length] > 0) {
                                    [ids addObject:[(NSString *)k lowercaseString]];
                                }
                            }
                        }
                        NSString *prog = nil;
                        if ([dict[@"Program"] isKindOfClass:[NSString class]]) {
                            prog = dict[@"Program"];
                        } else if ([dict[@"ProgramArguments"] isKindOfClass:[NSArray class]] && [(NSArray *)dict[@"ProgramArguments"] count] > 0) {
                            id first = [(NSArray *)dict[@"ProgramArguments"] firstObject];
                            if ([first isKindOfClass:[NSString class]]) prog = first;
                        }
                        NSString *appPath = cl_extract_enclosing_app_path(prog);
                        if (appPath != nil) {
                            NSString *bid = cl_read_bundle_id_from_dir(appPath);
                            if (bid.length > 0) [ids addObject:bid.lowercaseString];
                        }
                    }
                } else {
                    [ids addObject:low];
                }
            }
        }

        NSString *joined = [[ids allObjects] componentsJoinedByString:@"\n"];
        return cl_write_utf8(joined, out_buf, out_cap);
    }
}

int32_t cp_cleanup_is_bundle_installed_ls(
    const uint8_t *bid_bytes,
    size_t         bid_len
) {
    @autoreleasepool {
        NSString *bid = cl_nsstr(bid_bytes, bid_len);
        if (bid.length == 0) return 0;
        NSArray<NSURL *> *urls = [[NSWorkspace sharedWorkspace] URLsForApplicationsWithBundleIdentifier:bid];
        if (urls != nil && urls.count > 0) {
            return 1;
        }
        NSString *low = bid.lowercaseString;
        for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
            if (app.bundleIdentifier.length > 0 && [app.bundleIdentifier.lowercaseString isEqualToString:low]) {
                return 1;
            }
        }
        return 0;
    }
}

int32_t cp_cleanup_is_app_running(
    const uint8_t *bid_bytes,
    size_t         bid_len
) {
    @autoreleasepool {
        NSString *bid = cl_nsstr(bid_bytes, bid_len);
        if (bid.length == 0) return 0;
        NSString *low = bid.lowercaseString;
        for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
            if (app.bundleIdentifier.length > 0 && [app.bundleIdentifier.lowercaseString isEqualToString:low]) {
                return 1;
            }
        }
        return 0;
    }
}

int64_t cp_cleanup_spotlight_last_used_ns(
    const uint8_t *path_bytes,
    size_t         path_len
) {
    @autoreleasepool {
        NSString *path = cl_nsstr(path_bytes, path_len);
        if (path.length == 0) return 0;

        // 1. Explicit Spotlight metadata xattr `com.apple.metadata:kMDItemLastUsedDate` (never mtime/atime).
        const char *cpath = path.fileSystemRepresentation;
        ssize_t sz = getxattr(cpath, "com.apple.metadata:kMDItemLastUsedDate", NULL, 0, 0, XATTR_NOFOLLOW);
        if (sz > 0 && sz <= 4096) {
            NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)sz];
            ssize_t got = getxattr(cpath, "com.apple.metadata:kMDItemLastUsedDate", buf.mutableBytes, (size_t)sz, 0, XATTR_NOFOLLOW);
            if (got > 0) {
                id obj = [NSPropertyListSerialization propertyListWithData:buf
                                                                   options:NSPropertyListImmutable
                                                                    format:NULL
                                                                     error:NULL];
                if ([obj isKindOfClass:[NSDate class]]) {
                    double secs = [(NSDate *)obj timeIntervalSince1970];
                    if (secs > 0.0) {
                        return (int64_t)(secs * 1000000000.0);
                    }
                }
            }
        }

        // 2. Spotlight index (`kMDItemLastUsedDate`). Require `kMDItemUseCount` or `kMDItemUsedDates`
        //    so unindexed directories where macOS synthesizes mtime as LastUsedDate are skipped cleanly.
        MDItemRef item = MDItemCreate(kCFAllocatorDefault, (__bridge CFStringRef)path);
        if (item != NULL) {
            id rawDate = CFBridgingRelease(MDItemCopyAttribute(item, kMDItemLastUsedDate));
            id useCount = CFBridgingRelease(MDItemCopyAttribute(item, CFSTR("kMDItemUseCount")));
            id usedDates = CFBridgingRelease(MDItemCopyAttribute(item, CFSTR("kMDItemUsedDates")));
            CFRelease(item);
            BOOL hasUsageRecord = ([useCount isKindOfClass:[NSNumber class]] && [(NSNumber *)useCount longLongValue] > 0)
                || ([usedDates isKindOfClass:[NSArray class]] && [(NSArray *)usedDates count] > 0);
            if (hasUsageRecord && [rawDate isKindOfClass:[NSDate class]]) {
                double secs = [(NSDate *)rawDate timeIntervalSince1970];
                if (secs > 0.0) {
                    return (int64_t)(secs * 1000000000.0);
                }
            }
        }
        return 0;
    }
}

int32_t cp_cleanup_is_screen_capture(
    const uint8_t *path_bytes,
    size_t         path_len
) {
    @autoreleasepool {
        NSString *path = cl_nsstr(path_bytes, path_len);
        if (path.length == 0) return 0;

        const char *cpath = path.fileSystemRepresentation;
        ssize_t sz = getxattr(cpath, "com.apple.metadata:kMDItemIsScreenCapture", NULL, 0, 0, XATTR_NOFOLLOW);
        if (sz > 0 && sz <= 512) {
            NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)sz];
            ssize_t got = getxattr(cpath, "com.apple.metadata:kMDItemIsScreenCapture", buf.mutableBytes, (size_t)sz, 0, XATTR_NOFOLLOW);
            if (got > 0) {
                id obj = [NSPropertyListSerialization propertyListWithData:buf
                                                                   options:NSPropertyListImmutable
                                                                    format:NULL
                                                                     error:NULL];
                if ([obj isKindOfClass:[NSNumber class]] && [(NSNumber *)obj boolValue]) {
                    return 1;
                }
            }
        }

        MDItemRef item = MDItemCreate(kCFAllocatorDefault, (__bridge CFStringRef)path);
        if (item != NULL) {
            id raw = CFBridgingRelease(MDItemCopyAttribute(item, CFSTR("kMDItemIsScreenCapture")));
            CFRelease(item);
            if ([raw isKindOfClass:[NSNumber class]] && [(NSNumber *)raw boolValue]) {
                return 1;
            }
        }
        return 0;
    }
}

// Temporary bounded hardlink deduplication table (allocated on demand and freed before return).
typedef struct {
    dev_t dev;
    ino_t ino;
    uint8_t used;
} ClInoSlot;

static BOOL cl_ino_seen_or_insert(ClInoSlot *tab, size_t mask, dev_t dev, ino_t ino) {
    uint64_t h = ((uint64_t)dev * 11400714819323198485ULL) ^ ((uint64_t)ino * 14029467366897019727ULL);
    size_t idx = (size_t)h & mask;
    for (size_t probe = 0; probe < 64; probe++) {
        size_t pos = (idx + probe) & mask;
        if (!tab[pos].used) {
            tab[pos].dev = dev;
            tab[pos].ino = ino;
            tab[pos].used = 1;
            return NO;
        }
        if (tab[pos].dev == dev && tab[pos].ino == ino) {
            return YES;
        }
    }
    return NO;
}

static BOOL cl_skip_tcc_sensitive_dir(const char *name) {
    if (name == NULL || name[0] == '\0') return NO;
    if (strcmp(name, "Mobile Documents") == 0) return YES;
    size_t len = strlen(name);
    if (len > 14 && strcasecmp(name + len - 14, ".photoslibrary") == 0) return YES;
    if (len > 10 && strcasecmp(name + len - 10, ".tvlibrary") == 0) return YES;
    if (len > 13 && strcasecmp(name + len - 13, ".musiclibrary") == 0) return YES;
    return NO;
}

int32_t cp_cleanup_measure_dirs_bytes(
    const uint8_t *dirs_bytes,
    size_t         dirs_len,
    uint64_t       gen,
    uint64_t      *out_bytes,
    int32_t       *out_complete
) {
    if (out_bytes != NULL) *out_bytes = 0;
    if (out_complete != NULL) *out_complete = 0;

    @autoreleasepool {
        NSString *dirsStr = cl_nsstr(dirs_bytes, dirs_len);
        NSArray<NSString *> *rawDirs = [dirsStr componentsSeparatedByString:@"\n"];
        NSMutableArray<NSString *> *validDirs = [NSMutableArray arrayWithCapacity:rawDirs.count];
        NSMutableSet<NSString *> *seenRoots = [NSMutableSet set];

        for (NSString *raw in rawDirs) {
            NSString *p = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            while (p.length > 1 && [p hasSuffix:@"/"]) {
                p = [p substringToIndex:(p.length - 1)];
            }
            if (p.length == 0 || [seenRoots containsObject:p]) continue;
            [seenRoots addObject:p];

            struct stat st;
            if (lstat(p.fileSystemRepresentation, &st) != 0) {
                if (errno == ENOENT || errno == ENOTDIR) {
                    continue; // Missing folder legitimately contributes 0 bytes.
                }
                // Permission error on a requested root -> incomplete (fold into Other).
                return 0;
            }
            if (S_ISDIR(st.st_mode)) {
                [validDirs addObject:p];
            }
        }

        if (validDirs.count == 0) {
            if (out_bytes != NULL) *out_bytes = 0;
            if (out_complete != NULL) *out_complete = 1;
            return 0;
        }

        char **argv = (char **)calloc(validDirs.count + 1, sizeof(char *));
        if (argv == NULL) return -1;
        for (NSUInteger i = 0; i < validDirs.count; i++) {
            argv[i] = strdup(validDirs[i].fileSystemRepresentation);
        }

        const size_t tab_cap = 65536;
        ClInoSlot *ino_tab = (ClInoSlot *)calloc(tab_cap, sizeof(ClInoSlot));
        uint64_t total_bytes = 0;
        BOOL complete = YES;
        uint64_t steps = 0;

        FTS *fts = fts_open(argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
        if (fts == NULL) {
            complete = NO;
        } else {
            FTSENT *ent = NULL;
            while ((ent = fts_read(fts)) != NULL) {
                if ((++steps & 511ULL) == 0 && gen != 0) {
                    uint64_t cur = atomic_load_explicit(&g_cleanup_active_gen, memory_order_relaxed);
                    if (cur != 0 && cur != gen) {
                        complete = NO;
                        break;
                    }
                }
                if (ent->fts_info == FTS_D) {
                    if (ent->fts_statp != NULL && (ent->fts_statp->st_flags & SF_DATALESS) != 0) {
                        fts_set(fts, ent, FTS_SKIP);
                        continue;
                    }
                    if (ent->fts_level > 0 && cl_skip_tcc_sensitive_dir(ent->fts_name)) {
                        fts_set(fts, ent, FTS_SKIP);
                        continue;
                    }
                } else if (ent->fts_info == FTS_DNR || ent->fts_info == FTS_ERR || ent->fts_info == FTS_NS) {
                    if (ent->fts_errno == EACCES || ent->fts_errno == EPERM) {
                        // A root-level TCC-denied folder makes the category incomplete (fold into Other).
                        if (ent->fts_level == 0) {
                            complete = NO;
                            break;
                        }
                    }
                } else if (ent->fts_info == FTS_F) {
                    const struct stat *st = ent->fts_statp;
                    if (st == NULL) continue;
                    // Never download or count cloud-only dataless files as local bytes.
                    if ((st->st_flags & SF_DATALESS) != 0) continue;
                    if (st->st_nlink > 1 && ino_tab != NULL) {
                        if (cl_ino_seen_or_insert(ino_tab, tab_cap - 1, st->st_dev, st->st_ino)) {
                            continue;
                        }
                    }
                    uint64_t on_disk = (uint64_t)st->st_blocks * 512ULL;
                    total_bytes += on_disk;
                }
            }
            fts_close(fts);
        }

        if (ino_tab != NULL) free(ino_tab);
        for (NSUInteger i = 0; i < validDirs.count; i++) {
            if (argv[i] != NULL) free(argv[i]);
        }
        free(argv);

        if (complete) {
            if (out_bytes != NULL) *out_bytes = total_bytes;
            if (out_complete != NULL) *out_complete = 1;
        } else {
            if (out_bytes != NULL) *out_bytes = 0;
            if (out_complete != NULL) *out_complete = 0;
        }
        return 0;
    }
}

// ---------- Safe Docker / OrbStack probing & hard-timeout command execution ----------

static uint64_t cl_monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000LL);
}

static BOOL cl_is_unix_socket(const char *path) {
    if (path == NULL || path[0] == '\0') return NO;
    struct stat st;
    if (stat(path, &st) != 0) return NO;
    return S_ISSOCK(st.st_mode) ? YES : NO;
}

// Directly pings a running Docker Engine UNIX socket with `GET /_ping` and a hard timeout.
// Returns: 1 = 200 OK (responsive), 0 = refused/not running, -2 = timed out.
// Never spawns any CLI or helper, so it can NEVER launch Docker Desktop or OrbStack.
static int32_t cl_ping_docker_unix_socket(const char *sock_path, int32_t timeout_ms) {
    if (sock_path == NULL || sock_path[0] == '\0') return 0;
    if (timeout_ms < 200) timeout_ms = 200;
    if (timeout_ms > 2500) timeout_ms = 2500;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(sock_path) >= sizeof(addr.sun_path)) return 0;
    strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return 0;

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }

    uint64_t deadline = cl_monotonic_ms() + (uint64_t)timeout_ms;
    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc < 0) {
        if (errno != EINPROGRESS && errno != EAGAIN) {
            close(fd);
            return 0; // ECONNREFUSED / ENOENT -> daemon not running
        }
        uint64_t now = cl_monotonic_ms();
        int rem = (now < deadline) ? (int)(deadline - now) : 0;
        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        int pr = poll(&pfd, 1, rem);
        if (pr <= 0) {
            close(fd);
            return (pr == 0) ? -2 : 0;
        }
        int so_err = 0;
        socklen_t slen = sizeof(so_err);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) != 0 || so_err != 0) {
            close(fd);
            return 0;
        }
    }

    static const char req[] = "GET /_ping HTTP/1.0\r\nHost: localhost\r\n\r\n";
    size_t sent = 0;
    size_t req_len = sizeof(req) - 1;
    while (sent < req_len) {
        uint64_t now = cl_monotonic_ms();
        if (now >= deadline) {
            close(fd);
            return -2;
        }
        ssize_t n = write(fd, req + sent, req_len - sent);
        if (n > 0) {
            sent += (size_t)n;
        } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
            int pr = poll(&pfd, 1, (int)(deadline - now));
            if (pr <= 0) {
                close(fd);
                return (pr == 0) ? -2 : 0;
            }
        } else {
            close(fd);
            return 0;
        }
    }

    char resp[512];
    size_t got = 0;
    while (got + 1 < sizeof(resp)) {
        uint64_t now = cl_monotonic_ms();
        if (now >= deadline) {
            close(fd);
            return -2;
        }
        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int pr = poll(&pfd, 1, (int)(deadline - now));
        if (pr == 0) {
            close(fd);
            return -2;
        }
        if (pr < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return 0;
        }
        ssize_t n = read(fd, resp + got, sizeof(resp) - 1 - got);
        if (n > 0) {
            got += (size_t)n;
            resp[got] = '\0';
            if (strstr(resp, "\r\n\r\n") != NULL) break;
        } else if (n == 0) {
            break;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    close(fd);
    resp[got] = '\0';
    if (got > 0 && strstr(resp, "200 OK") != NULL) {
        return 1;
    }
    return 0;
}

static const char *cl_find_docker_binary(void) {
    static const char *const kBins[] = {
        "/usr/local/bin/docker",
        "/opt/homebrew/bin/docker",
        "/Applications/OrbStack.app/Contents/MacOS/xbin/docker",
        "/Applications/Docker.app/Contents/Resources/bin/docker",
    };
    for (size_t i = 0; i < sizeof(kBins) / sizeof(kBins[0]); i++) {
        if (access(kBins[i], X_OK) == 0) {
            return kBins[i];
        }
    }
    return NULL;
}

// Probes whether a Docker/OrbStack daemon is ALREADY running and responsive.
// Returns:
//   1 = OrbStack running & responsive
//   2 = Docker running & responsive
//   0 = Not running (no socket, no binary, or ECONNREFUSED)
//  -2 = Socket exists but `/_ping` timed out (e.g. stalled OrbStack helper)
int32_t cp_cleanup_docker_probe_socket(
    const uint8_t *home_bytes,
    size_t         home_len,
    int32_t        allow_system_sock,
    int32_t        timeout_ms,
    uint8_t       *out_sock_buf,
    size_t         out_sock_cap,
    uint8_t       *out_bin_buf,
    size_t         out_bin_cap,
    int32_t       *out_sock_len,
    int32_t       *out_bin_len
) {
    if (out_sock_len != NULL) *out_sock_len = 0;
    if (out_bin_len != NULL) *out_bin_len = 0;

    @autoreleasepool {
        NSString *home = cl_nsstr(home_bytes, home_len);
        NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithCapacity:3];
        if (home.length > 0) {
            [candidates addObject:[home stringByAppendingPathComponent:@".orbstack/run/docker.sock"]];
        }
        if (allow_system_sock != 0) {
            [candidates addObject:@"/var/run/docker.sock"];
        }
        if (home.length > 0) {
            [candidates addObject:[home stringByAppendingPathComponent:@".docker/run/docker.sock"]];
        }

        const char *bin = cl_find_docker_binary();
        if (bin == NULL) return 0;

        BOOL saw_timeout = NO;
        NSMutableSet<NSString *> *seen_real = [NSMutableSet set];

        for (NSString *cand in candidates) {
            const char *cpath = cand.fileSystemRepresentation;
            if (!cl_is_unix_socket(cpath)) continue;

            char resolved[PATH_MAX];
            const char *real_p = realpath(cpath, resolved);
            NSString *realStr = real_p != NULL ? [NSString stringWithUTF8String:real_p] : cand;
            if ([seen_real containsObject:realStr]) continue;
            [seen_real addObject:realStr];

            int32_t ping = cl_ping_docker_unix_socket(cpath, timeout_ms);
            if (ping == 1) {
                int32_t sl = cl_write_utf8(cand, out_sock_buf, out_sock_cap);
                int32_t bl = cl_write_utf8([NSString stringWithUTF8String:bin], out_bin_buf, out_bin_cap);
                if (out_sock_len != NULL) *out_sock_len = sl;
                if (out_bin_len != NULL) *out_bin_len = bl;
                BOOL is_orb = [cand containsString:@".orbstack"] || [realStr containsString:@".orbstack"];
                return is_orb ? 1 : 2;
            }
            if (ping == -2) {
                saw_timeout = YES;
            }
        }
        return saw_timeout ? -2 : 0;
    }
}

static BOOL cl_is_allowed_docker_bin(const char *bin_path) {
    if (bin_path == NULL || bin_path[0] == '\0') return NO;
    static const char *const kAllowed[] = {
        "/usr/local/bin/docker",
        "/opt/homebrew/bin/docker",
        "/Applications/OrbStack.app/Contents/MacOS/xbin/docker",
        "/Applications/Docker.app/Contents/Resources/bin/docker",
        "/bin/echo",
        "/bin/sleep",
    };
    for (size_t i = 0; i < sizeof(kAllowed) / sizeof(kAllowed[0]); i++) {
        if (strcmp(bin_path, kAllowed[i]) == 0) return YES;
    }
    return NO;
}

// C-level defense-in-depth safety guard for Docker CLI commands.
// Strict subcommand allowlist; rejects `-f`/`--force*`, volume commands, `system prune`,
// `image prune`, and blanket `builder prune`.
static BOOL cl_docker_args_safe(char *const *argv, int argc) {
    if (argc < 2 || argv[0] == NULL) return NO;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (a == NULL || a[0] == '\0') return NO;
        if (strcasecmp(a, "-f") == 0
            || strcasecmp(a, "--force") == 0
            || strncasecmp(a, "--force=", 8) == 0) return NO;
        if (strcasecmp(a, "volume") == 0 || strcasecmp(a, "volumes") == 0) return NO;
    }

    // Test-only sleep timeout harness: allow `/bin/sleep <digits>`.
    if (strcmp(argv[0], "/bin/sleep") == 0) {
        if (argc != 2 || argv[1][0] < '0' || argv[1][0] > '9') return NO;
        for (const char *p = argv[1]; *p != '\0'; p++) {
            if (*p < '0' || *p > '9') return NO;
        }
        return YES;
    }

    const char *sub = argv[1];
    if (strcmp(sub, "info") == 0) {
        return (argc == 2 || (argc == 4 && strcmp(argv[2], "--format") == 0));
    }
    if (strcmp(sub, "ps") == 0 || strcmp(sub, "images") == 0) {
        for (int i = 2; i < argc; i++) {
            const char *a = argv[i];
            if (strcmp(a, "-a") == 0 || strcmp(a, "--all") == 0 || strcmp(a, "--no-trunc") == 0) continue;
            if (strcmp(a, "--format") == 0 && i + 1 < argc) { i++; continue; }
            return NO;
        }
        return YES;
    }
    if (strcmp(sub, "system") == 0) {
        if (argc < 3 || strcmp(argv[2], "df") != 0) return NO;
        for (int i = 3; i < argc; i++) {
            const char *a = argv[i];
            if (strcmp(a, "-v") == 0 || strcmp(a, "--verbose") == 0) continue;
            if (strcmp(a, "--format") == 0 && i + 1 < argc) { i++; continue; }
            return NO;
        }
        return YES;
    }
    if (strcmp(sub, "builder") == 0) {
        if (argc >= 3 && strcmp(argv[2], "du") == 0) {
            return (argc == 3 || (argc == 4 && strcmp(argv[3], "--verbose") == 0));
        }
        // Only allow `docker builder prune --filter id=<exact_id>` (never blanket builder prune).
        return (argc == 5
            && strcmp(argv[2], "prune") == 0
            && strcmp(argv[3], "--filter") == 0
            && strncmp(argv[4], "id=", 3) == 0
            && argv[4][3] != '\0'
            && argv[4][3] != '*');
    }
    if (strcmp(sub, "rm") == 0 || strcmp(sub, "rmi") == 0) {
        return (argc == 3 && argv[2][0] != '-');
    }
    return NO;
}

// Runs a Docker CLI command with a hard monotonic timeout (posix_spawn + setpgid + poll + SIGKILL).
// Returns: >= 0 child exit code, -1 spawn/invalid error, -2 timed out (killed), -3 safety guard rejected.
int32_t cp_cleanup_run_docker_timeout(
    const uint8_t *bin_bytes,
    size_t         bin_len,
    const uint8_t *sock_bytes,
    size_t         sock_len,
    const uint8_t *args_nl_bytes,
    size_t         args_nl_len,
    const uint8_t *stdin_bytes,
    size_t         stdin_len,
    int32_t        timeout_ms,
    uint8_t       *out_buf,
    size_t         out_cap,
    int32_t       *out_len
) {
    if (out_len != NULL) *out_len = 0;
    if (bin_bytes == NULL || bin_len == 0 || args_nl_bytes == NULL || args_nl_len == 0) return -1;
    if (timeout_ms < 200) timeout_ms = 200;
    if (timeout_ms > 5000) timeout_ms = 5000;

    @autoreleasepool {
        NSString *binStr = cl_nsstr(bin_bytes, bin_len);
        NSString *sockStr = cl_nsstr(sock_bytes, sock_len);
        NSString *argsStr = cl_nsstr(args_nl_bytes, args_nl_len);
        if (binStr.length == 0) return -1;
        const char *binC = binStr.fileSystemRepresentation;
        if (binC == NULL || !cl_is_allowed_docker_bin(binC)) return -3;

        NSArray<NSString *> *parts = [argsStr componentsSeparatedByString:@"\n"];
        NSMutableArray<NSString *> *cleanArgs = [NSMutableArray arrayWithCapacity:parts.count + 1];
        [cleanArgs addObject:binStr];
        for (NSString *p in parts) {
            if (p.length > 0) [cleanArgs addObject:p];
        }
        int argc = (int)cleanArgs.count;
        if (argc < 2 || argc > 32) return -1;

        char *argv[33];
        for (int i = 0; i < argc; i++) {
            argv[i] = strdup(cleanArgs[i].UTF8String);
        }
        argv[argc] = NULL;

        if (!cl_docker_args_safe(argv, argc)) {
            for (int i = 0; i < argc; i++) free(argv[i]);
            return -3;
        }
        if (access(binC, X_OK) != 0) {
            for (int i = 0; i < argc; i++) free(argv[i]);
            return -1;
        }

        int stdout_pipe[2] = { -1, -1 };
        int stdin_pipe[2] = { -1, -1 };
        if (pipe(stdout_pipe) != 0) {
            for (int i = 0; i < argc; i++) free(argv[i]);
            return -1;
        }
        if (stdin_bytes != NULL && stdin_len > 0) {
            if (pipe(stdin_pipe) != 0) {
                close(stdout_pipe[0]);
                close(stdout_pipe[1]);
                for (int i = 0; i < argc; i++) free(argv[i]);
                return -1;
            }
            (void)fcntl(stdin_pipe[1], F_SETNOSIGPIPE, 1);
            int sfl = fcntl(stdin_pipe[1], F_GETFL, 0);
            if (sfl >= 0) (void)fcntl(stdin_pipe[1], F_SETFL, sfl | O_NONBLOCK);
        }

        NSString *dockerHost = sockStr.length > 0 ? [@"unix://" stringByAppendingString:sockStr] : nil;
        NSString *dockerHostEnv = dockerHost != nil ? [@"DOCKER_HOST=" stringByAppendingString:dockerHost] : nil;
        const char *homeC = getenv("HOME");
        char homeBuf[PATH_MAX + 16];
        homeBuf[0] = '\0';
        if (homeC != NULL && homeC[0] != '\0') {
            snprintf(homeBuf, sizeof(homeBuf), "HOME=%s", homeC);
        }
        char *envp[4] = {
            (char *)"PATH=/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin",
            NULL,
            NULL,
            NULL,
        };
        int ei = 1;
        if (homeBuf[0] != '\0') envp[ei++] = homeBuf;
        if (dockerHostEnv != nil) envp[ei++] = (char *)dockerHostEnv.UTF8String;

        posix_spawnattr_t attr;
        posix_spawn_file_actions_t fa;
        if (posix_spawnattr_init(&attr) != 0) {
            close(stdout_pipe[0]);
            close(stdout_pipe[1]);
            if (stdin_pipe[0] >= 0) { close(stdin_pipe[0]); close(stdin_pipe[1]); }
            for (int i = 0; i < argc; i++) free(argv[i]);
            return -1;
        }
        if (posix_spawn_file_actions_init(&fa) != 0) {
            posix_spawnattr_destroy(&attr);
            close(stdout_pipe[0]);
            close(stdout_pipe[1]);
            if (stdin_pipe[0] >= 0) { close(stdin_pipe[0]); close(stdin_pipe[1]); }
            for (int i = 0; i < argc; i++) free(argv[i]);
            return -1;
        }
        (void)posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT);
        (void)posix_spawnattr_setpgroup(&attr, 0);

        if (stdin_pipe[0] >= 0) {
            (void)posix_spawn_file_actions_adddup2(&fa, stdin_pipe[0], STDIN_FILENO);
            (void)posix_spawn_file_actions_addclose(&fa, stdin_pipe[0]);
            (void)posix_spawn_file_actions_addclose(&fa, stdin_pipe[1]);
        } else {
            (void)posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
        }
        (void)posix_spawn_file_actions_adddup2(&fa, stdout_pipe[1], STDOUT_FILENO);
        (void)posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
        (void)posix_spawn_file_actions_addclose(&fa, stdout_pipe[0]);
        (void)posix_spawn_file_actions_addclose(&fa, stdout_pipe[1]);

        pid_t pid = -1;
        int sp = posix_spawn(&pid, argv[0], &fa, &attr, argv, envp);
        posix_spawn_file_actions_destroy(&fa);
        posix_spawnattr_destroy(&attr);

        close(stdout_pipe[1]);
        if (stdin_pipe[0] >= 0) close(stdin_pipe[0]);

        if (sp != 0 || pid <= 0) {
            close(stdout_pipe[0]);
            if (stdin_pipe[1] >= 0) close(stdin_pipe[1]);
            for (int i = 0; i < argc; i++) free(argv[i]);
            return -1;
        }

        int fl = fcntl(stdout_pipe[0], F_GETFL, 0);
        if (fl >= 0) {
            (void)fcntl(stdout_pipe[0], F_SETFL, fl | O_NONBLOCK);
        }

        uint64_t deadline = cl_monotonic_ms() + (uint64_t)timeout_ms;
        size_t total = 0;
        size_t stdin_off = 0;
        BOOL stdin_open = (stdin_pipe[1] >= 0 && stdin_bytes != NULL && stdin_len > 0);
        if (!stdin_open && stdin_pipe[1] >= 0) {
            close(stdin_pipe[1]);
            stdin_pipe[1] = -1;
        }
        BOOL stdout_open = YES;
        BOOL timed_out = NO;
        uint8_t sink[1024];

        while (stdout_open || stdin_open) {
            uint64_t now = cl_monotonic_ms();
            if (now >= deadline) {
                timed_out = YES;
                break;
            }
            struct pollfd pfds[2];
            nfds_t nfds = 0;
            int out_idx = -1;
            int in_idx = -1;
            if (stdout_open) {
                out_idx = (int)nfds;
                pfds[nfds++] = (struct pollfd){ .fd = stdout_pipe[0], .events = POLLIN, .revents = 0 };
            }
            if (stdin_open) {
                in_idx = (int)nfds;
                pfds[nfds++] = (struct pollfd){ .fd = stdin_pipe[1], .events = POLLOUT, .revents = 0 };
            }
            int pr = poll(pfds, nfds, (int)(deadline - now));
            if (pr == 0) {
                timed_out = YES;
                break;
            }
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (in_idx >= 0 && (pfds[in_idx].revents & (POLLOUT | POLLERR | POLLHUP))) {
                while (stdin_off < stdin_len) {
                    ssize_t w = write(stdin_pipe[1], stdin_bytes + stdin_off, stdin_len - stdin_off);
                    if (w > 0) {
                        stdin_off += (size_t)w;
                    } else if (w < 0 && errno == EINTR) {
                        continue;
                    } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                        break;
                    } else {
                        stdin_off = stdin_len;
                        break;
                    }
                }
                if (stdin_off >= stdin_len) {
                    close(stdin_pipe[1]);
                    stdin_pipe[1] = -1;
                    stdin_open = NO;
                }
            }
            if (out_idx >= 0 && (pfds[out_idx].revents & (POLLIN | POLLHUP | POLLERR))) {
                ssize_t n = 0;
                if (out_buf != NULL && total < out_cap) {
                    n = read(stdout_pipe[0], out_buf + total, out_cap - total);
                    if (n > 0) total += (size_t)n;
                } else {
                    n = read(stdout_pipe[0], sink, sizeof(sink));
                }
                if (n == 0) {
                    stdout_open = NO;
                } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    stdout_open = NO;
                }
            }
        }

        if (stdin_pipe[1] >= 0) close(stdin_pipe[1]);
        close(stdout_pipe[0]);

        int status = 0;
        if (timed_out) {
            (void)kill(-pid, SIGKILL);
            (void)waitpid(pid, &status, 0);
            for (int i = 0; i < argc; i++) free(argv[i]);
            return -2;
        }

        // Wait briefly for process exit after stdout EOF; SIGKILL if it refuses to exit.
        for (;;) {
            pid_t w = waitpid(pid, &status, WNOHANG);
            if (w == pid) break;
            if (w < 0) break;
            if (cl_monotonic_ms() >= deadline) {
                (void)kill(-pid, SIGKILL);
                (void)waitpid(pid, &status, 0);
                for (int i = 0; i < argc; i++) free(argv[i]);
                return -2;
            }
            usleep(5000);
        }

        for (int i = 0; i < argc; i++) free(argv[i]);
        if (out_len != NULL) *out_len = (int32_t)total;
        if (WIFEXITED(status)) return (int32_t)WEXITSTATUS(status);
        return -1;
    }
}
