// SPDX-License-Identifier: MIT
#import "LPCharacter.h"
#import <CoreGraphics/CoreGraphics.h>
#import <math.h>
#import <string.h>

typedef NS_ENUM(unsigned, Ink) { InkOutline, InkGinger, InkStripe, InkCream, InkRose, InkTear, InkShadow };
static const uint8_t inks[][4] = {
    {60, 42, 48, 255},    {247, 172, 91, 255}, {185, 102, 60, 255},
    {255, 236, 196, 255}, {232, 136, 136, 255}, {120, 168, 210, 255},
    {48, 32, 45, 55}
};

static void PixelRect(CGContextRef ctx, Ink ink, int x, int y, int w, int h) {
    const uint8_t *c = inks[ink];
    CGContextSetRGBFillColor(ctx, c[0]/255., c[1]/255., c[2]/255., c[3]/255.);
    CGContextFillRect(ctx, CGRectMake(x, y, w, h));
}

static Ink InkForMark(char mark) {
    switch (mark) {
        case 'o': return InkGinger;
        case 't': return InkStripe;
        case 'r': return InkRose;
        case 'c': return InkCream;
        default: return InkOutline;
    }
}

static void DrawMask(CGContextRef ctx, const char * const rows[], int count, int x, int y) {
    for (int r = 0; r < count; r++) {
        for (int c = 0; rows[r][c]; c++) {
            if (rows[r][c] != '.') PixelRect(ctx, InkForMark(rows[r][c]), x + c, y + r, 1, 1);
        }
    }
}

static const char * const headUpright[] = {
    ".##...........##.", ".#o#.........#o#.", ".#ro#.......#or#.",
    ".#rro#######orr#.", ".#oooootootoooo#.", "#ooooootootooooo#",
    "#ooooooooooooooo#", "#ooooooooooooooo#", "#oocccooooocccoo#",
    ".#ccccccocccccc#.", ".#ccccccccccccc#.", "..##ccccccccc##..",
    "....#########...."
};

static const char * const headDroop[] = {
    ".................", ".##...........##.", ".#oo#.......#oo#.",
    ".#ooo#######ooo#.", ".#oooootootoooo#.", "#ooooootootooooo#",
    "#ooooooooooooooo#", "#ooooooooooooooo#", "#oocccooooocccoo#",
    ".#ccccccocccccc#.", ".#ccccccccccccc#.", "..##ccccccccc##..",
    "....#########...."
};

typedef NS_ENUM(unsigned, EyeStyle) { EyeOpen, EyeBlink, EyeHappy, EyeSad, EyeClosed };

static void DrawEyes(CGContextRef ctx, EyeStyle style, int top, int dx, int dy) {
    int y = top + 7 + dy;
    for (int side = 0; side < 2; side++) {
        int x = (side ? 16 : 9) + dx;
        switch (style) {
            case EyeOpen:   PixelRect(ctx, InkOutline, x, y, 2, 2); break;
            case EyeBlink:  PixelRect(ctx, InkOutline, x, y + 1, 2, 1); break;
            case EyeSad:    PixelRect(ctx, InkOutline, x, y + 1, 2, 1); break;
            case EyeClosed: PixelRect(ctx, InkOutline, x, y + 1, 2, 1); break;
            case EyeHappy:
                PixelRect(ctx, InkOutline, x, y + 1, 1, 1);
                PixelRect(ctx, InkOutline, x + 1, y, 1, 1);
                PixelRect(ctx, InkOutline, x + 2, y + 1, 1, 1);
                break;
        }
    }
}

static void DrawMouth(CGContextRef ctx, LPMood mood, int top) {
    switch (mood) {
        case LPMoodHappy:
            PixelRect(ctx, InkOutline, 12, top + 10, 1, 1);
            PixelRect(ctx, InkOutline, 15, top + 10, 1, 1);
            PixelRect(ctx, InkOutline, 13, top + 11, 2, 1);
            PixelRect(ctx, InkRose, 13, top + 10, 2, 1);
            break;
        case LPMoodSad:
            PixelRect(ctx, InkOutline, 13, top + 11, 2, 1);
            PixelRect(ctx, InkOutline, 12, top + 10, 1, 1);
            PixelRect(ctx, InkOutline, 15, top + 10, 1, 1);
            break;
        case LPMoodSleeping:
            PixelRect(ctx, InkRose, 14, top + 10, 1, 1);
            break;
        default:
            PixelRect(ctx, InkRose, 13, top + 9, 2, 1);
            PixelRect(ctx, InkOutline, 14, top + 10, 1, 1);
            break;
    }
}

static void DrawZ(CGContextRef ctx, int x, int y) {
    PixelRect(ctx, InkOutline, x, y, 3, 1);
    PixelRect(ctx, InkOutline, x + 1, y + 1, 1, 1);
    PixelRect(ctx, InkOutline, x, y + 2, 3, 1);
}

static void DrawStar(CGContextRef ctx, int x, int y) {
    PixelRect(ctx, InkRose, x, y + 1, 1, 1);
    PixelRect(ctx, InkRose, x + 1, y, 1, 3);
    PixelRect(ctx, InkRose, x + 2, y + 1, 1, 1);
}

static CGImageRef MakeCatFrame(LPMood mood, unsigned i) CF_RETURNS_RETAINED {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, 32, 32, 8, 32 * 4, space,
                              kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) return NULL;
    CGContextClearRect(ctx, CGRectMake(0, 0, 32, 32));
    CGContextTranslateCTM(ctx, 0, 32);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextSetShouldAntialias(ctx, false);

    int lift = 0, tailX = 25, tailY = 16, top = 7, eyeDX = 0, eyeDY = 0;
    EyeStyle eyes = EyeOpen;
    BOOL droop = NO;

    switch (mood) {
        case LPMoodIdle: {
            static const int up[] = {0,0,0,1,2,2,1,0};
            static const int tx[] = {25,26,27,28,28,27,26,25};
            static const int ty[] = {16,15,15,14,13,13,14,15};
            lift = up[i]; tailX = tx[i]; tailY = ty[i];
            if (i == 2) eyes = EyeBlink;
            if (i == 1 || i == 2) top = 8;
            break;
        }
        case LPMoodThinking: {
            static const int tx[] = {25,26,26,27,26,25};
            tailX = tx[i]; tailY = 16 - (int)(i % 3);
            eyeDX = 1; top = 7;
            break;
        }
        case LPMoodTyping:
            eyeDY = 1; top = 7;
            tailX = 26 + (int)(i % 2); tailY = 15;
            break;
        case LPMoodHappy: {
            static const int jump[] = {0,1,2,3,3,1};
            lift = jump[i]; eyes = EyeHappy; top = 7;
            tailX = 26 + (int)(i % 2) * 2;
            tailY = 14 - (int)(i % 2);
            break;
        }
        case LPMoodSad:
            lift = 1; droop = YES; top = 8; eyes = EyeSad;
            tailX = 24; tailY = 21;
            break;
        case LPMoodSleeping: {
            static const int breath[] = {0,1,0,1,0,1};
            lift = 0; top = 7 + breath[i]; eyes = EyeClosed;
            tailX = 25; tailY = 20;
            break;
        }
        case LPMoodToolUse:
            eyeDX = 1; eyeDY = 1; top += i >= 3; tailY += i >= 3;
            break;
        case LPMoodWaitingTool:
            eyeDX = 1; eyes = i == 4 ? EyeBlink : EyeOpen;
            break;
        case LPMoodNeedsInput:
            top -= i == 3 || i == 4;
            break;
        case LPMoodRetrying:
            eyeDX = i >= 3; tailX += i % 3;
            break;
        case LPMoodCount:
            break;
    }

    PixelRect(ctx, InkShadow, 7 + lift, 29, 17 - 2 * lift, 1);
    CGContextTranslateCTM(ctx, 0, -lift);

    PixelRect(ctx, InkOutline, 19, 23, 7, 4);
    PixelRect(ctx, InkOutline, 24, 19, 4, 7);
    PixelRect(ctx, InkOutline, MIN(25, tailX), tailY + 2, abs(tailX - 25) + 4, 6);
    PixelRect(ctx, InkOutline, tailX, tailY, 3, 4);
    PixelRect(ctx, InkGinger, 21, 24, 5, 2);
    PixelRect(ctx, InkGinger, 25, 20, 2, 5);
    PixelRect(ctx, InkGinger, MIN(26, tailX + 1), tailY + 3, abs(tailX - 25) + 1, 5);
    PixelRect(ctx, InkCream, tailX + 1, tailY + 1, 1, 3);

    PixelRect(ctx, InkOutline, 7, 18, 15, 9);
    PixelRect(ctx, InkOutline, 8, 25, 14, 3);
    PixelRect(ctx, InkGinger, 8, 18, 13, 8);
    PixelRect(ctx, InkStripe, 8, 21, 3, 1);
    PixelRect(ctx, InkStripe, 8, 23, 2, 1);
    PixelRect(ctx, InkCream, 13, 20, 6, 5);
    PixelRect(ctx, InkCream, 14, 25, 4, 1);

    if (mood == LPMoodTyping) {
        int leftY = (i % 2 == 0) ? 26 : 27;
        int rightY = (i % 2 == 0) ? 27 : 26;
        PixelRect(ctx, InkOutline, 8, leftY, 6, 2);
        PixelRect(ctx, InkOutline, 17, rightY, 6, 2);
        PixelRect(ctx, InkCream, 9, leftY, 4, 1);
        PixelRect(ctx, InkCream, 18, rightY, 4, 1);
        for (int k = 0; k < 7; k++) {
            PixelRect(ctx, InkTear, 5 + k * 4, 30, 3, 1);
            PixelRect(ctx, InkTear, 6 + k * 4, 31, 2, 1);
        }
    } else {
        PixelRect(ctx, InkOutline, 7, 26, 6, 3);
        PixelRect(ctx, InkOutline, 16, 26, 6, 3);
        PixelRect(ctx, InkCream, 8, 27, 4, 1);
        PixelRect(ctx, InkCream, 17, 27, 4, 1);
    }

    DrawMask(ctx, droop ? headDroop : headUpright, 13, 5, top);
    DrawEyes(ctx, eyes, top, eyeDX, eyeDY);
    DrawMouth(ctx, mood, top);

    if (mood != LPMoodSad) {
        PixelRect(ctx, InkOutline, 3, top + 9, 4, 1);
        PixelRect(ctx, InkOutline, 20, top + 9, 4, 1);
    }

    if (mood == LPMoodToolUse) {
        int y = 16 + (i >= 3);
        LPDrawWorkCue(ctx, mood, i, 19, y);
        PixelRect(ctx, InkOutline, 16, y + 7, 6, 3);
        PixelRect(ctx, InkCream, 17, y + 7, 4, 2);
    } else {
        LPDrawWorkCue(ctx, mood, i, 22, 1);
    }

    switch (mood) {
        case LPMoodThinking: {
            int count = 1 + (int)(i / 2);
            for (int k = 0; k < count; k++) {
                PixelRect(ctx, InkCream, 23 + k, 8 - k * 3, 2, 2);
                PixelRect(ctx, InkOutline, 23 + k, 9 - k * 3, 1, 1);
            }
            PixelRect(ctx, InkOutline, 12, top + 12, 5, 2);
            PixelRect(ctx, InkCream, 13, top + 12, 3, 1);
            break;
        }
        case LPMoodHappy:
            if (i >= 2) DrawStar(ctx, 25, 2);
            if (i >= 4) DrawStar(ctx, 21, 0);
            break;
        case LPMoodSad: {
            int tearY = top + 9 + (int)i;
            if (tearY < 30) {
                PixelRect(ctx, InkTear, 8, tearY, 1, 2);
                if (i > 2) PixelRect(ctx, InkTear, 17, top + 9 + (int)(i - 2), 1, 2);
            }
            break;
        }
        case LPMoodSleeping: {
            int rise = (int)i;
            DrawZ(ctx, 24, 7 - rise);
            if (i > 1) DrawZ(ctx, 22, 3 - rise / 2);
            break;
        }
        default:
            break;
    }

    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return image;
}

static CGImageRef MakeCatPeekFrame(LPMood mood, unsigned i, BOOL left) CF_RETURNS_RETAINED {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, 32, 32, 8, 32 * 4, space,
                              kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) return NULL;
    CGContextClearRect(ctx, CGRectMake(0, 0, 32, 32));
    CGContextTranslateCTM(ctx, 0, 32);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextSetShouldAntialias(ctx, false);
    if (!left) {
        CGContextTranslateCTM(ctx, 32, 0);
        CGContextScaleCTM(ctx, -1, 1);
    }

    int top = 5, eyeDX = 0, eyeDY = 0;
    EyeStyle eyes = EyeOpen;
    switch (mood) {
        case LPMoodIdle:        if (i % 8 == 2) eyes = EyeBlink; break;
        case LPMoodThinking:    eyeDX = 1; break;
        case LPMoodTyping:      eyeDY = 1; break;
        case LPMoodHappy:       eyes = EyeHappy; break;
        case LPMoodSad:         eyes = EyeSad; top = 6; break;
        case LPMoodSleeping:    eyes = EyeClosed; break;
        case LPMoodToolUse:     eyeDY = i >= 3; break;
        case LPMoodWaitingTool: eyes = i == 4 ? EyeBlink : EyeOpen; break;
        case LPMoodNeedsInput:  eyeDY = (i == 3 || i == 4) ? -1 : 0; break;
        case LPMoodRetrying:    eyeDX = i >= 3; break;
        default: break;
    }

    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, -12, 3);
    DrawMask(ctx, mood == LPMoodSad ? headDroop : headUpright, 13, 5, top);
    LPDrawPeekWorkMark(ctx, mood, i, 14, top + 3);
    DrawEyes(ctx, eyes, top, eyeDX, eyeDY);
    DrawMouth(ctx, mood, top);
    if (mood != LPMoodSad) {
        PixelRect(ctx, InkOutline, 3, top + 9, 4, 1);
        PixelRect(ctx, InkOutline, 20, top + 9, 4, 1);
    }
    switch (mood) {
        case LPMoodThinking: {
            int count = 1 + (int)(i / 2);
            for (int k = 0; k < count; k++) {
                PixelRect(ctx, InkCream, 23 + k, 8 - k * 3, 2, 2);
                PixelRect(ctx, InkOutline, 23 + k, 9 - k * 3, 1, 1);
            }
            break;
        }
        case LPMoodHappy:
            if (i >= 2) DrawStar(ctx, 21, 0);
            break;
        case LPMoodSad:
            if (top + 9 + (int)i < 30) PixelRect(ctx, InkTear, 17, top + 9 + (int)i, 1, 2);
            break;
        case LPMoodSleeping:
            DrawZ(ctx, 20, 5 - (int)(i % 4));
            break;
        default:
            break;
    }
    CGContextRestoreGState(ctx);

    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return image;
}

NSArray *LPCatPeekFrames(LPMood mood, BOOL leftSide) {
    static NSArray *cache[LPMoodCount][2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSInteger m = 0; m < LPMoodCount; m++) {
            for (NSInteger side = 0; side < 2; side++) {
                NSMutableArray *poses = [NSMutableArray array];
                for (unsigned i = 0; i < 6; i++) {
                    CGImageRef image = MakeCatPeekFrame((LPMood)m, i, side == 0);
                    if (image) [poses addObject:CFBridgingRelease(image)];
                }
                cache[m][side] = poses.copy;
            }
        }
    });
    if (mood < 0 || mood >= LPMoodCount) mood = LPMoodIdle;
    return cache[mood][leftSide ? 0 : 1];
}

NSUInteger LPFrameCountForMood(LPMood mood) {
    switch (mood) {
        case LPMoodIdle: return 8;
        case LPMoodThinking: return 6;
        case LPMoodTyping: return 4;
        case LPMoodHappy: case LPMoodSad: case LPMoodSleeping:
        case LPMoodToolUse: case LPMoodWaitingTool:
        case LPMoodNeedsInput: case LPMoodRetrying: return 6;
        default: return 1;
    }
}

NSArray *LPCatFramesForMood(LPMood mood) {
    static NSArray *cache[LPMoodCount];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSInteger m = 0; m < LPMoodCount; m++) {
            NSMutableArray *poses = [NSMutableArray array];
            for (NSUInteger i = 0; i < LPFrameCountForMood((LPMood)m); i++) {
                CGImageRef image = MakeCatFrame((LPMood)m, (unsigned)i);
                if (image) [poses addObject:CFBridgingRelease(image)];
            }
            cache[m] = poses.copy;
        }
    });
    if (mood < 0 || mood >= LPMoodCount) mood = LPMoodIdle;
    return cache[mood];
}

static const char *const stateKeys[LPMoodCount] = {
    [LPMoodIdle]        = "idle",
    [LPMoodThinking]    = "thinking",
    [LPMoodTyping]      = "typing",
    [LPMoodHappy]       = "happy",
    [LPMoodSad]         = "sad",
    [LPMoodSleeping]    = "sleeping",
    [LPMoodToolUse]     = "tool_use",
    [LPMoodWaitingTool] = "waiting_tool",
    [LPMoodNeedsInput]  = "needs_input",
    [LPMoodRetrying]    = "retrying"
};

const char *LPAgentStateKey(LPMood mood) {
    return mood >= 0 && mood < LPMoodCount ? stateKeys[mood] : NULL;
}

CALayer *LPNewPreviewLayer(void) {
    CALayer *cat = [CALayer layer];
    cat.opaque = NO;
    cat.contents = LPCatFramesForMood(LPMoodIdle).firstObject;
    cat.minificationFilter = kCAFilterNearest;
    cat.magnificationFilter = kCAFilterNearest;
    cat.contentsGravity = kCAGravityResizeAspect;
    return cat;
}
