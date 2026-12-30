#import "../apps/crimsonpath/csrc/cp_updater.m"
#include <assert.h>

static NSString *read_marker(NSString *dir) {
    return [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"marker"] encoding:NSUTF8StringEncoding error:nil];
}

static void write_marker(NSString *dir, NSString *text) {
    assert([text writeToFile:[dir stringByAppendingPathComponent:@"marker"] atomically:YES encoding:NSUTF8StringEncoding error:nil]);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        NSString *dir = [@(argv[1]) stringByResolvingSymlinksInPath];
        NSString *target = [dir stringByAppendingPathComponent:@"CrimsonPath.app"];
        assert(cp_updater_is_newer(@"0.10.0", @"0.2.0"));
        assert(!cp_updater_is_newer(@"1.0.0-rc1", @"0.2.0"));
        NSString *name = @"CrimsonPath-0.10.0-macos-arm64.dmg";
        NSString *sum = @"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
        NSMutableDictionary *asset = [@{@"name": name, @"digest": [@"sha256:" stringByAppendingString:sum],
            @"browser_download_url": [CPReleases stringByAppendingFormat:@"/download/v0.10.0/%@", name]} mutableCopy];
        NSDictionary *metadata = @{@"tag_name": @"v0.10.0", @"draft": @NO, @"prerelease": @NO,
            @"html_url": [CPReleases stringByAppendingString:@"/tag/v0.10.0"], @"assets": @[asset,
                @{@"name": @"SHA256SUMS.txt", @"browser_download_url": [CPReleases stringByAppendingString:@"/download/v0.10.0/SHA256SUMS.txt"]}]};
        NSData *json = [NSJSONSerialization dataWithJSONObject:metadata options:0 error:nil];
        NSDictionary *release = cp_updater_parse_release(json, @"0.2.0");
        assert([release[@"sha256"] isEqual:sum] && [release[@"name"] isEqual:name]);
        asset[@"digest"] = NSNull.null;
        json = [NSJSONSerialization dataWithJSONObject:metadata options:0 error:nil];
        release = cp_updater_parse_release(json, @"0.2.0");
        assert(!release[@"sha256"] && release[@"sums"]);
        NSString *sums = [NSString stringWithFormat:@"%@  CrimsonPath-0.10.0-macos-arm64-unsigned.dmg\n%@  %@\n", sum, sum, name];
        NSData *checksums = [sums dataUsingEncoding:NSUTF8StringEncoding];
        assert([cp_checksum_from_sums(checksums, name) isEqual:sum]);
        assert(!cp_checksum_from_sums(checksums, @"Different.dmg"));
        asset[@"digest"] = @"sha256:bad";
        json = [NSJSONSerialization dataWithJSONObject:metadata options:0 error:nil];
        assert([cp_updater_parse_release(json, @"0.2.0")[@"sha256"] isEqual:@""]);

        write_marker(dir, @"abc");
        NSString *download = [dir stringByAppendingPathComponent:@"marker"];
        assert(cp_updater_verify_sha256(download, sum));
        write_marker(dir, @"corrupt");
        assert(!cp_updater_verify_sha256(download, sum));

        NSDictionary *info = cp_bundle_info(target);
        assert([info[@"CFBundleIdentifier"] isEqual:CPBundleID]);
        assert(cp_arm64_executable(target, info));
        NSString *version = info[@"CFBundleShortVersionString"];
        assert(!cp_verify_app(target, @"9.9.9", @"TEAMID1234"));
        assert(!cp_verify_app(target, version, @"TEAMID1234"));
        assert(!cp_bundle_team(target));
        NSString *wrong = [dir stringByAppendingPathComponent:@"Wrong.app"];
        assert([cp_bundle_info(wrong)[@"CFBundleIdentifier"] isEqual:@"com.example.wrong"]);
        assert(!cp_verify_app(wrong, version, @"TEAMID1234"));
        NSString *link = [dir stringByAppendingPathComponent:@"Link.app"];
        assert(symlink(target.fileSystemRepresentation, link.fileSystemRepresentation) == 0);
        assert(!cp_target_writable(link));
        assert(cp_target_writable(target));
        assert(chmod(dir.fileSystemRepresentation, 0500) == 0);
        assert(!cp_target_writable(target));
        assert(chmod(dir.fileSystemRepresentation, 0700) == 0);

        write_marker(target, @"old");
        NSString *stage = cp_private_dir(dir, @".crimsonpath-update");
        assert(stage);
        NSString *next = [stage stringByAppendingPathComponent:@"CrimsonPath.app"];
        assert(mkdir(next.fileSystemRepresentation, 0700) == 0);
        write_marker(next, @"new");
        assert(cp_updater_init() >= 0);
        g_target = target;
        g_stage = stage;
        cp_updater_finish(0, NULL, 0, NULL, 0);
        assert(![NSFileManager.defaultManager fileExistsAtPath:stage]);
        assert([read_marker(target) isEqual:@"old"]);

        BOOL swapped = cp_replace(target, next, ^BOOL { abort(); });
        assert(!swapped && [read_marker(target) isEqual:@"old"]);
        assert(mkdir(stage.fileSystemRepresentation, 0700) == 0);
        assert(mkdir(next.fileSystemRepresentation, 0700) == 0);
        write_marker(next, @"new");
        swapped = cp_replace(target, next, ^BOOL {
            assert([read_marker(target) isEqual:@"new"]);
            assert([read_marker(next) isEqual:@"old"]);
            return NO;
        });
        assert(!swapped && [read_marker(target) isEqual:@"old"] && [read_marker(next) isEqual:@"new"]);
        puts("offline updater checks passed");
    }
    return 0;
}
