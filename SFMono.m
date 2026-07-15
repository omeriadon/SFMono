#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import <stdatomic.h>

typedef NSFont *(*FontWithNameIMP)(id, SEL, NSString *, CGFloat);
typedef NSFont *(*FontWithDescriptorIMP)(id, SEL, NSFontDescriptor *, CGFloat);

static FontWithNameIMP originalFontWithName;
static FontWithDescriptorIMP originalFontWithDescriptor;
static CTFontRef (*originalCTFontCreateWithName)(CFStringRef, CGFloat, const CGAffineTransform *);
static CTFontRef (*originalCTFontCreateUIFontForLanguage)(CTFontUIFontType, CGFloat, CFStringRef);
static CTFontRef (*originalCTFontCreateWithFontDescriptor)(CTFontDescriptorRef,
                                                          CGFloat,
                                                          const CGAffineTransform *);
static CTLineRef (*originalCTLineCreateWithAttributedString)(CFAttributedStringRef);
static CTTypesetterRef (*originalCTTypesetterCreateWithAttributedString)(CFAttributedStringRef);
static CTFramesetterRef (*originalCTFramesetterCreateWithAttributedString)(CFAttributedStringRef);
static void (*originalLayerSetContents)(CALayer *, SEL, id);
static __thread BOOL isResolvingReplacement;
static id fontPreferenceObserver;
static const void *clockAnimationTimestampKey = &clockAnimationTimestampKey;

typedef NS_ENUM(int, FontFamilyChoice) {
    FontFamilyChoiceSFMono,
    FontFamilyChoiceSFPro,
    FontFamilyChoiceSFCompactRounded,
};

static _Atomic(int) selectedFontFamily = FontFamilyChoiceSFMono;
static NSString *const fontPreferenceDomain = @"com.omeriadon.SFMonoSettings";
static NSString *const fontPreferenceKey = @"FontFamily";
static NSString *const fontPreferenceNotification =
    @"com.omeriadon.SFMonoSettings.fontFamilyChanged";

typedef bool (*GumInterceptorReplaceIMP)(void *, void *, void *, void *, void **);
typedef void (*GumInterceptorTransactionIMP)(void *);

static CGFloat EffectiveSize(CGFloat size) {
    return size > 0.0 ? size : [NSFont systemFontSize];
}

static NSString *FaceSuffix(NSFontWeight weight) {
    NSString *suffix;

    if (weight >= NSFontWeightHeavy) {
        suffix = @"Heavy";
    } else if (weight >= NSFontWeightBold) {
        suffix = @"Bold";
    } else if (weight >= NSFontWeightSemibold) {
        suffix = @"Semibold";
    } else if (weight >= NSFontWeightMedium) {
        suffix = @"Medium";
    } else if (weight <= NSFontWeightThin) {
        suffix = @"Light";
    } else if (weight <= NSFontWeightLight) {
        suffix = @"Light";
    } else {
        suffix = @"Regular";
    }

    return suffix;
}

static NSString *FaceForFamily(FontFamilyChoice family,
                               NSFontWeight weight,
                               BOOL italic) {
    NSString *prefix;
    switch (family) {
        case FontFamilyChoiceSFPro:
            prefix = @"SFPro";
            break;
        case FontFamilyChoiceSFCompactRounded:
            prefix = @"SFCompactRounded";
            break;
        case FontFamilyChoiceSFMono:
        default:
            prefix = @"SFMono";
            break;
    }
    return [NSString stringWithFormat:@"%@-%@%@",
                                      prefix,
                                      FaceSuffix(weight),
                                      italic ? @"Italic" : @""];
}

static NSString *MenloFace(NSFontWeight weight, BOOL italic) {
    BOOL bold = weight >= NSFontWeightSemibold;
    if (bold && italic) {
        return @"Menlo-BoldItalic";
    }
    if (bold) {
        return @"Menlo-Bold";
    }
    if (italic) {
        return @"Menlo-Italic";
    }
    return @"Menlo-Regular";
}

static NSString *CourierFace(NSFontWeight weight, BOOL italic) {
    BOOL bold = weight >= NSFontWeightSemibold;
    if (bold && italic) {
        return @"Courier-BoldOblique";
    }
    if (bold) {
        return @"Courier-Bold";
    }
    if (italic) {
        return @"Courier-Oblique";
    }
    return @"Courier";
}

static NSString *RoundedFallbackFace(NSFontWeight weight, BOOL italic) {
    return [NSString stringWithFormat:@"SFProRounded-%@%@",
                                      FaceSuffix(weight),
                                      italic ? @"Italic" : @""];
}

static FontFamilyChoice CurrentFontFamily(void) {
    return (FontFamilyChoice)atomic_load(&selectedFontFamily);
}

static void ReloadFontPreference(void) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)fontPreferenceDomain);
    NSString *storedValue = CFBridgingRelease(CFPreferencesCopyAppValue(
        (__bridge CFStringRef)fontPreferenceKey,
        (__bridge CFStringRef)fontPreferenceDomain));

    FontFamilyChoice choice = FontFamilyChoiceSFMono;
    if ([storedValue isEqualToString:@"sfPro"]) {
        choice = FontFamilyChoiceSFPro;
    } else if ([storedValue isEqualToString:@"sfCompactRounded"]) {
        choice = FontFamilyChoiceSFCompactRounded;
    }
    atomic_store(&selectedFontFamily, choice);
}

static void ObserveFontPreference(void) {
    ReloadFontPreference();
    fontPreferenceObserver = [NSDistributedNotificationCenter.defaultCenter
        addObserverForName:fontPreferenceNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *notification) {
        ReloadFontPreference();
    }];
}

static NSFontWeight WeightForFont(NSFont *font, NSString *requestedName) {
    NSNumber *descriptorWeight = font.fontDescriptor.fontAttributes[NSFontTraitsAttribute][NSFontWeightTrait];
    if (descriptorWeight != nil) {
        return descriptorWeight.doubleValue;
    }

    NSString *name = requestedName.lowercaseString;
    if ([name containsString:@"heavy"] || [name containsString:@"black"]) {
        return NSFontWeightHeavy;
    }
    if ([name containsString:@"bold"]) {
        return NSFontWeightBold;
    }
    if ([name containsString:@"semibold"] || [name containsString:@"demibold"]) {
        return NSFontWeightSemibold;
    }
    if ([name containsString:@"medium"]) {
        return NSFontWeightMedium;
    }
    if ([name containsString:@"light"] || [name containsString:@"thin"]) {
        return NSFontWeightLight;
    }
    return NSFontWeightRegular;
}

static NSFont *ResolveSFMono(CGFloat size, NSFontWeight weight, BOOL italic) {
    size = EffectiveSize(size);
    FontFamilyChoice family = CurrentFontFamily();
    NSString *face = FaceForFamily(family, weight, italic);

    BOOL wasResolvingReplacement = isResolvingReplacement;
    isResolvingReplacement = YES;
    NSFont *font = originalFontWithName((id)NSFont.class,
                                        @selector(fontWithName:size:),
                                        face,
                                        size);
    if (font == nil && italic) {
        font = originalFontWithName((id)NSFont.class,
                                    @selector(fontWithName:size:),
                                    FaceForFamily(family, weight, NO),
                                    size);
    }
    if (font == nil) {
        font = originalFontWithName((id)NSFont.class,
                                    @selector(fontWithName:size:),
                                    MenloFace(weight, italic),
                                    size);
    }
    if (font == nil) {
        font = originalFontWithName((id)NSFont.class,
                                    @selector(fontWithName:size:),
                                    CourierFace(weight, italic),
                                    size);
    }
    if (font == nil) {
        font = originalFontWithName((id)NSFont.class,
                                    @selector(fontWithName:size:),
                                    RoundedFallbackFace(weight, italic),
                                    size);
    }

    if (font != nil) {
        NSArray<NSFontDescriptor *> *cascade = @[
            [NSFontDescriptor fontDescriptorWithName:MenloFace(weight, italic) size:size],
            [NSFontDescriptor fontDescriptorWithName:CourierFace(weight, italic) size:size],
            [NSFontDescriptor fontDescriptorWithName:RoundedFallbackFace(weight, italic)
                                                 size:size],
        ];
        NSFontDescriptor *descriptor = [font.fontDescriptor fontDescriptorByAddingAttributes:@{
            NSFontCascadeListAttribute: cascade,
        }];
        NSFont *cascadedFont = originalFontWithDescriptor((id)NSFont.class,
                                                          @selector(fontWithDescriptor:size:),
                                                          descriptor,
                                                          size);
        if (cascadedFont != nil) {
            font = cascadedFont;
        }
    }
    isResolvingReplacement = wasResolvingReplacement;

    return font;
}

static CTFontRef ResolveCTSFMono(CGFloat size, NSFontWeight weight, BOOL italic) {
    size = size > 0.0 ? size : 13.0;
    FontFamilyChoice family = CurrentFontFamily();
    NSString *primaryFace = FaceForFamily(family, weight, italic);

    NSArray *cascade = @[
        CFBridgingRelease(CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)@{
            (__bridge NSString *)kCTFontNameAttribute: MenloFace(weight, italic),
            (__bridge NSString *)kCTFontSizeAttribute: @(size),
        })),
        CFBridgingRelease(CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)@{
            (__bridge NSString *)kCTFontNameAttribute: CourierFace(weight, italic),
            (__bridge NSString *)kCTFontSizeAttribute: @(size),
        })),
        CFBridgingRelease(CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)@{
            (__bridge NSString *)kCTFontNameAttribute: RoundedFallbackFace(weight, italic),
            (__bridge NSString *)kCTFontSizeAttribute: @(size),
        })),
    ];
    CTFontDescriptorRef descriptor = CTFontDescriptorCreateWithAttributes(
        (__bridge CFDictionaryRef)@{
            (__bridge NSString *)kCTFontNameAttribute: primaryFace,
            (__bridge NSString *)kCTFontSizeAttribute: @(size),
            (__bridge NSString *)kCTFontCascadeListAttribute: cascade,
        });
    CTFontRef font = originalCTFontCreateWithFontDescriptor(descriptor, size, NULL);
    CFRelease(descriptor);

    if (font == NULL && italic) {
        font = originalCTFontCreateWithName(
            (__bridge CFStringRef)FaceForFamily(family, weight, NO), size, NULL);
    }
    if (font == NULL) {
        font = originalCTFontCreateWithName(
            (__bridge CFStringRef)MenloFace(weight, italic), size, NULL);
    }
    if (font == NULL) {
        font = originalCTFontCreateWithName(
            (__bridge CFStringRef)CourierFace(weight, italic), size, NULL);
    }
    if (font == NULL) {
        font = originalCTFontCreateWithName(
            (__bridge CFStringRef)RoundedFallbackFace(weight, italic), size, NULL);
    }
    return font;
}

static void FontProperties(CTFontRef font,
                           NSString *requestedName,
                           NSFontWeight *weight,
                           BOOL *italic) {
    *weight = NSFontWeightRegular;
    *italic = NO;

    if (font != NULL) {
        NSDictionary *traits = CFBridgingRelease(CTFontCopyTraits(font));
        NSNumber *fontWeight = traits[(__bridge NSString *)kCTFontWeightTrait];
        if (fontWeight != nil) {
            *weight = fontWeight.doubleValue;
        }
        CTFontSymbolicTraits symbolicTraits = CTFontGetSymbolicTraits(font);
        *italic = (symbolicTraits & kCTFontItalicTrait) != 0;
    }

    NSString *lowercaseName = requestedName.lowercaseString;
    if ([lowercaseName containsString:@"italic"] ||
        [lowercaseName containsString:@"oblique"]) {
        *italic = YES;
    }
}

static CTFontRef ReplacementCTFontCreateWithName(CFStringRef name,
                                                  CGFloat size,
                                                  const CGAffineTransform *matrix) {
    if (isResolvingReplacement) {
        return originalCTFontCreateWithName(name, size, matrix);
    }

    isResolvingReplacement = YES;
    CTFontRef original = originalCTFontCreateWithName(name, size, matrix);
    isResolvingReplacement = NO;

    NSFontWeight weight;
    BOOL italic;
    FontProperties(original, (__bridge NSString *)name, &weight, &italic);
    if (original != NULL) {
        CFRelease(original);
    }
    return ResolveCTSFMono(size, weight, italic);
}

static CTFontRef ReplacementCTFontCreateUIFontForLanguage(CTFontUIFontType fontType,
                                                           CGFloat size,
                                                           CFStringRef language) {
    if (isResolvingReplacement) {
        return originalCTFontCreateUIFontForLanguage(fontType, size, language);
    }

    isResolvingReplacement = YES;
    CTFontRef original = originalCTFontCreateUIFontForLanguage(fontType, size, language);
    isResolvingReplacement = NO;

    NSFontWeight weight;
    BOOL italic;
    FontProperties(original, nil, &weight, &italic);
    CGFloat resolvedSize = size;
    if (original != NULL) {
        if (resolvedSize <= 0.0) {
            resolvedSize = CTFontGetSize(original);
        }
        CFRelease(original);
    }
    return ResolveCTSFMono(resolvedSize, weight, italic);
}

static CTFontRef ReplacementCTFontCreateWithFontDescriptor(CTFontDescriptorRef descriptor,
                                                            CGFloat size,
                                                            const CGAffineTransform *matrix) {
    if (isResolvingReplacement) {
        return originalCTFontCreateWithFontDescriptor(descriptor, size, matrix);
    }

    isResolvingReplacement = YES;
    CTFontRef original = originalCTFontCreateWithFontDescriptor(descriptor, size, matrix);
    isResolvingReplacement = NO;

    NSFontWeight weight;
    BOOL italic;
    FontProperties(original, nil, &weight, &italic);
    CGFloat resolvedSize = size;
    if (original != NULL) {
        if (resolvedSize <= 0.0) {
            resolvedSize = CTFontGetSize(original);
        }
        CFRelease(original);
    }
    return ResolveCTSFMono(resolvedSize, weight, italic);
}

static CFAttributedStringRef CopyWithSFMonoFonts(CFAttributedStringRef attributedString) {
    if (attributedString == NULL) {
        return NULL;
    }

    NSMutableAttributedString *copy = [(__bridge NSAttributedString *)attributedString mutableCopy];
    NSRange fullRange = NSMakeRange(0, copy.length);
    NSMutableArray<NSDictionary *> *replacements = [NSMutableArray array];
    NSString *fontAttribute = (__bridge NSString *)kCTFontAttributeName;

    [copy enumerateAttribute:fontAttribute
                     inRange:fullRange
                     options:0
                  usingBlock:^(id value, NSRange range, BOOL *stop) {
        (void)stop;
        if (value == nil) {
            return;
        }

        NSFontWeight weight = NSFontWeightRegular;
        BOOL italic = NO;
        CGFloat size = 0.0;

        if ([value isKindOfClass:NSFont.class]) {
            NSFont *font = value;
            size = font.pointSize;
            weight = WeightForFont(font, font.fontName);
            italic = (font.fontDescriptor.symbolicTraits & NSFontDescriptorTraitItalic) != 0;
        } else {
            CFTypeRef fontValue = (__bridge CFTypeRef)value;
            if (CFGetTypeID(fontValue) != CTFontGetTypeID()) {
                return;
            }

            CTFontRef font = (CTFontRef)fontValue;
            size = CTFontGetSize(font);
            FontProperties(font, nil, &weight, &italic);
        }

        CTFontRef replacement = ResolveCTSFMono(size, weight, italic);
        if (replacement != NULL) {
            [replacements addObject:@{
                @"range": [NSValue valueWithRange:range],
                @"font": CFBridgingRelease(replacement),
            }];
        }
    }];

    for (NSDictionary *replacement in replacements) {
        [copy addAttribute:fontAttribute
                     value:replacement[@"font"]
                     range:[replacement[@"range"] rangeValue]];
    }

    return CFBridgingRetain(copy);
}

static CTLineRef ReplacementCTLineCreateWithAttributedString(
    CFAttributedStringRef attributedString) {
    CFAttributedStringRef replacement = CopyWithSFMonoFonts(attributedString);
    CTLineRef line = originalCTLineCreateWithAttributedString(replacement ?: attributedString);
    if (replacement != NULL) {
        CFRelease(replacement);
    }
    return line;
}

static CTTypesetterRef ReplacementCTTypesetterCreateWithAttributedString(
    CFAttributedStringRef attributedString) {
    CFAttributedStringRef replacement = CopyWithSFMonoFonts(attributedString);
    CTTypesetterRef typesetter = originalCTTypesetterCreateWithAttributedString(
        replacement ?: attributedString);
    if (replacement != NULL) {
        CFRelease(replacement);
    }
    return typesetter;
}

static CTFramesetterRef ReplacementCTFramesetterCreateWithAttributedString(
    CFAttributedStringRef attributedString) {
    CFAttributedStringRef replacement = CopyWithSFMonoFonts(attributedString);
    CTFramesetterRef framesetter = originalCTFramesetterCreateWithAttributedString(
        replacement ?: attributedString);
    if (replacement != NULL) {
        CFRelease(replacement);
    }
    return framesetter;
}

static NSFont *ReplacementFontWithName(id self, SEL command, NSString *name, CGFloat size) {
    if (isResolvingReplacement) {
        return originalFontWithName(self, command, name, size);
    }

    isResolvingReplacement = YES;
    NSFont *original = originalFontWithName(self, command, name, size);
    isResolvingReplacement = NO;

    NSFontDescriptorSymbolicTraits traits = original.fontDescriptor.symbolicTraits;
    BOOL italic = (traits & NSFontDescriptorTraitItalic) != 0 ||
                  [name.lowercaseString containsString:@"italic"] ||
                  [name.lowercaseString containsString:@"oblique"];
    return ResolveSFMono(original ? original.pointSize : size,
                         WeightForFont(original, name),
                         italic);
}

static NSFont *ReplacementFontWithDescriptor(id self,
                                              SEL command,
                                              NSFontDescriptor *descriptor,
                                              CGFloat size) {
    if (isResolvingReplacement) {
        return originalFontWithDescriptor(self, command, descriptor, size);
    }

    isResolvingReplacement = YES;
    NSFont *original = originalFontWithDescriptor(self, command, descriptor, size);
    isResolvingReplacement = NO;

    NSFontDescriptorSymbolicTraits traits = original != nil
        ? original.fontDescriptor.symbolicTraits
        : descriptor.symbolicTraits;
    NSString *name = original.fontName ?: descriptor.postscriptName;
    return ResolveSFMono(original ? original.pointSize : size,
                         WeightForFont(original, name),
                         (traits & NSFontDescriptorTraitItalic) != 0);
}

static NSFont *ReplacementRegularFont(id self, SEL command, CGFloat size) {
    (void)self;
    (void)command;
    return ResolveSFMono(size, NSFontWeightRegular, NO);
}

static NSFont *ReplacementBoldFont(id self, SEL command, CGFloat size) {
    (void)self;
    (void)command;
    return ResolveSFMono(size, NSFontWeightBold, NO);
}

static NSFont *ReplacementWeightedFont(id self,
                                       SEL command,
                                       CGFloat size,
                                       NSFontWeight weight) {
    (void)self;
    (void)command;
    return ResolveSFMono(size, weight, NO);
}

static NSFont *ReplacementWidthFont(id self, SEL command, CGFloat size, NSFontWidth width) {
    (void)self;
    (void)command;
    (void)width;
    return ResolveSFMono(size, NSFontWeightRegular, NO);
}

static NSFont *ReplacementWeightedWidthFont(id self,
                                            SEL command,
                                            CGFloat size,
                                            NSFontWeight weight,
                                            NSFontWidth width) {
    (void)self;
    (void)command;
    (void)width;
    return ResolveSFMono(size, weight, NO);
}

static BOOL IsMenuBarClockLayer(CALayer *layer) {
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.controlcenter"]) {
        return NO;
    }

    NSString *className = NSStringFromClass(layer.class);
    CGSize size = layer.bounds.size;
    return [className containsString:@"CGDrawingLayer"] &&
           size.width >= 100.0 && size.width <= 220.0 &&
           size.height >= 20.0 && size.height <= 40.0;
}

static CIFilter *ClockBlurFilter(CGFloat radius) {
    CIFilter *filter = [CIFilter filterWithName:@"CIGaussianBlur"];
    [filter setDefaults];
    [filter setName:@"clockBlur"];
    [filter setValue:@(radius) forKey:kCIInputRadiusKey];
    return filter;
}

static CAAnimation *ClockAnimation(NSString *keyPath,
                                   id fromValue,
                                   id toValue,
                                   CFTimeInterval duration) {
    CABasicAnimation *animation = [CABasicAnimation animationWithKeyPath:keyPath];
    animation.fromValue = fromValue;
    animation.toValue = toValue;
    animation.duration = duration;
    animation.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.2
                                                                               :0.8
                                                                               :0.2
                                                                               :1.0];
    return animation;
}

static void AnimateClockContents(CALayer *layer, id outgoingContents) {
    CALayer *superlayer = layer.superlayer;
    if (superlayer == nil || outgoingContents == nil) {
        return;
    }

    BOOL reduceMotion = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    CFTimeInterval duration = reduceMotion ? 0.16 : 0.34;
    NSArray *originalFilters = layer.filters;

    CALayer *outgoingLayer = [CALayer layer];
    outgoingLayer.frame = layer.frame;
    outgoingLayer.contents = outgoingContents;
    outgoingLayer.contentsGravity = layer.contentsGravity;
    outgoingLayer.contentsScale = layer.contentsScale;
    outgoingLayer.masksToBounds = layer.masksToBounds;
    [superlayer insertSublayer:outgoingLayer above:layer];

    CAAnimationGroup *outgoingGroup = [CAAnimationGroup animation];
    CAAnimationGroup *incomingGroup = [CAAnimationGroup animation];
    outgoingGroup.duration = duration;
    incomingGroup.duration = duration;

    NSMutableArray<CAAnimation *> *outgoingAnimations = [NSMutableArray arrayWithObject:
        ClockAnimation(@"opacity", @1.0, @0.0, duration)];
    NSMutableArray<CAAnimation *> *incomingAnimations = [NSMutableArray arrayWithObject:
        ClockAnimation(@"opacity", @0.0, @1.0, duration)];

    if (!reduceMotion) {
        outgoingLayer.filters = @[ClockBlurFilter(6.0)];
        layer.filters = @[ClockBlurFilter(0.0)];

        [outgoingAnimations addObjectsFromArray:@[
            ClockAnimation(@"transform.translation.y", @0.0, @(-7.0), duration),
            ClockAnimation(@"transform.scale", @1.0, @0.78, duration),
            ClockAnimation(@"filters.clockBlur.inputRadius", @0.0, @6.0, duration),
        ]];
        [incomingAnimations addObjectsFromArray:@[
            ClockAnimation(@"transform.translation.y", @7.0, @0.0, duration),
            ClockAnimation(@"transform.scale", @0.78, @1.0, duration),
            ClockAnimation(@"filters.clockBlur.inputRadius", @6.0, @0.0, duration),
        ]];
    }

    outgoingGroup.animations = outgoingAnimations;
    incomingGroup.animations = incomingAnimations;

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        [outgoingLayer removeFromSuperlayer];
        layer.filters = originalFilters;
    }];
    [outgoingLayer addAnimation:outgoingGroup forKey:@"sfmono.clock.outgoing"];
    [layer addAnimation:incomingGroup forKey:@"sfmono.clock.incoming"];
    [CATransaction commit];
}

static void ReplacementLayerSetContents(CALayer *layer, SEL command, id contents) {
    id outgoingContents = layer.contents;
    originalLayerSetContents(layer, command, contents);

    if (outgoingContents == nil || contents == nil || outgoingContents == contents ||
        !IsMenuBarClockLayer(layer)) {
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    NSNumber *lastTimestamp = objc_getAssociatedObject(layer, clockAnimationTimestampKey);
    if (lastTimestamp != nil && now - lastTimestamp.doubleValue < 0.45) {
        return;
    }
    objc_setAssociatedObject(layer,
                             clockAnimationTimestampKey,
                             @(now),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    AnimateClockContents(layer, outgoingContents);
}

static void InstallClockAnimation(void) {
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.controlcenter"]) {
        return;
    }

    Method method = class_getInstanceMethod(CALayer.class, @selector(setContents:));
    if (method != NULL) {
        originalLayerSetContents = (void (*)(CALayer *, SEL, id))method_setImplementation(
            method,
            (IMP)ReplacementLayerSetContents);
    }
}

static void ReplaceClassMethod(Class fontClass, SEL selector, IMP replacement) {
    Method method = class_getClassMethod(fontClass, selector);
    if (method != NULL) {
        method_setImplementation(method, replacement);
    }
}

static void InstallCoreTextHooks(void *gumInterceptor) {
    if (gumInterceptor == NULL) {
        return;
    }

    GumInterceptorReplaceIMP replace = (GumInterceptorReplaceIMP)dlsym(RTLD_DEFAULT,
                                                                       "gum_interceptor_replace");
    GumInterceptorTransactionIMP begin = (GumInterceptorTransactionIMP)dlsym(
        RTLD_DEFAULT, "gum_interceptor_begin_transaction");
    GumInterceptorTransactionIMP end = (GumInterceptorTransactionIMP)dlsym(
        RTLD_DEFAULT, "gum_interceptor_end_transaction");
    if (replace == NULL || begin == NULL || end == NULL) {
        return;
    }

    void *createWithName = dlsym(RTLD_DEFAULT, "CTFontCreateWithName");
    void *createUIFont = dlsym(RTLD_DEFAULT, "CTFontCreateUIFontForLanguage");
    void *createWithDescriptor = dlsym(RTLD_DEFAULT, "CTFontCreateWithFontDescriptor");
    void *createLine = dlsym(RTLD_DEFAULT, "CTLineCreateWithAttributedString");
    void *createTypesetter = dlsym(RTLD_DEFAULT, "CTTypesetterCreateWithAttributedString");
    void *createFramesetter = dlsym(RTLD_DEFAULT, "CTFramesetterCreateWithAttributedString");

    begin(gumInterceptor);
    if (createWithName != NULL) {
        replace(gumInterceptor,
                createWithName,
                (void *)ReplacementCTFontCreateWithName,
                NULL,
                (void **)&originalCTFontCreateWithName);
    }
    if (createUIFont != NULL) {
        replace(gumInterceptor,
                createUIFont,
                (void *)ReplacementCTFontCreateUIFontForLanguage,
                NULL,
                (void **)&originalCTFontCreateUIFontForLanguage);
    }
    if (createWithDescriptor != NULL) {
        replace(gumInterceptor,
                createWithDescriptor,
                (void *)ReplacementCTFontCreateWithFontDescriptor,
                NULL,
                (void **)&originalCTFontCreateWithFontDescriptor);
    }
    if (createLine != NULL) {
        replace(gumInterceptor,
                createLine,
                (void *)ReplacementCTLineCreateWithAttributedString,
                NULL,
                (void **)&originalCTLineCreateWithAttributedString);
    }
    if (createTypesetter != NULL) {
        replace(gumInterceptor,
                createTypesetter,
                (void *)ReplacementCTTypesetterCreateWithAttributedString,
                NULL,
                (void **)&originalCTTypesetterCreateWithAttributedString);
    }
    if (createFramesetter != NULL) {
        replace(gumInterceptor,
                createFramesetter,
                (void *)ReplacementCTFramesetterCreateWithAttributedString,
                NULL,
                (void **)&originalCTFramesetterCreateWithAttributedString);
    }
    end(gumInterceptor);
}

__attribute__((visibility("default")))
void LoadFunction(void *gumInterceptor) {
    (void)gumInterceptor;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class fontClass = NSClassFromString(@"NSFont");
        if (fontClass == Nil) {
            return;
        }

        Method namedMethod = class_getClassMethod(fontClass, @selector(fontWithName:size:));
        Method descriptorMethod = class_getClassMethod(fontClass, @selector(fontWithDescriptor:size:));
        if (namedMethod == NULL || descriptorMethod == NULL) {
            return;
        }

        originalFontWithName = (FontWithNameIMP)method_getImplementation(namedMethod);
        originalFontWithDescriptor = (FontWithDescriptorIMP)method_getImplementation(descriptorMethod);

        method_setImplementation(namedMethod, (IMP)ReplacementFontWithName);
        method_setImplementation(descriptorMethod, (IMP)ReplacementFontWithDescriptor);

        const SEL regularSelectors[] = {
            @selector(systemFontOfSize:),
            @selector(userFontOfSize:),
            @selector(userFixedPitchFontOfSize:),
            @selector(menuFontOfSize:),
            @selector(menuBarFontOfSize:),
            @selector(messageFontOfSize:),
            @selector(paletteFontOfSize:),
            @selector(titleBarFontOfSize:),
            @selector(toolTipsFontOfSize:),
            @selector(controlContentFontOfSize:),
            @selector(labelFontOfSize:),
        };
        for (NSUInteger index = 0; index < sizeof(regularSelectors) / sizeof(regularSelectors[0]); index++) {
            ReplaceClassMethod(fontClass, regularSelectors[index], (IMP)ReplacementRegularFont);
        }

        ReplaceClassMethod(fontClass, @selector(boldSystemFontOfSize:), (IMP)ReplacementBoldFont);
        ReplaceClassMethod(fontClass,
                           @selector(systemFontOfSize:weight:),
                           (IMP)ReplacementWeightedFont);
        ReplaceClassMethod(fontClass,
                           @selector(monospacedSystemFontOfSize:weight:),
                           (IMP)ReplacementWeightedFont);
        ReplaceClassMethod(fontClass,
                           @selector(monospacedDigitSystemFontOfSize:weight:),
                           (IMP)ReplacementWeightedFont);
        ReplaceClassMethod(fontClass,
                           @selector(systemFontOfSize:width:),
                           (IMP)ReplacementWidthFont);
        ReplaceClassMethod(fontClass,
                           @selector(systemFontOfSize:weight:width:),
                           (IMP)ReplacementWeightedWidthFont);

        InstallCoreTextHooks(gumInterceptor);
        InstallClockAnimation();
        ObserveFontPreference();
    });
}
