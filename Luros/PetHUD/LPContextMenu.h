// SPDX-License-Identifier: MIT
#pragma once

#import "LPPetHUD.h"
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^LPMenuVoidBlock)(void);
typedef void (^LPMenuSessionBlock)(NSString *sessionID);

@interface LPContextMenu : NSObject
@property (nonatomic, readonly) BOOL visible;
@property (nonatomic, readonly) unsigned contextID;

@property (nonatomic, copy, nullable) LPMenuSessionBlock onOpenSession;
@property (nonatomic, copy, nullable) LPMenuSessionBlock onPinSession;
@property (nonatomic, copy, nullable) LPMenuSessionBlock onStopSession;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onOpenApp;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onToggleEdge;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onNextAvatar;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onSwitchPassThrough;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onOpenSettings;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onQuitHUD;
@property (nonatomic, copy, nullable) LPMenuVoidBlock onDismiss;
@property (nonatomic, copy, nullable) LPSubmitApprovalBlock onSubmitApproval;
@property (nonatomic, copy, nullable) LPRunPluginActionBlock onRunPluginAction;

- (instancetype)initWithHost:(nullable id)host
                   localizer:(nullable LPResolveLocalizedBlock)localizer;
- (void)showWithSessions:(NSArray<LPHUDMenuSessionItem *> *)sessions
         pendingApproval:(nullable LPHUDPendingApproval *)pendingApproval
           pluginActions:(NSArray<LPHUDPluginAction *> *)pluginActions
         pinnedSessionID:(nullable NSString *)pinnedSessionID
                  tucked:(BOOL)tucked
             anchorFrame:(CGRect)petFrame
              canvasSize:(CGSize)canvasSize
                   scale:(CGFloat)scale
                   angle:(CGFloat)angle
                   fixed:(CGSize)fixedSize;
- (BOOL)handleTouchAtCanvasPoint:(CGPoint)point down:(BOOL)down up:(BOOL)up;
- (void)hide;
- (void)rebindDisplayContext;
- (void)rebindWithHost:(nullable id)host;
- (void)reregisterWithHost;
- (void)close;
@end

NS_ASSUME_NONNULL_END
