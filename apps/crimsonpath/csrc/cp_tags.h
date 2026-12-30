#pragma once

#import <Foundation/Foundation.h>
#include <stdint.h>

enum {
    CP_TAGS_ERR_FINDERINFO = -6,
    CP_TAGS_ERR_READ = -7,
    CP_TAGS_ERR_ROLLBACK = -8,
};

NSArray<NSString *> *cp_tags_read_entries(NSString *path);
int32_t cp_tags_write_entries(NSString *path, NSArray<NSString *> *entries, int32_t labelColor);
