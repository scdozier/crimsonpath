#import <Foundation/Foundation.h>
#include <assert.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/xattr.h>
#include <unistd.h>

static char fixture[PATH_MAX];
static const char modern[] = "com.apple.metadata:_kMDItemUserTags";
static const char legacy[] = "com.apple.FinderInfo";
static struct {
    BOOL finder_unsupported;
    int finder_write_errno;
    BOOL modern_unreadable;
    BOOL rollback_fails;
    BOOL finder_write_failed;
} fault;

static ssize_t test_getxattr(const char *path, const char *name, void *data, size_t size, uint32_t pos, int flags) {
    if (strcmp(path, fixture) == 0) {
        if (fault.finder_unsupported && strcmp(name, legacy) == 0) { errno = ENOTSUP; return -1; }
        if (fault.modern_unreadable && strcmp(name, modern) == 0) { errno = EIO; return -1; }
    }
    return getxattr(path, name, data, size, pos, flags);
}

static BOOL reject_write(const char *path, const char *name) {
    if (strcmp(path, fixture) != 0) return NO;
    if (fault.finder_write_errno != 0 && strcmp(name, legacy) == 0) {
        fault.finder_write_failed = YES;
        errno = fault.finder_write_errno;
        return YES;
    }
    if (fault.rollback_fails && fault.finder_write_failed && strcmp(name, modern) == 0) {
        errno = EIO;
        return YES;
    }
    return NO;
}

static int test_setxattr(const char *path, const char *name, const void *data, size_t size, uint32_t pos, int flags) {
    return reject_write(path, name) ? -1 : setxattr(path, name, data, size, pos, flags);
}

static int test_removexattr(const char *path, const char *name, int flags) {
    return reject_write(path, name) ? -1 : removexattr(path, name, flags);
}

// Substitute calls only in this translation of the tag writer, not in libc or the app.
#define getxattr test_getxattr
#define setxattr test_setxattr
#define removexattr test_removexattr
#include "../apps/crimsonpath/csrc/cp_tags.m"
#undef getxattr
#undef setxattr
#undef removexattr
#include "../apps/crimsonpath/csrc/cp_getinfo.m"

int32_t cp_macos_set_tags(const uint8_t *path, size_t len, const uint8_t *tags, size_t tags_len);

static void expect_xattr(const char *name, const void *expected, size_t size) {
    uint8_t buf[1024];
    ssize_t got = getxattr(fixture, name, buf, sizeof(buf), 0, XATTR_NOFOLLOW);
    if (expected == NULL) {
        assert(got == -1 && errno == ENOATTR);
    } else {
        assert(got == (ssize_t)size && memcmp(buf, expected, size) == 0);
    }
}

int main(void) {
    @autoreleasepool {
        const char *tmpdir = getenv("TMPDIR");
        assert(tmpdir != NULL);
        int len = snprintf(fixture, sizeof(fixture), "%s/cp2test-native-tags.XXXXXX", tmpdir);
        assert(len > 0 && len < (int)sizeof(fixture));
        int fd = mkstemp(fixture);
        assert(fd >= 0 && close(fd) == 0);
        NSString *path = [NSString stringWithUTF8String:fixture];
        const uint8_t *pb = (const uint8_t *)fixture;
        size_t n = strlen(fixture);
        const uint8_t red[] = "Red";
        const uint8_t blue_name[] = "Blue";
        const uint8_t blue[] = "Blue\t4\n";
        uint8_t finder[32] = { 0 };
        finder[9] = 0x0c;
        assert(setxattr(fixture, legacy, finder, sizeof(finder), 0, XATTR_NOFOLLOW) == 0);
        NSData *xml = [NSPropertyListSerialization dataWithPropertyList:@[@"Red\n6"] format:NSPropertyListXMLFormat_v1_0 options:0 error:NULL];
        assert(setxattr(fixture, modern, xml.bytes, xml.length, 0, XATTR_NOFOLLOW) == 0);

        fault.finder_write_errno = EIO;
        assert(cp_tags_apply_op(pb, n, NULL, 0, red, sizeof(red) - 1) == CP_TAGS_ERR_FINDERINFO);
        assert(fault.finder_write_failed);
        expect_xattr(modern, xml.bytes, xml.length);
        expect_xattr(legacy, finder, sizeof(finder));

        // A failed replacement restores the exact original bytes for both parallel writers.
        assert(getinfo_write_tags(path, @[@{ @"name": @"Blue", @"color": @4 }]) == CP_TAGS_ERR_FINDERINFO);
        expect_xattr(modern, xml.bytes, xml.length);
        assert(cp_macos_set_tags(pb, n, blue_name, sizeof(blue_name) - 1) == CP_TAGS_ERR_FINDERINFO);
        expect_xattr(modern, xml.bytes, xml.length);
        expect_xattr(legacy, finder, sizeof(finder));

        // ENOTSUP on an existing label write is a failure, not the unsupported-volume fallback.
        fault.finder_write_errno = ENOTSUP;
        assert(cp_tags_write_raw(pb, n, blue, sizeof(blue) - 1) == CP_TAGS_ERR_FINDERINFO);
        expect_xattr(modern, xml.bytes, xml.length);
        fault.finder_write_errno = EIO;

        assert(removexattr(fixture, modern, XATTR_NOFOLLOW) == 0);
        assert(cp_tags_write_raw(pb, n, blue, sizeof(blue) - 1) == CP_TAGS_ERR_FINDERINFO);
        expect_xattr(modern, NULL, 0);
        assert(setxattr(fixture, modern, "", 0, 0, XATTR_NOFOLLOW) == 0);
        assert(cp_tags_write_raw(pb, n, blue, sizeof(blue) - 1) == CP_TAGS_ERR_FINDERINFO);
        expect_xattr(modern, "", 0);
        expect_xattr(legacy, finder, sizeof(finder));

        fault.rollback_fails = YES;
        fault.finder_write_failed = NO;
        assert(cp_tags_write_raw(pb, n, blue, sizeof(blue) - 1) == CP_TAGS_ERR_ROLLBACK);
        assert(([getinfo_read_tags(path) isEqualToArray:@[@{ @"name": @"Blue", @"color": @4 }]]));
        expect_xattr(legacy, finder, sizeof(finder));

        memset(&fault, 0, sizeof(fault));
        fault.modern_unreadable = YES;
        uint8_t readback[64];
        assert(cp_tags_read_raw(pb, n, readback, sizeof(readback)) == CP_TAGS_ERR_READ);
        assert(getinfo_read_tags(path) == nil);
        assert(cp_tags_write_raw(pb, n, NULL, 0) == CP_TAGS_ERR_READ);
        fault.modern_unreadable = NO;
        assert(cp_tags_read_raw(pb, n, readback, sizeof(readback)) == sizeof(blue) - 1);
        assert(memcmp(readback, blue, sizeof(blue) - 1) == 0);

        assert(removexattr(fixture, legacy, XATTR_NOFOLLOW) == 0);
        fault.finder_unsupported = YES;
        assert(cp_macos_set_tags(pb, n, red, sizeof(red) - 1) == 1);
        assert(([getinfo_read_tags(path) isEqualToArray:@[@{ @"name": @"Red", @"color": @6 }]]));
        expect_xattr(legacy, NULL, 0);
        assert(getinfo_write_tags(path, @[]) == 1);
        expect_xattr(modern, NULL, 0);
        fault.finder_unsupported = NO;
        fault.finder_write_errno = ENOTSUP;
        assert(cp_tags_write_raw(pb, n, blue, sizeof(blue) - 1) == 1);
        expect_xattr(legacy, NULL, 0);
        assert(cp_tags_read_raw(pb, n, readback, sizeof(readback)) == sizeof(blue) - 1);

        assert(unlink(fixture) == 0);
        puts("native tag write checks passed");
    }
    return 0;
}
