#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#include <copyfile.h>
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
#include <time.h>
#include <unistd.h>

typedef struct {
    uint64_t active_job_id;
    uint64_t bytes_done;
    uint64_t bytes_total;
    uint32_t active;
    uint32_t panel_visible;
    uint32_t queued_count;
    uint32_t completed_ready;
    uint32_t kind;
    uint32_t file_len;
    uint32_t label_len;
} CpCopyProgress;

static int              g_copy_pipe[2] = { -1, -1 };
static BOOL             g_copy_inited = NO;
static BOOL             g_use_private_pb = YES; // Safe default: never touch generalPasteboard until init(0).
static NSString        *g_private_pb_name = nil;
static dispatch_queue_t g_copy_queue = nil;
static pthread_mutex_t  g_copy_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t   g_copy_idle_cv = PTHREAD_COND_INITIALIZER;
static uint64_t         g_next_job_id = 1uLL;
static uint64_t         g_test_delay_ms = 0uLL;

@interface CpCopyItem : NSObject
@property (nonatomic, assign) char kind; // 'C' copy, 'M' move, 'X' forced cross-volume move
@property (nonatomic, assign) BOOL replaceExisting;
@property (nonatomic, copy) NSString *src;
@property (nonatomic, copy) NSString *dst;
@end

@implementation CpCopyItem
@end

@interface CpCopyJob : NSObject {
@public
    atomic_bool _cancelled;
}
@property (nonatomic, assign) uint64_t jobId;
@property (nonatomic, assign) uint32_t kind; // 0=copy, 1=move, 2=duplicate
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy) NSString *destDir;
@property (nonatomic, copy) NSString *trashDir;
@property (nonatomic, assign) BOOL qaMode;
@property (nonatomic, copy) NSArray<CpCopyItem *> *items;
@property (nonatomic, assign) uint64_t startNs;
@property (nonatomic, assign) uint64_t bytesDone;
@property (nonatomic, assign) uint64_t bytesTotal;
@property (nonatomic, assign) BOOL panelVisible;
@property (nonatomic, copy) NSString *currentFile;
@property (nonatomic, assign) uint64_t lastWakeNs;
@end

@implementation CpCopyJob
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        atomic_init(&_cancelled, false);
        _label = @"";
        _destDir = @"";
        _trashDir = @"";
        _currentFile = @"";
        _items = @[];
    }
    return self;
}
@end

static NSMutableArray<CpCopyJob *> *g_pending_jobs = nil;
static CpCopyJob                   *g_active_job = nil;
static NSMutableArray<NSString *>      *g_completed_tsvs = nil;

static uint64_t copy_monotonic_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void copy_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static NSString *copy_nsstring(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s != nil ? s : @"";
}

static NSString *copy_escape_field(NSString *s) {
    NSString *r = [(s ?: @"") stringByReplacingOccurrencesOfString:@"%" withString:@"%25"];
    r = [r stringByReplacingOccurrencesOfString:@"\t" withString:@"%09"];
    r = [r stringByReplacingOccurrencesOfString:@"\n" withString:@"%0A"];
    return [r stringByReplacingOccurrencesOfString:@"\r" withString:@"%0D"];
}

static NSString *copy_unescape_field(NSString *s) {
    NSString *r = [s stringByReplacingOccurrencesOfString:@"%09" withString:@"\t"];
    r = [r stringByReplacingOccurrencesOfString:@"%0A" withString:@"\n"];
    r = [r stringByReplacingOccurrencesOfString:@"%0D" withString:@"\r"];
    return [r stringByReplacingOccurrencesOfString:@"%25" withString:@"%"];
}

static int32_t copy_write_utf8(NSString *s, uint8_t *out_buf, size_t out_cap) {
    if (s == nil || out_buf == NULL || out_cap == 0) return 0;
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (d == nil || d.length == 0) return 0;
    size_t n = d.length;
    if (n > out_cap) n = out_cap;
    memcpy(out_buf, d.bytes, n);
    return (int32_t)n;
}

static void copy_signal_wake(void) {
    int wfd = g_copy_pipe[1];
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ign = write(wfd, &b, 1);
        (void)_ign;
    }
}

static void copy_drain_pipe(void) {
    int rfd = g_copy_pipe[0];
    if (rfd < 0) return;
    uint8_t buf[64];
    while (read(rfd, buf, sizeof(buf)) > 0) {
    }
}

static NSPasteboard *copy_active_pasteboard(void) {
    if (!g_use_private_pb) {
        return [NSPasteboard generalPasteboard];
    }
    if (g_private_pb_name == nil || g_private_pb_name.length == 0) {
        g_private_pb_name = [NSString stringWithFormat:@"com.crimsonpath.private.%d", (int)getpid()];
    }
    return [NSPasteboard pasteboardWithName:g_private_pb_name];
}

// ---------- Initialization & Pasteboard API ----------

int32_t cp_copy_init(int32_t qa_mode) {
    @autoreleasepool {
        pthread_mutex_lock(&g_copy_lock);
        g_use_private_pb = (qa_mode != 0);
        if (g_use_private_pb) {
            if (g_private_pb_name == nil || g_private_pb_name.length == 0) {
                g_private_pb_name = [NSString stringWithFormat:@"com.crimsonpath.qa.%d", (int)getpid()];
            }
        }
        if (!g_copy_inited) {
            if (pipe(g_copy_pipe) == 0) {
                copy_set_nonblock_cloexec(g_copy_pipe[0]);
                copy_set_nonblock_cloexec(g_copy_pipe[1]);
            } else {
                g_copy_pipe[0] = -1;
                g_copy_pipe[1] = -1;
            }
            g_pending_jobs = [[NSMutableArray alloc] init];
            g_completed_tsvs = [[NSMutableArray alloc] init];
            g_copy_inited = YES;
        }
        int fd = g_copy_pipe[0];
        pthread_mutex_unlock(&g_copy_lock);
        return fd;
    }
}

int32_t cp_copy_use_private_pb(const uint8_t *name, size_t name_len) {
    @autoreleasepool {
        pthread_mutex_lock(&g_copy_lock);
        g_use_private_pb = YES;
        NSString *ns = copy_nsstring(name, name_len);
        if (ns.length > 0) {
            g_private_pb_name = ns;
        } else {
            g_private_pb_name = [NSString stringWithFormat:@"com.crimsonpath.test.%d", (int)getpid()];
        }
        pthread_mutex_unlock(&g_copy_lock);
        return 1;
    }
}

int64_t cp_copy_pb_write_files(const uint8_t *escaped_paths_nl, size_t paths_len) {
    @autoreleasepool {
        NSString *raw = copy_nsstring(escaped_paths_nl, paths_len);
        if (raw.length == 0) return -1;
        NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"\n"];
        NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:parts.count];
        NSMutableArray<NSString *> *cleanPaths = [NSMutableArray arrayWithCapacity:parts.count];
        for (NSString *field in parts) {
            if (field.length == 0) continue;
            NSString *p = copy_unescape_field(field);
            NSURL *u = [NSURL fileURLWithPath:p];
            if (u != nil) {
                [urls addObject:u];
                [cleanPaths addObject:p];
            }
        }
        if (urls.count == 0) return -1;

        NSPasteboard *pb = copy_active_pasteboard();
        [pb clearContents];
        // Write NSURL objects so Finder (and all macOS apps) receive standard file URLs,
        // and add plain-text paths so text editors / Terminal receive the path list.
        BOOL ok = [pb writeObjects:urls];
        if (!ok) return -1;
        NSString *joined = [cleanPaths componentsJoinedByString:@"\n"];
        [pb addTypes:@[NSPasteboardTypeString] owner:nil];
        [pb setString:joined forType:NSPasteboardTypeString];
        return (int64_t)[pb changeCount];
    }
}

int64_t cp_copy_pb_write_urls_only(const uint8_t *paths_nl, size_t paths_len) {
    @autoreleasepool {
        NSString *raw = copy_nsstring(paths_nl, paths_len);
        if (raw.length == 0) return -1;
        NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"\n"];
        NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:parts.count];
        for (NSString *p in parts) {
            if (p.length == 0) continue;
            NSURL *u = [NSURL fileURLWithPath:p];
            if (u != nil) [urls addObject:u];
        }
        if (urls.count == 0) return -1;

        NSPasteboard *pb = copy_active_pasteboard();
        [pb clearContents];
        if (![pb writeObjects:urls]) return -1;
        return (int64_t)[pb changeCount];
    }
}

int64_t cp_copy_pb_write_text(const uint8_t *text, size_t text_len) {
    @autoreleasepool {
        NSString *s = copy_nsstring(text, text_len);
        NSPasteboard *pb = copy_active_pasteboard();
        [pb clearContents];
        if (s.length > 0) {
            [pb setString:s forType:NSPasteboardTypeString];
        }
        return (int64_t)[pb changeCount];
    }
}

int32_t cp_copy_pb_read_files(uint8_t *out_buf, size_t out_cap, int64_t *out_change_count) {
    @autoreleasepool {
        NSPasteboard *pb = copy_active_pasteboard();
        if (pb == nil) return INT32_MIN;
        NSInteger change_count = pb.changeCount;
        NSDictionary *opts = @{ NSPasteboardURLReadingFileURLsOnlyKey : @YES };
        NSArray *urls = [pb readObjectsForClasses:@[ [NSURL class] ] options:opts];
        NSMutableArray<NSString *> *paths = [NSMutableArray array];
        for (id obj in urls) {
            if ([obj isKindOfClass:[NSURL class]]) {
                NSURL *u = (NSURL *)obj;
                if (u.isFileURL && u.path.length > 0) {
                    [paths addObject:copy_escape_field(u.path)];
                }
            }
        }
        if (paths.count == 0) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            id plist = [pb propertyListForType:NSFilenamesPboardType];
#pragma clang diagnostic pop
            if ([plist isKindOfClass:[NSArray class]]) {
                for (id it in (NSArray *)plist) {
                    if ([it isKindOfClass:[NSString class]] && [(NSString *)it length] > 0) {
                        [paths addObject:copy_escape_field((NSString *)it)];
                    }
                }
            }
        }
        if (pb.changeCount != change_count) return INT32_MIN;
        if (out_change_count != NULL) *out_change_count = (int64_t)change_count;
        if (paths.count == 0) return 0;
        NSString *joined = [paths componentsJoinedByString:@"\n"];
        NSData *utf8 = [joined dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || utf8.length > (size_t)INT32_MAX) return INT32_MIN;
        if (utf8.length > out_cap) return -(int32_t)utf8.length;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

int32_t cp_copy_pb_read_text(uint8_t *out_buf, size_t out_cap, int64_t *out_change_count) {
    @autoreleasepool {
        NSPasteboard *pb = copy_active_pasteboard();
        if (out_change_count != NULL) {
            *out_change_count = (int64_t)[pb changeCount];
        }
        NSString *s = [pb stringForType:NSPasteboardTypeString];
        if (s == nil || s.length == 0) return 0;
        NSData *utf8 = [s dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil) return 0;
        if (utf8.length > out_cap) return -1;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

int64_t cp_copy_pb_change_count(void) {
    @autoreleasepool {
        return (int64_t)[copy_active_pasteboard() changeCount];
    }
}

// ---------- Volume & Trash Helpers ----------

static BOOL copy_same_volume_paths(NSString *a, NSString *b) {
    if (a.length == 0 || b.length == 0) return YES;
    struct stat sa, sb;
    if (lstat(a.fileSystemRepresentation, &sa) != 0) return YES;
    NSString *bCheck = b;
    if (lstat(bCheck.fileSystemRepresentation, &sb) != 0) {
        bCheck = [b stringByDeletingLastPathComponent];
        if (lstat(bCheck.fileSystemRepresentation, &sb) != 0) return YES;
    }
    return sa.st_dev == sb.st_dev;
}

int32_t cp_copy_same_volume(const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len) {
    @autoreleasepool {
        NSString *pa = copy_nsstring(a, a_len);
        NSString *pb = copy_nsstring(b, b_len);
        return copy_same_volume_paths(pa, pb) ? 1 : 0;
    }
}

static NSString *copy_unique_in_dir(NSString *dir, NSString *base) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *cand = [dir stringByAppendingPathComponent:base];
    struct stat st;
    if (lstat(cand.fileSystemRepresentation, &st) != 0) {
        return cand;
    }
    NSString *ext = [base pathExtension];
    NSString *stem = [base stringByDeletingPathExtension];
    for (uint64_t n = 2; n < 100000; n++) {
        NSString *name = ext.length > 0
            ? [NSString stringWithFormat:@"%@ %llu.%@", stem, (unsigned long long)n, ext]
            : [NSString stringWithFormat:@"%@ %llu", stem, (unsigned long long)n];
        cand = [dir stringByAppendingPathComponent:name];
        if (lstat(cand.fileSystemRepresentation, &st) != 0) {
            return cand;
        }
    }
    (void)fm;
    return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%u", base, arc4random()]];
}

// Moves an existing item to macOS Trash (when !qaMode) or localTrashDir (qaMode / fallback)
// so Replace is always undoable without polluting the user's real Trash during QA/tests.
static NSString *copy_trash_for_replace(NSString *path, NSString *localTrashDir, BOOL qaMode) {
    if (path.length == 0) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (!qaMode) {
        NSURL *srcURL = [NSURL fileURLWithPath:path];
        NSURL *resURL = nil;
        NSError *err = nil;
        if ([fm trashItemAtURL:srcURL resultingItemURL:&resURL error:&err] && resURL != nil && resURL.path.length > 0) {
            return resURL.path;
        }
    }
    if (localTrashDir.length == 0) return nil;
    [fm createDirectoryAtPath:localTrashDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *base = [path lastPathComponent];
    NSString *dst = copy_unique_in_dir(localTrashDir, base);
    if (renamex_np(path.fileSystemRepresentation, dst.fileSystemRepresentation, RENAME_EXCL) == 0) {
        return dst;
    }
    NSError *err = nil;
    if ([fm moveItemAtPath:path toPath:dst error:&err]) {
        return dst;
    }
    return nil;
}

static NSString *copy_make_staging_path(NSString *finalDst, uint64_t jobId, NSUInteger itemIdx) {
    NSString *dir = [finalDst stringByDeletingLastPathComponent];
    NSString *base = [finalDst lastPathComponent];
    NSString *prefix = [NSString stringWithFormat:@".cp-replace-%llu-%lu-%u-",
                        (unsigned long long)jobId, (unsigned long)itemIdx, arc4random_uniform(99999u)];
    NSString *name = [prefix stringByAppendingString:base];
    return [dir stringByAppendingPathComponent:name];
}

// ---------- Background copyfile(3) Worker ----------

typedef struct {
    __unsafe_unretained CpCopyJob *job;
    uint64_t base_bytes;
    uint64_t current_file_size;
    uint64_t current_copied;
    char     writing_path[PATH_MAX];
    uint64_t files_finished_in_dir;
    uint64_t test_delay_ms;
} CpCopyFileCtx;

static void copy_update_progress(CpCopyJob *job, uint64_t bytesDone, NSString *fileName, BOOL forceFileChange) {
    uint64_t now = copy_monotonic_ns();
    uint64_t elapsed_ms = (now >= job.startNs) ? ((now - job.startNs) / 1000000uLL) : 0uLL;
    BOOL shouldWake = NO;

    pthread_mutex_lock(&g_copy_lock);
    if (bytesDone > job.bytesDone) {
        job.bytesDone = bytesDone;
    }
    if (fileName != nil && fileName.length > 0) {
        job.currentFile = fileName;
    }
    if (elapsed_ms >= 300uLL) {
        BOOL firstShow = !job.panelVisible;
        job.panelVisible = YES;
        if (firstShow || forceFileChange || (now - job.lastWakeNs) >= 50000000uLL) {
            job.lastWakeNs = now;
            shouldWake = YES;
        }
    }
    pthread_mutex_unlock(&g_copy_lock);

    if (shouldWake) {
        copy_signal_wake();
    }
}

static int copyfile_status_cb(int what, int stage, copyfile_state_t state,
                              const char *src, const char *dst, void *vctx) {
    CpCopyFileCtx *ctx = (CpCopyFileCtx *)vctx;
    CpCopyJob *job = ctx->job;
    if (atomic_load(&job->_cancelled)) {
        return COPYFILE_QUIT;
    }

    if (what == COPYFILE_RECURSE_FILE) {
        if (stage == COPYFILE_START) {
            if (dst != NULL) {
                strlcpy(ctx->writing_path, dst, sizeof(ctx->writing_path));
            }
            ctx->current_copied = 0uLL;
            ctx->current_file_size = 0uLL;
            if (src != NULL) {
                struct stat st;
                if (lstat(src, &st) == 0 && S_ISREG(st.st_mode)) {
                    ctx->current_file_size = (uint64_t)st.st_size;
                }
                NSString *bn = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:src length:strlen(src)];
                copy_update_progress(job, ctx->base_bytes, [bn lastPathComponent], YES);
            }
        } else if (stage == COPYFILE_FINISH) {
            ctx->writing_path[0] = '\0';
            uint64_t added = ctx->current_copied > ctx->current_file_size ? ctx->current_copied : ctx->current_file_size;
            ctx->base_bytes += added;
            ctx->current_copied = 0uLL;
            ctx->current_file_size = 0uLL;
            ctx->files_finished_in_dir += 1uLL;
            copy_update_progress(job, ctx->base_bytes, nil, NO);
        }
    } else if (what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS) {
        if (ctx->test_delay_ms > 0uLL) {
            usleep((useconds_t)(ctx->test_delay_ms * 1000uLL));
            if (atomic_load(&job->_cancelled)) {
                return COPYFILE_QUIT;
            }
        }
        off_t copied = 0;
        if (copyfile_state_get(state, COPYFILE_STATE_COPIED, &copied) == 0 && copied >= 0) {
            ctx->current_copied = (uint64_t)copied;
        }
        copy_update_progress(job, ctx->base_bytes + ctx->current_copied, nil, NO);
    } else if (what == COPYFILE_RECURSE_DIR || what == COPYFILE_RECURSE_DIR_CLEANUP) {
        if (atomic_load(&job->_cancelled)) {
            return COPYFILE_QUIT;
        }
    }

    return atomic_load(&job->_cancelled) ? COPYFILE_QUIT : COPYFILE_CONTINUE;
}

static uint64_t copy_measure_path_bytes(NSString *path, CpCopyJob *job) {
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return 0uLL;
    if (S_ISREG(st.st_mode)) return (uint64_t)st.st_size;
    if (!S_ISDIR(st.st_mode)) return 0uLL;

    char *paths[2] = { (char *)path.fileSystemRepresentation, NULL };
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (fts == NULL) return 0uLL;
    uint64_t total = 0uLL;
    uint64_t steps = 0uLL;
    FTSENT *ent = NULL;
    while ((ent = fts_read(fts)) != NULL) {
        if ((++steps & 63uLL) == 0uLL && atomic_load(&job->_cancelled)) {
            break;
        }
        if (ent->fts_info == FTS_F && ent->fts_statp != NULL) {
            total += (uint64_t)ent->fts_statp->st_size;
        }
    }
    fts_close(fts);
    return total;
}

static void copy_dispatch_job_locked(CpCopyJob *job);

static void copy_run_job(CpCopyJob *job) {
    @autoreleasepool {
        uint64_t now = copy_monotonic_ns();
        pthread_mutex_lock(&g_copy_lock);
        job.startNs = now;
        job.lastWakeNs = now;
        job.bytesDone = 0uLL;
        job.bytesTotal = 0uLL;
        job.panelVisible = NO;
        if (job.items.count > 0) {
            job.currentFile = [job.items[0].src lastPathComponent] ?: @"";
        }
        uint64_t delayMs = g_test_delay_ms;
        pthread_mutex_unlock(&g_copy_lock);

        // Pre-scan total bytes for items that will copy data (skipping same-volume instant renames).
        uint64_t totalBytes = 0uLL;
        for (CpCopyItem *it in job.items) {
            if (atomic_load(&job->_cancelled)) break;
            BOOL isSameVolMove = (it.kind == 'M') && copy_same_volume_paths(it.src, it.dst);
            if (!isSameVolMove) {
                totalBytes += copy_measure_path_bytes(it.src, job);
            }
        }
        pthread_mutex_lock(&g_copy_lock);
        job.bytesTotal = totalBytes;
        pthread_mutex_unlock(&g_copy_lock);

        NSMutableString *opsTsv = [[NSMutableString alloc] init];
        NSString *errMsg = @"";
        BOOL hadError = NO;
        NSFileManager *fm = [NSFileManager defaultManager];

        CpCopyFileCtx ctx;
        memset(&ctx, 0, sizeof(ctx));
        ctx.job = job;
        ctx.test_delay_ms = delayMs;

        for (NSUInteger idx = 0; idx < job.items.count; idx++) {
            if (atomic_load(&job->_cancelled)) break;
            CpCopyItem *it = job.items[idx];
            NSString *base = [it.src lastPathComponent] ?: @"";
            copy_update_progress(job, ctx.base_bytes, base, YES);

            struct stat srcSt;
            if (lstat(it.src.fileSystemRepresentation, &srcSt) != 0) {
                errMsg = [NSString stringWithFormat:@"Source not found: %@", base];
                hadError = YES;
                continue;
            }

            BOOL isMove = (it.kind == 'M' || it.kind == 'X');
            BOOL tryFastRename = (it.kind == 'M') && copy_same_volume_paths(it.src, it.dst);

            if (tryFastRename) {
                NSString *trashed = nil;
                if (it.replaceExisting) {
                    trashed = copy_trash_for_replace(it.dst, job.trashDir, job.qaMode);
                    if (trashed == nil) {
                        errMsg = [NSString stringWithFormat:@"Could not move existing '%@' to Trash", base];
                        hadError = YES;
                        continue;
                    }
                }
                if (renamex_np(it.src.fileSystemRepresentation, it.dst.fileSystemRepresentation, RENAME_EXCL) == 0) {
                    if (trashed != nil) {
                        [opsTsv appendFormat:@"TRASH\t%@\t%@\n", copy_escape_field(it.dst), copy_escape_field(trashed)];
                    }
                    [opsTsv appendFormat:@"MOVE\t%@\t%@\n", copy_escape_field(it.src), copy_escape_field(it.dst)];
                    continue;
                }
                int rerr = errno;
                if (trashed != nil) {
                    (void)renamex_np(trashed.fileSystemRepresentation, it.dst.fileSystemRepresentation, RENAME_EXCL);
                }
                if (rerr != EXDEV) {
                    errMsg = [NSString stringWithFormat:@"Move failed for '%@': %s", base, strerror(rerr)];
                    hadError = YES;
                    continue;
                }
                // EXDEV: fall through to cross-volume copy + remove.
            }

            // Copy (or cross-volume Move) via copyfile(3).
            // When replacing an existing item, stage into a temp sibling so Cancel NEVER damages the existing file.
            NSString *writeDst = it.replaceExisting
                ? copy_make_staging_path(it.dst, job.jobId, idx)
                : it.dst;

            const char *srcC = it.src.fileSystemRepresentation;
            const char *writeDstC = writeDst.fileSystemRepresentation;

            ctx.writing_path[0] = '\0';
            ctx.current_copied = 0uLL;
            ctx.files_finished_in_dir = 0uLL;

            copyfile_state_t cfState = copyfile_state_alloc();
            uint32_t bsize = 1024u * 1024u;
            copyfile_state_set(cfState, COPYFILE_STATE_BSIZE, &bsize);
            copyfile_state_set(cfState, COPYFILE_STATE_STATUS_CB, &copyfile_status_cb);
            copyfile_state_set(cfState, COPYFILE_STATE_STATUS_CTX, &ctx);

            int rc = -1;
            int savedErrno = 0;
            BOOL isDir = S_ISDIR(srcSt.st_mode);
            BOOL isReg = S_ISREG(srcSt.st_mode);

            if (isDir) {
                rc = copyfile(srcC, writeDstC, cfState,
                              COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_EXCL);
                savedErrno = errno;
            } else if (isReg) {
                strlcpy(ctx.writing_path, writeDstC, sizeof(ctx.writing_path));
                ctx.current_file_size = (uint64_t)srcSt.st_size;
                rc = copyfile(srcC, writeDstC, cfState,
                              COPYFILE_ALL | COPYFILE_NOFOLLOW | COPYFILE_EXCL);
                savedErrno = errno;
                if (rc == 0) {
                    ctx.writing_path[0] = '\0';
                    uint64_t added = ctx.current_copied > ctx.current_file_size ? ctx.current_copied : ctx.current_file_size;
                    ctx.base_bytes += added;
                    copy_update_progress(job, ctx.base_bytes, nil, NO);
                }
            } else {
                strlcpy(ctx.writing_path, writeDstC, sizeof(ctx.writing_path));
                rc = copyfile(srcC, writeDstC, cfState,
                              COPYFILE_ALL | COPYFILE_NOFOLLOW | COPYFILE_EXCL);
                savedErrno = errno;
                if (rc == 0) {
                    ctx.writing_path[0] = '\0';
                }
            }
            copyfile_state_free(cfState);

            BOOL wasCancelled = atomic_load(&job->_cancelled);
            if (rc != 0 || wasCancelled) {
                // Remove ONLY the partial file/dir created by this job (or the staging path when replacing).
                // Never unlink or remove a pre-existing destination when copyfile fails with EEXIST.
                if (it.replaceExisting) {
                    [fm removeItemAtPath:writeDst error:nil];
                } else if (!wasCancelled && savedErrno == EEXIST) {
                    // Destination already existed before copyfile(COPYFILE_EXCL); leave it untouched.
                } else if (isDir) {
                    if (ctx.writing_path[0] != '\0') {
                        (void)unlink(ctx.writing_path);
                    }
                    if (ctx.files_finished_in_dir == 0uLL) {
                        [fm removeItemAtPath:writeDst error:nil];
                    } else if (!isMove) {
                        // Some files inside this newly created directory finished before cancel;
                        // record the created directory so Undo removes everything this job created.
                        [opsTsv appendFormat:@"COPY\t%@\t%@\n", copy_escape_field(it.src), copy_escape_field(it.dst)];
                    }
                } else {
                    if (ctx.writing_path[0] != '\0') {
                        (void)unlink(ctx.writing_path);
                    } else {
                        (void)unlink(writeDstC);
                    }
                }
                if (wasCancelled) {
                    break;
                }
                errMsg = [NSString stringWithFormat:@"Copy failed for '%@': %s", base, strerror(savedErrno)];
                hadError = YES;
                continue;
            }

            // Copy succeeded. If replacing, move old destination to Trash and atomically swap staging into place.
            NSString *trashed = nil;
            if (it.replaceExisting) {
                trashed = copy_trash_for_replace(it.dst, job.trashDir, job.qaMode);
                if (trashed == nil) {
                    [fm removeItemAtPath:writeDst error:nil];
                    errMsg = [NSString stringWithFormat:@"Could not move existing '%@' to Trash", base];
                    hadError = YES;
                    continue;
                }
                if (renamex_np(writeDstC, it.dst.fileSystemRepresentation, RENAME_EXCL) != 0) {
                    int rerr = errno;
                    (void)renamex_np(trashed.fileSystemRepresentation, it.dst.fileSystemRepresentation, RENAME_EXCL);
                    [fm removeItemAtPath:writeDst error:nil];
                    errMsg = [NSString stringWithFormat:@"Replace failed for '%@': %s", base, strerror(rerr)];
                    hadError = YES;
                    continue;
                }
            }

            if (isMove) {
                NSError *rmErr = nil;
                if (![fm removeItemAtPath:it.src error:&rmErr]) {
                    // Copy succeeded, source removal failed — still record as COPY so Undo can remove destination.
                    if (trashed != nil) {
                        [opsTsv appendFormat:@"TRASH\t%@\t%@\n", copy_escape_field(it.dst), copy_escape_field(trashed)];
                    }
                    [opsTsv appendFormat:@"COPY\t%@\t%@\n", copy_escape_field(it.src), copy_escape_field(it.dst)];
                    errMsg = [NSString stringWithFormat:@"Copied '%@' but could not remove original", base];
                    hadError = YES;
                    continue;
                }
                if (trashed != nil) {
                    [opsTsv appendFormat:@"TRASH\t%@\t%@\n", copy_escape_field(it.dst), copy_escape_field(trashed)];
                }
                [opsTsv appendFormat:@"MOVE\t%@\t%@\n", copy_escape_field(it.src), copy_escape_field(it.dst)];
            } else {
                if (trashed != nil) {
                    [opsTsv appendFormat:@"TRASH\t%@\t%@\n", copy_escape_field(it.dst), copy_escape_field(trashed)];
                }
                [opsTsv appendFormat:@"COPY\t%@\t%@\n", copy_escape_field(it.src), copy_escape_field(it.dst)];
            }
        }

        NSString *statusStr = atomic_load(&job->_cancelled)
            ? @"cancelled"
            : (hadError ? @"error" : @"ok");
        NSString *header = [NSString stringWithFormat:@"JOB\t%llu\t%@\t%u\t%@\t%@\t%@\n",
                            (unsigned long long)job.jobId,
                            statusStr,
                            job.kind,
                            copy_escape_field(job.destDir),
                            copy_escape_field(job.label),
                            copy_escape_field(errMsg)];
        NSString *full = [header stringByAppendingString:opsTsv];

        BOOL wentIdle = NO;
        pthread_mutex_lock(&g_copy_lock);
        if (g_completed_tsvs == nil) {
            g_completed_tsvs = [[NSMutableArray alloc] init];
        }
        [g_completed_tsvs addObject:full];
        if (g_pending_jobs != nil && g_pending_jobs.count > 0) {
            CpCopyJob *next = g_pending_jobs[0];
            [g_pending_jobs removeObjectAtIndex:0];
            g_active_job = next;
            copy_dispatch_job_locked(next);
        } else {
            g_active_job = nil;
            wentIdle = YES;
            pthread_cond_broadcast(&g_copy_idle_cv);
        }
        pthread_mutex_unlock(&g_copy_lock);

        if (wentIdle) {
            malloc_zone_pressure_relief(NULL, 0);
        }
        copy_signal_wake();
    }
}

static void copy_dispatch_job_locked(CpCopyJob *job) {
    if (g_copy_queue == nil) {
        g_copy_queue = dispatch_queue_create("com.crimsonpath.copy.serial", DISPATCH_QUEUE_SERIAL);
    }
    dispatch_async(g_copy_queue, ^{
        copy_run_job(job);
    });
}

// ---------- Public Job Queue API ----------

uint64_t cp_copy_submit_job(
    uint32_t       kind,
    const uint8_t *label,     size_t label_len,
    const uint8_t *dest_dir,  size_t dest_len,
    const uint8_t *trash_dir, size_t trash_len,
    int32_t        qa_mode,
    const uint8_t *items_tsv, size_t items_len
) {
    @autoreleasepool {
        NSString *raw = copy_nsstring(items_tsv, items_len);
        if (raw.length == 0) return 0uLL;
        NSMutableArray<CpCopyItem *> *items = [NSMutableArray array];
        for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
            if (line.length == 0) continue;
            NSArray<NSString *> *cols = [line componentsSeparatedByString:@"\t"];
            if (cols.count != 4) return 0uLL;
            NSString *kstr = cols[0];
            NSString *rstr = cols[1];
            NSString *src  = copy_unescape_field(cols[2]);
            NSString *dst  = copy_unescape_field(cols[3]);
            if (src.length == 0 || dst.length == 0) continue;
            CpCopyItem *it = [[CpCopyItem alloc] init];
            it.kind = kstr.length > 0 ? (char)[kstr characterAtIndex:0] : 'C';
            it.replaceExisting = [rstr isEqualToString:@"1"];
            it.src = src;
            it.dst = dst;
            [items addObject:it];
        }
        if (items.count == 0) return 0uLL;

        CpCopyJob *job = [[CpCopyJob alloc] init];
        job.kind = kind;
        job.label = copy_nsstring(label, label_len);
        job.destDir = copy_nsstring(dest_dir, dest_len);
        job.trashDir = copy_nsstring(trash_dir, trash_len);
        job.qaMode = (qa_mode != 0);
        job.items = items;

        pthread_mutex_lock(&g_copy_lock);
        if (g_pending_jobs == nil) g_pending_jobs = [[NSMutableArray alloc] init];
        if (g_completed_tsvs == nil) g_completed_tsvs = [[NSMutableArray alloc] init];
        uint64_t jid = g_next_job_id++;
        job.jobId = jid;
        if (g_active_job == nil) {
            g_active_job = job;
            copy_dispatch_job_locked(job);
        } else {
            [g_pending_jobs addObject:job];
        }
        pthread_mutex_unlock(&g_copy_lock);
        return jid;
    }
}

int32_t cp_copy_poll_progress(
    CpCopyProgress *out_prog,
    uint8_t *out_file, size_t file_cap,
    uint8_t *out_label, size_t label_cap
) {
    @autoreleasepool {
        copy_drain_pipe();
        memset(out_prog, 0, sizeof(*out_prog));
        NSString *curFile = @"";
        NSString *curLabel = @"";

        pthread_mutex_lock(&g_copy_lock);
        CpCopyJob *active = g_active_job;
        if (active != nil) {
            out_prog->active_job_id = active.jobId;
            out_prog->bytes_done = active.bytesDone;
            out_prog->bytes_total = active.bytesTotal;
            out_prog->active = 1u;
            out_prog->panel_visible = active.panelVisible ? 1u : 0u;
            out_prog->kind = active.kind;
            curFile = active.currentFile ?: @"";
            curLabel = active.label ?: @"";
        }
        out_prog->queued_count = (uint32_t)(g_pending_jobs != nil ? g_pending_jobs.count : 0);
        out_prog->completed_ready = (uint32_t)(g_completed_tsvs != nil ? g_completed_tsvs.count : 0);
        pthread_mutex_unlock(&g_copy_lock);

        int32_t fn = copy_write_utf8(curFile, out_file, file_cap);
        int32_t ln = copy_write_utf8(curLabel, out_label, label_cap);
        out_prog->file_len = fn > 0 ? (uint32_t)fn : 0u;
        out_prog->label_len = ln > 0 ? (uint32_t)ln : 0u;
        return (out_prog->active != 0u || out_prog->completed_ready != 0u) ? 1 : 0;
    }
}

int32_t cp_copy_pop_completed(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        if (out_buf == NULL && out_cap > 0) return -1;
        pthread_mutex_lock(&g_copy_lock);
        if (g_completed_tsvs == nil || g_completed_tsvs.count == 0) {
            pthread_mutex_unlock(&g_copy_lock);
            return 0;
        }
        NSString *tsv = g_completed_tsvs[0];
        NSData *utf8 = [tsv dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil) {
            [g_completed_tsvs removeObjectAtIndex:0];
            pthread_mutex_unlock(&g_copy_lock);
            return 0;
        }
        if (utf8.length > out_cap) {
            // Keep item queued and report required byte size as negative count so caller can grow buffer.
            size_t need = utf8.length;
            pthread_mutex_unlock(&g_copy_lock);
            return (need <= (size_t)INT32_MAX) ? -(int32_t)need : -1;
        }
        [g_completed_tsvs removeObjectAtIndex:0];
        pthread_mutex_unlock(&g_copy_lock);
        if (utf8.length > 0 && out_buf != NULL) {
            memcpy(out_buf, utf8.bytes, utf8.length);
        }
        return (int32_t)utf8.length;
    }
}

int32_t cp_copy_cancel_active(void) {
    @autoreleasepool {
        BOOL cancelledAny = NO;
        pthread_mutex_lock(&g_copy_lock);
        if (g_active_job != nil) {
            atomic_store(&g_active_job->_cancelled, true);
            cancelledAny = YES;
        }
        pthread_mutex_unlock(&g_copy_lock);
        if (cancelledAny) copy_signal_wake();
        return cancelledAny ? 1 : 0;
    }
}

int32_t cp_copy_cancel_all(void) {
    @autoreleasepool {
        int32_t count = 0;
        pthread_mutex_lock(&g_copy_lock);
        if (g_active_job != nil) {
            atomic_store(&g_active_job->_cancelled, true);
            count += 1;
        }
        if (g_pending_jobs != nil) {
            for (CpCopyJob *j in g_pending_jobs) {
                atomic_store(&j->_cancelled, true);
                count += 1;
            }
            [g_pending_jobs removeAllObjects];
        }
        pthread_mutex_unlock(&g_copy_lock);
        if (count > 0) copy_signal_wake();
        return count;
    }
}

int32_t cp_copy_wait_idle(int32_t timeout_ms) {
    pthread_mutex_lock(&g_copy_lock);
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    int64_t add_ns = (int64_t)(timeout_ms > 0 ? timeout_ms : 1) * 1000000LL;
    int64_t nsec = ts.tv_nsec + add_ns;
    ts.tv_sec += nsec / 1000000000LL;
    ts.tv_nsec = nsec % 1000000000LL;

    int rc = 0;
    while ((g_active_job != nil || (g_pending_jobs != nil && g_pending_jobs.count > 0)) && rc == 0) {
        rc = pthread_cond_timedwait(&g_copy_idle_cv, &g_copy_lock, &ts);
    }
    BOOL idle = (g_active_job == nil && (g_pending_jobs == nil || g_pending_jobs.count == 0));
    pthread_mutex_unlock(&g_copy_lock);
    return idle ? 1 : 0;
}

// Test-only pacing hook (0 ms in normal operation) so unit tests can deterministically
// exercise mid-copy cancel and the 0.3s progress panel threshold without allocating gigabytes.
int32_t cp_copy_set_test_delay_ms(int32_t ms) {
    pthread_mutex_lock(&g_copy_lock);
    g_test_delay_ms = ms > 0 ? (uint64_t)ms : 0uLL;
    pthread_mutex_unlock(&g_copy_lock);
    return 1;
}
