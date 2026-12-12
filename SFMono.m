#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <WebKit/WebKit.h>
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
static void (*originalLayerDisplay)(CALayer *, SEL);
static __thread BOOL isResolvingReplacement;
static id fontPreferenceObserver;
static NSTimer *clockUpdateTimer;
static NSTimer *raycastStyleTimer;
static const void *clockOverlayKey = &clockOverlayKey;
static const void *clockTextLayerKey = &clockTextLayerKey;
static const void *clockTextValueKey = &clockTextValueKey;
static const void *raycastUserScriptKey = &raycastUserScriptKey;

typedef NS_ENUM(int, FontFamilyChoice) {
    FontFamilyChoiceSFMono,
    FontFamilyChoiceSFPro,
    FontFamilyChoiceSFProRounded,
    FontFamilyChoiceSFCompactRounded,
};

static _Atomic(int) selectedFontFamily = FontFamilyChoiceSFMono;
static NSString *const fontPreferenceDomain = @"com.omeriadon.SFMonoSettings";
static NSString *const fontPreferenceKey = @"FontFamily";
static NSString *const fontPreferenceMirrorPath =
    @"/private/var/ammonia/core/tweaks/.sfmono-font";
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
        case FontFamilyChoiceSFProRounded:
            prefix = @"SFProRounded";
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
    // Sandboxed apps can't read another app's preferences, but can read this.
    if (storedValue == nil) {
        storedValue = [[NSString stringWithContentsOfFile:fontPreferenceMirrorPath
                                                 encoding:NSUTF8StringEncoding
                                                    error:nil]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }

    FontFamilyChoice choice = FontFamilyChoiceSFMono;
    if ([storedValue isEqualToString:@"sfPro"]) {
        choice = FontFamilyChoiceSFPro;
    } else if ([storedValue isEqualToString:@"sfProRounded"]) {
        choice = FontFamilyChoiceSFProRounded;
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

static NSString *FontFileName(FontFamilyChoice family, NSFontWeight weight, BOOL italic) {
    NSString *prefix;
    switch (family) {
        case FontFamilyChoiceSFPro:
            prefix = @"SF-Pro-Text";
            break;
        case FontFamilyChoiceSFProRounded:
            prefix = @"SF-Pro-Rounded";
            break;
        case FontFamilyChoiceSFCompactRounded:
            prefix = @"SF-Compact-Rounded";
            break;
        case FontFamilyChoiceSFMono:
        default:
            prefix = @"SF-Mono";
            break;
    }
    return [NSString stringWithFormat:@"%@-%@%@.otf",
                                      prefix,
                                      FaceSuffix(weight),
                                      italic ? @"Italic" : @""];
}

// Loads the font straight from its file. Some processes, like the Dock, can't see
// installed fonts by name, and CoreText gives them Helvetica instead.
static CGFontRef FileBackedGraphicsFont(NSString *fileName) {
    static NSMutableDictionary<NSString *, id> *graphicsFonts;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        graphicsFonts = [NSMutableDictionary dictionary];
    });

    @synchronized (graphicsFonts) {
        id cached = graphicsFonts[fileName];
        if (cached != nil) {
            return cached == NSNull.null ? NULL : (__bridge CGFontRef)cached;
        }

        NSString *path = [@"/Library/Fonts" stringByAppendingPathComponent:fileName];
        CGDataProviderRef provider = CGDataProviderCreateWithFilename(path.fileSystemRepresentation);
        if (provider == NULL) {
            path = [NSHomeDirectory() stringByAppendingPathComponent:
                [@"Library/Fonts" stringByAppendingPathComponent:fileName]];
            provider = CGDataProviderCreateWithFilename(path.fileSystemRepresentation);
        }
        CGFontRef graphicsFont = NULL;
        if (provider != NULL) {
            graphicsFont = CGFontCreateWithDataProvider(provider);
            CGDataProviderRelease(provider);
        }
        graphicsFonts[fileName] = graphicsFont == NULL ? NSNull.null : CFBridgingRelease(graphicsFont);
        return graphicsFont;
    }
}

static CTFontRef CreateFileBackedFont(FontFamilyChoice family,
                                      CGFloat size,
                                      NSFontWeight weight,
                                      BOOL italic) CF_RETURNS_RETAINED {
    CGFontRef graphicsFont = FileBackedGraphicsFont(FontFileName(family, weight, italic));
    if (graphicsFont == NULL && italic) {
        graphicsFont = FileBackedGraphicsFont(FontFileName(family, weight, NO));
    }
    if (graphicsFont == NULL) {
        return NULL;
    }

    return CTFontCreateWithGraphicsFont(graphicsFont, size, NULL, NULL);
}

static NSFont *ResolveSFMono(CGFloat size, NSFontWeight weight, BOOL italic) {
    size = EffectiveSize(size);
    FontFamilyChoice family = CurrentFontFamily();
    NSString *face = FaceForFamily(family, weight, italic);

    BOOL wasResolvingReplacement = isResolvingReplacement;
    isResolvingReplacement = YES;
    CTFontRef fileBackedFont = CreateFileBackedFont(family, size, weight, italic);
    NSFont *font = fileBackedFont == NULL ? nil : CFBridgingRelease(fileBackedFont);
    if (font == nil) {
        font = originalFontWithName((id)NSFont.class,
                                    @selector(fontWithName:size:),
                                    face,
                                    size);
    }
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
    CTFontRef font = CreateFileBackedFont(family, size, weight, italic);
    if (font != NULL) {
        CTFontRef cascadedFont = CTFontCreateCopyWithAttributes(font,
                                                               size,
                                                               NULL,
                                                               descriptor);
        if (cascadedFont != NULL) {
            CFRelease(font);
            font = cascadedFont;
        }
    }
    if (font == NULL) {
        font = originalCTFontCreateWithFontDescriptor(descriptor, size, NULL);
    }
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

static NSMutableDictionary<NSString *, NSFont *> *menuBarFonts;

// The real system font. The menu bar uses these, and the replacements leave them alone.
static NSFont *MenuBarFont(CGFloat size, NSFontWeight weight, BOOL monospacedDigits) {
    size = size > 0.0 ? size : 13.0;
    NSString *key = [NSString stringWithFormat:@"%g-%g-%d", size, weight, monospacedDigits];

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        menuBarFonts = [NSMutableDictionary dictionary];
    });
    @synchronized (menuBarFonts) {
        NSFont *cached = menuBarFonts[key];
        if (cached != nil) {
            return cached;
        }
    }

    BOOL wasResolvingReplacement = isResolvingReplacement;
    isResolvingReplacement = YES;
    NSFont *font = CFBridgingRelease(CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, size, NULL));
    NSMutableDictionary *attributes = [NSMutableDictionary dictionaryWithObject:@{NSFontWeightTrait: @(weight)}
                                                                         forKey:NSFontTraitsAttribute];
    if (monospacedDigits) {
        attributes[NSFontFeatureSettingsAttribute] = @[@{
            NSFontFeatureTypeIdentifierKey: @(kNumberSpacingType),
            NSFontFeatureSelectorIdentifierKey: @(kMonospacedNumbersSelector),
        }];
    }
    NSFontDescriptor *descriptor = [font.fontDescriptor fontDescriptorByAddingAttributes:attributes];
    NSFont *weighted = CFBridgingRelease(
        CTFontCreateWithFontDescriptor((__bridge CTFontDescriptorRef)descriptor, size, NULL));
    isResolvingReplacement = wasResolvingReplacement;
    font = weighted ?: font;
    if (font == nil) {
        return nil;
    }

    @synchronized (menuBarFonts) {
        menuBarFonts[key] = font;
    }
    return font;
}

static BOOL IsMenuBarFont(id font) {
    if (menuBarFonts == nil) {
        return NO;
    }
    @synchronized (menuBarFonts) {
        for (NSFont *menuBarFont in menuBarFonts.objectEnumerator) {
            if (menuBarFont == font) {
                return YES;
            }
        }
    }
    return NO;
}

static NSFont *(*originalMenuBarItemEffectiveFont)(id, SEL);
static NSFont *(*originalStatusBarButtonCellFont)(id, SEL);

static NSFont *ReplacementMenuBarItemEffectiveFont(id self, SEL command) {
    NSFont *font = originalMenuBarItemEffectiveFont(self, command);
    return MenuBarFont(font.pointSize, WeightForFont(font, font.fontName), NO) ?: font;
}

static NSFont *ReplacementStatusBarButtonCellFont(id self, SEL command) {
    NSFont *font = originalStatusBarButtonCellFont(self, command);
    return MenuBarFont(font.pointSize, WeightForFont(font, font.fontName), NO) ?: font;
}

static void InstallMenuBarFont(void) {
    Method effectiveFont = class_getInstanceMethod(NSClassFromString(@"NSMenuBarItemView"),
                                                   NSSelectorFromString(@"_effectiveFont"));
    if (effectiveFont != NULL) {
        originalMenuBarItemEffectiveFont = (NSFont *(*)(id, SEL))method_setImplementation(
            effectiveFont,
            (IMP)ReplacementMenuBarItemEffectiveFont);
    }

    // The cell inherits -font, so it gets its own override rather than changing every cell.
    Class cellClass = NSClassFromString(@"NSStatusBarButtonCell");
    Method cellFont = class_getInstanceMethod(cellClass, @selector(font));
    if (cellFont != NULL) {
        originalStatusBarButtonCellFont = (NSFont *(*)(id, SEL))method_getImplementation(cellFont);
        if (!class_addMethod(cellClass,
                             @selector(font),
                             (IMP)ReplacementStatusBarButtonCellFont,
                             method_getTypeEncoding(cellFont))) {
            originalStatusBarButtonCellFont = (NSFont *(*)(id, SEL))method_setImplementation(
                class_getInstanceMethod(cellClass, @selector(font)),
                (IMP)ReplacementStatusBarButtonCellFont);
        }
    }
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
        if (value == nil || IsMenuBarFont(value)) {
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
    NSString *delegateName = layer.delegate == nil
        ? @""
        : NSStringFromClass([layer.delegate class]);
    CGSize size = layer.bounds.size;
    return [className containsString:@"CGDrawingLayer"] &&
           [delegateName containsString:@"SwiftUILayerDelegate"] &&
           size.width >= 90.0 && size.width <= 180.0 &&
           size.height >= 20.0 && size.height <= 35.0;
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

static NSDictionary *ClockPreferences(void) {
    return [[NSUserDefaults standardUserDefaults]
        persistentDomainForName:@"com.apple.menuextra.clock"] ?: @{};
}

static void AppendClockCharacters(
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *tokens,
    NSString *component,
    NSString *text) {
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *substring,
                                       NSRange substringRange,
                                       NSRange enclosingRange,
                                       BOOL *stop) {
        (void)enclosingRange;
        (void)stop;
        NSString *key = [NSString stringWithFormat:@"%@-%lu",
                                                   component,
                                                   (unsigned long)substringRange.location];
        [tokens addObject:@{@"key": key, @"text": substring}];
    }];
}

static NSArray<NSDictionary<NSString *, NSString *> *> *CurrentClockTokens(void) {
    NSDictionary *preferences = ClockPreferences();
    BOOL showDay = [preferences[@"ShowDayOfWeek"] boolValue];
    BOOL showDate = [preferences[@"ShowDate"] boolValue];
    BOOL showSeconds = [preferences[@"ShowSeconds"] boolValue];
    NSDate *now = NSDate.date;

    NSMutableArray<NSDictionary<NSString *, NSString *> *> *tokens = [NSMutableArray array];
    if (showDay || showDate) {
        NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
        dateFormatter.locale = NSLocale.currentLocale;
        if (showDay && showDate) {
            dateFormatter.dateFormat = @"EEE d MMM";
        } else if (showDay) {
            dateFormatter.dateFormat = @"EEE";
        } else {
            dateFormatter.dateFormat = @"d MMM";
        }
        AppendClockCharacters(tokens, @"date", [dateFormatter stringFromDate:now]);
        AppendClockCharacters(tokens, @"date-space", @" ");
    }

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = NSLocale.currentLocale;
    formatter.dateFormat = @"h";
    AppendClockCharacters(tokens, @"hour", [formatter stringFromDate:now]);
    AppendClockCharacters(tokens, @"hour-colon", @":");
    formatter.dateFormat = @"mm";
    AppendClockCharacters(tokens, @"minute", [formatter stringFromDate:now]);
    if (showSeconds) {
        AppendClockCharacters(tokens, @"minute-colon", @":");
        formatter.dateFormat = @"ss";
        AppendClockCharacters(tokens, @"second", [formatter stringFromDate:now]);
    }
    return tokens;
}

static CATextLayer *ClockTextLayer(NSString *text,
                                   NSFont *font,
                                   CGFloat tracking,
                                   CGRect frame,
                                   CGFloat scale) {
    NSDictionary *attributes = @{
        NSFontAttributeName: font,
        NSForegroundColorAttributeName: NSColor.labelColor,
        NSKernAttributeName: @(tracking),
    };
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:text
                                                                     attributes:attributes];

    CATextLayer *textLayer = [CATextLayer layer];
    textLayer.contentsScale = scale;
    textLayer.alignmentMode = kCAAlignmentLeft;
    textLayer.truncationMode = kCATruncationNone;
    textLayer.wrapped = NO;
    textLayer.string = attributed;
    textLayer.frame = frame;
    return textLayer;
}

static void AnimateClockText(CALayer *container,
                             CATextLayer *outgoingLayer,
                             CATextLayer *incomingLayer) {
    BOOL reduceMotion = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    CFTimeInterval duration = reduceMotion ? 0.16 : 0.35;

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
        incomingLayer.filters = @[ClockBlurFilter(0.0)];

        [outgoingAnimations addObjectsFromArray:@[
            ClockAnimation(@"transform.translation.y", @0.0, @(-5.0), duration),
            ClockAnimation(@"transform.scale", @1.0, @0.82, duration),
            ClockAnimation(@"filters.clockBlur.inputRadius", @0.0, @6.0, duration),
        ]];
        [incomingAnimations addObjectsFromArray:@[
            ClockAnimation(@"transform.translation.y", @5.0, @0.0, duration),
            ClockAnimation(@"transform.scale", @0.82, @1.0, duration),
            ClockAnimation(@"filters.clockBlur.inputRadius", @6.0, @0.0, duration),
        ]];
    }

    outgoingGroup.animations = outgoingAnimations;
    incomingGroup.animations = incomingAnimations;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    outgoingLayer.opacity = 0.0;
    incomingLayer.opacity = 1.0;
    if (!reduceMotion) {
        CATransform3D outgoingTransform = CATransform3DMakeTranslation(0.0, -5.0, 0.0);
        outgoingLayer.transform = CATransform3DScale(outgoingTransform, 0.82, 0.82, 1.0);
        incomingLayer.transform = CATransform3DIdentity;
    }
    [CATransaction commit];

    [CATransaction begin];
    [CATransaction setCompletionBlock:^{
        [outgoingLayer removeFromSuperlayer];
    }];
    [outgoingLayer addAnimation:outgoingGroup forKey:@"sfmono.clock.outgoing"];
    [incomingLayer addAnimation:incomingGroup forKey:@"sfmono.clock.incoming"];
    [CATransaction commit];
    (void)container;
}

static void UpdateClockLayer(CALayer *clockLayer) {
    CALayer *container = objc_getAssociatedObject(clockLayer, clockOverlayKey);
    if (container == nil) {
        container = [CALayer layer];
        container.frame = clockLayer.bounds;
        container.masksToBounds = NO;
        container.contentsScale = clockLayer.contentsScale;
        [clockLayer addSublayer:container];
        objc_setAssociatedObject(clockLayer,
                                 clockOverlayKey,
                                 container,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    clockLayer.contents = nil;
    container.frame = clockLayer.bounds;

    NSMutableDictionary<NSString *, CATextLayer *> *layers =
        objc_getAssociatedObject(clockLayer, clockTextLayerKey);
    NSMutableDictionary<NSString *, NSString *> *values =
        objc_getAssociatedObject(clockLayer, clockTextValueKey);
    if (layers == nil) {
        layers = [NSMutableDictionary dictionary];
        values = [NSMutableDictionary dictionary];
        objc_setAssociatedObject(clockLayer,
                                 clockTextLayerKey,
                                 layers,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(clockLayer,
                                 clockTextValueKey,
                                 values,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    NSArray<NSDictionary<NSString *, NSString *> *> *tokens = CurrentClockTokens();
    NSFont *font = MenuBarFont(13.0, NSFontWeightSemibold, YES);
    NSDictionary *measuringAttributes = @{NSFontAttributeName: font};
    CGFloat naturalWidth = 0.0;
    NSUInteger characterCount = 0;
    for (NSDictionary<NSString *, NSString *> *token in tokens) {
        NSString *text = token[@"text"];
        naturalWidth += [text sizeWithAttributes:measuringAttributes].width;
        characterCount += text.length;
    }
    CGFloat availableWidth = MAX(1.0, clockLayer.bounds.size.width - 2.0);
    CGFloat tracking = 0.0;
    if (naturalWidth > availableWidth && characterCount > 1) {
        tracking = MAX(-2.4,
                       (availableWidth - naturalWidth) / (CGFloat)(characterCount - 1));
    }

    NSMutableArray<NSNumber *> *widths = [NSMutableArray arrayWithCapacity:tokens.count];
    CGFloat totalWidth = 0.0;
    for (NSUInteger index = 0; index < tokens.count; index++) {
        NSString *text = tokens[index][@"text"];
        CGFloat width = [text sizeWithAttributes:measuringAttributes].width;
        width = MAX(1.0, width);
        [widths addObject:@(width)];
        totalWidth += width;
    }
    totalWidth += tracking * (CGFloat)MAX(0, (NSInteger)tokens.count - 1);

    CGFloat textHeight = ceil(font.ascender - font.descender + font.leading) + 2.0;
    CGFloat x = floor((clockLayer.bounds.size.width - totalWidth) * 0.5);
    CGFloat y = floor((clockLayer.bounds.size.height - textHeight) * 0.5) + 1.5;
    NSMutableSet<NSString *> *activeKeys = [NSMutableSet setWithCapacity:tokens.count];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (NSUInteger index = 0; index < tokens.count; index++) {
        NSDictionary<NSString *, NSString *> *token = tokens[index];
        NSString *key = token[@"key"];
        NSString *text = token[@"text"];
        CGFloat width = widths[index].doubleValue;
        CGRect frame = CGRectMake(x, y, ceil(width + 1.0), textHeight);
        x += width + tracking;
        [activeKeys addObject:key];

        CATextLayer *existingLayer = layers[key];
        NSString *existingValue = values[key];
        if ([existingValue isEqualToString:text]) {
            existingLayer.frame = frame;
            continue;
        }

        CATextLayer *incomingLayer = ClockTextLayer(text,
                                                    font,
                                                    0.0,
                                                    frame,
                                                    clockLayer.contentsScale);
        [container addSublayer:incomingLayer];
        layers[key] = incomingLayer;
        values[key] = text;
        if (existingLayer != nil) {
            AnimateClockText(container, existingLayer, incomingLayer);
        }
    }

    for (NSString *key in layers.allKeys.copy) {
        if (![activeKeys containsObject:key]) {
            [layers[key] removeFromSuperlayer];
            [layers removeObjectForKey:key];
            [values removeObjectForKey:key];
        }
    }
    [CATransaction commit];
}

static void FindAndUpdateClockLayers(CALayer *layer, NSUInteger depth) {
    if (layer == nil || depth > 12) {
        return;
    }
    if (IsMenuBarClockLayer(layer)) {
        UpdateClockLayer(layer);
        return;
    }
    for (CALayer *sublayer in layer.sublayers.copy) {
        FindAndUpdateClockLayers(sublayer, depth + 1);
    }
}

static void UpdateMenuBarClocks(void) {
    for (NSWindow *window in NSApplication.sharedApplication.windows) {
        CGSize size = window.frame.size;
        if (size.width < 90.0 || size.width > 180.0 ||
            size.height < 28.0 || size.height > 42.0) {
            continue;
        }
        FindAndUpdateClockLayers(window.contentView.layer, 0);
        FindAndUpdateClockLayers(window.contentView.superview.layer, 0);
    }
}

static void ReplacementLayerDisplay(CALayer *layer, SEL command) {
    originalLayerDisplay(layer, command);
    if (objc_getAssociatedObject(layer, clockOverlayKey) != nil) {
        layer.contents = nil;
    }
}

static void InstallClockAnimation(void) {
    if (![NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.controlcenter"]) {
        return;
    }

    Method method = class_getInstanceMethod(CALayer.class, @selector(display));
    if (method != NULL) {
        originalLayerDisplay = (void (*)(CALayer *, SEL))method_setImplementation(
            method,
            (IMP)ReplacementLayerDisplay);
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UpdateMenuBarClocks();
        clockUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:0.1
                                                            repeats:YES
                                                              block:^(__unused NSTimer *timer) {
            UpdateMenuBarClocks();
        }];
        clockUpdateTimer.tolerance = 0.01;
    });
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

static NSString *RaycastFontStyleScript(void) {
    return @"(() => {"
            "const id = 'sfmono-ammonia-style';"
            "let style = document.getElementById(id);"
            "if (!style) { style = document.createElement('style'); style.id = id;"
            "(document.head || document.documentElement).appendChild(style); }"
            "style.textContent = `html, body, body *, body *::before, body *::after {"
            "font-family: 'SF Mono', 'SFMono-Regular', Menlo, monospace !important; }`;"
            "})();";
}

static void StyleRaycastWebViewsInView(NSView *view) {
    if ([view isKindOfClass:WKWebView.class]) {
        WKWebView *webView = (WKWebView *)view;
        if (objc_getAssociatedObject(webView, raycastUserScriptKey) == nil) {
            WKUserScript *userScript = [[WKUserScript alloc]
                initWithSource:RaycastFontStyleScript()
                injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                forMainFrameOnly:NO];
            [webView.configuration.userContentController addUserScript:userScript];
            objc_setAssociatedObject(webView,
                                     raycastUserScriptKey,
                                     @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [webView evaluateJavaScript:RaycastFontStyleScript() completionHandler:nil];
    }
    for (NSView *subview in view.subviews.copy) {
        StyleRaycastWebViewsInView(subview);
    }
}

static void StyleRaycastWebViews(void) {
    for (NSWindow *window in NSApplication.sharedApplication.windows) {
        StyleRaycastWebViewsInView(window.contentView);
    }
}

static void InstallRaycastStyleInjection(void) {
    StyleRaycastWebViews();
    raycastStyleTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                        repeats:YES
                                                          block:^(NSTimer *timer) {
        (void)timer;
        StyleRaycastWebViews();
    }];
}

__attribute__((visibility("default")))
void LoadFunction(void *gumInterceptor) {
    (void)gumInterceptor;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.raycast-x.macos"]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                InstallRaycastStyleInjection();
            });
            return;
        }

        // These draw the menu bar's own items, which stay in the system font.
        NSString *bundleIdentifier = NSBundle.mainBundle.bundleIdentifier;
        if ([bundleIdentifier isEqualToString:@"com.apple.controlcenter"] ||
            [bundleIdentifier isEqualToString:@"com.apple.MenuBarAgent"] ||
            [bundleIdentifier isEqualToString:@"com.apple.systemuiserver"]) {
            InstallClockAnimation();
            return;
        }

        ObserveFontPreference();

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
        InstallMenuBarFont();
    });
}
