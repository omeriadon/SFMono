#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/runtime.h>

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
static __thread BOOL isResolvingReplacement;

typedef bool (*GumInterceptorReplaceIMP)(void *, void *, void *, void *, void **);
typedef void (*GumInterceptorTransactionIMP)(void *);

static CGFloat EffectiveSize(CGFloat size) {
    return size > 0.0 ? size : [NSFont systemFontSize];
}

static NSString *SFMonoFace(NSFontWeight weight, BOOL italic) {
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

    return [NSString stringWithFormat:@"SFMono-%@%@", suffix, italic ? @"Italic" : @""];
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
    NSString *face = SFMonoFace(weight, italic);

    BOOL wasResolvingReplacement = isResolvingReplacement;
    isResolvingReplacement = YES;
    NSFont *font = originalFontWithName((id)NSFont.class,
                                        @selector(fontWithName:size:),
                                        face,
                                        size);
    if (font == nil && italic) {
        font = originalFontWithName((id)NSFont.class,
                                    @selector(fontWithName:size:),
                                    SFMonoFace(weight, NO),
                                    size);
    }
    if (font == nil) {
        font = originalFontWithName((id)NSFont.class,
                                    @selector(fontWithName:size:),
                                    @"Menlo-Regular",
                                    size);
    }
    isResolvingReplacement = wasResolvingReplacement;

    return font;
}

static CTFontRef ResolveCTSFMono(CGFloat size, NSFontWeight weight, BOOL italic) {
    size = EffectiveSize(size);
    NSString *face = SFMonoFace(weight, italic);

    BOOL wasResolvingReplacement = isResolvingReplacement;
    isResolvingReplacement = YES;
    CTFontRef font = originalCTFontCreateWithName((__bridge CFStringRef)face, size, NULL);
    if (font == NULL && italic) {
        font = originalCTFontCreateWithName((__bridge CFStringRef)SFMonoFace(weight, NO),
                                            size,
                                            NULL);
    }
    if (font == NULL) {
        font = originalCTFontCreateWithName(CFSTR("Menlo-Regular"), size, NULL);
    }
    isResolvingReplacement = wasResolvingReplacement;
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
    CTFontRef original = originalCTFontCreateWithName(name, size, matrix);
    if (isResolvingReplacement) {
        return original;
    }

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
    CTFontRef original = originalCTFontCreateUIFontForLanguage(fontType, size, language);
    if (isResolvingReplacement) {
        return original;
    }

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
    CTFontRef original = originalCTFontCreateWithFontDescriptor(descriptor, size, matrix);
    if (isResolvingReplacement) {
        return original;
    }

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

        NSFont *replacement = ResolveSFMono(size, weight, italic);
        if (replacement != nil) {
            [replacements addObject:@{
                @"range": [NSValue valueWithRange:range],
                @"font": replacement,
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
    NSFont *original = originalFontWithName(self, command, name, size);
    if (isResolvingReplacement) {
        return original;
    }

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
    NSFont *original = originalFontWithDescriptor(self, command, descriptor, size);
    if (isResolvingReplacement) {
        return original;
    }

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
    });
}
