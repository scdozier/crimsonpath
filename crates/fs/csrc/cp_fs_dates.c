#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <limits.h>
#include <sys/stat.h>

#if defined(__APPLE__)
#include <sys/attr.h>
#include <unistd.h>
#endif

static int64_t timespec_to_ns(struct timespec ts) {
    if (ts.tv_sec <= 0 && ts.tv_nsec <= 0) {
        return 0;
    }
    if (ts.tv_sec < 0) {
        return 0;
    }
    if (ts.tv_sec > (INT64_MAX - 999999999LL) / 1000000000LL) {
        return INT64_MAX;
    }
    int64_t nsec = (ts.tv_nsec > 0) ? (int64_t)ts.tv_nsec : 0;
    return (int64_t)ts.tv_sec * 1000000000LL + nsec;
}

// Reads real filesystem creation (birth) time and directory-added time without
// ever opening or downloading file contents (uses getattrlist / lstat only).
int32_t cp_fs_file_dates(
    const uint8_t *path_bytes,
    size_t         path_len,
    int32_t        follow,
    int64_t       *out_created_ns,
    int64_t       *out_added_ns
) {
    if (out_created_ns != NULL) *out_created_ns = 0;
    if (out_added_ns != NULL) *out_added_ns = 0;
    if (path_bytes == NULL || path_len == 0 || path_len >= PATH_MAX) {
        return 0;
    }
    char cpath[PATH_MAX];
    memcpy(cpath, path_bytes, path_len);
    cpath[path_len] = '\0';

    int64_t created_ns = 0;
    int64_t added_ns = 0;

#if defined(__APPLE__)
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
            created_ns = timespec_to_ns(ts);
            cursor += sizeof(struct timespec);
        }
        if ((abuf.returned.commonattr & ATTR_CMN_ADDEDTIME) != 0 && cursor + sizeof(struct timespec) <= end) {
            struct timespec ts;
            memcpy(&ts, cursor, sizeof(ts));
            added_ns = timespec_to_ns(ts);
            cursor += sizeof(struct timespec);
        }
    }

    if (created_ns == 0) {
        struct stat st;
        int rc = follow ? stat(cpath, &st) : lstat(cpath, &st);
        if (rc == 0) {
            created_ns = timespec_to_ns(st.st_birthtimespec);
        }
    }
#endif

    if (out_created_ns != NULL) *out_created_ns = created_ns;
    if (out_added_ns != NULL) *out_added_ns = added_ns;
    return (created_ns != 0 || added_ns != 0) ? 1 : 0;
}
