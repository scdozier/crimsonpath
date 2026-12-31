#import "cp_updater.h"
#import "cp_update_security.h"
#import <CommonCrypto/CommonDigest.h>
#include <spawn.h>

static NSString *const CPReleaseAPI = @"https://api.github.com/repos/scdozier/crimsonpath/releases/latest";
static NSString *const CPReleases = @"https://github.com/scdozier/crimsonpath/releases";
static NSString *const CPAutoKey = @"AutomaticallyCheckForUpdates";
static NSString *const CPLastCheckKey = @"LastUpdateCheck";

BOOL cp_updater_is_newer(NSString *candidate, NSString *installed) {
    return cp_newer_version(candidate, installed);
}

static NSString *cp_digest(NSString *value) {
    NSString *hex = [value lowercaseString];
    if (hex.length != CC_SHA256_DIGEST_LENGTH * 2 || [hex rangeOfCharacterFromSet:
        [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location != NSNotFound) return nil;
    return hex;
}

NSDictionary *cp_updater_parse_release(NSData *json, NSString *installed) {
    if (!json || !cp_version_parts(installed)) return nil;
    id object = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
    if (![object isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *release = object;
    if (release[@"draft"] != (__bridge id)kCFBooleanFalse || release[@"prerelease"] != (__bridge id)kCFBooleanFalse) return nil;
    NSString *tag = cp_string(release[@"tag_name"]);
    if (![tag hasPrefix:@"v"]) return nil;
    NSString *version = [tag substringFromIndex:1];
    if (!cp_version_parts(version)) return nil;
    if (!cp_newer_version(version, installed)) return @{};
    NSString *page = [CPReleases stringByAppendingFormat:@"/tag/%@", tag];
    if (![page isEqual:release[@"html_url"]]) return nil;
    NSMutableDictionary *result = [@{@"version": version, @"page": page} mutableCopy];
    NSString *name = [NSString stringWithFormat:@"CrimsonPath-%@-macos-arm64.dmg", version];
    id assets = release[@"assets"];
    if (![assets isKindOfClass:NSArray.class]) return result;
    for (id asset in assets) {
        if (![asset isKindOfClass:NSDictionary.class]) continue;
        id assetName = asset[@"name"];
        if (![name isEqual:assetName] && ![@"SHA256SUMS.txt" isEqual:assetName]) continue;
        NSString *url = [CPReleases stringByAppendingFormat:@"/download/%@/%@", tag, assetName];
        if (![url isEqual:asset[@"browser_download_url"]]) continue;
        if ([@"SHA256SUMS.txt" isEqual:assetName]) {
            result[@"sums"] = url;
        } else {
            if (result[@"dmg"]) return nil;
            result[@"dmg"] = url;
            result[@"name"] = name;
            id digest = asset[@"digest"];
            if (digest && digest != NSNull.null) {
                NSString *value = cp_string(digest);
                NSString *hex = [value hasPrefix:@"sha256:"] ? cp_digest([value substringFromIndex:7]) : nil;
                result[@"sha256"] = hex ?: @"";
            }
        }
    }
    return result;
}

BOOL cp_updater_verify_sha256(NSString *path, NSString *expected) {
    expected = cp_digest(expected);
    if (!expected) return NO;
    FILE *file = fopen(path.fileSystemRepresentation, "rb");
    if (!file) return NO;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    unsigned char buffer[65536], digest[CC_SHA256_DIGEST_LENGTH];
    size_t count;
    while ((count = fread(buffer, 1, sizeof(buffer), file)) > 0) CC_SHA256_Update(&ctx, buffer, (CC_LONG)count);
    BOOL ok = !ferror(file);
    fclose(file);
    CC_SHA256_Final(digest, &ctx);
    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (size_t i = 0; i < sizeof(digest); ++i) snprintf(hex + 2 * i, 3, "%02x", digest[i]);
    return ok && [expected isEqualToString:@(hex)];
}

@interface CpUpdateRedirects : NSObject <NSURLSessionTaskDelegate>
@end

@implementation CpUpdateRedirects
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))completionHandler {
    NSURL *url = request.URL;
    NSArray *hosts = @[@"api.github.com", @"github.com", @"release-assets.githubusercontent.com", @"objects.githubusercontent.com", @"github-releases.githubusercontent.com"];
    completionHandler([url.scheme isEqualToString:@"https"] && url.host && [hosts containsObject:url.host] ? request : nil);
}
@end

static int g_pipe[2] = {-1, -1};
static BOOL g_updater_inited;
static NSURLSession *g_session;
static dispatch_queue_t g_worker;
static void (^g_result)(void);
static BOOL g_check_requested, g_manual, g_busy, g_restart, g_stopping;
static NSString *g_target, *g_stage;

static void cp_wake(void) {
    if (g_pipe[1] < 0) return;
    uint8_t byte = 1;
    ssize_t n;
    do { n = write(g_pipe[1], &byte, 1); } while (n < 0 && errno == EINTR);
}

static NSURLSession *cp_ensure_session_locked(void) {
    if (g_session != nil) return g_session;
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.HTTPAdditionalHeaders = @{@"User-Agent": @"CrimsonPath-Updater", @"Accept": @"application/vnd.github+json"};
    config.HTTPShouldSetCookies = NO;
    config.timeoutIntervalForRequest = 30;
    config.timeoutIntervalForResource = 600;
    g_session = [NSURLSession sessionWithConfiguration:config delegate:[CpUpdateRedirects new] delegateQueue:nil];
    return g_session;
}

int32_t cp_updater_init(void) {
    if (g_updater_inited) return g_pipe[0];
    if (pipe(g_pipe) != 0) return -1;
    for (int i = 0; i < 2; ++i) {
        if (fcntl(g_pipe[i], F_SETFL, O_NONBLOCK) != 0 || fcntl(g_pipe[i], F_SETFD, FD_CLOEXEC) != 0) {
            close(g_pipe[0]); close(g_pipe[1]);
            g_pipe[0] = g_pipe[1] = -1;
            return -1;
        }
    }
    g_worker = dispatch_queue_create("com.scdozier.crimsonpath.updater", DISPATCH_QUEUE_SERIAL);
    g_updater_inited = YES;
    return g_pipe[0];
}

BOOL cp_updater_enabled(void) { return g_updater_inited; }
BOOL cp_updater_automatic(void) { return [NSUserDefaults.standardUserDefaults boolForKey:CPAutoKey]; }

void cp_updater_request_check(void) {
    if (!cp_updater_enabled()) return;
    g_check_requested = YES;
    cp_wake();
}

void cp_updater_toggle_automatic(void) {
    if (!cp_updater_enabled()) return;
    [NSUserDefaults.standardUserDefaults setBool:!cp_updater_automatic() forKey:CPAutoKey];
    cp_wake();
}

static void cp_fetch(NSString *url, void (^consume)(NSURL *)) {
    if (!url) return;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    @synchronized (g_worker) {
        if (g_stopping) return;
        NSURLSession *sess = cp_ensure_session_locked();
        NSURLSessionDownloadTask *task = [sess downloadTaskWithURL:[NSURL URLWithString:url]
            completionHandler:^(NSURL *file, NSURLResponse *response, NSError *error) {
                if (!error && file && [(NSHTTPURLResponse *)response statusCode] == 200) consume(file);
                dispatch_semaphore_signal(done);
            }];
        [task resume];
    }
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
}

static NSData *cp_fetch_metadata(NSString *url) {
    __block NSData *data;
    cp_fetch(url, ^(NSURL *file) {
        NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:file error:nil];
        data = [handle readDataUpToLength:2 * 1024 * 1024 + 1 error:nil];
        [handle closeFile];
        if (data.length > 2 * 1024 * 1024) data = nil;
    });
    return data;
}

static void cp_complete(void (^result)(void)) {
    @synchronized (g_worker) { g_result = result; }
    cp_wake();
}

static NSString *cp_running_team(void) {
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:CPBundleID]) return nil;
    SecCodeRef code = NULL;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &code) != errSecSuccess) return nil;
    NSDictionary *info = cp_signing_info(code);
    NSString *team = cp_team(info);
    SecRequirementRef req = cp_developer_requirement(team, YES);
    BOOL valid = req && SecCodeCheckValidity(code, kSecCSDefaultFlags, req) == errSecSuccess;
    if (req) CFRelease(req);
    CFRelease(code);
    return valid ? team : nil;
}

static BOOL cp_prompt(NSString *title, NSString *detail, NSString *action, NSString *cancel) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    alert.informativeText = detail;
    [alert addButtonWithTitle:action];
    if (cancel) [alert addButtonWithTitle:cancel];
    return [alert runModal] == NSAlertFirstButtonReturn;
}

static void cp_offer_restart(void) {
    g_restart = cp_prompt(@"Update ready to install", @"CrimsonPath will quit, install the verified update, and reopen.", @"Install & Restart", @"Later");
}

static NSString *cp_checksum_from_sums(NSData *data, NSString *name) {
    if (!data) return nil;
    NSString *sums = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSString *expected = nil;
    for (NSString *line in [sums componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        if (line.length <= 66) continue;
        NSString *separator = [line substringWithRange:NSMakeRange(64, 2)];
        if (![@"  " isEqual:separator] && ![@" *" isEqual:separator]) continue;
        if (![[line substringFromIndex:66] isEqual:name]) continue;
        if (expected) return nil;
        expected = cp_digest([line substringToIndex:64]);
        if (!expected) return nil;
    }
    return expected;
}

static NSString *cp_stage_release(NSDictionary *release, NSString *target, NSString *team) {
    NSString *digest = release[@"sha256"] ?: cp_checksum_from_sums(cp_fetch_metadata(release[@"sums"]), release[@"name"]);
    if (!cp_digest(digest) || !cp_target_writable(target)) return nil;
    NSString *dir = cp_private_dir(NSTemporaryDirectory(), @"crimsonpath-update");
    if (!dir) return nil;
    NSString *image = [dir stringByAppendingPathComponent:@"update.dmg"];
    NSString *mount = [dir stringByAppendingPathComponent:@"mount"];
    __block BOOL downloaded = NO;
    cp_fetch(release[@"dmg"], ^(NSURL *file) {
        downloaded = [NSFileManager.defaultManager moveItemAtURL:file toURL:[NSURL fileURLWithPath:image] error:nil];
    });
    NSString *stage = nil;
    BOOL safeToRemove = YES;
    if (downloaded && cp_updater_verify_sha256(image, digest) && cp_verify_signature(image, team, NO) &&
        mkdir(mount.fileSystemRepresentation, 0700) == 0) {
        @try {
            if (cp_run(@"/usr/bin/hdiutil", @[@"attach", @"-nobrowse", @"-readonly", @"-noautoopen", @"-mountpoint", mount, image])) {
                NSString *app = [mount stringByAppendingPathComponent:@"CrimsonPath.app"];
                if (cp_verify_app(app, release[@"version"], team) &&
                    cp_run(@"/usr/bin/codesign", @[@"--verify", @"--deep", @"--strict", app]) &&
                    cp_run(@"/usr/sbin/spctl", @[@"-a", @"-t", @"exec", app])) {
                    stage = cp_private_dir(target.stringByDeletingLastPathComponent, @".crimsonpath-update");
                    if (stage) {
                        NSString *copy = [stage stringByAppendingPathComponent:@"CrimsonPath.app"];
                        if (!cp_run(@"/usr/bin/ditto", @[app, copy]) || !cp_verify_app(copy, release[@"version"], team)) {
                            cp_remove(stage);
                            stage = nil;
                        }
                    }
                }
            }
        } @finally {
            // Also try to detach after a partial attach. Never recursively remove a live mount.
            if (!cp_run(@"/usr/bin/hdiutil", @[@"detach", mount])) cp_run(@"/usr/bin/hdiutil", @[@"detach", @"-force", mount]);
            safeToRemove = rmdir(mount.fileSystemRepresentation) == 0 || errno == ENOENT;
            if (!safeToRemove) NSLog(@"CrimsonPath could not clean up update mount at %@", mount);
        }
    }
    if (safeToRemove) cp_remove(dir);
    else { cp_remove(stage); stage = nil; }
    return stage;
}

static void cp_download(NSDictionary *release, NSString *team) {
    g_busy = YES;
    NSString *target = g_target;
    dispatch_async(g_worker, ^{
        g_stage = cp_stage_release(release, target, team);
        cp_complete(^{
            if (g_stage) cp_offer_restart();
            else cp_prompt(@"Update could not be prepared", @"CrimsonPath could not download, verify, or stage the update. Your installed app was not changed.", @"OK", nil);
        });
    });
}

static void cp_show_release(NSDictionary *release, NSString *team) {
    if (!release || !release[@"version"]) {
        if (g_manual) {
            if (release) cp_prompt(@"CrimsonPath is up to date", @"There is no newer stable release on GitHub.", @"OK", nil);
            else cp_prompt(@"Could not check for updates", @"GitHub did not return a usable stable release. Try again later.", @"OK", nil);
        }
        return;
    }
    NSString *title = [NSString stringWithFormat:@"CrimsonPath %@ is available", release[@"version"]];
    BOOL canInstall = team && cp_target_writable(g_target);
    NSString *digest = release[@"sha256"];
    if (canInstall && release[@"dmg"] && (digest ? digest.length > 0 : release[@"sums"] != nil)) {
        if (cp_prompt(title, @"Download and verify the signed update? Nothing will be installed without your approval.", @"Download Update", @"Later")) cp_download(release, team);
    } else {
        NSString *detail = canInstall ? @"This release does not provide a signed update asset with a SHA-256 checksum." :
            @"In-app installation requires a writable Developer ID-signed CrimsonPath bundle. You can download and install a signed release manually.";
        if (cp_prompt(title, detail, @"Open Release Page", @"Later")) {
            [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:release[@"page"]]];
        }
    }
}

static void cp_check(BOOL manual) {
    [NSUserDefaults.standardUserDefaults setDouble:NSDate.date.timeIntervalSince1970 forKey:CPLastCheckKey];
    g_manual = manual;
    g_busy = YES;
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *version = cp_string(bundle.infoDictionary[@"CFBundleShortVersionString"]) ?: @"0.1.2";
    struct stat st;
    NSString *path = bundle.bundlePath;
    g_target = cp_directory(path, &st) ? path.stringByResolvingSymlinksInPath : nil;
    dispatch_async(g_worker, ^{
        NSDictionary *release = cp_updater_parse_release(cp_fetch_metadata(CPReleaseAPI), version);
        NSString *team = release[@"version"] ? cp_running_team() : nil;
        cp_complete(^{ cp_show_release(release, team); });
    });
}

int32_t cp_updater_poll(void) {
    if (!cp_updater_enabled()) return 0;
    char bytes[64];
    while (read(g_pipe[0], bytes, sizeof(bytes)) > 0) {}
    BOOL manual = g_check_requested;
    g_check_requested = NO;
    if (manual && g_busy) g_manual = YES;
    void (^result)(void);
    @synchronized (g_worker) { result = g_result; g_result = nil; }
    if (result) {
        g_busy = NO;
        result();
    } else if (!g_busy) {
        if (g_stage) {
            if (manual) cp_offer_restart();
        } else if (manual || (cp_updater_automatic() && NSDate.date.timeIntervalSince1970 -
                   [NSUserDefaults.standardUserDefaults doubleForKey:CPLastCheckKey] >= 86400)) {
            cp_check(manual);
        }
    }
    BOOL restart = g_restart;
    g_restart = NO;
    return restart;
}

static NSString *cp_path(const uint8_t *bytes, size_t length) {
    if (!length) return @"";
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
}

int32_t cp_updater_finish(int32_t authorized, const uint8_t *socket, size_t socketLen,
                         const uint8_t *profile, size_t profileLen) {
    if (!cp_updater_enabled()) return 0;
    @synchronized (g_worker) {
        g_stopping = YES;
        if (g_session != nil) {
            [g_session invalidateAndCancel];
        }
    }
    dispatch_sync(g_worker, ^{});
    g_result = nil;
    if (authorized && g_stage) {
        NSString *helper = [g_target stringByAppendingPathComponent:@"Contents/Helpers/CrimsonPathUpdater"];
        NSString *staged = [g_stage stringByAppendingPathComponent:@"CrimsonPath.app"];
        NSString *sock = cp_path(socket, socketLen);
        NSString *prof = cp_path(profile, profileLen);
        char pid[32];
        snprintf(pid, sizeof(pid), "%d", getpid());
        char *const argv[] = {(char *)helper.fileSystemRepresentation, pid, (char *)staged.fileSystemRepresentation,
            (char *)g_target.fileSystemRepresentation, (char *)prof.UTF8String,
            (char *)sock.UTF8String, NULL};
        posix_spawnattr_t attr;
        if (sock && prof && posix_spawnattr_init(&attr) == 0) {
            pid_t child;
            extern char **environ;
            int rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
            if (rc == 0) rc = posix_spawn(&child, argv[0], NULL, &attr, argv, environ);
            posix_spawnattr_destroy(&attr);
            if (rc == 0) g_stage = nil;
            else cp_prompt(@"Could not start the update helper", @"Your installed app was not changed.", @"OK", nil);
        }
    }
    cp_remove(g_stage);
    g_stage = nil;
    close(g_pipe[0]); close(g_pipe[1]);
    g_pipe[0] = g_pipe[1] = -1;
    g_session = nil;
    g_worker = nil;
    g_updater_inited = NO;
    return 0;
}

int32_t cp_updater_compare_versions(const uint8_t *a, size_t alen, const uint8_t *b, size_t blen) {
    return cp_updater_is_newer(cp_path(a, alen), cp_path(b, blen));
}

int32_t cp_updater_classify_release(const uint8_t *json, size_t len, const uint8_t *version, size_t versionLen) {
    NSDictionary *release = cp_updater_parse_release([NSData dataWithBytes:json length:len], cp_path(version, versionLen));
    if (!release) return -1;
    if (!release[@"version"]) return 0;
    return release[@"dmg"] ? 2 : 1;
}
