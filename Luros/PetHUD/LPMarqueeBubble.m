// SPDX-License-Identifier: MIT
#import "LPMarqueeBubble.h"
#import "LPFont.h"
#import <dlfcn.h>
#import <math.h>

@protocol LPBubbleContext <NSObject>
+ (instancetype)remoteContextWithOptions:(NSDictionary *)options;
@property (nonatomic, strong) CALayer *layer;
@property (nonatomic, readonly) unsigned contextId;
@property (nonatomic) float level;
- (void)invalidate;
- (void)orderAbove:(unsigned)contextId;
@end

@protocol LPBubbleHost <NSObject>
- (void)registerWindowWithContextID:(unsigned)contextId atLevel:(double)level;
- (void)unregisterWindowWithContextID:(unsigned)contextId;
@end

@implementation LPMarqueeBubble {
    id<LPBubbleHost> _host;
    id<LPBubbleContext> _context;
    CALayer *_root;
    CALayer *_plane;
    CALayer *_card;
    CALayer *_topBorder;
    CALayer *_bottomBorder;
    CALayer *_leftBorder;
    CALayer *_rightBorder;
    CALayer *_shadowLayer;
    CALayer *_pointer;
    CATextLayer *_titleLayer;
    CALayer *_marqueeClip;
    CATextLayer *_marqueeA;
    CATextLayer *_marqueeB;
    NSString *_activeHeadline;
    NSString *_activeMarquee;
    NSString *_pendingMarquee;
    BOOL _isAnimatingMarquee;
    NSTimeInterval _lastMarqueeSwap;
    unsigned _registeredID;
}

- (instancetype)initWithHost:(id)host {
    if (!(self = [super init])) return nil;
    _host = host;
    [self setupCanvas];
    return self;
}

- (unsigned)contextID {
    return _context ? [_context contextId] : 0;
}

- (void)setupCanvas {
    Class<LPBubbleContext> cls = (Class)NSClassFromString(@"CAContext");
    CFStringRef const *ignore = dlsym(RTLD_DEFAULT, "kCAContextIgnoresHitTest");
    CFStringRef const *display = dlsym(RTLD_DEFAULT, "kCAContextDisplayable");
    if (!ignore || !display || ![cls respondsToSelector:@selector(remoteContextWithOptions:)]) return;
    BOOL directDisplay = (_host == nil);
    _context = [cls remoteContextWithOptions:@{
        (__bridge NSString *)*ignore: @YES,
        (__bridge NSString *)*display: @(directDisplay)
    }];
    if (!_context) return;
    if (directDisplay) {
        if ([_context respondsToSelector:@selector(setLevel:)]) {
            _context.level = (float)(UIWindowLevelStatusBar + 200.0);
        }
        if ([_context respondsToSelector:@selector(orderAbove:)]) {
            [_context orderAbove:0];
        }
    }

    _root = [CALayer layer];
    _root.anchorPoint = CGPointZero;
    _root.position = CGPointZero;
    _root.hidden = YES;

    _plane = [CALayer layer];
    [_root addSublayer:_plane];

    _shadowLayer = [CALayer layer];
    _shadowLayer.backgroundColor = [UIColor colorWithWhite:0 alpha:0.42].CGColor;
    [_plane addSublayer:_shadowLayer];

    _card = [CALayer layer];
    _card.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.15 alpha:0.95].CGColor;
    [_plane addSublayer:_card];

    _topBorder = [CALayer layer];
    _bottomBorder = [CALayer layer];
    _leftBorder = [CALayer layer];
    _rightBorder = [CALayer layer];
    for (CALayer *border in @[_topBorder, _bottomBorder, _leftBorder, _rightBorder]) {
        [_card addSublayer:border];
    }

    _pointer = [CALayer layer];
    [_plane addSublayer:_pointer];

    UIFont *titleFont = LPPixelFont(11, YES);
    _titleLayer = [CATextLayer layer];
    _titleLayer.font = (__bridge CFTypeRef)titleFont;
    _titleLayer.fontSize = 11;
    _titleLayer.foregroundColor = [UIColor colorWithRed:0.78 green:0.86 blue:1.0 alpha:1.0].CGColor;
    _titleLayer.truncationMode = kCATruncationEnd;
    _titleLayer.wrapped = NO;
    [_card addSublayer:_titleLayer];

    _marqueeClip = [CALayer layer];
    _marqueeClip.masksToBounds = YES;
    [_card addSublayer:_marqueeClip];

    UIFont *bodyFont = LPPixelFont(11, NO);
    _marqueeA = [CATextLayer layer];
    _marqueeA.font = (__bridge CFTypeRef)bodyFont;
    _marqueeA.fontSize = 11;
    _marqueeA.foregroundColor = [UIColor colorWithRed:0.98 green:0.97 blue:0.94 alpha:1.0].CGColor;
    _marqueeA.wrapped = NO;

    _marqueeB = [CATextLayer layer];
    _marqueeB.font = (__bridge CFTypeRef)bodyFont;
    _marqueeB.fontSize = 11;
    _marqueeB.foregroundColor = _marqueeA.foregroundColor;
    _marqueeB.wrapped = NO;

    [_marqueeClip addSublayer:_marqueeA];
    [_marqueeClip addSublayer:_marqueeB];

    _context.layer = _root;
    if (_host && _context.contextId && !_registeredID) {
        _registeredID = _context.contextId;
        [_host registerWindowWithContextID:_registeredID atLevel:UIWindowLevelStatusBar + 10.0];
    }
}

- (void)rebindDisplayContext {
    [self rebindWithHost:_host];
}

- (void)rebindWithHost:(id)host {
    if (_registeredID && [_host respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
        [_host unregisterWindowWithContextID:_registeredID];
    }
    _registeredID = 0;
    _host = host;
    if (!_root) return;

    Class<LPBubbleContext> cls = (Class)NSClassFromString(@"CAContext");
    CFStringRef const *ignore = dlsym(RTLD_DEFAULT, "kCAContextIgnoresHitTest");
    CFStringRef const *display = dlsym(RTLD_DEFAULT, "kCAContextDisplayable");
    if (!ignore || !display || ![cls respondsToSelector:@selector(remoteContextWithOptions:)]) return;
    if (_context) {
        _context.layer = nil;
        [_context invalidate];
        _context = nil;
    }
    BOOL directDisplay = (_host == nil);
    _context = [cls remoteContextWithOptions:@{
        (__bridge NSString *)*ignore: @YES,
        (__bridge NSString *)*display: @(directDisplay)
    }];
    if (!_context) return;
    if (directDisplay) {
        if ([_context respondsToSelector:@selector(setLevel:)]) {
            _context.level = (float)(UIWindowLevelStatusBar + 200.0);
        }
        if ([_context respondsToSelector:@selector(orderAbove:)]) {
            [_context orderAbove:0];
        }
    }
    _context.layer = _root;
    if (_host && _context.contextId) {
        _registeredID = _context.contextId;
        [_host registerWindowWithContextID:_registeredID atLevel:UIWindowLevelStatusBar + 10.0];
    }
    [CATransaction flush];
}

- (void)reregisterWithHost {
    if (!_host || !_context) return;
    unsigned cid = _context.contextId;
    if (!cid) return;
    if (_registeredID && [_host respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
        [_host unregisterWindowWithContextID:_registeredID];
    }
    _registeredID = cid;
    [_host registerWindowWithContextID:_registeredID atLevel:UIWindowLevelStatusBar + 10.0];
}

- (CGColorRef)accentColorForMood:(LPMood)mood urgent:(BOOL)urgent {
    if (urgent || mood == LPMoodNeedsInput) {
        return [UIColor colorWithRed:0.96 green:0.65 blue:0.18 alpha:1.0].CGColor;
    }
    if (mood == LPMoodSad) {
        return [UIColor colorWithRed:0.95 green:0.35 blue:0.42 alpha:1.0].CGColor;
    }
    if (mood == LPMoodHappy) {
        return [UIColor colorWithRed:0.35 green:0.82 blue:0.60 alpha:1.0].CGColor;
    }
    if (mood == LPMoodRetrying) {
        return [UIColor colorWithRed:0.92 green:0.78 blue:0.30 alpha:1.0].CGColor;
    }
    return [UIColor colorWithRed:0.44 green:0.55 blue:0.82 alpha:1.0].CGColor;
}

- (void)showWithHeadline:(NSString *)headline
                 marquee:(NSString *)marquee
                    mood:(LPMood)mood
             anchorFrame:(CGRect)petFrame
              canvasSize:(CGSize)canvasSize
                   scale:(CGFloat)scale
                   angle:(CGFloat)angle
                   fixed:(CGSize)fixedSize
               badgeText:(NSString *)badgeText
             badgeUrgent:(BOOL)badgeUrgent {
    if (!_context) return;
    _visible = YES;
    if (_host == nil) {
        if ([_context respondsToSelector:@selector(setLevel:)]) {
            _context.level = (float)(UIWindowLevelStatusBar + 200.0);
        }
        if ([_context respondsToSelector:@selector(orderAbove:)]) {
            [_context orderAbove:0];
        }
    }

    NSString *titleText = badgeText.length
        ? [NSString stringWithFormat:@"[%@] %@", badgeText, headline]
        : (headline.length ? headline : @"Luros");
    NSString *bodyText = marquee.length ? marquee : @" ";

    UIFont *titleFont = LPPixelFont(11, YES);
    UIFont *bodyFont = LPPixelFont(11, NO);
    CGFloat maxBubbleW = MIN(220.0, MAX(140.0, canvasSize.width - 24.0));
    CGFloat padX = 8.0;
    CGFloat titleW = ceil([titleText sizeWithAttributes:@{NSFontAttributeName: titleFont}].width);
    CGFloat bodyW = ceil([bodyText sizeWithAttributes:@{NSFontAttributeName: bodyFont}].width);
    CGFloat bubbleW = MIN(maxBubbleW, MAX(118.0, MAX(titleW, bodyW) + padX * 2));
    CGFloat bubbleH = 38.0;

    CGFloat x = CGRectGetMidX(petFrame) - bubbleW * 0.5;
    x = fmax(8.0, fmin(canvasSize.width - bubbleW - 8.0, x));
    BOOL placeAbove = (CGRectGetMinY(petFrame) >= bubbleH + 14.0);
    CGFloat y = placeAbove
        ? (CGRectGetMinY(petFrame) - bubbleH - 7.0)
        : (CGRectGetMaxY(petFrame) + 7.0);
    y = fmax(8.0, fmin(canvasSize.height - bubbleH - 8.0, y));

    CGColorRef accent = [self accentColorForMood:mood urgent:badgeUrgent];
    CGColorRef titleColor = (badgeUrgent || mood == LPMoodNeedsInput)
        ? [UIColor colorWithRed:1.0 green:0.80 blue:0.42 alpha:1.0].CGColor
        : (mood == LPMoodSad
           ? [UIColor colorWithRed:1.0 green:0.60 blue:0.65 alpha:1.0].CGColor
           : [UIColor colorWithRed:0.75 green:0.86 blue:1.0 alpha:1.0].CGColor);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    _root.hidden = NO;
    _root.bounds = (CGRect){CGPointZero, fixedSize};
    _root.affineTransform = (_host == nil) ? CGAffineTransformMakeScale(scale, scale) : CGAffineTransformIdentity;
    _root.contentsScale = _plane.contentsScale = _card.contentsScale = scale;
    _titleLayer.contentsScale = _marqueeA.contentsScale = _marqueeB.contentsScale = scale;

    _plane.bounds = (CGRect){CGPointZero, canvasSize};
    _plane.position = CGPointMake(fixedSize.width / 2, fixedSize.height / 2);
    _plane.affineTransform = CGAffineTransformMakeRotation(angle);

    _card.frame = CGRectMake(round(x), round(y), round(bubbleW), bubbleH);
    _shadowLayer.frame = CGRectOffset(_card.frame, 2, 2);

    CGFloat bw = 2.0;
    _topBorder.frame = CGRectMake(0, 0, bubbleW, bw);
    _bottomBorder.frame = CGRectMake(0, bubbleH - bw, bubbleW, bw);
    _leftBorder.frame = CGRectMake(0, 0, bw, bubbleH);
    _rightBorder.frame = CGRectMake(bubbleW - bw, 0, bw, bubbleH);
    for (CALayer *border in @[_topBorder, _bottomBorder, _leftBorder, _rightBorder]) {
        border.backgroundColor = accent;
    }

    CGFloat ptrX = fmax(x + 10.0, fmin(x + bubbleW - 14.0, CGRectGetMidX(petFrame) - 2.0));
    CGFloat ptrY = placeAbove ? (CGRectGetMaxY(_card.frame)) : (CGRectGetMinY(_card.frame) - 4.0);
    _pointer.frame = CGRectMake(round(ptrX), round(ptrY), 4, 4);
    _pointer.backgroundColor = accent;

    _titleLayer.foregroundColor = titleColor;
    _titleLayer.frame = CGRectMake(padX, 4.0, bubbleW - padX * 2, 14.0);
    if (![_activeHeadline isEqualToString:titleText]) {
        _activeHeadline = titleText.copy;
        _titleLayer.string = titleText;
    }

    CGFloat clipW = bubbleW - padX * 2;
    _marqueeClip.frame = CGRectMake(padX, 20.0, clipW, 14.0);

    [CATransaction commit];

    [self updateMarqueeText:bodyText font:bodyFont clipWidth:clipW];
}

- (void)updateMarqueeText:(NSString *)text font:(UIFont *)font clipWidth:(CGFloat)clipW {
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    // Avoid restarting a running marquee on every token; coalesce updates gently.
    if (_isAnimatingMarquee && _activeMarquee.length &&
        ![_activeMarquee isEqualToString:text] &&
        (now - _lastMarqueeSwap) < 2.2) {
        _pendingMarquee = text.copy;
        return;
    }
    NSString *resolved = text;
    if ([_activeMarquee isEqualToString:resolved] && _marqueeA.frame.size.width > 0) {
        return;
    }
    _activeMarquee = resolved.copy;
    _pendingMarquee = nil;
    _lastMarqueeSwap = now;

    CGFloat textW = ceil([resolved sizeWithAttributes:@{NSFontAttributeName: font}].width);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [_marqueeA removeAnimationForKey:@"marquee.scroll"];
    [_marqueeB removeAnimationForKey:@"marquee.scroll"];
    _marqueeA.string = resolved;

    if (textW <= clipW) {
        _isAnimatingMarquee = NO;
        _marqueeA.frame = CGRectMake(0, 0, clipW, 14.0);
        _marqueeB.hidden = YES;
        [CATransaction commit];
        return;
    }

    _isAnimatingMarquee = YES;
    CGFloat gap = 36.0;
    CGFloat cycle = textW + gap;
    _marqueeA.frame = CGRectMake(0, 0, textW, 14.0);
    _marqueeB.hidden = NO;
    _marqueeB.string = resolved;
    _marqueeB.frame = CGRectMake(cycle, 0, textW, 14.0);
    [CATransaction commit];

    CFTimeInterval duration = fmax(3.0, cycle / 42.0);
    CABasicAnimation *animA = [CABasicAnimation animationWithKeyPath:@"position.x"];
    animA.fromValue = @(_marqueeA.position.x);
    animA.toValue = @(_marqueeA.position.x - cycle);
    animA.duration = duration;
    animA.repeatCount = HUGE_VALF;

    CABasicAnimation *animB = [CABasicAnimation animationWithKeyPath:@"position.x"];
    animB.fromValue = @(_marqueeB.position.x);
    animB.toValue = @(_marqueeB.position.x - cycle);
    animB.duration = duration;
    animB.repeatCount = HUGE_VALF;

    [_marqueeA addAnimation:animA forKey:@"marquee.scroll"];
    [_marqueeB addAnimation:animB forKey:@"marquee.scroll"];
}

- (void)hide {
    _visible = NO;
    if (!_root) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _root.hidden = YES;
    [_marqueeA removeAnimationForKey:@"marquee.scroll"];
    [_marqueeB removeAnimationForKey:@"marquee.scroll"];
    [CATransaction commit];
    _isAnimatingMarquee = NO;
}

- (void)close {
    [self hide];
    if (_registeredID && [_host respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
        [_host unregisterWindowWithContextID:_registeredID];
    }
    _registeredID = 0;
    if (_context) {
        _context.layer = nil;
        [_context invalidate];
        _context = nil;
    }
    _root = nil;
    _host = nil;
}
@end
