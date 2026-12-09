// SPDX-License-Identifier: MIT
#pragma once

#import "LPPetHUD.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint32_t, LPOperation) {
    LPOpQuery = 1,
    LPOpApply,
    LPOpStop,
    LPOpReloadAppearance
};

typedef BOOL (^LPRequestHandler)(LPOperation, LPSettings, LPFieldMask, LPReport *);

LPFieldMask LPChangedFields(LPSettings oldSettings, LPSettings updatedSettings);
LPSettings LPMergeFields(LPSettings base, LPSettings updated, LPFieldMask fields);
void LPSaveFields(LPSettings settings, LPFieldMask fields);

@interface LPListener : NSObject
- (nullable instancetype)initWithError:(NSError **)error;
- (BOOL)listenWithHandler:(LPRequestHandler)handler error:(NSError **)error;
@end

FOUNDATION_EXPORT void LPOpenDeepLink(NSString *urlString);

NS_ASSUME_NONNULL_END
