#import "cp_update_security.h"
#include <limits.h>

static BOOL cp_wait_for_exit(pid_t parent, NSString *socket) {
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 30;
    do {
        struct stat st;
        BOOL exited = kill(parent, 0) == -1 && errno == ESRCH;
        if (exited && (!socket.length || (lstat(socket.fileSystemRepresentation, &st) == -1 && errno == ENOENT))) return YES;
        usleep(100000);
    } while (NSProcessInfo.processInfo.systemUptime < deadline);
    return NO;
}

static BOOL cp_other_instance(NSString *target) {
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        if (!app.terminated && [app.bundleURL.path.stringByResolvingSymlinksInPath isEqualToString:target]) return YES;
    }
    return NO;
}

static BOOL cp_valid_replacement(NSString *target, NSString *staged) {
    NSString *stage = staged.stringByDeletingLastPathComponent;
    struct stat stageStat, stagedStat, targetStat;
    if (![target isEqualToString:target.stringByResolvingSymlinksInPath] ||
        ![stage.stringByDeletingLastPathComponent isEqualToString:target.stringByDeletingLastPathComponent] ||
        ![stage.lastPathComponent hasPrefix:@".crimsonpath-update."] ||
        ![staged.lastPathComponent isEqualToString:@"CrimsonPath.app"] ||
        !cp_directory(stage, &stageStat) || stageStat.st_uid != geteuid() || (stageStat.st_mode & 0777) != 0700 ||
        !cp_directory(staged, &stagedStat) || !cp_directory(target, &targetStat) ||
        stagedStat.st_dev != targetStat.st_dev || !cp_target_writable(target)) return NO;
    NSDictionary *old = cp_bundle_info(target), *next = cp_bundle_info(staged);
    NSString *version = cp_string(next[@"CFBundleShortVersionString"]);
    if (![old[@"CFBundleIdentifier"] isEqual:CPBundleID] ||
        !cp_newer_version(version, cp_string(old[@"CFBundleShortVersionString"]))) return NO;
    NSString *team = cp_bundle_team(target);
    return team && cp_verify_app(staged, version, team);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 6) return 2;
        char *end = NULL;
        errno = 0;
        long pid = strtol(argv[1], &end, 10);
        if (errno || *end || pid <= 1 || pid > INT_MAX || pid == getpid()) return 2;
        NSString *staged = @(argv[2]), *target = @(argv[3]), *profile = @(argv[4]), *socket = @(argv[5]);
        if (![staged isAbsolutePath] || ![target isAbsolutePath] || !profile || !socket) return 2;
        if (!cp_wait_for_exit((pid_t)pid, socket) || !cp_valid_replacement(target, staged) || cp_other_instance(target)) {
            NSLog(@"CrimsonPath update refused: the app is still running or the replacement could not be validated.");
            return 1;
        }
        BOOL installed = cp_replace(target, staged, ^BOOL {
            NSMutableArray *args = [@[@"-n", target] mutableCopy];
            if (profile.length) {
                NSString *absolute = profile.isAbsolutePath ? profile :
                    [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:profile];
                [args addObjectsFromArray:@[@"--args", @"--profile-dir", absolute]];
            }
            return cp_run(@"/usr/bin/open", args);
        });
        if (!installed) {
            NSLog(@"CrimsonPath update did not complete. Staging preserved at %@", staged);
            return 1;
        }
        cp_remove(staged.stringByDeletingLastPathComponent);
        return 0;
    }
}
