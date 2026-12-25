/*
 *  video_modes_ios.h - Resolutions both cores offer to Mac OS
 */

#ifndef VIDEO_MODES_IOS_H
#define VIDEO_MODES_IOS_H

#include <vector>
#import "B2ScreenView.h"
#import "NSUserDefaults+B2Accessors.h"

static inline bool size_matches(CGSize lhs, CGSize rhs)
{
    return (uint16_t)lhs.width == (uint16_t)rhs.width && (uint16_t)lhs.height == (uint16_t)rhs.height;
}

// The size selected in the settings
static inline CGSize configured_video_size(void)
{
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *preset = [defaults b2VideoSizePreset];
    return preset != nil ? [sharedScreenView videoSizeForPreset:preset] : CGSizeFromString([defaults stringForKey:@"videoSize"]);
}

// Bits per pixel selected in the settings
static inline int configured_video_depth(void)
{
    const NSInteger depth = [[NSUserDefaults standardUserDefaults] integerForKey:@"videoDepth"];
    switch (depth) {
        case 1:
        case 2:
        case 4:
        case 8:
        case 16:
            return (int)depth;
        default:
            return 32;
    }
}

static inline void add_video_mode_size(std::vector<CGSize> &sizes, CGSize size)
{
    if (size.width <= 0 || size.height <= 0) {
        return;
    }
    for (CGSize other : sizes) {
        if (size_matches(other, size)) {
            return;
        }
    }
    sizes.push_back(size);
}

// Add the selected resolution plus fixed monitor resolutions. Other dynamic presets
// are kept out of Mac OS because they are startup conveniences, not monitor modes.
static inline std::vector<CGSize> mac_visible_video_mode_sizes(CGSize selected_size)
{
    std::vector<CGSize> sizes;
    add_video_mode_size(sizes, CGSizeMake(640, 480));
    add_video_mode_size(sizes, CGSizeMake(832, 624));
    add_video_mode_size(sizes, CGSizeMake(1024, 768));
    add_video_mode_size(sizes, CGSizeMake(1280, 1024));
    add_video_mode_size(sizes, selected_size);
    return sizes;
}

#endif
