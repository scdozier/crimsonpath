#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Native macOS Continuity Camera ("Import from iPhone or iPad") bridge.
// AppKit builds and manages the device submenu automatically when an NSMenuItem has
// identifier = NSMenuItemImportFromDeviceIdentifier and a responder in the chain
// implements validRequestorForSendType:returnType: + NSServicesMenuRequestor.

static const NSInteger CP_FILE_MENU_TAG = 88100;
static const NSInteger CP_IMPORT_SEP_TAG = 88189;
static const NSInteger CP_IMPORT_ITEM_TAG = 88190;
static const NSUInteger CP_IMPORT_MAX_QUEUE = 64;

@interface CpImportBatch : NSObject
@property (nonatomic, assign) int32_t cgWid;
@property (nonatomic, copy) NSString *payload;
@end

@implementation CpImportBatch
@end

@interface CpImportResponder : NSResponder <NSServicesMenuRequestor>
@property (nonatomic, assign) int32_t cgWid;
@property (nonatomic, copy) NSString *targetDir;
@property (nonatomic, assign) BOOL writable;
@end

@interface CpImportMenuDelegate : NSObject <NSMenuDelegate>
@end

static int g_import_pipe[2] = {-1, -1};
static pthread_mutex_t g_import_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableArray<CpImportBatch *> *g_import_queue = nil;
static NSMapTable<NSWindow *, CpImportResponder *> *g_window_responders = nil;
static CpImportMenuDelegate *g_import_menu_delegate = nil;
static BOOL g_services_registered = NO;
static BOOL g_metal_import_hooked = NO;
static BOOL g_active_writable = NO;
static NSString *g_active_dir = nil;
static int32_t g_active_cg_wid = 0;

static void import_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) {
        (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    }
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) {
        (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
    }
}

static NSString *import_nsstring(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) {
        return @"";
    }
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s != nil ? s : @"";
}

static BOOL import_dir_is_writable_fs(NSString *dir) {
    if (dir == nil || dir.length == 0) {
        return NO;
    }
    const char *fs = [dir fileSystemRepresentation];
    if (fs == NULL || fs[0] == '\0') {
        return NO;
    }
    struct stat st;
    if (stat(fs, &st) != 0 || !S_ISDIR(st.st_mode)) {
        return NO;
    }
    return access(fs, W_OK | X_OK) == 0;
}

static NSWindow *import_find_window(int32_t cg_wid) {
    if (NSApp == nil) {
        return nil;
    }
    if (cg_wid > 0) {
        for (NSWindow *w in [NSApp windows]) {
            if ((int32_t)[w windowNumber] == cg_wid) {
                return w;
            }
        }
    }
    NSWindow *kw = [NSApp keyWindow];
    if (kw != nil) {
        return kw;
    }
    NSWindow *mw = [NSApp mainWindow];
    if (mw != nil) {
        return mw;
    }
    NSArray<NSWindow *> *wins = [NSApp windows];
    return wins.count > 0 ? wins[0] : nil;
}

static NSView *import_find_metal_view(NSView *v) {
    if (v == nil) {
        return nil;
    }
    if ([NSStringFromClass([v class]) isEqualToString:@"UiMetalView"]) {
        return v;
    }
    for (NSView *sub in v.subviews) {
        NSView *found = import_find_metal_view(sub);
        if (found != nil) {
            return found;
        }
    }
    return nil;
}

static BOOL import_type_is_supported(NSPasteboardType returnType) {
    if (returnType == nil || returnType.length == 0) {
        return NO;
    }
    if ([returnType isEqualToString:NSPasteboardTypePDF] ||
        [returnType isEqualToString:NSPasteboardTypePNG] ||
        [returnType isEqualToString:NSPasteboardTypeTIFF] ||
        [returnType isEqualToString:@"com.adobe.pdf"] ||
        [returnType isEqualToString:@"public.jpeg"] ||
        [returnType isEqualToString:@"public.heic"] ||
        [returnType isEqualToString:@"public.heif"] ||
        [returnType isEqualToString:@"public.image"]) {
        return YES;
    }
    UTType *ut = [UTType typeWithIdentifier:returnType];
    if (ut != nil) {
        if ([ut conformsToType:UTTypePDF] || [ut conformsToType:UTTypeImage]) {
            return YES;
        }
    }
    return [[NSImage imageTypes] containsObject:returnType];
}

static void import_enqueue_paths(NSArray<NSString *> *paths, int32_t cg_wid) {
    if (paths == nil || paths.count == 0) {
        return;
    }
    NSString *joined = [paths componentsJoinedByString:@"\n"];
    CpImportBatch *batch = [[CpImportBatch alloc] init];
    batch.cgWid = cg_wid;
    batch.payload = joined;

    pthread_mutex_lock(&g_import_lock);
    if (g_import_queue == nil) {
        g_import_queue = [NSMutableArray array];
    }
    if (g_import_queue.count >= CP_IMPORT_MAX_QUEUE) {
        [g_import_queue removeObjectAtIndex:0];
    }
    [g_import_queue addObject:batch];
    pthread_mutex_unlock(&g_import_lock);

    if (g_import_pipe[1] >= 0) {
        uint8_t b = 1;
        (void)write(g_import_pipe[1], &b, 1);
    }
}

static NSString *import_write_unique_file(NSString *dir, NSString *stem, NSString *ext, NSData *data) {
    if (dir == nil || dir.length == 0 || data == nil || data.length == 0) {
        return nil;
    }
    NSString *cleanStem = (stem != nil && stem.length > 0) ? stem : @"Photo";
    NSString *cleanExt = (ext != nil && ext.length > 0) ? [ext lowercaseString] : @"jpg";

    for (NSUInteger n = 1; n < 10000; n++) {
        NSString *name = (n == 1)
            ? [NSString stringWithFormat:@"%@.%@", cleanStem, cleanExt]
            : [NSString stringWithFormat:@"%@ %lu.%@", cleanStem, (unsigned long)n, cleanExt];
        NSString *fullPath = [dir stringByAppendingPathComponent:name];
        const char *fs = [fullPath fileSystemRepresentation];
        if (fs == NULL) {
            return nil;
        }
        int fd = open(fs, O_WRONLY | O_CREAT | O_EXCL, 0644);
        if (fd < 0) {
            if (errno == EEXIST) {
                continue;
            }
            return nil;
        }
        const uint8_t *ptr = (const uint8_t *)data.bytes;
        size_t rem = (size_t)data.length;
        BOOL ok = YES;
        while (rem > 0) {
            ssize_t wr = write(fd, ptr, rem);
            if (wr < 0) {
                if (errno == EINTR) {
                    continue;
                }
                ok = NO;
                break;
            }
            ptr += wr;
            rem -= (size_t)wr;
        }
        int close_rc = close(fd);
        if (!ok || close_rc != 0) {
            (void)unlink(fs);
            return nil;
        }
        return fullPath;
    }
    return nil;
}

static void import_classify_ext(NSString *rawExt, NSString **outStem, NSString **outExt) {
    NSString *ext = [[rawExt ?: @"" lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([ext isEqualToString:@"pdf"]) {
        *outStem = @"Scan";
        *outExt = @"pdf";
    } else if ([ext isEqualToString:@"png"]) {
        *outStem = @"Sketch";
        *outExt = @"png";
    } else if ([ext isEqualToString:@"jpeg"] || [ext isEqualToString:@"jpg"]) {
        *outStem = @"Photo";
        *outExt = @"jpg";
    } else if ([ext isEqualToString:@"heic"]) {
        *outStem = @"Photo";
        *outExt = @"heic";
    } else if ([ext isEqualToString:@"heif"]) {
        *outStem = @"Photo";
        *outExt = @"heif";
    } else if ([ext isEqualToString:@"tif"] || [ext isEqualToString:@"tiff"]) {
        *outStem = @"Photo";
        *outExt = @"tiff";
    } else if (ext.length > 0) {
        *outStem = @"Photo";
        *outExt = ext;
    } else {
        *outStem = @"Photo";
        *outExt = @"jpg";
    }
}

static BOOL import_extract_from_types(
    NSArray<NSPasteboardType> *types,
    NSData *(^dataForType)(NSPasteboardType t),
    NSString *(^stringForType)(NSPasteboardType t),
    NSData **outData,
    NSString **outStem,
    NSString **outExt
) {
    if (types == nil || types.count == 0) {
        return NO;
    }

    // 1. Scan Documents (PDF)
    for (NSPasteboardType t in types) {
        if ([t isEqualToString:NSPasteboardTypePDF] || [t isEqualToString:@"com.adobe.pdf"]) {
            NSData *d = dataForType(t);
            if (d != nil && d.length > 0) {
                *outData = d;
                *outStem = @"Scan";
                *outExt = @"pdf";
                return YES;
            }
        }
    }
    for (NSPasteboardType t in types) {
        UTType *ut = [UTType typeWithIdentifier:t];
        if (ut != nil && [ut conformsToType:UTTypePDF]) {
            NSData *d = dataForType(t);
            if (d != nil && d.length > 0) {
                *outData = d;
                *outStem = @"Scan";
                *outExt = @"pdf";
                return YES;
            }
        }
    }

    // 2. Take Photo (JPEG / HEIC / HEIF — keep delivered format)
    NSArray<NSArray<NSString *> *> *photoTypes = @[
        @[ @"public.jpeg", @"jpg" ],
        @[ @"public.heic", @"heic" ],
        @[ @"public.heif", @"heif" ],
    ];
    for (NSArray<NSString *> *spec in photoTypes) {
        NSPasteboardType t = spec[0];
        if ([types containsObject:t]) {
            NSData *d = dataForType(t);
            if (d != nil && d.length > 0) {
                *outData = d;
                *outStem = @"Photo";
                *outExt = spec[1];
                return YES;
            }
        }
    }

    // 3. Add Sketch (PNG)
    for (NSPasteboardType t in types) {
        if ([t isEqualToString:NSPasteboardTypePNG] || [t isEqualToString:@"public.png"]) {
            NSData *d = dataForType(t);
            if (d != nil && d.length > 0) {
                *outData = d;
                *outStem = @"Sketch";
                *outExt = @"png";
                return YES;
            }
        }
    }

    // 4. Photo delivered as TIFF
    for (NSPasteboardType t in types) {
        if ([t isEqualToString:NSPasteboardTypeTIFF] || [t isEqualToString:@"public.tiff"]) {
            NSData *d = dataForType(t);
            if (d != nil && d.length > 0) {
                *outData = d;
                *outStem = @"Photo";
                *outExt = @"tiff";
                return YES;
            }
        }
    }

    // 5. File URL fallback (if Continuity Camera delivered a temporary file URL)
    if (stringForType != nil && [types containsObject:NSPasteboardTypeFileURL]) {
        NSString *urlStr = stringForType(NSPasteboardTypeFileURL);
        if (urlStr != nil && urlStr.length > 0) {
            NSURL *url = [NSURL URLWithString:urlStr];
            if (url != nil && url.isFileURL) {
                NSData *d = [NSData dataWithContentsOfURL:url];
                if (d != nil && d.length > 0) {
                    NSString *stem = nil;
                    NSString *ext = nil;
                    import_classify_ext(url.pathExtension, &stem, &ext);
                    *outData = d;
                    *outStem = stem;
                    *outExt = ext;
                    return YES;
                }
            }
        }
    }

    // 6. Any other image UTType (keep delivered format)
    for (NSPasteboardType t in types) {
        UTType *ut = [UTType typeWithIdentifier:t];
        if (ut != nil && [ut conformsToType:UTTypeImage]) {
            NSData *d = dataForType(t);
            if (d != nil && d.length > 0) {
                NSString *stem = nil;
                NSString *ext = nil;
                import_classify_ext(ut.preferredFilenameExtension, &stem, &ext);
                *outData = d;
                *outStem = stem;
                *outExt = ext;
                return YES;
            }
        }
    }

    return NO;
}

@implementation CpImportResponder

- (nullable id)validRequestorForSendType:(nullable NSPasteboardType)sendType
                             returnType:(nullable NSPasteboardType)returnType {
    if (sendType == nil && self.writable && import_type_is_supported(returnType)) {
        if (import_dir_is_writable_fs(self.targetDir)) {
            return self;
        }
    }
    return [super validRequestorForSendType:sendType returnType:returnType];
}

- (BOOL)readSelectionFromPasteboard:(NSPasteboard *)pboard {
    if (pboard == nil || !self.writable || !import_dir_is_writable_fs(self.targetDir)) {
        return NO;
    }

    NSMutableArray<NSString *> *created = [NSMutableArray array];
    NSArray<NSPasteboardItem *> *items = [pboard pasteboardItems];

    if (items != nil && items.count > 0) {
        for (NSPasteboardItem *item in items) {
            NSData *data = nil;
            NSString *stem = nil;
            NSString *ext = nil;
            BOOL ok = import_extract_from_types(
                [item types],
                ^NSData *(NSPasteboardType t) { return [item dataForType:t]; },
                ^NSString *(NSPasteboardType t) { return [item stringForType:t]; },
                &data,
                &stem,
                &ext
            );
            if (ok && data != nil) {
                NSString *path = import_write_unique_file(self.targetDir, stem, ext, data);
                if (path != nil) {
                    [created addObject:path];
                }
            }
        }
    }

    if (created.count == 0) {
        NSData *data = nil;
        NSString *stem = nil;
        NSString *ext = nil;
        BOOL ok = import_extract_from_types(
            [pboard types],
            ^NSData *(NSPasteboardType t) { return [pboard dataForType:t]; },
            ^NSString *(NSPasteboardType t) { return [pboard stringForType:t]; },
            &data,
            &stem,
            &ext
        );
        if (ok && data != nil) {
            NSString *path = import_write_unique_file(self.targetDir, stem, ext, data);
            if (path != nil) {
                [created addObject:path];
            }
        }
    }

    if (created.count == 0) {
        return NO;
    }

    import_enqueue_paths(created, self.cgWid);
    return YES;
}

@end

static CpImportResponder *import_responder_for_window(NSWindow *win) {
    if (win == nil || g_window_responders == nil) {
        return nil;
    }
    return [g_window_responders objectForKey:win];
}

static id cp_metal_valid_requestor(id self, SEL _cmd, NSPasteboardType sendType, NSPasteboardType returnType) {
    NSView *v = (NSView *)self;
    CpImportResponder *resp = import_responder_for_window(v.window);
    if (resp != nil) {
        id matched = [resp validRequestorForSendType:sendType returnType:returnType];
        if (matched != nil) {
            return matched;
        }
    }
    struct objc_super sup = { self, [v superclass] };
    return ((id (*)(struct objc_super *, SEL, NSPasteboardType, NSPasteboardType))objc_msgSendSuper)(
        &sup, _cmd, sendType, returnType
    );
}

static BOOL cp_metal_read_selection(id self, SEL _cmd, NSPasteboard *pboard) {
    (void)_cmd;
    NSView *v = (NSView *)self;
    CpImportResponder *resp = import_responder_for_window(v.window);
    if (resp != nil) {
        return [resp readSelectionFromPasteboard:pboard];
    }
    return NO;
}

static void import_install_metal_hooks_once(void) {
    if (g_metal_import_hooked) {
        return;
    }
    Class cls = NSClassFromString(@"UiMetalView");
    if (cls == Nil) {
        return;
    }
    // Only add if UiMetalView does not directly implement these selectors (never override existing behavior).
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL hasValid = NO;
    BOOL hasRead = NO;
    for (unsigned int i = 0; i < count; i++) {
        SEL s = method_getName(methods[i]);
        if (s == @selector(validRequestorForSendType:returnType:)) hasValid = YES;
        if (s == @selector(readSelectionFromPasteboard:)) hasRead = YES;
    }
    if (methods != NULL) {
        free(methods);
    }
    if (!hasValid) {
        class_addMethod(cls, @selector(validRequestorForSendType:returnType:), (IMP)cp_metal_valid_requestor, "@@:@@");
    }
    if (!hasRead) {
        class_addMethod(cls, @selector(readSelectionFromPasteboard:), (IMP)cp_metal_read_selection, "B@:@");
    }
    g_metal_import_hooked = YES;
}

static CpImportResponder *import_ensure_responder_for_window(NSWindow *win) {
    if (win == nil) {
        return nil;
    }
    import_install_metal_hooks_once();
    if (g_window_responders == nil) {
        g_window_responders = [NSMapTable weakToStrongObjectsMapTable];
    }
    CpImportResponder *resp = [g_window_responders objectForKey:win];
    if (resp == nil) {
        resp = [[CpImportResponder alloc] init];
        resp.cgWid = (int32_t)win.windowNumber;
        [g_window_responders setObject:resp forKey:win];
    }

    // Insert `resp` into `contentView`'s responder chain right before `win` so all subviews
    // (UiMetalView, CpToolbarView, toolbar buttons) reach it during validRequestor lookup.
    NSView *cv = win.contentView;
    if (cv != nil) {
        BOOL found = NO;
        NSResponder *cur = cv.nextResponder;
        int hops = 0;
        while (cur != nil && hops < 32) {
            if (cur == resp) {
                found = YES;
                break;
            }
            cur = cur.nextResponder;
            hops++;
        }
        if (!found) {
            NSResponder *prevNext = cv.nextResponder ?: (NSResponder *)win;
            if (prevNext != resp) {
                resp.nextResponder = prevNext;
                cv.nextResponder = resp;
            }
        }
    }
    return resp;
}

static NSMenuItem *import_make_menu_item(void) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Import from iPhone or iPad"
                                                  action:NULL
                                           keyEquivalent:@""];
    [item setIdentifier:NSMenuItemImportFromDeviceIdentifier];
    [item setTag:CP_IMPORT_ITEM_TAG];
    NSMenu *sub = [[NSMenu alloc] initWithTitle:@"Import from iPhone or iPad"];
    [item setSubmenu:sub];
    NSImage *sym = [NSImage imageWithSystemSymbolName:@"ipad.and.iphone"
                             accessibilityDescription:@"Import from iPhone or iPad"];
    if (sym != nil) {
        [item setImage:sym];
    }
    return item;
}

static NSMenu *import_find_file_menu(void) {
    if (NSApp == nil || NSApp.mainMenu == nil) {
        return nil;
    }
    NSMenuItem *fileTop = [NSApp.mainMenu itemWithTag:CP_FILE_MENU_TAG];
    if (fileTop != nil && fileTop.submenu != nil) {
        return fileTop.submenu;
    }
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
        if (top.submenu != nil && [top.submenu.title isEqualToString:@"File"]) {
            return top.submenu;
        }
    }
    return nil;
}

static NSMenuItem *import_find_item_in_menu(NSMenu *menu) {
    if (menu == nil) {
        return nil;
    }
    for (NSMenuItem *it in menu.itemArray) {
        if (it.identifier != nil && [it.identifier isEqualToString:NSMenuItemImportFromDeviceIdentifier]) {
            return it;
        }
    }
    return [menu itemWithTag:CP_IMPORT_ITEM_TAG];
}

static void import_update_file_menu_visibility(NSMenu *fileMenu) {
    if (fileMenu == nil) {
        return;
    }
    NSMenuItem *sep = [fileMenu itemWithTag:CP_IMPORT_SEP_TAG];
    NSMenuItem *item = import_find_item_in_menu(fileMenu);
    BOOL hidden = !g_active_writable;
    if (sep != nil) {
        sep.hidden = hidden;
    }
    if (item != nil) {
        item.hidden = hidden;
        item.enabled = !hidden;
    }
}

@implementation CpImportMenuDelegate
- (void)menuNeedsUpdate:(NSMenu *)menu {
    import_update_file_menu_visibility(menu);
}
@end

static void import_register_services_once(void) {
    if (g_services_registered || NSApp == nil) {
        return;
    }
    NSMutableArray<NSPasteboardType> *retTypes = [NSMutableArray arrayWithArray:@[
        NSPasteboardTypePDF,
        @"public.jpeg",
        @"public.heic",
        @"public.heif",
        NSPasteboardTypePNG,
        NSPasteboardTypeTIFF,
        @"public.image",
    ]];
    for (NSPasteboardType t in [NSImage imageTypes]) {
        if (![retTypes containsObject:t]) {
            [retTypes addObject:t];
        }
    }
    [NSApp registerServicesMenuSendTypes:@[] returnTypes:retTypes];
    g_services_registered = YES;
}

// ---------- Exported Bridge Entry Points ----------

int32_t cp_import_init(void) {
    @autoreleasepool {
        if (g_import_pipe[0] < 0) {
            if (pipe(g_import_pipe) == 0) {
                import_set_nonblock_cloexec(g_import_pipe[0]);
                import_set_nonblock_cloexec(g_import_pipe[1]);
            }
        }
        import_register_services_once();
        return g_import_pipe[0];
    }
}

int32_t cp_import_ensure_file_menu(void) {
    @autoreleasepool {
        import_register_services_once();
        NSMenu *fileMenu = import_find_file_menu();
        if (fileMenu == nil) {
            return 0;
        }
        if (g_import_menu_delegate == nil) {
            g_import_menu_delegate = [[CpImportMenuDelegate alloc] init];
        }
        if (fileMenu.delegate == nil) {
            fileMenu.delegate = g_import_menu_delegate;
        }
        if (import_find_item_in_menu(fileMenu) == nil) {
            NSMenuItem *sep = [NSMenuItem separatorItem];
            [sep setTag:CP_IMPORT_SEP_TAG];
            [fileMenu addItem:sep];
            [fileMenu addItem:import_make_menu_item()];
        }
        import_update_file_menu_visibility(fileMenu);
        return 1;
    }
}

void cp_import_append_menu_item(NSMenu *menu) {
    if (menu == nil || !g_active_writable) {
        return;
    }
    import_register_services_once();
    NSWindow *win = import_find_window(g_active_cg_wid);
    if (win != nil) {
        CpImportResponder *resp = import_ensure_responder_for_window(win);
        resp.targetDir = g_active_dir ?: @"";
        resp.writable = g_active_writable;
    }
    if (menu.numberOfItems > 0) {
        [menu addItem:[NSMenuItem separatorItem]];
    }
    [menu addItem:import_make_menu_item()];
}

int32_t cp_import_sync(
    int32_t        cg_wid,
    const uint8_t *dir_bytes,
    size_t         dir_len,
    int32_t        writable
) {
    @autoreleasepool {
        import_register_services_once();
        NSString *dir = import_nsstring(dir_bytes, dir_len);
        BOOL effWritable = (writable != 0) && import_dir_is_writable_fs(dir);

        g_active_cg_wid = cg_wid;
        g_active_dir = [dir copy];
        g_active_writable = effWritable;

        NSWindow *win = import_find_window(cg_wid);
        if (win != nil) {
            CpImportResponder *resp = import_ensure_responder_for_window(win);
            resp.cgWid = (cg_wid > 0) ? cg_wid : (int32_t)win.windowNumber;
            resp.targetDir = dir;
            resp.writable = effWritable;
        }

        (void)cp_import_ensure_file_menu();
        return effWritable ? 1 : 0;
    }
}

int32_t cp_import_dir_writable(const uint8_t *dir_bytes, size_t dir_len) {
    @autoreleasepool {
        NSString *dir = import_nsstring(dir_bytes, dir_len);
        return import_dir_is_writable_fs(dir) ? 1 : 0;
    }
}

int32_t cp_import_popup_menu(int32_t cg_wid, float x, float y) {
    @autoreleasepool {
        if (!g_active_writable) {
            return 0;
        }
        import_register_services_once();
        NSWindow *win = import_find_window(cg_wid);
        if (win == nil || win.contentView == nil) {
            return 0;
        }
        CpImportResponder *resp = import_ensure_responder_for_window(win);
        resp.cgWid = (cg_wid > 0) ? cg_wid : (int32_t)win.windowNumber;
        resp.targetDir = g_active_dir ?: @"";
        resp.writable = g_active_writable;

        NSView *mv = import_find_metal_view(win.contentView);
        if (mv == nil) {
            return 0;
        }
        if (win.firstResponder == nil || win.firstResponder == win) {
            [win makeFirstResponder:mv];
        }
        CGFloat bw = mv.bounds.size.width;
        CGFloat bh = mv.bounds.size.height;
        CGFloat px = (x >= 0.0f) ? (CGFloat)x : MAX(16.0, bw - 266.0);
        CGFloat py = (y >= 0.0f) ? (CGFloat)y : 50.0;
        px = MAX(8.0, MIN(px, MAX(8.0, bw - 180.0)));
        py = MAX(44.0, MIN(py, MAX(44.0, bh - 28.0)));

        // Flush any dismissed Blood overlay / toolbar highlight before modal NSMenu tracking starts.
        [win displayIfNeeded];

        NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Import from iPhone or iPad"];
        [menu addItem:import_make_menu_item()];
        [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(px, py) inView:mv];
        return 1;
    }
}

int32_t cp_import_has_pending(void) {
    if (g_import_pipe[0] >= 0) {
        uint8_t drain[64];
        while (read(g_import_pipe[0], drain, sizeof(drain)) > 0) {
        }
    }
    pthread_mutex_lock(&g_import_lock);
    int32_t has = (g_import_queue != nil && g_import_queue.count > 0) ? 1 : 0;
    pthread_mutex_unlock(&g_import_lock);
    return has;
}

int32_t cp_import_take_imported(uint8_t *out_buf, size_t out_cap, int32_t *out_cg_wid) {
    @autoreleasepool {
        if (g_import_pipe[0] >= 0) {
            uint8_t drain[64];
            while (read(g_import_pipe[0], drain, sizeof(drain)) > 0) {
            }
        }
        CpImportBatch *batch = nil;
        pthread_mutex_lock(&g_import_lock);
        if (g_import_queue != nil && g_import_queue.count > 0) {
            batch = g_import_queue[0];
            [g_import_queue removeObjectAtIndex:0];
        }
        pthread_mutex_unlock(&g_import_lock);

        if (batch == nil) {
            return 0;
        }
        if (out_cg_wid != NULL) {
            *out_cg_wid = batch.cgWid;
        }
        NSData *utf8 = [batch.payload dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || out_buf == NULL || utf8.length > out_cap) {
            return -1;
        }
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

// ---------- Safe QA Inspection & Private-Pasteboard Verification Hooks ----------

static id import_lookup_requestor(int32_t cg_wid, NSPasteboardType returnType) {
    id req = [NSApp validRequestorForSendType:nil returnType:returnType];
    if (req != nil) {
        return req;
    }
    // When the macOS screen is locked, NSApp.keyWindow can be nil; walk the window's real responder chain.
    NSWindow *win = import_find_window(cg_wid);
    if (win == nil) {
        return nil;
    }
    NSResponder *start = win.firstResponder;
    if (start == nil) {
        start = import_find_metal_view(win.contentView) ?: (NSResponder *)win;
    }
    return [start validRequestorForSendType:nil returnType:returnType];
}

int32_t cp_import_menu_info(int32_t cg_wid, uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        if (out_buf == NULL || out_cap == 0) {
            return 0;
        }
        (void)cp_import_ensure_file_menu();
        NSMenu *fileMenu = import_find_file_menu();
        if (fileMenu != nil) {
            [fileMenu update];
        }
        NSMenuItem *item = import_find_item_in_menu(fileMenu);
        int fileHasItem = (item != nil) ? 1 : 0;
        int fileEnabled = (item != nil && item.isEnabled) ? 1 : 0;
        int fileHidden = (item != nil && item.isHidden) ? 1 : 0;
        int fileHasSub = (item != nil && item.submenu != nil) ? 1 : 0;
        int subCount = (item != nil && item.submenu != nil) ? (int)item.submenu.numberOfItems : 0;

        id rJpeg = import_lookup_requestor(cg_wid, @"public.jpeg");
        id rPdf = import_lookup_requestor(cg_wid, NSPasteboardTypePDF);
        id rPng = import_lookup_requestor(cg_wid, NSPasteboardTypePNG);
        id rText = import_lookup_requestor(cg_wid, NSPasteboardTypeString);
        int reqJpeg = [rJpeg isKindOfClass:[CpImportResponder class]] ? 1 : 0;
        int reqPdf = [rPdf isKindOfClass:[CpImportResponder class]] ? 1 : 0;
        int reqPng = [rPng isKindOfClass:[CpImportResponder class]] ? 1 : 0;
        int reqTextRej = (![rText isKindOfClass:[CpImportResponder class]]) ? 1 : 0;

        NSMenu *moreProbe = [[NSMenu alloc] initWithTitle:@"More"];
        cp_import_append_menu_item(moreProbe);
        [moreProbe update];
        NSMenuItem *moreItem = import_find_item_in_menu(moreProbe);
        int moreHasItem = (moreItem != nil && !moreItem.isHidden) ? 1 : 0;

        // Never include device names in output.
        NSString *line = [NSString stringWithFormat:@"%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d",
                          fileHasItem, fileEnabled, fileHidden, fileHasSub, subCount,
                          reqJpeg, reqPdf, reqPng, reqTextRej, moreHasItem];
        NSData *utf8 = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || utf8.length > out_cap) {
            return -1;
        }
        memcpy(out_buf, utf8.bytes, utf8.length);
        return (int32_t)utf8.length;
    }
}

static NSData *import_sample_jpeg_data(void) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:4
                      pixelsHigh:4
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    if (rep != nil) {
        NSColor *c = [NSColor colorWithCalibratedRed:0.25 green:0.55 blue:0.85 alpha:1.0];
        for (NSInteger y = 0; y < 4; y++) {
            for (NSInteger x = 0; x < 4; x++) {
                [rep setColor:c atX:x y:y];
            }
        }
        NSData *jpg = [rep representationUsingType:NSBitmapImageFileTypeJPEG
                                        properties:@{ NSImageCompressionFactor: @0.85 }];
        if (jpg != nil && jpg.length > 0) {
            return jpg;
        }
    }
    static const uint8_t kMinJpeg[] = { 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0xFF, 0xD9 };
    return [NSData dataWithBytes:kMinJpeg length:sizeof(kMinJpeg)];
}

static NSData *import_sample_png_data(void) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:4
                      pixelsHigh:4
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    if (rep != nil) {
        NSColor *c = [NSColor colorWithCalibratedRed:0.15 green:0.15 blue:0.18 alpha:1.0];
        for (NSInteger y = 0; y < 4; y++) {
            for (NSInteger x = 0; x < 4; x++) {
                [rep setColor:c atX:x y:y];
            }
        }
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (png != nil && png.length > 0) {
            return png;
        }
    }
    static const uint8_t kMinPng[] = { 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
    return [NSData dataWithBytes:kMinPng length:sizeof(kMinPng)];
}

static NSData *import_sample_pdf_data(void) {
    const char *pdf =
        "%PDF-1.4\n"
        "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
        "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n"
        "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>\nendobj\n"
        "xref\n0 4\n0000000000 65535 f \n0000000009 00000 n \n0000000058 00000 n \n0000000115 00000 n \n"
        "trailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n184\n%%EOF\n";
    return [NSData dataWithBytes:pdf length:strlen(pdf)];
}

int32_t cp_import_test_pasteboard(
    int32_t        cg_wid,
    const uint8_t *kind_bytes,
    size_t         kind_len
) {
    @autoreleasepool {
        NSString *kind = import_nsstring(kind_bytes, kind_len);
        NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
        if (pb == nil) {
            return -1;
        }
        NSPasteboardType probeType = @"public.jpeg";
        if ([kind isEqualToString:@"pdf"]) {
            probeType = NSPasteboardTypePDF;
            NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
            [item setData:import_sample_pdf_data() forType:NSPasteboardTypePDF];
            [pb writeObjects:@[ item ]];
        } else if ([kind isEqualToString:@"png"]) {
            probeType = NSPasteboardTypePNG;
            NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
            [item setData:import_sample_png_data() forType:NSPasteboardTypePNG];
            [pb writeObjects:@[ item ]];
        } else if ([kind isEqualToString:@"heic"]) {
            probeType = @"public.heic";
            NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
            static const uint8_t kHeic[] = { 0x00, 0x00, 0x00, 0x18, 'f', 't', 'y', 'p', 'h', 'e', 'i', 'c', 0x00, 0x00, 0x00, 0x00, 'm', 'i', 'f', '1', 'h', 'e', 'i', 'c' };
            [item setData:[NSData dataWithBytes:kHeic length:sizeof(kHeic)] forType:@"public.heic"];
            [pb writeObjects:@[ item ]];
        } else if ([kind isEqualToString:@"jpeg_and_pdf"]) {
            probeType = @"public.jpeg";
            NSPasteboardItem *jpgItem = [[NSPasteboardItem alloc] init];
            [jpgItem setData:import_sample_jpeg_data() forType:@"public.jpeg"];
            NSPasteboardItem *pdfItem = [[NSPasteboardItem alloc] init];
            [pdfItem setData:import_sample_pdf_data() forType:NSPasteboardTypePDF];
            [pb writeObjects:@[ jpgItem, pdfItem ]];
        } else {
            probeType = @"public.jpeg";
            NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
            [item setData:import_sample_jpeg_data() forType:@"public.jpeg"];
            [pb writeObjects:@[ item ]];
        }

        id req = import_lookup_requestor(cg_wid, probeType);
        BOOL ok = NO;
        if (req != nil && [req respondsToSelector:@selector(readSelectionFromPasteboard:)]) {
            ok = [(id<NSServicesMenuRequestor>)req readSelectionFromPasteboard:pb];
        }
        [pb releaseGlobally];
        return ok ? 1 : 0;
    }
}
