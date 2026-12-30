#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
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

enum {
    PLACES_EVT_NONE            = 0,
    PLACES_EVT_VOLUMES_CHANGED = 1,
    PLACES_EVT_EJECT_DONE      = 2,
    PLACES_EVT_EMPTY_TRASH     = 3,
};

typedef struct {
    int32_t kind;
    int32_t cg_wid;
} PlacesEvent;

@interface CpEjectResult : NSObject
@property (nonatomic, assign) BOOL ok;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *errorMsg;
@end

@implementation CpEjectResult
@end

static int             g_places_pipe[2] = { -1, -1 };
static BOOL            g_places_inited  = NO;
static pthread_mutex_t g_places_mu      = PTHREAD_MUTEX_INITIALIZER;
static PlacesEvent     g_places_q[64];
static int             g_places_head    = 0;
static int             g_places_tail    = 0;
static atomic_bool     g_volumes_dirty  = false;
static dispatch_queue_t g_eject_queue   = nil;
static NSMutableArray<CpEjectResult *> *g_eject_results = nil;

static void places_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static void places_signal_pipe(void) {
    int wfd = g_places_pipe[1];
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ign = write(wfd, &b, 1);
        (void)_ign;
    }
}

static void places_push_event(int32_t kind, int32_t cg_wid) {
    if (kind == PLACES_EVT_VOLUMES_CHANGED) {
        if (atomic_exchange(&g_volumes_dirty, true)) {
            places_signal_pipe();
            return;
        }
    }
    pthread_mutex_lock(&g_places_mu);
    int next = (g_places_tail + 1) % 64;
    if (next != g_places_head) {
        g_places_q[g_places_tail].kind = kind;
        g_places_q[g_places_tail].cg_wid = cg_wid;
        g_places_tail = next;
    }
    pthread_mutex_unlock(&g_places_mu);
    places_signal_pipe();
}

static int32_t places_key_window_cg_id(void) {
    if (![NSThread isMainThread] || NSApp == nil) return 0;
    NSWindow *w = [NSApp keyWindow] ?: [NSApp mainWindow];
    return (w != nil) ? (int32_t)w.windowNumber : 0;
}

static NSString *places_nsstr(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static NSString *places_clean_field(NSString *s) {
    if (s == nil || s.length == 0) return @"";
    NSString *c = [s stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    c = [c stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    c = [c stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return c;
}

static int32_t places_write_nsstring(NSString *s, uint8_t *out_buf, size_t out_cap) {
    if (out_buf == NULL || out_cap == 0 || s == nil || s.length == 0) return 0;
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (d == nil || d.length == 0) return 0;
    size_t n = d.length;
    if (n > out_cap) n = out_cap;
    memcpy(out_buf, d.bytes, n);
    return (int32_t)n;
}

@interface CpPlacesObserver : NSObject
@end

@implementation CpPlacesObserver
- (void)onVolumeChange:(NSNotification *)note {
    (void)note;
    places_push_event(PLACES_EVT_VOLUMES_CHANGED, 0);
}
- (void)onEmptyTrash:(id)sender {
    (void)sender;
    places_push_event(PLACES_EVT_EMPTY_TRASH, places_key_window_cg_id());
}
@end

static CpPlacesObserver *g_places_observer = nil;

int32_t cp_places_init(void) {
    if (g_places_inited) {
        return g_places_pipe[0];
    }
    if (pipe(g_places_pipe) != 0) {
        return -1;
    }
    places_set_nonblock_cloexec(g_places_pipe[0]);
    places_set_nonblock_cloexec(g_places_pipe[1]);
    g_eject_queue = dispatch_queue_create("com.crimsonpath.places.eject", DISPATCH_QUEUE_SERIAL);
    g_eject_results = [[NSMutableArray alloc] init];
    g_places_observer = [[CpPlacesObserver alloc] init];

    NSNotificationCenter *wsCenter = [[NSWorkspace sharedWorkspace] notificationCenter];
    [wsCenter addObserver:g_places_observer
                 selector:@selector(onVolumeChange:)
                     name:NSWorkspaceDidMountNotification
                   object:nil];
    [wsCenter addObserver:g_places_observer
                 selector:@selector(onVolumeChange:)
                     name:NSWorkspaceDidUnmountNotification
                   object:nil];
    [wsCenter addObserver:g_places_observer
                 selector:@selector(onVolumeChange:)
                     name:NSWorkspaceDidRenameVolumeNotification
                   object:nil];

    g_places_inited = YES;
    return g_places_pipe[0];
}

int32_t cp_places_poll_event(int32_t *out_kind, int32_t *out_cg_wid) {
    int rfd = g_places_pipe[0];
    if (rfd >= 0) {
        uint8_t drain[64];
        while (read(rfd, drain, sizeof(drain)) > 0) {}
    }
    int32_t has = 0;
    pthread_mutex_lock(&g_places_mu);
    if (g_places_head != g_places_tail) {
        PlacesEvent ev = g_places_q[g_places_head];
        g_places_head = (g_places_head + 1) % 64;
        if (ev.kind == PLACES_EVT_VOLUMES_CHANGED) {
            atomic_store(&g_volumes_dirty, false);
        }
        if (out_kind != NULL) *out_kind = ev.kind;
        if (out_cg_wid != NULL) *out_cg_wid = ev.cg_wid;
        has = 1;
    }
    pthread_mutex_unlock(&g_places_mu);
    return has;
}

int32_t cp_places_ensure_menus(void) {
    @autoreleasepool {
        if (NSApp == nil) return 0;
        NSMenu *mainMenu = [NSApp mainMenu];
        if (mainMenu == nil || [mainMenu numberOfItems] == 0) return 0;
        NSMenuItem *appMenuItem = [mainMenu itemAtIndex:0];
        NSMenu *appMenu = (appMenuItem != nil) ? [appMenuItem submenu] : nil;
        if (appMenu == nil) return 0;
        if ([appMenu itemWithTag:88920] != nil) return 1;

        if (g_places_observer == nil) {
            g_places_observer = [[CpPlacesObserver alloc] init];
        }

        unichar bs = NSBackspaceCharacter;
        NSString *bsKey = [NSString stringWithCharacters:&bs length:1];
        NSMenuItem *emptyItem = [[NSMenuItem alloc] initWithTitle:@"Empty Trash…"
                                                           action:@selector(onEmptyTrash:)
                                                    keyEquivalent:bsKey];
        [emptyItem setTag:88920];
        [emptyItem setKeyEquivalentModifierMask:(NSEventModifierFlagCommand | NSEventModifierFlagShift)];
        [emptyItem setTarget:g_places_observer];

        // Place right after Settings… (tag 88001) in the CrimsonPath app menu, matching Finder.
        NSInteger settingsIdx = [appMenu indexOfItemWithTag:88001];
        if (settingsIdx >= 0) {
            [appMenu insertItem:emptyItem atIndex:(settingsIdx + 1)];
        } else {
            [appMenu addItem:emptyItem];
        }
        return 1;
    }
}

// ---------- External & Network-Mounted Volumes ----------

static BOOL places_is_excluded_mount_path(NSString *path) {
    if (path == nil || path.length == 0) return YES;
    if ([path isEqualToString:@"/"]) return YES;
    if ([path hasPrefix:@"/System/Volumes"]) return YES;
    if ([path hasPrefix:@"/private/"]) return YES;
    if ([path isEqualToString:@"/dev"] || [path hasPrefix:@"/dev/"]) return YES;
    if ([path isEqualToString:@"/home"] || [path isEqualToString:@"/net"]) return YES;
    if ([path containsString:@"com.apple.TimeMachine.localsnapshots"]) return YES;
    return NO;
}

int32_t cp_places_list_volumes(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSArray<NSURLResourceKey> *keys = @[
            NSURLVolumeNameKey,
            NSURLVolumeLocalizedNameKey,
            NSURLVolumeIsInternalKey,
            NSURLVolumeIsLocalKey,
            NSURLVolumeIsRemovableKey,
            NSURLVolumeIsEjectableKey,
            NSURLVolumeIsRootFileSystemKey,
            NSURLVolumeIsBrowsableKey,
        ];
        NSArray<NSURL *> *vols = [[NSFileManager defaultManager]
            mountedVolumeURLsIncludingResourceValuesForKeys:keys
                                                    options:NSVolumeEnumerationSkipHiddenVolumes];
        if (vols == nil || vols.count == 0) return 0;

        NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
        for (NSURL *url in vols) {
            NSString *path = url.path;
            if (places_is_excluded_mount_path(path)) continue;

            NSDictionary<NSURLResourceKey, id> *vals = [url resourceValuesForKeys:keys error:nil];
            NSNumber *isRoot = vals[NSURLVolumeIsRootFileSystemKey];
            if (isRoot != nil && isRoot.boolValue) continue;

            NSNumber *isBrowsable = vals[NSURLVolumeIsBrowsableKey];
            if (isBrowsable != nil && !isBrowsable.boolValue) continue;

            NSNumber *isLocal = vals[NSURLVolumeIsLocalKey];
            NSNumber *isInternal = vals[NSURLVolumeIsInternalKey];
            NSNumber *isRemovable = vals[NSURLVolumeIsRemovableKey];
            NSNumber *isEjectable = vals[NSURLVolumeIsEjectableKey];

            BOOL isNetwork = (isLocal != nil && !isLocal.boolValue);
            BOOL isExternal = (isInternal != nil && !isInternal.boolValue)
                           || (isRemovable != nil && isRemovable.boolValue)
                           || (isEjectable != nil && isEjectable.boolValue);

            if (!isNetwork && !isExternal) continue;

            NSString *name = vals[NSURLVolumeLocalizedNameKey];
            if (name == nil || name.length == 0) name = vals[NSURLVolumeNameKey];
            if (name == nil || name.length == 0) name = [path lastPathComponent];
            if (name == nil || name.length == 0) continue;

            BOOL canEject = isNetwork
                         || (isEjectable != nil && isEjectable.boolValue)
                         || (isRemovable != nil && isRemovable.boolValue)
                         || (isInternal != nil && !isInternal.boolValue);

            [items addObject:@{
                @"name": places_clean_field(name),
                @"path": places_clean_field(path),
                @"network": @(isNetwork ? 1 : 0),
                @"ejectable": @(canEject ? 1 : 0),
            }];
        }

        [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [(NSString *)a[@"name"] localizedCaseInsensitiveCompare:(NSString *)b[@"name"]];
        }];

        NSMutableString *out = [NSMutableString string];
        for (NSDictionary *it in items) {
            [out appendFormat:@"%@\t%@\t%@\t%@\n",
                it[@"name"], it[@"path"], it[@"network"], it[@"ejectable"]];
        }
        return places_write_nsstring(out, out_buf, out_cap);
    }
}

static NSString *places_format_eject_error(NSString *volName, NSError *err) {
    NSString *label = (volName.length > 0) ? volName : @"volume";
    if (err == nil) {
        return [NSString stringWithFormat:@"Could not eject \"%@\".", label];
    }
    NSError *under = err.userInfo[NSUnderlyingErrorKey];
    NSString *desc = err.localizedDescription ?: @"";
    NSString *reason = err.localizedFailureReason ?: @"";
    NSString *uDesc = (under != nil) ? (under.localizedDescription ?: @"") : @"";
    NSString *combined = [[NSString stringWithFormat:@"%@ %@ %@", desc, reason, uDesc] lowercaseString];

    BOOL isBusy = (err.code == EBUSY)
               || (err.code == -47) // fBsyErr
               || (under != nil && (under.code == EBUSY || under.code == -47))
               || [combined containsString:@"busy"]
               || [combined containsString:@"in use"]
               || [combined containsString:@"dissented"]
               || [combined containsString:@"being used"];
    if (isBusy) {
        return [NSString stringWithFormat:@"Could not eject \"%@\" because it is in use.", label];
    }
    if (reason.length > 0 && ![desc containsString:reason]) {
        return [NSString stringWithFormat:@"Could not eject \"%@\": %@ (%@)", label, desc, reason];
    }
    if (desc.length > 0) {
        return [NSString stringWithFormat:@"Could not eject \"%@\": %@", label, desc];
    }
    return [NSString stringWithFormat:@"Could not eject \"%@\" (error %ld).", label, (long)err.code];
}

int32_t cp_places_eject_volume_async(const uint8_t *path_bytes, size_t path_len) {
    @autoreleasepool {
        NSString *path = places_nsstr(path_bytes, path_len);
        if (path.length == 0 || places_is_excluded_mount_path(path)) {
            return -1;
        }
        if (g_eject_queue == nil) {
            g_eject_queue = dispatch_queue_create("com.crimsonpath.places.eject", DISPATCH_QUEUE_SERIAL);
        }
        if (g_eject_results == nil) {
            g_eject_results = [[NSMutableArray alloc] init];
        }
        NSURL *url = [NSURL fileURLWithPath:path];
        NSString *volName = nil;
        [url getResourceValue:&volName forKey:NSURLVolumeLocalizedNameKey error:nil];
        if (volName.length == 0) volName = [path lastPathComponent];

        dispatch_async(g_eject_queue, ^{
            @autoreleasepool {
                NSError *err = nil;
                BOOL ok = [[NSWorkspace sharedWorkspace] unmountAndEjectDeviceAtURL:url error:&err];
                CpEjectResult *res = [[CpEjectResult alloc] init];
                res.ok = ok;
                res.path = places_clean_field(path);
                res.name = places_clean_field(volName ?: @"");
                res.errorMsg = ok ? @"" : places_clean_field(places_format_eject_error(volName, err));

                pthread_mutex_lock(&g_places_mu);
                [g_eject_results addObject:res];
                pthread_mutex_unlock(&g_places_mu);

                places_push_event(PLACES_EVT_EJECT_DONE, 0);
            }
        });
        return 1;
    }
}

int32_t cp_places_take_eject_result(int32_t *out_ok, uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        CpEjectResult *res = nil;
        pthread_mutex_lock(&g_places_mu);
        if (g_eject_results != nil && g_eject_results.count > 0) {
            res = g_eject_results[0];
            [g_eject_results removeObjectAtIndex:0];
        }
        pthread_mutex_unlock(&g_places_mu);
        if (res == nil) return 0;
        if (out_ok != NULL) *out_ok = res.ok ? 1 : 0;
        NSString *line = [NSString stringWithFormat:@"%@\t%@\t%@",
            res.path ?: @"", res.name ?: @"", res.errorMsg ?: @""];
        return places_write_nsstring(line, out_buf, out_cap);
    }
}

// ---------- Cloud Storage Discovery (Dropbox & Google Drive — zero downloads) ----------

static BOOL places_is_dir_no_download(const char *cpath) {
    if (cpath == NULL || cpath[0] == '\0') return NO;
    struct stat st;
    if (stat(cpath, &st) != 0) return NO;
    return S_ISDIR(st.st_mode) ? YES : NO;
}

static NSString *places_canonical_path(NSString *path) {
    if (path == nil || path.length == 0) return @"";
    char resolved[PATH_MAX];
    if (realpath([path fileSystemRepresentation], resolved) != NULL) {
        NSString *r = [NSString stringWithUTF8String:resolved];
        if (r != nil) return r;
    }
    return [path stringByStandardizingPath];
}

int32_t cp_places_discover_cloud_drives(
    const uint8_t *home_bytes,
    size_t         home_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        NSString *home = places_nsstr(home_bytes, home_len);
        if (home.length == 0) return 0;

        NSMutableArray<NSMutableDictionary *> *found = [NSMutableArray array];
        NSMutableSet<NSString *> *seenReal = [NSMutableSet set];

        // 1. Scan <home>/Library/CloudStorage/* using opendir/readdir + stat on directories only.
        NSString *csRoot = [home stringByAppendingPathComponent:@"Library/CloudStorage"];
        const char *csC = [csRoot fileSystemRepresentation];
        DIR *d = (csC != NULL) ? opendir(csC) : NULL;
        if (d != NULL) {
            struct dirent *ent = NULL;
            NSMutableArray<NSString *> *names = [NSMutableArray array];
            while ((ent = readdir(d)) != NULL) {
                const char *nm = ent->d_name;
                if (nm[0] == '.') continue;
                NSString *ns = [NSString stringWithUTF8String:nm];
                if (ns != nil) [names addObject:ns];
            }
            closedir(d);
            [names sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];

            for (NSString *nm in names) {
                NSString *low = [nm lowercaseString];
                NSString *provider = nil;
                NSString *baseLabel = nil;
                NSString *suffix = @"";

                if ([low isEqualToString:@"dropbox"] || [low hasPrefix:@"dropbox-"] || [low hasPrefix:@"dropbox "]) {
                    provider = @"dropbox";
                    baseLabel = @"Dropbox";
                    if (nm.length > 8) suffix = [[nm substringFromIndex:8] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                } else if ([low isEqualToString:@"googledrive"] || [low hasPrefix:@"googledrive-"] || [low hasPrefix:@"google drive"]) {
                    provider = @"gdrive";
                    baseLabel = @"Google Drive";
                    if ([low hasPrefix:@"googledrive-"] && nm.length > 12) {
                        suffix = [nm substringFromIndex:12];
                    } else if ([low hasPrefix:@"google drive-"] && nm.length > 13) {
                        suffix = [nm substringFromIndex:13];
                    }
                }
                if (provider == nil) continue;

                NSString *full = [csRoot stringByAppendingPathComponent:nm];
                if (!places_is_dir_no_download([full fileSystemRepresentation])) continue;
                NSString *canon = places_canonical_path(full);
                if ([seenReal containsObject:canon]) continue;
                [seenReal addObject:canon];

                [found addObject:[@{
                    @"provider": provider,
                    @"base": baseLabel,
                    @"suffix": suffix ?: @"",
                    @"path": full,
                } mutableCopy]];
            }
        }

        // 2. Check <home>/Dropbox (deduplicated against CloudStorage/Dropbox if symlinked).
        NSString *homeDropbox = [home stringByAppendingPathComponent:@"Dropbox"];
        if (places_is_dir_no_download([homeDropbox fileSystemRepresentation])) {
            NSString *canon = places_canonical_path(homeDropbox);
            if (![seenReal containsObject:canon]) {
                [seenReal addObject:canon];
                [found addObject:[@{
                    @"provider": @"dropbox",
                    @"base": @"Dropbox",
                    @"suffix": @"",
                    @"path": homeDropbox,
                } mutableCopy]];
            }
        }

        if (found.count == 0) return 0;

        // Count per provider so we only show account suffix when multiple exist.
        NSInteger dbCount = 0;
        NSInteger gdCount = 0;
        for (NSDictionary *it in found) {
            if ([it[@"provider"] isEqualToString:@"dropbox"]) dbCount++;
            else if ([it[@"provider"] isEqualToString:@"gdrive"]) gdCount++;
        }

        // Sort Dropbox before Google Drive, then by suffix/path.
        [found sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            int ra = [a[@"provider"] isEqualToString:@"dropbox"] ? 0 : 1;
            int rb = [b[@"provider"] isEqualToString:@"dropbox"] ? 0 : 1;
            if (ra != rb) return (ra < rb) ? NSOrderedAscending : NSOrderedDescending;
            return [(NSString *)a[@"path"] localizedCaseInsensitiveCompare:(NSString *)b[@"path"]];
        }];

        NSMutableString *out = [NSMutableString string];
        for (NSDictionary *it in found) {
            NSString *prov = it[@"provider"];
            NSString *base = it[@"base"];
            NSString *suf  = it[@"suffix"];
            NSString *path = it[@"path"];
            BOOL multi = ([prov isEqualToString:@"dropbox"] && dbCount > 1)
                      || ([prov isEqualToString:@"gdrive"] && gdCount > 1);
            NSString *label = (multi && suf.length > 0)
                ? [NSString stringWithFormat:@"%@ (%@)", base, suf]
                : base;
            [out appendFormat:@"%@\t%@\t%@\n",
                places_clean_field(prov), places_clean_field(label), places_clean_field(path)];
        }
        return places_write_nsstring(out, out_buf, out_cap);
    }
}

// ---------- Symlink-Safe, Containment-Verified Trash Stat & Empty Trash ----------

static BOOL places_is_path_real_home_trash(const char *raw_path, const char *real_path) {
    NSString *nsHome = NSHomeDirectory() ?: @"";
    const char *envHome = getenv("HOME");

    NSArray<NSString *> *homes = @[
        nsHome,
        (envHome != NULL) ? [NSString stringWithUTF8String:envHome] : @"",
    ];
    for (NSString *h in homes) {
        if (h.length == 0) continue;
        NSString *t = [h stringByAppendingPathComponent:@".Trash"];
        if (raw_path != NULL && strcmp(raw_path, [t fileSystemRepresentation]) == 0) return YES;
        char tReal[PATH_MAX];
        if (realpath([t fileSystemRepresentation], tReal) != NULL) {
            if (real_path != NULL && strcmp(real_path, tReal) == 0) return YES;
        }
    }
    if (raw_path != NULL) {
        size_t n = strlen(raw_path);
        if (n >= 7 && strcmp(raw_path + n - 7, "/.Trash") == 0) return YES;
        if (n >= 8 && strcmp(raw_path + n - 8, "/.Trash/") == 0) return YES;
    }
    if (real_path != NULL) {
        size_t n = strlen(real_path);
        if (n >= 7 && strcmp(real_path + n - 7, "/.Trash") == 0) return YES;
    }
    return NO;
}

static BOOL places_is_dangerous_root(const char *real_path) {
    if (real_path == NULL || real_path[0] != '/') return YES;
    if (strcmp(real_path, "/") == 0) return YES;
    if (strcmp(real_path, "/Users") == 0) return YES;
    if (strcmp(real_path, "/System") == 0) return YES;
    if (strcmp(real_path, "/Applications") == 0) return YES;
    if (strcmp(real_path, "/Volumes") == 0) return YES;
    if (strcmp(real_path, "/tmp") == 0 || strcmp(real_path, "/private/tmp") == 0) return YES;
    NSString *nsHome = NSHomeDirectory() ?: @"";
    if (nsHome.length > 0 && strcmp(real_path, [nsHome fileSystemRepresentation]) == 0) return YES;
    const char *envHome = getenv("HOME");
    if (envHome != NULL && envHome[0] != '\0' && strcmp(real_path, envHome) == 0) return YES;
    return NO;
}

static void places_stat_dir_fd_nofollow(int dirfd, int depth, uint64_t *top_items, uint64_t *total_bytes) {
    if (depth > 64) return;
    int dupfd = dup(dirfd);
    if (dupfd < 0) return;
    DIR *d = fdopendir(dupfd);
    if (d == NULL) {
        close(dupfd);
        return;
    }
    struct dirent *ent = NULL;
    while ((ent = readdir(d)) != NULL) {
        const char *nm = ent->d_name;
        if (nm[0] == '.' && (nm[1] == '\0' || (nm[1] == '.' && nm[2] == '\0'))) continue;
        if (depth == 0) {
            (*top_items) += 1u;
        }
        struct stat st;
        if (fstatat(dirfd, nm, &st, AT_SYMLINK_NOFOLLOW) != 0) continue;
        if (S_ISLNK(st.st_mode)) {
            // Never follow symlinks!
            continue;
        }
        if (S_ISDIR(st.st_mode)) {
            int cfd = openat(dirfd, nm, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (cfd >= 0) {
                places_stat_dir_fd_nofollow(cfd, depth + 1, top_items, total_bytes);
                close(cfd);
            }
        } else if (S_ISREG(st.st_mode) && st.st_size > 0) {
            (*total_bytes) += (uint64_t)st.st_size;
        }
    }
    closedir(d);
}

int32_t cp_places_stat_trash_dir(
    const uint8_t *dir_bytes,
    size_t         dir_len,
    uint64_t      *out_items,
    uint64_t      *out_bytes
) {
    @autoreleasepool {
        if (out_items != NULL) *out_items = 0;
        if (out_bytes != NULL) *out_bytes = 0;
        NSString *dir = places_nsstr(dir_bytes, dir_len);
        if (dir.length == 0) return 0;
        const char *cdir = [dir fileSystemRepresentation];
        struct stat st;
        if (lstat(cdir, &st) != 0) return 0;
        if (S_ISLNK(st.st_mode) || !S_ISDIR(st.st_mode)) return -1;

        int fd = open(cdir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) return -1;
        uint64_t items = 0;
        uint64_t bytes = 0;
        places_stat_dir_fd_nofollow(fd, 0, &items, &bytes);
        close(fd);
        if (out_items != NULL) *out_items = items;
        if (out_bytes != NULL) *out_bytes = bytes;
        return 1;
    }
}

static void places_empty_dir_fd_nofollow(
    int                dirfd,
    NSString          *relPrefix,
    int                depth,
    uint64_t          *deleted_top,
    NSMutableArray<NSString *> *failures
) {
    if (depth > 64) {
        [failures addObject:[NSString stringWithFormat:@"%@\tDirectory nesting too deep",
            places_clean_field(relPrefix.length > 0 ? relPrefix : @".")]];
        return;
    }
    int dupfd = dup(dirfd);
    if (dupfd < 0) {
        [failures addObject:[NSString stringWithFormat:@"%@\t%s",
            places_clean_field(relPrefix.length > 0 ? relPrefix : @".") , strerror(errno)]];
        return;
    }
    DIR *d = fdopendir(dupfd);
    if (d == NULL) {
        int e = errno;
        close(dupfd);
        [failures addObject:[NSString stringWithFormat:@"%@\t%s",
            places_clean_field(relPrefix.length > 0 ? relPrefix : @"."), strerror(e)]];
        return;
    }

    // Snapshot entry names first so unlinking while iterating never skips entries.
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    struct dirent *ent = NULL;
    while ((ent = readdir(d)) != NULL) {
        const char *nm = ent->d_name;
        if (nm[0] == '.' && (nm[1] == '\0' || (nm[1] == '.' && nm[2] == '\0'))) continue;
        NSString *ns = [NSString stringWithUTF8String:nm];
        if (ns != nil) [names addObject:ns];
    }
    closedir(d);

    for (NSString *nsName in names) {
        const char *nm = [nsName fileSystemRepresentation];
        NSString *rel = (relPrefix.length > 0)
            ? [NSString stringWithFormat:@"%@/%@", relPrefix, nsName]
            : nsName;
        struct stat st;
        if (fstatat(dirfd, nm, &st, AT_SYMLINK_NOFOLLOW) != 0) {
            if (errno != ENOENT) {
                [failures addObject:[NSString stringWithFormat:@"%@\t%s",
                    places_clean_field(rel), strerror(errno)]];
            }
            continue;
        }
        struct stat parentSt;
        if (fstat(dirfd, &parentSt) != 0 || st.st_dev != parentSt.st_dev) {
            [failures addObject:[NSString stringWithFormat:@"%@\tAnother drive is mounted here",
                places_clean_field(rel)]];
            continue;
        }
        if (S_ISLNK(st.st_mode)) {
            // NEVER follow symlinks — unlink only the link itself.
            if (unlinkat(dirfd, nm, 0) == 0) {
                if (depth == 0) (*deleted_top) += 1u;
            } else {
                [failures addObject:[NSString stringWithFormat:@"%@\t%s",
                    places_clean_field(rel), strerror(errno)]];
            }
        } else if (S_ISDIR(st.st_mode)) {
            int cfd = openat(dirfd, nm, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (cfd < 0) {
                [failures addObject:[NSString stringWithFormat:@"%@\t%s",
                    places_clean_field(rel), strerror(errno)]];
                continue;
            }
            NSUInteger failsBefore = failures.count;
            places_empty_dir_fd_nofollow(cfd, rel, depth + 1, deleted_top, failures);
            close(cfd);
            if (unlinkat(dirfd, nm, AT_REMOVEDIR) == 0) {
                if (depth == 0) (*deleted_top) += 1u;
            } else if (failures.count == failsBefore) {
                [failures addObject:[NSString stringWithFormat:@"%@\t%s",
                    places_clean_field(rel), strerror(errno)]];
            }
        } else {
            if (unlinkat(dirfd, nm, 0) == 0) {
                if (depth == 0) (*deleted_top) += 1u;
            } else {
                [failures addObject:[NSString stringWithFormat:@"%@\t%s",
                    places_clean_field(rel), strerror(errno)]];
            }
        }
    }
}

int32_t cp_places_empty_trash_dir(
    const uint8_t *dir_bytes,
    size_t         dir_len,
    int32_t        allow_real_trash,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        NSString *dir = places_nsstr(dir_bytes, dir_len);
        if (dir.length == 0) return -1;
        const char *cdir = [dir fileSystemRepresentation];
        if (cdir == NULL || cdir[0] != '/') return -1;

        struct stat rootSt;
        if (lstat(cdir, &rootSt) != 0) {
            if (errno == ENOENT) {
                return places_write_nsstring(@"0\t0\n", out_buf, out_cap);
            }
            return -1;
        }
        // Refuse if Trash path itself is a symlink or not a directory!
        if (S_ISLNK(rootSt.st_mode) || !S_ISDIR(rootSt.st_mode)) {
            return -3;
        }

        char realRoot[PATH_MAX];
        if (realpath(cdir, realRoot) == NULL) {
            return -1;
        }
        if (places_is_dangerous_root(realRoot)) {
            return -4;
        }
        // Hard native guard: real ~/.Trash can NEVER be emptied when allow_real_trash == 0!
        if (allow_real_trash == 0 && places_is_path_real_home_trash(cdir, realRoot)) {
            return -2;
        }

        int rootFd = open(realRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (rootFd < 0) {
            NSString *msg = [NSString stringWithFormat:@"0\t1\n%@\t%s\n",
                places_clean_field(dir), strerror(errno)];
            return places_write_nsstring(msg, out_buf, out_cap);
        }

        uint64_t deletedTop = 0;
        NSMutableArray<NSString *> *failures = [NSMutableArray array];
        places_empty_dir_fd_nofollow(rootFd, @"", 0, &deletedTop, failures);
        close(rootFd);

        NSMutableString *out = [NSMutableString stringWithFormat:@"%llu\t%lu\n",
            (unsigned long long)deletedTop, (unsigned long)failures.count];
        NSUInteger maxFails = MIN(failures.count, (NSUInteger)64);
        for (NSUInteger i = 0; i < maxFails; i++) {
            [out appendFormat:@"%@\n", failures[i]];
        }
        return places_write_nsstring(out, out_buf, out_cap);
    }
}

// ---------- "Where from" (kMDItemWhereFroms) Reader ----------

int32_t cp_places_read_where_froms(
    const uint8_t *path_bytes,
    size_t         path_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        NSString *path = places_nsstr(path_bytes, path_len);
        if (path.length == 0) return 0;
        const char *cpath = [path fileSystemRepresentation];
        if (cpath == NULL) return 0;

        NSMutableArray<NSString *> *urls = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];

        // 1. Primary: read com.apple.metadata:kMDItemWhereFroms xattr directly (never downloads cloud files,
        //    zero Spotlight indexing lag, works on temp/test files immediately).
        static const char *kAttr = "com.apple.metadata:kMDItemWhereFroms";
        ssize_t sz = getxattr(cpath, kAttr, NULL, 0, 0, XATTR_NOFOLLOW);
        if (sz > 0 && sz <= (ssize_t)(256 * 1024)) {
            NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)sz];
            ssize_t got = getxattr(cpath, kAttr, data.mutableBytes, (size_t)sz, 0, XATTR_NOFOLLOW);
            if (got == sz) {
                id obj = [NSPropertyListSerialization propertyListWithData:data
                                                                   options:NSPropertyListImmutable
                                                                    format:NULL
                                                                     error:nil];
                if ([obj isKindOfClass:[NSArray class]]) {
                    for (id elem in (NSArray *)obj) {
                        if ([elem isKindOfClass:[NSString class]]) {
                            NSString *s = [(NSString *)elem stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                            s = places_clean_field(s);
                            if (s.length > 0 && ![seen containsObject:s]) {
                                [seen addObject:s];
                                [urls addObject:s];
                            }
                        }
                    }
                } else if ([obj isKindOfClass:[NSString class]]) {
                    NSString *s = [(NSString *)obj stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    s = places_clean_field(s);
                    if (s.length > 0) {
                        [seen addObject:s];
                        [urls addObject:s];
                    }
                }
            }
        }

        // 2. Fallback: Spotlight MDItemCopyAttribute(kMDItemWhereFroms) ONLY for locally present files.
        if (urls.count == 0) {
            struct stat st;
            if (lstat(cpath, &st) == 0 && (st.st_flags & SF_DATALESS) == 0u) {
                NSURL *u = [NSURL fileURLWithPath:path];
                if (u != nil) {
                    MDItemRef item = MDItemCreateWithURL(kCFAllocatorDefault, (__bridge CFURLRef)u);
                    if (item != NULL) {
                        CFTypeRef val = MDItemCopyAttribute(item, kMDItemWhereFroms);
                        if (val != NULL) {
                            id obj = CFBridgingRelease(val);
                            if ([obj isKindOfClass:[NSArray class]]) {
                                for (id elem in (NSArray *)obj) {
                                    if ([elem isKindOfClass:[NSString class]]) {
                                        NSString *s = [(NSString *)elem stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                                        s = places_clean_field(s);
                                        if (s.length > 0 && ![seen containsObject:s]) {
                                            [seen addObject:s];
                                            [urls addObject:s];
                                        }
                                    }
                                }
                            }
                        }
                        CFRelease(item);
                    }
                }
            }
        }

        if (urls.count == 0) return 0;
        NSString *joined = [urls componentsJoinedByString:@"\n"];
        return places_write_nsstring(joined, out_buf, out_cap);
    }
}
