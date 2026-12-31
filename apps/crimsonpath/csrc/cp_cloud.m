#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <QuickLookThumbnailing/QuickLookThumbnailing.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <malloc/malloc.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <sys/xattr.h>
#include <unistd.h>

#ifndef SF_DATALESS
#define SF_DATALESS 0x40000000u
#endif

// Cloud status codes shared with apps/crimsonpath/cloud.blood
enum {
    CLOUD_STATUS_NONE                 = 0,
    CLOUD_STATUS_CLOUD_ONLY           = 1,
    CLOUD_STATUS_DOWNLOADED           = 2,
    CLOUD_STATUS_DOWNLOADING          = 3,
    CLOUD_STATUS_UPLOADING            = 4,
    CLOUD_STATUS_WAITING_TO_UPLOAD    = 5,
    CLOUD_STATUS_KEEP_DOWNLOADED      = 6,
    CLOUD_STATUS_SYNC_ERROR           = 7,
    CLOUD_STATUS_INSUFFICIENT_STORAGE = 8,
    CLOUD_STATUS_INELIGIBLE           = 9,
    CLOUD_STATUS_UNAVAILABLE          = 10,
};

// Wake bitmask returned by cp_cloud_poll_wake()
enum {
    CLOUD_WAKE_LIST        = 1 << 0,
    CLOUD_WAKE_META        = 1 << 1,
    CLOUD_WAKE_THUMB       = 1 << 2,
    CLOUD_WAKE_ICON        = 1 << 3,
    CLOUD_WAKE_INSPECTOR   = 1 << 4,
    CLOUD_WAKE_MEMPRESSURE = 1 << 5,
    CLOUD_WAKE_LIVE_STATUS = 1 << 6,
    CLOUD_WAKE_EXPAND      = 1 << 7,
    CLOUD_WAKE_COLMETA     = 1 << 8,
};

enum {
    LAZY_COL_CREATED     = 1u << 0,
    LAZY_COL_ADDED       = 1u << 1,
    LAZY_COL_LAST_OPENED = 1u << 2,
    LAZY_COL_VERSION     = 1u << 3,
    LAZY_COL_COMMENTS    = 1u << 4,
    LAZY_COL_TAGS        = 1u << 5,
};

// ---------- Shared helpers & wake pipe ----------

static int                 g_cloud_pipe[2] = { -1, -1 };
static BOOL                g_cloud_inited = NO;
static atomic_uint         g_wake_bits = 0u;

static dispatch_queue_t    g_list_queue = nil;
static dispatch_queue_t    g_meta_queue = nil;
static dispatch_queue_t    g_thumb_queue = nil;
static dispatch_queue_t    g_icon_queue = nil;
static dispatch_queue_t    g_insp_queue = nil;
static dispatch_queue_t    g_expand_queue = nil;
static dispatch_queue_t    g_colmeta_queue = nil;
static dispatch_semaphore_t g_thumb_sem = nil;
static dispatch_semaphore_t g_icon_sem = nil;
static pthread_mutex_t      g_ws_icon_lock = PTHREAD_MUTEX_INITIALIZER;

static _Atomic uint64_t    g_list_gen = 0u;
static _Atomic uint64_t    g_meta_gen = 0u;
static _Atomic uint64_t    g_thumb_gen = 0u;
static _Atomic uint64_t    g_icon_gen = 0u;
static _Atomic uint64_t    g_insp_gen = 0u;
static _Atomic uint64_t    g_expand_gen = 0u;
static _Atomic uint64_t    g_colmeta_gen = 0u;

static void set_fd_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static void cloud_signal_wake(uint32_t bit) {
    atomic_fetch_or(&g_wake_bits, bit);
    int wfd = g_cloud_pipe[1];
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ign = write(wfd, &b, 1);
        (void)_ign;
    }
}

static NSString *cloud_nsstr(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static int64_t cloud_timespec_to_ns(struct timespec ts) {
    if (ts.tv_sec <= 0 && ts.tv_nsec <= 0) return 0;
    if (ts.tv_sec < 0) return 0;
    if (ts.tv_sec > (INT64_MAX - 999999999LL) / 1000000000LL) return INT64_MAX;
    int64_t nsec = (ts.tv_nsec > 0) ? (int64_t)ts.tv_nsec : 0;
    return (int64_t)ts.tv_sec * 1000000000LL + nsec;
}

static int64_t cloud_nsdate_to_ns(NSDate *d) {
    if (d == nil) return 0;
    double sec = [d timeIntervalSince1970];
    if (!isfinite(sec) || sec <= 0.0) return 0;
    return (int64_t)(sec * 1000000000.0);
}

// Reads real APFS/Darwin birth time (ATTR_CMN_CRTIME) and directory-added time (ATTR_CMN_ADDEDTIME).
// Strictly non-downloading; never falls back to st_ctimespec.
static void cloud_read_crtime_addedtime(
    const char *cpath,
    BOOL follow,
    const struct stat *fallback_st,
    int64_t *out_birth_ns,
    int64_t *out_added_ns
) {
    int64_t birth_ns = 0;
    int64_t added_ns = 0;
    if (cpath != NULL) {
        struct attrlist al;
        memset(&al, 0, sizeof(al));
        al.bitmapcount = ATTR_BIT_MAP_COUNT;
        al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_CRTIME | ATTR_CMN_ADDEDTIME;

        struct {
            uint32_t        length;
            attribute_set_t returned;
            struct timespec crtime;
            struct timespec addedtime;
        } __attribute__((aligned(4), packed)) abuf;
        memset(&abuf, 0, sizeof(abuf));

        unsigned long opts = follow ? 0ul : FSOPT_NOFOLLOW;
        if (getattrlist(cpath, &al, &abuf, sizeof(abuf), opts) == 0) {
            const uint8_t *cursor = (const uint8_t *)&abuf.returned + sizeof(attribute_set_t);
            const uint8_t *end = (const uint8_t *)&abuf + (abuf.length <= sizeof(abuf) ? abuf.length : sizeof(abuf));
            if ((abuf.returned.commonattr & ATTR_CMN_CRTIME) != 0 && cursor + sizeof(struct timespec) <= end) {
                struct timespec ts;
                memcpy(&ts, cursor, sizeof(ts));
                birth_ns = cloud_timespec_to_ns(ts);
                cursor += sizeof(struct timespec);
            }
            if ((abuf.returned.commonattr & ATTR_CMN_ADDEDTIME) != 0 && cursor + sizeof(struct timespec) <= end) {
                struct timespec ts;
                memcpy(&ts, cursor, sizeof(ts));
                added_ns = cloud_timespec_to_ns(ts);
                cursor += sizeof(struct timespec);
            }
        }
        if (birth_ns == 0 && fallback_st != NULL) {
            birth_ns = cloud_timespec_to_ns(fallback_st->st_birthtimespec);
        }
    }
    if (out_birth_ns != NULL) *out_birth_ns = birth_ns;
    if (out_added_ns != NULL) *out_added_ns = added_ns;
}

static NSString *cloud_clean_tsv(NSString *s) {
    if (s == nil || s.length == 0) return @"";
    NSString *clean = [s stringByReplacingOccurrencesOfString:@"\u202F" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\u00A0" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return clean;
}

static NSDateFormatter *cloud_date_formatter(void) {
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

static NSByteCountFormatter *cloud_byte_formatter(void) {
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

static BOOL is_cloud_path_hint(NSString *path) {
    if (path == nil || path.length == 0) return NO;
    return [path containsString:@"/Library/Mobile Documents/"]
        || [path hasSuffix:@"/Library/Mobile Documents"]
        || [path containsString:@"/Library/CloudStorage/"]
        || [path hasSuffix:@"/Library/CloudStorage"]
        || [path containsString:@"/Dropbox/"]
        || [path hasSuffix:@"/Dropbox"];
}

// Strictly non-downloading check: uses lstat(SF_DATALESS) first, then URL metadata key.
// NEVER opens or reads file contents.
static BOOL is_path_locally_available(NSString *path) {
    if (path == nil || path.length == 0) return NO;
    const char *cpath = [path fileSystemRepresentation];
    if (cpath == NULL) return NO;
    struct stat st;
    if (lstat(cpath, &st) != 0) return NO;
    if ((st.st_flags & SF_DATALESS) != 0u) return NO;
    if (S_ISLNK(st.st_mode)) {
        // Icon Services might follow links for artwork. Check the target
        // before passing a symlink to AppKit, even if the link itself is local.
        path = [NSURL fileURLWithPath:path].URLByResolvingSymlinksInPath.path;
        if (path.length == 0) return NO;
        cpath = path.fileSystemRepresentation;
        if (cpath == NULL || lstat(cpath, &st) != 0 || S_ISLNK(st.st_mode) || (st.st_flags & SF_DATALESS) != 0u) return NO;
    }
    if (is_cloud_path_hint(path)) {
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url != nil) {
            id statusVal = nil;
            if ([url getResourceValue:&statusVal forKey:NSURLUbiquitousItemDownloadingStatusKey error:nil]
                && [statusVal isEqual:NSURLUbiquitousItemDownloadingStatusNotDownloaded]) return NO;
            NSNumber *downloading = nil;
            if ([url getResourceValue:&downloading forKey:NSURLUbiquitousItemIsDownloadingKey error:nil]
                && downloading.boolValue) return NO;
        }
    }
    return YES;
}

static BOOL is_path_pinned_keep_downloaded(const char *cpath) {
    if (cpath == NULL) return NO;
    ssize_t sz = getxattr(cpath, "com.apple.fileprovider.pinned", NULL, 0, 0, XATTR_NOFOLLOW);
    return sz >= 0;
}

static BOOL folder_has_custom_icon_or_color(NSString *path, const char *cpath) {
    if (path == nil || cpath == NULL) return NO;
    // Check standard macOS special folders that have distinctive native icons.
    NSString *home = NSHomeDirectory();
    if ([path isEqualToString:@"/Applications"]
        || [path isEqualToString:@"/System/Applications"]
        || [path isEqualToString:@"/Applications/Utilities"]
        || [path isEqualToString:home]) {
        return YES;
    }
    if (home.length > 0 && [path hasPrefix:home]) {
        NSString *rel = [path substringFromIndex:home.length];
        if ([rel isEqualToString:@"/Desktop"]
            || [rel isEqualToString:@"/Documents"]
            || [rel isEqualToString:@"/Downloads"]
            || [rel isEqualToString:@"/Movies"]
            || [rel isEqualToString:@"/Music"]
            || [rel isEqualToString:@"/Pictures"]
            || [rel isEqualToString:@"/Public"]
            || [rel isEqualToString:@"/Library"]
            || [rel isEqualToString:@"/Developer"]
            || [rel isEqualToString:@"/Sites"]
            || [rel isEqualToString:@"/Library/Mobile Documents/com~apple~CloudDocs"]) {
            return YES;
        }
    }
    // Check for custom Icon\r inside folder (microsecond lstat, zero download).
    char icon_path[PATH_MAX];
    int n = snprintf(icon_path, sizeof(icon_path), "%s/Icon\r", cpath);
    if (n > 0 && (size_t)n < sizeof(icon_path)) {
        struct stat ist;
        if (lstat(icon_path, &ist) == 0) {
            return YES;
        }
    }
    // Check FinderInfo custom-icon flag (bit 0x0400 in bytes 8..9) or macOS 26/27 custom folder icon/color xattr.
    uint8_t finfo[32];
    ssize_t flen = getxattr(cpath, "com.apple.FinderInfo", finfo, sizeof(finfo), 0, XATTR_NOFOLLOW);
    if (flen >= 10) {
        uint16_t finderFlags = ((uint16_t)finfo[8] << 8) | (uint16_t)finfo[9];
        if ((finderFlags & 0x0400u) != 0u) return YES;
        // Color label bits (bits 1..3) for colored folders
        if ((finderFlags & 0x000Eu) != 0u) return YES;
    }
    if (getxattr(cpath, "com.apple.icon#S", NULL, 0, 0, XATTR_NOFOLLOW) >= 0) {
        return YES;
    }
    return NO;
}

// Fast non-recursive check (capped at 64 immediate entries) for whether a ubiquitous folder
// contains any dataless cloud-only children. Uses only readdir + lstat (never opens files).
static BOOL ubiquitous_folder_has_dataless_child(const char *dir_cpath) {
    if (dir_cpath == NULL) return NO;
    DIR *d = opendir(dir_cpath);
    if (d == NULL) return NO;
    BOOL found = NO;
    int scanned = 0;
    char child[PATH_MAX];
    struct dirent *de = NULL;
    while (scanned < 64 && (de = readdir(d)) != NULL) {
        if (de->d_name[0] == '.' && (de->d_name[1] == '\0' || (de->d_name[1] == '.' && de->d_name[2] == '\0'))) {
            continue;
        }
        scanned++;
        int n = snprintf(child, sizeof(child), "%s/%s", dir_cpath, de->d_name);
        if (n <= 0 || (size_t)n >= sizeof(child)) continue;
        struct stat st;
        if (lstat(child, &st) == 0 && (st.st_flags & SF_DATALESS) != 0u) {
            found = YES;
            break;
        }
    }
    closedir(d);
    return found;
}

static int32_t classify_cloud_error(NSError *err, NSString **outMsg) {
    if (err == nil) return CLOUD_STATUS_NONE;
    if (outMsg != NULL) {
        *outMsg = err.localizedDescription ?: @"iCloud sync error";
    }
    if ([err.domain isEqualToString:NSCocoaErrorDomain]) {
        if (err.code == NSUbiquitousFileNotUploadedDueToQuotaError || err.code == NSCloudSharingQuotaExceededError) {
            return CLOUD_STATUS_INSUFFICIENT_STORAGE;
        }
        if (err.code == NSUbiquitousFileUbiquityServerNotAvailable || err.code == NSUbiquitousFileUnavailableError) {
            return CLOUD_STATUS_UNAVAILABLE;
        }
    }
    return CLOUD_STATUS_SYNC_ERROR;
}

// ---------- Phase 1: Async Directory Enumeration State ----------

static pthread_mutex_t g_list_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t        g_list_ready_gen = 0u;
static NSData         *g_list_ready_data = nil;
static size_t          g_list_ready_offset = 0u;

// ---------- Async Single-Folder Expand State ----------

static pthread_mutex_t g_expand_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t        g_expand_ready_gen = 0u;
static NSData         *g_expand_ready_data = nil;
static size_t          g_expand_ready_offset = 0u;

// ---------- Lazy Finder Column Metadata State ----------

#define CLOUD_COLMETA_RING_CAP 16

typedef struct {
    uint64_t gen;
    NSData  *data;
    BOOL     is_done;
} CloudColMetaBatch;

static pthread_mutex_t    g_colmeta_lock = PTHREAD_MUTEX_INITIALIZER;
static CloudColMetaBatch  g_colmeta_ring[CLOUD_COLMETA_RING_CAP];
static int                g_colmeta_head = 0;
static int                g_colmeta_tail = 0;

// ---------- Phase 2: Async Batched Metadata State ----------

#define CLOUD_META_RING_CAP 16

typedef struct {
    uint64_t gen;
    NSData  *data;
    BOOL     is_done;
} CloudMetaBatch;

static pthread_mutex_t g_meta_lock = PTHREAD_MUTEX_INITIALIZER;
static CloudMetaBatch  g_meta_ring[CLOUD_META_RING_CAP];
static int             g_meta_head = 0;
static int             g_meta_tail = 0;

// ---------- Async Thumbnails & Custom Icons State ----------

#define CLOUD_IMG_RING_CAP 24

typedef struct {
    uint64_t gen;
    uint64_t request_id;
    int32_t  status; // 1 = ok, 2 = cloud_only, -1 = failed
    uint32_t w;
    uint32_t h;
    NSString *key;
    NSData   *rgba;
} CloudImgItem;

static pthread_mutex_t g_thumb_lock = PTHREAD_MUTEX_INITIALIZER;
static CloudImgItem    g_thumb_ring[CLOUD_IMG_RING_CAP];
static int             g_thumb_head = 0;
static int             g_thumb_tail = 0;
static atomic_uint     g_thumb_pending = 0;

static pthread_mutex_t g_icon_lock = PTHREAD_MUTEX_INITIALIZER;
static CloudImgItem    g_icon_ring[CLOUD_IMG_RING_CAP];
static int             g_icon_head = 0;
static int             g_icon_tail = 0;
static atomic_uint     g_icon_pending = 0;

// ---------- Async Inspector Preview State ----------

static pthread_mutex_t g_insp_lock = PTHREAD_MUTEX_INITIALIZER;
static BOOL            g_insp_ready = NO;
static uint64_t        g_insp_ready_gen = 0u;
static int32_t         g_insp_ready_status = 0; // 1=rgba, 2=cloud_only, 3=text_only, 0=none/fallback
static uint32_t        g_insp_ready_w = 0u;
static uint32_t        g_insp_ready_h = 0u;
static uint32_t        g_insp_ready_orig_w = 0u;
static uint32_t        g_insp_ready_orig_h = 0u;
static uint64_t        g_insp_ready_pdf_pages = 0u;
static NSData         *g_insp_ready_rgba = nil;
static NSString       *g_insp_ready_text = nil;

// ---------- Live NSMetadataQuery State ----------

static pthread_mutex_t  g_live_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMetadataQuery *g_md_query = nil;
static NSString        *g_md_scope_dir = nil;
static NSMutableArray<NSString *> *g_live_updates = nil;
static uint32_t         g_agg_active = 0u;
static uint32_t         g_agg_pct = 0u;

static void clear_internal_queues_on_pressure(void) {
    pthread_mutex_lock(&g_thumb_lock);
    for (int i = 0; i < CLOUD_IMG_RING_CAP; i++) {
        g_thumb_ring[i].key = nil;
        g_thumb_ring[i].rgba = nil;
    }
    g_thumb_head = g_thumb_tail = 0;
    pthread_mutex_unlock(&g_thumb_lock);

    pthread_mutex_lock(&g_icon_lock);
    for (int i = 0; i < CLOUD_IMG_RING_CAP; i++) {
        g_icon_ring[i].key = nil;
        g_icon_ring[i].rgba = nil;
    }
    g_icon_head = g_icon_tail = 0;
    pthread_mutex_unlock(&g_icon_lock);

    pthread_mutex_lock(&g_colmeta_lock);
    for (int i = 0; i < CLOUD_COLMETA_RING_CAP; i++) {
        g_colmeta_ring[i].data = nil;
        g_colmeta_ring[i].is_done = NO;
    }
    g_colmeta_head = g_colmeta_tail = 0;
    pthread_mutex_unlock(&g_colmeta_lock);
}

int32_t cp_cloud_init(void) {
    if (g_cloud_inited) {
        return g_cloud_pipe[0];
    }
    if (pipe(g_cloud_pipe) != 0) {
        g_cloud_pipe[0] = g_cloud_pipe[1] = -1;
        return -1;
    }
    set_fd_nonblock_cloexec(g_cloud_pipe[0]);
    set_fd_nonblock_cloexec(g_cloud_pipe[1]);

    dispatch_queue_attr_t init_attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    dispatch_queue_attr_t util_attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    dispatch_queue_attr_t conc_attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_CONCURRENT, QOS_CLASS_UTILITY, 0);

    g_list_queue    = dispatch_queue_create("com.scdozier.crimsonpath.cloud.list", init_attr);
    g_meta_queue    = dispatch_queue_create("com.scdozier.crimsonpath.cloud.meta", util_attr);
    g_thumb_queue   = dispatch_queue_create("com.scdozier.crimsonpath.cloud.thumb", conc_attr);
    g_icon_queue    = dispatch_queue_create("com.scdozier.crimsonpath.cloud.icon", conc_attr);
    g_insp_queue    = dispatch_queue_create("com.scdozier.crimsonpath.cloud.inspector", init_attr);
    g_expand_queue  = dispatch_queue_create("com.scdozier.crimsonpath.cloud.expand", init_attr);
    g_colmeta_queue = dispatch_queue_create("com.scdozier.crimsonpath.cloud.colmeta", util_attr);
    g_thumb_sem     = dispatch_semaphore_create(2);
    g_icon_sem      = dispatch_semaphore_create(4);

    g_cloud_inited = YES;
    return g_cloud_pipe[0];
}

void cp_cloud_on_memory_pressure(void) {
    clear_internal_queues_on_pressure();
    cloud_signal_wake(CLOUD_WAKE_MEMPRESSURE);
}

int32_t cp_cloud_poll_wake(void) {
    if (g_cloud_pipe[0] >= 0) {
        uint8_t drain[64];
        while (read(g_cloud_pipe[0], drain, sizeof(drain)) > 0) {}
    }
    return (int32_t)atomic_exchange(&g_wake_bits, 0u);
}

int32_t cp_cloud_rearm_wake(int32_t bits) {
    if (bits > 0) {
        cloud_signal_wake((uint32_t)bits);
    }
    return 1;
}

int32_t cp_cloud_is_dataless(const uint8_t *path_bytes, size_t path_len) {
    @autoreleasepool {
        NSString *path = cloud_nsstr(path_bytes, path_len);
        if (path.length == 0) return 0;
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) != 0) return 0;
        return ((st.st_flags & SF_DATALESS) != 0u) ? 1 : 0;
    }
}

// ---------- Phase 1: Async Directory Enumeration ----------

static BOOL cloud_enumerate_dir_tsv(
    const char      *cdir,
    BOOL             wantHidden,
    _Atomic uint64_t *gen_atomic,
    uint64_t         gen,
    NSMutableData   *out,
    BOOL            *outCanceled
) {
    if (outCanceled != NULL) *outCanceled = NO;
    if (cdir == NULL || out == NULL) return NO;

    BOOL fallback = NO;
    int dirfd = open(cdir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dirfd < 0) {
        return NO;
    }

    const size_t bulkCap = 65536u;
    uint8_t *bulkBuf = (uint8_t *)malloc(bulkCap);
    if (bulkBuf == NULL) {
        close(dirfd);
        fallback = YES;
    } else {
        struct attrlist al;
        memset(&al, 0, sizeof(al));
        al.bitmapcount = ATTR_BIT_MAP_COUNT;
        al.commonattr = ATTR_CMN_RETURNED_ATTRS
                      | ATTR_CMN_NAME
                      | ATTR_CMN_OBJTYPE
                      | ATTR_CMN_CRTIME
                      | ATTR_CMN_MODTIME
                      | ATTR_CMN_FLAGS
                      | ATTR_CMN_ADDEDTIME;
        al.fileattr = ATTR_FILE_DATALENGTH;

        char full[PATH_MAX];
        char nm_stack[PATH_MAX];
        char lineBuf[PATH_MAX + 128];
        int iter = 0;
        BOOL gotAny = NO;
        BOOL canceled = NO;

        for (;;) {
            if (atomic_load(gen_atomic) != gen) {
                canceled = YES;
                break;
            }
            int retcount = getattrlistbulk(dirfd, &al, bulkBuf, bulkCap, 0);
            if (retcount < 0) {
                if (errno == EINTR) continue;
                if (!gotAny) {
                    fallback = YES;
                }
                break;
            }
            if (retcount == 0) {
                break;
            }
            gotAny = YES;

            const uint8_t *entry_start = bulkBuf;
            const uint8_t *buf_end = bulkBuf + bulkCap;
            for (int i = 0; i < retcount; i++) {
                if ((++iter & 127) == 0 && atomic_load(gen_atomic) != gen) {
                    canceled = YES;
                    break;
                }
                if ((size_t)(buf_end - entry_start) < sizeof(uint32_t)) {
                    break;
                }
                uint32_t entry_len = 0u;
                memcpy(&entry_len, entry_start, sizeof(uint32_t));
                if (entry_len < sizeof(uint32_t) + sizeof(attribute_set_t)
                    || (size_t)entry_len > (size_t)(buf_end - entry_start)) {
                    break;
                }
                const uint8_t *entry_end = entry_start + entry_len;
                const uint8_t *cursor = entry_start + sizeof(uint32_t);
                entry_start = entry_end;

                attribute_set_t returned;
                memcpy(&returned, cursor, sizeof(attribute_set_t));
                cursor += sizeof(attribute_set_t);

                const char *nm_raw = NULL;
                size_t nm_len = 0u;
                size_t nm_alloc_len = 0u;
                if ((returned.commonattr & ATTR_CMN_NAME) != 0u) {
                    if ((size_t)(entry_end - cursor) < sizeof(attrreference_t)) continue;
                    const uint8_t *name_ref_base = cursor;
                    attrreference_t name_ref;
                    memcpy(&name_ref, cursor, sizeof(attrreference_t));
                    cursor += sizeof(attrreference_t);
                    if (name_ref.attr_dataoffset >= 0
                        && name_ref.attr_length > 0u
                        && (size_t)name_ref.attr_dataoffset < (size_t)(entry_end - name_ref_base)) {
                        const uint8_t *name_ptr = name_ref_base + name_ref.attr_dataoffset;
                        if ((size_t)name_ref.attr_length <= (size_t)(entry_end - name_ptr)) {
                            nm_raw = (const char *)name_ptr;
                            nm_alloc_len = (size_t)name_ref.attr_length;
                            nm_len = strnlen(nm_raw, nm_alloc_len);
                        }
                    }
                }

                fsobj_type_t objtype = VNON;
                BOOL have_objtype = NO;
                if ((returned.commonattr & ATTR_CMN_OBJTYPE) != 0u) {
                    if ((size_t)(entry_end - cursor) < sizeof(fsobj_type_t)) continue;
                    memcpy(&objtype, cursor, sizeof(fsobj_type_t));
                    cursor += sizeof(fsobj_type_t);
                    have_objtype = YES;
                }

                struct timespec crtime = { 0, 0 };
                if ((returned.commonattr & ATTR_CMN_CRTIME) != 0u) {
                    if ((size_t)(entry_end - cursor) < sizeof(struct timespec)) continue;
                    memcpy(&crtime, cursor, sizeof(struct timespec));
                    cursor += sizeof(struct timespec);
                }

                struct timespec modtime = { 0, 0 };
                if ((returned.commonattr & ATTR_CMN_MODTIME) != 0u) {
                    if ((size_t)(entry_end - cursor) < sizeof(struct timespec)) continue;
                    memcpy(&modtime, cursor, sizeof(struct timespec));
                    cursor += sizeof(struct timespec);
                }

                uint32_t st_flags = 0u;
                if ((returned.commonattr & ATTR_CMN_FLAGS) != 0u) {
                    if ((size_t)(entry_end - cursor) < sizeof(uint32_t)) continue;
                    memcpy(&st_flags, cursor, sizeof(uint32_t));
                    cursor += sizeof(uint32_t);
                }

                struct timespec addedtime = { 0, 0 };
                if ((returned.commonattr & ATTR_CMN_ADDEDTIME) != 0u) {
                    if ((size_t)(entry_end - cursor) < sizeof(struct timespec)) continue;
                    memcpy(&addedtime, cursor, sizeof(struct timespec));
                    cursor += sizeof(struct timespec);
                }

                off_t data_len = 0;
                BOOL have_data_len = NO;
                if ((returned.fileattr & ATTR_FILE_DATALENGTH) != 0u) {
                    if ((size_t)(entry_end - cursor) < sizeof(off_t)) continue;
                    memcpy(&data_len, cursor, sizeof(off_t));
                    cursor += sizeof(off_t);
                    have_data_len = YES;
                }

                if (nm_raw == NULL || nm_len == 0u) continue;
                if ((nm_len == 1u && nm_raw[0] == '.')
                    || (nm_len == 2u && nm_raw[0] == '.' && nm_raw[1] == '.')) {
                    continue;
                }
                if (memchr(nm_raw, '\n', nm_len) != NULL || memchr(nm_raw, '\t', nm_len) != NULL) {
                    continue;
                }

                const char *nm_cstr = nm_raw;
                if (nm_len >= nm_alloc_len) {
                    if (nm_len >= sizeof(nm_stack)) continue;
                    memcpy(nm_stack, nm_raw, nm_len);
                    nm_stack[nm_len] = '\0';
                    nm_cstr = nm_stack;
                }

                BOOL is_hidden = (nm_cstr[0] == '.') || ((st_flags & UF_HIDDEN) != 0u);
                if (!wantHidden && is_hidden) continue;

                BOOL is_symlink = (objtype == VLNK);
                BOOL is_raw_dir = (objtype == VDIR);
                BOOL is_dataless = ((st_flags & SF_DATALESS) != 0u);
                uint64_t size_bytes = is_raw_dir ? 0u : (data_len > 0 ? (uint64_t)data_len : 0u);
                int64_t mtime_ns = cloud_timespec_to_ns(modtime);
                int64_t birth_ns = cloud_timespec_to_ns(crtime);
                int64_t added_ns = cloud_timespec_to_ns(addedtime);

                if (!have_objtype || (objtype == VREG && !have_data_len)) {
                    int n = snprintf(full, sizeof(full), "%s/%s", cdir, nm_cstr);
                    if (n <= 0 || (size_t)n >= sizeof(full)) continue;
                    struct stat lst;
                    if (lstat(full, &lst) != 0) continue;
                    st_flags = lst.st_flags;
                    is_hidden = (nm_cstr[0] == '.') || ((st_flags & UF_HIDDEN) != 0u);
                    if (!wantHidden && is_hidden) continue;
                    is_symlink = S_ISLNK(lst.st_mode);
                    is_raw_dir = S_ISDIR(lst.st_mode);
                    is_dataless = ((st_flags & SF_DATALESS) != 0u);
                    size_bytes = is_raw_dir ? 0u : (lst.st_size > 0 ? (uint64_t)lst.st_size : 0u);
                    mtime_ns = cloud_timespec_to_ns(lst.st_mtimespec);
                    if (birth_ns == 0) birth_ns = cloud_timespec_to_ns(lst.st_birthtimespec);
                }

                if (is_symlink) {
                    int n = snprintf(full, sizeof(full), "%s/%s", cdir, nm_cstr);
                    if (n <= 0 || (size_t)n >= sizeof(full)) continue;
                    struct stat fst;
                    if (stat(full, &fst) == 0) {
                        is_raw_dir = S_ISDIR(fst.st_mode);
                        if ((fst.st_flags & SF_DATALESS) != 0u) is_dataless = YES;
                        size_bytes = is_raw_dir ? 0u : (fst.st_size > 0 ? (uint64_t)fst.st_size : 0u);
                        mtime_ns = cloud_timespec_to_ns(fst.st_mtimespec);
                        birth_ns = 0;
                        added_ns = 0;
                        cloud_read_crtime_addedtime(full, YES, &fst, &birth_ns, &added_ns);
                    } else if (!have_data_len) {
                        struct stat lst;
                        if (lstat(full, &lst) == 0) {
                            size_bytes = lst.st_size > 0 ? (uint64_t)lst.st_size : 0u;
                        }
                    }
                }

                uint32_t flags = (is_raw_dir ? 1u : 0u)
                               | (is_symlink ? 2u : 0u)
                               | (is_hidden ? 4u : 0u)
                               | (is_dataless ? 8u : 0u);

                if (nm_len > (size_t)INT_MAX) continue;
                int ln = snprintf(lineBuf, sizeof(lineBuf), "%u\t%llu\t%lld\t%lld\t%lld\t%.*s\n",
                    flags,
                    (unsigned long long)size_bytes,
                    (long long)mtime_ns,
                    (long long)birth_ns,
                    (long long)added_ns,
                    (int)nm_len,
                    nm_cstr);
                if (ln > 0 && (size_t)ln < sizeof(lineBuf)) {
                    [out appendBytes:lineBuf length:(size_t)ln];
                }
            }
            if (canceled) break;
        }

        free(bulkBuf);
        close(dirfd);

        if (!fallback) {
            if (outCanceled != NULL) *outCanceled = canceled;
            return YES;
        }
    }

    // Fallback for filesystems that do not support getattrlistbulk(2) (e.g., SMB/NFS).
    DIR *d = opendir(cdir);
    if (d == NULL) {
        return NO;
    }

    char full[PATH_MAX];
    char lineBuf[PATH_MAX + 128];
    struct dirent *de = NULL;
    int iter = 0;
    BOOL canceled = NO;

    while ((de = readdir(d)) != NULL) {
        if ((++iter & 127) == 0 && atomic_load(gen_atomic) != gen) {
            canceled = YES;
            break;
        }
        const char *nm = de->d_name;
        if (nm[0] == '.' && (nm[1] == '\0' || (nm[1] == '.' && nm[2] == '\0'))) {
            continue;
        }
        if (strchr(nm, '\n') != NULL || strchr(nm, '\t') != NULL) continue;
        int n = snprintf(full, sizeof(full), "%s/%s", cdir, nm);
        if (n <= 0 || (size_t)n >= sizeof(full)) continue;

        struct stat st;
        if (lstat(full, &st) != 0) continue;

        BOOL is_hidden = (nm[0] == '.') || ((st.st_flags & UF_HIDDEN) != 0u);
        if (!wantHidden && is_hidden) continue;

        BOOL is_symlink = S_ISLNK(st.st_mode);
        BOOL is_dataless = ((st.st_flags & SF_DATALESS) != 0u);
        BOOL is_raw_dir = S_ISDIR(st.st_mode);
        struct stat eff = st;

        if (is_symlink) {
            struct stat fst;
            if (stat(full, &fst) == 0) {
                eff = fst;
                is_raw_dir = S_ISDIR(fst.st_mode);
                if ((fst.st_flags & SF_DATALESS) != 0u) is_dataless = YES;
            }
        }

        uint64_t size_bytes = is_raw_dir ? 0u : (eff.st_size > 0 ? (uint64_t)eff.st_size : 0u);
        int64_t mtime_ns = cloud_timespec_to_ns(eff.st_mtimespec);
        int64_t birth_ns = 0;
        int64_t added_ns = 0;
        cloud_read_crtime_addedtime(full, is_symlink, &eff, &birth_ns, &added_ns);
        uint32_t flags = (is_raw_dir ? 1u : 0u)
                       | (is_symlink ? 2u : 0u)
                       | (is_hidden ? 4u : 0u)
                       | (is_dataless ? 8u : 0u);

        int ln = snprintf(lineBuf, sizeof(lineBuf), "%u\t%llu\t%lld\t%lld\t%lld\t%s\n",
            flags,
            (unsigned long long)size_bytes,
            (long long)mtime_ns,
            (long long)birth_ns,
            (long long)added_ns,
            nm);
        if (ln > 0 && (size_t)ln < sizeof(lineBuf)) {
            [out appendBytes:lineBuf length:(size_t)ln];
        }
    }
    closedir(d);

    if (outCanceled != NULL) *outCanceled = canceled;
    return YES;
}

int32_t cp_cloud_list_start(uint64_t gen, const uint8_t *dir_bytes, size_t dir_len, int32_t show_hidden) {
    @autoreleasepool {
        if (!g_cloud_inited) (void)cp_cloud_init();
        NSString *dirPath = cloud_nsstr(dir_bytes, dir_len);
        if (dirPath.length == 0) return 0;
        atomic_store(&g_list_gen, gen);
        NSString *dirCopy = [dirPath copy];
        BOOL wantHidden = (show_hidden != 0);

        dispatch_async(g_list_queue, ^{
            @autoreleasepool {
                if (atomic_load(&g_list_gen) != gen) return;
                const char *cdir = [dirCopy fileSystemRepresentation];
                if (cdir == NULL) return;

                NSMutableData *out = [NSMutableData dataWithCapacity:8192u];
                BOOL canceled = NO;
                if (!cloud_enumerate_dir_tsv(cdir, wantHidden, &g_list_gen, gen, out, &canceled)) {
                    pthread_mutex_lock(&g_list_lock);
                    if (atomic_load(&g_list_gen) == gen) {
                        g_list_ready_gen = gen;
                        g_list_ready_data = [NSData data];
                        g_list_ready_offset = 0u;
                    }
                    pthread_mutex_unlock(&g_list_lock);
                    cloud_signal_wake(CLOUD_WAKE_LIST);
                    return;
                }

                if (canceled || atomic_load(&g_list_gen) != gen) return;
                pthread_mutex_lock(&g_list_lock);
                if (atomic_load(&g_list_gen) == gen) {
                    g_list_ready_gen = gen;
                    g_list_ready_data = out;
                    g_list_ready_offset = 0u;
                }
                pthread_mutex_unlock(&g_list_lock);
                cloud_signal_wake(CLOUD_WAKE_LIST);
            }
        });
        return 1;
    }
}

int32_t cp_cloud_list_cancel(uint64_t new_gen) {
    atomic_store(&g_list_gen, new_gen);
    pthread_mutex_lock(&g_list_lock);
    g_list_ready_data = nil;
    g_list_ready_offset = 0u;
    pthread_mutex_unlock(&g_list_lock);
    return 1;
}

// Streams ready listing in line-aligned chunks up to out_cap.
// Returns: >0 bytes written, 0 nothing ready, -1 empty directory completed (gen matched).
// *out_more = 1 if more chunks remain for this generation, 0 when final chunk delivered.
int32_t cp_cloud_list_poll(
    uint64_t *out_gen,
    int32_t  *out_more,
    uint8_t  *out_buf,
    size_t    out_cap
) {
    if (out_gen == NULL || out_more == NULL || out_buf == NULL || out_cap == 0) return 0;
    *out_more = 0;
    pthread_mutex_lock(&g_list_lock);
    if (g_list_ready_data == nil) {
        pthread_mutex_unlock(&g_list_lock);
        return 0;
    }
    uint64_t gen = g_list_ready_gen;
    if (gen != atomic_load(&g_list_gen)) {
        g_list_ready_data = nil;
        g_list_ready_offset = 0u;
        pthread_mutex_unlock(&g_list_lock);
        return 0;
    }
    *out_gen = gen;
    size_t total = g_list_ready_data.length;
    if (total == 0u) {
        g_list_ready_data = nil;
        g_list_ready_offset = 0u;
        pthread_mutex_unlock(&g_list_lock);
        return -1; // empty dir done
    }
    const uint8_t *bytes = (const uint8_t *)g_list_ready_data.bytes;
    size_t rem = total - g_list_ready_offset;
    size_t chunk = rem;
    if (chunk > out_cap) {
        chunk = out_cap;
        // Back up to last '\n' so rows are never split across chunks
        while (chunk > 0 && bytes[g_list_ready_offset + chunk - 1u] != '\n') {
            chunk--;
        }
        if (chunk == 0) chunk = out_cap;
    }
    memcpy(out_buf, bytes + g_list_ready_offset, chunk);
    g_list_ready_offset += chunk;
    if (g_list_ready_offset >= total) {
        g_list_ready_data = nil;
        g_list_ready_offset = 0u;
        *out_more = 0;
    } else {
        *out_more = 1;
    }
    pthread_mutex_unlock(&g_list_lock);
    return (int32_t)chunk;
}

// ---------- Phase 2: Async Batched Metadata + iCloud Status ----------

static void push_meta_entry(uint64_t gen, NSData *data, BOOL is_done) {
    if (!is_done && (data == nil || data.length == 0)) return;
    pthread_mutex_lock(&g_meta_lock);
    int next_tail = (g_meta_tail + 1) % CLOUD_META_RING_CAP;
    if (next_tail == g_meta_head) {
        // Drop oldest stale batch to stay bounded
        g_meta_ring[g_meta_head].data = nil;
        g_meta_ring[g_meta_head].is_done = NO;
        g_meta_head = (g_meta_head + 1) % CLOUD_META_RING_CAP;
    }
    g_meta_ring[g_meta_tail].gen = gen;
    g_meta_ring[g_meta_tail].data = data;
    g_meta_ring[g_meta_tail].is_done = is_done;
    g_meta_tail = next_tail;
    pthread_mutex_unlock(&g_meta_lock);
    cloud_signal_wake(CLOUD_WAKE_META);
}

static void push_meta_batch(uint64_t gen, NSData *data) {
    push_meta_entry(gen, data, NO);
}

static void push_meta_done(uint64_t gen) {
    push_meta_entry(gen, nil, YES);
}

int32_t cp_cloud_meta_start(uint64_t gen, const uint8_t *paths_bytes, size_t paths_len, int32_t is_cloud_dir) {
    @autoreleasepool {
        if (!g_cloud_inited) (void)cp_cloud_init();
        atomic_store(&g_meta_gen, gen);
        if (paths_bytes == NULL || paths_len == 0) return 0;
        NSString *joined = cloud_nsstr(paths_bytes, paths_len);
        NSArray<NSString *> *paths = [joined componentsSeparatedByString:@"\n"];
        if (paths.count == 0) return 0;
        BOOL checkCloud = (is_cloud_dir != 0);

        dispatch_async(g_meta_queue, ^{
            @autoreleasepool {
                if (atomic_load(&g_meta_gen) != gen) return;
                NSFileManager *fm = [NSFileManager defaultManager];
                NSDateFormatter *df = cloud_date_formatter();
                NSByteCountFormatter *bcf = cloud_byte_formatter();

                NSArray<NSURLResourceKey> *basicKeys = @[
                    NSURLIsApplicationKey,
                    NSURLIsPackageKey,
                    NSURLIsDirectoryKey,
                    NSURLLocalizedTypeDescriptionKey,
                    NSURLContentModificationDateKey,
                    NSURLCreationDateKey,
                    NSURLAddedToDirectoryDateKey,
                    NSURLFileSizeKey,
                    NSURLTagNamesKey,
                ];
                NSArray<NSURLResourceKey> *cloudKeys = @[
                    NSURLIsApplicationKey,
                    NSURLIsPackageKey,
                    NSURLIsDirectoryKey,
                    NSURLLocalizedTypeDescriptionKey,
                    NSURLContentModificationDateKey,
                    NSURLCreationDateKey,
                    NSURLAddedToDirectoryDateKey,
                    NSURLFileSizeKey,
                    NSURLTagNamesKey,
                    NSURLIsUbiquitousItemKey,
                    NSURLUbiquitousItemDownloadingStatusKey,
                    NSURLUbiquitousItemIsDownloadingKey,
                    NSURLUbiquitousItemIsUploadingKey,
                    NSURLUbiquitousItemIsUploadedKey,
                    NSURLUbiquitousItemDownloadRequestedKey,
                    NSURLUbiquitousItemDownloadingErrorKey,
                    NSURLUbiquitousItemUploadingErrorKey,
                    NSURLUbiquitousItemHasUnresolvedConflictsKey,
                    NSURLUbiquitousItemIsExcludedFromSyncKey,
                    NSURLUbiquitousItemIsSharedKey,
                ];

                const NSUInteger batchSize = 32u;
                NSUInteger total = paths.count;
                for (NSUInteger start = 0; start < total; start += batchSize) {
                    if (atomic_load(&g_meta_gen) != gen) return;
                    @autoreleasepool {
                        NSUInteger end = MIN(start + batchSize, total);
                        NSMutableString *out = [NSMutableString stringWithCapacity:(end - start) * 128u];

                        for (NSUInteger i = start; i < end; i++) {
                            if ((i & 7u) == 0u && atomic_load(&g_meta_gen) != gen) return;
                            NSString *p = paths[i];
                            if (p.length == 0) continue;
                            const char *cpath = [p fileSystemRepresentation];
                            if (cpath == NULL) continue;

                            struct stat st;
                            BOOL haveStat = (lstat(cpath, &st) == 0);
                            BOOL is_dataless = haveStat && ((st.st_flags & SF_DATALESS) != 0u);
                            BOOL is_symlink = haveStat && S_ISLNK(st.st_mode);

                            NSURL *url = [NSURL fileURLWithPath:p];
                            NSURL *queryUrl = is_symlink ? ([url URLByResolvingSymlinksInPath] ?: url) : url;
                            BOOL wantCloud = checkCloud || is_cloud_path_hint(p);
                            NSDictionary<NSURLResourceKey, id> *vals = [queryUrl resourceValuesForKeys:(wantCloud ? cloudKeys : basicKeys) error:nil];

                            BOOL is_app = [vals[NSURLIsApplicationKey] boolValue];
                            BOOL is_pkg = is_app || [vals[NSURLIsPackageKey] boolValue];
                            BOOL is_raw_dir = [vals[NSURLIsDirectoryKey] boolValue];
                            BOOL is_dir = is_raw_dir && !is_pkg;

                            NSString *disp = [fm displayNameAtPath:p];
                            if (disp == nil || disp.length == 0) disp = [p lastPathComponent] ?: @"";
                            if (is_app && [[disp lowercaseString] hasSuffix:@".app"] && disp.length > 4u) {
                                disp = [disp substringToIndex:disp.length - 4u];
                            }
                            NSString *kind = vals[NSURLLocalizedTypeDescriptionKey];
                            if (kind == nil || kind.length == 0) {
                                kind = is_app ? @"Application" : (is_dir ? @"Folder" : @"");
                            }
                            NSDate *modDate = vals[NSURLContentModificationDateKey];
                            NSString *modStr = (modDate != nil) ? [df stringFromDate:modDate] : @"--";
                            int64_t created_ns = cloud_nsdate_to_ns(vals[NSURLCreationDateKey]);
                            int64_t added_ns = cloud_nsdate_to_ns(vals[NSURLAddedToDirectoryDateKey]);
                            if (created_ns == 0 || added_ns == 0) {
                                int64_t gb = 0, ga = 0;
                                cloud_read_crtime_addedtime(cpath, is_symlink, haveStat ? &st : NULL, &gb, &ga);
                                if (created_ns == 0) created_ns = gb;
                                if (added_ns == 0) added_ns = ga;
                            }
                            NSNumber *fsize = vals[NSURLFileSizeKey];
                            NSString *sizeStr = @"";
                            if (!is_raw_dir && fsize != nil) {
                                sizeStr = [bcf stringFromByteCount:[fsize longLongValue]];
                            }
                            NSArray *tagArr = vals[NSURLTagNamesKey];
                            NSString *tagsCsv = ([tagArr isKindOfClass:[NSArray class]] && tagArr.count > 0)
                                ? [tagArr componentsJoinedByString:@","]
                                : @"";

                            BOOL has_custom_icon = is_app || is_pkg || (is_dir && folder_has_custom_icon_or_color(p, cpath));

                            BOOL is_ubiq = NO;
                            BOOL is_shared = NO;
                            int32_t cstatus = CLOUD_STATUS_NONE;
                            uint32_t cprog = 0u;
                            NSString *cerr = @"";

                            if (wantCloud) {
                                is_ubiq = [vals[NSURLIsUbiquitousItemKey] boolValue];
                                BOOL excluded = [vals[NSURLUbiquitousItemIsExcludedFromSyncKey] boolValue];
                                is_shared = [vals[NSURLUbiquitousItemIsSharedKey] boolValue];
                                if (excluded) {
                                    cstatus = CLOUD_STATUS_INELIGIBLE;
                                } else if (is_ubiq || is_dataless) {
                                    is_ubiq = YES;
                                    NSError *dlErr = vals[NSURLUbiquitousItemDownloadingErrorKey];
                                    NSError *upErr = vals[NSURLUbiquitousItemUploadingErrorKey];
                                    BOOL hasConflict = [vals[NSURLUbiquitousItemHasUnresolvedConflictsKey] boolValue];
                                    BOOL isDl = [vals[NSURLUbiquitousItemIsDownloadingKey] boolValue];
                                    BOOL isUp = [vals[NSURLUbiquitousItemIsUploadingKey] boolValue];
                                    BOOL dlReq = [vals[NSURLUbiquitousItemDownloadRequestedKey] boolValue];
                                    NSNumber *uploadedNum = vals[NSURLUbiquitousItemIsUploadedKey];
                                    BOOL isUploaded = (uploadedNum != nil) ? [uploadedNum boolValue] : YES;
                                    NSString *dlStat = vals[NSURLUbiquitousItemDownloadingStatusKey];

                                    if (upErr != nil) {
                                        cstatus = classify_cloud_error(upErr, &cerr);
                                    } else if (dlErr != nil) {
                                        cstatus = classify_cloud_error(dlErr, &cerr);
                                    } else if (hasConflict) {
                                        cstatus = CLOUD_STATUS_SYNC_ERROR;
                                        cerr = @"Unresolved iCloud sync conflict";
                                    } else if (isDl || dlReq) {
                                        cstatus = CLOUD_STATUS_DOWNLOADING;
                                        cprog = 25u;
                                    } else if (isUp) {
                                        cstatus = CLOUD_STATUS_UPLOADING;
                                        cprog = 25u;
                                    } else if (is_dataless || [dlStat isEqualToString:NSURLUbiquitousItemDownloadingStatusNotDownloaded]) {
                                        cstatus = CLOUD_STATUS_CLOUD_ONLY;
                                    } else if (!isUploaded) {
                                        cstatus = CLOUD_STATUS_WAITING_TO_UPLOAD;
                                    } else if (is_path_pinned_keep_downloaded(cpath)) {
                                        cstatus = CLOUD_STATUS_KEEP_DOWNLOADED;
                                    } else if (is_dir && ubiquitous_folder_has_dataless_child(cpath)) {
                                        cstatus = CLOUD_STATUS_CLOUD_ONLY;
                                    } else {
                                        cstatus = CLOUD_STATUS_DOWNLOADED;
                                    }
                                }
                            }

                            uint32_t flags = (is_app ? 1u : 0u)
                                           | (is_pkg ? 2u : 0u)
                                           | (is_dir ? 4u : 0u)
                                           | (is_ubiq ? 8u : 0u)
                                           | (is_shared ? 16u : 0u)
                                           | (has_custom_icon ? 32u : 0u);

                            [out appendFormat:@"%lu\t%u\t%d\t%u\t%@\t%@\t%@\t%@\t%@\t%@\t%lld\t%lld\n",
                                (unsigned long)i,
                                flags,
                                cstatus,
                                cprog,
                                cloud_clean_tsv(disp),
                                cloud_clean_tsv(kind),
                                cloud_clean_tsv(modStr),
                                cloud_clean_tsv(sizeStr),
                                cloud_clean_tsv(tagsCsv),
                                cloud_clean_tsv(cerr),
                                (long long)created_ns,
                                (long long)added_ns];
                        }

                        if (atomic_load(&g_meta_gen) != gen) return;
                        NSData *utf8 = [out dataUsingEncoding:NSUTF8StringEncoding];
                        push_meta_batch(gen, utf8);
                    }
                }
                if (atomic_load(&g_meta_gen) == gen) {
                    push_meta_done(gen);
                }
                malloc_zone_pressure_relief(NULL, 0);
            }
        });
        return 1;
    }
}

int32_t cp_cloud_meta_cancel(uint64_t new_gen) {
    atomic_store(&g_meta_gen, new_gen);
    pthread_mutex_lock(&g_meta_lock);
    for (int i = 0; i < CLOUD_META_RING_CAP; i++) {
        g_meta_ring[i].data = nil;
        g_meta_ring[i].is_done = NO;
    }
    g_meta_head = g_meta_tail = 0;
    pthread_mutex_unlock(&g_meta_lock);
    return 1;
}

int32_t cp_cloud_meta_poll(uint64_t *out_gen, uint8_t *out_buf, size_t out_cap) {
    if (out_gen == NULL || out_buf == NULL || out_cap == 0) return 0;
    pthread_mutex_lock(&g_meta_lock);
    uint64_t cur_gen = atomic_load(&g_meta_gen);
    while (g_meta_head != g_meta_tail) {
        CloudMetaBatch b = g_meta_ring[g_meta_head];
        g_meta_ring[g_meta_head].data = nil;
        g_meta_ring[g_meta_head].is_done = NO;
        g_meta_head = (g_meta_head + 1) % CLOUD_META_RING_CAP;
        if (b.gen != cur_gen) {
            continue;
        }
        if (b.is_done) {
            *out_gen = b.gen;
            pthread_mutex_unlock(&g_meta_lock);
            return -1;
        }
        if (b.data == nil || b.data.length == 0) {
            continue;
        }
        size_t len = MIN(b.data.length, out_cap);
        if (b.data.length > out_cap) {
            const uint8_t *ptr = (const uint8_t *)b.data.bytes;
            while (len > 0 && ptr[len - 1u] != '\n') len--;
        }
        if (len == 0) continue;
        memcpy(out_buf, b.data.bytes, len);
        *out_gen = b.gen;
        pthread_mutex_unlock(&g_meta_lock);
        return (int32_t)len;
    }
    pthread_mutex_unlock(&g_meta_lock);
    return 0;
}

// ---------- Live NSMetadataQuery for iCloud Transfer Progress ----------

@interface CpCloudQueryObserver : NSObject
@end

@implementation CpCloudQueryObserver
- (void)handleQueryUpdate:(NSNotification *)note {
    (void)note;
    NSMetadataQuery *q = nil;
    NSString *scope = nil;
    pthread_mutex_lock(&g_live_lock);
    q = g_md_query;
    scope = g_md_scope_dir;
    pthread_mutex_unlock(&g_live_lock);
    if (q == nil || scope == nil) return;

    [q disableUpdates];
    NSUInteger count = MIN(q.resultCount, (NSUInteger)512u);
    uint32_t activeTransfers = 0u;
    double pctSum = 0.0;
    NSMutableArray<NSString *> *updates = [NSMutableArray array];

    for (NSUInteger i = 0; i < count; i++) {
        NSMetadataItem *item = [q resultAtIndex:i];
        NSString *p = [item valueForAttribute:NSMetadataItemPathKey];
        if (p == nil || ![p hasPrefix:scope]) continue;
        BOOL isDl = [[item valueForAttribute:NSMetadataUbiquitousItemIsDownloadingKey] boolValue];
        BOOL isUp = [[item valueForAttribute:NSMetadataUbiquitousItemIsUploadingKey] boolValue];
        NSNumber *dlPct = [item valueForAttribute:NSMetadataUbiquitousItemPercentDownloadedKey];
        NSNumber *upPct = [item valueForAttribute:NSMetadataUbiquitousItemPercentUploadedKey];
        NSString *dlStat = [item valueForAttribute:NSMetadataUbiquitousItemDownloadingStatusKey];
        NSError *dlErr = [item valueForAttribute:NSMetadataUbiquitousItemDownloadingErrorKey];
        NSError *upErr = [item valueForAttribute:NSMetadataUbiquitousItemUploadingErrorKey];
        NSNumber *uploaded = [item valueForAttribute:NSMetadataUbiquitousItemIsUploadedKey];

        int32_t st = CLOUD_STATUS_DOWNLOADED;
        uint32_t pct = 0u;
        NSString *errStr = @"";
        if (upErr != nil) {
            st = classify_cloud_error(upErr, &errStr);
        } else if (dlErr != nil) {
            st = classify_cloud_error(dlErr, &errStr);
        } else if (isDl) {
            st = CLOUD_STATUS_DOWNLOADING;
            pct = (uint32_t)fmin(100.0, fmax(0.0, [dlPct doubleValue]));
            activeTransfers++;
            pctSum += (double)pct;
        } else if (isUp) {
            st = CLOUD_STATUS_UPLOADING;
            pct = (uint32_t)fmin(100.0, fmax(0.0, [upPct doubleValue]));
            activeTransfers++;
            pctSum += (double)pct;
        } else if ([dlStat isEqualToString:NSMetadataUbiquitousItemDownloadingStatusNotDownloaded]) {
            st = CLOUD_STATUS_CLOUD_ONLY;
        } else if (uploaded != nil && ![uploaded boolValue]) {
            st = CLOUD_STATUS_WAITING_TO_UPLOAD;
        } else {
            st = CLOUD_STATUS_DOWNLOADED;
        }
        [updates addObject:[NSString stringWithFormat:@"%d\t%u\t%@\t%@", st, pct, cloud_clean_tsv(p), cloud_clean_tsv(errStr)]];
    }
    [q enableUpdates];

    pthread_mutex_lock(&g_live_lock);
    g_agg_active = activeTransfers;
    g_agg_pct = (activeTransfers > 0u) ? (uint32_t)round(pctSum / (double)activeTransfers) : 0u;
    if (g_live_updates == nil) g_live_updates = [NSMutableArray array];
    [g_live_updates removeAllObjects];
    if (updates.count > 0) {
        [g_live_updates addObjectsFromArray:updates];
    }
    pthread_mutex_unlock(&g_live_lock);
    cloud_signal_wake(CLOUD_WAKE_LIVE_STATUS);
}
@end

static CpCloudQueryObserver *g_query_observer = nil;

int32_t cp_cloud_watch_ubiquitous(const uint8_t *dir_bytes, size_t dir_len) {
    @autoreleasepool {
        NSString *dir = cloud_nsstr(dir_bytes, dir_len);
        BOOL want = (dir.length > 0 && is_cloud_path_hint(dir));
        NSString *dirCopy = [dir copy];

        dispatch_async(dispatch_get_main_queue(), ^{
            @autoreleasepool {
                pthread_mutex_lock(&g_live_lock);
                if (want && g_md_scope_dir != nil && [g_md_scope_dir isEqualToString:dirCopy] && g_md_query != nil) {
                    pthread_mutex_unlock(&g_live_lock);
                    return;
                }
                NSMetadataQuery *oldQ = g_md_query;
                g_md_query = nil;
                g_md_scope_dir = want ? dirCopy : nil;
                BOOL hadActive = (g_agg_active != 0u);
                if (!want) {
                    g_agg_active = 0u;
                    g_agg_pct = 0u;
                    [g_live_updates removeAllObjects];
                }
                pthread_mutex_unlock(&g_live_lock);
                if (!want && hadActive) {
                    cloud_signal_wake(CLOUD_WAKE_LIVE_STATUS);
                }

                if (oldQ != nil) {
                    [[NSNotificationCenter defaultCenter] removeObserver:g_query_observer name:nil object:oldQ];
                    [oldQ stopQuery];
                }
                if (!want) return;

                if (g_query_observer == nil) {
                    g_query_observer = [[CpCloudQueryObserver alloc] init];
                }
                NSMetadataQuery *q = [[NSMetadataQuery alloc] init];
                q.searchScopes = @[ NSMetadataQueryUbiquitousDocumentsScope, NSMetadataQueryUbiquitousDataScope ];
                q.predicate = [NSPredicate predicateWithFormat:@"%K BEGINSWITH %@", NSMetadataItemPathKey, dirCopy];
                q.notificationBatchingInterval = 0.35;
                [[NSNotificationCenter defaultCenter] addObserver:g_query_observer
                                                         selector:@selector(handleQueryUpdate:)
                                                             name:NSMetadataQueryDidUpdateNotification
                                                           object:q];
                [[NSNotificationCenter defaultCenter] addObserver:g_query_observer
                                                         selector:@selector(handleQueryUpdate:)
                                                             name:NSMetadataQueryDidFinishGatheringNotification
                                                           object:q];
                pthread_mutex_lock(&g_live_lock);
                g_md_query = q;
                pthread_mutex_unlock(&g_live_lock);
                [q startQuery];
            }
        });
        return want ? 1 : 0;
    }
}

int32_t cp_cloud_poll_live_status(uint8_t *out_buf, size_t out_cap) {
    if (out_buf == NULL || out_cap == 0) return 0;
    @autoreleasepool {
        pthread_mutex_lock(&g_live_lock);
        if (g_live_updates == nil || g_live_updates.count == 0) {
            pthread_mutex_unlock(&g_live_lock);
            return 0;
        }
        NSMutableData *joined = [NSMutableData data];
        while (g_live_updates.count > 0) {
            NSString *line = g_live_updates[0];
            NSData *lineUtf8 = [line dataUsingEncoding:NSUTF8StringEncoding];
            if (lineUtf8 == nil) {
                [g_live_updates removeObjectAtIndex:0];
                continue;
            }
            size_t need = lineUtf8.length + 1u;
            if (need > out_cap) {
                // Single update exceeds caller buffer; drop it so queue never stalls indefinitely.
                [g_live_updates removeObjectAtIndex:0];
                continue;
            }
            if (joined.length + need > out_cap) break;
            [joined appendData:lineUtf8];
            [joined appendBytes:"\n" length:1];
            [g_live_updates removeObjectAtIndex:0];
        }
        BOOL hasMore = (g_live_updates.count > 0);
        pthread_mutex_unlock(&g_live_lock);
        if (hasMore) {
            cloud_signal_wake(CLOUD_WAKE_LIVE_STATUS);
        }
        if (joined.length == 0 || joined.length > out_cap) return 0;
        memcpy(out_buf, joined.bytes, joined.length);
        return (int32_t)joined.length;
    }
}

int32_t cp_cloud_aggregate_progress(uint32_t *out_active, uint32_t *out_pct) {
    pthread_mutex_lock(&g_live_lock);
    uint32_t a = g_agg_active;
    uint32_t p = g_agg_pct;
    pthread_mutex_unlock(&g_live_lock);
    if (out_active != NULL) *out_active = a;
    if (out_pct != NULL) *out_pct = p;
    return (a > 0u) ? 1 : 0;
}

// ---------- RGBA Rasterization Helpers ----------

static NSData *raster_cgimage_rgba(CGImageRef img, uint32_t max_dim, uint32_t *out_w, uint32_t *out_h) {
    if (img == NULL) return nil;
    size_t sw = CGImageGetWidth(img);
    size_t sh = CGImageGetHeight(img);
    if (sw == 0 || sh == 0) return nil;
    size_t w = sw, h = sh;
    if (max_dim > 0 && (sw > max_dim || sh > max_dim)) {
        double sc = (double)max_dim / (double)(sw > sh ? sw : sh);
        w = (size_t)fmax(1.0, round((double)sw * sc));
        h = (size_t)fmax(1.0, round((double)sh * sc));
    }
    size_t need = w * h * 4u;
    NSMutableData *data = [NSMutableData dataWithLength:need];
    if (data == nil) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (cs == NULL) return nil;
    CGContextRef ctx = CGBitmapContextCreate(
        data.mutableBytes, w, h, 8, w * 4u, cs,
        (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
    );
    CGColorSpaceRelease(cs);
    if (ctx == NULL) return nil;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, (CGFloat)w, (CGFloat)h), img);
    CGContextRelease(ctx);
    if (out_w != NULL) *out_w = (uint32_t)w;
    if (out_h != NULL) *out_h = (uint32_t)h;
    return data;
}

static NSData *render_local_image_thumb(NSURL *url, uint32_t max_dim, uint32_t *out_w, uint32_t *out_h, uint32_t *out_orig_w, uint32_t *out_orig_h) {
    if (url == nil) return nil;
    NSDictionary *srcOpts = @{ (id)kCGImageSourceShouldCache: @NO };
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, (__bridge CFDictionaryRef)srcOpts);
    if (src == NULL) return nil;
    if (out_orig_w != NULL && out_orig_h != NULL) {
        CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, 0, NULL);
        if (props != NULL) {
            NSDictionary *d = (__bridge NSDictionary *)props;
            NSNumber *pw = d[(id)kCGImagePropertyPixelWidth];
            NSNumber *ph = d[(id)kCGImagePropertyPixelHeight];
            if (pw != nil) *out_orig_w = [pw unsignedIntValue];
            if (ph != nil) *out_orig_h = [ph unsignedIntValue];
            CFRelease(props);
        }
    }
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(max_dim),
        (id)kCGImageSourceShouldCache: @NO,
        (id)kCGImageSourceShouldCacheImmediately: @NO,
    };
    CGImageRef img = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (img == NULL) return nil;
    NSData *rgba = raster_cgimage_rgba(img, max_dim, out_w, out_h);
    CGImageRelease(img);
    return rgba;
}

static NSData *render_local_pdf_thumb(NSURL *url, uint32_t max_dim, uint32_t *out_w, uint32_t *out_h, uint64_t *out_pages) {
    CGPDFDocumentRef doc = CGPDFDocumentCreateWithURL((__bridge CFURLRef)url);
    if (doc == NULL) return nil;
    if (out_pages != NULL) *out_pages = (uint64_t)CGPDFDocumentGetNumberOfPages(doc);
    CGPDFPageRef page = CGPDFDocumentGetPage(doc, 1);
    if (page == NULL) {
        CGPDFDocumentRelease(doc);
        return nil;
    }
    CGRect box = CGPDFPageGetBoxRect(page, kCGPDFCropBox);
    if (CGRectIsEmpty(box)) box = CGPDFPageGetBoxRect(page, kCGPDFMediaBox);
    CGFloat bw = (box.size.width > 1.0) ? box.size.width : 612.0;
    CGFloat bh = (box.size.height > 1.0) ? box.size.height : 792.0;
    CGFloat scale = ((CGFloat)max_dim) / ((bw > bh) ? bw : bh);
    uint32_t rw = (uint32_t)fmax(1.0, round(bw * scale));
    uint32_t rh = (uint32_t)fmax(1.0, round(bh * scale));
    size_t need = (size_t)rw * (size_t)rh * 4u;
    NSMutableData *data = [NSMutableData dataWithLength:need];
    if (data == nil) {
        CGPDFDocumentRelease(doc);
        return nil;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = cs ? CGBitmapContextCreate(
        data.mutableBytes, rw, rh, 8, (size_t)rw * 4u, cs,
        (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
    ) : NULL;
    if (cs) CGColorSpaceRelease(cs);
    if (ctx == NULL) {
        CGPDFDocumentRelease(doc);
        return nil;
    }
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(0.0, 0.0, (CGFloat)rw, (CGFloat)rh));
    CGContextSaveGState(ctx);
    CGAffineTransform xform = CGPDFPageGetDrawingTransform(page, kCGPDFCropBox, CGRectMake(0.0, 0.0, (CGFloat)rw, (CGFloat)rh), 0, true);
    CGContextConcatCTM(ctx, xform);
    CGContextDrawPDFPage(ctx, page);
    CGContextRestoreGState(ctx);
    CGContextRelease(ctx);
    CGPDFDocumentRelease(doc);
    if (out_w != NULL) *out_w = rw;
    if (out_h != NULL) *out_h = rh;
    return data;
}

@interface CpQlWaitState : NSObject {
@public
    dispatch_semaphore_t sem;
    _Atomic BOOL abandoned;
    _Atomic BOOL signaled;
    NSData *data;
    uint32_t w;
    uint32_t h;
}
@end
@implementation CpQlWaitState
@end

static CGFloat clamp_display_scale(CGFloat scale) {
    if (!isfinite(scale) || scale <= 0.0) return 2.0;
    if (scale < 1.0) return 1.0;
    if (scale > 3.0) return 3.0;
    return scale;
}

static NSData *render_ql_thumb_sync(NSURL *url, uint32_t max_dim, CGFloat scale, uint32_t *out_w, uint32_t *out_h) {
    if (@available(macOS 10.15, *)) {
        if (url == nil || max_dim == 0) return nil;
        CGFloat sc = clamp_display_scale(scale);
        CGFloat pt = fmax(1.0, ceil((CGFloat)max_dim / sc));
        QLThumbnailGenerationRequest *req = [[QLThumbnailGenerationRequest alloc]
            initWithFileAtURL:url
                         size:CGSizeMake(pt, pt)
                        scale:sc
          representationTypes:QLThumbnailGenerationRequestRepresentationTypeThumbnail];
        if (req == nil) return nil;
        req.iconMode = YES;
        CpQlWaitState *state = [[CpQlWaitState alloc] init];
        state->sem = dispatch_semaphore_create(0);
        atomic_init(&state->abandoned, NO);
        atomic_init(&state->signaled, NO);
        [[QLThumbnailGenerator sharedGenerator] generateBestRepresentationForRequest:req completionHandler:^(QLThumbnailRepresentation * _Nullable rep, NSError * _Nullable err) {
            (void)err;
            @autoreleasepool {
                NSData *imgData = nil;
                uint32_t rw = 0u, rh = 0u;
                if (!atomic_load(&state->abandoned) && rep != nil && rep.CGImage != NULL) {
                    imgData = raster_cgimage_rgba(rep.CGImage, max_dim, &rw, &rh);
                }
                if (atomic_exchange(&state->signaled, YES) == NO) {
                    if (!atomic_load(&state->abandoned)) {
                        state->data = imgData;
                        state->w = rw;
                        state->h = rh;
                    }
                    dispatch_semaphore_signal(state->sem);
                }
            }
        }];
        if (dispatch_semaphore_wait(state->sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC))) != 0) {
            atomic_store(&state->abandoned, YES);
            [[QLThumbnailGenerator sharedGenerator] cancelRequest:req];
            return nil;
        }
        if (state->data != nil) {
            if (out_w != NULL) *out_w = state->w;
            if (out_h != NULL) *out_h = state->h;
            return state->data;
        }
    }
    return nil;
}

// ---------- Async Thumbnail Worker ----------

// Backpressure covers both unstarted work and unread results, so successive
// frames cannot build a GCD backlog or overwrite a still-unpolled result.
static BOOL reserve_img_request(pthread_mutex_t *lock, int *head, int *tail, atomic_uint *pending) {
    pthread_mutex_lock(lock);
    unsigned int ready = (unsigned int)((*tail - *head + CLOUD_IMG_RING_CAP) % CLOUD_IMG_RING_CAP);
    BOOL accepted = ready + atomic_load(pending) < CLOUD_IMG_RING_CAP - 1u;
    if (accepted) atomic_fetch_add(pending, 1u);
    pthread_mutex_unlock(lock);
    return accepted;
}

static BOOL should_render_file_thumbnail(NSString *path) {
    const char *cpath = path.fileSystemRepresentation;
    struct stat st;
    if (cpath == NULL || lstat(cpath, &st) != 0 || !S_ISREG(st.st_mode)
        || st.st_size <= 0 || st.st_size > 40 * 1024 * 1024) return NO;
    uint8_t info[32];
    if (getxattr(cpath, "com.apple.FinderInfo", info, sizeof(info), 0, XATTR_NOFOLLOW) >= 10) {
        // Finder aliases and custom file icons should keep their native artwork.
        uint16_t flags = ((uint16_t)info[8] << 8) | info[9];
        if ((flags & (0x8000u | 0x0400u)) != 0) return NO;
    }
    return YES;
}

static void push_img_item(pthread_mutex_t *mtx, _Atomic uint64_t *gen_atomic, CloudImgItem *ring, int *head, int *tail, uint32_t wakeBit,
                          uint64_t gen, uint64_t request_id, int32_t status, uint32_t w, uint32_t h, NSString *key, NSData *rgba) {
    pthread_mutex_lock(mtx);
    if (atomic_load(gen_atomic) != gen) {
        pthread_mutex_unlock(mtx);
        return;
    }
    int next_tail = (*tail + 1) % CLOUD_IMG_RING_CAP;
    if (next_tail == *head) {
        ring[*head].key = nil;
        ring[*head].rgba = nil;
        *head = (*head + 1) % CLOUD_IMG_RING_CAP;
    }
    ring[*tail].gen = gen;
    ring[*tail].request_id = request_id;
    ring[*tail].status = status;
    ring[*tail].w = w;
    ring[*tail].h = h;
    ring[*tail].key = key;
    ring[*tail].rgba = rgba;
    *tail = next_tail;
    pthread_mutex_unlock(mtx);
    cloud_signal_wake(wakeBit);
}

static void purge_img_ring_below_gen(pthread_mutex_t *mtx, CloudImgItem *ring, int *head, int *tail, uint64_t min_gen) {
    pthread_mutex_lock(mtx);
    int cur = *head;
    int dst = *head;
    while (cur != *tail) {
        if (ring[cur].gen >= min_gen && ring[cur].key != nil) {
            if (dst != cur) {
                ring[dst] = ring[cur];
                ring[cur].key = nil;
                ring[cur].rgba = nil;
            }
            dst = (dst + 1) % CLOUD_IMG_RING_CAP;
        } else {
            ring[cur].key = nil;
            ring[cur].rgba = nil;
        }
        cur = (cur + 1) % CLOUD_IMG_RING_CAP;
    }
    *tail = dst;
    pthread_mutex_unlock(mtx);
}

static void advance_img_gen_and_purge(_Atomic uint64_t *gen_atomic, pthread_mutex_t *mtx, CloudImgItem *ring, int *head, int *tail, uint64_t new_gen) {
    uint64_t prev = atomic_load(gen_atomic);
    while (new_gen > prev) {
        if (atomic_compare_exchange_weak(gen_atomic, &prev, new_gen)) {
            purge_img_ring_below_gen(mtx, ring, head, tail, new_gen);
            break;
        }
    }
}

int32_t cp_cloud_thumb_cancel(uint64_t new_gen) {
    advance_img_gen_and_purge(&g_thumb_gen, &g_thumb_lock, g_thumb_ring, &g_thumb_head, &g_thumb_tail, new_gen);
    return 1;
}

int32_t cp_cloud_thumb_request(uint64_t gen, uint64_t request_id, const uint8_t *key_bytes, size_t key_len,
                                   const uint8_t *path_bytes, size_t path_len, uint32_t max_dim, float scale) {
    @autoreleasepool {
        if (!g_cloud_inited && cp_cloud_init() < 0) return 0;
        if (g_thumb_queue == nil || g_thumb_sem == nil) return 0;
        if (max_dim == 0 || max_dim > 256u) max_dim = 256u;
        CGFloat reqScale = clamp_display_scale((CGFloat)scale);
        advance_img_gen_and_purge(&g_thumb_gen, &g_thumb_lock, g_thumb_ring, &g_thumb_head, &g_thumb_tail, gen);
        if (gen < atomic_load(&g_thumb_gen)) return 0;

        NSString *key = [cloud_nsstr(key_bytes, key_len) copy];
        NSString *path = [cloud_nsstr(path_bytes, path_len) copy];
        if (key.length == 0 || key_len > 4096u || path.length == 0
            || !reserve_img_request(&g_thumb_lock, &g_thumb_head, &g_thumb_tail, &g_thumb_pending)) return 0;

        dispatch_async(g_thumb_queue, ^{
            BOOL heldSem = NO;
            @autoreleasepool {
                @try {
                    if (atomic_load(&g_thumb_gen) != gen) return;
                    dispatch_semaphore_wait(g_thumb_sem, DISPATCH_TIME_FOREVER);
                    heldSem = YES;
                    if (atomic_load(&g_thumb_gen) != gen) return;
                    // CRITICAL CLOUD GUARD: never open or thumbnail dataless/cloud-only files!
                    if (!is_path_locally_available(path)) {
                        push_img_item(&g_thumb_lock, &g_thumb_gen, g_thumb_ring, &g_thumb_head, &g_thumb_tail, CLOUD_WAKE_THUMB,
                                      gen, request_id, 2, 0u, 0u, key, nil);
                        return;
                    }
                    if (!should_render_file_thumbnail(path)) {
                        push_img_item(&g_thumb_lock, &g_thumb_gen, g_thumb_ring, &g_thumb_head, &g_thumb_tail, CLOUD_WAKE_THUMB,
                                      gen, request_id, -1, 0u, 0u, key, nil);
                        return;
                    }
                    NSURL *url = [NSURL fileURLWithPath:path];
                    NSString *ext = [[path pathExtension] lowercaseString];
                    uint32_t w = 0u, h = 0u;
                    NSData *rgba = nil;
                    if ([ext isEqualToString:@"pdf"]) {
                        rgba = render_local_pdf_thumb(url, max_dim, &w, &h, NULL);
                    } else if ([[UTType typeWithFilenameExtension:ext] conformsToType:UTTypeImage]) {
                        rgba = render_local_image_thumb(url, max_dim, &w, &h, NULL, NULL);
                    }
                    if (rgba == nil && is_path_locally_available(path) && atomic_load(&g_thumb_gen) == gen) {
                        rgba = render_ql_thumb_sync(url, max_dim, reqScale, &w, &h);
                    }
                    if (atomic_load(&g_thumb_gen) != gen) return;
                    if (rgba != nil && w > 0u && h > 0u) {
                        push_img_item(&g_thumb_lock, &g_thumb_gen, g_thumb_ring, &g_thumb_head, &g_thumb_tail, CLOUD_WAKE_THUMB,
                                      gen, request_id, 1, w, h, key, rgba);
                    } else {
                        push_img_item(&g_thumb_lock, &g_thumb_gen, g_thumb_ring, &g_thumb_head, &g_thumb_tail, CLOUD_WAKE_THUMB,
                                      gen, request_id, -1, 0u, 0u, key, nil);
                    }
                } @finally {
                    atomic_fetch_sub(&g_thumb_pending, 1u);
                    if (heldSem) dispatch_semaphore_signal(g_thumb_sem);
                }
            }
        });
        return 1;
    }
}

int32_t cp_cloud_thumb_poll(
    uint64_t *out_gen,
    uint64_t *out_request_id,
    int32_t  *out_status,
    uint8_t  *out_key,
    size_t    key_cap,
    uint32_t *out_key_len,
    uint8_t  *out_rgba,
    size_t    rgba_cap,
    uint32_t *out_w,
    uint32_t *out_h
) {
    if (out_gen == NULL || out_request_id == NULL || out_status == NULL || out_key == NULL || out_key_len == NULL || out_rgba == NULL || out_w == NULL || out_h == NULL) {
        return 0;
    }
    pthread_mutex_lock(&g_thumb_lock);
    uint64_t cur_gen = atomic_load(&g_thumb_gen);
    while (g_thumb_head != g_thumb_tail) {
        CloudImgItem it = g_thumb_ring[g_thumb_head];
        g_thumb_ring[g_thumb_head].key = nil;
        g_thumb_ring[g_thumb_head].rgba = nil;
        g_thumb_head = (g_thumb_head + 1) % CLOUD_IMG_RING_CAP;
        if (it.gen != cur_gen || it.key == nil) continue;
        NSData *kdata = [it.key dataUsingEncoding:NSUTF8StringEncoding];
        if (kdata == nil || kdata.length > key_cap) continue;
        memcpy(out_key, kdata.bytes, kdata.length);
        *out_key_len = (uint32_t)kdata.length;
        *out_gen = it.gen;
        *out_request_id = it.request_id;
        *out_status = it.status;
        *out_w = it.w;
        *out_h = it.h;
        int32_t rc = 0;
        if (it.status == 1 && it.rgba != nil && it.rgba.length <= rgba_cap) {
            memcpy(out_rgba, it.rgba.bytes, it.rgba.length);
            rc = (int32_t)it.rgba.length;
        } else if (it.status == 1) {
            *out_status = -1;
            rc = -1;
        } else {
            rc = 1; // status 2 (cloud_only) or -1 (failed) delivered
        }
        pthread_mutex_unlock(&g_thumb_lock);
        return rc;
    }
    pthread_mutex_unlock(&g_thumb_lock);
    return 0;
}

// ---------- Async File-Specific Custom Icon Worker ----------

static BOOL is_app_bundle_path(NSString *path) {
    if (path == nil || path.length == 0) return NO;
    const char *cpath = [path fileSystemRepresentation];
    if (cpath == NULL) return NO;
    struct stat st;
    if (lstat(cpath, &st) != 0) return NO;
    if (S_ISLNK(st.st_mode)) {
        NSString *resolved = [NSURL fileURLWithPath:path].URLByResolvingSymlinksInPath.path;
        if (resolved.length == 0) return NO;
        const char *rcpath = [resolved fileSystemRepresentation];
        struct stat rst;
        if (rcpath == NULL || stat(rcpath, &rst) != 0 || !S_ISDIR(rst.st_mode)) return NO;
        return ([[path pathExtension] caseInsensitiveCompare:@"app"] == NSOrderedSame)
            || ([[resolved pathExtension] caseInsensitiveCompare:@"app"] == NSOrderedSame);
    }
    return S_ISDIR(st.st_mode)
        && ([[path pathExtension] caseInsensitiveCompare:@"app"] == NSOrderedSame);
}

static NSData *raster_cgimage_square_rgba(CGImageRef img, uint32_t pixel_size) {
    if (img == NULL || pixel_size == 0 || pixel_size > 1024u) return nil;
    size_t sw = CGImageGetWidth(img);
    size_t sh = CGImageGetHeight(img);
    if (sw == 0 || sh == 0) return nil;
    size_t need = (size_t)pixel_size * (size_t)pixel_size * 4u;
    NSMutableData *data = [NSMutableData dataWithLength:need];
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = (data && cs) ? CGBitmapContextCreate(
        data.mutableBytes, pixel_size, pixel_size, 8, (size_t)pixel_size * 4u, cs,
        (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
    ) : NULL;
    if (cs) CGColorSpaceRelease(cs);
    if (ctx == NULL) return nil;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGRect dst = CGRectMake(0.0, 0.0, (CGFloat)pixel_size, (CGFloat)pixel_size);
    if (sw != sh) {
        CGFloat sc = MIN((CGFloat)pixel_size / (CGFloat)sw, (CGFloat)pixel_size / (CGFloat)sh);
        CGFloat dw = (CGFloat)sw * sc;
        CGFloat dh = (CGFloat)sh * sc;
        dst = CGRectMake(((CGFloat)pixel_size - dw) * 0.5, ((CGFloat)pixel_size - dh) * 0.5, dw, dh);
    }
    CGContextDrawImage(ctx, dst, img);
    CGContextRelease(ctx);
    return data;
}

static NSData *render_ql_icon_square_rgba(NSString *path, uint32_t pixel_size, CGFloat scale) {
    if (@available(macOS 10.15, *)) {
        if (path == nil || path.length == 0 || pixel_size == 0 || pixel_size > 1024u) return nil;
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url == nil) return nil;
        CGFloat sc = clamp_display_scale(scale);
        CGFloat pt = fmax(1.0, ceil((CGFloat)pixel_size / sc));
        QLThumbnailGenerationRequest *req = [[QLThumbnailGenerationRequest alloc]
            initWithFileAtURL:url
                         size:CGSizeMake(pt, pt)
                        scale:sc
          representationTypes:QLThumbnailGenerationRequestRepresentationTypeIcon];
        if (req == nil) return nil;
        req.iconMode = NO;
        CpQlWaitState *state = [[CpQlWaitState alloc] init];
        state->sem = dispatch_semaphore_create(0);
        atomic_init(&state->abandoned, NO);
        atomic_init(&state->signaled, NO);
        [[QLThumbnailGenerator sharedGenerator] generateBestRepresentationForRequest:req
            completionHandler:^(QLThumbnailRepresentation * _Nullable rep, NSError * _Nullable err) {
                (void)err;
                @autoreleasepool {
                    NSData *imgData = nil;
                    if (!atomic_load(&state->abandoned) && rep != nil && rep.CGImage != NULL) {
                        imgData = raster_cgimage_square_rgba(rep.CGImage, pixel_size);
                    }
                    if (atomic_exchange(&state->signaled, YES) == NO) {
                        if (!atomic_load(&state->abandoned)) {
                            state->data = imgData;
                        }
                        dispatch_semaphore_signal(state->sem);
                    }
                }
            }];
        if (dispatch_semaphore_wait(state->sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC))) != 0) {
            atomic_store(&state->abandoned, YES);
            [[QLThumbnailGenerator sharedGenerator] cancelRequest:req];
            return nil;
        }
        return state->data;
    }
    return nil;
}

static NSString *resolve_bundle_icon_path(NSString *resDir, NSString *name, BOOL allowPlain) {
    if (resDir == nil || name == nil || name.length == 0) return nil;
    if ([name hasPrefix:@"/"] || [name containsString:@".."]) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (allowPlain) {
        NSString *cand = [resDir stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:cand isDirectory:&isDir] && !isDir) {
            return cand;
        }
    }
    if ([[name pathExtension] length] == 0) {
        NSString *cand = [resDir stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"icns"]];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:cand isDirectory:&isDir] && !isDir) {
            return cand;
        }
    }
    return nil;
}

static size_t best_image_source_index(CGImageSourceRef src, uint32_t target_px) {
    size_t count = CGImageSourceGetCount(src);
    if (count <= 1u) return 0u;
    size_t best_ge_idx = SIZE_MAX;
    uint32_t best_ge_dim = UINT32_MAX;
    size_t largest_idx = 0u;
    uint32_t largest_dim = 0u;
    for (size_t i = 0u; i < count; i++) {
        CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, i, NULL);
        if (props == NULL) continue;
        NSDictionary *d = (__bridge NSDictionary *)props;
        uint32_t pw = [d[(id)kCGImagePropertyPixelWidth] unsignedIntValue];
        uint32_t ph = [d[(id)kCGImagePropertyPixelHeight] unsignedIntValue];
        CFRelease(props);
        uint32_t dim = (pw > ph) ? pw : ph;
        if (dim >= target_px && dim < best_ge_dim) {
            best_ge_dim = dim;
            best_ge_idx = i;
        }
        if (dim > largest_dim) {
            largest_dim = dim;
            largest_idx = i;
        }
    }
    return (best_ge_idx != SIZE_MAX) ? best_ge_idx : largest_idx;
}

static NSData *render_bundle_icns_square_rgba(NSString *path, uint32_t pixel_size) {
    if (path == nil || path.length == 0 || pixel_size == 0 || pixel_size > 1024u) return nil;
    NSString *resolved = [NSURL fileURLWithPath:path].URLByResolvingSymlinksInPath.path ?: path;
    NSString *plistPath = [resolved stringByAppendingPathComponent:@"Contents/Info.plist"];
    NSString *resDir = [resolved stringByAppendingPathComponent:@"Contents/Resources"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
    if (info == nil) {
        plistPath = [resolved stringByAppendingPathComponent:@"Info.plist"];
        resDir = resolved;
        info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
    }
    if (info == nil) return nil;
    id iconFileObj = info[@"CFBundleIconFile"];
    id iconNameObj = info[@"CFBundleIconName"];
    NSString *icnsPath = nil;
    if ([iconFileObj isKindOfClass:[NSString class]]) {
        icnsPath = resolve_bundle_icon_path(resDir, (NSString *)iconFileObj, YES);
    }
    if (icnsPath == nil && [iconNameObj isKindOfClass:[NSString class]]) {
        icnsPath = resolve_bundle_icon_path(resDir, (NSString *)iconNameObj, NO);
    }
    if (icnsPath == nil) return nil;
    NSURL *icnsURL = [NSURL fileURLWithPath:icnsPath];
    if (icnsURL == nil) return nil;
    NSDictionary *srcOpts = @{ (id)kCGImageSourceShouldCache: @NO };
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)icnsURL, (__bridge CFDictionaryRef)srcOpts);
    if (src == NULL) return nil;
    size_t idx = best_image_source_index(src, pixel_size);
    NSDictionary *thumbOpts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(pixel_size),
        (id)kCGImageSourceShouldCache: @NO,
        (id)kCGImageSourceShouldCacheImmediately: @NO,
    };
    CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, idx, (__bridge CFDictionaryRef)thumbOpts);
    CFRelease(src);
    if (cg == NULL) return nil;
    NSData *data = raster_cgimage_square_rgba(cg, pixel_size);
    CGImageRelease(cg);
    return data;
}

static NSData *render_workspace_icon_square_rgba(NSString *path, uint32_t pixel_size) {
    if (path == nil || path.length == 0 || pixel_size == 0 || pixel_size > 1024u) return nil;
    pthread_mutex_lock(&g_ws_icon_lock);
    NSData *out = nil;
    CGContextRef ctx = NULL;
    BOOL savedGC = NO;
    @autoreleasepool {
        @try {
            NSImage *icon = [[NSWorkspace sharedWorkspace] iconForFile:path];
            if (icon != nil) {
                NSRect proposed = NSMakeRect(0.0, 0.0, (CGFloat)pixel_size, (CGFloat)pixel_size);
                CGImageRef cgImg = [icon CGImageForProposedRect:&proposed context:nil hints:nil];
                if (cgImg != NULL) {
                    out = raster_cgimage_square_rgba(cgImg, pixel_size);
                } else {
                    size_t need = (size_t)pixel_size * (size_t)pixel_size * 4u;
                    NSMutableData *data = [NSMutableData dataWithLength:need];
                    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                    ctx = (data && cs) ? CGBitmapContextCreate(
                        data.mutableBytes, pixel_size, pixel_size, 8, (size_t)pixel_size * 4u, cs,
                        (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
                    ) : NULL;
                    if (cs) CGColorSpaceRelease(cs);
                    if (ctx != NULL) {
                        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                        CGContextSaveGState(ctx);
                        CGContextTranslateCTM(ctx, 0.0, (CGFloat)pixel_size);
                        CGContextScaleCTM(ctx, 1.0, -1.0);
                        NSGraphicsContext *gc = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:YES];
                        if (gc != nil) {
                            [NSGraphicsContext saveGraphicsState];
                            savedGC = YES;
                            [NSGraphicsContext setCurrentContext:gc];
                            [icon drawInRect:proposed fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1.0];
                            out = data;
                        }
                        CGContextRestoreGState(ctx);
                    }
                }
            }
        } @finally {
            if (savedGC) [NSGraphicsContext restoreGraphicsState];
            if (ctx != NULL) CGContextRelease(ctx);
            pthread_mutex_unlock(&g_ws_icon_lock);
        }
    }
    return out;
}

// Shared by async `cp_cloud_icon_request` and synchronous `cp_macos_file_icon`.
// On macOS 26/27, `NSWorkspace.iconForFile:` returns the generic UTTypeApplicationBundle
// icon for most .app bundles; QuickLookThumbnailing's icon pipeline resolves all modern
// Assets.car / Liquid Glass / .icns bundle icons (including symlinked .app bundles).
NSData *cp_cloud_render_file_icon_rgba_scaled(NSString *path, uint32_t pixel_size, float scale) {
    if (path == nil || path.length == 0 || pixel_size == 0 || pixel_size > 1024u) return nil;
    CGFloat sc = clamp_display_scale((CGFloat)scale);
    if (is_app_bundle_path(path)) {
        NSData *qlData = render_ql_icon_square_rgba(path, pixel_size, sc);
        if (qlData != nil) return qlData;
        NSData *icnsData = render_bundle_icns_square_rgba(path, pixel_size);
        if (icnsData != nil) return icnsData;
    }
    return render_workspace_icon_square_rgba(path, pixel_size);
}

NSData *cp_cloud_render_file_icon_rgba(NSString *path, uint32_t pixel_size) {
    return cp_cloud_render_file_icon_rgba_scaled(path, pixel_size, 2.0f);
}

int32_t cp_cloud_icon_cancel(uint64_t new_gen) {
    advance_img_gen_and_purge(&g_icon_gen, &g_icon_lock, g_icon_ring, &g_icon_head, &g_icon_tail, new_gen);
    return 1;
}

int32_t cp_cloud_icon_request(uint64_t gen, const uint8_t *key_bytes, size_t key_len,
                                  const uint8_t *path_bytes, size_t path_len, uint32_t pixel_size, float scale) {
    @autoreleasepool {
        if (!g_cloud_inited && cp_cloud_init() < 0) return 0;
        if (g_icon_queue == nil || g_icon_sem == nil) return 0;
        if (pixel_size == 0 || pixel_size > 256u) pixel_size = 256u;
        float reqScale = (float)clamp_display_scale((CGFloat)scale);
        advance_img_gen_and_purge(&g_icon_gen, &g_icon_lock, g_icon_ring, &g_icon_head, &g_icon_tail, gen);
        if (gen < atomic_load(&g_icon_gen)) return 0;

        NSString *key = [cloud_nsstr(key_bytes, key_len) copy];
        NSString *path = [cloud_nsstr(path_bytes, path_len) copy];
        if (key.length == 0 || key_len > 4096u || path.length == 0
            || !reserve_img_request(&g_icon_lock, &g_icon_head, &g_icon_tail, &g_icon_pending)) return 0;

        dispatch_async(g_icon_queue, ^{
            BOOL heldSem = NO;
            @autoreleasepool { @try {
                if (atomic_load(&g_icon_gen) != gen) return;
                dispatch_semaphore_wait(g_icon_sem, DISPATCH_TIME_FOREVER);
                heldSem = YES;
                if (atomic_load(&g_icon_gen) != gen) return;
                if (!is_path_locally_available(path)) {
                    push_img_item(&g_icon_lock, &g_icon_gen, g_icon_ring, &g_icon_head, &g_icon_tail, CLOUD_WAKE_ICON,
                                  gen, 0u, 2, 0u, 0u, key, nil);
                    return;
                }
                NSData *data = cp_cloud_render_file_icon_rgba_scaled(path, pixel_size, reqScale);
                if (atomic_load(&g_icon_gen) != gen) return;
                if (data == nil) {
                    push_img_item(&g_icon_lock, &g_icon_gen, g_icon_ring, &g_icon_head, &g_icon_tail, CLOUD_WAKE_ICON,
                                  gen, 0u, -1, 0u, 0u, key, nil);
                    return;
                }
                push_img_item(&g_icon_lock, &g_icon_gen, g_icon_ring, &g_icon_head, &g_icon_tail, CLOUD_WAKE_ICON,
                              gen, 0u, 1, pixel_size, pixel_size, key, data);
            } @finally {
                atomic_fetch_sub(&g_icon_pending, 1u);
                if (heldSem) dispatch_semaphore_signal(g_icon_sem);
            } }
        });
        return 1;
    }
}

int32_t cp_cloud_icon_poll(
    uint64_t *out_gen,
    int32_t  *out_status,
    uint8_t  *out_key,
    size_t    key_cap,
    uint32_t *out_key_len,
    uint8_t  *out_rgba,
    size_t    rgba_cap,
    uint32_t *out_w,
    uint32_t *out_h
) {
    if (out_gen == NULL || out_status == NULL || out_key == NULL || out_key_len == NULL || out_rgba == NULL || out_w == NULL || out_h == NULL) {
        return 0;
    }
    pthread_mutex_lock(&g_icon_lock);
    uint64_t cur_gen = atomic_load(&g_icon_gen);
    while (g_icon_head != g_icon_tail) {
        CloudImgItem it = g_icon_ring[g_icon_head];
        g_icon_ring[g_icon_head].key = nil;
        g_icon_ring[g_icon_head].rgba = nil;
        g_icon_head = (g_icon_head + 1) % CLOUD_IMG_RING_CAP;
        if (it.gen != cur_gen || it.key == nil) continue;
        NSData *kdata = [it.key dataUsingEncoding:NSUTF8StringEncoding];
        if (kdata == nil || kdata.length > key_cap) continue;
        memcpy(out_key, kdata.bytes, kdata.length);
        *out_key_len = (uint32_t)kdata.length;
        *out_gen = it.gen;
        *out_status = it.status;
        *out_w = it.w;
        *out_h = it.h;
        int32_t rc = 0;
        if (it.status == 1 && it.rgba != nil) {
            if (it.rgba.length <= rgba_cap) {
                memcpy(out_rgba, it.rgba.bytes, it.rgba.length);
                rc = (int32_t)it.rgba.length;
            } else {
                *out_status = -1;
                rc = -1;
            }
        } else {
            rc = 1;
        }
        pthread_mutex_unlock(&g_icon_lock);
        return rc;
    }
    pthread_mutex_unlock(&g_icon_lock);
    return 0;
}

// ---------- Async Cloud-Safe Inspector Preview Worker ----------

static BOOL is_text_preview_ext(NSString *ext) {
    static NSSet<NSString *> *exts = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = [NSSet setWithArray:@[
            @"txt", @"md", @"markdown", @"json", @"yaml", @"yml", @"toml", @"xml", @"csv",
            @"blood", @"rs", @"py", @"js", @"ts", @"tsx", @"jsx", @"c", @"h", @"m", @"mm",
            @"cpp", @"hpp", @"swift", @"go", @"java", @"kt", @"rb", @"sh", @"zsh", @"bash",
            @"html", @"css", @"scss", @"sql", @"log", @"ini", @"cfg", @"conf", @"env", @"plist"
        ]];
    });
    return [exts containsObject:ext];
}

int32_t cp_cloud_inspector_cancel(uint64_t new_gen) {
    atomic_store(&g_insp_gen, new_gen);
    pthread_mutex_lock(&g_insp_lock);
    g_insp_ready = NO;
    g_insp_ready_rgba = nil;
    g_insp_ready_text = nil;
    pthread_mutex_unlock(&g_insp_lock);
    return 1;
}

int32_t cp_cloud_inspector_request(uint64_t gen, const uint8_t *path_bytes, size_t path_len, uint32_t max_dim, float scale) {
    @autoreleasepool {
        if (!g_cloud_inited) (void)cp_cloud_init();
        if (max_dim == 0 || max_dim > 384u) max_dim = 320u;
        CGFloat reqScale = clamp_display_scale((CGFloat)scale);
        atomic_store(&g_insp_gen, gen);
        NSString *path = [cloud_nsstr(path_bytes, path_len) copy];
        if (path.length == 0) return 0;

        dispatch_async(g_insp_queue, ^{
            @autoreleasepool {
                if (atomic_load(&g_insp_gen) != gen) return;
                const char *cpath = [path fileSystemRepresentation];
                struct stat st;
                if (cpath == NULL || lstat(cpath, &st) != 0) return;

                int32_t status = 0;
                uint32_t w = 0u, h = 0u, orig_w = 0u, orig_h = 0u;
                uint64_t pdf_pages = 0u;
                NSData *rgba = nil;
                NSString *snippet = @"";

                if (S_ISDIR(st.st_mode)) {
                    status = 0; // Folder uses native icon in inspector
                } else if (!is_path_locally_available(path)) {
                    // NEVER download cloud-only files on selection!
                    status = 2; // cloud_only
                } else {
                    NSURL *url = [NSURL fileURLWithPath:path];
                    NSString *ext = [[path pathExtension] lowercaseString];
                    if ([ext isEqualToString:@"pdf"]) {
                        rgba = render_local_pdf_thumb(url, max_dim, &w, &h, &pdf_pages);
                        if (rgba != nil) status = 1;
                    } else if ([ext isEqualToString:@"png"] || [ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"]
                               || [ext isEqualToString:@"heic"] || [ext isEqualToString:@"heif"] || [ext isEqualToString:@"webp"]
                               || [ext isEqualToString:@"gif"] || [ext isEqualToString:@"tif"] || [ext isEqualToString:@"tiff"]
                               || [ext isEqualToString:@"bmp"] || [ext isEqualToString:@"avif"] || [ext isEqualToString:@"icns"]) {
                        rgba = render_local_image_thumb(url, max_dim, &w, &h, &orig_w, &orig_h);
                        if (rgba != nil) status = 1;
                    } else if (is_text_preview_ext(ext) && S_ISREG(st.st_mode) && st.st_size > 0 && st.st_size <= (off_t)(4 * 1024 * 1024)) {
                        int fd = open(cpath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
                        if (fd >= 0) {
                            struct stat fst;
                            ssize_t nr = 0;
                            char tbuf[1201];
                            if (fstat(fd, &fst) == 0 && S_ISREG(fst.st_mode) && (fst.st_flags & SF_DATALESS) == 0) {
                                nr = read(fd, tbuf, 1200);
                            }
                            close(fd);
                            if (nr > 0) {
                                tbuf[nr] = '\0';
                                NSString *s = [[NSString alloc] initWithBytes:tbuf length:(NSUInteger)nr encoding:NSUTF8StringEncoding];
                                if (s == nil) s = [[NSString alloc] initWithBytes:tbuf length:(NSUInteger)nr encoding:NSISOLatin1StringEncoding];
                                if (s != nil && s.length > 0) {
                                    snippet = s;
                                    status = 3; // text snippet
                                }
                            }
                        }
                    } else if (st.st_size > 0 && st.st_size <= (off_t)(64 * 1024 * 1024)) {
                        // Try Quick Look thumbnail for locally available documents/media (docx, pages, mp4, etc.)
                        rgba = render_ql_thumb_sync(url, max_dim, reqScale, &w, &h);
                        if (rgba != nil) status = 1;
                    }
                }

                if (atomic_load(&g_insp_gen) != gen) return;
                pthread_mutex_lock(&g_insp_lock);
                if (atomic_load(&g_insp_gen) == gen) {
                    g_insp_ready = YES;
                    g_insp_ready_gen = gen;
                    g_insp_ready_status = status;
                    g_insp_ready_w = w;
                    g_insp_ready_h = h;
                    g_insp_ready_orig_w = orig_w;
                    g_insp_ready_orig_h = orig_h;
                    g_insp_ready_pdf_pages = pdf_pages;
                    g_insp_ready_rgba = rgba;
                    g_insp_ready_text = snippet;
                }
                pthread_mutex_unlock(&g_insp_lock);
                cloud_signal_wake(CLOUD_WAKE_INSPECTOR);
            }
        });
        return 1;
    }
}

int32_t cp_cloud_inspector_poll(
    uint64_t *out_gen,
    int32_t  *out_status,
    uint8_t  *out_rgba,
    size_t    rgba_cap,
    uint32_t *out_w,
    uint32_t *out_h,
    uint32_t *out_orig_w,
    uint32_t *out_orig_h,
    uint64_t *out_pdf_pages,
    uint8_t  *out_text,
    size_t    text_cap,
    uint32_t *out_text_len
) {
    if (out_gen == NULL || out_status == NULL || out_w == NULL || out_h == NULL || out_orig_w == NULL || out_orig_h == NULL || out_pdf_pages == NULL || out_text_len == NULL) {
        return 0;
    }
    pthread_mutex_lock(&g_insp_lock);
    if (!g_insp_ready || g_insp_ready_gen != atomic_load(&g_insp_gen)) {
        g_insp_ready = NO;
        g_insp_ready_rgba = nil;
        g_insp_ready_text = nil;
        pthread_mutex_unlock(&g_insp_lock);
        return 0;
    }
    *out_gen = g_insp_ready_gen;
    *out_status = g_insp_ready_status;
    *out_w = g_insp_ready_w;
    *out_h = g_insp_ready_h;
    *out_orig_w = g_insp_ready_orig_w;
    *out_orig_h = g_insp_ready_orig_h;
    *out_pdf_pages = g_insp_ready_pdf_pages;
    *out_text_len = 0u;
    int32_t rc = 1;

    if (g_insp_ready_status == 1 && g_insp_ready_rgba != nil) {
        if (out_rgba != NULL && g_insp_ready_rgba.length <= rgba_cap) {
            memcpy(out_rgba, g_insp_ready_rgba.bytes, g_insp_ready_rgba.length);
            rc = (int32_t)g_insp_ready_rgba.length;
        } else {
            *out_status = -1;
            rc = -1;
        }
    } else if (g_insp_ready_status == 3 && g_insp_ready_text != nil && out_text != NULL && text_cap > 0) {
        NSData *td = [g_insp_ready_text dataUsingEncoding:NSUTF8StringEncoding];
        if (td != nil && td.length > 0) {
            size_t n = MIN(td.length, text_cap);
            memcpy(out_text, td.bytes, n);
            *out_text_len = (uint32_t)n;
        }
    }
    g_insp_ready = NO;
    g_insp_ready_rgba = nil;
    g_insp_ready_text = nil;
    pthread_mutex_unlock(&g_insp_lock);
    return rc;
}

// ---------- Circular Transfer Progress Ring Renderer (Finder-style) ----------

int32_t cp_cloud_progress_ring(
    uint32_t percent,
    uint32_t pixel_size,
    int32_t  dark,
    uint32_t accent_rgb,
    uint8_t *out_rgba,
    size_t   rgba_cap,
    uint32_t *out_w,
    uint32_t *out_h
) {
    if (out_rgba == NULL || pixel_size == 0 || pixel_size > 128u || out_w == NULL || out_h == NULL) return -1;
    size_t need = (size_t)pixel_size * (size_t)pixel_size * 4u;
    if (need > rgba_cap) return -2;
    if (percent > 100u) percent = 100u;

    memset(out_rgba, 0, need);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (cs == NULL) return -3;
    CGContextRef ctx = CGBitmapContextCreate(
        out_rgba, pixel_size, pixel_size, 8, (size_t)pixel_size * 4u, cs,
        (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big)
    );
    CGColorSpaceRelease(cs);
    if (ctx == NULL) return -4;

    CGFloat s = (CGFloat)pixel_size;
    CGFloat cx = s * 0.5;
    CGFloat cy = s * 0.5;
    CGFloat stroke = fmax(2.0, s * 0.09);
    CGFloat r = (s * 0.5) - stroke - 1.0;

    CGFloat ar = (CGFloat)((accent_rgb >> 16) & 0xFFu) / 255.0;
    CGFloat ag = (CGFloat)((accent_rgb >> 8) & 0xFFu) / 255.0;
    CGFloat ab = (CGFloat)(accent_rgb & 0xFFu) / 255.0;

    // Outer subtle track ring
    if (dark) {
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.30);
    } else {
        CGContextSetRGBStrokeColor(ctx, 0.0, 0.0, 0.0, 0.22);
    }
    CGContextSetLineWidth(ctx, stroke);
    CGContextAddArc(ctx, cx, cy, r, 0.0, 2.0 * M_PI, 0);
    CGContextStrokePath(ctx);

    // Filled pie wedge from 12 o'clock clockwise (in CG bottom-left coordinates, 12 o'clock is +pi/2, clockwise is decreasing angle -> clockwise=1)
    if (percent > 0u) {
        CGFloat frac = (CGFloat)percent / 100.0;
        CGFloat startA = M_PI_2;
        CGFloat endA = startA - frac * 2.0 * M_PI;
        CGContextSetRGBFillColor(ctx, ar, ag, ab, 0.92);
        CGContextMoveToPoint(ctx, cx, cy);
        CGContextAddArc(ctx, cx, cy, r - stroke * 0.45, startA, endA, 1);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);

        // Accent progress arc on rim
        CGContextSetRGBStrokeColor(ctx, ar, ag, ab, 0.95);
        CGContextSetLineWidth(ctx, stroke);
        CGContextAddArc(ctx, cx, cy, r, startA, endA, 1);
        CGContextStrokePath(ctx);
    }

    CGContextRelease(ctx);
    *out_w = pixel_size;
    *out_h = pixel_size;
    return (int32_t)need;
}

// ---------- Native iCloud Actions ----------

static int32_t write_err_msg(NSError *err, uint8_t *out_err, size_t err_cap) {
    if (err == nil || out_err == NULL || err_cap == 0) return 0;
    NSString *msg = err.localizedDescription ?: @"Operation failed";
    NSData *utf8 = [msg dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8 == nil || utf8.length == 0) return 0;
    size_t n = MIN(utf8.length, err_cap);
    memcpy(out_err, utf8.bytes, n);
    return (int32_t)n;
}

int32_t cp_cloud_download_item(const uint8_t *path_bytes, size_t path_len, uint8_t *out_err, size_t err_cap) {
    @autoreleasepool {
        NSString *path = cloud_nsstr(path_bytes, path_len);
        if (path.length == 0) return -1;
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url == nil) return -1;
        NSError *err = nil;
        BOOL ok = [[NSFileManager defaultManager] startDownloadingUbiquitousItemAtURL:url error:&err];
        if (!ok) {
            (void)write_err_msg(err, out_err, err_cap);
            return -2;
        }
        return 1;
    }
}

int32_t cp_cloud_evict_item(const uint8_t *path_bytes, size_t path_len, uint8_t *out_err, size_t err_cap) {
    @autoreleasepool {
        NSString *path = cloud_nsstr(path_bytes, path_len);
        if (path.length == 0) return -1;
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url == nil) return -1;
        NSError *err = nil;
        BOOL ok = [[NSFileManager defaultManager] evictUbiquitousItemAtURL:url error:&err];
        if (!ok) {
            (void)write_err_msg(err, out_err, err_cap);
            return -2;
        }
        return 1;
    }
}

int32_t cp_cloud_copy_link(const uint8_t *path_bytes, size_t path_len, uint8_t *out_url, size_t url_cap) {
    @autoreleasepool {
        NSString *path = cloud_nsstr(path_bytes, path_len);
        if (path.length == 0 || out_url == NULL || url_cap == 0) return -1;
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url == nil) return -1;
        NSDate *exp = nil;
        NSError *err = nil;
        NSURL *pubUrl = [[NSFileManager defaultManager] URLForPublishingUbiquitousItemAtURL:url expirationDate:&exp error:&err];
        if (pubUrl == nil || pubUrl.absoluteString.length == 0) {
            return -2;
        }
        NSData *utf8 = [pubUrl.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || utf8.length > url_cap) return -3;
        memcpy(out_url, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

int32_t cp_cloud_share_item(const uint8_t *path_bytes, size_t path_len, float x, float y) {
    @autoreleasepool {
        NSString *path = cloud_nsstr(path_bytes, path_len);
        if (path.length == 0 || NSApp == nil) return 0;
        NSURL *url = [NSURL fileURLWithPath:path];
        if (url == nil) return 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            @autoreleasepool {
                NSWindow *win = [NSApp keyWindow] ?: [NSApp mainWindow];
                if (win == nil && NSApp.windows.count > 0) win = NSApp.windows[0];
                NSView *cv = win.contentView;
                if (cv == nil) return;
                CGFloat ay = cv.isFlipped ? (CGFloat)y : (cv.bounds.size.height - (CGFloat)y);
                NSRect anchor = NSMakeRect((CGFloat)x, ay, 1.0, 1.0);
                NSSharingServicePicker *picker = [[NSSharingServicePicker alloc] initWithItems:@[ url ]];
                [picker showRelativeToRect:anchor ofView:cv preferredEdge:NSRectEdgeMinY];
            }
        });
        return 1;
    }
}

// ---------- Async Single-Folder Expand (reads ONLY the target folder on a background queue) ----------

int32_t cp_cloud_expand_start(uint64_t gen, const uint8_t *dir_bytes, size_t dir_len, int32_t show_hidden) {
    @autoreleasepool {
        if (!g_cloud_inited) (void)cp_cloud_init();
        NSString *dirPath = cloud_nsstr(dir_bytes, dir_len);
        if (dirPath.length == 0) return 0;
        atomic_store(&g_expand_gen, gen);
        NSString *dirCopy = [dirPath copy];
        BOOL wantHidden = (show_hidden != 0);

        dispatch_async(g_expand_queue, ^{
            @autoreleasepool {
                if (atomic_load(&g_expand_gen) != gen) return;
                const char *cdir = [dirCopy fileSystemRepresentation];
                if (cdir == NULL) return;

                NSMutableData *out = [NSMutableData dataWithCapacity:4096u];
                BOOL canceled = NO;
                if (!cloud_enumerate_dir_tsv(cdir, wantHidden, &g_expand_gen, gen, out, &canceled)) {
                    pthread_mutex_lock(&g_expand_lock);
                    if (atomic_load(&g_expand_gen) == gen) {
                        g_expand_ready_gen = gen;
                        g_expand_ready_data = [NSData data];
                        g_expand_ready_offset = 0u;
                    }
                    pthread_mutex_unlock(&g_expand_lock);
                    cloud_signal_wake(CLOUD_WAKE_EXPAND);
                    return;
                }

                if (canceled || atomic_load(&g_expand_gen) != gen) return;
                pthread_mutex_lock(&g_expand_lock);
                if (atomic_load(&g_expand_gen) == gen) {
                    g_expand_ready_gen = gen;
                    g_expand_ready_data = out;
                    g_expand_ready_offset = 0u;
                }
                pthread_mutex_unlock(&g_expand_lock);
                cloud_signal_wake(CLOUD_WAKE_EXPAND);
            }
        });
        return 1;
    }
}

int32_t cp_cloud_expand_cancel(uint64_t new_gen) {
    atomic_store(&g_expand_gen, new_gen);
    pthread_mutex_lock(&g_expand_lock);
    g_expand_ready_data = nil;
    g_expand_ready_offset = 0u;
    pthread_mutex_unlock(&g_expand_lock);
    return 1;
}

int32_t cp_cloud_expand_poll(
    uint64_t *out_gen,
    int32_t  *out_more,
    uint8_t  *out_buf,
    size_t    out_cap
) {
    if (out_gen == NULL || out_more == NULL || out_buf == NULL || out_cap == 0) return 0;
    *out_more = 0;
    pthread_mutex_lock(&g_expand_lock);
    if (g_expand_ready_data == nil) {
        pthread_mutex_unlock(&g_expand_lock);
        return 0;
    }
    uint64_t gen = g_expand_ready_gen;
    if (gen != atomic_load(&g_expand_gen)) {
        g_expand_ready_data = nil;
        g_expand_ready_offset = 0u;
        pthread_mutex_unlock(&g_expand_lock);
        return 0;
    }
    *out_gen = gen;
    size_t total = g_expand_ready_data.length;
    if (total == 0u) {
        g_expand_ready_data = nil;
        g_expand_ready_offset = 0u;
        pthread_mutex_unlock(&g_expand_lock);
        return -1;
    }
    const uint8_t *bytes = (const uint8_t *)g_expand_ready_data.bytes;
    size_t rem = total - g_expand_ready_offset;
    size_t chunk = rem;
    if (chunk > out_cap) {
        chunk = out_cap;
        while (chunk > 0 && bytes[g_expand_ready_offset + chunk - 1u] != '\n') {
            chunk--;
        }
        if (chunk == 0) chunk = out_cap;
    }
    memcpy(out_buf, bytes + g_expand_ready_offset, chunk);
    g_expand_ready_offset += chunk;
    if (g_expand_ready_offset >= total) {
        g_expand_ready_data = nil;
        g_expand_ready_offset = 0u;
        *out_more = 0;
    } else {
        *out_more = 1;
    }
    pthread_mutex_unlock(&g_expand_lock);
    return (int32_t)chunk;
}

// ---------- Lazy Finder Column Metadata (fetches ONLY visible columns for visible rows) ----------

static id read_xattr_plist_or_string(const char *cpath, const char *attr) {
    if (cpath == NULL || attr == NULL) return nil;
    ssize_t sz = getxattr(cpath, attr, NULL, 0, 0, XATTR_NOFOLLOW);
    if (sz <= 0 || sz > 65536) return nil;
    NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)sz];
    ssize_t got = getxattr(cpath, attr, buf.mutableBytes, (size_t)sz, 0, XATTR_NOFOLLOW);
    if (got != sz) return nil;
    id plist = [NSPropertyListSerialization propertyListWithData:buf options:NSPropertyListImmutable format:NULL error:nil];
    if (plist != nil) return plist;
    NSString *s = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding];
    return s;
}

static int64_t read_lazy_last_opened_ns(const char *cpath, NSString *path, BOOL is_dataless, MDItemRef *ioMdItem, BOOL *ioTriedMd) {
    id xval = read_xattr_plist_or_string(cpath, "com.apple.metadata:kMDItemLastUsedDate");
    if ([xval isKindOfClass:[NSDate class]]) {
        int64_t ns = cloud_nsdate_to_ns((NSDate *)xval);
        if (ns > 0) return ns;
    }
    if (!is_dataless) {
        if (!*ioTriedMd) {
            *ioTriedMd = YES;
            *ioMdItem = MDItemCreate(kCFAllocatorDefault, (__bridge CFStringRef)path);
        }
        if (*ioMdItem != NULL) {
            id rawDate = CFBridgingRelease(MDItemCopyAttribute(*ioMdItem, kMDItemLastUsedDate));
            id useCount = CFBridgingRelease(MDItemCopyAttribute(*ioMdItem, CFSTR("kMDItemUseCount")));
            id usedDates = CFBridgingRelease(MDItemCopyAttribute(*ioMdItem, CFSTR("kMDItemUsedDates")));
            if ([rawDate isKindOfClass:[NSDate class]] && (useCount != nil || usedDates != nil)) {
                return cloud_nsdate_to_ns((NSDate *)rawDate);
            }
        }
    }
    return 0;
}

static NSString *read_lazy_version(const char *cpath, NSString *path, BOOL is_raw_dir, BOOL is_dataless, MDItemRef *ioMdItem, BOOL *ioTriedMd) {
    id xval = read_xattr_plist_or_string(cpath, "com.apple.metadata:kMDItemVersion");
    if ([xval isKindOfClass:[NSString class]] && ((NSString *)xval).length > 0) {
        return (NSString *)xval;
    }
    if (is_raw_dir && !is_dataless) {
        NSString *ext = [[path pathExtension] lowercaseString];
        if ([ext isEqualToString:@"app"] || [ext isEqualToString:@"bundle"] || [ext isEqualToString:@"framework"]
            || [ext isEqualToString:@"plugin"] || [ext isEqualToString:@"prefpane"] || [ext isEqualToString:@"xpc"]
            || [ext isEqualToString:@"kext"] || [ext isEqualToString:@"appex"]) {
            NSString *plistPath = [path stringByAppendingPathComponent:@"Contents/Info.plist"];
            NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:plistPath];
            if (dict == nil) {
                plistPath = [path stringByAppendingPathComponent:@"Info.plist"];
                dict = [NSDictionary dictionaryWithContentsOfFile:plistPath];
            }
            if ([dict isKindOfClass:[NSDictionary class]]) {
                id shortVer = dict[@"CFBundleShortVersionString"];
                if ([shortVer isKindOfClass:[NSString class]] && ((NSString *)shortVer).length > 0) {
                    return (NSString *)shortVer;
                }
                id bundleVer = dict[@"CFBundleVersion"];
                if ([bundleVer isKindOfClass:[NSString class]] && ((NSString *)bundleVer).length > 0) {
                    return (NSString *)bundleVer;
                }
            }
        }
    }
    if (!is_dataless) {
        if (!*ioTriedMd) {
            *ioTriedMd = YES;
            *ioMdItem = MDItemCreate(kCFAllocatorDefault, (__bridge CFStringRef)path);
        }
        if (*ioMdItem != NULL) {
            id rawVer = CFBridgingRelease(MDItemCopyAttribute(*ioMdItem, kMDItemVersion));
            if ([rawVer isKindOfClass:[NSString class]] && ((NSString *)rawVer).length > 0) {
                return (NSString *)rawVer;
            }
        }
    }
    return @"";
}

static NSString *read_lazy_comments(const char *cpath, NSString *path, BOOL is_dataless, MDItemRef *ioMdItem, BOOL *ioTriedMd) {
    id xval = read_xattr_plist_or_string(cpath, "com.apple.metadata:kMDItemFinderComment");
    if ([xval isKindOfClass:[NSString class]] && ((NSString *)xval).length > 0) {
        return (NSString *)xval;
    }
    if (!is_dataless) {
        if (!*ioTriedMd) {
            *ioTriedMd = YES;
            *ioMdItem = MDItemCreate(kCFAllocatorDefault, (__bridge CFStringRef)path);
        }
        if (*ioMdItem != NULL) {
            id rawCmt = CFBridgingRelease(MDItemCopyAttribute(*ioMdItem, kMDItemFinderComment));
            if ([rawCmt isKindOfClass:[NSString class]] && ((NSString *)rawCmt).length > 0) {
                return (NSString *)rawCmt;
            }
        }
    }
    return @"";
}

static NSString *read_lazy_tags(const char *cpath, NSString *path) {
    NSURL *url = [NSURL fileURLWithPath:path];
    if (url != nil) {
        id tagVal = nil;
        if ([url getResourceValue:&tagVal forKey:NSURLTagNamesKey error:nil] && [tagVal isKindOfClass:[NSArray class]]) {
            NSArray *arr = (NSArray *)tagVal;
            if (arr.count > 0) return [arr componentsJoinedByString:@","];
        }
    }
    id xval = read_xattr_plist_or_string(cpath, "com.apple.metadata:_kMDItemUserTags");
    if ([xval isKindOfClass:[NSArray class]]) {
        NSMutableArray<NSString *> *clean = [NSMutableArray array];
        for (id item in (NSArray *)xval) {
            if (![item isKindOfClass:[NSString class]]) continue;
            NSString *s = (NSString *)item;
            NSRange nl = [s rangeOfString:@"\n"];
            NSString *name = (nl.location != NSNotFound) ? [s substringToIndex:nl.location] : s;
            if (name.length > 0) [clean addObject:name];
        }
        if (clean.count > 0) return [clean componentsJoinedByString:@","];
    }
    return @"";
}

static void push_colmeta_entry(uint64_t gen, NSData *data, BOOL is_done) {
    if (!is_done && (data == nil || data.length == 0)) return;
    pthread_mutex_lock(&g_colmeta_lock);
    int next_tail = (g_colmeta_tail + 1) % CLOUD_COLMETA_RING_CAP;
    if (next_tail == g_colmeta_head) {
        g_colmeta_ring[g_colmeta_head].data = nil;
        g_colmeta_ring[g_colmeta_head].is_done = NO;
        g_colmeta_head = (g_colmeta_head + 1) % CLOUD_COLMETA_RING_CAP;
    }
    g_colmeta_ring[g_colmeta_tail].gen = gen;
    g_colmeta_ring[g_colmeta_tail].data = data;
    g_colmeta_ring[g_colmeta_tail].is_done = is_done;
    g_colmeta_tail = next_tail;
    pthread_mutex_unlock(&g_colmeta_lock);
    cloud_signal_wake(CLOUD_WAKE_COLMETA);
}

static void push_colmeta_batch(uint64_t gen, NSData *data) {
    push_colmeta_entry(gen, data, NO);
}

static void push_colmeta_done(uint64_t gen) {
    push_colmeta_entry(gen, nil, YES);
}

int32_t cp_cloud_colmeta_start(uint64_t gen, uint32_t mask, const uint8_t *paths_bytes, size_t paths_len) {
    @autoreleasepool {
        if (!g_cloud_inited) (void)cp_cloud_init();
        atomic_store(&g_colmeta_gen, gen);
        if (mask == 0u || paths_bytes == NULL || paths_len == 0) return 0;
        NSString *joined = cloud_nsstr(paths_bytes, paths_len);
        NSArray<NSString *> *paths = [joined componentsSeparatedByString:@"\n"];
        if (paths.count == 0) return 0;

        dispatch_async(g_colmeta_queue, ^{
            @autoreleasepool {
                if (atomic_load(&g_colmeta_gen) != gen) return;
                const NSUInteger batchSize = 24u;
                NSUInteger total = paths.count;
                for (NSUInteger start = 0; start < total; start += batchSize) {
                    if (atomic_load(&g_colmeta_gen) != gen) return;
                    @autoreleasepool {
                        NSUInteger end = MIN(start + batchSize, total);
                        NSMutableString *out = [NSMutableString stringWithCapacity:(end - start) * 128u];

                        for (NSUInteger i = start; i < end; i++) {
                            if ((i & 7u) == 0u && atomic_load(&g_colmeta_gen) != gen) return;
                            NSString *p = paths[i];
                            if (p.length == 0) continue;
                            const char *cpath = [p fileSystemRepresentation];
                            if (cpath == NULL) continue;

                            struct stat st;
                            BOOL haveStat = (lstat(cpath, &st) == 0);
                            BOOL is_dataless = haveStat && ((st.st_flags & SF_DATALESS) != 0u);
                            BOOL is_symlink = haveStat && S_ISLNK(st.st_mode);
                            BOOL is_raw_dir = haveStat && S_ISDIR(st.st_mode);
                            if (is_symlink) {
                                struct stat fst;
                                if (stat(cpath, &fst) == 0) {
                                    is_raw_dir = S_ISDIR(fst.st_mode);
                                    if ((fst.st_flags & SF_DATALESS) != 0u) is_dataless = YES;
                                }
                            }

                            int64_t created_ns = 0;
                            int64_t added_ns = 0;
                            int64_t last_opened_ns = 0;
                            NSString *version = @"";
                            NSString *comments = @"";
                            NSString *tagsCsv = @"";

                            MDItemRef mdItem = NULL;
                            BOOL triedMd = NO;

                            if ((mask & (LAZY_COL_CREATED | LAZY_COL_ADDED)) != 0u) {
                                cloud_read_crtime_addedtime(cpath, is_symlink, haveStat ? &st : NULL, &created_ns, &added_ns);
                                if ((mask & LAZY_COL_ADDED) != 0u && added_ns == 0) {
                                    id xad = read_xattr_plist_or_string(cpath, "com.apple.metadata:kMDItemDateAdded");
                                    if ([xad isKindOfClass:[NSDate class]]) {
                                        added_ns = cloud_nsdate_to_ns((NSDate *)xad);
                                    }
                                }
                            }
                            if ((mask & LAZY_COL_LAST_OPENED) != 0u) {
                                last_opened_ns = read_lazy_last_opened_ns(cpath, p, is_dataless, &mdItem, &triedMd);
                            }
                            if ((mask & LAZY_COL_VERSION) != 0u) {
                                version = read_lazy_version(cpath, p, is_raw_dir, is_dataless, &mdItem, &triedMd);
                            }
                            if ((mask & LAZY_COL_COMMENTS) != 0u) {
                                comments = read_lazy_comments(cpath, p, is_dataless, &mdItem, &triedMd);
                            }
                            if ((mask & LAZY_COL_TAGS) != 0u) {
                                tagsCsv = read_lazy_tags(cpath, p);
                            }
                            if (mdItem != NULL) {
                                CFRelease(mdItem);
                            }

                            [out appendFormat:@"%lu\t%u\t%lld\t%lld\t%lld\t%@\t%@\t%@\n",
                                (unsigned long)i,
                                mask,
                                (long long)created_ns,
                                (long long)added_ns,
                                (long long)last_opened_ns,
                                cloud_clean_tsv(version),
                                cloud_clean_tsv(comments),
                                cloud_clean_tsv(tagsCsv)];
                        }

                        if (atomic_load(&g_colmeta_gen) != gen) return;
                        NSData *utf8 = [out dataUsingEncoding:NSUTF8StringEncoding];
                        push_colmeta_batch(gen, utf8);
                    }
                }
                if (atomic_load(&g_colmeta_gen) == gen) {
                    push_colmeta_done(gen);
                }
                malloc_zone_pressure_relief(NULL, 0);
            }
        });
        return 1;
    }
}

int32_t cp_cloud_colmeta_cancel(uint64_t new_gen) {
    atomic_store(&g_colmeta_gen, new_gen);
    pthread_mutex_lock(&g_colmeta_lock);
    for (int i = 0; i < CLOUD_COLMETA_RING_CAP; i++) {
        g_colmeta_ring[i].data = nil;
        g_colmeta_ring[i].is_done = NO;
    }
    g_colmeta_head = g_colmeta_tail = 0;
    pthread_mutex_unlock(&g_colmeta_lock);
    return 1;
}

int32_t cp_cloud_colmeta_poll(uint64_t *out_gen, uint8_t *out_buf, size_t out_cap) {
    if (out_gen == NULL || out_buf == NULL || out_cap == 0) return 0;
    pthread_mutex_lock(&g_colmeta_lock);
    uint64_t cur_gen = atomic_load(&g_colmeta_gen);
    while (g_colmeta_head != g_colmeta_tail) {
        CloudColMetaBatch b = g_colmeta_ring[g_colmeta_head];
        g_colmeta_ring[g_colmeta_head].data = nil;
        g_colmeta_ring[g_colmeta_head].is_done = NO;
        g_colmeta_head = (g_colmeta_head + 1) % CLOUD_COLMETA_RING_CAP;
        if (b.gen != cur_gen) {
            continue;
        }
        if (b.is_done) {
            *out_gen = b.gen;
            pthread_mutex_unlock(&g_colmeta_lock);
            return -1;
        }
        if (b.data == nil || b.data.length == 0) {
            continue;
        }
        size_t len = MIN(b.data.length, out_cap);
        if (b.data.length > out_cap) {
            const uint8_t *ptr = (const uint8_t *)b.data.bytes;
            while (len > 0 && ptr[len - 1u] != '\n') len--;
        }
        if (len == 0) continue;
        memcpy(out_buf, b.data.bytes, len);
        *out_gen = b.gen;
        pthread_mutex_unlock(&g_colmeta_lock);
        return (int32_t)len;
    }
    pthread_mutex_unlock(&g_colmeta_lock);
    return 0;
}
