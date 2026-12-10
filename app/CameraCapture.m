//
//  CameraCapture.m
//  AOK-Workstation
//
//  The iOS half of /dev/video0 and /dev/video1.
//
//  iOS gives an app no sensor and no exposure registers, only a
//  AVCaptureSession that hands back CVPixelBuffers. This object owns that
//  session: the permission, the device and format, the frame queue, and the
//  lifecycle (background, interruption, the user's own switch). CameraDevice.m
//  turns what arrives here into V4L2 buffers and ioctls, the way MicDevice.m
//  turns AudioCapture into /dev/mic.
//

#import "CameraCapture.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>

#include "kernel/errno.h"
#include "util/sync.h"

// The app's own permission, above iOS's TCC prompt. Kept in NSUserDefaults so
// the app's settings page (Settings.bundle) and this process agree without a
// second copy; a user who turns it off while a program is streaming has the
// stream revoked rather than silently continued.
NSString *const ISHCameraAccessAllowedDefaultsKey = @"ISHGuestCameraAllowed";

// Rotate every frame 90 degrees counter-clockwise, for a phone held upright.
// Separate from the access switch and off by default: rotating is not what a
// V4L2 device does, and a program that expects the sensor's landscape layout
// must keep getting it unless the user asks otherwise.
NSString *const ISHCameraRotate90DefaultsKey = @"ISHGuestCameraRotate90";

// The size a freshly opened node starts at, as "WIDTHxHEIGHT". 640x480 is the
// smallest size every camera offers and the cheapest to convert, so it stays
// the default; a guest that wants more asks for it with S_FMT, and this only
// changes what open() gives it before it does.
NSString *const ISHCameraDefaultSizeDefaultsKey = @"ISHGuestCameraDefaultSize";

// Serve the largest MJPEG request through the still-photo pipeline. Off by
// default: a photo is one frame per capture, not a stream.
NSString *const ISHCameraStillPhotoDefaultsKey = @"ISHGuestCameraStillPhoto";

static NSString *const kCameraDefaultCard = @"AOK Camera";

// The size a fresh node starts at. VGA is what every device can deliver, at a
// cost an emulated guest can keep up with; S_FMT raises it.
static const int kCameraDefaultWidth = 640;
static const int kCameraDefaultHeight = 480;
// 30 is the rate /dev/video's MJPEG path can hold at VGA on a phone; S_PARM
// can ask for less, or for what the format supports at a smaller size.
static const double kCameraDefaultFrameRate = 30.0;
static const double kCameraMinimumFrameRate = 1.0;

// How long after startRunning a frame is still treated as warm-up.
//
// The first frames a cold sensor produces are not focused, exposed or white
// balanced, and the camera says so: isAdjustingFocus/Exposure/WhiteBalance stay
// YES until each loop converges. A live stream hides this because the bad
// frames scroll past; a still capture -- read() takes one frame, ffmpeg
// -frames:v 1 takes one frame -- gets nothing but the bad ones, which is why
// the same picture is soft at every resolution.
//
// So a frame is withheld until the loops have settled, with a floor (never
// hand over the very first frames even when they claim to be settled) and a
// ceiling (a scene only just moved inside the lens can keep refocusing for a
// long time, and a capture that waits forever is not a capture).
static const double kCameraSettleMinimum = 0.35;
static const double kCameraSettleTimeout = 1.5;

// The largest still the photo pipeline returns synchronously.
//
// AVCapturePhotoOutput.h, maxPhotoDimensions: "When supported, the 24MP
// setting (5712, 4284) is only serviced as 24MP when opted-in to
// autoDeferredPhotoDeliveryEnabled", and deferred delivery's delegate callback
// hands back a proxy whose final image is rendered later by the photo library.
// So the largest size that is really a JPEG at the moment of capture is the
// 12 MP still size; requesting anything above it yields a smaller image, which
// would make the node's reported size a lie. Pick the largest supported size
// that is not bigger than 12 MP, which is what Apple calls high resolution.
static const long long kCameraSynchronousPhotoPixels = 4032LL * 3024LL;

// The one object AVCapturePhotoOutput tells when a still is done. It exists
// because the delegate is per-capture state: the output holds it only for the
// length of the capture, and the completion block must run exactly once.
@interface CameraPhotoRequest : NSObject <AVCapturePhotoCaptureDelegate>
@property (nonatomic, copy) void (^completion)(NSData *jpeg, int error);
- (void)finishWithData:(NSData *)data error:(int)error;
@end

@implementation CameraPhotoRequest {
    BOOL _finished;
}

- (void)finishWithData:(NSData *)data error:(int)error {
    // A capture can report both a proxy and a processed photo; the first
    // answer is the only one.
    @synchronized (self) {
        if (_finished)
            return;
        _finished = YES;
    }
    void (^block)(NSData *, int) = self.completion;
    self.completion = nil;
    if (block != nil)
        block(data, error);
}

- (void)captureOutput:(AVCapturePhotoOutput *)output
    didFinishProcessingPhoto:(AVCapturePhoto *)photo
    error:(NSError *)error {
    (void) output;
    if (error != nil) {
        NSLog(@"CameraCapture: still failed: %@", error);
        [self finishWithData:nil error:_EIO];
        return;
    }
    NSData *jpeg = [photo fileDataRepresentation];
    [self finishWithData:jpeg error:(jpeg != nil ? 0 : _EIO)];
}

@end

@interface CameraCapture () <AVCaptureVideoDataOutputSampleBufferDelegate> {
    lock_t _lock;
    cond_t _stateChanged;
    lock_t _permissionLock;
    cond_t _permissionChanged;

    dispatch_queue_t _sessionQueue;
    dispatch_queue_t _outputQueue;

    AVCaptureSession *_session;
    AVCaptureDevice *_device;
    AVCaptureDeviceInput *_input;
    AVCaptureVideoDataOutput *_output;
    AVCapturePhotoOutput *_photoOutput;
    // The capture in flight, so its delegate and completion block outlive the
    // call that started it even if the output does not retain the delegate.
    CameraPhotoRequest *_photoRequest;

    CameraCapturePosition _position;
    int _width;
    int _height;
    double _frameRate;
    int _requestedWidth;
    int _requestedHeight;
    double _requestedFrameRate;
    // Whether the next configureSession may use the still-photo pipeline,
    // decided per S_FMT because only MJPEG can carry a photo.
    BOOL _allowPhoto;
    BOOL _photoMode;
    // The sensor's own axes for the photo size in use; the node reports them
    // swapped when rotation is on, like every other frame.
    CMVideoDimensions _photoDimensions;

    BOOL _running;
    BOOL _starting;
    // When the running session's sensor started, for the warm-up gate below.
    struct timespec _settleStart;
    // The session is stopped but still owned: the app went to the background,
    // or iOS took the camera away. A foreground, or the reader's next
    // STREAMON, tries to bring it back.
    BOOL _interrupted;

    __weak id<CameraCaptureListener> _listener;
    BOOL _hasListener;

    uint64_t _droppedFrames;

    BOOL _permissionRequested;
    BOOL _permissionAnswered;
    BOOL _permissionGranted;

    id _defaultsObserver;
}

- (int)ensureCameraPermission;
- (BOOL)configureSession;
- (BOOL)startSession;
- (void)stopSessionLocked;
- (void)stopSessionWithNotify:(BOOL)notify;
- (void)finishStartFailure;
- (void)notifyStop;
- (void)notifyStart;
- (void)noteDroppedFrame;
- (double)maxFrameRateForFormat:(AVCaptureDeviceFormat *)format;
- (double)clampedFrameRateForFormat:(AVCaptureDeviceFormat *)format
                               rate:(double)rate;
- (AVCaptureDeviceFormat *)bestFormatForDevice:(AVCaptureDevice *)device
                                         width:(int)width
                                        height:(int)height
                                    allowPhoto:(BOOL)allowPhoto
                                  outNodeWidth:(int *)outWidth
                                 outNodeHeight:(int *)outHeight
                                      outPhoto:(BOOL *)outPhoto
                                  outPhotoDims:(CMVideoDimensions *)outPhotoDims;
- (CMVideoDimensions)stillPhotoDimensionsForDevice:(AVCaptureDevice *)device;
- (BOOL)format:(AVCaptureDeviceFormat *)format
    supportsPhotoDimensions:(CMVideoDimensions)dims;
- (void)applicationDidEnterBackground:(NSNotification *)note;
- (void)applicationWillEnterForeground:(NSNotification *)note;
- (void)defaultsDidChange:(NSNotification *)note;
- (void)sessionRuntimeError:(NSNotification *)note;
@end

@implementation CameraCapture

+ (CameraCapture *)sharedCapture {
    static CameraCapture *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [CameraCapture new];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        lock_init(&_lock, "camera_capture\0");
        cond_init(&_stateChanged);
        lock_init(&_permissionLock, "camera_capture_perm\0");
        cond_init(&_permissionChanged);
        _sessionQueue = dispatch_queue_create("aok.camera.session", DISPATCH_QUEUE_SERIAL);
        _outputQueue = dispatch_queue_create("aok.camera.frames", DISPATCH_QUEUE_SERIAL);
        CGSize preferred = [CameraCapture guestDefaultSize];
        int startWidth = preferred.width > 0 ? (int) preferred.width : kCameraDefaultWidth;
        int startHeight = preferred.height > 0 ? (int) preferred.height : kCameraDefaultHeight;
        _width = startWidth;
        _height = startHeight;
        _frameRate = kCameraDefaultFrameRate;
        // What open() asks the camera for. S_FMT overrules it for that node,
        // so a program that names its own size is unaffected by this.
        _requestedWidth = startWidth;
        _requestedHeight = startHeight;
        _requestedFrameRate = kCameraDefaultFrameRate;

        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self
                   selector:@selector(applicationDidEnterBackground:)
                       name:UIApplicationDidEnterBackgroundNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(applicationWillEnterForeground:)
                       name:UIApplicationWillEnterForegroundNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(sessionRuntimeError:)
                       name:AVCaptureSessionRuntimeErrorNotification
                     object:nil];
        _defaultsObserver = [center addObserverForName:NSUserDefaultsDidChangeNotification
                                                object:nil
                                                 queue:NSOperationQueue.mainQueue
                                            usingBlock:^(NSNotification *note) {
            [self defaultsDidChange:note];
        }];
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_defaultsObserver != nil)
        [NSNotificationCenter.defaultCenter removeObserver:_defaultsObserver];
    cond_destroy(&_stateChanged);
    cond_destroy(&_permissionChanged);
}

#pragma mark - The hardware

+ (AVCaptureDevice *)deviceForPosition:(CameraCapturePosition)position {
#if TARGET_OS_SIMULATOR
    // The Simulator has no AVCaptureDevice. A discovery session there asserts
    // ("no capture devices were found"), and it is asked this question at boot,
    // for every boot, camera or not.
    return nil;
#else
    AVCaptureDeviceDiscoverySession *discovery =
        [AVCaptureDeviceDiscoverySession
            discoverySessionWithDeviceTypes:@[
                AVCaptureDeviceTypeBuiltInWideAngleCamera,
                AVCaptureDeviceTypeBuiltInUltraWideCamera,
                AVCaptureDeviceTypeBuiltInTelephotoCamera,
            ]
            mediaType:AVMediaTypeVideo
            position:(position == CameraCapturePositionFront
                          ? AVCaptureDevicePositionFront
                          : AVCaptureDevicePositionBack)];
    // A plain wide camera before the virtual ones: a virtual device switches
    // lenses by itself, and the lens it picks is not the frame's business.
    for (AVCaptureDevice *device in discovery.devices) {
        if (device.deviceType == AVCaptureDeviceTypeBuiltInWideAngleCamera)
            return device;
    }
    return discovery.devices.firstObject;
#endif
}

+ (BOOL)hardwareAvailableForPosition:(CameraCapturePosition)position {
    return [self deviceForPosition:position] != nil;
}

+ (NSString *)nameForPosition:(CameraCapturePosition)position {
    return position == CameraCapturePositionFront ? @"Front Camera" : kCameraDefaultCard;
}

+ (BOOL)guestAccessAllowed {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:ISHCameraAccessAllowedDefaultsKey];
    // Default off: a program in the guest does not inherit the app's camera
    // permission just because the app has it.
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : NO;
}

+ (void)setGuestAccessAllowed:(BOOL)allowed {
    [NSUserDefaults.standardUserDefaults setBool:allowed forKey:ISHCameraAccessAllowedDefaultsKey];
}

+ (BOOL)guestRotationEnabled {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:ISHCameraRotate90DefaultsKey];
    // Default off: a V4L2 device delivers the sensor's own orientation.
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : NO;
}

+ (void)setGuestRotationEnabled:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:ISHCameraRotate90DefaultsKey];
}

// The stored default size, or 0x0 when it is missing or unreadable.
+ (CGSize)guestDefaultSize {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:ISHCameraDefaultSizeDefaultsKey];
    // The picker stores the size as the string the Settings list shows.
    if ([value isKindOfClass:NSString.class]) {
        int width = 0, height = 0;
        if (sscanf([value UTF8String], "%dx%d", &width, &height) == 2 &&
                width > 0 && height > 0 && width <= 8192 && height <= 8192)
            return CGSizeMake(width, height);
    }
    return CGSizeZero;
}

+ (void)setGuestDefaultSize:(CGSize)size {
    [NSUserDefaults.standardUserDefaults setObject:
        [NSString stringWithFormat:@"%dx%d", (int) size.width, (int) size.height]
                                             forKey:ISHCameraDefaultSizeDefaultsKey];
}

+ (BOOL)guestStillPhotoEnabled {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:ISHCameraStillPhotoDefaultsKey];
    // Default off: a still is one photo per capture, and a program that asked
    // for a video device should keep getting one.
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : NO;
}

+ (void)setGuestStillPhotoEnabled:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:ISHCameraStillPhotoDefaultsKey];
}

// The largest still that the photo pipeline returns as a finished JPEG at the
// moment of capture. Sizes above 12 MP are only produced by deferred delivery
// (AVCapturePhotoOutput.h, maxPhotoDimensions), whose delegate callback is a
// low-resolution proxy; the real image is rendered later by the photo library.
- (CMVideoDimensions)stillPhotoDimensionsForDevice:(AVCaptureDevice *)device {
    CMVideoDimensions best = {0, 0};
    CMVideoDimensions smallest = {0, 0};
    long long bestArea = 0;
    long long smallestArea = 0;
    if (@available(iOS 16.0, *)) {
        for (AVCaptureDeviceFormat *format in device.formats) {
            for (NSValue *value in format.supportedMaxPhotoDimensions) {
                CMVideoDimensions dims = value.CMVideoDimensionsValue;
                if (dims.width <= 0 || dims.height <= 0)
                    continue;
                long long area = (long long) dims.width * (long long) dims.height;
                if (smallestArea == 0 || area < smallestArea) {
                    smallest = dims;
                    smallestArea = area;
                }
                if (area <= kCameraSynchronousPhotoPixels && area > bestArea) {
                    best = dims;
                    bestArea = area;
                }
            }
        }
    }
    // A device that lists only a deferred size still has a photo pipeline;
    // its smallest size is the one that is not deferred.
    return best.width > 0 ? best : smallest;
}

- (BOOL)format:(AVCaptureDeviceFormat *)format
    supportsPhotoDimensions:(CMVideoDimensions)dims {
    if (@available(iOS 16.0, *)) {
        for (NSValue *value in format.supportedMaxPhotoDimensions) {
            CMVideoDimensions candidate = value.CMVideoDimensionsValue;
            if (candidate.width == dims.width && candidate.height == dims.height)
                return YES;
        }
    }
    return NO;
}

- (NSArray<NSValue *> *)supportedFrameSizesIncludingPhoto:(BOOL)includePhoto forPosition:(CameraCapturePosition)position {
    AVCaptureDevice *device = [CameraCapture deviceForPosition:position];
    NSMutableArray<NSValue *> *sizes = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    // What the guest can ask for and get: with rotation on the frames are the
    // camera's turned upright, so the list is transposed. Reporting the
    // camera's own axes would advertise sizes S_FMT cannot honour.
    BOOL rotate = [CameraCapture guestRotationEnabled];
    for (AVCaptureDeviceFormat *format in device.formats) {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        if (dims.width <= 0 || dims.height <= 0)
            continue;
        int width = rotate ? dims.height : dims.width;
        int height = rotate ? dims.width : dims.height;
        NSString *key = [NSString stringWithFormat:@"%dx%d", width, height];
        if (![seen containsObject:key]) {
            [seen addObject:key];
            [sizes addObject:[NSValue valueWithCGSize:CGSizeMake(width, height)]];
        }
    }
    // The still size, when the caller's format can carry it.
    if (includePhoto) {
        CMVideoDimensions photo = [self stillPhotoDimensionsForDevice:device];
        if (photo.width > 0) {
            int width = rotate ? photo.height : photo.width;
            int height = rotate ? photo.width : photo.height;
            NSString *key = [NSString stringWithFormat:@"%dx%d", width, height];
            if (![seen containsObject:key]) {
                [seen addObject:key];
                [sizes addObject:[NSValue valueWithCGSize:CGSizeMake(width, height)]];
            }
        }
    }
    // Sort for consistent ordering
    [sizes sortUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
        CGSize sa = a.CGSizeValue, sb = b.CGSizeValue;
        if (sa.width != sb.width)
            return sa.width < sb.width ? NSOrderedAscending : NSOrderedDescending;
        if (sa.height != sb.height)
            return sa.height < sb.height ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
    return sizes;
}

- (double)maxFrameRate {
    AVCaptureDevice *device = [CameraCapture deviceForPosition:_position];
    return [self maxFrameRateForFormat:device.activeFormat];
}

- (double)maxFrameRateForFormat:(AVCaptureDeviceFormat *)format {
    double max = 0;
    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges)
        max = MAX(max, range.maxFrameRate);
    return max;
}

// Picks the camera mode and the geometry the node reports. The two can differ:
// with rotation on the node's axes are the camera's swapped, and in photo mode
// the size is the still's, not the video format's.
//
// allowPhoto is the caller's answer to "may this request use the still
// pipeline?", not "is this a still": only a request that names the still size
// exactly becomes one, so an MJPEG video stream at 1920x1080 is untouched.
- (AVCaptureDeviceFormat *)bestFormatForDevice:(AVCaptureDevice *)device
                                         width:(int)width
                                        height:(int)height
                                    allowPhoto:(BOOL)allowPhoto
                                  outNodeWidth:(int *)outWidth
                                 outNodeHeight:(int *)outHeight
                                      outPhoto:(BOOL *)outPhoto
                                  outPhotoDims:(CMVideoDimensions *)outPhotoDims {
    // With rotation on the node delivers the camera's frame turned upright, so
    // the node's dimensions are the camera's with the axes swapped. Match by
    // long and short side rather than by axis: 1920x1080 and 1080x1920 are the
    // same camera mode, and either request should find it instead of settling
    // for a wrong-aspect neighbour.
    BOOL rotate = [CameraCapture guestRotationEnabled];
    long requestLong = MAX(width, height);
    long requestShort = MIN(width, height);

    AVCaptureDeviceFormat *best = nil;
    long bestDistance = LONG_MAX;
    for (AVCaptureDeviceFormat *format in device.formats) {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        if (dims.width <= 0 || dims.height <= 0)
            continue;
        long distance;
        if (rotate) {
            long formatLong = MAX(dims.width, dims.height);
            long formatShort = MIN(dims.width, dims.height);
            distance = labs(formatLong - requestLong) + labs(formatShort - requestShort);
        } else {
            distance = labs((long) dims.width - width) + labs((long) dims.height - height);
        }
        if (distance < bestDistance) {
            bestDistance = distance;
            best = format;
        }
        if (distance == 0)
            break;
    }

    BOOL photo = NO;
    CMVideoDimensions photoDims = {0, 0};
    if (allowPhoto) {
        CMVideoDimensions still = [self stillPhotoDimensionsForDevice:device];
        if (still.width > 0 &&
                requestLong == MAX(still.width, still.height) &&
                requestShort == MIN(still.width, still.height)) {
            // The format has to be able to produce that still. Prefer the one
            // whose video geometry is closest, so the preview the photo
            // pipeline runs on is not a different aspect.
            AVCaptureDeviceFormat *photoFormat = nil;
            long photoDistance = LONG_MAX;
            for (AVCaptureDeviceFormat *format in device.formats) {
                if (![self format:format supportsPhotoDimensions:still])
                    continue;
                CMVideoDimensions dims =
                    CMVideoFormatDescriptionGetDimensions(format.formatDescription);
                long distance = labs((long) dims.width - (long) still.width) +
                                labs((long) dims.height - (long) still.height);
                if (distance < photoDistance) {
                    photoDistance = distance;
                    photoFormat = format;
                }
            }
            if (photoFormat != nil) {
                photo = YES;
                photoDims = still;
                best = photoFormat;
            }
        }
    }

    if (outPhoto != NULL)
        *outPhoto = photo;
    if (outPhotoDims != NULL)
        *outPhotoDims = photoDims;
    if (best == nil)
        return nil;

    if (photo) {
        if (outWidth != NULL)
            *outWidth = rotate ? photoDims.height : photoDims.width;
        if (outHeight != NULL)
            *outHeight = rotate ? photoDims.width : photoDims.height;
    } else {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(best.formatDescription);
        if (outWidth != NULL)
            *outWidth = rotate ? dims.height : dims.width;
        if (outHeight != NULL)
            *outHeight = rotate ? dims.width : dims.height;
    }
    return best;
}

- (BOOL)nearestSizeToWidth:(int)width height:(int)height
              includingPhoto:(BOOL)includePhoto
                 outWidth:(int *)outWidth outHeight:(int *)outHeight {
    AVCaptureDevice *device = [CameraCapture deviceForPosition:_position];
    int nodeWidth = 0, nodeHeight = 0;
    BOOL photo = NO;
    CMVideoDimensions photoDims = {0, 0};
    AVCaptureDeviceFormat *format =
        [self bestFormatForDevice:device width:width height:height
                       allowPhoto:includePhoto
                     outNodeWidth:&nodeWidth outNodeHeight:&nodeHeight
                          outPhoto:&photo outPhotoDims:&photoDims];
    if (format == nil)
        return NO;
    if (outWidth != NULL)
        *outWidth = nodeWidth;
    if (outHeight != NULL)
        *outHeight = nodeHeight;
    return YES;
}

#pragma mark - Permission

- (int)ensureCameraPermission {
    AVAuthorizationStatus status =
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (status == AVAuthorizationStatusAuthorized)
        return 0;
    if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
        // Worth a log line of its own: from the guest, this and the Settings
        // switch both surface as EACCES on open, and only the log says which
        // one to go and fix.
        NSLog(@"CameraCapture: iOS camera permission is %s, refusing",
              status == AVAuthorizationStatusDenied ? "denied" : "restricted");
        return _EACCES;
    }

    // Undetermined. One prompt per process, and every opener that arrives
    // while it is up waits for the same answer -- and a guest signal that
    // interrupts the wait gives up with _EINTR rather than stealing the answer
    // from the next opener.
    lock(&_permissionLock, 0);
    BOOL request = !_permissionRequested && !_permissionAnswered;
    if (request)
        _permissionRequested = YES;
    unlock(&_permissionLock);

    if (request) {
        __weak CameraCapture *weakSelf = self;
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
                                 completionHandler:^(BOOL granted) {
            CameraCapture *strongSelf = weakSelf;
            if (strongSelf == nil)
                return;
            lock(&strongSelf->_permissionLock, 0);
            strongSelf->_permissionGranted = granted;
            strongSelf->_permissionAnswered = YES;
            notify(&strongSelf->_permissionChanged);
            unlock(&strongSelf->_permissionLock);
        }];
    }

    lock(&_permissionLock, 0);
    int err = 0;
    while (!_permissionAnswered) {
        err = wait_for(&_permissionChanged, &_permissionLock, NULL);
        if (err < 0)
            break;
    }
    BOOL granted = _permissionAnswered && _permissionGranted;
    unlock(&_permissionLock);
    if (err < 0)
        return err;
    return granted ? 0 : _EACCES;
}

#pragma mark - Starting and stopping

- (int)startWithPosition:(CameraCapturePosition)position
                   width:(int)width
                  height:(int)height
               frameRate:(double)frameRate
                listener:(id<CameraCaptureListener>)listener {
    if (![CameraCapture guestAccessAllowed]) {
        // The other half of the EACCES pair: this one needs the switch turned
        // on, not an iOS permission granted (see ensureCameraPermission).
        NSLog(@"CameraCapture: guest camera access is off (Settings > AOK-Workstation > Camera), refusing");
        return _EACCES;
    }
    if (listener == nil)
        return _EINVAL;

    lock(&_lock, 0);
    if (_hasListener || _starting) {
        unlock(&_lock);
        return _EBUSY;
    }
    _starting = YES;
    _position = position;
    _requestedWidth = width;
    _requestedHeight = height;
    _requestedFrameRate = frameRate;
    // open() has no pixel format yet: a fresh node is NV12, so a still would
    // have no carrier. S_FMT decides.
    _allowPhoto = NO;
    _interrupted = NO;
    unlock(&_lock);

    int err = [self ensureCameraPermission];
    if (err < 0) {
        [self finishStartFailure];
        return err;
    }

    __block BOOL configured = NO;
    __block NSString *failure = nil;
    dispatch_sync(_sessionQueue, ^{
        configured = [self configureSession];
        if (!configured)
            failure = @"session would not configure";
    });
    if (!configured) {
        NSLog(@"CameraCapture: %@", failure ?: @"configuration failed");
        [self finishStartFailure];
        return _EIO;
    }

    // The listener is published before the first frame can arrive, and
    // startRunning is undone by stopSession if it turns out the camera is
    // gone.
    lock(&_lock, 0);
    _listener = listener;
    _hasListener = YES;
    _starting = NO;
    _running = YES;
    unlock(&_lock);

    if (![self startSession]) {
        NSLog(@"CameraCapture: the session would not start");
        [self stopSessionWithNotify:NO];
        return _EIO;
    }
    return 0;
}

- (void)finishStartFailure {
    lock(&_lock, 0);
    _starting = NO;
    _listener = nil;
    _hasListener = NO;
    _running = NO;
    _interrupted = NO;
    unlock(&_lock);
}

- (BOOL)startSession {
    // The clock goes back before the sensor starts, not after: a frame can
    // arrive the moment startRunning returns, and a timestamp left over from
    // an earlier session would make that first frame look long settled -- which
    // is precisely the frame this gate exists to withhold.
    lock(&_lock, 0);
    clock_gettime(CLOCK_MONOTONIC, &_settleStart);
    unlock(&_lock);

    __block BOOL running = NO;
    dispatch_sync(_sessionQueue, ^{
        if (self->_session == nil)
            return;
        if (!self->_session.isRunning)
            [self->_session startRunning];
        running = self->_session.isRunning;
    });
    return running;
}

// Whether the current frame is past the sensor's warm-up. Called from the
// frame path, once per frame.
- (BOOL)framesSettled {
    AVCaptureDevice *device;
    struct timespec started;
    BOOL running;
    lock(&_lock, 0);
    device = _device;
    started = _settleStart;
    running = _running && !_interrupted;
    unlock(&_lock);
    if (device == nil || !running)
        return YES;

    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    double elapsed = (double) (now.tv_sec - started.tv_sec) +
                     (double) (now.tv_nsec - started.tv_nsec) / 1e9;
    if (elapsed >= kCameraSettleTimeout)
        return YES;
    if (elapsed < kCameraSettleMinimum)
        return NO;
    return !(device.isAdjustingFocus ||
             device.isAdjustingExposure ||
             device.isAdjustingWhiteBalance);
}

- (BOOL)photoMode {
    lock(&_lock, 0);
    BOOL photo = _photoMode;
    unlock(&_lock);
    return photo;
}

- (int)capturePhotoWithCompletion:(void (^)(NSData *jpeg, int error))completion {
    if (completion == nil)
        return _EINVAL;
    if (![CameraCapture guestAccessAllowed])
        return _EACCES;

    AVCapturePhotoOutput *output;
    AVCaptureDevice *device;
    CMVideoDimensions wanted;
    lock(&_lock, 0);
    output = _photoOutput;
    device = _device;
    wanted = _photoDimensions;
    BOOL ready = _running && !_interrupted && _photoMode;
    unlock(&_lock);
    if (output == nil || device == nil || !ready)
        return _EIO;
    if (![output.availablePhotoCodecTypes containsObject:AVVideoCodecTypeJPEG])
        return _EINVAL;   // the guest asked for MJPEG, not HEIC

    AVCapturePhotoSettings *settings =
        [AVCapturePhotoSettings photoSettingsWithFormat:@{AVVideoCodecKey: AVVideoCodecTypeJPEG}];
    // Never exceed what the output prepared for; both are Quality here.
    settings.photoQualityPrioritization =
        MIN(AVCapturePhotoQualityPrioritizationQuality, output.maxPhotoQualityPrioritization);
    if ([output.supportedFlashModes containsObject:@(AVCaptureFlashModeOff)])
        settings.flashMode = AVCaptureFlashModeOff;
    if (@available(iOS 16.0, *)) {
        if (wanted.width > 0 && wanted.height > 0)
            settings.maxPhotoDimensions = wanted;
    }

    // The block must run exactly once and outlive this call, so the request
    // object owns it and CameraCapture owns the request until the delegate
    // reports.
    CameraPhotoRequest *request = [CameraPhotoRequest new];
    request.completion = completion;

    lock(&_lock, 0);
    _photoRequest = request;
    unlock(&_lock);

    // A capture started while the graph is being rebuilt is a runtime
    // exception, not an error code; serialize with configureSession and turn a
    // throw into the negative errno the V4L2 layer understands.
    __block NSException *caught = nil;
    dispatch_sync(_sessionQueue, ^{
        @try {
            [output capturePhotoWithSettings:settings delegate:request];
        } @catch (NSException *exception) {
            caught = exception;
        }
    });
    if (caught != nil) {
        NSLog(@"CameraCapture: still refused: %@", caught.reason);
        [request finishWithData:nil error:_EIO];
    }
    return 0;
}

// Runs on _sessionQueue.
- (BOOL)configureSession {
    AVCaptureDevice *device = [CameraCapture deviceForPosition:_position];
    if (device == nil) {
        NSLog(@"CameraCapture: no camera at position %d", (int) _position);
        return NO;
    }

    NSError *error = nil;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
    if (input == nil) {
        NSLog(@"CameraCapture: device input failed: %@", error);
        return NO;
    }

    AVCaptureSession *session = [AVCaptureSession new];
    session.sessionPreset = AVCaptureSessionPresetInputPriority;
    [session beginConfiguration];
    if (![session canAddInput:input]) {
        NSLog(@"CameraCapture: session refused the camera input");
        [session commitConfiguration];
        return NO;
    }
    [session addInput:input];

    int nodeWidth = 0, nodeHeight = 0;
    BOOL isPhoto = NO;
    CMVideoDimensions photoDims = {0, 0};
    AVCaptureDeviceFormat *format = [self bestFormatForDevice:device
                                                       width:_requestedWidth
                                                      height:_requestedHeight
                                                  allowPhoto:_allowPhoto
                                                outNodeWidth:&nodeWidth
                                               outNodeHeight:&nodeHeight
                                                    outPhoto:&isPhoto
                                                outPhotoDims:&photoDims];
    if (format == nil) {
        NSLog(@"CameraCapture: the camera lists no usable format");
        [session commitConfiguration];
        return NO;
    }
    if (isPhoto)
        NSLog(@"CameraCapture: still-photo pipeline at %dx%d (node %dx%d)",
              (int) photoDims.width, (int) photoDims.height, nodeWidth, nodeHeight);
    if (format != nil) {
        if ([device lockForConfiguration:&error]) {
            // Explicit rather than assumed. Continuous is the default for a
            // video session, but a mode left locked -- by an earlier holder, or
            // by a format that only offered a locked variant -- would hold the
            // lens out of focus for every frame this device produces, and from
            // the guest that is just a blurry camera.
            if ([device isFocusModeSupported:AVCaptureFocusModeContinuousAutoFocus])
                device.focusMode = AVCaptureFocusModeContinuousAutoFocus;
            if ([device isExposureModeSupported:AVCaptureExposureModeContinuousAutoExposure])
                device.exposureMode = AVCaptureExposureModeContinuousAutoExposure;
            if ([device isWhiteBalanceModeSupported:AVCaptureWhiteBalanceModeContinuousAutoWhiteBalance])
                device.whiteBalanceMode = AVCaptureWhiteBalanceModeContinuousAutoWhiteBalance;
            device.activeFormat = format;
            double rate = [self clampedFrameRateForFormat:format rate:_requestedFrameRate];
            // setActiveVideoMinFrameDuration throws NSInvalidArgumentException
            // when the duration is outside every supported range, and an
            // uncaught exception aborts the process -- which is what a 1080p
            // request did. The format and its default duration are still
            // usable when this fails, so the capture goes ahead at whatever
            // rate the format chose rather than taking the app down.
            @try {
                device.activeVideoMinFrameDuration =
                    CMTimeMakeWithSeconds(1.0 / rate, (int32_t) NSEC_PER_SEC);
                device.activeVideoMaxFrameDuration = device.activeVideoMinFrameDuration;
            } @catch (NSException *exception) {
                CMVideoDimensions chosen =
                    CMVideoFormatDescriptionGetDimensions(format.formatDescription);
                NSLog(@"CameraCapture: %dx%d refused %.1f fps: %@; keeping the format's own rate",
                      (int) chosen.width, (int) chosen.height, rate, exception.reason);
            }
            [device unlockForConfiguration];
        } else {
            NSLog(@"CameraCapture: could not set the active format: %@", error);
        }
    }

    AVCaptureVideoDataOutput *output = [AVCaptureVideoDataOutput new];
    output.alwaysDiscardsLateVideoFrames = YES;
    // BGRA is what every conversion needs and what the JPEG encoder takes
    // directly; CameraDevice turns it into NV12, YUYV or MJPEG. It has to be
    // checked, not assumed: a format that the output does not support is a
    // runtime exception when the first frame would arrive, so ask before
    // asking for it. A camera that cannot do BGRA falls back to what it natively
    // produces, and CameraDevice converts from either.
    BOOL bgra = [[output availableVideoCVPixelFormatTypes]
        containsObject:@(kCVPixelFormatType_32BGRA)];
    output.videoSettings = @{
        (id) kCVPixelBufferPixelFormatTypeKey :
            @(bgra ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
    };
    NSLog(@"CameraCapture: video output in %s", bgra ? "BGRA" : "420v");
    if (![session canAddOutput:output]) {
        NSLog(@"CameraCapture: session refused the video output");
        [session commitConfiguration];
        return NO;
    }
    [session addOutput:output];
    [output setSampleBufferDelegate:self queue:_outputQueue];

    // Pin the buffer orientation to the sensor's own, and say so explicitly
    // rather than trusting the default. iOS 17's default is 0 for the back
    // camera but, from the Spring 2024 iPads on, 180 for the FRONT camera
    // (AVCaptureSession.h, videoRotationAngle): on those an unset connection
    // delivers the front camera upside down, which no other device does.
    // Setting 0 is the header's own recommendation for clients that handle
    // orientation themselves, which this device does -- V4L2 has no rotation
    // control, so frames stay in sensor orientation and the reader rotates
    // (ffmpeg -vf transpose=1) if it wants portrait.
    //
    // Must happen here, inside the configuration and before startRunning:
    // AVCaptureVideoDataOutput physically rotates its buffers, and the angle
    // cannot be changed later without reconfiguring the pipeline.
    AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeVideo];
    if (connection != nil) {
        // Not mirrored. automaticallyAdjustsVideoMirroring defaults to YES
        // (AVCaptureSession.h), so without this iOS mirrors the FRONT camera
        // about its vertical axis: a selfie view, which is what a phone app
        // wants and what a V4L2 device must not be. A guest capturing from
        // /dev/video1 expects the lens's own image. The property cannot be
        // set while the automatic adjustment is on, hence the order.
        if ([connection isVideoMirroringSupported]) {
            connection.automaticallyAdjustsVideoMirroring = NO;
            connection.videoMirrored = NO;
        }
        if (@available(iOS 17.0, *)) {
            if ([connection isVideoRotationAngleSupported:0])
                connection.videoRotationAngle = 0;
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            // The pre-iOS-17 spelling: landscape-right is the sensor's own
            // orientation.
            if ([connection isVideoOrientationSupported])
                connection.videoOrientation = AVCaptureVideoOrientationLandscapeRight;
#pragma clang diagnostic pop
        }
    }

    // The still pipeline shares the session and the camera mode with the
    // video one, and differs only in the ISP path: a still is processed as a
    // photograph (multi-frame fusion, noise reduction), not as one frame of a
    // stream. It is added only when this configuration actually asked for a
    // still, so an ordinary video node is exactly what it was before.
    AVCapturePhotoOutput *photoOutput = nil;
    BOOL photoOutputAdded = NO;
    if (isPhoto) {
        photoOutput = [AVCapturePhotoOutput new];
    }
    if (photoOutput != nil && [session canAddOutput:photoOutput]) {
        [session addOutput:photoOutput];
        photoOutputAdded = YES;
        // This is one picture, not a frame in a stream: spend the time.
        photoOutput.maxPhotoQualityPrioritization =
            AVCapturePhotoQualityPrioritizationQuality;
        if (@available(iOS 17.0, *)) {
            // Deferred delivery is the only way iOS produces the 24 MP size,
            // and what it hands back is a proxy whose final image is rendered
            // later by the photo library. A V4L2 read has to deliver bytes
            // now, so stay with the size that is a finished JPEG at capture.
            // It is off by default; only touch it when it is not.
            if (photoOutput.isAutoDeferredPhotoDeliverySupported &&
                    photoOutput.isAutoDeferredPhotoDeliveryEnabled)
                photoOutput.autoDeferredPhotoDeliveryEnabled = NO;
        }
        if (@available(iOS 16.0, *)) {
            CMVideoDimensions largest = {0, 0};
            long long largestArea = 0;
            for (NSValue *value in format.supportedMaxPhotoDimensions) {
                CMVideoDimensions dims = value.CMVideoDimensionsValue;
                long long area = (long long) dims.width * (long long) dims.height;
                if (area <= kCameraSynchronousPhotoPixels && area > largestArea) {
                    largest = dims;
                    largestArea = area;
                }
            }
            if (largest.width > 0) {
                @try {
                    photoOutput.maxPhotoDimensions = largest;
                } @catch (NSException *exception) {
                    NSLog(@"CameraCapture: photo size refused: %@", exception.reason);
                }
            }
        }
        // The still has to leave as JPEG: the node speaks MJPEG, not HEIC.
        if (![photoOutput.availablePhotoCodecTypes containsObject:AVVideoCodecTypeJPEG])
            NSLog(@"CameraCapture: the photo pipeline offers no JPEG");
        // A still must not be a selfie view any more than a video frame, and
        // with rotation on it is the picture that is turned, not the guest's
        // reader.
        AVCaptureConnection *photoConnection =
            [photoOutput connectionWithMediaType:AVMediaTypeVideo];
        if (photoConnection != nil) {
            if ([photoConnection isVideoMirroringSupported]) {
                photoConnection.automaticallyAdjustsVideoMirroring = NO;
                photoConnection.videoMirrored = NO;
            }
            if (@available(iOS 17.0, *)) {
                CGFloat angle = [CameraCapture guestRotationEnabled] ? 90.0 : 0.0;
                if ([photoConnection isVideoRotationAngleSupported:angle])
                    photoConnection.videoRotationAngle = angle;
            } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                if ([photoConnection isVideoOrientationSupported])
                    photoConnection.videoOrientation =
                        [CameraCapture guestRotationEnabled]
                            ? AVCaptureVideoOrientationPortrait
                            : AVCaptureVideoOrientationLandscapeRight;
#pragma clang diagnostic pop
            }
        }
    } else if (isPhoto) {
        NSLog(@"CameraCapture: session refused the photo output");
    }

    [session commitConfiguration];

    double rate = [self clampedFrameRateForFormat:format rate:_requestedFrameRate];
    // What the guest is told it got: with rotation on this is the camera's
    // frame turned upright, i.e. dims swapped, and the front-end rotates into
    // exactly that canvas. A still is already the node's picture, so it uses
    // the still's dimensions.
    lock(&_lock, 0);
    _session = session;
    _device = device;
    _input = input;
    _output = output;
    _photoOutput = photoOutputAdded ? photoOutput : nil;
    _photoMode = isPhoto && photoOutputAdded;
    _photoDimensions = photoDims;
    _width = nodeWidth;
    _height = nodeHeight;
    _frameRate = rate;
    unlock(&_lock);
    return YES;
}

// A rate this format really can be run at.
//
// Not a clamp into the union of the ranges: setActiveVideoMinFrameDuration
// throws NSInvalidArgumentException unless the duration falls inside ONE of
// them, and taking the smallest minimum and the largest maximum can produce a
// rate that is in none. 640x480 has a range that happens to contain 30; 1080p
// does not, and asking for it that way aborted the app (SIGABRT in
// -[AVCaptureFigVideoDevice setActiveVideoMinFrameDuration:], 2026-12-08).
//
// So: pick the range that best contains the request and clamp into that one.
- (double)clampedFrameRateForFormat:(AVCaptureDeviceFormat *)format rate:(double)rate {
    AVFrameRateRange *best = nil;
    double bestDistance = 0;
    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
        double lo = range.minFrameRate, hi = range.maxFrameRate;
        if (hi <= 0)
            continue;
        if (lo <= 0)
            lo = kCameraMinimumFrameRate;
        // Distance from the request to this range: 0 when it contains it.
        double distance = 0;
        if (rate < lo)
            distance = lo - rate;
        else if (rate > hi)
            distance = rate - hi;
        if (best == nil || distance < bestDistance) {
            best = range;
            bestDistance = distance;
            if (distance == 0)
                break;
        }
    }
    if (best == nil)
        return kCameraDefaultFrameRate;
    double lo = best.minFrameRate, hi = best.maxFrameRate;
    if (lo <= 0)
        lo = kCameraMinimumFrameRate;
    if (rate < lo)
        rate = lo;
    if (rate > hi)
        rate = hi;
    return rate;
}

// Runs on _sessionQueue.
- (void)stopSessionLocked {
    AVCaptureSession *session = _session;
    lock(&_lock, 0);
    _session = nil;
    _device = nil;
    _input = nil;
    _output = nil;
    _photoOutput = nil;
    // The capture in flight, if any, reports to a completion the front-end
    // ignores once the geometry changed; dropping the reference lets it go.
    _photoRequest = nil;
    _photoMode = NO;
    unlock(&_lock);
    if (session == nil)
        return;
    if (session.isRunning)
        [session stopRunning];
    // The output's delegate holds no reference to this object in a way that
    // matters -- ARC drops the session and its graph here.
}

- (void)stopSessionWithNotify:(BOOL)notify {
    lock(&_lock, 0);
    BOOL wasHeld = _hasListener || _running || _starting;
    _hasListener = NO;
    _listener = nil;
    _running = NO;
    _starting = NO;
    _interrupted = NO;
    unlock(&_lock);

    dispatch_sync(_sessionQueue, ^{
        [self stopSessionLocked];
    });

    if (notify && wasHeld)
        [self notifyStop];
}

- (int)resume {
    if (![CameraCapture guestAccessAllowed]) {
        NSLog(@"CameraCapture: guest camera access is off, refusing to resume");
        return _EACCES;
    }

    lock(&_lock, 0);
    BOOL held = _hasListener;
    BOOL running = _running;
    unlock(&_lock);
    if (!held)
        return _EINVAL;
    if (running)
        return 0;

    // The session is kept (not torn down) across an interruption, so a
    // resume is a startRunning on the same graph; only a session that was
    // released outright needs configuring again.
    int err = [self ensureCameraPermission];
    if (err < 0)
        return err;

    __block BOOL configured = YES;
    dispatch_sync(_sessionQueue, ^{
        if (self->_session == nil) {
            configured = [self configureSession];
        }
    });
    if (!configured)
        return _EIO;

    if (![self startSession])
        return _EIO;

    lock(&_lock, 0);
    _running = YES;
    _interrupted = NO;
    unlock(&_lock);

    [self notifyStart];
    return 0;
}

- (void)releaseCapture:(id<CameraCaptureListener>)listener {
    lock(&_lock, 0);
    BOOL mine = _hasListener && _listener == listener;
    unlock(&_lock);
    if (!mine)
        return;
    [self stopSessionWithNotify:NO];
}

- (void)revoke {
    lock(&_lock, 0);
    BOOL held = _hasListener || _running;
    unlock(&_lock);
    if (!held)
        return;
    [self stopSessionWithNotify:YES];
}

- (void)notifyStop {
    id<CameraCaptureListener> listener;
    lock(&_lock, 0);
    listener = _listener;
    unlock(&_lock);
    if ([listener respondsToSelector:@selector(cameraCaptureDidStop:)])
        [listener cameraCaptureDidStop:self];
}

- (void)notifyStart {
    id<CameraCaptureListener> listener;
    lock(&_lock, 0);
    listener = _listener;
    unlock(&_lock);
    if ([listener respondsToSelector:@selector(cameraCaptureDidStart:)])
        [listener cameraCaptureDidStart:self];
}

#pragma mark - Reconfiguration

- (int)reconfigureWidth:(int)width height:(int)height
           includingPhoto:(BOOL)includePhoto
              outWidth:(int *)outWidth outHeight:(int *)outHeight {
    if (width <= 0 || height <= 0)
        return _EINVAL;

    lock(&_lock, 0);
    BOOL held = _hasListener;
    unlock(&_lock);
    if (!held)
        return _EINVAL;

    lock(&_lock, 0);
    _requestedWidth = width;
    _requestedHeight = height;
    _allowPhoto = includePhoto;
    unlock(&_lock);

    // A caller reaches an open node before it streams, so this is the usual
    // path for S_FMT, and it must really reconfigure. Reporting the requested
    // size and leaving the session on its old one told the guest 640x480 while
    // the camera kept delivering its native format, and every frame was then
    // dropped for not matching what the device had promised.
    __block BOOL configured = NO;
    dispatch_sync(_sessionQueue, ^{
        // Stop first either way: AVCaptureDevice refuses a format change on a
        // running session, and a stopped one loses nothing but a frame or two
        // of warm-up.
        BOOL wasRunning = self->_session.isRunning;
        [self stopSessionLocked];
        configured = [self configureSession];
        if (configured && wasRunning) {
            // A restarted sensor warms up again, and the clock is set before
            // startRunning for the same reason startSession does it there.
            lock(&self->_lock, 0);
            clock_gettime(CLOCK_MONOTONIC, &self->_settleStart);
            unlock(&self->_lock);
            [self->_session startRunning];
        }
    });
    if (!configured)
        return _EIO;

    lock(&_lock, 0);
    if (outWidth != NULL)
        *outWidth = _width;
    if (outHeight != NULL)
        *outHeight = _height;
    unlock(&_lock);
    return 0;
}

- (double)setFrameRate:(double)frameRate {
    if (!(frameRate > 0))
        return 0;
    lock(&_lock, 0);
    BOOL held = _hasListener;
    BOOL running = _running;
    unlock(&_lock);
    if (!held)
        return 0;

    if (!running) {
        lock(&_lock, 0);
        _requestedFrameRate = frameRate;
        unlock(&_lock);
        return frameRate;
    }

    __block double applied = frameRate;
    dispatch_sync(_sessionQueue, ^{
        AVCaptureDevice *device = self->_device;
        if (device == nil || device.activeFormat == nil)
            return;
        double clamped = [self clampedFrameRateForFormat:device.activeFormat rate:frameRate];
        NSError *error = nil;
        if ([device lockForConfiguration:&error]) {
            // Same throw as in configureSession: a duration the format does not
            // support raises NSInvalidArgumentException, so a guest's S_PARM
            // must not be able to abort the app. A refused rate leaves the
            // session at the rate it already had.
            BOOL accepted = NO;
            @try {
                device.activeVideoMinFrameDuration =
                    CMTimeMakeWithSeconds(1.0 / clamped, (int32_t) NSEC_PER_SEC);
                device.activeVideoMaxFrameDuration = device.activeVideoMinFrameDuration;
                accepted = YES;
            } @catch (NSException *exception) {
                NSLog(@"CameraCapture: S_PARM %.1f fps refused: %@", clamped, exception.reason);
            }
            [device unlockForConfiguration];
            if (accepted)
                applied = clamped;
        } else {
            NSLog(@"CameraCapture: could not set the frame rate: %@", error);
        }
    });

    lock(&_lock, 0);
    _frameRate = applied;
    _requestedFrameRate = applied;
    unlock(&_lock);
    return applied;
}

#pragma mark - Frames

- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection {
    (void) output;
    (void) connection;
    CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (pixelBuffer == NULL)
        return;

    id<CameraCaptureListener> listener;
    BOOL interrupted;
    lock(&_lock, 0);
    listener = _listener;
    interrupted = _interrupted;
    unlock(&_lock);
    if (listener == nil || interrupted) {
        [self noteDroppedFrame];
        return;
    }

    [listener cameraCapture:self didProducePixelBuffer:pixelBuffer];
}

#pragma mark - Lifecycle

- (void)applicationDidEnterBackground:(NSNotification *)UNUSED(note) {
    lock(&_lock, 0);
    BOOL running = _running;
    BOOL held = _hasListener;
    _running = NO;
    _interrupted = held;
    unlock(&_lock);
    if (!running)
        return;

    // iOS stops camera capture for a backgrounded app; doing it here means the
    // reader is told now rather than after a timeout, and the indicator goes
    // out without waiting for the system's grace period.
    dispatch_sync(_sessionQueue, ^{
        if (self->_session.isRunning)
            [self->_session stopRunning];
    });
    [self notifyStop];
}

- (void)applicationWillEnterForeground:(NSNotification *)UNUSED(note) {
    // The session is restarted by the reader's own STREAMON (-resume), which
    // is where V4L2 says streaming starts. Nothing here needs to guess
    // whether a program still wants frames or has moved on to something else.
}

- (void)sessionRuntimeError:(NSNotification *)note {
    // Every session in the process posts this notification, so only the one
    // this object owns matters.
    AVCaptureSession *session = note.object;
    lock(&_lock, 0);
    BOOL ours = session != nil && session == _session;
    unlock(&_lock);
    if (!ours)
        return;

    NSError *error = note.userInfo[AVCaptureSessionErrorKey];
    NSLog(@"CameraCapture: session runtime error: %@", error);
    lock(&_lock, 0);
    _running = NO;
    _interrupted = _hasListener;
    unlock(&_lock);
    [self notifyStop];
}

- (void)defaultsDidChange:(NSNotification *)UNUSED(note) {
    if ([CameraCapture guestAccessAllowed])
        return;
    [self revoke];
}

#pragma mark - State

- (BOOL)isRunning {
    lock(&_lock, 0);
    BOOL running = _running;
    unlock(&_lock);
    return running;
}

- (int)width {
    lock(&_lock, 0);
    int width = _width;
    unlock(&_lock);
    return width;
}

- (int)height {
    lock(&_lock, 0);
    int height = _height;
    unlock(&_lock);
    return height;
}

- (double)frameRate {
    lock(&_lock, 0);
    double rate = _frameRate;
    unlock(&_lock);
    return rate;
}

- (uint64_t)droppedFrames {
    lock(&_lock, 0);
    uint64_t dropped = _droppedFrames;
    unlock(&_lock);
    return dropped;
}

- (void)noteDroppedFrame {
    lock(&_lock, 0);
    _droppedFrames++;
    unlock(&_lock);
}

@end
