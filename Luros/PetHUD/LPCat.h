// SPDX-License-Identifier: MIT
#pragma once

#import "LPPetHUD.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSArray *LPCatFramesForMood(LPMood mood);
FOUNDATION_EXPORT NSArray *LPCatPeekFrames(LPMood mood, BOOL leftSide);
FOUNDATION_EXPORT NSUInteger LPFrameCountForMood(LPMood mood);
FOUNDATION_EXPORT const char *LPAgentStateKey(LPMood mood);

NS_ASSUME_NONNULL_END
