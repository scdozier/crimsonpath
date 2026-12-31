#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#ifndef SF_DATALESS
#define SF_DATALESS 0x40000000u
#endif

// Match mode codes shared with apps/crimsonpath/search_ui.blood
enum {
    SEARCH_MODE_NAME     = 0,
    SEARCH_MODE_CONTENTS = 1,
};

// Kind filter codes shared with apps/crimsonpath/search_ui.blood
enum {
    SEARCH_KIND_ANY        = 0,
    SEARCH_KIND_FOLDER     = 1,
    SEARCH_KIND_DOCUMENT   = 2,
    SEARCH_KIND_PDF        = 3,
    SEARCH_KIND_IMAGE      = 4,
    SEARCH_KIND_VIDEO      = 5,
    SEARCH_KIND_AUDIO      = 6,
    SEARCH_KIND_SCREENSHOT = 7,
};

// Date filter codes
enum {
    SEARCH_DATE_ANY       = 0,
    SEARCH_DATE_TODAY     = 1,
    SEARCH_DATE_7_DAYS    = 2,
    SEARCH_DATE_30_DAYS   = 3,
    SEARCH_DATE_THIS_YEAR = 4,
};

// Size filter codes
enum {
    SEARCH_SIZE_ANY    = 0,
    SEARCH_SIZE_10_MB  = 1,
    SEARCH_SIZE_100_MB = 2,
    SEARCH_SIZE_1_GB   = 3,
};

// Output hit kind codes (matching SearchHitKind in Blood)
enum {
    HIT_KIND_FOLDER   = 1,
    HIT_KIND_DOCUMENT = 2,
    HIT_KIND_IMAGE    = 3,
    HIT_KIND_VIDEO    = 4,
    HIT_KIND_AUDIO    = 5,
};

// Wake bitmask
enum {
    SEARCH_WAKE_RESULTS = 1 << 0,
    SEARCH_WAKE_TAGS    = 1 << 1,
};

// Protected-folder bits shared with apps/crimsonpath/search_ui.blood
enum {
    SEARCH_PROTECTED_DESKTOP   = 1 << 0,
    SEARCH_PROTECTED_DOCUMENTS = 1 << 1,
    SEARCH_PROTECTED_DOWNLOADS = 1 << 2,
};

static const CFIndex    kSpotlightMaxFetch = 1500;
static const NSUInteger kSpotlightMaxEmit  = 500u;

static int              g_search_pipe[2] = { -1, -1 };
static BOOL             g_search_inited = NO;
static atomic_uint      g_search_wake_bits = 0u;
static _Atomic uint64_t g_search_gen = 0u;
static _Atomic uint64_t g_tag_gen_atomic = 0u;

static dispatch_queue_t g_search_queue = nil;

// Search query state — protected by g_search_queue only
static MDQueryRef       g_active_mdq = NULL;
static uint64_t         g_active_mdq_gen = 0u;
static NSString        *g_active_query_text = nil;
static NSString        *g_active_scope_dir = nil;
static NSString        *g_active_home_dir = nil;
static BOOL             g_active_is_everywhere = NO;
static BOOL             g_active_show_hidden = NO;
static int32_t          g_active_match_mode = SEARCH_MODE_NAME;
// Rows already built for the active query, keyed by path (NSNull = filtered out). Progress
// snapshots re-read the whole result set, so only new items are processed.
static NSMutableDictionary<NSString *, id> *g_active_row_cache = nil;

// Bitmask of TCC-protected home folders (SEARCH_PROTECTED_*) the last search could not read.
static atomic_int       g_protected_denied = 0;

// Tag query state — protected by g_search_queue only
static MDQueryRef       g_active_tag_mdq = NULL;
static uint64_t         g_active_tag_mdq_gen = 0u;
static NSString        *g_active_tag_name = nil;
static NSString        *g_active_tag_home = nil;
static BOOL             g_active_tag_show_hidden = NO;

// Search result snapshot — protected by g_result_lock
static pthread_mutex_t  g_result_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t         g_result_gen = 0u;
static int32_t          g_result_gathering = 0;
static int32_t          g_result_truncated = 0;
static BOOL             g_result_dirty = NO;
static NSData          *g_result_tsv = nil;

// Tag result snapshot — protected by g_tag_lock
static pthread_mutex_t  g_tag_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t         g_tag_gen = 0u;
static int32_t          g_tag_gathering = 0;
static int32_t          g_tag_truncated = 0;
static BOOL             g_tag_dirty = NO;
static NSData          *g_tag_tsv = nil;

static void search_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static void search_signal_wake(uint32_t bit) {
    atomic_fetch_or(&g_search_wake_bits, bit);
    int wfd = g_search_pipe[1];
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ign = write(wfd, &b, 1);
        (void)_ign;
    }
}

static NSString *search_nsstr(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static NSString *search_clean_tsv(NSString *s) {
    if (s == nil || s.length == 0) return @"";
    NSString *clean = [s stringByReplacingOccurrencesOfString:@"\u202F" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\u00A0" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    clean = [clean stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return clean;
}

static NSDateFormatter *search_date_formatter(void) {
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

static BOOL search_is_local_non_dataless(const char *cpath, struct stat *out_st) {
    if (cpath == NULL || cpath[0] == '\0') return NO;
    struct stat st;
    if (lstat(cpath, &st) != 0) return NO;
    if ((st.st_flags & SF_DATALESS) != 0u) return NO;
    if (out_st != NULL) *out_st = st;
    return YES;
}

static BOOL search_has_hidden_component(NSString *path, NSString *scopeRoot) {
    if (path == nil || path.length == 0) return NO;
    NSString *rel = path;
    if (scopeRoot != nil && scopeRoot.length > 0 && ![scopeRoot isEqualToString:@"/"] && [path hasPrefix:scopeRoot]) {
        rel = [path substringFromIndex:scopeRoot.length];
    }
    NSArray<NSString *> *parts = [rel pathComponents];
    for (NSString *part in parts) {
        if (part.length > 1 && [part hasPrefix:@"."]) {
            return YES;
        }
    }
    return NO;
}

static BOOL search_is_junk_library_path(NSString *path, NSString *homeDir) {
    if (path == nil) return NO;
    if ([path hasPrefix:@"/System/Library/"] || [path hasPrefix:@"/Library/Caches/"]) {
        return YES;
    }
    if (homeDir != nil && homeDir.length > 0) {
        NSString *libPrefix = [homeDir stringByAppendingString:@"/Library/"];
        if ([path hasPrefix:libPrefix]) {
            NSString *icloudPrefix = [homeDir stringByAppendingString:@"/Library/Mobile Documents/"];
            NSString *cloudStoragePrefix = [homeDir stringByAppendingString:@"/Library/CloudStorage/"];
            if ([path hasPrefix:icloudPrefix] || [path hasPrefix:cloudStoragePrefix]) {
                return NO;
            }
            return YES;
        }
        NSString *trashPrefix = [homeDir stringByAppendingString:@"/.Trash/"];
        if ([path hasPrefix:trashPrefix]) {
            return YES;
        }
    }
    return NO;
}

static BOOL search_scope_covers(NSString *scope, BOOL everywhere, NSString *dir) {
    if (everywhere || [scope isEqualToString:@"/"]) return YES;
    if (scope.length == 0) return NO;
    if ([scope isEqualToString:dir]) return YES;
    NSString *scopeSlash = [scope hasSuffix:@"/"] ? scope : [scope stringByAppendingString:@"/"];
    NSString *dirSlash = [dir stringByAppendingString:@"/"];
    return [dirSlash hasPrefix:scopeSlash] || [scope hasPrefix:dirSlash];
}

// Spotlight silently drops results inside TCC-protected folders (Desktop, Documents, Downloads)
// unless this app has been granted access to them. A folder scope prompts for consent because
// MDQuerySetSearchScope resolves the path, but kMDQueryScopeComputer never touches those folders,
// so a "This Mac" search came back empty for an app without a grant (every ad-hoc rebuild or
// update needs a new one). Opening each folder covered by the scope asks macOS for consent
// before the query runs; the call blocks while the prompt is up. Returns the folders still unreadable.
//
// With a cache (search queue only), a folder is opened again only while it reports EPERM/EACCES,
// which macOS answers immediately, so a grant made later in System Settings is picked up. Any
// other failure (EINTR after the prompt timed out, for a process that cannot show it) would
// stall every search for seconds, so it is remembered as denied for the life of the process.
enum { PROTECTED_RECHECK = 0, PROTECTED_READABLE = 1, PROTECTED_STUCK = 2 };
static int32_t search_request_protected_access(
    NSString *home,
    NSString *scope,
    BOOL everywhere,
    NSMutableDictionary<NSString *, NSNumber *> *cache
) {
    if (home == nil || home.length == 0) return 0;
    static NSString *const names[] = { @"Desktop", @"Documents", @"Downloads" };
    static const int32_t bits[] = { SEARCH_PROTECTED_DESKTOP, SEARCH_PROTECTED_DOCUMENTS, SEARCH_PROTECTED_DOWNLOADS };
    int32_t denied = 0;
    for (size_t i = 0; i < sizeof(bits) / sizeof(bits[0]); i++) {
        NSString *dir = [home stringByAppendingPathComponent:names[i]];
        if (!search_scope_covers(scope, everywhere, dir)) continue;
        NSInteger known = cache[dir].integerValue;
        if (known == PROTECTED_READABLE) continue;
        if (known == PROTECTED_STUCK) {
            denied |= bits[i];
            continue;
        }
        int fd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        int err = (fd >= 0) ? 0 : errno;
        if (fd >= 0) close(fd);
        if (err == 0 || err == ENOENT || err == ENOTDIR) {
            cache[dir] = @(PROTECTED_READABLE);
        } else if (err == EPERM || err == EACCES) {
            cache[dir] = @(PROTECTED_RECHECK);
            denied |= bits[i];
        } else {
            cache[dir] = @(PROTECTED_STUCK);
            denied |= bits[i];
        }
    }
    return denied;
}

// Outcome of each protected folder probe for this process — g_search_queue only.
static NSMutableDictionary<NSString *, NSNumber *> *search_protected_cache(void) {
    static NSMutableDictionary<NSString *, NSNumber *> *cache = nil;
    if (cache == nil) cache = [NSMutableDictionary dictionary];
    return cache;
}

static CFArrayRef search_value_list_attrs(void) {
    static NSArray *attrs = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        attrs = @[
            (__bridge id)kMDItemDisplayName,
            (__bridge id)kMDItemContentType,
            (__bridge id)kMDItemContentTypeTree,
            @"kMDItemIsScreenCapture",
            (__bridge id)kMDItemContentModificationDate,
            (__bridge id)kMDItemDurationSeconds,
            @"kMDItemUserTags",
        ];
    });
    return (__bridge CFArrayRef)attrs;
}

// Prefetched value (see search_value_list_attrs): no per-item round trip to mds.
static id search_result_value(MDQueryRef mdq, CFIndex idx, CFStringRef attr, Class cls) {
    id v = (__bridge id)MDQueryGetAttributeValueOfResultAtIndex(mdq, attr, idx);
    return [v isKindOfClass:cls] ? v : nil;
}

static NSString *search_escape_md_token(NSString *tok) {
    NSMutableString *out = [NSMutableString stringWithCapacity:tok.length + 8u];
    for (NSUInteger i = 0; i < tok.length; i++) {
        unichar c = [tok characterAtIndex:i];
        if (c == '\\' || c == '"' || c == '\'' || c == '*' || c == '?') {
            [out appendString:@"\\"];
        }
        [out appendFormat:@"%C", c];
    }
    return out;
}

// Name clause for one query token. kMDItemDisplayName is indexed; kMDItemFSName is computed per
// candidate and makes the whole query ~5x slower. The display name differs from the file name only
// when the extension is hidden (flagged files and bundles such as Calculator.app), so a token with a
// dot also matches a display name ending in the part before the last dot on those items. Matches
// from that branch are confirmed against the file name in search_dotted_tokens_match.
static NSString *search_name_token_clause(NSString *tok, NSString *esc) {
    NSRange dot = [tok rangeOfString:@"." options:NSBackwardsSearch];
    if (dot.location == NSNotFound) {
        return [NSString stringWithFormat:@"(kMDItemDisplayName == \"*%@*\"cd)", esc];
    }
    if (dot.location == 0u) {
        return [NSString stringWithFormat:
            @"((kMDItemDisplayName == \"*%@*\"cd) || (kMDItemFSName == \"*%@*\"cd))", esc, esc];
    }
    NSString *stemEsc = search_escape_md_token([tok substringToIndex:dot.location]);
    return [NSString stringWithFormat:
        @"((kMDItemDisplayName == \"*%@*\"cd) || ((kMDItemDisplayName == \"*%@\"cd) && "
        @"((kMDItemFSIsExtensionHidden == 1) || (kMDItemContentTypeTree == \"com.apple.package\"))))",
        esc, stemEsc];
}

static BOOL search_text_contains(NSString *hay, NSString *needle) {
    if (hay == nil) return NO;
    return [hay rangeOfString:needle options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound;
}

static BOOL search_dotted_tokens_match(NSArray<NSString *> *dottedTokens, NSString *title, NSString *fsName) {
    for (NSString *tok in dottedTokens) {
        if (!search_text_contains(title, tok) && !search_text_contains(fsName, tok)) return NO;
    }
    return YES;
}

static NSString *search_build_query_string(
    NSString *query,
    int32_t matchMode,
    int32_t kindFilter,
    int32_t dateFilter,
    int32_t sizeFilter
) {
    NSMutableArray<NSString *> *clauses = [NSMutableArray array];

    NSString *trimmed = [query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length > 0) {
        NSArray<NSString *> *rawParts = [trimmed componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSUInteger added = 0u;
        for (NSString *part in rawParts) {
            if (part.length == 0) continue;
            NSString *esc = search_escape_md_token(part);
            NSString *tokClause = nil;
            if (matchMode == SEARCH_MODE_CONTENTS) {
                // Content search queries Spotlight's text content index ONLY.
                tokClause = [NSString stringWithFormat:@"(kMDItemTextContent == \"*%@*\"cd)", esc];
            } else {
                tokClause = search_name_token_clause(part, esc);
            }
            [clauses addObject:tokClause];
            added++;
            if (added >= 8u) break;
        }
    }

    switch (kindFilter) {
        case SEARCH_KIND_FOLDER:
            [clauses addObject:@"(kMDItemContentTypeTree == 'public.folder' && kMDItemContentTypeTree != 'com.apple.package')"];
            break;
        case SEARCH_KIND_DOCUMENT:
            [clauses addObject:@"(kMDItemContentTypeTree == 'public.content' && kMDItemContentTypeTree != 'public.image' && kMDItemContentTypeTree != 'public.movie' && kMDItemContentTypeTree != 'public.audio' && kMDItemContentTypeTree != 'public.folder')"];
            break;
        case SEARCH_KIND_PDF:
            [clauses addObject:@"(kMDItemContentTypeTree == 'com.adobe.pdf')"];
            break;
        case SEARCH_KIND_IMAGE:
            [clauses addObject:@"(kMDItemContentTypeTree == 'public.image')"];
            break;
        case SEARCH_KIND_VIDEO:
            [clauses addObject:@"(kMDItemContentTypeTree == 'public.movie')"];
            break;
        case SEARCH_KIND_AUDIO:
            [clauses addObject:@"(kMDItemContentTypeTree == 'public.audio')"];
            break;
        case SEARCH_KIND_SCREENSHOT:
            [clauses addObject:@"(kMDItemIsScreenCapture == 1)"];
            break;
        default:
            break;
    }

    switch (dateFilter) {
        case SEARCH_DATE_TODAY:
            [clauses addObject:@"(kMDItemContentModificationDate >= $time.today)"];
            break;
        case SEARCH_DATE_7_DAYS:
            [clauses addObject:@"(kMDItemContentModificationDate >= $time.today(-7))"];
            break;
        case SEARCH_DATE_30_DAYS:
            [clauses addObject:@"(kMDItemContentModificationDate >= $time.today(-30))"];
            break;
        case SEARCH_DATE_THIS_YEAR:
            [clauses addObject:@"(kMDItemContentModificationDate >= $time.this_year)"];
            break;
        default:
            break;
    }

    switch (sizeFilter) {
        case SEARCH_SIZE_10_MB:
            [clauses addObject:@"(kMDItemFSSize >= 10485760)"];
            break;
        case SEARCH_SIZE_100_MB:
            [clauses addObject:@"(kMDItemFSSize >= 104857600)"];
            break;
        case SEARCH_SIZE_1_GB:
            [clauses addObject:@"(kMDItemFSSize >= 1073741824)"];
            break;
        default:
            break;
    }

    if (clauses.count == 0) {
        return nil;
    }
    return [clauses componentsJoinedByString:@" && "];
}

@interface CpSearchRow : NSObject
@property (nonatomic, assign) int32_t kindCode;
@property (nonatomic, assign) int64_t score;
@property (nonatomic, assign) int64_t modifiedNs;
@property (nonatomic, assign) uint64_t sizeBytes;
@property (nonatomic, assign) uint64_t durationSecs;
@property (nonatomic, assign) int32_t isScreenshot;
@property (nonatomic, assign) int32_t isPdf;
@property (nonatomic, assign) int32_t isContentOnly;
@property (nonatomic, assign) int32_t isApp;
@property (nonatomic, assign) int32_t isPackage;
@property (nonatomic, assign) uint64_t matchStart;
@property (nonatomic, assign) uint64_t matchLen;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *dateStr;
@property (nonatomic, copy) NSString *matchLine;
@property (nonatomic, copy) NSString *tagsCsv;
@end

@implementation CpSearchRow
@end

static NSString *search_format_rows_tsv(NSArray<CpSearchRow *> *rows) {
    NSMutableString *tsv = [NSMutableString stringWithCapacity:rows.count * 160u];
    for (CpSearchRow *r in rows) {
        [tsv appendFormat:@"%d\t%@\t%@\t%@\t%llu\t%llu\t%d\t%d\t%d\t%@\t%llu\t%llu\t%lld\t%lld\t%d\t%d\t%@\n",
            r.kindCode,
            r.title ?: @"",
            r.path ?: @"",
            r.dateStr ?: @"",
            (unsigned long long)r.sizeBytes,
            (unsigned long long)r.durationSecs,
            r.isScreenshot,
            r.isPdf,
            r.isContentOnly,
            r.matchLine ?: @"",
            (unsigned long long)r.matchStart,
            (unsigned long long)r.matchLen,
            (long long)r.modifiedNs,
            (long long)r.score,
            r.isApp,
            r.isPackage,
            r.tagsCsv ?: @""];
    }
    return tsv;
}

static void search_stop_active_mdquery_on_queue(void);

// Builds one result row from prefetched metadata, or returns nil when the item is filtered out.
static CpSearchRow *search_build_result_row(
    MDQueryRef mdq,
    CFIndex i,
    NSString *path,
    NSString *qLow,
    NSArray<NSString *> *tokensLow,
    NSArray<NSString *> *dottedTokens,
    BOOL wantHidden,
    BOOL contentMode,
    NSDateFormatter *df
) {
    if (g_active_is_everywhere && search_is_junk_library_path(path, g_active_home_dir)) {
        return nil;
    }
    if (!wantHidden && search_has_hidden_component(path, g_active_scope_dir)) {
        return nil;
    }

    // Verify item still exists using lstat (NEVER downloads iCloud/dataless files).
    struct stat sizeStat;
    if (lstat(path.fileSystemRepresentation, &sizeStat) != 0) {
        return nil;
    }

    NSString *fsName = [path lastPathComponent];
    NSString *title = search_result_value(mdq, i, kMDItemDisplayName, [NSString class]);
    if (title.length == 0) {
        title = fsName;
    }
    if (dottedTokens.count > 0 && !search_dotted_tokens_match(dottedTokens, title, fsName)) {
        return nil;
    }

    NSString *uti = search_result_value(mdq, i, kMDItemContentType, [NSString class]);
    NSArray *utiTree = search_result_value(mdq, i, kMDItemContentTypeTree, [NSArray class]);
    NSNumber *isScreenCapNum = search_result_value(mdq, i, CFSTR("kMDItemIsScreenCapture"), [NSNumber class]);
    NSDate *modDate = search_result_value(mdq, i, kMDItemContentModificationDate, [NSDate class]);
    NSNumber *durNum = search_result_value(mdq, i, kMDItemDurationSeconds, [NSNumber class]);
    NSArray *userTags = search_result_value(mdq, i, CFSTR("kMDItemUserTags"), [NSArray class]);

    BOOL isApp = ([uti isEqualToString:@"com.apple.application-bundle"]
        || (utiTree != nil && [utiTree containsObject:@"com.apple.application-bundle"])
        || [[[path pathExtension] lowercaseString] isEqualToString:@"app"]);
    BOOL isPkg = isApp || (utiTree != nil && [utiTree containsObject:@"com.apple.package"]);
    BOOL isFolder = (!isPkg && ([uti isEqualToString:@"public.folder"] || (utiTree != nil && [utiTree containsObject:@"public.folder"])));
    BOOL isPdf = ([uti isEqualToString:@"com.adobe.pdf"] || (utiTree != nil && [utiTree containsObject:@"com.adobe.pdf"]));
    BOOL isImage = (utiTree != nil && [utiTree containsObject:@"public.image"]);
    BOOL isVideo = (utiTree != nil && [utiTree containsObject:@"public.movie"]);
    BOOL isAudio = (utiTree != nil && [utiTree containsObject:@"public.audio"]);
    BOOL isScreenshot = (isScreenCapNum != nil && [isScreenCapNum boolValue]);

    int32_t kindCode = HIT_KIND_DOCUMENT;
    if (isFolder) kindCode = HIT_KIND_FOLDER;
    else if (isImage) kindCode = HIT_KIND_IMAGE;
    else if (isVideo) kindCode = HIT_KIND_VIDEO;
    else if (isAudio) kindCode = HIT_KIND_AUDIO;

    uint64_t sizeBytes = (!isFolder && S_ISREG(sizeStat.st_mode)) ? (uint64_t)sizeStat.st_size : 0u;
    int64_t modifiedNs = 0;
    NSString *dateStr = @"";
    if (modDate != nil) {
        NSTimeInterval sec = [modDate timeIntervalSince1970];
        if (isfinite(sec) && sec > 0.0) {
            modifiedNs = (int64_t)(sec * 1e9);
            dateStr = [df stringFromDate:modDate] ?: @"";
        }
    } else if (sizeStat.st_mtimespec.tv_sec > 0) {
        modifiedNs = (int64_t)sizeStat.st_mtimespec.tv_sec * 1000000000LL + (int64_t)sizeStat.st_mtimespec.tv_nsec;
        NSDate *fd = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)sizeStat.st_mtimespec.tv_sec];
        dateStr = [df stringFromDate:fd] ?: @"";
    }
    uint64_t durationSecs = 0u;
    if (durNum != nil) {
        double ds = [durNum doubleValue];
        if (isfinite(ds) && ds > 0.0) {
            durationSecs = (uint64_t)llround(ds);
            if (durationSecs == 0u) durationSecs = 1u;
        }
    }

    NSString *tagsCsv = @"";
    if ([userTags isKindOfClass:[NSArray class]] && userTags.count > 0) {
        NSMutableArray<NSString *> *cleanTags = [NSMutableArray arrayWithCapacity:userTags.count];
        for (id t in userTags) {
            if ([t isKindOfClass:[NSString class]] && ((NSString *)t).length > 0) {
                [cleanTags addObject:search_clean_tsv((NSString *)t)];
            }
        }
        if (cleanTags.count > 0) {
            tagsCsv = [cleanTags componentsJoinedByString:@","];
        }
    }

    // Pure Spotlight metadata scoring — NEVER opens or reads files on disk.
    int64_t score = 1000;
    int32_t isContentOnly = contentMode ? 1 : 0;

    if (qLow.length > 0 && !contentMode) {
        NSString *titleLow = [title lowercaseString];
        if ([titleLow isEqualToString:qLow]) {
            score = 10000;
        } else if ([titleLow hasPrefix:qLow]) {
            score = 7000;
        } else if ([titleLow containsString:qLow]) {
            score = 5000;
        } else {
            NSUInteger tokHits = 0u;
            for (NSString *t in tokensLow) {
                if ([titleLow containsString:t]) tokHits++;
            }
            score = 3000 + (int64_t)(tokHits * 250u);
        }
    } else {
        score = modifiedNs / 1000000000LL;
    }

    CpSearchRow *row = [[CpSearchRow alloc] init];
    row.kindCode = kindCode;
    row.score = score;
    row.modifiedNs = modifiedNs;
    row.sizeBytes = sizeBytes;
    row.durationSecs = durationSecs;
    row.isScreenshot = isScreenshot ? 1 : 0;
    row.isPdf = isPdf ? 1 : 0;
    row.isContentOnly = isContentOnly;
    row.isApp = isApp ? 1 : 0;
    row.isPackage = isPkg ? 1 : 0;
    row.matchStart = 0u;
    row.matchLen = 0u;
    row.title = search_clean_tsv(title);
    row.path = search_clean_tsv(path);
    row.dateStr = search_clean_tsv(dateStr);
    row.matchLine = @"";
    row.tagsCsv = tagsCsv;
    return row;
}

static void search_snapshot_mdquery_locked(MDQueryRef mdq, uint64_t gen, BOOL finished) {
    if (mdq == NULL) return;
    if (atomic_load(&g_search_gen) != gen) return;

    NSString *qTrim = [(g_active_query_text ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *qLow = [qTrim lowercaseString];
    BOOL wantHidden = g_active_show_hidden || [qTrim hasPrefix:@"."];
    BOOL contentMode = (g_active_match_mode == SEARCH_MODE_CONTENTS);
    NSMutableArray<NSString *> *tokensLow = [NSMutableArray array];
    NSMutableArray<NSString *> *dottedTokens = [NSMutableArray array];
    if (qLow.length > 0) {
        for (NSString *p in [qLow componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
            if (p.length == 0) continue;
            [tokensLow addObject:p];
            if (!contentMode && [p containsString:@"."]) [dottedTokens addObject:p];
        }
    }
    if (g_active_row_cache == nil) g_active_row_cache = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, id> *rowCache = g_active_row_cache;

    MDQueryDisableUpdates(mdq);
    CFIndex total = MDQueryGetResultCount(mdq);
    CFIndex limit = (total < kSpotlightMaxFetch) ? total : kSpotlightMaxFetch;
    BOOL truncated = (total >= kSpotlightMaxFetch);

    NSMutableArray<CpSearchRow *> *rows = [NSMutableArray arrayWithCapacity:(NSUInteger)MIN(limit, (CFIndex)kSpotlightMaxEmit)];
    NSMutableSet<NSString *> *seen = [NSMutableSet setWithCapacity:(NSUInteger)limit];
    NSDateFormatter *df = search_date_formatter();

    BOOL stopEarly = NO;
    for (CFIndex i = 0; i < limit; i++) {
        if (atomic_load(&g_search_gen) != gen) {
            MDQueryEnableUpdates(mdq);
            return;
        }
        @autoreleasepool {
            MDItemRef item = (MDItemRef)MDQueryGetResultAtIndex(mdq, i);
            if (item == NULL) continue;

            id rawPath = CFBridgingRelease(MDItemCopyAttribute(item, kMDItemPath));
            NSString *path = [rawPath isKindOfClass:[NSString class]] ? (NSString *)rawPath : nil;
            if (path == nil || path.length == 0) continue;
            if ([seen containsObject:path]) continue;
            [seen addObject:path];

            id cached = rowCache[path];
            if (cached == nil) {
                cached = search_build_result_row(mdq, i, path, qLow, tokensLow, dottedTokens, wantHidden, contentMode, df) ?: [NSNull null];
                rowCache[path] = cached;
            }
            if (cached == [NSNull null]) continue;
            [rows addObject:(CpSearchRow *)cached];

            if (rows.count >= kSpotlightMaxEmit) {
                if (i + 1 < limit || total > limit || !finished) {
                    truncated = YES;
                }
                stopEarly = YES;
            }
        }
        if (stopEarly) break;
    }
    MDQueryEnableUpdates(mdq);

    BOOL effectiveFinished = finished || stopEarly;

    // Rank results deterministically
    [rows sortUsingComparator:^NSComparisonResult(CpSearchRow *a, CpSearchRow *b) {
        if (a.score != b.score) {
            return (a.score > b.score) ? NSOrderedAscending : NSOrderedDescending;
        }
        if (a.modifiedNs != b.modifiedNs) {
            return (a.modifiedNs > b.modifiedNs) ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a.title localizedCaseInsensitiveCompare:b.title];
    }];

    NSString *tsv = search_format_rows_tsv(rows);
    NSData *data = [tsv dataUsingEncoding:NSUTF8StringEncoding];
    pthread_mutex_lock(&g_result_lock);
    if (atomic_load(&g_search_gen) == gen) {
        g_result_gen = gen;
        g_result_gathering = effectiveFinished ? 0 : 1;
        g_result_truncated = truncated ? 1 : 0;
        g_result_tsv = data;
        g_result_dirty = YES;
    }
    pthread_mutex_unlock(&g_result_lock);
    search_signal_wake(SEARCH_WAKE_RESULTS);
    if (stopEarly && !finished) {
        // Release CoreServices MDQuery memory immediately once capped at 500 results.
        search_stop_active_mdquery_on_queue();
    }
}

static void search_stop_active_mdquery_on_queue(void) {
    if (g_active_mdq != NULL) {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetLocalCenter(),
            &g_active_mdq,
            NULL,
            g_active_mdq
        );
        MDQueryStop(g_active_mdq);
        CFRelease(g_active_mdq);
        g_active_mdq = NULL;
        g_active_mdq_gen = 0u;
    }
    g_active_row_cache = nil;
}

static void search_mdquery_cb(
    CFNotificationCenterRef center,
    void *observer,
    CFNotificationName name,
    const void *object,
    CFDictionaryRef userInfo
) {
    (void)center;
    (void)observer;
    (void)userInfo;
    @autoreleasepool {
        MDQueryRef mdq = (MDQueryRef)object;
        if (mdq == NULL || mdq != g_active_mdq) return;
        uint64_t gen = g_active_mdq_gen;
        BOOL isFinish = (name != NULL && CFEqual(name, kMDQueryDidFinishNotification));
        search_snapshot_mdquery_locked(mdq, gen, isFinish);
        if (isFinish) {
            search_stop_active_mdquery_on_queue();
        }
    }
}

// ---------- macOS Spotlight Tag Page Query (kMDItemUserTags) ----------

static void search_stop_active_tag_mdquery_on_queue(void) {
    if (g_active_tag_mdq != NULL) {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetLocalCenter(),
            &g_active_tag_mdq,
            NULL,
            g_active_tag_mdq
        );
        MDQueryStop(g_active_tag_mdq);
        CFRelease(g_active_tag_mdq);
        g_active_tag_mdq = NULL;
        g_active_tag_mdq_gen = 0u;
    }
}

static void search_snapshot_tag_mdquery_locked(MDQueryRef mdq, uint64_t gen, BOOL finished) {
    if (mdq == NULL) return;
    if (atomic_load(&g_tag_gen_atomic) != gen) return;

    NSString *wantedTag = g_active_tag_name ?: @"";
    BOOL wantHidden = g_active_tag_show_hidden;

    MDQueryDisableUpdates(mdq);
    CFIndex total = MDQueryGetResultCount(mdq);
    CFIndex limit = (total < kSpotlightMaxFetch) ? total : kSpotlightMaxFetch;
    BOOL truncated = (total >= kSpotlightMaxFetch);

    NSMutableArray<CpSearchRow *> *rows = [NSMutableArray arrayWithCapacity:(NSUInteger)MIN(limit, (CFIndex)kSpotlightMaxEmit)];
    NSMutableSet<NSString *> *seen = [NSMutableSet setWithCapacity:(NSUInteger)limit];
    NSDateFormatter *df = search_date_formatter();

    for (CFIndex i = 0; i < limit; i++) {
        if (atomic_load(&g_tag_gen_atomic) != gen) {
            MDQueryEnableUpdates(mdq);
            return;
        }
        @autoreleasepool {
            MDItemRef item = (MDItemRef)MDQueryGetResultAtIndex(mdq, i);
            if (item == NULL) continue;

            id rawPath = CFBridgingRelease(MDItemCopyAttribute(item, kMDItemPath));
            NSString *path = [rawPath isKindOfClass:[NSString class]] ? (NSString *)rawPath : nil;
            if (path == nil || path.length == 0) continue;
            if ([seen containsObject:path]) continue;
            [seen addObject:path];

            if (search_is_junk_library_path(path, g_active_tag_home)) {
                continue;
            }
            if (!wantHidden && search_has_hidden_component(path, g_active_tag_home)) {
                continue;
            }

            // Verify existence via lstat (NEVER downloads cloud files).
            struct stat sizeStat;
            if (lstat(path.fileSystemRepresentation, &sizeStat) != 0) {
                continue;
            }
            if (S_ISLNK(sizeStat.st_mode)) {
                continue;
            }

            // Read live Finder tags from NSURLTagNamesKey (xattr metadata only, never downloads).
            // Ensures tags deleted in Finder never resurrect from a lagging Spotlight index.
            NSURL *url = [NSURL fileURLWithPath:path];
            id tagVal = nil;
            NSError *tagErr = nil;
            BOOL gotTags = [url getResourceValue:&tagVal forKey:NSURLTagNamesKey error:&tagErr];
            NSMutableArray<NSString *> *liveTags = [NSMutableArray array];
            BOOL hasWanted = NO;
            if (gotTags && [tagVal isKindOfClass:[NSArray class]]) {
                for (id t in (NSArray *)tagVal) {
                    if ([t isKindOfClass:[NSString class]] && ((NSString *)t).length > 0) {
                        NSString *ts = (NSString *)t;
                        [liveTags addObject:search_clean_tsv(ts)];
                        if ([ts caseInsensitiveCompare:wantedTag] == NSOrderedSame) {
                            hasWanted = YES;
                        }
                    }
                }
            }
            if (!hasWanted) {
                continue;
            }

            id rawTitle = CFBridgingRelease(MDItemCopyAttribute(item, kMDItemDisplayName));
            NSString *title = [rawTitle isKindOfClass:[NSString class]] ? (NSString *)rawTitle : nil;
            if (title == nil || title.length == 0) {
                title = [path lastPathComponent];
            }
            id rawUti = CFBridgingRelease(MDItemCopyAttribute(item, kMDItemContentType));
            NSString *uti = [rawUti isKindOfClass:[NSString class]] ? (NSString *)rawUti : nil;
            id rawUtiTree = CFBridgingRelease(MDItemCopyAttribute(item, kMDItemContentTypeTree));
            NSArray *utiTree = [rawUtiTree isKindOfClass:[NSArray class]] ? (NSArray *)rawUtiTree : nil;
            id rawMod = CFBridgingRelease(MDItemCopyAttribute(item, kMDItemContentModificationDate));
            NSDate *modDate = [rawMod isKindOfClass:[NSDate class]] ? (NSDate *)rawMod : nil;

            BOOL isApp = ([uti isEqualToString:@"com.apple.application-bundle"]
                || (utiTree != nil && [utiTree containsObject:@"com.apple.application-bundle"])
                || [[[path pathExtension] lowercaseString] isEqualToString:@"app"]);
            BOOL isPkg = isApp || (utiTree != nil && [utiTree containsObject:@"com.apple.package"]);
            BOOL isFolder = (!isPkg && (S_ISDIR(sizeStat.st_mode) || [uti isEqualToString:@"public.folder"]));
            BOOL isPdf = ([uti isEqualToString:@"com.adobe.pdf"] || (utiTree != nil && [utiTree containsObject:@"com.adobe.pdf"]));
            BOOL isImage = (utiTree != nil && [utiTree containsObject:@"public.image"]);
            BOOL isVideo = (utiTree != nil && [utiTree containsObject:@"public.movie"]);
            BOOL isAudio = (utiTree != nil && [utiTree containsObject:@"public.audio"]);

            int32_t kindCode = HIT_KIND_DOCUMENT;
            if (isFolder) kindCode = HIT_KIND_FOLDER;
            else if (isImage) kindCode = HIT_KIND_IMAGE;
            else if (isVideo) kindCode = HIT_KIND_VIDEO;
            else if (isAudio) kindCode = HIT_KIND_AUDIO;

            uint64_t sizeBytes = (!isFolder && S_ISREG(sizeStat.st_mode)) ? (uint64_t)sizeStat.st_size : 0u;
            int64_t modifiedNs = 0;
            NSString *dateStr = @"";
            if (modDate != nil) {
                NSTimeInterval sec = [modDate timeIntervalSince1970];
                if (isfinite(sec) && sec > 0.0) {
                    modifiedNs = (int64_t)(sec * 1e9);
                    dateStr = [df stringFromDate:modDate] ?: @"";
                }
            } else if (sizeStat.st_mtimespec.tv_sec > 0) {
                modifiedNs = (int64_t)sizeStat.st_mtimespec.tv_sec * 1000000000LL + (int64_t)sizeStat.st_mtimespec.tv_nsec;
                NSDate *fd = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)sizeStat.st_mtimespec.tv_sec];
                dateStr = [df stringFromDate:fd] ?: @"";
            }

            CpSearchRow *row = [[CpSearchRow alloc] init];
            row.kindCode = kindCode;
            row.score = modifiedNs / 1000000000LL;
            row.modifiedNs = modifiedNs;
            row.sizeBytes = sizeBytes;
            row.durationSecs = 0u;
            row.isScreenshot = 0;
            row.isPdf = isPdf ? 1 : 0;
            row.isContentOnly = 0;
            row.isApp = isApp ? 1 : 0;
            row.isPackage = isPkg ? 1 : 0;
            row.matchStart = 0u;
            row.matchLen = 0u;
            row.title = search_clean_tsv(title);
            row.path = search_clean_tsv(path);
            row.dateStr = search_clean_tsv(dateStr);
            row.matchLine = @"";
            row.tagsCsv = [liveTags componentsJoinedByString:@","];
            [rows addObject:row];

            if (rows.count >= kSpotlightMaxEmit) {
                if (i + 1 < limit || total > limit) {
                    truncated = YES;
                }
                break;
            }
        }
    }
    MDQueryEnableUpdates(mdq);

    NSString *tsv = search_format_rows_tsv(rows);
    NSData *data = [tsv dataUsingEncoding:NSUTF8StringEncoding];
    pthread_mutex_lock(&g_tag_lock);
    if (atomic_load(&g_tag_gen_atomic) == gen) {
        g_tag_gen = gen;
        g_tag_gathering = finished ? 0 : 1;
        g_tag_truncated = truncated ? 1 : 0;
        g_tag_tsv = data;
        g_tag_dirty = YES;
    }
    pthread_mutex_unlock(&g_tag_lock);
    search_signal_wake(SEARCH_WAKE_TAGS);
}

static void search_tag_mdquery_cb(
    CFNotificationCenterRef center,
    void *observer,
    CFNotificationName name,
    const void *object,
    CFDictionaryRef userInfo
) {
    (void)center;
    (void)observer;
    (void)userInfo;
    @autoreleasepool {
        MDQueryRef mdq = (MDQueryRef)object;
        if (mdq == NULL || mdq != g_active_tag_mdq) return;
        uint64_t gen = g_active_tag_mdq_gen;
        BOOL isFinish = (name != NULL && CFEqual(name, kMDQueryDidFinishNotification));
        search_snapshot_tag_mdquery_locked(mdq, gen, isFinish);
        if (isFinish) {
            search_stop_active_tag_mdquery_on_queue();
        }
    }
}

// ---------- Public C FFI ----------

int32_t cp_search_init(void) {
    if (g_search_inited) {
        return g_search_pipe[0];
    }
    if (pipe(g_search_pipe) == 0) {
        search_set_nonblock_cloexec(g_search_pipe[0]);
        search_set_nonblock_cloexec(g_search_pipe[1]);
    }
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0
    );
    g_search_queue = dispatch_queue_create("com.crimsonpath.search.spotlight", attr);
    g_search_inited = YES;
    return g_search_pipe[0];
}

int32_t cp_search_poll_wake(void) {
    if (g_search_pipe[0] >= 0) {
        uint8_t sink[64];
        while (read(g_search_pipe[0], sink, sizeof(sink)) > 0) {}
    }
    return (int32_t)atomic_exchange(&g_search_wake_bits, 0u);
}

// SEARCH_PROTECTED_* folders the latest search could not read (Spotlight hides their items).
int32_t cp_search_protected_denied(void) {
    return (int32_t)atomic_load(&g_protected_denied);
}

// Synchronously requests access to the protected folders that a search over scope would cover.
int32_t cp_search_probe_protected(
    const uint8_t *home_bytes, size_t home_len,
    const uint8_t *scope_bytes, size_t scope_len,
    int32_t is_everywhere
) {
    @autoreleasepool {
        return search_request_protected_access(
            search_nsstr(home_bytes, home_len),
            search_nsstr(scope_bytes, scope_len),
            is_everywhere != 0,
            nil
        );
    }
}

// Writes the Spotlight predicate a search would run. Returns its byte length, or -1 when the
// query builds no predicate or the buffer is too small.
int32_t cp_search_query_predicate(
    const uint8_t *query_bytes, size_t query_len,
    int32_t match_mode,
    uint8_t *out_buf, size_t out_cap
) {
    @autoreleasepool {
        NSString *q = search_build_query_string(search_nsstr(query_bytes, query_len), match_mode,
            SEARCH_KIND_ANY, SEARCH_DATE_ANY, SEARCH_SIZE_ANY);
        NSData *utf8 = [q dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || out_buf == NULL || utf8.length > out_cap) return -1;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

int32_t cp_search_scope_indexed(const uint8_t *path_bytes, size_t path_len) {
    @autoreleasepool {
        NSString *path = search_nsstr(path_bytes, path_len);
        if (path.length == 0) return 0;
        if ([path isEqualToString:@"/"]) {
            struct stat st;
            if (lstat("/.metadata_never_index", &st) == 0) return 0;
            return 1;
        }
        if ([path isEqualToString:@"/tmp"] || [path hasPrefix:@"/tmp/"]
            || [path isEqualToString:@"/private/tmp"] || [path hasPrefix:@"/private/tmp/"]
            || [path isEqualToString:@"/var"] || [path hasPrefix:@"/var/"]
            || [path isEqualToString:@"/private/var"] || [path hasPrefix:@"/private/var/"]
            || [path isEqualToString:@"/dev"] || [path hasPrefix:@"/dev/"]
            || [path isEqualToString:@"/Volumes"]) {
            return 0;
        }
        // Any hidden directory component is not indexed by Spotlight.
        NSArray<NSString *> *parts = [path pathComponents];
        for (NSString *part in parts) {
            if (part.length > 1 && [part hasPrefix:@"."]) {
                return 0;
            }
        }
        const char *cpath = [path fileSystemRepresentation];
        if (cpath == NULL) return 0;
        struct statfs sfs;
        if (statfs(cpath, &sfs) != 0) return 0;
        if ((sfs.f_flags & MNT_LOCAL) == 0u) {
            return 0; // Network mount (SMB, NFS, AFP, WebDAV)
        }
        // Check for .metadata_never_index in path, ancestors, or volume root.
        NSString *mountRoot = [NSString stringWithUTF8String:sfs.f_mntonname] ?: @"/";
        NSString *cur = path;
        for (int depth = 0; depth < 32 && cur.length > 0; depth++) {
            NSString *sentinel = [cur stringByAppendingPathComponent:@".metadata_never_index"];
            struct stat sst;
            if (lstat(sentinel.fileSystemRepresentation, &sst) == 0) {
                return 0;
            }
            if ([cur isEqualToString:mountRoot] || [cur isEqualToString:@"/"]) {
                break;
            }
            NSString *parent = [cur stringByDeletingLastPathComponent];
            if (parent == nil || [parent isEqualToString:cur]) break;
            cur = parent;
        }
        return 1;
    }
}

int32_t cp_search_cancel(uint64_t new_gen) {
    if (!g_search_inited) (void)cp_search_init();
    atomic_store(&g_search_gen, new_gen);
    pthread_mutex_lock(&g_result_lock);
    g_result_gen = new_gen;
    g_result_gathering = 0;
    g_result_truncated = 0;
    g_result_tsv = nil;
    g_result_dirty = NO;
    pthread_mutex_unlock(&g_result_lock);

    dispatch_async(g_search_queue, ^{
        @autoreleasepool {
            search_stop_active_mdquery_on_queue();
        }
    });
    return 1;
}

int32_t cp_search_start(
    uint64_t gen,
    const uint8_t *query_bytes, size_t query_len,
    const uint8_t *scope_bytes, size_t scope_len,
    const uint8_t *home_bytes, size_t home_len,
    int32_t is_everywhere,
    int32_t match_mode,
    int32_t kind_filter,
    int32_t date_filter,
    int32_t size_filter,
    int32_t show_hidden
) {
    @autoreleasepool {
        if (!g_search_inited) (void)cp_search_init();
        atomic_store(&g_search_gen, gen);

        NSString *query = [search_nsstr(query_bytes, query_len) copy];
        NSString *scope = [search_nsstr(scope_bytes, scope_len) copy];
        NSString *home = [search_nsstr(home_bytes, home_len) copy];

        pthread_mutex_lock(&g_result_lock);
        g_result_gen = gen;
        g_result_gathering = 1;
        g_result_truncated = 0;
        g_result_tsv = nil;
        g_result_dirty = NO;
        pthread_mutex_unlock(&g_result_lock);

        dispatch_async(g_search_queue, ^{
            @autoreleasepool {
                search_stop_active_mdquery_on_queue();
                if (atomic_load(&g_search_gen) != gen) return;

                NSString *qstr = search_build_query_string(query, match_mode, kind_filter, date_filter, size_filter);
                if (qstr == nil || qstr.length == 0 || (is_everywhere == 0 && scope.length == 0)) {
                    pthread_mutex_lock(&g_result_lock);
                    if (atomic_load(&g_search_gen) == gen) {
                        g_result_gen = gen;
                        g_result_gathering = 0;
                        g_result_truncated = 0;
                        g_result_tsv = [NSData data];
                        g_result_dirty = YES;
                    }
                    pthread_mutex_unlock(&g_result_lock);
                    search_signal_wake(SEARCH_WAKE_RESULTS);
                    return;
                }

                atomic_store(&g_protected_denied, search_request_protected_access(home, scope, is_everywhere != 0, search_protected_cache()));
                if (atomic_load(&g_search_gen) != gen) return;

                BOOL emptyQuery = ([query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length == 0);
                CFArrayRef sortAttrs = (emptyQuery || match_mode == SEARCH_MODE_CONTENTS)
                    ? (__bridge CFArrayRef)@[ (__bridge id)kMDItemContentModificationDate ]
                    : NULL;

                MDQueryRef mdq = MDQueryCreate(
                    kCFAllocatorDefault,
                    (__bridge CFStringRef)qstr,
                    search_value_list_attrs(),
                    sortAttrs
                );
                if (mdq == NULL) {
                    pthread_mutex_lock(&g_result_lock);
                    if (atomic_load(&g_search_gen) == gen) {
                        g_result_gen = gen;
                        g_result_gathering = 0;
                        g_result_truncated = 0;
                        g_result_tsv = [NSData data];
                        g_result_dirty = YES;
                    }
                    pthread_mutex_unlock(&g_result_lock);
                    search_signal_wake(SEARCH_WAKE_RESULTS);
                    return;
                }

                if (emptyQuery || match_mode == SEARCH_MODE_CONTENTS) {
                    MDQuerySetSortOptionFlagsForAttribute(
                        mdq,
                        kMDItemContentModificationDate,
                        kMDQueryReverseSortOrderFlag
                    );
                }

                if (is_everywhere != 0 || [scope isEqualToString:@"/"]) {
                    MDQuerySetSearchScope(mdq, (__bridge CFArrayRef)@[ (__bridge id)kMDQueryScopeComputer ], 0);
                } else {
                    MDQuerySetSearchScope(mdq, (__bridge CFArrayRef)@[ scope ], 0);
                }
                MDQuerySetMaxCount(mdq, kSpotlightMaxFetch);
                MDQuerySetBatchingParameters(mdq, (MDQueryBatchingParams){
                    .first_max_num = 50,
                    .first_max_ms = 20,
                    .progress_max_num = 250,
                    .progress_max_ms = 100,
                    .update_max_num = 0,
                    .update_max_ms = 0,
                });
                MDQuerySetDispatchQueue(mdq, g_search_queue);

                g_active_mdq = mdq;
                g_active_mdq_gen = gen;
                g_active_row_cache = [NSMutableDictionary dictionary];
                g_active_query_text = query;
                g_active_scope_dir = scope;
                g_active_home_dir = home;
                g_active_is_everywhere = (is_everywhere != 0);
                g_active_show_hidden = (show_hidden != 0);
                g_active_match_mode = match_mode;

                CFNotificationCenterRef nc = CFNotificationCenterGetLocalCenter();
                CFNotificationCenterAddObserver(
                    nc, &g_active_mdq, search_mdquery_cb,
                    kMDQueryProgressNotification, mdq,
                    CFNotificationSuspensionBehaviorDeliverImmediately
                );
                CFNotificationCenterAddObserver(
                    nc, &g_active_mdq, search_mdquery_cb,
                    kMDQueryDidFinishNotification, mdq,
                    CFNotificationSuspensionBehaviorDeliverImmediately
                );

                // One-shot query: it is stopped at kMDQueryDidFinishNotification, so no live updates.
                Boolean ok = MDQueryExecute(mdq, 0);
                if (!ok) {
                    search_stop_active_mdquery_on_queue();
                    pthread_mutex_lock(&g_result_lock);
                    if (atomic_load(&g_search_gen) == gen) {
                        g_result_gen = gen;
                        g_result_gathering = 0;
                        g_result_truncated = 0;
                        g_result_tsv = [NSData data];
                        g_result_dirty = YES;
                    }
                    pthread_mutex_unlock(&g_result_lock);
                    search_signal_wake(SEARCH_WAKE_RESULTS);
                }
            }
        });
        return 1;
    }
}

// Polls the latest Spotlight snapshot.
// Returns:
//   > 0 : byte length written to out_buf (TSV rows)
//   -1  : snapshot ready with 0 rows (e.g. finished empty)
//    0  : no new update since last poll
int32_t cp_search_poll(
    uint64_t *out_gen,
    int32_t  *out_gathering,
    int32_t  *out_truncated,
    uint8_t  *out_buf,
    size_t    out_cap
) {
    if (out_gen == NULL || out_gathering == NULL || out_truncated == NULL || out_buf == NULL || out_cap == 0) {
        return 0;
    }
    pthread_mutex_lock(&g_result_lock);
    if (!g_result_dirty) {
        pthread_mutex_unlock(&g_result_lock);
        return 0;
    }
    uint64_t cur_gen = atomic_load(&g_search_gen);
    if (g_result_gen != cur_gen) {
        g_result_dirty = NO;
        pthread_mutex_unlock(&g_result_lock);
        return 0;
    }
    *out_gen = g_result_gen;
    *out_gathering = g_result_gathering;
    *out_truncated = g_result_truncated;
    g_result_dirty = NO;

    NSData *data = g_result_tsv;
    g_result_tsv = nil;
    if (data == nil || data.length == 0) {
        pthread_mutex_unlock(&g_result_lock);
        return -1;
    }
    size_t len = MIN(data.length, out_cap);
    if (data.length > out_cap) {
        const uint8_t *ptr = (const uint8_t *)data.bytes;
        while (len > 0 && ptr[len - 1u] != '\n') len--;
        *out_truncated = 1;
    }
    if (len == 0) {
        pthread_mutex_unlock(&g_result_lock);
        return -1;
    }
    memcpy(out_buf, data.bytes, len);
    pthread_mutex_unlock(&g_result_lock);
    return (int32_t)len;
}

int32_t cp_search_tag_cancel(uint64_t new_gen) {
    if (!g_search_inited) (void)cp_search_init();
    atomic_store(&g_tag_gen_atomic, new_gen);
    pthread_mutex_lock(&g_tag_lock);
    g_tag_gen = new_gen;
    g_tag_gathering = 0;
    g_tag_truncated = 0;
    g_tag_tsv = nil;
    g_tag_dirty = NO;
    pthread_mutex_unlock(&g_tag_lock);

    dispatch_async(g_search_queue, ^{
        @autoreleasepool {
            search_stop_active_tag_mdquery_on_queue();
        }
    });
    return 1;
}

int32_t cp_search_tag_start(
    uint64_t gen,
    const uint8_t *tag_bytes, size_t tag_len,
    const uint8_t *home_bytes, size_t home_len,
    int32_t show_hidden
) {
    @autoreleasepool {
        if (!g_search_inited) (void)cp_search_init();
        atomic_store(&g_tag_gen_atomic, gen);

        NSString *tag = [[search_nsstr(tag_bytes, tag_len) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] copy];
        NSString *home = [search_nsstr(home_bytes, home_len) copy];

        pthread_mutex_lock(&g_tag_lock);
        g_tag_gen = gen;
        g_tag_gathering = 1;
        g_tag_truncated = 0;
        g_tag_tsv = nil;
        g_tag_dirty = NO;
        pthread_mutex_unlock(&g_tag_lock);

        dispatch_async(g_search_queue, ^{
            @autoreleasepool {
                search_stop_active_tag_mdquery_on_queue();
                if (atomic_load(&g_tag_gen_atomic) != gen) return;

                if (tag.length == 0) {
                    pthread_mutex_lock(&g_tag_lock);
                    if (atomic_load(&g_tag_gen_atomic) == gen) {
                        g_tag_gen = gen;
                        g_tag_gathering = 0;
                        g_tag_truncated = 0;
                        g_tag_tsv = [NSData data];
                        g_tag_dirty = YES;
                    }
                    pthread_mutex_unlock(&g_tag_lock);
                    search_signal_wake(SEARCH_WAKE_TAGS);
                    return;
                }

                (void)search_request_protected_access(home, @"/", YES, search_protected_cache());
                if (atomic_load(&g_tag_gen_atomic) != gen) return;

                NSString *esc = search_escape_md_token(tag);
                NSString *qstr = [NSString stringWithFormat:@"(kMDItemUserTags == \"%@\"cd)", esc];
                CFArrayRef sortAttrs = (__bridge CFArrayRef)@[ (__bridge id)kMDItemContentModificationDate ];

                MDQueryRef mdq = MDQueryCreate(
                    kCFAllocatorDefault,
                    (__bridge CFStringRef)qstr,
                    NULL,
                    sortAttrs
                );
                if (mdq == NULL) {
                    pthread_mutex_lock(&g_tag_lock);
                    if (atomic_load(&g_tag_gen_atomic) == gen) {
                        g_tag_gen = gen;
                        g_tag_gathering = 0;
                        g_tag_truncated = 0;
                        g_tag_tsv = [NSData data];
                        g_tag_dirty = YES;
                    }
                    pthread_mutex_unlock(&g_tag_lock);
                    search_signal_wake(SEARCH_WAKE_TAGS);
                    return;
                }

                MDQuerySetSortOptionFlagsForAttribute(
                    mdq,
                    kMDItemContentModificationDate,
                    kMDQueryReverseSortOrderFlag
                );
                MDQuerySetSearchScope(mdq, (__bridge CFArrayRef)@[ (__bridge id)kMDQueryScopeComputer ], 0);
                MDQuerySetMaxCount(mdq, kSpotlightMaxFetch);
                MDQuerySetBatchingParameters(mdq, (MDQueryBatchingParams){
                    .first_max_num = 50,
                    .first_max_ms = 60,
                    .progress_max_num = 100,
                    .progress_max_ms = 120,
                    .update_max_num = 0,
                    .update_max_ms = 0,
                });
                MDQuerySetDispatchQueue(mdq, g_search_queue);

                g_active_tag_mdq = mdq;
                g_active_tag_mdq_gen = gen;
                g_active_tag_name = tag;
                g_active_tag_home = home;
                g_active_tag_show_hidden = (show_hidden != 0);

                CFNotificationCenterRef nc = CFNotificationCenterGetLocalCenter();
                CFNotificationCenterAddObserver(
                    nc, &g_active_tag_mdq, search_tag_mdquery_cb,
                    kMDQueryProgressNotification, mdq,
                    CFNotificationSuspensionBehaviorDeliverImmediately
                );
                CFNotificationCenterAddObserver(
                    nc, &g_active_tag_mdq, search_tag_mdquery_cb,
                    kMDQueryDidFinishNotification, mdq,
                    CFNotificationSuspensionBehaviorDeliverImmediately
                );

                Boolean ok = MDQueryExecute(mdq, (CFOptionFlags)kMDQueryWantsUpdates);
                if (!ok) {
                    search_stop_active_tag_mdquery_on_queue();
                    pthread_mutex_lock(&g_tag_lock);
                    if (atomic_load(&g_tag_gen_atomic) == gen) {
                        g_tag_gen = gen;
                        g_tag_gathering = 0;
                        g_tag_truncated = 0;
                        g_tag_tsv = [NSData data];
                        g_tag_dirty = YES;
                    }
                    pthread_mutex_unlock(&g_tag_lock);
                    search_signal_wake(SEARCH_WAKE_TAGS);
                }
            }
        });
        return 1;
    }
}

int32_t cp_search_tag_poll(
    uint64_t *out_gen,
    int32_t  *out_gathering,
    int32_t  *out_truncated,
    uint8_t  *out_buf,
    size_t    out_cap
) {
    if (out_gen == NULL || out_gathering == NULL || out_truncated == NULL || out_buf == NULL || out_cap == 0) {
        return 0;
    }
    pthread_mutex_lock(&g_tag_lock);
    if (!g_tag_dirty) {
        pthread_mutex_unlock(&g_tag_lock);
        return 0;
    }
    uint64_t cur_gen = atomic_load(&g_tag_gen_atomic);
    if (g_tag_gen != cur_gen) {
        g_tag_dirty = NO;
        pthread_mutex_unlock(&g_tag_lock);
        return 0;
    }
    *out_gen = g_tag_gen;
    *out_gathering = g_tag_gathering;
    *out_truncated = g_tag_truncated;
    g_tag_dirty = NO;

    NSData *data = g_tag_tsv;
    g_tag_tsv = nil;
    if (data == nil || data.length == 0) {
        pthread_mutex_unlock(&g_tag_lock);
        return -1;
    }
    size_t len = MIN(data.length, out_cap);
    if (data.length > out_cap) {
        const uint8_t *ptr = (const uint8_t *)data.bytes;
        while (len > 0 && ptr[len - 1u] != '\n') len--;
        *out_truncated = 1;
    }
    if (len == 0) {
        pthread_mutex_unlock(&g_tag_lock);
        return -1;
    }
    memcpy(out_buf, data.bytes, len);
    pthread_mutex_unlock(&g_tag_lock);
    return (int32_t)len;
}

int32_t cp_search_is_screenshot(const uint8_t *path_bytes, size_t path_len) {
    @autoreleasepool {
        NSString *path = search_nsstr(path_bytes, path_len);
        if (path.length == 0) return 0;
        const char *cpath = [path fileSystemRepresentation];
        if (cpath == NULL) return 0;
        ssize_t sz = getxattr(cpath, "com.apple.metadata:kMDItemIsScreenCapture", NULL, 0, 0, XATTR_NOFOLLOW);
        return (sz > 0) ? 1 : 0;
    }
}

uint64_t cp_search_video_duration(const uint8_t *path_bytes, size_t path_len) {
    @autoreleasepool {
        NSString *path = search_nsstr(path_bytes, path_len);
        if (path.length == 0) return 0u;
        const char *cpath = [path fileSystemRepresentation];
        if (!search_is_local_non_dataless(cpath, NULL)) return 0u;
        MDItemRef item = MDItemCreate(kCFAllocatorDefault, (__bridge CFStringRef)path);
        if (item == NULL) return 0u;
        NSNumber *dur = CFBridgingRelease(MDItemCopyAttribute(item, kMDItemDurationSeconds));
        CFRelease(item);
        if (dur == nil) return 0u;
        double ds = [dur doubleValue];
        if (!isfinite(ds) || ds <= 0.0) return 0u;
        uint64_t sec = (uint64_t)llround(ds);
        return (sec == 0u) ? 1u : sec;
    }
}
