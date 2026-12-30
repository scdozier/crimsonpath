#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <NetFS/NetFS.h>
#import <Network/Network.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <unistd.h>

enum {
    NETWORK_EVT_NONE             = 0,
    NETWORK_EVT_SERVICES_CHANGED = 1,
    NETWORK_EVT_MOUNT_DONE       = 2,
    NETWORK_EVT_STATE_CHANGED    = 3,
};

#define NETWORK_QUEUE_CAP   64
#define NETWORK_MAX_SERVICES 256

@interface CpNetworkMountResult : NSObject
@property (nonatomic, assign) BOOL ok;
@property (nonatomic, assign) BOOL canceled;
@property (nonatomic, copy) NSString *urlStr;
@property (nonatomic, copy) NSString *mountPath;
@property (nonatomic, copy) NSString *errorMsg;
@end

@implementation CpNetworkMountResult
@end

static int                 g_net_pipe[2]       = { -1, -1 };
static BOOL                g_net_inited        = NO;
static pthread_mutex_t     g_net_mu            = PTHREAD_MUTEX_INITIALIZER;
static int32_t             g_net_q[NETWORK_QUEUE_CAP];
static int                 g_net_head          = 0;
static int                 g_net_tail          = 0;
static atomic_bool         g_services_dirty    = false;

static dispatch_queue_t    g_net_queue         = nil;
static BOOL                g_browse_active     = NO;
static uint64_t            g_browse_gen        = 0;
static NSString           *g_browse_status     = @"";
static NSString           *g_browse_error      = @"";
static NSMutableArray     *g_browsers          = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *g_services = nil;

static AsyncRequestID      g_active_req_id     = NULL;
static NSMutableArray<CpNetworkMountResult *> *g_mount_results = nil;

static void net_set_nonblock_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    int fdfl = fcntl(fd, F_GETFD, 0);
    if (fdfl >= 0) (void)fcntl(fd, F_SETFD, fdfl | FD_CLOEXEC);
}

static void net_signal_pipe(void) {
    int wfd = g_net_pipe[1];
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t _ign = write(wfd, &b, 1);
        (void)_ign;
    }
}

static void net_push_event(int32_t kind) {
    if (kind == NETWORK_EVT_SERVICES_CHANGED) {
        if (atomic_exchange(&g_services_dirty, true)) {
            net_signal_pipe();
            return;
        }
    }
    pthread_mutex_lock(&g_net_mu);
    int next = (g_net_tail + 1) % NETWORK_QUEUE_CAP;
    if (next != g_net_head) {
        g_net_q[g_net_tail] = kind;
        g_net_tail = next;
    }
    pthread_mutex_unlock(&g_net_mu);
    net_signal_pipe();
}

static NSString *net_nsstr(const uint8_t *bytes, size_t len) {
    if (bytes == NULL || len == 0) return @"";
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static NSString *net_clean_field(NSString *s) {
    if (s == nil || s.length == 0) return @"";
    NSString *c = [s stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    c = [c stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    c = [c stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return c;
}

static int32_t net_write_nsstring(NSString *s, uint8_t *out_buf, size_t out_cap) {
    if (out_buf == NULL || out_cap == 0 || s == nil || s.length == 0) return 0;
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (d == nil || d.length == 0) return 0;
    size_t n = d.length;
    if (n > out_cap) n = out_cap;
    memcpy(out_buf, d.bytes, n);
    return (int32_t)n;
}

static NSString *net_strip_url_password(NSString *raw) {
    if (raw == nil || raw.length == 0) return @"";
    NSURLComponents *comps = [NSURLComponents componentsWithString:raw];
    if (comps == nil) return raw;
    if (comps.password != nil) {
        comps.password = nil;
    }
    return comps.string ?: raw;
}

static NSString *net_scheme_for_service_type(NSString *svcType) {
    if ([svcType hasPrefix:@"_smb._tcp"]) return @"smb";
    if ([svcType hasPrefix:@"_afpovertcp._tcp"]) return @"afp";
    if ([svcType hasPrefix:@"_rfb._tcp"]) return @"vnc";
    return @"smb";
}

static NSInteger net_scheme_rank(NSString *scheme) {
    if ([scheme isEqualToString:@"smb"]) return 0;
    if ([scheme isEqualToString:@"afp"]) return 1;
    if ([scheme isEqualToString:@"vnc"]) return 2;
    return 3;
}

static NSString *net_bonjour_connect_url(NSString *name, NSString *svcType, NSString *domain) {
    NSString *scheme = net_scheme_for_service_type(svcType);
    NSString *cleanType = [svcType hasSuffix:@"."] ? [svcType substringToIndex:(svcType.length - 1)] : svcType;
    NSString *cleanDom = (domain != nil && domain.length > 0) ? domain : @"local";
    if ([cleanDom hasSuffix:@"."]) {
        cleanDom = [cleanDom substringToIndex:(cleanDom.length - 1)];
    }
    if (cleanDom.length == 0) cleanDom = @"local";
    NSMutableCharacterSet *allowed = [[NSCharacterSet URLHostAllowedCharacterSet] mutableCopy];
    [allowed removeCharactersInString:@"@:/?#[]"];
    NSString *encName = [name stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: name;
    return [NSString stringWithFormat:@"%@://%@.%@.%@", scheme, encName, cleanType, cleanDom];
}

int32_t cp_network_init(void) {
    if (g_net_inited) {
        return g_net_pipe[0];
    }
    if (pipe(g_net_pipe) != 0) {
        return -1;
    }
    net_set_nonblock_cloexec(g_net_pipe[0]);
    net_set_nonblock_cloexec(g_net_pipe[1]);
    g_net_inited = YES;
    return g_net_pipe[0];
}

int32_t cp_network_poll_event(int32_t *out_kind) {
    int rfd = g_net_pipe[0];
    if (rfd >= 0) {
        uint8_t drain[64];
        while (read(rfd, drain, sizeof(drain)) > 0) {}
    }
    int32_t has = 0;
    pthread_mutex_lock(&g_net_mu);
    if (g_net_head != g_net_tail) {
        int32_t k = g_net_q[g_net_head];
        g_net_head = (g_net_head + 1) % NETWORK_QUEUE_CAP;
        if (k == NETWORK_EVT_SERVICES_CHANGED) {
            atomic_store(&g_services_dirty, false);
        }
        if (out_kind != NULL) *out_kind = k;
        has = 1;
    }
    pthread_mutex_unlock(&g_net_mu);
    return has;
}

static void net_stop_browsers_locked(void) {
    g_browse_active = NO;
    g_browse_gen += 1;
    if (g_browsers != nil) {
        for (id bObj in g_browsers) {
            nw_browser_t b = (nw_browser_t)bObj;
            nw_browser_set_browse_results_changed_handler(b, nil);
            nw_browser_set_state_changed_handler(b, nil);
            nw_browser_cancel(b);
        }
        [g_browsers removeAllObjects];
        g_browsers = nil;
    }
    if (g_services != nil) {
        [g_services removeAllObjects];
        g_services = nil;
    }
    g_browse_status = @"";
    g_browse_error = @"";
    atomic_store(&g_services_dirty, false);
}

int32_t cp_network_stop_browse(void) {
    @autoreleasepool {
        pthread_mutex_lock(&g_net_mu);
        net_stop_browsers_locked();
        pthread_mutex_unlock(&g_net_mu);
        return 1;
    }
}

int32_t cp_network_is_browsing(void) {
    pthread_mutex_lock(&g_net_mu);
    int32_t active = (g_browse_active && g_browsers != nil && g_browsers.count > 0) ? 1 : 0;
    pthread_mutex_unlock(&g_net_mu);
    return active;
}

int32_t cp_network_start_browse(uint64_t gen) {
    @autoreleasepool {
        pthread_mutex_lock(&g_net_mu);
        net_stop_browsers_locked();
        if (g_net_queue == nil) {
            g_net_queue = dispatch_queue_create("com.crimsonpath.network.bonjour", DISPATCH_QUEUE_SERIAL);
        }
        g_browse_gen = (gen > 0) ? gen : (g_browse_gen + 1);
        uint64_t myGen = g_browse_gen;
        g_browse_active = YES;
        g_browse_status = @"scanning";
        g_browse_error = @"";
        g_browsers = [[NSMutableArray alloc] initWithCapacity:3];
        g_services = [[NSMutableDictionary alloc] init];

        NSArray<NSString *> *types = @[ @"_smb._tcp", @"_afpovertcp._tcp", @"_rfb._tcp" ];
        for (NSString *svcType in types) {
            nw_browse_descriptor_t desc = nw_browse_descriptor_create_bonjour_service(
                svcType.UTF8String, "local.");
            if (desc == nil) continue;
            nw_parameters_t params = nw_parameters_create();
            nw_parameters_set_include_peer_to_peer(params, true);
            nw_browser_t browser = nw_browser_create(desc, params);
            if (browser == nil) continue;
            nw_browser_set_queue(browser, g_net_queue);

            NSString *typeCopy = [svcType copy];
            nw_browser_set_state_changed_handler(browser, ^(nw_browser_state_t state, nw_error_t error) {
                @autoreleasepool {
                    BOOL notify = NO;
                    pthread_mutex_lock(&g_net_mu);
                    if (g_browse_active && g_browse_gen == myGen) {
                        if (state == nw_browser_state_ready) {
                            if (![g_browse_status isEqualToString:@"ready"]) {
                                g_browse_status = @"ready";
                                g_browse_error = @"";
                                notify = YES;
                            }
                        } else if (state == nw_browser_state_waiting) {
                            if (![g_browse_status isEqualToString:@"ready"]) {
                                int errCode = (error != nil) ? nw_error_get_error_code(error) : 0;
                                // kDNSServiceErr_PolicyDenied (-65570) indicates Local Network permission denied.
                                if (errCode == -65570) {
                                    g_browse_status = @"denied";
                                    g_browse_error = @"Allow Local Network access for CrimsonPath in System Settings > Privacy & Security.";
                                } else {
                                    g_browse_status = @"waiting";
                                    g_browse_error = @"Waiting for local network connectivity…";
                                }
                                notify = YES;
                            }
                        } else if (state == nw_browser_state_failed) {
                            if (![g_browse_status isEqualToString:@"ready"]) {
                                g_browse_status = @"error";
                                g_browse_error = @"Local network discovery is temporarily unavailable.";
                                notify = YES;
                            }
                        }
                    }
                    pthread_mutex_unlock(&g_net_mu);
                    if (notify) {
                        net_push_event(NETWORK_EVT_STATE_CHANGED);
                    }
                }
            });

            nw_browser_set_browse_results_changed_handler(
                browser,
                ^(nw_browse_result_t old_result, nw_browse_result_t new_result, bool batch_complete) {
                    @autoreleasepool {
                        nw_browse_result_change_t changes = nw_browse_result_get_changes(old_result, new_result);
                        BOOL dirty = NO;
                        pthread_mutex_lock(&g_net_mu);
                        if (g_browse_active && g_browse_gen == myGen && g_services != nil) {
                            if ((changes & nw_browse_result_change_result_removed) && old_result != nil) {
                                nw_endpoint_t ep = nw_browse_result_copy_endpoint(old_result);
                                if (ep != nil) {
                                    const char *cname = nw_endpoint_get_bonjour_service_name(ep);
                                    const char *ctype = nw_endpoint_get_bonjour_service_type(ep);
                                    const char *cdom = nw_endpoint_get_bonjour_service_domain(ep);
                                    NSString *name = cname ? [NSString stringWithUTF8String:cname] : @"";
                                    NSString *type = ctype ? [NSString stringWithUTF8String:ctype] : typeCopy;
                                    NSString *dom  = cdom  ? [NSString stringWithUTF8String:cdom]  : @"local.";
                                    NSString *key  = [NSString stringWithFormat:@"%@\t%@\t%@", type, dom, name];
                                    if (g_services[key] != nil) {
                                        [g_services removeObjectForKey:key];
                                        dirty = YES;
                                    }
                                }
                            }
                            if ((changes & nw_browse_result_change_result_added) && new_result != nil) {
                                nw_endpoint_t ep = nw_browse_result_copy_endpoint(new_result);
                                if (ep != nil) {
                                    const char *cname = nw_endpoint_get_bonjour_service_name(ep);
                                    const char *ctype = nw_endpoint_get_bonjour_service_type(ep);
                                    const char *cdom = nw_endpoint_get_bonjour_service_domain(ep);
                                    NSString *name = cname ? [NSString stringWithUTF8String:cname] : @"";
                                    NSString *type = ctype ? [NSString stringWithUTF8String:ctype] : typeCopy;
                                    NSString *dom  = cdom  ? [NSString stringWithUTF8String:cdom]  : @"local.";
                                    if (name.length > 0 && g_services.count < NETWORK_MAX_SERVICES) {
                                        NSString *key = [NSString stringWithFormat:@"%@\t%@\t%@", type, dom, name];
                                        NSString *scheme = net_scheme_for_service_type(type);
                                        NSString *connectUrl = net_bonjour_connect_url(name, type, dom);
                                        g_services[key] = @{
                                            @"name": net_clean_field(name),
                                            @"type": net_clean_field(type),
                                            @"domain": net_clean_field(dom),
                                            @"scheme": scheme,
                                            @"url": net_clean_field(connectUrl),
                                        };
                                        dirty = YES;
                                    }
                                }
                            }
                        }
                        pthread_mutex_unlock(&g_net_mu);
                        if (dirty || batch_complete) {
                            net_push_event(NETWORK_EVT_SERVICES_CHANGED);
                        }
                    }
                });

            [g_browsers addObject:browser];
            nw_browser_start(browser);
        }
        pthread_mutex_unlock(&g_net_mu);
        return 1;
    }
}

int32_t cp_network_browse_status(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSString *st = @"";
        NSString *err = @"";
        pthread_mutex_lock(&g_net_mu);
        st = g_browse_status ?: @"";
        err = g_browse_error ?: @"";
        pthread_mutex_unlock(&g_net_mu);
        NSString *line = [NSString stringWithFormat:@"%@\t%@", net_clean_field(st), net_clean_field(err)];
        return net_write_nsstring(line, out_buf, out_cap);
    }
}

int32_t cp_network_list_services(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSMutableArray<NSDictionary *> *items = nil;
        pthread_mutex_lock(&g_net_mu);
        if (g_services != nil && g_services.count > 0) {
            items = [NSMutableArray arrayWithArray:[g_services allValues]];
        }
        pthread_mutex_unlock(&g_net_mu);
        if (items == nil || items.count == 0) return 0;

        [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSComparisonResult nc = [(NSString *)a[@"name"] localizedCaseInsensitiveCompare:(NSString *)b[@"name"]];
            if (nc != NSOrderedSame) return nc;
            NSInteger ra = net_scheme_rank((NSString *)a[@"scheme"]);
            NSInteger rb = net_scheme_rank((NSString *)b[@"scheme"]);
            if (ra < rb) return NSOrderedAscending;
            if (ra > rb) return NSOrderedDescending;
            return NSOrderedSame;
        }];

        NSMutableString *out = [NSMutableString string];
        for (NSDictionary *it in items) {
            [out appendFormat:@"%@\t%@\t%@\t%@\t%@\n",
                it[@"name"], it[@"type"], it[@"domain"], it[@"scheme"], it[@"url"]];
        }
        return net_write_nsstring(out, out_buf, out_cap);
    }
}

// ---------- Mounted Network Volumes (NSURLVolumeIsLocalKey + statfs MNT_LOCAL == 0) ----------

static BOOL net_is_excluded_mount(NSString *path) {
    if (path == nil || path.length == 0) return YES;
    if ([path isEqualToString:@"/"]) return YES;
    if ([path hasPrefix:@"/System/Volumes"]) return YES;
    if ([path hasPrefix:@"/private/"]) return YES;
    if ([path isEqualToString:@"/dev"] || [path hasPrefix:@"/dev/"]) return YES;
    if ([path isEqualToString:@"/home"] || [path isEqualToString:@"/net"]) return YES;
    if ([path containsString:@"com.apple.TimeMachine.localsnapshots"]) return YES;
    return NO;
}

int32_t cp_network_list_mounts(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        NSArray<NSURLResourceKey> *keys = @[
            NSURLVolumeNameKey,
            NSURLVolumeLocalizedNameKey,
            NSURLVolumeIsLocalKey,
            NSURLVolumeIsRootFileSystemKey,
            NSURLVolumeIsBrowsableKey,
            NSURLVolumeURLForRemountingKey,
        ];
        NSArray<NSURL *> *vols = [[NSFileManager defaultManager]
            mountedVolumeURLsIncludingResourceValuesForKeys:keys
                                                    options:NSVolumeEnumerationSkipHiddenVolumes];
        if (vols == nil || vols.count == 0) return 0;

        NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
        for (NSURL *url in vols) {
            NSString *path = url.path;
            if (net_is_excluded_mount(path)) continue;

            NSDictionary<NSURLResourceKey, id> *vals = [url resourceValuesForKeys:keys error:nil];
            NSNumber *isRoot = vals[NSURLVolumeIsRootFileSystemKey];
            if (isRoot != nil && isRoot.boolValue) continue;
            NSNumber *isBrowsable = vals[NSURLVolumeIsBrowsableKey];
            if (isBrowsable != nil && !isBrowsable.boolValue) continue;

            NSNumber *isLocalVal = vals[NSURLVolumeIsLocalKey];
            BOOL isRemoteByUrl = (isLocalVal != nil && !isLocalVal.boolValue);

            struct statfs st;
            BOOL isRemoteByStatfs = NO;
            NSString *fsType = @"";
            NSString *mntFrom = @"";
            if (statfs(path.fileSystemRepresentation, &st) == 0) {
                isRemoteByStatfs = ((st.f_flags & MNT_LOCAL) == 0);
                fsType = [NSString stringWithUTF8String:st.f_fstypename] ?: @"";
                mntFrom = [NSString stringWithUTF8String:st.f_mntfromname] ?: @"";
            }

            if (!isRemoteByUrl && !isRemoteByStatfs) continue;
            // Skip synthetic autofs / devfs mounts
            if ([fsType isEqualToString:@"autofs"] || [fsType isEqualToString:@"devfs"] || [fsType isEqualToString:@"nullfs"]) {
                continue;
            }

            NSString *name = vals[NSURLVolumeLocalizedNameKey];
            if (name == nil || name.length == 0) name = vals[NSURLVolumeNameKey];
            if (name == nil || name.length == 0) name = [path lastPathComponent];
            if (name == nil || name.length == 0) continue;

            NSString *remoteUrl = @"";
            NSURL *remountUrl = vals[NSURLVolumeURLForRemountingKey];
            if (remountUrl == nil) {
                CFURLRef cfRemount = NetFSCopyURLForRemountingVolume((__bridge CFURLRef)url);
                if (cfRemount != NULL) {
                    remountUrl = (__bridge_transfer NSURL *)cfRemount;
                }
            }
            if (remountUrl != nil && remountUrl.absoluteString.length > 0) {
                remoteUrl = net_strip_url_password(remountUrl.absoluteString);
            } else if (mntFrom.length > 0) {
                remoteUrl = net_strip_url_password(mntFrom);
            }

            NSString *host = @"";
            if (remountUrl != nil && remountUrl.host.length > 0) {
                host = remountUrl.host;
            } else if (remoteUrl.length > 0) {
                NSURLComponents *c = [NSURLComponents componentsWithString:remoteUrl];
                if (c != nil && c.host.length > 0) host = c.host;
            }

            [items addObject:@{
                @"name": net_clean_field(name),
                @"path": net_clean_field(path),
                @"remote": net_clean_field(remoteUrl),
                @"fstype": net_clean_field(fsType),
                @"host": net_clean_field(host),
                @"ejectable": @(1),
            }];
        }

        [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [(NSString *)a[@"name"] localizedCaseInsensitiveCompare:(NSString *)b[@"name"]];
        }];

        NSMutableString *out = [NSMutableString string];
        for (NSDictionary *it in items) {
            [out appendFormat:@"%@\t%@\t%@\t%@\t%@\t%@\n",
                it[@"name"], it[@"path"], it[@"remote"], it[@"fstype"], it[@"host"], it[@"ejectable"]];
        }
        return net_write_nsstring(out, out_buf, out_cap);
    }
}

// ---------- Native NetFS Mount & Screen Sharing Connect ----------

static NSString *net_format_mount_error(int status, NSString *urlStr) {
    if (status == -128) return @"Connection canceled.";
    if (status == ENETFSNOSHARESAVAIL || status == -6003) {
        return [NSString stringWithFormat:@"No shares are available on %@.", urlStr];
    }
    if (status == ENETFSACCOUNTRESTRICTED) {
        return @"Your account is restricted on this server.";
    }
    if (status == ENETFSNOAUTHMECHSUPP) {
        return @"No supported authentication method is available for this server.";
    }
    if (status == ENETFSPWDNEEDSCHANGE || status == ENETFSPWDPOLICY) {
        return @"Your password must be updated on the server before connecting.";
    }
    if (status == ECONNREFUSED) {
        return [NSString stringWithFormat:@"Connection refused by %@.", urlStr];
    }
    if (status == EHOSTUNREACH || status == ENETUNREACH || status == EHOSTDOWN) {
        return [NSString stringWithFormat:@"Server %@ could not be reached on the network.", urlStr];
    }
    if (status == ETIMEDOUT) {
        return [NSString stringWithFormat:@"Connection to %@ timed out.", urlStr];
    }
    if (status == EACCES || status == EPERM || status == EAUTH) {
        return [NSString stringWithFormat:@"Authentication failed for %@.", urlStr];
    }
    if (status == ENOENT) {
        return [NSString stringWithFormat:@"The requested share on %@ does not exist.", urlStr];
    }
    if (status > 0) {
        const char *msg = strerror(status);
        if (msg != NULL && msg[0] != '\0') {
            return [NSString stringWithFormat:@"Could not connect to %@: %s.", urlStr, msg];
        }
    }
    return [NSString stringWithFormat:@"Could not connect to %@ (error %d).", urlStr, status];
}

static void net_enqueue_mount_result(BOOL ok, BOOL canceled, NSString *urlStr, NSString *mountPath, NSString *errMsg) {
    CpNetworkMountResult *res = [[CpNetworkMountResult alloc] init];
    res.ok = ok;
    res.canceled = canceled;
    res.urlStr = net_clean_field(urlStr ?: @"");
    res.mountPath = net_clean_field(mountPath ?: @"");
    res.errorMsg = net_clean_field(errMsg ?: @"");
    pthread_mutex_lock(&g_net_mu);
    if (g_mount_results == nil) {
        g_mount_results = [[NSMutableArray alloc] init];
    }
    [g_mount_results addObject:res];
    pthread_mutex_unlock(&g_net_mu);
    net_push_event(NETWORK_EVT_MOUNT_DONE);
}

int32_t cp_network_connect_async(const uint8_t *url_bytes, size_t url_len, int32_t qa_mode) {
    @autoreleasepool {
        NSString *raw = [net_nsstr(url_bytes, url_len) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (raw.length == 0) return -1;

        // Never retain or forward embedded passwords; macOS NetAuth handles credentials natively.
        NSString *cleanUrlStr = net_strip_url_password(raw);
        NSURL *url = [NSURL URLWithString:cleanUrlStr];
        if (url == nil || url.scheme.length == 0 || url.host.length == 0) {
            return -1;
        }
        NSString *scheme = [url.scheme lowercaseString];
        BOOL isScreenShare = [scheme isEqualToString:@"vnc"] || [scheme isEqualToString:@"rfb"];
        BOOL isFileShare = [scheme isEqualToString:@"smb"] || [scheme isEqualToString:@"afp"]
                        || [scheme isEqualToString:@"nfs"] || [scheme isEqualToString:@"cifs"];
        if (!isScreenShare && !isFileShare) {
            return -1;
        }

        // Never connect to real LAN hosts or launch Screen Sharing in QA/test mode.
        if (qa_mode != 0) {
            return -2;
        }

        if (isScreenShare) {
            NSString *urlCopy = [cleanUrlStr copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    BOOL opened = [[NSWorkspace sharedWorkspace] openURL:url];
                    if (opened) {
                        net_enqueue_mount_result(YES, NO, urlCopy, @"", @"");
                    } else {
                        net_enqueue_mount_result(NO, NO, urlCopy, @"",
                            [NSString stringWithFormat:@"Could not open Screen Sharing for %@.", urlCopy]);
                    }
                }
            });
            return 1;
        }

        if (g_net_queue == nil) {
            g_net_queue = dispatch_queue_create("com.crimsonpath.network.bonjour", DISPATCH_QUEUE_SERIAL);
        }

        NSMutableDictionary *openOpts = [NSMutableDictionary dictionaryWithObjectsAndKeys:
            (__bridge NSString *)kNAUIOptionAllowUI, (__bridge NSString *)kNAUIOptionKey,
            nil];
        NSMutableDictionary *mountOpts = [NSMutableDictionary dictionaryWithObjectsAndKeys:
            @YES, (__bridge NSString *)kNetFSSoftMountKey,
            @YES, (__bridge NSString *)kNetFSAllowSubMountsKey,
            nil];

        NSString *urlCopy = [cleanUrlStr copy];
        dispatch_async(g_net_queue, ^{
            @autoreleasepool {
                pthread_mutex_lock(&g_net_mu);
                AsyncRequestID prevReq = g_active_req_id;
                g_active_req_id = NULL;
                pthread_mutex_unlock(&g_net_mu);
                if (prevReq != NULL) {
                    (void)NetFSMountURLCancel(prevReq);
                }

                AsyncRequestID reqId = NULL;
                int rc = NetFSMountURLAsync(
                    (__bridge CFURLRef)url,
                    NULL,   // default mount point under /Volumes
                    NULL,   // macOS NetAuth prompts natively for username/Keychain
                    NULL,   // CrimsonPath NEVER asks for, sees, handles, or stores passwords
                    (__bridge CFMutableDictionaryRef)openOpts,
                    (__bridge CFMutableDictionaryRef)mountOpts,
                    &reqId,
                    g_net_queue,
                    ^(int status, AsyncRequestID completedReqId, CFArrayRef mountpoints) {
                        @autoreleasepool {
                            pthread_mutex_lock(&g_net_mu);
                            if (g_active_req_id == completedReqId) {
                                g_active_req_id = NULL;
                            }
                            pthread_mutex_unlock(&g_net_mu);

                            if (status == 0) {
                                NSString *firstPath = @"";
                                if (mountpoints != NULL && CFArrayGetCount(mountpoints) > 0) {
                                    CFTypeRef item = CFArrayGetValueAtIndex(mountpoints, 0);
                                    if (item != NULL && CFGetTypeID(item) == CFStringGetTypeID()) {
                                        firstPath = (__bridge NSString *)item;
                                    }
                                }
                                net_enqueue_mount_result(YES, NO, urlCopy, firstPath, @"");
                            } else if (status == -128) {
                                net_enqueue_mount_result(NO, YES, urlCopy, @"", @"Connection canceled.");
                            } else {
                                net_enqueue_mount_result(NO, NO, urlCopy, @"", net_format_mount_error(status, urlCopy));
                            }
                        }
                    });

                if (rc != 0) {
                    net_enqueue_mount_result(NO, (rc == -128), urlCopy, @"", net_format_mount_error(rc, urlCopy));
                    return;
                }

                pthread_mutex_lock(&g_net_mu);
                g_active_req_id = reqId;
                pthread_mutex_unlock(&g_net_mu);
            }
        });
        return 1;
    }
}

int32_t cp_network_cancel_connect(void) {
    pthread_mutex_lock(&g_net_mu);
    AsyncRequestID req = g_active_req_id;
    g_active_req_id = NULL;
    pthread_mutex_unlock(&g_net_mu);
    if (req != NULL) {
        (void)NetFSMountURLCancel(req);
        return 1;
    }
    return 0;
}

int32_t cp_network_take_mount_result(int32_t *out_ok, int32_t *out_canceled, uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        CpNetworkMountResult *res = nil;
        pthread_mutex_lock(&g_net_mu);
        if (g_mount_results != nil && g_mount_results.count > 0) {
            res = g_mount_results[0];
            [g_mount_results removeObjectAtIndex:0];
        }
        pthread_mutex_unlock(&g_net_mu);
        if (res == nil) return 0;
        if (out_ok != NULL) *out_ok = res.ok ? 1 : 0;
        if (out_canceled != NULL) *out_canceled = res.canceled ? 1 : 0;
        NSString *line = [NSString stringWithFormat:@"%@\t%@\t%@",
            res.urlStr ?: @"", res.mountPath ?: @"", res.errorMsg ?: @""];
        return net_write_nsstring(line, out_buf, out_cap);
    }
}
