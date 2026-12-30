#include <copyfile.h>
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/xattr.h>

static char *safesave_cstr(const uint8_t *ptr, size_t len) {
    if (ptr == NULL || len == 0 || len > 65536) return NULL;
    char *buf = (char *)malloc(len + 1);
    if (buf == NULL) return NULL;
    memcpy(buf, ptr, len);
    buf[len] = '\0';
    return buf;
}

/// Copies macOS extended attributes (including Finder _kMDItemUserTags, where_froms, quarantine)
/// and ACLs from open source fd onto open staged destination fd via fcopyfile(3).
/// Deliberately omits COPYFILE_STAT so fresh mtime is kept and privileged fchown is avoided;
/// POSIX permission bits (0777) are applied explicitly by the caller via set_file_mode.
/// Falls back to COPYFILE_XATTR alone if ACL copying fails on the target volume.
int32_t cp_safesave_copy_metadata(int32_t src_fd, int32_t dst_fd) {
    if (src_fd < 0 || dst_fd < 0) return -1;
    if (fcopyfile(src_fd, dst_fd, NULL, COPYFILE_XATTR | COPYFILE_ACL) == 0) {
        return 0;
    }
    if (fcopyfile(src_fd, dst_fd, NULL, COPYFILE_XATTR) == 0) {
        return 0;
    }
    return -1;
}

/// Sets an extended attribute on `path` without following a trailing symlink (XATTR_NOFOLLOW).
int32_t cp_safesave_set_xattr(
    const uint8_t *path_ptr, size_t path_len,
    const uint8_t *name_ptr, size_t name_len,
    const uint8_t *val_ptr, size_t val_len
) {
    char *cpath = safesave_cstr(path_ptr, path_len);
    char *cname = safesave_cstr(name_ptr, name_len);
    if (cpath == NULL || cname == NULL) {
        free(cpath);
        free(cname);
        return -1;
    }
    int rc = setxattr(cpath, cname, val_ptr, val_len, 0, XATTR_NOFOLLOW);
    free(cpath);
    free(cname);
    return (rc == 0) ? 0 : -1;
}

/// Reads an extended attribute from `path` without following a trailing symlink (XATTR_NOFOLLOW).
/// Returns byte length copied into `out_ptr`, or -1 if absent/error.
int32_t cp_safesave_get_xattr(
    const uint8_t *path_ptr, size_t path_len,
    const uint8_t *name_ptr, size_t name_len,
    uint8_t *out_ptr, size_t out_cap
) {
    char *cpath = safesave_cstr(path_ptr, path_len);
    char *cname = safesave_cstr(name_ptr, name_len);
    if (cpath == NULL || cname == NULL) {
        free(cpath);
        free(cname);
        return -1;
    }
    ssize_t got = getxattr(cpath, cname, out_ptr, out_cap, 0, XATTR_NOFOLLOW);
    free(cpath);
    free(cname);
    if (got < 0 || got > INT32_MAX) return -1;
    return (int32_t)got;
}
