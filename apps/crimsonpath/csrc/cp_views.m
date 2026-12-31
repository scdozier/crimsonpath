#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <limits.h>
#import <malloc/malloc.h>
#import <pthread.h>
#import <pwd.h>
#import <stdatomic.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

#ifndef SF_DATALESS
#define SF_DATALESS 0x40000000u
#endif

// Content kind constants (must match FolderContentKind in folder_views.blood)
enum {
    VIEWS_KIND_EMPTY     = 0u,
    VIEWS_KIND_IMAGES    = 1u,
    VIEWS_KIND_DOCUMENTS = 2u,
    VIEWS_KIND_CODE      = 3u,
    VIEWS_KIND_VIDEO     = 4u,
    VIEWS_KIND_AUDIO     = 5u,
    VIEWS_KIND_ARCHIVES  = 6u,
    VIEWS_KIND_APPS      = 7u,
    VIEWS_KIND_MIXED     = 8u,
};

#define VIEWS_CACHE_MAX_ENTRIES   512u
#define VIEWS_CACHE_TRIM_TARGET   64u
#define VIEWS_PENDING_MAX         128u
#define VIEWS_RESULT_RING_CAP     256u
#define VIEWS_MAX_DEPTH           32u
#define VIEWS_MAX_ENTRIES_PER_DIR 40000u

@interface CpViewsCacheEntry : NSObject
@property (nonatomic, assign) uint64_t bytes;
@property (nonatomic, assign) uint64_t items;
@property (nonatomic, assign) uint32_t kind;
@property (nonatomic, assign) uint32_t valid;
@property (nonatomic, assign) int32_t  showHidden;
@property (nonatomic, assign) uint64_t lruSeq;
@end

@implementation CpViewsCacheEntry
@end

@interface CpViewsJob : NSObject
@property (nonatomic, assign) uint64_t gen;
@property (nonatomic, copy)   NSString *path;
@property (nonatomic, copy)   NSString *homeDir;
@property (nonatomic, assign) int32_t  showHidden;
@end

@implementation CpViewsJob
@end

@interface CpViewsStackDir : NSObject
@property (nonatomic, copy)   NSString *path;
@property (nonatomic, assign) uint32_t depth;
@property (nonatomic, assign) BOOL     inHidden;
@property (nonatomic, assign) BOOL     inPackage;
@end

@implementation CpViewsStackDir
@end

typedef struct {
    uint64_t gen;
    uint64_t bytes;
    uint64_t items;
    uint32_t kind;
    uint32_t valid;
    char     path[PATH_MAX];
} ViewsResultSlot;

static pthread_mutex_t g_views_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint64_t g_views_active_gen = 0u;
static int g_views_pipe[2] = { -1, -1 };
static dispatch_queue_t g_views_queue = nil;
static NSMutableDictionary<NSString *, CpViewsCacheEntry *> *g_views_cache = nil;
static NSMutableArray<CpViewsJob *> *g_views_pending = nil;
static NSMutableSet<NSString *> *g_views_pending_keys = nil;
static BOOL g_views_worker_scheduled = NO;
static uint64_t g_views_lru_clock = 0u;

static ViewsResultSlot g_views_results[VIEWS_RESULT_RING_CAP];
static uint32_t g_views_res_head = 0u;
static uint32_t g_views_res_tail = 0u;

static void views_signal_wake(void) {
    if (g_views_pipe[1] >= 0) {
        uint8_t b = 1u;
        ssize_t _r = write(g_views_pipe[1], &b, 1u);
        (void)_r;
    }
}

static NSString *views_nsstr(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0u) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s != nil ? s : @"";
}

static NSString *views_strip_trailing_slash(NSString *p) {
    if (p == nil) return @"";
    NSUInteger len = [p length];
    while (len > 1u && [p characterAtIndex:len - 1u] == '/') {
        len -= 1u;
    }
    return len == [p length] ? p : [p substringToIndex:len];
}

static NSString *views_real_home_dir(void) {
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        struct passwd *pw = getpwuid(getuid());
        if (pw != NULL && pw->pw_dir != NULL && pw->pw_dir[0] != '\0') {
            cached = views_strip_trailing_slash([NSString stringWithUTF8String:pw->pw_dir]);
        } else {
            cached = views_strip_trailing_slash(NSHomeDirectory());
        }
    });
    return cached != nil ? cached : @"";
}

static BOOL views_has_suffix_ci(const char *name, size_t name_len, const char *suffix, size_t suf_len) {
    if (name_len < suf_len) return NO;
    return strncasecmp(name + (name_len - suf_len), suffix, suf_len) == 0;
}

static BOOL views_is_tcc_package_name(const char *name) {
    if (name == NULL || name[0] == '\0') return NO;
    if (strcmp(name, ".Trash") == 0) return YES;
    size_t len = strlen(name);
    if (views_has_suffix_ci(name, len, ".photoslibrary", 14u)) return YES;
    if (views_has_suffix_ci(name, len, ".photolibrary", 13u)) return YES;
    if (views_has_suffix_ci(name, len, ".aplibrary", 10u)) return YES;
    if (views_has_suffix_ci(name, len, ".musiclibrary", 13u)) return YES;
    if (views_has_suffix_ci(name, len, ".tvlibrary", 10u)) return YES;
    return NO;
}

static BOOL views_is_heavy_build_dir_name(const char *name) {
    if (name == NULL || name[0] == '\0') return NO;
    return strcmp(name, "node_modules") == 0
        || strcmp(name, ".git") == 0
        || strcmp(name, "target") == 0
        || strcmp(name, ".build") == 0
        || strcmp(name, "Pods") == 0
        || strcmp(name, ".venv") == 0
        || strcmp(name, "venv") == 0
        || strcmp(name, "__pycache__") == 0
        || strcmp(name, "DerivedData") == 0
        || strcmp(name, ".next") == 0
        || strcmp(name, ".cache") == 0;
}

static BOOL views_path_matches_home_tcc(NSString *cleanPath, NSString *homeClean) {
    if ([homeClean length] == 0u) return NO;
    NSString *prefix = [homeClean stringByAppendingString:@"/"];
    if (![cleanPath hasPrefix:prefix]) return NO;
    NSString *rel = [cleanPath substringFromIndex:[prefix length]];

    // Direct TCC-protected folders under ~: browsing ~ must NEVER open these
    // because macOS would pop privacy prompts that listing ~ did not trigger.
    if ([rel isEqualToString:@"Desktop"]
        || [rel isEqualToString:@"Documents"]
        || [rel isEqualToString:@"Downloads"]
        || [rel isEqualToString:@"Library"]
        || [rel isEqualToString:@"Movies"]
        || [rel isEqualToString:@"Music"]
        || [rel isEqualToString:@"Pictures"]
        || [rel isEqualToString:@".Trash"]
        || [rel isEqualToString:@"Public/Drop Box"]) {
        return YES;
    }

    // Anything under ~/Library (Mail, Messages, Safari, Calendars, Contacts, Containers, etc.)
    // is skipped, except CloudDocs subpaths when the user explicitly browsed inside iCloud Drive
    // (where SF_DATALESS is still strictly enforced).
    if ([rel hasPrefix:@"Library/"]) {
        if ([rel hasPrefix:@"Library/Mobile Documents/com~apple~CloudDocs/"]) {
            return NO;
        }
        return YES;
    }
    return NO;
}

static BOOL views_is_tcc_or_system_guarded_path(NSString *rawPath, NSString *passedHome) {
    NSString *p = views_strip_trailing_slash(rawPath);
    if ([p length] == 0u || [p isEqualToString:@"/"]) return YES;

    // Root-level system / virtual / mount directories
    if ([p isEqualToString:@"/System"] || [p hasPrefix:@"/System/"]
        || [p isEqualToString:@"/dev"] || [p hasPrefix:@"/dev/"]
        || [p isEqualToString:@"/Volumes"]
        || [p isEqualToString:@"/cores"] || [p hasPrefix:@"/cores/"]
        || [p isEqualToString:@"/net"] || [p hasPrefix:@"/net/"]
        || [p isEqualToString:@"/private"]
        || [p isEqualToString:@"/Library"]
        || [p isEqualToString:@"/usr"]
        || [p isEqualToString:@"/var"]
        || [p isEqualToString:@"/etc"]) {
        return YES;
    }

    const char *base = strrchr([p fileSystemRepresentation], '/');
    const char *bname = base != NULL ? base + 1 : [p fileSystemRepresentation];
    if (views_is_tcc_package_name(bname)) {
        return YES;
    }

    NSString *realHome = views_real_home_dir();
    if (views_path_matches_home_tcc(p, realHome)) {
        return YES;
    }
    NSString *normPassed = views_strip_trailing_slash(passedHome);
    if ([normPassed length] > 0u && ![normPassed isEqualToString:realHome]) {
        if (views_path_matches_home_tcc(p, normPassed)) {
            return YES;
        }
    }
    return NO;
}

static uint32_t views_classify_ext(const char *name) {
    if (name == NULL || name[0] == '\0') return 0u;
    const char *dot = strrchr(name, '.');
    if (dot == NULL || dot == name || dot[1] == '\0') {
        // Extensionless well-known code files
        if (strcasecmp(name, "Makefile") == 0
            || strcasecmp(name, "Dockerfile") == 0
            || strcasecmp(name, "CMakeLists.txt") == 0
            || strcasecmp(name, "Justfile") == 0
            || strcasecmp(name, "Gemfile") == 0
            || strcasecmp(name, "Rakefile") == 0) {
            return VIEWS_KIND_CODE;
        }
        return 0u;
    }
    const char *e = dot + 1;
    char ext[16];
    size_t n = 0u;
    while (e[n] != '\0' && n < 15u) {
        char c = e[n];
        if (c >= 'A' && c <= 'Z') c = (char)(c + ('a' - 'A'));
        ext[n++] = c;
    }
    ext[n] = '\0';
    if (e[n] != '\0') return 0u;

    // Images
    if (strcmp(ext, "png") == 0 || strcmp(ext, "jpg") == 0 || strcmp(ext, "jpeg") == 0
        || strcmp(ext, "gif") == 0 || strcmp(ext, "webp") == 0 || strcmp(ext, "heic") == 0
        || strcmp(ext, "heif") == 0 || strcmp(ext, "tiff") == 0 || strcmp(ext, "tif") == 0
        || strcmp(ext, "bmp") == 0 || strcmp(ext, "svg") == 0 || strcmp(ext, "ico") == 0
        || strcmp(ext, "raw") == 0 || strcmp(ext, "cr2") == 0 || strcmp(ext, "cr3") == 0
        || strcmp(ext, "nef") == 0 || strcmp(ext, "arw") == 0 || strcmp(ext, "dng") == 0
        || strcmp(ext, "psd") == 0 || strcmp(ext, "avif") == 0 || strcmp(ext, "jxl") == 0) {
        return VIEWS_KIND_IMAGES;
    }

    // Documents
    if (strcmp(ext, "pdf") == 0 || strcmp(ext, "doc") == 0 || strcmp(ext, "docx") == 0
        || strcmp(ext, "pages") == 0 || strcmp(ext, "rtf") == 0 || strcmp(ext, "rtfd") == 0
        || strcmp(ext, "txt") == 0 || strcmp(ext, "md") == 0 || strcmp(ext, "markdown") == 0
        || strcmp(ext, "odt") == 0 || strcmp(ext, "xls") == 0 || strcmp(ext, "xlsx") == 0
        || strcmp(ext, "numbers") == 0 || strcmp(ext, "csv") == 0 || strcmp(ext, "tsv") == 0
        || strcmp(ext, "ppt") == 0 || strcmp(ext, "pptx") == 0 || strcmp(ext, "key") == 0
        || strcmp(ext, "keynote") == 0 || strcmp(ext, "epub") == 0 || strcmp(ext, "tex") == 0) {
        return VIEWS_KIND_DOCUMENTS;
    }

    // Code
    if (strcmp(ext, "blood") == 0 || strcmp(ext, "rs") == 0 || strcmp(ext, "c") == 0
        || strcmp(ext, "h") == 0 || strcmp(ext, "cc") == 0 || strcmp(ext, "cpp") == 0
        || strcmp(ext, "cxx") == 0 || strcmp(ext, "hpp") == 0 || strcmp(ext, "m") == 0
        || strcmp(ext, "mm") == 0 || strcmp(ext, "swift") == 0 || strcmp(ext, "py") == 0
        || strcmp(ext, "js") == 0 || strcmp(ext, "jsx") == 0 || strcmp(ext, "ts") == 0
        || strcmp(ext, "tsx") == 0 || strcmp(ext, "go") == 0 || strcmp(ext, "java") == 0
        || strcmp(ext, "kt") == 0 || strcmp(ext, "rb") == 0 || strcmp(ext, "php") == 0
        || strcmp(ext, "sh") == 0 || strcmp(ext, "zsh") == 0 || strcmp(ext, "bash") == 0
        || strcmp(ext, "fish") == 0 || strcmp(ext, "sql") == 0 || strcmp(ext, "json") == 0
        || strcmp(ext, "yaml") == 0 || strcmp(ext, "yml") == 0 || strcmp(ext, "toml") == 0
        || strcmp(ext, "xml") == 0 || strcmp(ext, "html") == 0 || strcmp(ext, "htm") == 0
        || strcmp(ext, "css") == 0 || strcmp(ext, "scss") == 0 || strcmp(ext, "sass") == 0
        || strcmp(ext, "less") == 0 || strcmp(ext, "lua") == 0 || strcmp(ext, "zig") == 0
        || strcmp(ext, "hs") == 0 || strcmp(ext, "ml") == 0 || strcmp(ext, "ex") == 0
        || strcmp(ext, "exs") == 0 || strcmp(ext, "clj") == 0 || strcmp(ext, "r") == 0
        || strcmp(ext, "dart") == 0 || strcmp(ext, "vue") == 0 || strcmp(ext, "svelte") == 0
        || strcmp(ext, "proto") == 0 || strcmp(ext, "graphql") == 0 || strcmp(ext, "tf") == 0
        || strcmp(ext, "nix") == 0 || strcmp(ext, "gradle") == 0 || strcmp(ext, "cmake") == 0) {
        return VIEWS_KIND_CODE;
    }

    // Video
    if (strcmp(ext, "mp4") == 0 || strcmp(ext, "mov") == 0 || strcmp(ext, "mkv") == 0
        || strcmp(ext, "avi") == 0 || strcmp(ext, "webm") == 0 || strcmp(ext, "m4v") == 0
        || strcmp(ext, "wmv") == 0 || strcmp(ext, "flv") == 0 || strcmp(ext, "mpg") == 0
        || strcmp(ext, "mpeg") == 0 || strcmp(ext, "ts") == 0 || strcmp(ext, "m2ts") == 0
        || strcmp(ext, "3gp") == 0 || strcmp(ext, "ogv") == 0) {
        return VIEWS_KIND_VIDEO;
    }

    // Audio
    if (strcmp(ext, "mp3") == 0 || strcmp(ext, "wav") == 0 || strcmp(ext, "flac") == 0
        || strcmp(ext, "aac") == 0 || strcmp(ext, "m4a") == 0 || strcmp(ext, "ogg") == 0
        || strcmp(ext, "opus") == 0 || strcmp(ext, "wma") == 0 || strcmp(ext, "aiff") == 0
        || strcmp(ext, "aif") == 0 || strcmp(ext, "alac") == 0 || strcmp(ext, "mid") == 0
        || strcmp(ext, "midi") == 0) {
        return VIEWS_KIND_AUDIO;
    }

    // Archives
    if (strcmp(ext, "zip") == 0 || strcmp(ext, "tar") == 0 || strcmp(ext, "gz") == 0
        || strcmp(ext, "tgz") == 0 || strcmp(ext, "bz2") == 0 || strcmp(ext, "xz") == 0
        || strcmp(ext, "7z") == 0 || strcmp(ext, "rar") == 0 || strcmp(ext, "dmg") == 0
        || strcmp(ext, "pkg") == 0 || strcmp(ext, "iso") == 0 || strcmp(ext, "zst") == 0
        || strcmp(ext, "lz4") == 0 || strcmp(ext, "cab") == 0 || strcmp(ext, "xar") == 0) {
        return VIEWS_KIND_ARCHIVES;
    }

    // Apps
    if (strcmp(ext, "app") == 0) {
        return VIEWS_KIND_APPS;
    }

    return 0u;
}

static uint32_t views_pick_dominant_kind(const uint64_t buckets[8], uint64_t other_files, uint64_t direct_items) {
    uint64_t total = other_files;
    uint32_t best_kind = VIEWS_KIND_EMPTY;
    uint64_t best_count = 0u;
    uint64_t second_count = 0u;

    for (uint32_t k = 1u; k <= 7u; k++) {
        uint64_t c = buckets[k];
        total += c;
        if (c > best_count) {
            second_count = best_count;
            best_count = c;
            best_kind = k;
        } else if (c > second_count) {
            second_count = c;
        }
    }

    if (direct_items == 0u && total == 0u) {
        return VIEWS_KIND_EMPTY;
    }
    if (total == 0u) {
        return VIEWS_KIND_EMPTY;
    }
    if (best_count > 0u && (best_count * 2u >= total) && best_count > second_count) {
        return best_kind;
    }
    return VIEWS_KIND_MIXED;
}

// Returns: 1 = computed (valid=1), 0 = skipped/inapplicable (valid=0), -1 = cancelled mid-flight
static int views_compute_folder_stats(
    NSString *rootPath,
    NSString *homeDir,
    int32_t   showHidden,
    uint64_t  jobGen,
    uint64_t *outBytes,
    uint64_t *outItems,
    uint32_t *outKind
) {
    *outBytes = 0u;
    *outItems = 0u;
    *outKind  = VIEWS_KIND_EMPTY;

    if (atomic_load(&g_views_active_gen) != jobGen) return -1;
    if (views_is_tcc_or_system_guarded_path(rootPath, homeDir)) return 0;

    const char *rootC = [rootPath fileSystemRepresentation];
    if (rootC == NULL || rootC[0] == '\0') return 0;

    struct stat rootSt;
    if (lstat(rootC, &rootSt) != 0) return 0;
    // Never follow symlinks (including a symlinked root folder)
    if (!S_ISDIR(rootSt.st_mode)) return 0;
    // Never materialize a cloud-only (dataless) folder
    if ((rootSt.st_flags & SF_DATALESS) != 0u) return 0;

    dev_t rootDev = rootSt.st_dev;
    uint64_t totalBytes = 0u;
    uint64_t directItems = 0u;
    uint64_t buckets[8] = { 0u, 0u, 0u, 0u, 0u, 0u, 0u, 0u };
    uint64_t otherFiles = 0u;
    uint64_t visited = 0u;

    NSString *realHome = views_real_home_dir();
    NSString *normPassed = views_strip_trailing_slash(homeDir);

    NSMutableArray<CpViewsStackDir *> *stack = [NSMutableArray arrayWithCapacity:16u];
    CpViewsStackDir *rootNode = [[CpViewsStackDir alloc] init];
    rootNode.path = rootPath;
    rootNode.depth = 0u;
    rootNode.inHidden = NO;
    rootNode.inPackage = NO;
    [stack addObject:rootNode];

    while ([stack count] > 0u) {
        if (atomic_load(&g_views_active_gen) != jobGen) {
            return -1;
        }

        BOOL cancelled = NO;
        @autoreleasepool {
            CpViewsStackDir *cur = [stack lastObject];
            [stack removeLastObject];

            const char *curC = [cur.path fileSystemRepresentation];
            if (curC == NULL) {
                goto next_dir;
            }

            int fd = open(curC, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            if (fd < 0) {
                goto next_dir;
            }

            struct stat curSt;
            if (fstat(fd, &curSt) != 0 || curSt.st_dev != rootDev || (curSt.st_flags & SF_DATALESS) != 0u) {
                close(fd);
                goto next_dir;
            }

            DIR *dp = fdopendir(fd);
            if (dp == NULL) {
                close(fd);
                goto next_dir;
            }

            BOOL checkChildTcc = [cur.path isEqualToString:@"/"]
                || [cur.path isEqualToString:realHome]
                || ([normPassed length] > 0u && [cur.path isEqualToString:normPassed])
                || [cur.path hasSuffix:@"/Public"]
                || [cur.path hasSuffix:@"/Library"];

            uint32_t tick = 0u;
            struct dirent *de = NULL;
            while ((de = readdir(dp)) != NULL) {
                if ((++tick & 63u) == 0u) {
                    if (atomic_load(&g_views_active_gen) != jobGen) {
                        cancelled = YES;
                        break;
                    }
                }
                if (++visited > VIEWS_MAX_ENTRIES_PER_DIR) {
                    break;
                }

                const char *name = de->d_name;
                if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) {
                    continue;
                }
                size_t nameLen = strlen(name);
                BOOL isHidden = (name[0] == '.');
                // Skip .icloud placeholder stubs completely (never open/materialize)
                if (isHidden && views_has_suffix_ci(name, nameLen, ".icloud", 7u)) {
                    continue;
                }
                if (strcmp(name, ".DS_Store") == 0) {
                    continue;
                }

                struct stat st;
                if (fstatat(dirfd(dp), name, &st, AT_SYMLINK_NOFOLLOW) != 0) {
                    continue;
                }

                BOOL visibleHere = (showHidden != 0) || !isHidden;

                if (S_ISLNK(st.st_mode)) {
                    // Never follow symlinks; count visible direct symlinks as items only.
                    if (cur.depth == 0u && visibleHere) {
                        directItems += 1u;
                    }
                    continue;
                }

                if (S_ISDIR(st.st_mode)) {
                    if (cur.depth == 0u && visibleHere) {
                        directItems += 1u;
                    }
                    // Never wander into other volumes
                    if (st.st_dev != rootDev) {
                        continue;
                    }
                    // Never materialize cloud-only directories
                    if ((st.st_flags & SF_DATALESS) != 0u) {
                        continue;
                    }
                    // Never descend into TCC-guarded library bundles or .Trash
                    if (views_is_tcc_package_name(name)) {
                        continue;
                    }
                    // Prune massive dev/build trees when walking subdirectories
                    if (views_is_heavy_build_dir_name(name)) {
                        continue;
                    }

                    BOOL childHidden = cur.inHidden || isHidden;
                    BOOL childPkg = cur.inPackage;
                    if (!childHidden && !childPkg) {
                        if (views_has_suffix_ci(name, nameLen, ".app", 4u)) {
                            buckets[VIEWS_KIND_APPS] += 1u;
                            childPkg = YES;
                        } else if (views_has_suffix_ci(name, nameLen, ".rtfd", 5u)
                                   || views_has_suffix_ci(name, nameLen, ".pages", 6u)
                                   || views_has_suffix_ci(name, nameLen, ".numbers", 8u)
                                   || views_has_suffix_ci(name, nameLen, ".key", 4u)
                                   || views_has_suffix_ci(name, nameLen, ".keynote", 8u)) {
                            buckets[VIEWS_KIND_DOCUMENTS] += 1u;
                            childPkg = YES;
                        } else if (views_has_suffix_ci(name, nameLen, ".xcodeproj", 10u)
                                   || views_has_suffix_ci(name, nameLen, ".xcworkspace", 12u)
                                   || views_has_suffix_ci(name, nameLen, ".playground", 11u)) {
                            buckets[VIEWS_KIND_CODE] += 1u;
                            childPkg = YES;
                        }
                    }

                    if (cur.depth < VIEWS_MAX_DEPTH && visited < VIEWS_MAX_ENTRIES_PER_DIR) {
                        NSString *childName = [[NSString alloc] initWithBytes:name length:nameLen encoding:NSUTF8StringEncoding];
                        if (childName != nil) {
                            NSString *childPath = [cur.path stringByAppendingPathComponent:childName];
                            if (!checkChildTcc || !views_is_tcc_or_system_guarded_path(childPath, homeDir)) {
                                CpViewsStackDir *next = [[CpViewsStackDir alloc] init];
                                next.path = childPath;
                                next.depth = cur.depth + 1u;
                                next.inHidden = childHidden;
                                next.inPackage = childPkg;
                                [stack addObject:next];
                            }
                        }
                    }
                } else if (S_ISREG(st.st_mode)) {
                    if (cur.depth == 0u && visibleHere) {
                        directItems += 1u;
                    }
                    // st_size from fstatat never opens or downloads dataless cloud files
                    if (st.st_size > 0) {
                        totalBytes += (uint64_t)st.st_size;
                    }
                    if (!cur.inHidden && !cur.inPackage && !isHidden) {
                        uint32_t k = views_classify_ext(name);
                        if (k >= 1u && k <= 7u) {
                            buckets[k] += 1u;
                        } else {
                            otherFiles += 1u;
                        }
                    }
                }
            }

            closedir(dp);
        next_dir:
            (void)0;
        }
        if (cancelled) {
            return -1;
        }
        if (visited > VIEWS_MAX_ENTRIES_PER_DIR) {
            break;
        }
    }

    if (atomic_load(&g_views_active_gen) != jobGen) {
        return -1;
    }

    *outBytes = totalBytes;
    *outItems = directItems;
    *outKind  = views_pick_dominant_kind(buckets, otherFiles, directItems);
    return 1;
}

static void views_cache_evict_if_needed_locked(NSUInteger targetMax) {
    if (g_views_cache == nil || [g_views_cache count] <= targetMax) return;
    if (targetMax == 0u) {
        [g_views_cache removeAllObjects];
        return;
    }
    NSArray<NSString *> *keys = [g_views_cache keysSortedByValueUsingComparator:^NSComparisonResult(CpViewsCacheEntry *a, CpViewsCacheEntry *b) {
        if (a.lruSeq < b.lruSeq) return NSOrderedAscending;
        if (a.lruSeq > b.lruSeq) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    NSUInteger toRemove = [keys count] - targetMax;
    for (NSUInteger i = 0u; i < toRemove; i++) {
        [g_views_cache removeObjectForKey:keys[i]];
    }
}

static void views_push_result_locked(uint64_t gen, NSString *path, uint64_t bytes, uint64_t items, uint32_t kind, uint32_t valid) {
    uint32_t nextTail = (g_views_res_tail + 1u) % VIEWS_RESULT_RING_CAP;
    if (nextTail == g_views_res_head) {
        // Drop oldest if ring is full
        g_views_res_head = (g_views_res_head + 1u) % VIEWS_RESULT_RING_CAP;
    }
    ViewsResultSlot *slot = &g_views_results[g_views_res_tail];
    slot->gen = gen;
    slot->bytes = bytes;
    slot->items = items;
    slot->kind = kind;
    slot->valid = valid;
    const char *cpath = [path UTF8String];
    if (cpath != NULL) {
        strlcpy(slot->path, cpath, sizeof(slot->path));
    } else {
        slot->path[0] = '\0';
    }
    g_views_res_tail = nextTail;
}

static void views_worker_drain(void) {
    BOOL didWork = NO;
    for (;;) {
        @autoreleasepool {
            CpViewsJob *job = nil;
            pthread_mutex_lock(&g_views_lock);
            while ([g_views_pending count] > 0u) {
                CpViewsJob *cand = [g_views_pending objectAtIndex:0u];
                [g_views_pending removeObjectAtIndex:0u];
                [g_views_pending_keys removeObject:cand.path];
                if (cand.gen == atomic_load(&g_views_active_gen)) {
                    job = cand;
                    break;
                }
            }
            if (job == nil) {
                g_views_worker_scheduled = NO;
                pthread_mutex_unlock(&g_views_lock);
                if (didWork) {
                    malloc_zone_pressure_relief(NULL, 0);
                }
                return;
            }
            // Check cache again before hitting disk
            CpViewsCacheEntry *cached = g_views_cache[job.path];
            if (cached != nil && cached.showHidden == job.showHidden) {
                cached.lruSeq = ++g_views_lru_clock;
                views_push_result_locked(job.gen, job.path, cached.bytes, cached.items, cached.kind, cached.valid);
                pthread_mutex_unlock(&g_views_lock);
                views_signal_wake();
                continue;
            }
            pthread_mutex_unlock(&g_views_lock);

            didWork = YES;
            uint64_t bytes = 0u;
            uint64_t items = 0u;
            uint32_t kind = VIEWS_KIND_EMPTY;
            int rc = views_compute_folder_stats(job.path, job.homeDir, job.showHidden, job.gen, &bytes, &items, &kind);
            if (rc < 0) {
                // Cancelled: drop without caching or emitting
                continue;
            }
            uint32_t valid = (rc > 0) ? 1u : 0u;
            pthread_mutex_lock(&g_views_lock);
            if (job.gen == atomic_load(&g_views_active_gen)) {
                if (g_views_cache == nil) {
                    g_views_cache = [NSMutableDictionary dictionaryWithCapacity:64u];
                }
                if ([g_views_cache count] >= VIEWS_CACHE_MAX_ENTRIES) {
                    views_cache_evict_if_needed_locked(VIEWS_CACHE_MAX_ENTRIES - 64u);
                }
                CpViewsCacheEntry *ce = [[CpViewsCacheEntry alloc] init];
                ce.bytes = bytes;
                ce.items = items;
                ce.kind = kind;
                ce.valid = valid;
                ce.showHidden = job.showHidden;
                ce.lruSeq = ++g_views_lru_clock;
                g_views_cache[job.path] = ce;
                views_push_result_locked(job.gen, job.path, bytes, items, kind, valid);
                pthread_mutex_unlock(&g_views_lock);
                views_signal_wake();
            } else {
                pthread_mutex_unlock(&g_views_lock);
            }
        }
    }
}

int32_t cp_views_init(void) {
    pthread_mutex_lock(&g_views_lock);
    if (g_views_pipe[0] < 0) {
        if (pipe(g_views_pipe) == 0) {
            for (int i = 0; i < 2; i++) {
                int fl = fcntl(g_views_pipe[i], F_GETFL, 0);
                if (fl >= 0) fcntl(g_views_pipe[i], F_SETFL, fl | O_NONBLOCK);
                int fdfl = fcntl(g_views_pipe[i], F_GETFD, 0);
                if (fdfl >= 0) fcntl(g_views_pipe[i], F_SETFD, fdfl | FD_CLOEXEC);
            }
        } else {
            g_views_pipe[0] = -1;
            g_views_pipe[1] = -1;
        }
    }
    if (g_views_queue == nil) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        g_views_queue = dispatch_queue_create("com.scdozier.crimsonpath.folder_views", attr);
    }
    if (g_views_cache == nil) {
        g_views_cache = [NSMutableDictionary dictionaryWithCapacity:64u];
    }
    if (g_views_pending == nil) {
        g_views_pending = [NSMutableArray arrayWithCapacity:32u];
    }
    if (g_views_pending_keys == nil) {
        g_views_pending_keys = [NSMutableSet setWithCapacity:32u];
    }
    int32_t fd = (int32_t)g_views_pipe[0];
    pthread_mutex_unlock(&g_views_lock);
    return fd;
}

int32_t cp_views_poll_wake(void) {
    int fd = g_views_pipe[0];
    if (fd < 0) return 0;
    uint8_t buf[64];
    int32_t woke = 0;
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n > 0) {
            woke = 1;
        } else {
            break;
        }
    }
    return woke;
}

int32_t cp_views_set_gen(uint64_t gen) {
    atomic_store(&g_views_active_gen, gen);
    pthread_mutex_lock(&g_views_lock);
    if (g_views_pending != nil) {
        [g_views_pending removeAllObjects];
    }
    if (g_views_pending_keys != nil) {
        [g_views_pending_keys removeAllObjects];
    }
    // Drop queued results from stale generations
    g_views_res_head = 0u;
    g_views_res_tail = 0u;
    pthread_mutex_unlock(&g_views_lock);
    return 1;
}

int32_t cp_views_queue_batch(
    uint64_t       gen,
    const uint8_t *paths_bytes,
    size_t         paths_len,
    const uint8_t *home_bytes,
    size_t         home_len,
    int32_t        show_hidden
) {
    @autoreleasepool {
        if (paths_bytes == NULL || paths_len == 0u) return 0;
        if (g_views_queue == nil) {
            cp_views_init();
        }
        NSString *joined = views_nsstr(paths_bytes, paths_len);
        NSString *home = views_nsstr(home_bytes, home_len);
        NSArray<NSString *> *parts = [joined componentsSeparatedByString:@"\n"];

        BOOL woke = NO;
        BOOL needSchedule = NO;
        int32_t queued = 0;

        pthread_mutex_lock(&g_views_lock);
        if (atomic_load(&g_views_active_gen) != gen) {
            atomic_store(&g_views_active_gen, gen);
            [g_views_pending removeAllObjects];
            [g_views_pending_keys removeAllObjects];
            g_views_res_head = 0u;
            g_views_res_tail = 0u;
        }

        for (NSString *raw in parts) {
            if ([raw length] == 0u) continue;
            CpViewsCacheEntry *cached = g_views_cache[raw];
            if (cached != nil && cached.showHidden == show_hidden) {
                cached.lruSeq = ++g_views_lru_clock;
                views_push_result_locked(gen, raw, cached.bytes, cached.items, cached.kind, cached.valid);
                woke = YES;
                queued += 1;
                continue;
            }
            if ([g_views_pending count] >= VIEWS_PENDING_MAX) break;
            if ([g_views_pending_keys containsObject:raw]) continue;

            CpViewsJob *job = [[CpViewsJob alloc] init];
            job.gen = gen;
            job.path = raw;
            job.homeDir = home;
            job.showHidden = show_hidden;
            [g_views_pending addObject:job];
            [g_views_pending_keys addObject:raw];
            queued += 1;
        }

        if ([g_views_pending count] > 0u && !g_views_worker_scheduled) {
            g_views_worker_scheduled = YES;
            needSchedule = YES;
        }
        pthread_mutex_unlock(&g_views_lock);

        if (woke) {
            views_signal_wake();
        }
        if (needSchedule && g_views_queue != nil) {
            dispatch_async(g_views_queue, ^{
                views_worker_drain();
            });
        }
        return queued;
    }
}

int32_t cp_views_poll_result(
    uint64_t *out_gen,
    uint64_t *out_bytes,
    uint64_t *out_items,
    uint32_t *out_kind,
    uint32_t *out_valid,
    uint8_t  *out_path,
    size_t    out_path_cap
) {
    pthread_mutex_lock(&g_views_lock);
    if (g_views_res_head == g_views_res_tail) {
        pthread_mutex_unlock(&g_views_lock);
        return 0;
    }
    ViewsResultSlot slot = g_views_results[g_views_res_head];
    g_views_res_head = (g_views_res_head + 1u) % VIEWS_RESULT_RING_CAP;
    pthread_mutex_unlock(&g_views_lock);

    if (out_gen != NULL) *out_gen = slot.gen;
    if (out_bytes != NULL) *out_bytes = slot.bytes;
    if (out_items != NULL) *out_items = slot.items;
    if (out_kind != NULL) *out_kind = slot.kind;
    if (out_valid != NULL) *out_valid = slot.valid;

    size_t plen = strlen(slot.path);
    if (out_path == NULL || out_path_cap == 0u || plen > out_path_cap) {
        return -1;
    }
    memcpy(out_path, slot.path, plen);
    return (int32_t)plen;
}

int32_t cp_views_invalidate(const uint8_t *prefix_bytes, size_t prefix_len) {
    @autoreleasepool {
        pthread_mutex_lock(&g_views_lock);
        if (g_views_cache == nil) {
            pthread_mutex_unlock(&g_views_lock);
            return 0;
        }
        if (prefix_bytes == NULL || prefix_len == 0u) {
            int32_t n = (int32_t)[g_views_cache count];
            [g_views_cache removeAllObjects];
            pthread_mutex_unlock(&g_views_lock);
            return n;
        }
        NSString *prefix = views_strip_trailing_slash(views_nsstr(prefix_bytes, prefix_len));
        NSString *slash = [prefix stringByAppendingString:@"/"];
        NSMutableArray<NSString *> *drop = [NSMutableArray array];
        for (NSString *k in g_views_cache) {
            if ([k isEqualToString:prefix] || [k hasPrefix:slash]) {
                [drop addObject:k];
            }
        }
        for (NSString *k in drop) {
            [g_views_cache removeObjectForKey:k];
        }
        int32_t n = (int32_t)[drop count];
        pthread_mutex_unlock(&g_views_lock);
        return n;
    }
}

int32_t cp_views_trim_cache(int32_t aggressive) {
    @autoreleasepool {
        pthread_mutex_lock(&g_views_lock);
        if (g_views_cache == nil) {
            pthread_mutex_unlock(&g_views_lock);
            return 0;
        }
        NSUInteger before = [g_views_cache count];
        views_cache_evict_if_needed_locked(aggressive ? 0u : VIEWS_CACHE_TRIM_TARGET);
        NSUInteger after = [g_views_cache count];
        pthread_mutex_unlock(&g_views_lock);
        return (int32_t)(before - after);
    }
}

int32_t cp_views_is_tcc_guarded(
    const uint8_t *path_bytes,
    size_t         path_len,
    const uint8_t *home_bytes,
    size_t         home_len
) {
    @autoreleasepool {
        NSString *p = views_nsstr(path_bytes, path_len);
        NSString *h = views_nsstr(home_bytes, home_len);
        return views_is_tcc_or_system_guarded_path(p, h) ? 1 : 0;
    }
}
