// SPDX-License-Identifier: MIT
#import "LPFont.h"
#import <CoreText/CoreText.h>

static NSString *gRegisteredFontName = nil;

static void LPRegisterBundledPixelFont(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *bundle = NSBundle.mainBundle;
        NSURL *url = [bundle URLForResource:@"ark-pixel-12px-proportional-zh_hans"
                              withExtension:@"ttf"];
        if (!url) {
            url = [bundle URLForResource:@"ark-pixel-12px-proportional-zh_hans"
                           withExtension:@"ttf"
                            subdirectory:@"Fonts"];
        }
        if (!url) return;
        CFErrorRef regError = NULL;
        CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &regError);
        if (regError) CFRelease(regError);

        NSArray *descriptors = (__bridge_transfer NSArray *)CTFontManagerCreateFontDescriptorsFromURL((__bridge CFURLRef)url);
        for (UIFontDescriptor *desc in descriptors) {
            NSString *psName = [desc objectForKey:UIFontDescriptorNameAttribute];
            if (psName.length) {
                gRegisteredFontName = psName.copy;
                break;
            }
        }
        if (!gRegisteredFontName.length) {
            for (NSString *family in UIFont.familyNames) {
                if ([family.lowercaseString containsString:@"ark"] && [family.lowercaseString containsString:@"pixel"]) {
                    NSString *name = [UIFont fontNamesForFamilyName:family].firstObject;
                    if (name.length) {
                        gRegisteredFontName = name.copy;
                        break;
                    }
                }
            }
        }
    });
}

UIFont *LPPixelFont(CGFloat size, BOOL bold) {
    LPRegisterBundledPixelFont();
    if (gRegisteredFontName.length) {
        UIFont *font = [UIFont fontWithName:gRegisteredFontName size:size];
        if (font) return font;
    }
    return [UIFont monospacedSystemFontOfSize:size weight:bold ? UIFontWeightSemibold : UIFontWeightRegular];
}
