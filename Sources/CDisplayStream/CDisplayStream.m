#import "CDisplayStream.h"

#import <IOSurface/IOSurface.h>
#import <dlfcn.h>

typedef const void *StreamRef;
typedef const void *UpdateRef;
typedef void (^RawHandler)(int32_t status, uint64_t time, IOSurfaceRef surface, UpdateRef update);

static struct {
    StreamRef (*create)(CGDirectDisplayID, size_t, size_t, int32_t, CFDictionaryRef, dispatch_queue_t, RawHandler);
    CGError (*start)(StreamRef);
    CGError (*stop)(StreamRef);
    const CGRect *(*getRects)(UpdateRef, int32_t, size_t *);
    size_t (*getDropCount)(UpdateRef);
    CFStringRef *showCursor, *queueDepth, *minimumFrameTime;
} api;

static const int32_t kDirtyRects = 2;

/// Tells macOS a surface is in use for as long as this object lives.
@interface IVSurfaceHold : NSObject
@end

@implementation IVSurfaceHold {
    IOSurfaceRef _surface;
}
- (instancetype)initWithSurface:(IOSurfaceRef)surface {
    self = [super init];
    _surface = (IOSurfaceRef)CFRetain(surface);
    IOSurfaceIncrementUseCount(_surface);
    return self;
}
- (void)dealloc {
    IOSurfaceDecrementUseCount(_surface);
    CFRelease(_surface);
}
@end

@implementation IVDisplayStream {
    StreamRef _stream;
}

+ (BOOL)isAvailable {
    static BOOL available;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *library = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW);
        if (!library) return;
        api.create = dlsym(library, "CGDisplayStreamCreateWithDispatchQueue");
        api.start = dlsym(library, "CGDisplayStreamStart");
        api.stop = dlsym(library, "CGDisplayStreamStop");
        api.getRects = dlsym(library, "CGDisplayStreamUpdateGetRects");
        api.getDropCount = dlsym(library, "CGDisplayStreamUpdateGetDropCount");
        api.showCursor = dlsym(library, "kCGDisplayStreamShowCursor");
        api.queueDepth = dlsym(library, "kCGDisplayStreamQueueDepth");
        api.minimumFrameTime = dlsym(library, "kCGDisplayStreamMinimumFrameTime");
        available = api.create && api.start && api.stop && api.getRects && api.getDropCount
            && api.showCursor && api.queueDepth && api.minimumFrameTime;
    });
    return available;
}

- (instancetype)initWithDisplay:(CGDirectDisplayID)display
                          width:(size_t)width
                         height:(size_t)height
                          queue:(dispatch_queue_t)queue
                        handler:(IVFrameHandler)handler {
    self = [super init];
    if (!self || !IVDisplayStream.isAvailable) return nil;
    NSDictionary *options = @{
        (__bridge NSString *)*api.showCursor : @YES,
        // One frame waiting, one being sent, and spares so capture never stalls.
        (__bridge NSString *)*api.queueDepth : @5,
        (__bridge NSString *)*api.minimumFrameTime : @0,
    };
    _stream = api.create(display, width, height, 'BGRA', (__bridge CFDictionaryRef)options, queue,
                         ^(int32_t status, uint64_t time, IOSurfaceRef surface, UpdateRef update) {
        if (status == IVFrameStatusComplete && surface) {
            [IVDisplayStream deliver:surface update:update to:handler];
        } else {
            handler(status, NULL, nil);
        }
    });
    return _stream ? self : nil;
}

+ (void)deliver:(IOSurfaceRef)surface update:(UpdateRef)update to:(IVFrameHandler)handler {
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferCreateWithIOSurface(NULL, surface, NULL, &buffer) != kCVReturnSuccess) {
        handler(IVFrameStatusComplete, NULL, nil);
        return;
    }
    CVBufferSetAttachment(buffer, CFSTR("IVSurfaceHold"), (__bridge CFTypeRef)[[IVSurfaceHold alloc] initWithSurface:surface],
                          kCVAttachmentMode_ShouldNotPropagate);
    NSMutableArray<NSValue *> *rects = nil;
    if (update && api.getDropCount(update) == 0) {
        size_t count = 0;
        const CGRect *list = api.getRects(update, kDirtyRects, &count);
        rects = [NSMutableArray arrayWithCapacity:count];
        for (size_t i = 0; list && i < count; i++) [rects addObject:[NSValue valueWithBytes:&list[i] objCType:@encode(CGRect)]];
    }
    handler(IVFrameStatusComplete, buffer, rects);
    CVPixelBufferRelease(buffer);
}

- (void)dealloc {
    if (_stream) CFRelease(_stream);
}

- (BOOL)start { return api.start(_stream) == kCGErrorSuccess; }
- (void)stop { api.stop(_stream); }

@end
