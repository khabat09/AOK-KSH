#import "AudioOutput.h"
#import "AudioCapture.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioQueue.h>

static const UInt32 kAudioOutputBufferCount = 3;
static const UInt32 kAudioOutputBufferBytes = 4096;

// The playback category this file installs when it finds a category that is
// neither Playback nor PlayAndRecord. Contributing to setCategory/restore here
// is process-wide state, so it is serialized and reference-counted: the first
// AudioOutput to start saves and (if needed) changes the category, and the last
// to stop puts it back.
static NSLock *g_session_lock = nil;
static int g_session_users = 0;
static NSString *g_session_saved_category = nil;
static NSString *g_session_saved_mode = nil;
static AVAudioSessionCategoryOptions g_session_saved_options = 0;
static BOOL g_session_changed = NO;

// Put the shared audio session into a category that actually plays out of the
// loudspeaker. The ALSA and /dev/dsp playback paths never touched the session,
// so they inherited whatever iOS started with. On a device a non-Playback,
// non-PlayAndRecord category can route to the earpiece: quiet, and sounding like
// one speaker. Switch to Playback (stereo, loudspeaker, full volume) the first
// time a stream starts, remembering the old settings, and restore them when the
// last stream stops. Leave PlayAndRecord alone -- AudioCapture owns it then, and
// it already carries DefaultToSpeaker.
static void AudioOutputSessionAcquire(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_session_lock = [[NSLock alloc] init];
    });
    [g_session_lock lock];
    if (g_session_users++ > 0) {
        [g_session_lock unlock];
        return;
    }

    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSString *category = session.category;
    // Leave PlayAndRecord alone only while recording is actually running --
    // AudioCapture owns it then and it already asks for DefaultToSpeaker. A
    // PlayAndRecord session with no live capture (the category was left behind)
    // still routes to the earpiece, so treat that as needing the switch too.
    BOOL captureActive = [[AudioCapture sharedCapture] readerCount] > 0;
    BOOL alreadyRight = [category isEqualToString:AVAudioSessionCategoryPlayback] ||
                        (captureActive && [category isEqualToString:AVAudioSessionCategoryPlayAndRecord]);
    if (!alreadyRight) {
        g_session_saved_category = category;
        g_session_saved_mode = session.mode;
        g_session_saved_options = session.categoryOptions;
        NSError *error = nil;
        if ([session setCategory:AVAudioSessionCategoryPlayback
                            mode:AVAudioSessionModeDefault
                         options:AVAudioSessionCategoryOptionMixWithOthers
                           error:&error]) {
            g_session_changed = YES;
        } else {
            NSLog(@"AudioOutput: setCategory(Playback) failed: %@", error);
        }
    }
    NSError *error = nil;
    if (![session setActive:YES error:&error])
        NSLog(@"AudioOutput: setActive failed: %@", error);
    [g_session_lock unlock];
}

static void AudioOutputSessionRelease(void) {
    [g_session_lock lock];
    if (g_session_users > 0 && --g_session_users == 0 && g_session_changed) {
        AVAudioSession *session = AVAudioSession.sharedInstance;
        NSError *error = nil;
        if (![session setCategory:g_session_saved_category ?: AVAudioSessionCategorySoloAmbient
                             mode:g_session_saved_mode ?: AVAudioSessionModeDefault
                          options:g_session_saved_options
                            error:&error])
            NSLog(@"AudioOutput: restoring category failed: %@", error);
        g_session_changed = NO;
        g_session_saved_category = nil;
        g_session_saved_mode = nil;
        g_session_saved_options = 0;
    }
    [g_session_lock unlock];
}

@interface AudioOutput () {
    AudioQueueRef _queue;
    AudioQueueBufferRef _buffers[kAudioOutputBufferCount];
    BOOL _running;
    BOOL _sessionAcquired;
}

@property (nonatomic, weak) id<AudioOutputDataSource> dataSource;
@property (nonatomic) int sampleRate;
@property (nonatomic) int channels;

@end

static void AudioOutputCallback(void *userData, AudioQueueRef queue, AudioQueueBufferRef buffer);

@implementation AudioOutput

- (instancetype)initWithSampleRate:(int)sampleRate
                          channels:(int)channels
                        dataSource:(id<AudioOutputDataSource>)dataSource {
    self = [super init];
    if (self != nil) {
        _sampleRate = sampleRate;
        _channels = channels;
        _dataSource = dataSource;
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (BOOL)start {
    if (_running)
        return YES;

    // Route playback to the loudspeaker before the queue is created, so the
    // queue is built for the category that actually plays stereo at full volume.
    AudioOutputSessionAcquire();
    _sessionAcquired = YES;

    // Always open the hardware queue in stereo. A mono source (a mono WAV, or a
    // guest that opened the device with 1 channel) is upmixed to both speakers
    // in enqueueBuffer; opening the queue mono on a device can route to a single
    // speaker and sound half as loud.
    AudioStreamBasicDescription format = {
        .mSampleRate = self.sampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
        .mFramesPerPacket = 1,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 16,
        .mBytesPerFrame = (UInt32) (2 * sizeof(int16_t)),
        .mBytesPerPacket = (UInt32) (2 * sizeof(int16_t)),
    };

    OSStatus status = AudioQueueNewOutput(&format, AudioOutputCallback, (__bridge void *) self,
                                          NULL, NULL, 0, &_queue);
    if (status != noErr) {
        [self releaseSessionIfHeld];
        return NO;
    }

    _running = YES;
    for (UInt32 index = 0; index < kAudioOutputBufferCount; index++) {
        status = AudioQueueAllocateBuffer(_queue, kAudioOutputBufferBytes, &_buffers[index]);
        if (status != noErr)
            break;
        [self enqueueBuffer:_buffers[index]];
    }
    if (status != noErr) {
        [self stop];
        return NO;
    }

    status = AudioQueueStart(_queue, NULL);
    if (status != noErr) {
        [self stop];
        return NO;
    }
    return YES;
}

- (void)stop {
    if (!_running && _queue == NULL) {
        [self releaseSessionIfHeld];
        return;
    }

    _running = NO;
    if (_queue != NULL) {
        AudioQueueStop(_queue, true);
        AudioQueueDispose(_queue, true);
        _queue = NULL;
    }
    for (UInt32 index = 0; index < kAudioOutputBufferCount; index++)
        _buffers[index] = NULL;
    [self releaseSessionIfHeld];
}

// Drop this instance's claim on the shared session exactly once, so the last
// stream to stop restores the category that was there before playback began.
- (void)releaseSessionIfHeld {
    if (_sessionAcquired) {
        _sessionAcquired = NO;
        AudioOutputSessionRelease();
    }
}

- (void)enqueueBuffer:(AudioQueueBufferRef)buffer {
    if (!_running || buffer == NULL)
        return;

    void *dest = buffer->mAudioData;
    size_t capacity = buffer->mAudioDataBytesCapacity;

    if (self.channels == 2) {
        // Stereo source: the data source renders interleaved L/R straight in.
        memset(dest, 0, capacity);
        @autoreleasepool {
            [self.dataSource audioOutput:self renderIntoBuffer:dest capacity:capacity];
        }
    } else {
        // Mono source, stereo queue: render mono into the first half, then
        // duplicate every sample into both channels so the buffer is filled at
        // full length and plays out of both speakers.
        size_t monoBytes = capacity / 2;          // frames we will produce
        uint8_t *mono = malloc(monoBytes);
        int16_t *out = dest;
        size_t frames = 0;
        if (mono != NULL) {
            memset(mono, 0, monoBytes);
            @autoreleasepool {
                [self.dataSource audioOutput:self renderIntoBuffer:mono capacity:monoBytes];
            }
            int16_t *in = (int16_t *) mono;
            frames = monoBytes / sizeof(int16_t);
            for (size_t i = 0; i < frames; i++) {
                out[i * 2] = in[i];
                out[i * 2 + 1] = in[i];
            }
            free(mono);
        }
        // Silence any tail the mono render did not cover (e.g. malloc failed).
        memset(dest + frames * 2 * sizeof(int16_t), 0,
               capacity - frames * 2 * sizeof(int16_t));
    }
    buffer->mAudioDataByteSize = (UInt32) capacity;
    AudioQueueEnqueueBuffer(_queue, buffer, 0, NULL);
}

@end

static void AudioOutputCallback(void *userData, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    (void) queue;
    AudioOutput *output = (__bridge AudioOutput *) userData;
    [output enqueueBuffer:buffer];
}
