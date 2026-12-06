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

static NSString *const kCameraDefaultCard = @"AOK Camera";

// The size a fresh node starts at. VGA is what every device can deliver, at a
// cost an emulated guest can keep up with; S_FMT raises it.
static const int kCameraDefaultWidth = 640;
static const int kCameraDefaultHeight = 480;
// 30 is the rate /dev/video's MJPEG path can hold at VGA on a phone; S_PARM
// can ask for less, or for what the format supports at a smaller size.
static const double kCameraDefaultFrameRate = 30.0;
static const double kCameraMinimumFrameRate = 1.0;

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

    CameraCapturePosition _position;
    int _width;
    int _height;
    double _frameRate;
    int _requestedWidth;
    int _requestedHeight;
    double _requestedFrameRate;

    BOOL _running;
    BOOL _starting;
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
                                        height:(int)height;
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
        _width = kCameraDefaultWidth;
        _height = kCameraDefaultHeight;
        _frameRate = kCameraDefaultFrameRate;
        _requestedWidth = kCameraDefaultWidth;
        _requestedHeight = kCameraDefaultHeight;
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

- (NSArray<NSValue *> *)supportedFrameSizes {
    AVCaptureDevice *device = [CameraCapture deviceForPosition:_position];
    NSMutableArray<NSValue *> *sizes = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (AVCaptureDeviceFormat *format in device.formats) {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        if (dims.width <= 0 || dims.height <= 0)
            continue;
        NSString *key = [NSString stringWithFormat:@"%dx%d", dims.width, dims.height];
        if ([seen containsObject:key])
            continue;
        [seen addObject:key];
        [sizes addObject:[NSValue valueWithCGSize:CGSizeMake(dims.width, dims.height)]];
    }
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

- (AVCaptureDeviceFormat *)bestFormatForDevice:(AVCaptureDevice *)device
                                         width:(int)width
                                        height:(int)height {
    AVCaptureDeviceFormat *best = nil;
    long bestDistance = LONG_MAX;
    for (AVCaptureDeviceFormat *format in device.formats) {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
        if (dims.width <= 0 || dims.height <= 0)
            continue;
        long distance = labs((long) dims.width - width) + labs((long) dims.height - height);
        if (distance < bestDistance) {
            bestDistance = distance;
            best = format;
        }
        if (distance == 0)
            break;
    }
    return best;
}

- (BOOL)nearestSizeToWidth:(int)width height:(int)height
                 outWidth:(int *)outWidth outHeight:(int *)outHeight {
    AVCaptureDevice *device = [CameraCapture deviceForPosition:_position];
    AVCaptureDeviceFormat *format = [self bestFormatForDevice:device width:width height:height];
    if (format == nil)
        return NO;
    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
    if (outWidth != NULL)
        *outWidth = dims.width;
    if (outHeight != NULL)
        *outHeight = dims.height;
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

    AVCaptureDeviceFormat *format = [self bestFormatForDevice:device
                                                       width:_requestedWidth
                                                      height:_requestedHeight];
    if (format == nil) {
        NSLog(@"CameraCapture: the camera lists no usable format");
        [session commitConfiguration];
        return NO;
    }
    if (format != nil) {
        if ([device lockForConfiguration:&error]) {
            device.activeFormat = format;
            double rate = [self clampedFrameRateForFormat:format rate:_requestedFrameRate];
            device.activeVideoMinFrameDuration =
                CMTimeMakeWithSeconds(1.0 / rate, (int32_t) NSEC_PER_SEC);
            device.activeVideoMaxFrameDuration = device.activeVideoMinFrameDuration;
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

    [session commitConfiguration];

    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription);
    double rate = [self clampedFrameRateForFormat:format rate:_requestedFrameRate];

    lock(&_lock, 0);
    _session = session;
    _device = device;
    _input = input;
    _output = output;
    _width = dims.width;
    _height = dims.height;
    _frameRate = rate;
    unlock(&_lock);
    return YES;
}

- (double)clampedFrameRateForFormat:(AVCaptureDeviceFormat *)format rate:(double)rate {
    double min = 0, max = 0;
    for (AVFrameRateRange *range in format.videoSupportedFrameRateRanges) {
        if (min == 0 || range.minFrameRate < min)
            min = range.minFrameRate;
        if (range.maxFrameRate > max)
            max = range.maxFrameRate;
    }
    if (max <= 0)
        return kCameraDefaultFrameRate;
    if (min <= 0)
        min = kCameraMinimumFrameRate;
    if (rate < min)
        rate = min;
    if (rate > max)
        rate = max;
    return rate;
}

// Runs on _sessionQueue.
- (void)stopSessionLocked {
    AVCaptureSession *session = _session;
    _session = nil;
    _device = nil;
    _input = nil;
    _output = nil;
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
              outWidth:(int *)outWidth outHeight:(int *)outHeight {
    if (width <= 0 || height <= 0)
        return _EINVAL;

    lock(&_lock, 0);
    BOOL held = _hasListener;
    BOOL running = _running;
    unlock(&_lock);
    if (!held)
        return _EINVAL;

    lock(&_lock, 0);
    _requestedWidth = width;
    _requestedHeight = height;
    unlock(&_lock);

    if (!running) {
        // Nothing is streaming: the size is applied when the session next
        // starts, and the answer is what that start will use.
        int actualWidth = width, actualHeight = height;
        if (![self nearestSizeToWidth:width height:height
                             outWidth:&actualWidth outHeight:&actualHeight])
            return _EINVAL;
        if (outWidth != NULL)
            *outWidth = actualWidth;
        if (outHeight != NULL)
            *outHeight = actualHeight;
        return 0;
    }

    __block BOOL configured = NO;
    dispatch_sync(_sessionQueue, ^{
        [self stopSessionLocked];
        configured = [self configureSession];
        if (configured) {
            if (!self->_session.isRunning)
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
            device.activeVideoMinFrameDuration =
                CMTimeMakeWithSeconds(1.0 / clamped, (int32_t) NSEC_PER_SEC);
            device.activeVideoMaxFrameDuration = device.activeVideoMinFrameDuration;
            [device unlockForConfiguration];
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
