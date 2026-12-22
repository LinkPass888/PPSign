//
//  iconPoc.m
//  nmsl
//
//  Created by s s on 2026/1/15.
//

#include "iconPoc.h"
#include <dlfcn.h>

#define PrivClass(name) ((Class)objc_lookUpClass(#name))

@interface IFColor : NSObject
- (instancetype)initWithRed:(CGFloat)red green:(CGFloat)green blue:(CGFloat)blue alpha:(CGFloat)alpha;
- (instancetype)initWithCGColor:(CGColorRef)color;
@end

@interface IFBundle : NSObject
- (instancetype)initWithURL:(NSURL*)url;
- (NSDictionary*)iconDictionary;
@end

@interface IFImage : NSObject
- (CGImageRef)CGImage;
- (BOOL)isPlaceholder;
- (BOOL)isPlaceholderImage;
- (BOOL)placeholder;
@end

@interface ISImageDescriptor : NSObject
@property (nonatomic, assign, readwrite) NSInteger appearance;
@property (nonatomic, assign, readwrite) NSInteger appearanceVariant NS_AVAILABLE_IOS(18_0);
@property (nonatomic, assign, readwrite) NSUInteger specialIconOptions NS_AVAILABLE_IOS(18_0);
@property (nonatomic, assign, readwrite) BOOL drawBorder;
@property (atomic, assign, readwrite) BOOL ignoreCache;
@property (nonatomic, assign) CGFloat scale;
@property (nonatomic, strong, readwrite) IFColor *tintColor;
@property (nonatomic, assign, readwrite) NSUInteger variantOptions;
+ (instancetype)imageDescriptorNamed:(NSString *)name;
@end

@interface ISIcon : NSObject
- (CGImageRef)CGImageForImageDescriptor:(ISImageDescriptor *)imageDescriptor;
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier;
- (id)prepareImageForDescriptor:(ISImageDescriptor *)descriptor;
@end

@interface ISConcreteIcon : ISIcon
@end

// Resolves the icon through LaunchServices / IconServices by bundle ID,
// without reading the (sandbox-restricted) bundle at its on-disk path.
@interface ISBundleIdentifierIcon : ISConcreteIcon
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier;
@end

@interface ISIconFactory : ISIcon
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier;
@end

@interface ISBundleIcon : ISIcon

@property (readonly) NSString *tag;
@property (readonly) NSString *tagClass;
@property (readonly) NSString *type;
@property (readonly) NSURL *url;

+ (bool)supportsSecureCoding;

- (double)_aspectRatio;
- (id)_makeAppResourceProvider;
- (id)_makeDocumentResourceProvider;
- (id)description;
- (void)encodeWithCoder:(id)arg1;
- (id)initWithBundleURL:(id)arg1;
- (id)initWithBundleURL:(id)arg1 fileExtension:(id)arg2;
- (id)initWithBundleURL:(id)arg1 type:(id)arg2;
- (id)initWithBundleURL:(id)arg1 type:(id)arg2 tag:(id)arg3 tagClass:(id)arg4;
- (id)initWithCoder:(id)arg1;
- (id)makeResourceProvider;
- (id)tag;
- (id)tagClass;
- (id)type;
- (id)url;

@end

@interface ISGenerationRequest : NSObject
@property (retain) ISConcreteIcon *icon;
@property (retain) ISImageDescriptor *imageDescriptor;
@property unsigned long long lsDatabaseSequenceNumber;
@property (retain) NSUUID *lsDatabaseUUID;

+ (bool)supportsSecureCoding;

- (id)_decorationRecipeKeyFromType:(id)arg1;
- (void)encodeWithCoder:(id)arg1;
- (id)generateImage;
- (id)generateImageReturningRecordIdentifiers:(id*)arg1;
- (id)icon;
- (id)imageDescriptor;
- (id)init;
- (id)initWithCoder:(id)arg1;
- (unsigned long long)lsDatabaseSequenceNumber;
- (id)lsDatabaseUUID;
- (void)setIcon:(ISConcreteIcon*)arg1;
- (void)setImageDescriptor:(ISImageDescriptor*)arg1;
- (void)setLsDatabaseSequenceNumber:(unsigned long long)arg1;
- (void)setLsDatabaseUUID:(NSUUID*)arg1;

@end

@interface ISRecordResourceProvider : NSObject
-(id)initWithRecord:(id)arg1 options:(unsigned long long)arg2 ;
-(void)resolveResources;
-(id)suggestedRecipe;
-(void)setSuggestedRecipe:(id)suggestedRecipe;
-(void)setResourceType:(NSUInteger)type;
-(void)setIconShape:(NSUInteger)type;
@end

@interface ISiOSAppRecipe : NSObject
- (instancetype)init;
@end


@interface LSApplicationRecordFake : NSObject
@property NSBundle* bundle;
@end


@implementation LSApplicationRecordFake
- (instancetype)initWithBundle:(NSBundle *)bundle {
    self.bundle = bundle;
    return self;
}
- (BOOL)_is_canProvideIconResources {
    return YES;
}
- (NSDictionary *)iconDictionary {
    IFBundle* ifBundle = [[PrivClass(IFBundle) alloc] initWithURL:self.bundle.bundleURL];
    return [ifBundle iconDictionary];
}
- (NSURL *)iconResourceBundleURL {
    return self.bundle.bundleURL;
}
- (NSData *)persistentIdentifier {
    return [NSData data];
}
- (NSUInteger) _IS_platformToIFPlatform {
    return 4;
}
- (int)developerType {
	return 0;
}
- (id)appClipMetadata {
    return nil;
}

-(BOOL)isKindOfClass:(Class)aClass {
    const char* className = class_getName(aClass);
    if(strcmp(className, "LSBundleRecord") == 0) {
        return true;
    } else if (strcmp(className, "LSApplicationRecord") == 0) {
        return true;
    } else {
        return [super isKindOfClass:aClass];
    }
}
@end



@interface ISBundleIconFake : NSObject
@end

@implementation ISBundleIconFake

- (id)makeResourceProvider {
    NSURL* url = [(ISBundleIcon*)self url];
    NSBundle* bundle = [[NSBundle alloc] initWithURL:url];
    // to make IconServices generate an app icon, we need ISRecordResourceProvider instead of ISBundleResourceProvider, but it requires a LSApplicationRecord, so we create a fake LSApplicationRecordFake with necessary methods to make it initialize correctly
    LSApplicationRecordFake* record = [[LSApplicationRecordFake alloc] initWithBundle:bundle];
    ISRecordResourceProvider* provider = [[PrivClass(ISRecordResourceProvider) alloc] initWithRecord:record options:0];
    
    // set suggestedRecipe so -[ISRecipeFactory _recipe] skips all checks and directly use ISiOSAppRecipe
	if (@available(iOS 17.0, *)) {
		[provider setSuggestedRecipe:[[PrivClass(ISiOSAppRecipe) alloc] init]];
		[provider setResourceType:1];
	} else {
		[provider setIconShape:7];
	}
    return provider;
}

@end

@interface IFBundleFake : NSObject
@end

@implementation IFBundleFake
- (NSUInteger)platform {
    return 4;
}
@end


static void FRPrepareIconServices(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void* handle = dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_LAZY|RTLD_GLOBAL);
        assert(handle);

        method_exchangeImplementations(class_getInstanceMethod(PrivClass(ISBundleIcon), @selector(makeResourceProvider)), class_getInstanceMethod(ISBundleIconFake.class, @selector(makeResourceProvider)));
        // stop IFBundle from connecting to lsd database
        method_exchangeImplementations(class_getInstanceMethod(PrivClass(IFBundle), @selector(platform)), class_getInstanceMethod(IFBundleFake.class, @selector(platform)));
    });
}

// Shared Home Screen descriptor: appearance (light/dark), tinted variant and
// user tint color, matching the library's icon rendering.
static ISImageDescriptor *FRCreateIconDescriptor(void) {
    ISImageDescriptor *descriptor = [PrivClass(ISImageDescriptor) imageDescriptorNamed:@"com.apple.IconServices.ImageDescriptor.HomeScreen"];
    if (!descriptor) {
        return nil;
    }
    descriptor.drawBorder = YES;
    descriptor.ignoreCache = YES;
    descriptor.scale = UIScreen.mainScreen.scale;
	descriptor.tintColor =
		[[PrivClass(IFColor) alloc]
			initWithCGColor:FRCreateCGColorFromHex()];

    descriptor.variantOptions = 0;
    // 0 = light mode, 1 = dark mode
	NSInteger style =
		[NSUserDefaults.standardUserDefaults integerForKey:@"Feather.userInterfaceStyle"];
	NSInteger variant =
		[NSUserDefaults.standardUserDefaults integerForKey:@"Feather.shouldTintIcons"];
	NSInteger lightDark =
		[NSUserDefaults.standardUserDefaults integerForKey:@"Feather.shouldChangeIconsBasedOffStyle"];

	// Resolve "system / unspecified" dynamically
	if (style == UIUserInterfaceStyleUnspecified) {
		style = UIScreen.mainScreen.traitCollection.userInterfaceStyle;
	}

	// IconServices: 0 = light, 1 = dark
	descriptor.appearance = 0;
	if (lightDark == 1) {
		descriptor.appearance =
		(style == UIUserInterfaceStyleDark) ? 1 : 0;
	}

    if (@available(iOS 18.0, *)) {
        // 0 = normal, 2 = tinted mode, 3 = liquid glass (gray scale)
		if (@available(iOS 18.2, *)) {
			descriptor.appearanceVariant = (variant == 0) ? 0 : 2;
		}
        descriptor.specialIconOptions = 2;
    }
    return descriptor;
}

static NSString *FRDescriptorKey(ISImageDescriptor *descriptor) {
    NSInteger appearanceVariant = 0;
    NSUInteger specialIconOptions = 0;
    if (@available(iOS 18.0, *)) {
        appearanceVariant = descriptor.appearanceVariant;
        specialIconOptions = descriptor.specialIconOptions;
    }
    NSString *tintHex = [NSUserDefaults.standardUserDefaults stringForKey:@"Feather.userTintColor"] ?: @"";
    return [NSString stringWithFormat:@"%ld|%ld|%lu|%lu|%d|%.2f|%@",
            (long)descriptor.appearance, (long)appearanceVariant,
            (unsigned long)specialIconOptions, (unsigned long)descriptor.variantOptions,
            descriptor.drawBorder ? 1 : 0, descriptor.scale, tintHex];
}

// Pixel bytes of an image in a fixed RGBA layout, for cheap equality checks.
static NSData *FRImageFingerprint(CGImageRef image) {
    if (!image) {
        return nil;
    }
    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    if (width == 0 || height == 0) {
        return nil;
    }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) {
        return nil;
    }
    size_t bytesPerRow = width * 4;
    CGContextRef context = CGBitmapContextCreate(
        NULL, width, height, 8, bytesPerRow, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!context) {
        return nil;
    }
    CGContextSetBlendMode(context, kCGBlendModeCopy);
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
    NSData *data = [NSData dataWithBytes:CGBitmapContextGetData(context)
                                   length:bytesPerRow * height];
    CGContextRelease(context);
    return data;
}

// IconServices paints its generic white-grid placeholder (non-nil) whenever it
// cannot read the app's own icon assets — which is the case for other apps'
// containers in the sandbox. Render the same descriptor for a bundle ID that
// can never exist and remember what that placeholder looks like.
static NSData *FRPlaceholderFingerprint(ISImageDescriptor *descriptor) {
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });

    NSString *key = FRDescriptorKey(descriptor);
    @synchronized (cache) {
        id cached = cache[key];
        if (cached) {
            return cached == [NSNull null] ? nil : cached;
        }
    }

    NSData *fingerprint = nil;
    Class iconClass = PrivClass(ISBundleIdentifierIcon);
    if (!iconClass) {
        iconClass = PrivClass(ISIcon);
    }
    Class concreteClass = PrivClass(ISConcreteIcon);
    if (iconClass && concreteClass && [iconClass instancesRespondToSelector:@selector(initWithBundleIdentifier:)]) {
        id probe = [[iconClass alloc] initWithBundleIdentifier:@"com.ppsign.icon-placeholder-probe.invalid"];
        if (probe && [probe isKindOfClass:concreteClass]) {
            ISGenerationRequest *request = [[PrivClass(ISGenerationRequest) alloc] init];
            [request setIcon:(ISConcreteIcon *)probe];
            [request setImageDescriptor:descriptor];
            IFImage *placeholder = [request generateImageReturningRecordIdentifiers:nil];
            fingerprint = FRImageFingerprint([placeholder CGImage]);
        }
    }

    @synchronized (cache) {
        cache[key] = fingerprint ?: [NSNull null];
    }
    return fingerprint;
}

static BOOL FRHasRecordIdentifiers(id recordIdentifiers) {
    if (!recordIdentifiers) {
        return NO;
    }
    if ([recordIdentifiers isKindOfClass:[NSArray class]]) {
        return [(NSArray *)recordIdentifiers count] > 0;
    }
    if ([recordIdentifiers isKindOfClass:[NSSet class]]) {
        return [(NSSet *)recordIdentifiers count] > 0;
    }
    if ([recordIdentifiers isKindOfClass:[NSString class]]) {
        return [(NSString *)recordIdentifiers length] > 0;
    }
    return YES;
}

static BOOL FRIsPlaceholderImage(IFImage *ifImage, ISImageDescriptor *descriptor) {
    if (!ifImage) {
        return YES;
    }

    // Private placeholder flags, when this OS exposes them.
    if ([ifImage respondsToSelector:@selector(isPlaceholder)] && [ifImage isPlaceholder]) {
        return YES;
    }
    if ([ifImage respondsToSelector:@selector(isPlaceholderImage)] && [ifImage isPlaceholderImage]) {
        return YES;
    }
    if ([ifImage respondsToSelector:@selector(placeholder)] && [ifImage placeholder]) {
        return YES;
    }

    // Pixel comparison against the generic placeholder for an unknown bundle ID.
    NSData *candidate = FRImageFingerprint([ifImage CGImage]);
    if (!candidate) {
        return YES;
    }
    NSData *placeholder = FRPlaceholderFingerprint(descriptor);
    if (placeholder && [candidate isEqualToData:placeholder]) {
        return YES;
    }
    return NO;
}

static UIImage *FRGenerateImageForIcon(id icon, BOOL rejectPlaceholder) {
    if (!icon) {
        return nil;
    }
    ISImageDescriptor *descriptor = FRCreateIconDescriptor();
    if (!descriptor) {
        return nil;
    }

    IFImage *ifImage = nil;
    id recordIdentifiers = nil;
    BOOL resolvedByRecord = NO;
    Class concreteClass = PrivClass(ISConcreteIcon);
    if (concreteClass && [icon isKindOfClass:concreteClass]) {
        ISGenerationRequest* request = [[PrivClass(ISGenerationRequest) alloc] init];
        [request setIcon:(ISConcreteIcon*)icon];
        [request setImageDescriptor:descriptor];
        resolvedByRecord = YES;
        if (rejectPlaceholder) {
            ifImage = [request generateImageReturningRecordIdentifiers:&recordIdentifiers];
        } else {
            ifImage = [request generateImageReturningRecordIdentifiers:nil];
        }
    } else if ([icon respondsToSelector:@selector(prepareImageForDescriptor:)]) {
        ifImage = [icon prepareImageForDescriptor:descriptor];
    }
    if (!ifImage) {
        return nil;
    }
    if (rejectPlaceholder) {
        // No resolved app record means IconServices painted its generic
        // placeholder instead of a real icon.
        if (resolvedByRecord && !FRHasRecordIdentifiers(recordIdentifiers)) {
            return nil;
        }
        if (FRIsPlaceholderImage(ifImage, descriptor)) {
            return nil;
        }
    }
    CGImageRef imageRef = [ifImage CGImage];
    if (!imageRef) {
        return nil;
    }
    return [UIImage imageWithCGImage:imageRef];
}

UIImage* iconTest(NSURL *bundleURL) {
    FRPrepareIconServices();

//    NSBundle* bundle = [NSBundle bundleWithURL:[docPathUrl URLByAppendingPathComponent:@"me.oatmealdome.DolphiniOS-njb.app"]];
//    ISBundleIcon* icon = [[PrivClass(ISBundleIcon) alloc] initWithBundleURL:[docPathUrl URLByAppendingPathComponent:@"com.aigch.OpenParsec1.app"]];
    ISBundleIcon* icon = [[PrivClass(ISBundleIcon) alloc] initWithBundleURL:bundleURL];
//    ISBundleIcon* icon = [[PrivClass(ISBundleIcon) alloc] initWithBundleURL:[docPathUrl URLByAppendingPathComponent:@"org.mozilla.ios.Firefox.app"]];
    return FRGenerateImageForIcon(icon, NO);
}

UIImage* iconForBundleIdentifier(NSString *bundleID) {
    if (bundleID.length == 0) {
        return nil;
    }
    FRPrepareIconServices();

    // ISBundleIdentifierIcon resolves through LaunchServices / the IconServices
    // store by bundle ID instead of reading the app bundle on disk, which the
    // sandbox forbids for other apps' containers.
    id icon = nil;
    Class bundleIdentifierIconClass = PrivClass(ISBundleIdentifierIcon);
    if (bundleIdentifierIconClass) {
        icon = [[bundleIdentifierIconClass alloc] initWithBundleIdentifier:bundleID];
    }
    if (!icon) {
        Class iconClass = PrivClass(ISIcon);
        if (iconClass && [iconClass instancesRespondToSelector:@selector(initWithBundleIdentifier:)]) {
            icon = [[iconClass alloc] initWithBundleIdentifier:bundleID];
        }
    }
    if (!icon) {
        Class iconFactoryClass = PrivClass(ISIconFactory);
        if (iconFactoryClass && [iconFactoryClass instancesRespondToSelector:@selector(initWithBundleIdentifier:)]) {
            icon = [[iconFactoryClass alloc] initWithBundleIdentifier:bundleID];
        }
    }
    if (!icon) {
        return nil;
    }
    // Reject IconServices' placeholder: in this sandbox ISBundleIdentifierIcon
    // cannot resolve other apps' icons and returns a white-grid image instead
    // of nil, which must not replace the registry's real icon.
    return FRGenerateImageForIcon(icon, YES);
}

static CGColorRef FRCreateCGColorFromHex(void) {
	NSString *hex =
		[NSUserDefaults.standardUserDefaults
			stringForKey:@"Feather.userTintColor"];

	if (hex.length == 0) {
		return UIColor.systemGreenColor.CGColor;
	}

	NSString *sanitized =
		[[hex stringByTrimmingCharactersInSet:
			NSCharacterSet.whitespaceAndNewlineCharacterSet]
			stringByReplacingOccurrencesOfString:@"#" withString:@""];

	unsigned long long rgb = 0;
	[[NSScanner scannerWithString:sanitized] scanHexLongLong:&rgb];

	CGFloat r = 0, g = 0, b = 0, a = 1;

	if (sanitized.length == 6) {
		r = ((rgb & 0xFF0000) >> 16) / 255.0;
		g = ((rgb & 0x00FF00) >> 8)  / 255.0;
		b = (rgb & 0x0000FF) / 255.0;
	} else if (sanitized.length == 8) {
		r = ((rgb & 0xFF000000) >> 24) / 255.0;
		g = ((rgb & 0x00FF0000) >> 16) / 255.0;
		b = ((rgb & 0x0000FF00) >> 8)  / 255.0;
		a = (rgb & 0x000000FF) / 255.0;
	} else {
		return UIColor.systemGreenColor.CGColor;
	}

	return [UIColor colorWithRed:r green:g blue:b alpha:a].CGColor;
}
