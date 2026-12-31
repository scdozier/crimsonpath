// Pictures for the Markdown preview: local files and https images, decoded with ImageIO,
// or NSImage for SVG. Called on the main thread; downloads finish on a background queue.
#import <AppKit/AppKit.h>
#import <ImageIO/ImageIO.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef SF_DATALESS
#define SF_DATALESS 0x40000000
#endif

extern void cp_macos_enqueue_md_wake(void);

static const NSUInteger kMdMaxBytes = 24 * 1024 * 1024;
static const NSUInteger kMdMaxAnims = 64;

static NSCache<NSString *, NSData *> *g_md_web;
static NSMutableDictionary<NSString *, NSMutableData *> *g_md_pending;
static NSMutableSet<NSString *> *g_md_failed;
static NSString *g_md_last_src = nil;
static CGImageRef g_md_last_img = NULL;

@interface CpMdAnim : NSObject {
@public
    uint32_t w, h;
    BOOL running;
    int unread;
    id frame; // CGImageRef
}
@end

@implementation CpMdAnim
@end

// Animated GIF and APNG pictures, by source.
static NSMutableDictionary<NSString *, CpMdAnim *> *g_md_anims;

static BOOL md_url_is_safe(NSURL *url) {
    if (url == nil) return NO;
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"https"]) return NO;
    NSString *host = url.host.lowercaseString;
    if (host.length == 0) return NO;
    if ([host hasPrefix:@"["] && [host hasSuffix:@"]"] && host.length > 2) {
        host = [host substringWithRange:NSMakeRange(1, host.length - 2)];
    }
    if ([host isEqualToString:@"localhost"] || [host hasSuffix:@".localhost"]
        || [host hasSuffix:@".local"] || [host hasSuffix:@".internal"]) {
        return NO;
    }
    struct in_addr v4;
    if (inet_pton(AF_INET, host.UTF8String, &v4) == 1) {
        uint32_t ip = ntohl(v4.s_addr);
        if ((ip & 0xFF000000u) == 0x7F000000u) return NO; // 127.0.0.0/8 loopback
        if ((ip & 0xFF000000u) == 0x0A000000u) return NO; // 10.0.0.0/8
        if ((ip & 0xFFF00000u) == 0xAC100000u) return NO; // 172.16.0.0/12
        if ((ip & 0xFFFF0000u) == 0xC0A80000u) return NO; // 192.168.0.0/16
        if ((ip & 0xFFFF0000u) == 0xA9FE0000u) return NO; // 169.254.0.0/16 link-local / metadata
        if ((ip & 0xFF000000u) == 0x00000000u) return NO; // 0.0.0.0/8
        if ((ip & 0xFFC00000u) == 0x64400000u) return NO; // 100.64.0.0/10 CGNAT
    }
    struct in6_addr v6;
    if (inet_pton(AF_INET6, host.UTF8String, &v6) == 1) {
        const uint8_t *b = v6.s6_addr;
        BOOL isLoopback = YES;
        for (int i = 0; i < 15; i++) {
            if (b[i] != 0) { isLoopback = NO; break; }
        }
        if (isLoopback && (b[15] == 0 || b[15] == 1)) return NO; // :: / ::1
        if ((b[0] & 0xFE) == 0xFC) return NO;                    // fc00::/7 ULA
        if (b[0] == 0xFE && (b[1] & 0xC0) == 0x80) return NO;    // fe80::/10 link-local
    }
    return YES;
}

@interface CpMdDownloads : NSObject <NSURLSessionDataDelegate>
@end

@implementation CpMdDownloads

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    (void)session; (void)task; (void)response;
    completionHandler(md_url_is_safe(request.URL) ? request : nil);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)task
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))handler {
    (void)session; (void)task;
    NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    BOOL ok = status >= 200 && status < 300
        && response.expectedContentLength >= -1
        && response.expectedContentLength <= (long long)kMdMaxBytes;
    handler(ok ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    (void)session;
    @synchronized(g_md_failed) {
        NSMutableData *buffer = g_md_pending[task.taskDescription];
        if (buffer == nil || buffer.length + data.length > kMdMaxBytes) {
            [task cancel];
            return;
        }
        [buffer appendData:data];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session;
    NSString *src = task.taskDescription;
    @synchronized(g_md_failed) {
        NSData *data = g_md_pending[src];
        if (error == nil && data.length > 0) {
            [g_md_web setObject:data forKey:src cost:data.length];
        } else if (src != nil) {
            [g_md_failed addObject:src];
        }
        if (src != nil) {
            [g_md_pending removeObjectForKey:src];
        }
    }
    cp_macos_enqueue_md_wake();
}

@end

static NSURLSession *md_session(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_md_web = [[NSCache alloc] init];
        g_md_web.totalCostLimit = 32 * 1024 * 1024;
        g_md_pending = [NSMutableDictionary dictionary];
        g_md_failed = [NSMutableSet set];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15;
        cfg.timeoutIntervalForResource = 30;
        cfg.HTTPShouldSetCookies = NO;
        cfg.HTTPCookieStorage = nil;
        cfg.URLCache = nil;
        session = [NSURLSession sessionWithConfiguration:cfg delegate:[[CpMdDownloads alloc] init] delegateQueue:nil];
    });
    return session;
}

static NSData *md_read_local_bounded(NSString *src) {
    const char *cpath = src.fileSystemRepresentation;
    if (cpath == NULL || cpath[0] == '\0') return nil;
    int fd = open(cpath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return nil;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)
        || (st.st_flags & SF_DATALESS) != 0
        || st.st_size <= 0 || (uint64_t)st.st_size > (uint64_t)kMdMaxBytes) {
        close(fd);
        return nil;
    }
    NSMutableData *buf = [NSMutableData dataWithCapacity:(NSUInteger)st.st_size];
    uint8_t chunk[65536];
    for (;;) {
        ssize_t n = read(fd, chunk, sizeof(chunk));
        if (n > 0) {
            if (buf.length + (NSUInteger)n > kMdMaxBytes) {
                close(fd);
                return nil;
            }
            [buf appendBytes:chunk length:(NSUInteger)n];
        } else if (n == 0) {
            break;
        } else if (errno == EINTR) {
            continue;
        } else {
            close(fd);
            return nil;
        }
    }
    close(fd);
    return buf.length > 0 ? buf : nil;
}

// The bytes of a picture, or nil with *state 0 (still downloading) or -1 (failed).
static NSData *md_bytes(NSString *src, int32_t *state) {
    NSURLSession *session = md_session();
    *state = -1;
    if (![src hasPrefix:@"https://"]) {
        if ([src containsString:@"://"] || [src hasPrefix:@"data:"]) return nil;
        return md_read_local_bounded(src);
    }
    NSData *hit = [g_md_web objectForKey:src];
    if (hit != nil) return hit;
    NSURL *url = [NSURL URLWithString:src];
    if (!md_url_is_safe(url)) return nil;
    @synchronized(g_md_failed) {
        if ([g_md_failed containsObject:src]) {
            [g_md_failed removeObject:src];
            return nil;
        }
        *state = 0;
        if (g_md_pending[src] != nil) return nil;
        g_md_pending[src] = [NSMutableData data];
    }
    NSURLSessionDataTask *task = [session dataTaskWithURL:url];
    task.taskDescription = src;
    [task resume];
    return nil;
}

static CGImageRef md_decode(NSData *data, uint32_t max_dim, CGSize *natural, BOOL *animated) CF_RETURNS_RETAINED {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (source != NULL) {
        NSString *type = (__bridge NSString *)CGImageSourceGetType(source);
        *animated = CGImageSourceGetCount(source) > 1 &&
            ([type isEqualToString:@"com.compuserve.gif"] || [type isEqualToString:@"public.png"]);
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
        CGFloat pw = [props[(id)kCGImagePropertyPixelWidth] doubleValue];
        CGFloat ph = [props[(id)kCGImagePropertyPixelHeight] doubleValue];
        if ([props[(id)kCGImagePropertyOrientation] intValue] >= 5) {
            CGFloat t = pw; pw = ph; ph = t;
        }
        if (pw >= 1 && ph >= 1) {
            NSDictionary *opts = @{
                (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                (id)kCGImageSourceThumbnailMaxPixelSize: @(MIN((CGFloat)max_dim, MAX(pw, ph))),
            };
            CGImageRef img = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)opts);
            CFRelease(source);
            *natural = CGSizeMake(pw, ph);
            return img;
        }
        CFRelease(source);
    }
    // SVG and other vector images have a size in points but no pixels of their own.
    NSImage *image = [[NSImage alloc] initWithData:data];
    NSSize size = image.size;
    if (image == nil || size.width < 1 || size.height < 1) return NULL;
    CGFloat scale = MIN(2.0, (CGFloat)max_dim / MAX(size.width, size.height));
    NSRect rect = NSMakeRect(0, 0, MAX(1, round(size.width * scale)), MAX(1, round(size.height * scale)));
    CGImageRef img = [image CGImageForProposedRect:&rect context:nil hints:nil];
    if (img == NULL) return NULL;
    *natural = size;
    return CGImageRetain(img);
}

// ImageIO times the frames on the main queue and the app takes the latest one on its next turn.
static void md_animate(NSString *src, CpMdAnim *anim) {
    int32_t state = 0;
    NSData *data = md_bytes(src, &state);
    if (data == nil) return;
    anim->unread = 0;
    anim->running = CGAnimateImageDataWithBlock((__bridge CFDataRef)data, NULL, ^(size_t index, CGImageRef image, bool *stop) {
        (void)index;
        anim->frame = (__bridge id)image;
        // Hidden app: keep time but redraw nothing.
        if (!(NSApp.occlusionState & NSApplicationOcclusionStateVisible)) return;
        // Nobody took the last frames, so the document is closed. Asking again restarts it.
        if (++anim->unread > 10) {
            anim->running = NO;
            anim->frame = nil;
            *stop = true;
            return;
        }
        cp_macos_enqueue_md_wake();
    }) == noErr;
}

void cp_md_trim_caches(int32_t aggressive) {
    if (g_md_anims != nil && (aggressive != 0 || g_md_anims.count > kMdMaxAnims)) {
        [g_md_anims removeAllObjects];
    }
    if (g_md_web != nil) {
        [g_md_web removeAllObjects];
    }
    if (g_md_failed != nil) {
        @synchronized(g_md_failed) {
            [g_md_failed removeAllObjects];
        }
    }
    CGImageRelease(g_md_last_img);
    g_md_last_img = NULL;
    g_md_last_src = nil;
}

int32_t cp_macos_md_trim_caches(int32_t aggressive) {
    @autoreleasepool {
        cp_md_trim_caches(aggressive);
        return 1;
    }
}

// 1: a new frame of an animated picture is ready for md_image_pixels.
int32_t cp_macos_md_anim_next(const uint8_t *src_bytes, size_t src_len, uint32_t *out_w, uint32_t *out_h) {
    @autoreleasepool {
        if (src_bytes == NULL || src_len == 0 || out_w == NULL || out_h == NULL) return 0;
        NSString *src = [[NSString alloc] initWithBytes:src_bytes length:src_len encoding:NSUTF8StringEncoding];
        CpMdAnim *anim = src != nil ? g_md_anims[src] : nil;
        if (anim == nil) return 0;
        if (!anim->running) md_animate(src, anim);
        anim->unread = 0;
        if (anim->frame == nil) return 0;
        CGImageRelease(g_md_last_img);
        g_md_last_img = CGImageRetain((__bridge CGImageRef)anim->frame);
        g_md_last_src = src;
        anim->frame = nil;
        *out_w = anim->w;
        *out_h = anim->h;
        return 1;
    }
}

// 1: ready, 0: downloading (a wake event follows), -1: cannot be shown.
int32_t cp_macos_md_image_info(const uint8_t *src_bytes, size_t src_len, uint32_t max_dim,
                                   uint32_t *out_w, uint32_t *out_h,
                                   uint32_t *out_natural_w, uint32_t *out_natural_h) {
    @autoreleasepool {
        if (src_bytes == NULL || src_len == 0 || max_dim == 0
            || out_w == NULL || out_h == NULL || out_natural_w == NULL || out_natural_h == NULL) {
            return -1;
        }
        NSString *src = [[NSString alloc] initWithBytes:src_bytes length:src_len encoding:NSUTF8StringEncoding];
        if (src.length == 0) return -1;
        int32_t state = -1;
        NSData *data = md_bytes(src, &state);
        if (data == nil) return state;
        CGSize natural = CGSizeZero;
        BOOL animated = NO;
        CGImageRef img = md_decode(data, max_dim, &natural, &animated);
        if (img == NULL) return -1;
        CGImageRelease(g_md_last_img);
        g_md_last_img = img;
        g_md_last_src = src;
        *out_w = (uint32_t)MIN(CGImageGetWidth(img), (size_t)max_dim);
        *out_h = (uint32_t)MIN(CGImageGetHeight(img), (size_t)max_dim);
        *out_natural_w = (uint32_t)MAX(1, round(natural.width));
        *out_natural_h = (uint32_t)MAX(1, round(natural.height));
        if (animated && g_md_anims[src] == nil) {
            if (g_md_anims == nil) g_md_anims = [NSMutableDictionary dictionary];
            if (g_md_anims.count >= kMdMaxAnims) [g_md_anims removeAllObjects];
            CpMdAnim *anim = [[CpMdAnim alloc] init];
            anim->w = *out_w;
            anim->h = *out_h;
            g_md_anims[src] = anim;
        }
        return 1;
    }
}

// Premultiplied sRGB RGBA of the picture last returned by md_image_info or md_anim_next.
int32_t cp_macos_md_image_pixels(const uint8_t *src_bytes, size_t src_len, uint32_t w, uint32_t h,
                                     uint8_t *out_rgba, size_t out_cap) {
    @autoreleasepool {
        if (src_bytes == NULL || src_len == 0 || out_rgba == NULL || w == 0 || h == 0 || w > 16384u || h > 16384u) {
            return -1;
        }
        if ((size_t)w > SIZE_MAX / 4u || (size_t)h > SIZE_MAX / ((size_t)w * 4u)) return -1;
        NSString *src = [[NSString alloc] initWithBytes:src_bytes length:src_len encoding:NSUTF8StringEncoding];
        size_t need = (size_t)w * (size_t)h * 4u;
        if (src == nil || g_md_last_img == NULL || ![src isEqualToString:g_md_last_src]
            || need == 0 || need > out_cap || need > (size_t)INT32_MAX) {
            return -1;
        }
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(out_rgba, w, h, 8, (size_t)w * 4u, cs,
            (CGBitmapInfo)kCGImageAlphaPremultipliedLast | (CGBitmapInfo)kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(cs);
        if (ctx == NULL) return -1;
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), g_md_last_img);
        CGContextRelease(ctx);
        CGImageRelease(g_md_last_img);
        g_md_last_img = NULL;
        g_md_last_src = nil;
        return (int32_t)need;
    }
}

// Native NSOpenPanel for opening Markdown, code, or plain text files in the built-in Editor.
int32_t cp_macos_md_open_file_panel(
    const uint8_t *initial_bytes,
    size_t         initial_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        if (NSApp == nil || out_buf == NULL || out_cap == 0) return -1;
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        [panel setCanChooseFiles:YES];
        [panel setCanChooseDirectories:NO];
        [panel setAllowsMultipleSelection:NO];
        [panel setTitle:@"Open in CrimsonPath Editor"];
        [panel setPrompt:@"Open"];
        if (initial_bytes != NULL && initial_len > 0) {
            NSString *initDir = [[NSString alloc] initWithBytes:initial_bytes length:initial_len encoding:NSUTF8StringEncoding];
            if (initDir != nil && initDir.length > 0) {
                [panel setDirectoryURL:[NSURL fileURLWithPath:initDir]];
            }
        }
        NSModalResponse resp = [panel runModal];
        if (resp != NSModalResponseOK) return 0;
        NSURL *picked = [panel URL];
        if (picked == nil || picked.path.length == 0) return 0;
        NSData *utf8 = [picked.path dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || utf8.length > out_cap) return -2;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

// Native NSSavePanel for Save As… (drafts) and Save Copy as UTF-8… (non-UTF-8 files).
int32_t cp_macos_md_save_file_panel(
    const uint8_t *dir_bytes,
    size_t         dir_len,
    const uint8_t *name_bytes,
    size_t         name_len,
    const uint8_t *title_bytes,
    size_t         title_len,
    uint8_t       *out_buf,
    size_t         out_cap
) {
    @autoreleasepool {
        if (NSApp == nil || out_buf == NULL || out_cap == 0) return -1;
        NSSavePanel *panel = [NSSavePanel savePanel];
        [panel setCanCreateDirectories:YES];
        if (title_bytes != NULL && title_len > 0) {
            NSString *title = [[NSString alloc] initWithBytes:title_bytes length:title_len encoding:NSUTF8StringEncoding];
            if (title != nil && title.length > 0) [panel setTitle:title];
        }
        if (dir_bytes != NULL && dir_len > 0) {
            NSString *dir = [[NSString alloc] initWithBytes:dir_bytes length:dir_len encoding:NSUTF8StringEncoding];
            if (dir != nil && dir.length > 0) [panel setDirectoryURL:[NSURL fileURLWithPath:dir]];
        }
        if (name_bytes != NULL && name_len > 0) {
            NSString *nm = [[NSString alloc] initWithBytes:name_bytes length:name_len encoding:NSUTF8StringEncoding];
            if (nm != nil && nm.length > 0) [panel setNameFieldStringValue:nm];
        }
        NSModalResponse resp = [panel runModal];
        if (resp != NSModalResponseOK) return 0;
        NSURL *picked = [panel URL];
        if (picked == nil || picked.path.length == 0) return 0;
        NSData *utf8 = [picked.path dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || utf8.length > out_cap) return -2;
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}
