// SPDX-License-Identifier: MIT
#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Registers and returns Ark Pixel Font (12px proportional zh_hans) with fallback to system monospace.
FOUNDATION_EXPORT UIFont *LPPixelFont(CGFloat size, BOOL bold);

NS_ASSUME_NONNULL_END
