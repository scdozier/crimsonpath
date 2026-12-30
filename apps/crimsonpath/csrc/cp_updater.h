#import <AppKit/AppKit.h>

BOOL cp_updater_enabled(void);
BOOL cp_updater_automatic(void);
void cp_updater_request_check(void);
void cp_updater_toggle_automatic(void);

BOOL cp_updater_is_newer(NSString *candidate, NSString *installed);
NSDictionary *cp_updater_parse_release(NSData *json, NSString *installed);
BOOL cp_updater_verify_sha256(NSString *path, NSString *expected);
