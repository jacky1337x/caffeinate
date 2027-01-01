#ifndef CGVirtualDisplayPrivate_h
#define CGVirtualDisplayPrivate_h

@import Foundation;
@import CoreGraphics;
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

// Describe only the messages we send. Referring to the private classes
// themselves would let dyld abort before Swift could check availability.
@protocol CaffDisplayDescriptor <NSObject>
- (nullable instancetype)init;
- (void)setQueue:(dispatch_queue_t)queue;
- (void)setName:(NSString *)name;
- (void)setMaxPixelsWide:(uint32_t)width;
- (void)setMaxPixelsHigh:(uint32_t)height;
- (void)setSizeInMillimeters:(CGSize)size;
- (void)setProductID:(uint32_t)product;
- (void)setVendorID:(uint32_t)vendor;
- (void)setSerialNum:(uint32_t)serial;
- (void)setRedPrimary:(CGPoint)point;
- (void)setGreenPrimary:(CGPoint)point;
- (void)setBluePrimary:(CGPoint)point;
- (void)setWhitePoint:(CGPoint)point;
- (void)setTerminationHandler:(void (^)(id, id _Nullable))handler;
@optional
- (void)setSerialNumber:(uint32_t)serial;
@end

@protocol CaffDisplaySettings <NSObject>
- (nullable instancetype)init;
- (void)setModes:(NSArray *)modes;
- (void)setHiDPI:(uint32_t)hiDPI;
- (void)setRotation:(uint32_t)rotation;
@end

@protocol CaffDisplayMode <NSObject>
- (nullable instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)rate;
@end

@protocol CaffDisplay <NSObject>
- (nullable instancetype)initWithDescriptor:(id<CaffDisplayDescriptor>)descriptor;
- (BOOL)applySettings:(id<CaffDisplaySettings>)settings;
- (CGDirectDisplayID)displayID;
@end

// The runtime classes do not declare conformance to our local protocols.
// Compare the actual method encodings, including primitive and struct arguments.
static inline BOOL CaffDisplayMethodMatches(Class cls, struct objc_method_description expected) {
    Method method = expected.name ? class_getInstanceMethod(cls, expected.name) : NULL;
    const char *actual = method ? method_getTypeEncoding(method) : NULL;
    return actual && expected.types && strcmp(actual, expected.types) == 0;
}

static inline BOOL CaffDisplayClassMatches(Class cls, Protocol *api) {
    if (!class_getClassMethod(cls, @selector(alloc))) return NO;
    unsigned count = 0;
    struct objc_method_description *methods = protocol_copyMethodDescriptionList(api, YES, YES, &count);
    BOOL matches = methods && count > 0;
    for (unsigned i = 0; matches && i < count; ++i) {
        matches = CaffDisplayMethodMatches(cls, methods[i]);
    }
    free(methods);
    return matches;
}

// Allocate through the checked metaclasses. Swift owns the returned objects.
static inline id<CaffDisplayDescriptor> _Nullable CaffNewDisplayDescriptor(Class cls) NS_RETURNS_RETAINED {
    return [[cls alloc] init];
}

static inline void CaffSetAdditionalSerial(id<CaffDisplayDescriptor> descriptor, uint32_t serial) {
    struct objc_method_description setter = protocol_getMethodDescription(
        @protocol(CaffDisplayDescriptor), @selector(setSerialNumber:), NO, YES);
    if (CaffDisplayMethodMatches(object_getClass(descriptor), setter)) [descriptor setSerialNumber:serial];
}

static inline id<CaffDisplaySettings> _Nullable CaffNewDisplaySettings(Class cls) NS_RETURNS_RETAINED {
    return [[cls alloc] init];
}

static inline id<CaffDisplayMode> _Nullable CaffNewDisplayMode(
    Class cls, uint32_t width, uint32_t height, double rate) NS_RETURNS_RETAINED {
    return [(id<CaffDisplayMode>)[cls alloc] initWithWidth:width height:height refreshRate:rate];
}

static inline id<CaffDisplay> _Nullable CaffNewDisplay(
    Class cls, id<CaffDisplayDescriptor> descriptor) NS_RETURNS_RETAINED {
    return [(id<CaffDisplay>)[cls alloc] initWithDescriptor:descriptor];
}

NS_ASSUME_NONNULL_END

#endif /* CGVirtualDisplayPrivate_h */
