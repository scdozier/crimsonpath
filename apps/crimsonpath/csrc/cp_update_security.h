#import <AppKit/AppKit.h>
#import <Security/Security.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *const CPBundleID = @"com.scdozier.crimsonpath";

static inline NSString *cp_string(id value) {
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static inline NSArray<NSString *> *cp_version_parts(NSString *version) {
    NSArray<NSString *> *parts = [version componentsSeparatedByString:@"."];
    if (parts.count != 3) return nil;
    NSCharacterSet *nonDigits = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
    for (NSString *part in parts) {
        if (!part.length || (part.length > 1 && [part hasPrefix:@"0"]) ||
            [part rangeOfCharacterFromSet:nonDigits].location != NSNotFound) return nil;
    }
    return parts;
}

static inline BOOL cp_newer_version(NSString *candidate, NSString *installed) {
    NSArray<NSString *> *a = cp_version_parts(candidate), *b = cp_version_parts(installed);
    if (!a || !b) return NO;
    for (NSUInteger i = 0; i < 3; ++i) {
        if (a[i].length != b[i].length) return a[i].length > b[i].length;
        NSComparisonResult order = [a[i] compare:b[i] options:NSLiteralSearch];
        if (order != NSOrderedSame) return order == NSOrderedDescending;
    }
    return NO;
}

static inline NSDictionary *cp_bundle_info(NSString *app) {
    return [NSDictionary dictionaryWithContentsOfFile:[app stringByAppendingPathComponent:@"Contents/Info.plist"]];
}

static inline BOOL cp_directory(NSString *path, struct stat *st) {
    return path && lstat(path.fileSystemRepresentation, st) == 0 && S_ISDIR(st->st_mode);
}

static inline BOOL cp_target_writable(NSString *app) {
    struct stat target, parent;
    NSString *dir = app.stringByDeletingLastPathComponent;
    return [app.pathExtension isEqualToString:@"app"] && cp_directory(app, &target) &&
        cp_directory(dir, &parent) && target.st_dev == parent.st_dev &&
        access(dir.fileSystemRepresentation, W_OK | X_OK) == 0 &&
        (!(parent.st_mode & S_ISVTX) || target.st_uid == geteuid() || parent.st_uid == geteuid()) &&
        !(target.st_flags & (UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND));
}

static inline SecRequirementRef cp_developer_requirement(NSString *team, BOOL bundle) {
    if (team.length != 10 || [team rangeOfCharacterFromSet:
        [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"] invertedSet]].location != NSNotFound) return NULL;
    NSString *text = [NSString stringWithFormat:
        @"anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
         " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"%@\"%@",
        team, bundle ? @" and identifier \"com.scdozier.crimsonpath\"" : @""];
    SecRequirementRef requirement = NULL;
    SecRequirementCreateWithString((__bridge CFStringRef)text, kSecCSDefaultFlags, &requirement);
    return requirement;
}

static inline NSDictionary *cp_signing_info(SecStaticCodeRef code) {
    CFDictionaryRef info = NULL;
    if (code) SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info);
    return CFBridgingRelease(info);
}

static inline NSString *cp_team(NSDictionary *info) {
    return cp_string(info[(__bridge NSString *)kSecCodeInfoTeamIdentifier]);
}

static inline BOOL cp_verify_signature(NSString *path, NSString *team, BOOL bundle) {
    if (!path) return NO;
    SecRequirementRef requirement = cp_developer_requirement(team, bundle);
    if (!requirement) return NO;
    SecStaticCodeRef code = NULL;
    OSStatus status = SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path], kSecCSDefaultFlags, &code);
    if (status == errSecSuccess) {
        SecCSFlags flags = kSecCSStrictValidate | kSecCSCheckAllArchitectures;
        if (bundle) flags |= kSecCSCheckNestedCode;
        status = SecStaticCodeCheckValidity(code, flags, requirement);
        CFRelease(code);
    }
    CFRelease(requirement);
    return status == errSecSuccess;
}

static inline NSString *cp_bundle_team(NSString *path) {
    SecStaticCodeRef code = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path], kSecCSDefaultFlags, &code) != errSecSuccess) return nil;
    NSString *team = cp_team(cp_signing_info(code));
    CFRelease(code);
    return cp_verify_signature(path, team, YES) ? team : nil;
}

static inline BOOL cp_arm64_executable(NSString *app, NSDictionary *info) {
    NSString *exe = cp_string(info[@"CFBundleExecutable"]);
    if (![exe isEqualToString:@"CrimsonPath"]) return NO;
    NSString *path = [app stringByAppendingPathComponent:@"Contents/MacOS/CrimsonPath"];
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return NO;
    struct mach_header_64 header;
    ssize_t n = read(fd, &header, sizeof(header));
    close(fd);
    return n == sizeof(header) && header.magic == MH_MAGIC_64 && header.cputype == CPU_TYPE_ARM64 &&
        header.cpusubtype == CPU_SUBTYPE_ARM64_ALL && header.filetype == MH_EXECUTE;
}

static inline BOOL cp_verify_app(NSString *app, NSString *version, NSString *team) {
    struct stat st;
    if (!cp_directory(app, &st)) return NO;
    NSDictionary *info = cp_bundle_info(app);
    return [info[@"CFBundleIdentifier"] isEqual:CPBundleID] &&
        [info[@"CFBundleShortVersionString"] isEqual:version] && cp_arm64_executable(app, info) &&
        cp_verify_signature(app, team, YES);
}

static inline NSString *cp_private_dir(NSString *parent, NSString *prefix) {
    char *path = strdup([[parent stringByAppendingPathComponent:[prefix stringByAppendingString:@".XXXXXXXX"]] fileSystemRepresentation]);
    NSString *dir = mkdtemp(path) ? [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)] : nil;
    free(path);
    return dir;
}

static inline BOOL cp_run(NSString *tool, NSArray<NSString *> *args) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:tool];
    task.arguments = args;
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return NO;
    [task waitUntilExit];
    return task.terminationStatus == 0;
}

static inline void cp_remove(NSString *path) {
    if (path) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
}

// After the exchange, staged is the backup.
static inline BOOL cp_replace(NSString *target, NSString *staged, BOOL (^launch)(void)) {
    if (renamex_np(target.fileSystemRepresentation, staged.fileSystemRepresentation, RENAME_SWAP) != 0) return NO;
    if (launch()) return YES;
    if (renamex_np(target.fileSystemRepresentation, staged.fileSystemRepresentation, RENAME_SWAP) != 0) {
        NSLog(@"CrimsonPath update rollback failed. Previous app remains at %@", staged);
    }
    return NO;
}
