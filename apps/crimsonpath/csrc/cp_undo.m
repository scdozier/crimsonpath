#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <errno.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>

static NSString *undo_nsstring(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) {
        return @"";
    }
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s != nil ? s : @"";
}

static BOOL undo_lstat_exists(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return NO;
    }
    struct stat st;
    return lstat(path, &st) == 0;
}

static BOOL undo_dir_exists(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return NO;
    }
    struct stat st;
    return stat(path, &st) == 0 && S_ISDIR(st.st_mode);
}

static BOOL g_fs_can_undo = NO;
static BOOL g_fs_can_redo = NO;
static BOOL g_text_field_focused = NO;
static NSString *g_fs_undo_name = @"";
static NSString *g_fs_redo_name = @"";
static NSUndoManager *g_fs_undo_mgr = nil;
static BOOL g_metal_swizzled = NO;
static IMP g_orig_validate_imp = NULL;

@interface CpUndoBridge : NSObject <NSMenuDelegate>
- (void)noopUndo:(id)arg;
- (void)applyToEditMenu:(NSMenu *)menu;
@end

static CpUndoBridge *g_undo_bridge = nil;

static NSMenu *find_edit_menu(void) {
    if (NSApp == nil) {
        return nil;
    }
    NSMenu *bar = [NSApp mainMenu];
    if (bar == nil) {
        return nil;
    }
    for (NSMenuItem *top in [bar itemArray]) {
        NSMenu *sub = [top submenu];
        if (sub != nil && [[sub title] isEqualToString:@"Edit"]) {
            return sub;
        }
    }
    return nil;
}

static NSMenuItem *find_menu_item_action(NSMenu *menu, SEL action) {
    if (menu == nil) {
        return nil;
    }
    for (NSMenuItem *item in [menu itemArray]) {
        if ([item action] == action) {
            return item;
        }
    }
    return nil;
}

static BOOL first_responder_is_native_text(NSUndoManager **out_mgr) {
    if (NSApp == nil) {
        return NO;
    }
    NSWindow *kw = [NSApp keyWindow];
    if (kw == nil) {
        return NO;
    }
    NSResponder *fr = [kw firstResponder];
    if (fr == nil || fr == kw) {
        return NO;
    }
    NSString *cls = NSStringFromClass([fr class]);
    if ([cls isEqualToString:@"UiMetalView"]) {
        return NO;
    }
    if ([fr isKindOfClass:[NSText class]] || [fr isKindOfClass:[NSTextField class]]) {
        if (out_mgr != NULL) {
            *out_mgr = [fr undoManager];
        }
        return YES;
    }
    return NO;
}

static BOOL cp_validate_ui_item(id self, SEL _cmd, id<NSValidatedUserInterfaceItem> item) {
    BOOL orig_ok = YES;
    if (g_orig_validate_imp != NULL) {
        typedef BOOL (*ValidateFn)(id, SEL, id<NSValidatedUserInterfaceItem>);
        orig_ok = ((ValidateFn)g_orig_validate_imp)(self, _cmd, item);
    }
    SEL action = item != nil ? [item action] : NULL;
    if (action == @selector(undo:)) {
        if (!orig_ok) return NO;
        if (g_text_field_focused) return YES;
        return g_fs_can_undo;
    }
    if (action == @selector(redo:)) {
        if (!orig_ok) return NO;
        if (g_text_field_focused) return YES;
        return g_fs_can_redo;
    }
    return orig_ok;
}

static NSUndoManager *cp_metal_undo_manager(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    if (g_text_field_focused) {
        return nil;
    }
    return g_fs_undo_mgr;
}

static void install_metal_view_undo_hooks(void) {
    if (g_metal_swizzled) {
        return;
    }
    Class cls = NSClassFromString(@"UiMetalView");
    if (cls == Nil) {
        return;
    }
    Method m = class_getInstanceMethod(cls, @selector(validateUserInterfaceItem:));
    if (m != NULL) {
        g_orig_validate_imp = method_getImplementation(m);
    }
    if (!class_addMethod(cls, @selector(validateUserInterfaceItem:), (IMP)cp_validate_ui_item, "B@:@") && m != NULL) {
        g_orig_validate_imp = method_setImplementation(m, (IMP)cp_validate_ui_item);
    }
    class_addMethod(cls, @selector(undoManager), (IMP)cp_metal_undo_manager, "@@:");
    g_metal_swizzled = YES;
}

static void rebuild_ns_undo_manager(void) {
    if (g_fs_undo_mgr == nil) {
        g_fs_undo_mgr = [[NSUndoManager alloc] init];
        [g_fs_undo_mgr setGroupsByEvent:NO];
    }
    if (g_undo_bridge == nil) {
        g_undo_bridge = [[CpUndoBridge alloc] init];
    }
    [g_fs_undo_mgr removeAllActions];
    if (g_fs_can_undo) {
        [g_fs_undo_mgr beginUndoGrouping];
        [g_fs_undo_mgr registerUndoWithTarget:g_undo_bridge selector:@selector(noopUndo:) object:nil];
        if ([g_fs_undo_name length] > 0) {
            [g_fs_undo_mgr setActionName:g_fs_undo_name];
        }
        [g_fs_undo_mgr endUndoGrouping];
    }
    if (g_fs_can_redo) {
        [g_fs_undo_mgr beginUndoGrouping];
        [g_fs_undo_mgr registerUndoWithTarget:g_undo_bridge selector:@selector(noopUndo:) object:nil];
        if ([g_fs_redo_name length] > 0) {
            [g_fs_undo_mgr setActionName:g_fs_redo_name];
        }
        [g_fs_undo_mgr endUndoGrouping];
        [g_fs_undo_mgr undo];
    }
}

@implementation CpUndoBridge
- (void)noopUndo:(id)arg {
    (void)arg;
    if (g_fs_undo_mgr != nil && [g_fs_undo_mgr isUndoing]) {
        [g_fs_undo_mgr registerUndoWithTarget:self selector:@selector(noopUndo:) object:nil];
        if ([g_fs_redo_name length] > 0) {
            [g_fs_undo_mgr setActionName:g_fs_redo_name];
        }
    }
}

- (void)applyToEditMenu:(NSMenu *)menu {
    if (menu == nil) {
        return;
    }
    NSMenuItem *undoItem = find_menu_item_action(menu, @selector(undo:));
    NSMenuItem *redoItem = find_menu_item_action(menu, @selector(redo:));
    NSUndoManager *nativeMgr = nil;
    if (first_responder_is_native_text(&nativeMgr)) {
        if (undoItem != nil) {
            [undoItem setTitle:(nativeMgr != nil ? [nativeMgr undoMenuItemTitle] : @"Undo")];
        }
        if (redoItem != nil) {
            [redoItem setTitle:(nativeMgr != nil ? [nativeMgr redoMenuItemTitle] : @"Redo")];
        }
        return;
    }
    if (g_text_field_focused) {
        if (undoItem != nil) {
            [undoItem setTitle:@"Undo"];
        }
        if (redoItem != nil) {
            [redoItem setTitle:@"Redo"];
        }
        return;
    }
    if (undoItem != nil) {
        NSString *t = (g_fs_undo_mgr != nil && g_fs_can_undo)
            ? [g_fs_undo_mgr undoMenuItemTitle]
            : @"Undo";
        [undoItem setTitle:t];
    }
    if (redoItem != nil) {
        NSString *t = (g_fs_undo_mgr != nil && g_fs_can_redo)
            ? [g_fs_undo_mgr redoMenuItemTitle]
            : @"Redo";
        [redoItem setTitle:t];
    }
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    [self applyToEditMenu:menu];
}
@end

int32_t cp_macos_undo_sync(
    int32_t        can_undo,
    const uint8_t *undo_name_bytes,
    size_t         undo_name_len,
    int32_t        can_redo,
    const uint8_t *redo_name_bytes,
    size_t         redo_name_len,
    int32_t        text_focused
) {
    @autoreleasepool {
        if (g_undo_bridge == nil) {
            g_undo_bridge = [[CpUndoBridge alloc] init];
        }
        install_metal_view_undo_hooks();
        g_fs_can_undo = (can_undo != 0);
        g_fs_can_redo = (can_redo != 0);
        g_text_field_focused = (text_focused != 0);
        g_fs_undo_name = undo_nsstring(undo_name_bytes, undo_name_len);
        g_fs_redo_name = undo_nsstring(redo_name_bytes, redo_name_len);
        rebuild_ns_undo_manager();

        NSMenu *editMenu = find_edit_menu();
        if (editMenu != nil) {
            if ([editMenu delegate] != g_undo_bridge) {
                [editMenu setDelegate:g_undo_bridge];
            }
            [g_undo_bridge applyToEditMenu:editMenu];
        }
        return (editMenu != nil && g_metal_swizzled) ? 1 : 0;
    }
}

int32_t cp_macos_undo_menu_info(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        if (out_buf == NULL || out_cap == 0) {
            return 0;
        }
        NSString *uTitle = (g_fs_undo_mgr != nil && g_fs_can_undo) ? [g_fs_undo_mgr undoMenuItemTitle] : @"Undo";
        NSString *rTitle = (g_fs_undo_mgr != nil && g_fs_can_redo) ? [g_fs_undo_mgr redoMenuItemTitle] : @"Redo";
        BOOL uEnabled = g_text_field_focused ? YES : g_fs_can_undo;
        BOOL rEnabled = g_text_field_focused ? YES : g_fs_can_redo;
        NSString *nsUTitle = g_fs_undo_mgr != nil ? [g_fs_undo_mgr undoMenuItemTitle] : @"Undo";
        NSString *nsRTitle = g_fs_undo_mgr != nil ? [g_fs_undo_mgr redoMenuItemTitle] : @"Redo";

        NSMenu *editMenu = find_edit_menu();
        if (editMenu != nil) {
            if (g_undo_bridge != nil) {
                [g_undo_bridge applyToEditMenu:editMenu];
            }
            NSMenuItem *undoItem = find_menu_item_action(editMenu, @selector(undo:));
            NSMenuItem *redoItem = find_menu_item_action(editMenu, @selector(redo:));
            if (undoItem != nil) {
                uTitle = [undoItem title] != nil ? [undoItem title] : @"Undo";
            }
            if (redoItem != nil) {
                rTitle = [redoItem title] != nil ? [redoItem title] : @"Redo";
            }
            NSWindow *kw = [NSApp keyWindow];
            if (kw == nil && [[NSApp windows] count] > 0) {
                kw = [[NSApp windows] objectAtIndex:0];
            }
            NSResponder *fr = kw != nil ? [kw firstResponder] : nil;
            if (fr != nil && [fr respondsToSelector:@selector(validateUserInterfaceItem:)]) {
                id<NSUserInterfaceValidations> val = (id<NSUserInterfaceValidations>)fr;
                if (undoItem != nil) {
                    uEnabled = [val validateUserInterfaceItem:undoItem];
                }
                if (redoItem != nil) {
                    rEnabled = [val validateUserInterfaceItem:redoItem];
                }
            }
        }

        NSString *line = [NSString stringWithFormat:@"%@\t%d\t%@\t%d\t%@\t%@",
                          uTitle, uEnabled ? 1 : 0,
                          rTitle, rEnabled ? 1 : 0,
                          nsUTitle, nsRTitle];
        NSData *utf8 = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 == nil || [utf8 length] > out_cap) {
            return -1;
        }
        memcpy(out_buf, [utf8 bytes], [utf8 length]);
        return (int32_t)[utf8 length];
    }
}

int32_t cp_macos_create_alias(
    const uint8_t *target_bytes,
    size_t         target_len,
    const uint8_t *alias_bytes,
    size_t         alias_len
) {
    @autoreleasepool {
        NSString *targetPath = undo_nsstring(target_bytes, target_len);
        NSString *aliasPath = undo_nsstring(alias_bytes, alias_len);
        if ([targetPath length] == 0 || [aliasPath length] == 0) {
            return -1;
        }
        if (!undo_lstat_exists([targetPath fileSystemRepresentation])) {
            return -3;
        }
        if (undo_lstat_exists([aliasPath fileSystemRepresentation])) {
            return -2;
        }
        NSString *parent = [aliasPath stringByDeletingLastPathComponent];
        if (!undo_dir_exists([parent fileSystemRepresentation])) {
            return -3;
        }
        NSURL *targetUrl = [NSURL fileURLWithPath:targetPath];
        NSURL *aliasUrl = [NSURL fileURLWithPath:aliasPath];
        NSError *err = nil;
        NSData *bookmark = [targetUrl bookmarkDataWithOptions:NSURLBookmarkCreationSuitableForBookmarkFile
                               includingResourceValuesForKeys:nil
                                                relativeToURL:nil
                                                        error:&err];
        if (bookmark == nil) {
            return -4;
        }
        BOOL ok = [NSURL writeBookmarkData:bookmark
                                     toURL:aliasUrl
                                   options:0
                                     error:&err];
        return ok ? 1 : -5;
    }
}

int32_t cp_macos_rename_excl(
    const uint8_t *from_bytes,
    size_t         from_len,
    const uint8_t *to_bytes,
    size_t         to_len
) {
    @autoreleasepool {
        NSString *fromPath = undo_nsstring(from_bytes, from_len);
        NSString *toPath = undo_nsstring(to_bytes, to_len);
        if ([fromPath length] == 0 || [toPath length] == 0) {
            return -1;
        }
        if (memchr(from_bytes, 0, from_len) || memchr(to_bytes, 0, to_len)) return -1;
        if (renamex_np(fromPath.UTF8String, toPath.UTF8String, RENAME_EXCL) == 0) {
            return 1;
        }
        int e = errno;
        if (e == EEXIST) return -2;
        if (e == EXDEV) return -3;
        if (e == ENOENT || e == ENOTDIR) return -4;
        if (e == ENOTSUP || e == ENOSYS) return -5;
        return -1;
    }
}

int32_t cp_macos_trash_restore(
    const uint8_t *trashed_bytes,
    size_t         trashed_len,
    const uint8_t *orig_bytes,
    size_t         orig_len
) {
    @autoreleasepool {
        NSString *trashedPath = undo_nsstring(trashed_bytes, trashed_len);
        NSString *origPath = undo_nsstring(orig_bytes, orig_len);
        if ([trashedPath length] == 0 || [origPath length] == 0) {
            return -1;
        }
        const char *srcC = [trashedPath fileSystemRepresentation];
        const char *dstC = [origPath fileSystemRepresentation];
        if (!undo_lstat_exists(srcC)) {
            return -4;
        }
        if (undo_lstat_exists(dstC)) {
            return -2;
        }
        NSString *parent = [origPath stringByDeletingLastPathComponent];
        if (!undo_dir_exists([parent fileSystemRepresentation])) {
            return -5;
        }
        if (renamex_np(srcC, dstC, RENAME_EXCL) == 0) {
            return 1;
        }
        int e = errno;
        if (e == EEXIST) return -2;
        if (e == EXDEV) {
            NSError *err = nil;
            BOOL ok = [[NSFileManager defaultManager] moveItemAtURL:[NSURL fileURLWithPath:trashedPath]
                                                              toURL:[NSURL fileURLWithPath:origPath]
                                                              error:&err];
            return ok ? 1 : -1;
        }
        if (e == ENOENT || e == ENOTDIR) return -4;
        return -1;
    }
}
