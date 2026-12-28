// CGDisplayStream, looked up at run time.
//
// ScreenCaptureKit leaves out windows marked NSWindow.sharingType = .none, such
// as screenshot tools' crosshairs. A real monitor shows them, so ours must too.
// CGDisplayStream includes them. Checked on macOS 27.0 (26A428).
//
// The SDK marks it obsolete from macOS 15, so it can't be called directly, and a
// later macOS may drop it. +isAvailable says whether it is still there.

#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, IVFrameStatus) {
    IVFrameStatusComplete,
    IVFrameStatusIdle,
    IVFrameStatusBlank,
    IVFrameStatusStopped,
};

/// `rects` holds the changed areas in pixels, and is nil if frames were dropped,
/// so anything may have changed. A complete frame can come without a picture, and
/// `frame` is then NULL. macOS won't reuse a frame until it is released.
typedef void (^IVFrameHandler)(IVFrameStatus status, CVPixelBufferRef _Nullable frame, NSArray<NSValue *> *_Nullable rects);

@interface IVDisplayStream : NSObject
@property (class, readonly) BOOL isAvailable;
/// Captures BGRA in the display's own colours, with the pointer, at its refresh rate.
- (nullable instancetype)initWithDisplay:(CGDirectDisplayID)display
                                   width:(size_t)width
                                  height:(size_t)height
                                   queue:(dispatch_queue_t)queue
                                 handler:(IVFrameHandler)handler;
- (instancetype)init NS_UNAVAILABLE;
- (BOOL)start;
/// Ends with IVFrameStatusStopped. Keep this object until that arrives.
- (void)stop;
@end

NS_ASSUME_NONNULL_END
