#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

// The camera as the device's core sees it, deliberately ignorant of V4L2: no
// ioctl constants, no struct fd, no device paths. /dev/video0 and /dev/video1
// are thin front-ends over this (CameraDevice.m), the way /dev/mic is a
// front-end over AudioCapture.
//
// One stream per process, because the hardware has one: iOS will not let two
// sessions share a camera, and a second AVCaptureSession on the same device is
// a runtime error rather than a second view. An opener that finds the stream
// taken gets _EBUSY.

typedef NS_ENUM(int, CameraCapturePosition) {
    CameraCapturePositionBack = 0,
    CameraCapturePositionFront,
};

@class CameraCapture;

// Called on the capture queue, with the pixel buffer locked and valid for the
// duration of the call only. A listener that needs it afterwards retains it
// with CVPixelBufferRetain, and releases it when finished.
@protocol CameraCaptureListener <NSObject>
- (void)cameraCapture:(CameraCapture *)capture
    didProducePixelBuffer:(CVPixelBufferRef)pixelBuffer;
@optional
// The capture stopped under its reader: the app went to the background, iOS
// reclaimed the camera, or the session failed. Reads are _EIO until a restart
// (foreground, or the reader's own STREAMON).
- (void)cameraCaptureDidStop:(CameraCapture *)capture;
// Capture is running again after -cameraCaptureDidStop:, so the reader may
// clear its error state.
- (void)cameraCaptureDidStart:(CameraCapture *)capture;
@end

@interface CameraCapture : NSObject

+ (CameraCapture *)sharedCapture;

// Whether this device has a camera in that position. The simulator has none,
// and iOS itself decides on hardware that ships without one, so the device
// node exists only where this is YES.
+ (BOOL)hardwareAvailableForPosition:(CameraCapturePosition)position;

// The user's own permission, above iOS's: the "Guest Camera Access" switch in
// the app's settings page. Default off, because a camera is not a microphone
// and a program in the guest should not get one merely because the app was
// granted it once.
+ (BOOL)guestAccessAllowed;
+ (void)setGuestAccessAllowed:(BOOL)allowed;

// Everything a front-end can ask about the hardware without opening it.
+ (NSString *)nameForPosition:(CameraCapturePosition)position;
- (NSArray<NSValue *> *)supportedFrameSizes;    // NSValue of CGSize
- (double)maxFrameRate;

// What a requested size will actually become: the nearest size the device can
// deliver, or NO when nothing is within reach. No session is started.
- (BOOL)nearestSizeToWidth:(int)width height:(int)height
                 outWidth:(int *)outWidth outHeight:(int *)outHeight;

// Start, or join. The first caller asks for camera permission -- blocking, as
// open(2) on /dev/mic does -- configures the session and starts it; the answer
// is 0 or a negative guest errno:
//   _EACCES  the user's switch is off, or iOS's permission was refused
//   _EBUSY   another opener already holds the camera
//   _EINTR   a signal interrupted the wait for the permission prompt
//   _EIO     the session would not start
- (int)startWithPosition:(CameraCapturePosition)position
                   width:(int)width
                  height:(int)height
               frameRate:(double)frameRate
                listener:(id<CameraCaptureListener>)listener;

// Change the geometry of the running stream. Only legal while nothing is
// streaming (V4L2 requires S_FMT before REQBUFS); a front-end answers _EBUSY
// itself once it has buffers queued. Returns 0 or a negative guest errno, and
// the size actually configured through the out parameters.
- (int)reconfigureWidth:(int)width height:(int)height
              outWidth:(int *)outWidth outHeight:(int *)outHeight;

// Frames per second, live. Clamped to what the active format supports; returns
// the rate in effect.
- (double)setFrameRate:(double)frameRate;

// Bring the session back after a stop that did not belong to the reader: the
// app returned to the foreground, or iOS interrupted the camera. Called from
// the reader's STREAMON, since that is where V4L2 says streaming starts.
// Returns 0, or a negative guest errno (_EACCES, _EINVAL, _EIO).
- (int)resume;

// Stop if this listener is the one that holds it. Idempotent.
- (void)releaseCapture:(id<CameraCaptureListener>)listener;

// Stop under the reader (the settings switch was turned off). Reads fail with
// _EIO and the listener is told, so a poller wakes rather than waiting for a
// frame that will not come.
- (void)revoke;

- (BOOL)isRunning;
- (int)width;
- (int)height;
- (double)frameRate;
- (uint64_t)droppedFrames;

@end

NS_ASSUME_NONNULL_END
