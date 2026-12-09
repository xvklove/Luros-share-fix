// SPDX-License-Identifier: MIT
#pragma once

#import "LPPetHUD.h"
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LPMarqueeBubble : NSObject
@property (nonatomic, readonly) BOOL visible;
@property (nonatomic, readonly) unsigned contextID;

- (instancetype)initWithHost:(nullable id)host;
- (void)showWithHeadline:(NSString *)headline
                 marquee:(NSString *)marquee
                    mood:(LPMood)mood
             anchorFrame:(CGRect)petFixedFrame
              canvasSize:(CGSize)canvasSize
                   scale:(CGFloat)scale
                   angle:(CGFloat)angle
                   fixed:(CGSize)fixedSize
               badgeText:(nullable NSString *)badgeText
             badgeUrgent:(BOOL)badgeUrgent;
- (void)hide;
- (void)rebindDisplayContext;
- (void)rebindWithHost:(nullable id)host;
- (void)reregisterWithHost;
- (void)close;
@end

NS_ASSUME_NONNULL_END
