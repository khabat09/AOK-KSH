#import <Foundation/Foundation.h>

#include <limits.h>
#include <stdint.h>
#include <string.h>
#include <sys/param.h>
#include <unistd.h>

#include "AudioALSA.h"
#include "AudioOutput.h"
#include "AudioCapture.h"
#include "fs/dev.h"
#include "fs/devices.h"
#include "fs/poll.h"
#include "kernel/abi.h"
#include "kernel/calls.h"
#include "kernel/errno.h"
#include "kernel/fs.h"
#include "kernel/task.h"
#include "util/sync.h"
#include "util/timer.h"

// A deliberately small ALSA implementation: the ioctls alsa-lib's `hw` PCM
// plugin issues, plus the control node that plugin opens before it opens the
// PCM one. Everything above `hw` (plug, default, dmix, ...) then works because
// identical byte streams arrive through the same ioctl numbers.
//
// The UAPI structs differ between 32- and 64-bit guests (uframes_t is a C
// long, and `snd_pcm_status`/`snd_pcm_sync_ptr` embed time_t and uframes_t),
// and the command number itself encodes the guest's struct size. The kernel
// hands us exactly that many bytes, so the ioctl handlers decode each field
// with an explicit offset rather than casting to a host struct. The layout of
// the parts that do not depend on the word size (masks, intervals, the fixed
// char arrays) is identical everywhere.

#define ALSA_NR(cmd)   ((unsigned) (cmd) & 0xffu)
#define ALSA_TYPE(cmd) (((unsigned) (cmd) >> 8) & 0xffu)
#define ALSA_SIZE(cmd) (((unsigned) (cmd) >> 16) & 0x3fffu)

#define ALSA_TYPE_PCM 'A'
#define ALSA_TYPE_CTL 'U'

#define SNDRV_PCM_VERSION_ 0x0002000fu // SNDRV_PROTOCOL_VERSION(2, 0, 15)
#define SNDRV_CTL_VERSION_ 0x00020009u // SNDRV_PROTOCOL_VERSION(2, 0, 9)

// snd_pcm_state_t
enum {
    PCM_STATE_OPEN = 0,
    PCM_STATE_SETUP = 1,
    PCM_STATE_PREPARED = 2,
    PCM_STATE_RUNNING = 3,
    PCM_STATE_XRUN = 4,
    PCM_STATE_DRAINING = 5,
    PCM_STATE_PAUSED = 6,
    PCM_STATE_SUSPENDED = 7,
    PCM_STATE_DISCONNECTED = 8,
};

// pcm access / format
#define PCM_ACCESS_RW_INTERLEAVED 3
#define PCM_FORMAT_S16_LE 2
#define PCM_SUBFORMAT_STD 0

// snd_pcm_hw_params layout (same field offsets on 32- and 64-bit up to
// fifo_size; only the width of fifo_size and the reserved tail differ).
#define HW_MASK_BASE 4
#define HW_MASK_COUNT 3
#define HW_MASK_BYTES 32
#define HW_INTERVAL_BASE 260
#define HW_INTERVAL_BYTES 12
#define HW_RMASK 512
#define HW_CMASK 516
#define HW_INFO 520
#define HW_MSBITS 524
#define HW_RATE_NUM 528
#define HW_RATE_DEN 532
#define HW_FIFO_SIZE 536

// interval flags
#define INT_OPENMIN 0x1u
#define INT_OPENMAX 0x2u
#define INT_INTEGER 0x4u
#define INT_EMPTY 0x8u

// hw param indices
enum {
    P_SAMPLE_BITS = 8,
    P_FRAME_BITS = 9,
    P_CHANNELS = 10,
    P_RATE = 11,
    P_PERIOD_TIME = 12,
    P_PERIOD_SIZE = 13,
    P_PERIOD_BYTES = 14,
    P_PERIODS = 15,
    P_BUFFER_TIME = 16,
    P_BUFFER_SIZE = 17,
    P_BUFFER_BYTES = 18,
    P_TICK_TIME = 19,
};

static bool alsa_abi64(void) {
    return current == NULL || guest_abi_is_64bit(current->abi);
}

// Two field layouts reach us, distinguished by the guest pointer size:
//   LP64   64-bit guest (arm64/amd64/riscv64/ppc64), 64-bit long and time_t.
//   ILP32  32-bit guest (i386), 32-bit long and (by default) 32-bit time_t.
// A 32-bit guest built with 64-bit time_t (an opt-in: glibc _TIME_BITS=64)
// sends larger STATUS and SYNC_PTR structs. Writing those fields at the
// 32-bit offsets would be wrong, so the size checks in ioctl: below refuse
// them with EINVAL rather than return silently corrupt status.
typedef enum {
    ALSA_LAYOUT_LP64 = 0,
    ALSA_LAYOUT_ILP32,
} alsa_layout_t;

static alsa_layout_t alsa_layout(void) {
    return alsa_abi64() ? ALSA_LAYOUT_LP64 : ALSA_LAYOUT_ILP32;
}

static size_t alsa_uframes_size(void) {
    return alsa_abi64() ? 8 : 4;
}

static uint32_t alsa_rd32(const uint8_t *p, size_t off) {
    uint32_t v;
    memcpy(&v, p + off, sizeof(v));
    return v;
}

static void alsa_wr32(uint8_t *p, size_t off, uint32_t v) {
    memcpy(p + off, &v, sizeof(v));
}

static uint64_t alsa_rd64(const uint8_t *p, size_t off) {
    uint64_t v;
    memcpy(&v, p + off, sizeof(v));
    return v;
}

static void alsa_wr64(uint8_t *p, size_t off, uint64_t v) {
    memcpy(p + off, &v, sizeof(v));
}

static uint64_t alsa_rd_uframes(const uint8_t *p, size_t off) {
    if (alsa_uframes_size() == 8)
        return alsa_rd64(p, off);
    return alsa_rd32(p, off);
}

static void alsa_wr_uframes(uint8_t *p, size_t off, uint64_t v) {
    if (alsa_uframes_size() == 8)
        alsa_wr64(p, off, v);
    else
        alsa_wr32(p, off, (uint32_t) v);
}

static uint8_t *alsa_hw_mask(uint8_t *p, int idx) {
    return p + HW_MASK_BASE + idx * HW_MASK_BYTES;
}

static uint8_t *alsa_hw_interval(uint8_t *p, int param) {
    return p + HW_INTERVAL_BASE + (param - P_SAMPLE_BITS) * HW_INTERVAL_BYTES;
}

static int alsa_mask_first(const uint8_t *m) {
    for (int i = 0; i < 256; i++)
        if (m[i / 8] & (1u << (i % 8)))
            return i;
    return -1;
}

static bool alsa_mask_empty(const uint8_t *m) {
    for (int i = 0; i < HW_MASK_BYTES; i++)
        if (m[i] != 0)
            return false;
    return true;
}

static bool alsa_mask_single(const uint8_t *m) {
    int bits = 0;
    for (int i = 0; i < 256; i++)
        if (m[i / 8] & (1u << (i % 8)))
            bits++;
    return bits == 1;
}

static uint32_t alsa_interval_min(const uint8_t *p, int param) {
    return alsa_rd32(p, HW_INTERVAL_BASE + (param - P_SAMPLE_BITS) * HW_INTERVAL_BYTES);
}

static uint32_t alsa_interval_max(const uint8_t *p, int param) {
    return alsa_rd32(p, HW_INTERVAL_BASE + (param - P_SAMPLE_BITS) * HW_INTERVAL_BYTES + 4);
}

static uint32_t alsa_interval_flags(const uint8_t *p, int param) {
    return alsa_rd32(p, HW_INTERVAL_BASE + (param - P_SAMPLE_BITS) * HW_INTERVAL_BYTES + 8);
}

static bool alsa_interval_empty(const uint8_t *p, int param) {
    return (alsa_interval_flags(p, param) & INT_EMPTY) != 0 ||
           alsa_interval_min(p, param) > alsa_interval_max(p, param);
}

static int alsa_interval_intersect(uint8_t *p, int param, uint32_t lo, uint32_t hi,
                                   bool integer, bool *changed) {
    uint8_t *i = alsa_hw_interval(p, param);
    uint32_t min = alsa_rd32(i, 0);
    uint32_t max = alsa_rd32(i, 4);
    uint32_t flags = alsa_rd32(i, 8);
    uint32_t newMin = min, newMax = max;

    if (newMin < lo)
        newMin = lo;
    if (newMax > hi)
        newMax = hi;
    if (newMin != min || newMax != max)
        *changed = true;
    if (newMin > min)
        flags &= ~INT_OPENMIN; // the new bound is inclusive
    if (newMax < max)
        flags &= ~INT_OPENMAX;
    if (integer)
        flags |= INT_INTEGER;
    if (newMin > newMax)
        flags |= INT_EMPTY;
    alsa_wr32(i, 0, newMin);
    alsa_wr32(i, 4, newMax);
    alsa_wr32(i, 8, flags);
    return (flags & INT_EMPTY) ? _EINVAL : 0;
}

// A small interval, mirroring the kernel's snd_interval. The hw-rule set below
// computes derived parameters (period/buffer sizes, their byte and time forms,
// and the frame bits) with real interval arithmetic. Unlike the previous
// "narrow to an exact single" version, a derived value that does not divide
// evenly (e.g. period_size = period_time * rate / 1e6 with 125000 us at 44100
// Hz = 5512.5 frames) stays an OPEN interval [5512, 5513) instead of being
// forced to a single that contradicts its own derivation and empties the
// dependent parameter. aplay's set_period_time_near()/set_buffer_time_near()
// rely on that: they set a period time that is not an exact frame multiple and
// expect the reverse derivation to keep it open, not fail with EINVAL.
typedef struct {
    uint32_t min, max;
    bool openmin, openmax, integer, empty;
} alsa_iv_t;

static alsa_iv_t alsa_iv_read(const uint8_t *p, int param) {
    alsa_iv_t v;
    uint32_t f = alsa_interval_flags(p, param);
    v.min = alsa_interval_min(p, param);
    v.max = alsa_interval_max(p, param);
    v.openmin = (f & INT_OPENMIN) != 0;
    v.openmax = (f & INT_OPENMAX) != 0;
    v.integer = (f & INT_INTEGER) != 0;
    v.empty = (f & INT_EMPTY) != 0 || v.min > v.max;
    return v;
}

static void alsa_iv_write(uint8_t *p, int param, alsa_iv_t v) {
    uint32_t f = 0;
    if (v.openmin) f |= INT_OPENMIN;
    if (v.openmax) f |= INT_OPENMAX;
    if (v.integer) f |= INT_INTEGER;
    if (v.empty || v.min > v.max) f |= INT_EMPTY;
    alsa_wr32(alsa_hw_interval(p, param), 0, v.min);
    alsa_wr32(alsa_hw_interval(p, param), 4, v.max);
    alsa_wr32(alsa_hw_interval(p, param), 8, f);
}

static bool alsa_iv_empty(const alsa_iv_t *v) { return v->empty || v->min > v->max; }

// snd_interval_refine: intersect dst with v, honoring open bounds. Returns < 0
// on empty, 0 if unchanged, 1 if changed. An integer interval closes open
// bounds (min++/max--) the way the kernel does.
static int alsa_iv_refine(alsa_iv_t *i, const alsa_iv_t *v) {
    int changed = 0;
    if (alsa_iv_empty(i))
        return _EINVAL;
    if (i->min < v->min) {
        i->min = v->min; i->openmin = v->openmin; changed = 1;
    } else if (i->min == v->min && !i->openmin && v->openmin) {
        i->openmin = 1; changed = 1;
    }
    if (i->max > v->max) {
        i->max = v->max; i->openmax = v->openmax; changed = 1;
    } else if (i->max == v->max && !i->openmax && v->openmax) {
        i->openmax = 1; changed = 1;
    }
    if (!i->integer && v->integer) {
        i->integer = 1; changed = 1;
    }
    if (i->integer) {
        if (i->openmin) { i->min++; i->openmin = 0; }
        if (i->openmax) { i->max--; i->openmax = 0; }
    } else if (!i->openmin && !i->openmax && i->min == i->max) {
        i->integer = 1;
    }
    if (alsa_iv_empty(i)) {
        i->empty = 1;
        return _EINVAL;
    }
    return changed;
}

static uint32_t alsa_iv_div32(uint32_t a, uint32_t b, uint32_t *r) {
    if (b == 0) { *r = 0; return UINT32_MAX; }
    *r = a % b;
    return a / b;
}

static uint32_t alsa_iv_muldiv32(uint32_t a, uint32_t b, uint32_t c, uint32_t *r) {
    uint64_t n = (uint64_t) a * b;
    if (c == 0) { *r = 0; return UINT32_MAX; }
    *r = (uint32_t) (n % c);
    n /= c;
    if (n >= UINT32_MAX) { *r = 0; return UINT32_MAX; }
    return (uint32_t) n;
}

// snd_interval a * b (capped at UINT32_MAX)
static alsa_iv_t alsa_iv_mul(const alsa_iv_t *a, const alsa_iv_t *b) {
    alsa_iv_t c;
    c.empty = 0;
    c.min = (uint64_t) a->min * b->min > UINT32_MAX ? UINT32_MAX : a->min * b->min;
    c.openmin = a->openmin || b->openmin;
    c.max = (uint64_t) a->max * b->max > UINT32_MAX ? UINT32_MAX : a->max * b->max;
    c.openmax = a->openmax || b->openmax;
    c.integer = a->integer && b->integer;
    if (alsa_iv_empty(&c)) c.empty = 1;
    return c;
}

// snd_interval a / b (rounds, produces open bounds on remainder)
static alsa_iv_t alsa_iv_div(const alsa_iv_t *a, const alsa_iv_t *b) {
    alsa_iv_t c;
    uint32_t r;
    c.empty = 0;
    c.min = alsa_iv_div32(a->min, b->max, &r);
    c.openmin = (r != 0) || a->openmin || b->openmax;
    if (b->min > 0) {
        c.max = alsa_iv_div32(a->max, b->min, &r);
        if (r) {
            c.max++; c.openmax = 1;
        } else {
            c.openmax = a->openmax || b->openmin;
        }
    } else {
        c.max = UINT32_MAX; c.openmax = 0;
    }
    c.integer = 0;
    if (alsa_iv_empty(&c)) c.empty = 1;
    return c;
}

// snd_interval a * b / k (rounds up on remainder)
static alsa_iv_t alsa_iv_muldivk(const alsa_iv_t *a, const alsa_iv_t *b, uint32_t k) {
    alsa_iv_t c;
    uint32_t r;
    c.empty = 0;
    c.min = alsa_iv_muldiv32(a->min, b->min, k, &r);
    c.openmin = (r != 0) || a->openmin || b->openmin;
    c.max = alsa_iv_muldiv32(a->max, b->max, k, &r);
    if (r) {
        c.max++; c.openmax = 1;
    } else {
        c.openmax = a->openmax || b->openmax;
    }
    c.integer = 0;
    if (alsa_iv_empty(&c)) c.empty = 1;
    return c;
}

// snd_interval a * k / b (rounds up on remainder)
static alsa_iv_t alsa_iv_mulkdiv(const alsa_iv_t *a, uint32_t k, const alsa_iv_t *b) {
    alsa_iv_t c;
    uint32_t r;
    c.empty = 0;
    c.min = alsa_iv_muldiv32(a->min, k, b->max, &r);
    c.openmin = (r != 0) || a->openmin || b->openmax;
    if (b->min > 0) {
        c.max = alsa_iv_muldiv32(a->max, k, b->min, &r);
        if (r) {
            c.max++; c.openmax = 1;
        } else {
            c.openmax = a->openmax || b->openmin;
        }
    } else {
        c.max = UINT32_MAX; c.openmax = 0;
    }
    c.integer = 0;
    if (alsa_iv_empty(&c)) c.empty = 1;
    return c;
}

// Run one kernel hw-rule: var = f(dep0, dep1). Refine var with the computed
// interval; return changed (1) if var moved. k/kind encode the function.
typedef struct { int var, d0, d1; uint32_t k; int kind; } alsa_rule_t;
enum { ALSA_RULE_MUL = 0, ALSA_RULE_DIV = 1, ALSA_RULE_MULDIVK = 2, ALSA_RULE_MULKDIV = 3 };

static int alsa_run_rule(uint8_t *p, int param, alsa_rule_t r, uint32_t *cmask) {
    alsa_iv_t a = alsa_iv_read(p, r.d0);
    alsa_iv_t b = alsa_iv_read(p, r.d1);
    alsa_iv_t c;
    if (alsa_iv_empty(&a) || alsa_iv_empty(&b))
        return 0;
    switch (r.kind) {
        case ALSA_RULE_MUL: c = alsa_iv_mul(&a, &b); break;
        case ALSA_RULE_DIV: c = alsa_iv_div(&a, &b); break;
        case ALSA_RULE_MULDIVK: c = alsa_iv_muldivk(&a, &b, r.k); break;
        default: c = alsa_iv_mulkdiv(&a, r.k, &b); break;
    }
    alsa_iv_t cur = alsa_iv_read(p, param);
    int ch = alsa_iv_refine(&cur, &c);
    if (ch < 0)
        return ch;
    if (ch > 0) {
        alsa_iv_write(p, param, cur);
        *cmask |= 1u << param;
    }
    return ch;
}

// The kernel's hw-rule set (refine_rules[] in alsa-lib pcm_params.c), applied
// to a fixpoint. A rule fires whenever a dependency changed, not only when it
// is a single value; the interval arithmetic keeps derived parameters open
// when the exact target is not representable, so a fixed period time like
// 125000 us at 44100 Hz does not empty period_size.
static void alsa_derive(uint8_t *p, uint32_t *cmask) {
    static const alsa_rule_t rules[] = {
        { P_SAMPLE_BITS, P_FRAME_BITS, P_CHANNELS, 0, ALSA_RULE_DIV },
        { P_FRAME_BITS, P_SAMPLE_BITS, P_CHANNELS, 0, ALSA_RULE_MUL },
        { P_FRAME_BITS, P_PERIOD_BYTES, P_PERIOD_SIZE, 8, ALSA_RULE_MULKDIV },
        { P_FRAME_BITS, P_BUFFER_BYTES, P_BUFFER_SIZE, 8, ALSA_RULE_MULKDIV },
        { P_CHANNELS, P_FRAME_BITS, P_SAMPLE_BITS, 0, ALSA_RULE_DIV },
        { P_RATE, P_PERIOD_SIZE, P_PERIOD_TIME, 1000000, ALSA_RULE_MULKDIV },
        { P_RATE, P_BUFFER_SIZE, P_BUFFER_TIME, 1000000, ALSA_RULE_MULKDIV },
        { P_PERIODS, P_BUFFER_SIZE, P_PERIOD_SIZE, 0, ALSA_RULE_DIV },
        { P_PERIOD_SIZE, P_BUFFER_SIZE, P_PERIODS, 0, ALSA_RULE_DIV },
        { P_PERIOD_SIZE, P_PERIOD_BYTES, P_FRAME_BITS, 8, ALSA_RULE_MULKDIV },
        { P_PERIOD_SIZE, P_PERIOD_TIME, P_RATE, 1000000, ALSA_RULE_MULDIVK },
        { P_BUFFER_SIZE, P_PERIOD_SIZE, P_PERIODS, 0, ALSA_RULE_MUL },
        { P_BUFFER_SIZE, P_BUFFER_BYTES, P_FRAME_BITS, 8, ALSA_RULE_MULKDIV },
        { P_BUFFER_SIZE, P_BUFFER_TIME, P_RATE, 1000000, ALSA_RULE_MULDIVK },
        { P_PERIOD_BYTES, P_PERIOD_SIZE, P_FRAME_BITS, 8, ALSA_RULE_MULDIVK },
        { P_BUFFER_BYTES, P_BUFFER_SIZE, P_FRAME_BITS, 8, ALSA_RULE_MULDIVK },
        { P_PERIOD_TIME, P_PERIOD_SIZE, P_RATE, 1000000, ALSA_RULE_MULKDIV },
        { P_BUFFER_TIME, P_BUFFER_SIZE, P_RATE, 1000000, ALSA_RULE_MULKDIV },
    };
    enum { NRULES = (int) (sizeof(rules) / sizeof(rules[0])) };

    // vstamp[k] and rstamp[r] mirror snd_pcm_hw_refine_soft's dirty tracking.
    uint32_t vstamp[P_TICK_TIME + 1], rstamp[NRULES];
    unsigned stamp = 2;
    uint32_t rmask = alsa_rd32(p, HW_RMASK);
    for (int k = 0; k < NRULES; k++) rstamp[k] = 0;
    for (int k = P_SAMPLE_BITS; k <= P_TICK_TIME; k++) vstamp[k] = (rmask & (1u << k)) ? 1 : 0;

    bool again;
    do {
        again = false;
        for (int k = 0; k < NRULES; k++) {
            const alsa_rule_t *r = &rules[k];
            if (vstamp[r->d0] <= rstamp[k] && vstamp[r->d1] <= rstamp[k])
                continue;
            int changed = alsa_run_rule(p, r->var, *r, cmask);
            rstamp[k] = stamp;
            if (changed > 0) {
                vstamp[r->var] = stamp;
                again = true;
            } else if (changed < 0) {
                return; // empty: leave it; HW_PARAMS will reject with EINVAL
            }
            stamp++;
        }
    } while (again);
}

static void alsa_put_string(uint8_t *p, size_t off, size_t cap, const char *s) {
    size_t len = strlen(s);
    if (len >= cap)
        len = cap - 1;
    memcpy(p + off, s, len);
    p[off + len] = 0;
}

#pragma mark - Stream

@interface AudioPCMStream : NSObject <AudioOutputDataSource, AudioCaptureListener> {
    lock_t _lock;
    cond_t _spaceAvailable;
    cond_t _dataAvailable;
    cond_t _drained;
    cond_t _stateChanged;

    // Playback ring, in bytes. Sized to buffer_size frames by HW_PARAMS.
    uint8_t *_ring;
    size_t _ringCapacityBytes;
    size_t _ringReadOffset;
    size_t _ringWriteOffset;
    size_t _ringUsedBytes;

    // Monotonic counters in frames. They are reported modulo _boundary.
    uint64_t _applPtr;
    uint64_t _hwPtr;
    uint64_t _boundary;

    BOOL _closing;
}

@property (nonatomic, assign) struct fd *guestFD;
@property (nonatomic) BOOL isCapture;

@property (nonatomic) int streamState;
@property (nonatomic) int sampleRate;
@property (nonatomic) int channels;
@property (nonatomic) size_t frameBytes;
@property (nonatomic) unsigned periodSize;
@property (nonatomic) unsigned bufferSize;
@property (nonatomic) unsigned periodBytes;
@property (nonatomic) unsigned bufferBytes;

@property (nonatomic) uint64_t availMin;
@property (nonatomic) uint64_t startThreshold;
@property (nonatomic) uint64_t stopThreshold;
@property (nonatomic) uint64_t silenceThreshold;
@property (nonatomic) uint64_t silenceSize;
@property (nonatomic) unsigned tstampMode;
@property (nonatomic) unsigned tstampType;

@property (nonatomic, strong) AudioOutput *output;
@property (nonatomic, strong) AudioCapture *capture;
@property (nonatomic) BOOL captureAcquired;

- (int)ioctl:(int)cmd arg:(void *)arg size:(size_t)size;
- (ssize_t)writeBytes:(const void *)buf size:(size_t)size nonBlocking:(BOOL)nonBlocking;
- (ssize_t)readBytes:(void *)buf size:(size_t)size nonBlocking:(BOOL)nonBlocking;
- (int)pollMask;
- (void)closeStream;

@end

@implementation AudioPCMStream

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        lock_init(&_lock, "audio_alsa_pcm\0");
        cond_init(&_spaceAvailable);
        cond_init(&_dataAvailable);
        cond_init(&_drained);
        cond_init(&_stateChanged);
        _streamState = PCM_STATE_OPEN;
        _sampleRate = 48000;
        _channels = 1;
        _frameBytes = 2;
        _availMin = 1;
        _startThreshold = 1;
        _stopThreshold = 0;
        _boundary = 0x40000000;
    }
    return self;
}

- (void)dealloc {
    self.guestFD = NULL;
    [self closeStream];
    free(_ring);
    cond_destroy(&_spaceAvailable);
    cond_destroy(&_dataAvailable);
    cond_destroy(&_drained);
    cond_destroy(&_stateChanged);
}

#pragma mark Playback engine

- (BOOL)startPlayback {
    if (self.isCapture)
        return YES;
    lock(&_lock, 0);
    if (_output != nil) {
        unlock(&_lock);
        return YES;
    }
    int rate = _sampleRate;
    int channels = _channels;
    unlock(&_lock);

    AudioOutput *output = [[AudioOutput alloc] initWithSampleRate:rate
                                                         channels:channels
                                                       dataSource:self];
    BOOL started = [output start];
    if (!started)
        return NO;

    lock(&_lock, 0);
    if (_closing) {
        unlock(&_lock);
        [output stop];
        return NO;
    }
    self.output = output;
    unlock(&_lock);
    return YES;
}

- (void)stopPlayback {
    AudioOutput *output = nil;
    lock(&_lock, 0);
    output = self.output;
    self.output = nil;
    unlock(&_lock);
    [output stop];
}

#pragma mark Capture engine

- (void)releaseCaptureIfAny {
    AudioCapture *capture = nil;
    BOOL hadCapture = NO;
    lock(&_lock, 0);
    if (_captureAcquired) {
        capture = self.capture;
        self.capture = nil;
        _captureAcquired = NO;
        hadCapture = YES;
    }
    unlock(&_lock);
    if (hadCapture) {
        [capture removeListener:self];
        [capture releaseCapture];
    }
}

- (int)acquireCaptureWithRate:(int)rate channels:(int)channels {
    AudioCapture *capture = [AudioCapture sharedCapture];
    int err = 0;
    if ([capture readerCount] == 0) {
        err = [capture setSampleRate:rate];
        if (err < 0)
            return err;
        err = [capture setChannels:channels];
        if (err < 0)
            return err;
        err = [capture setSampleFormat:AudioCaptureSampleFormatS16LE];
        if (err < 0)
            return err;
    } else if ([capture sampleRate] != rate || [capture channels] != channels) {
        // Another opener (the other ALSA direction, or /dev/mic) already owns
        // the one capture stream at a different configuration. AudioCapture
        // refuses parameter changes while running, and so do we.
        return _EBUSY;
    }

    err = [capture acquire];
    if (err < 0)
        return err;
    [capture addListener:self];

    lock(&_lock, 0);
    self.capture = capture;
    _captureAcquired = YES;
    unlock(&_lock);
    return 0;
}

#pragma mark Params

- (int)refineParams:(uint8_t *)p {
    uint32_t rmask = alsa_rd32(p, HW_RMASK);
    uint32_t cmask = alsa_rd32(p, HW_CMASK);

    // An empty parameter is invalid even when the caller did not ask to
    // refine it, matching snd_pcm_hw_refine().
    for (int i = 0; i < HW_MASK_COUNT; i++)
        if (alsa_mask_empty(alsa_hw_mask(p, i)))
            return _EINVAL;
    for (int param = P_SAMPLE_BITS; param <= P_TICK_TIME; param++)
        if (alsa_interval_empty(p, param))
            return _EINVAL;

    static const uint32_t maskCaps[HW_MASK_COUNT][8] = {
        { 1u << PCM_ACCESS_RW_INTERLEAVED, 0, 0, 0, 0, 0, 0, 0 },
        { 1u << PCM_FORMAT_S16_LE, 0, 0, 0, 0, 0, 0, 0 },
        { 1u << PCM_SUBFORMAT_STD, 0, 0, 0, 0, 0, 0, 0 },
    };
    for (int i = 0; i < HW_MASK_COUNT; i++) {
        if (!(rmask & (1u << i)))
            continue;
        uint8_t *m = alsa_hw_mask(p, i);
        for (int w = 0; w < 8; w++) {
            uint32_t old = alsa_rd32(m, (size_t) w * 4);
            uint32_t value = old & maskCaps[i][w];
            if (value != old) {
                alsa_wr32(m, (size_t) w * 4, value);
                cmask |= 1u << i;
            }
        }
        if (alsa_mask_empty(m))
            return _EINVAL;
    }

    // Only the parameters this device actually has an opinion about are
    // constrained. The byte and time forms are derived from these by the
    // caller (aplay fixes buffer/period time and lets the plug plugin derive
    // the sizes it asks us for), and constraining them here as well produced
    // rectangles that did not exist: the first value chooser
    // (snd_pcm_hw_params_choose) picks period_time before the size/time rules
    // have run, so a hard lower bound on a derived parameter contradicted the
    // period size chosen a moment earlier.
    struct {
        int param;
        uint32_t lo, hi;
        bool integer;
    } caps[] = {
        { P_SAMPLE_BITS, 16, 16, true },
        { P_FRAME_BITS, 16, 32, true },
        { P_CHANNELS, 1, 2, true },
        { P_RATE, 8000, 48000, true },
        { P_PERIOD_SIZE, 256, 16384, true },
        { P_PERIODS, 1, 65536, true },
        // AudioOutput pulls 4096-byte buffers. A ring smaller than one of
        // those can only hand back one buffer's worth per AudioQueue callback,
        // so playback would run below real time; 2048 frames is >= 4096 bytes
        // at mono S16 and larger at stereo.
        { P_BUFFER_SIZE, 2048, 32768, true },
    };
    for (size_t i = 0; i < sizeof(caps) / sizeof(caps[0]); i++) {
        if (!(rmask & (1u << caps[i].param)))
            continue;
        bool thisChanged = false;
        int err = alsa_interval_intersect(p, caps[i].param, caps[i].lo, caps[i].hi,
                                          caps[i].integer, &thisChanged);
        if (err < 0)
            return err;
        if (thisChanged)
            cmask |= 1u << caps[i].param;
    }

    alsa_derive(p, &cmask);

    uint32_t sampleBits = alsa_interval_min(p, P_SAMPLE_BITS);
    uint32_t rate = alsa_interval_min(p, P_RATE);
    alsa_wr32(p, HW_INFO, 0x00000100u /* SNDRV_PCM_INFO_INTERLEAVED */ |
                            0x00080000u /* SNDRV_PCM_INFO_PAUSE */);
    alsa_wr32(p, HW_MSBITS, sampleBits);
    if (alsa_interval_min(p, P_RATE) == alsa_interval_max(p, P_RATE)) {
        alsa_wr32(p, HW_RATE_NUM, rate);
        alsa_wr32(p, HW_RATE_DEN, 1);
    } else {
        alsa_wr32(p, HW_RATE_NUM, 0);
        alsa_wr32(p, HW_RATE_DEN, 0);
    }
    if (alsa_uframes_size() == 8)
        alsa_wr64(p, HW_FIFO_SIZE, 0);
    else
        alsa_wr32(p, HW_FIFO_SIZE, 0);

    alsa_wr32(p, HW_RMASK, 0);
    alsa_wr32(p, HW_CMASK, cmask);
    return 0;
}

- (int)applyParams:(uint8_t *)p {
    int access = alsa_mask_first(alsa_hw_mask(p, 0));
    int format = alsa_mask_first(alsa_hw_mask(p, 1));
    int subformat = alsa_mask_first(alsa_hw_mask(p, 2));
    uint32_t channels = alsa_interval_min(p, P_CHANNELS);
    uint32_t channelsMax = alsa_interval_max(p, P_CHANNELS);
    uint32_t rate = alsa_interval_min(p, P_RATE);
    uint32_t rateMax = alsa_interval_max(p, P_RATE);
    uint32_t periodSize = alsa_interval_min(p, P_PERIOD_SIZE);
    uint32_t periodSizeMax = alsa_interval_max(p, P_PERIOD_SIZE);
    uint32_t bufferSize = alsa_interval_min(p, P_BUFFER_SIZE);
    uint32_t bufferSizeMax = alsa_interval_max(p, P_BUFFER_SIZE);

    if (access != PCM_ACCESS_RW_INTERLEAVED || format != PCM_FORMAT_S16_LE ||
        subformat != PCM_SUBFORMAT_STD)
        return _EINVAL;
    if (!alsa_mask_single(alsa_hw_mask(p, 0)) ||
        !alsa_mask_single(alsa_hw_mask(p, 1)) ||
        !alsa_mask_single(alsa_hw_mask(p, 2)))
        return _EINVAL;
    if (channels != channelsMax || rate != rateMax ||
        periodSize != periodSizeMax || bufferSize != bufferSizeMax)
        return _EINVAL;
    if (channels < 1 || channels > 2)
        return _EINVAL;
    if (rate < 8000 || rate > 48000)
        return _EINVAL;
    if (periodSize < 1 || periodSize > 16384 || bufferSize < periodSize ||
        bufferSize < 2048 || bufferSize > 32768)
        return _EINVAL;

    size_t frameBytes = (size_t) channels * 2;
    size_t capacity = (size_t) bufferSize * frameBytes;
    if (capacity > 1024 * 1024)
        return _EINVAL;

    uint8_t *ring = calloc(1, capacity);
    if (ring == NULL)
        return _ENOMEM;

    if (self.isCapture) {
        // Parameters have to be installed before the first acquire, so this
        // must happen outside our lock (acquire can block on permission).
        [self releaseCaptureIfAny];
        int err = [self acquireCaptureWithRate:(int) rate channels:(int) channels];
        if (err < 0) {
            free(ring);
            return err;
        }
    } else {
        [self stopPlayback];
    }

    uint64_t boundary = bufferSize;
    uint64_t limit = alsa_abi64() ? (uint64_t) INT64_MAX : 0x7fffffffu;
    while (boundary <= (limit - bufferSize) / 2)
        boundary *= 2;

    lock(&_lock, 0);
    if (_closing) {
        unlock(&_lock);
        free(ring);
        [self releaseCaptureIfAny];
        [self stopPlayback];
        return _EIO;
    }
    free(_ring);
    _ring = ring;
    _ringCapacityBytes = capacity;
    _ringReadOffset = 0;
    _ringWriteOffset = 0;
    _ringUsedBytes = 0;
    _applPtr = 0;
    _hwPtr = 0;
    _boundary = boundary;
    _sampleRate = (int) rate;
    _channels = (int) channels;
    _frameBytes = frameBytes;
    _periodSize = periodSize;
    _bufferSize = bufferSize;
    _periodBytes = periodSize * (unsigned) frameBytes;
    _bufferBytes = bufferSize * (unsigned) frameBytes;
    _availMin = periodSize;
    _startThreshold = 1;
    _stopThreshold = bufferSize;
    _silenceThreshold = 0;
    _silenceSize = 0;
    _streamState = PCM_STATE_SETUP;
    unlock(&_lock);
    return 0;
}

- (int)applySWParams:(uint8_t *)p {
    // snd_pcm_sw_params is three u32s, then a padding u32 on LP64, then
    // seven uframes_t fields (avail_min .. boundary).
    size_t u = alsa_uframes_size();
    size_t base = (u == 8) ? 16 : 12;
    uint64_t avail = alsa_rd_uframes(p, base);
    uint64_t startThreshold = alsa_rd_uframes(p, base + 2 * u);
    uint64_t stopThreshold = alsa_rd_uframes(p, base + 3 * u);
    uint64_t silenceThreshold = alsa_rd_uframes(p, base + 4 * u);
    uint64_t silenceSize = alsa_rd_uframes(p, base + 5 * u);
    uint64_t boundary = alsa_rd_uframes(p, base + 6 * u);

    lock(&_lock, 0);
    if (_streamState == PCM_STATE_OPEN) {
        unlock(&_lock);
        return _EBADFD;
    }
    if (avail == 0) {
        unlock(&_lock);
        return _EINVAL;
    }
    if (silenceSize >= _boundary) {
        if (silenceThreshold != 0) {
            unlock(&_lock);
            return _EINVAL;
        }
    } else if (silenceSize > silenceThreshold || silenceThreshold > _bufferSize) {
        unlock(&_lock);
        return _EINVAL;
    }
    _availMin = avail;
    _startThreshold = startThreshold;
    _stopThreshold = stopThreshold;
    _silenceThreshold = silenceThreshold;
    _silenceSize = silenceSize;
    _tstampMode = alsa_rd32(p, 0);
    _tstampType = alsa_rd32(p, (u == 8) ? 76 : 44);
    alsa_wr_uframes(p, base + 6 * u, _boundary);
    unlock(&_lock);
    (void) boundary;
    if (self.guestFD != NULL)
        poll_wakeup(self.guestFD, POLL_WRITE | POLL_READ);
    return 0;
}

- (void)hwFree {
    [self stopPlayback];
    [self releaseCaptureIfAny];
    lock(&_lock, 0);
    uint8_t *oldRing = _ring;
    _ring = NULL;
    _ringCapacityBytes = 0;
    _ringUsedBytes = 0;
    _ringReadOffset = 0;
    _ringWriteOffset = 0;
    _applPtr = 0;
    _hwPtr = 0;
    _streamState = PCM_STATE_OPEN;
    unlock(&_lock);
    free(oldRing);
}

#pragma mark Pointers and status

- (void)resetPointersLocked {
    _ringReadOffset = 0;
    _ringWriteOffset = 0;
    _ringUsedBytes = 0;
    _applPtr = 0;
    _hwPtr = 0;
}

// Takes a strong reference to the shared capture object under our lock, so a
// concurrent close can release its own reference without leaving us with a
// dangling pointer. The AudioCapture calls themselves are made with no lock of
// ours held: AudioCapture has its own lock, and the listener below takes ours
// only after AudioCapture has returned.
- (AudioCapture *)captureReference {
    lock(&_lock, 0);
    AudioCapture *capture = self.capture;
    unlock(&_lock);
    return capture;
}

// The ALSA pointer arithmetic assumes `hw_ptr - appl_ptr <= buffer_size`, but
// AudioCapture's ring is larger than one ALSA buffer, so cap what we report.
// The application consumes what is left on the next read, and the pointers
// stay consistent with the reported availability.
- (uint64_t)captureAvailFrames {
    lock(&_lock, 0);
    size_t fb = _frameBytes;
    unsigned bufferSize = _bufferSize;
    AudioCapture *capture = self.capture;
    unlock(&_lock);
    if (fb == 0 || capture == nil)
        return 0;
    uint64_t frames = [capture bytesAvailable] / fb;
    if (bufferSize != 0 && frames > bufferSize)
        frames = bufferSize;
    return frames;
}

- (int64_t)delayFrames {
    if (self.isCapture) {
        uint64_t avail = [self captureAvailFrames];
        return (int64_t) avail;
    }
    lock(&_lock, 0);
    int64_t delay = (int64_t) (_applPtr - _hwPtr);
    unlock(&_lock);
    return delay;
}

// alsa-lib treats a playback ring that has become completely empty while
// RUNNING as an underrun: snd_pcm_hw_avail_update() computes
// `hw_ptr + buffer_size - appl_ptr` from the mmap status/control pointers and
// returns -EPIPE once that reaches stop_threshold (the buffer size by
// default). Here the "hardware" is a pull-based AudioQueue that renders
// silence when the ring is empty, so an empty ring is not a failure, and
// reporting one makes aplay print "underrun!!!" and re-prepare on the write
// that follows a momentary drain. Report the write pointer one frame behind
// the application pointer in those states, which leaves exactly one frame
// nominally queued and keeps the client's availability below its stop
// threshold.
- (uint64_t)reportedHwPtrLocked {
    if (_streamState == PCM_STATE_RUNNING || _streamState == PCM_STATE_DRAINING ||
        _streamState == PCM_STATE_PAUSED) {
        if (_applPtr > _hwPtr)
            return _hwPtr;
        if (_applPtr > 0)
            return _applPtr - 1;
    }
    return _hwPtr;
}

// 32-bit time_t timespec: 4-byte seconds, 4-byte nanoseconds.
static void alsa_wr_timespec32(uint8_t *p, size_t off, struct timespec now) {
    alsa_wr32(p, off, (uint32_t) now.tv_sec);
    alsa_wr32(p, off + 4, (uint32_t) now.tv_nsec);
}

// The mmap status carried inside SYNC_PTR. `state` and `hw_ptr` are at the
// same offsets (0 and 8) in both layouts, and the rest is written with the
// guest's own timespec/shape. A guest whose SYNC_PTR size is not one of the
// two accepted ones never reaches this function (ioctl: refuses it).
static void alsa_wr_mmap_status(uint8_t *p, alsa_layout_t layout, int state,
                                uint64_t hw, struct timespec now) {
    if (layout == ALSA_LAYOUT_LP64) {
        alsa_wr32(p, 0, (uint32_t) state);
        alsa_wr32(p, 4, 0);
        alsa_wr64(p, 8, hw);
        alsa_wr64(p, 16, (uint64_t) now.tv_sec);
        alsa_wr64(p, 24, (uint64_t) now.tv_nsec);
        alsa_wr32(p, 32, (uint32_t) state);
        alsa_wr32(p, 36, 0);
        alsa_wr64(p, 40, (uint64_t) now.tv_sec);
        alsa_wr64(p, 48, (uint64_t) now.tv_nsec);
    } else {
        alsa_wr32(p, 0, (uint32_t) state);
        alsa_wr32(p, 4, 0);
        alsa_wr32(p, 8, (uint32_t) hw);
        alsa_wr32(p, 12, (uint32_t) now.tv_sec);
        alsa_wr32(p, 16, (uint32_t) now.tv_nsec);
        alsa_wr32(p, 20, (uint32_t) state);
        alsa_wr32(p, 24, (uint32_t) now.tv_sec);
        alsa_wr32(p, 28, (uint32_t) now.tv_nsec);
    }
}

- (void)fillStatus:(uint8_t *)p size:(size_t)size {
    alsa_layout_t layout = alsa_layout();
    memset(p, 0, size);
    int state;
    uint64_t appl, hw, avail;
    int64_t delay;

    uint64_t captureAvail = self.isCapture ? [self captureAvailFrames] : 0;
    lock(&_lock, 0);
    state = _streamState;
    if (self.isCapture) {
        avail = captureAvail;
        appl = _applPtr;
        hw = _applPtr + avail;
        delay = (int64_t) avail;
    } else {
        appl = _applPtr;
        hw = [self reportedHwPtrLocked];
        uint64_t queued = appl - hw;
        delay = (int64_t) queued;
        avail = _bufferSize > queued ? _bufferSize - queued : 0;
    }
    uint64_t boundary = _boundary ? _boundary : 0x40000000;
    unlock(&_lock);

    struct timespec now = timespec_now(CLOCK_MONOTONIC);
    appl %= boundary;
    hw %= boundary;

    if (layout == ALSA_LAYOUT_LP64) {
        alsa_wr32(p, 0, (uint32_t) state);
        alsa_wr32(p, 4, 0);
        alsa_wr64(p, 8, (uint64_t) now.tv_sec);
        alsa_wr64(p, 16, (uint64_t) now.tv_nsec);
        alsa_wr64(p, 24, (uint64_t) now.tv_sec);
        alsa_wr64(p, 32, (uint64_t) now.tv_nsec);
        alsa_wr64(p, 40, appl);
        alsa_wr64(p, 48, hw);
        alsa_wr64(p, 56, (uint64_t) delay);
        alsa_wr64(p, 64, avail);
        alsa_wr64(p, 72, avail);
        alsa_wr64(p, 80, 0);                    // overrange
        alsa_wr32(p, 88, (uint32_t) state);     // suspended_state
        alsa_wr32(p, 92, 0);                    // audio_tstamp_data
        alsa_wr64(p, 96, (uint64_t) now.tv_sec);
        alsa_wr64(p, 104, (uint64_t) now.tv_nsec);
        alsa_wr64(p, 112, (uint64_t) now.tv_sec);
        alsa_wr64(p, 120, (uint64_t) now.tv_nsec);
        alsa_wr32(p, 128, 0);                   // audio_tstamp_accuracy
    } else {
        // 32-bit guest with 32-bit time_t: __time_pad is empty.
        alsa_wr32(p, 0, (uint32_t) state);
        alsa_wr_timespec32(p, 4, now);          // trigger_tstamp (8)
        alsa_wr_timespec32(p, 12, now);         // tstamp (8)
        alsa_wr32(p, 20, (uint32_t) appl);
        alsa_wr32(p, 24, (uint32_t) hw);
        alsa_wr32(p, 28, (uint32_t) delay);
        alsa_wr32(p, 32, (uint32_t) avail);
        alsa_wr32(p, 36, (uint32_t) avail);
        alsa_wr32(p, 40, 0);                    // overrange
        alsa_wr32(p, 44, (uint32_t) state);     // suspended_state
        alsa_wr32(p, 48, 0);                    // audio_tstamp_data
        alsa_wr_timespec32(p, 52, now);         // audio_tstamp (8)
        alsa_wr_timespec32(p, 60, now);         // driver_tstamp (8)
        alsa_wr32(p, 68, 0);                    // audio_tstamp_accuracy
    }
}

- (void)fillMmapStatus:(uint8_t *)p layout:(alsa_layout_t)layout {
    memset(p, 0, 64);
    int state;
    uint64_t hw;
    uint64_t captureAvail = self.isCapture ? [self captureAvailFrames] : 0;
    lock(&_lock, 0);
    state = _streamState;
    if (self.isCapture)
        hw = _applPtr + captureAvail;
    else
        hw = [self reportedHwPtrLocked];
    uint64_t boundary = _boundary ? _boundary : 0x40000000;
    unlock(&_lock);
    struct timespec now = timespec_now(CLOCK_MONOTONIC);
    hw %= boundary;
    alsa_wr_mmap_status(p, layout, state, hw, now);
}

- (int)syncPtr:(uint8_t *)p size:(size_t)size {
    alsa_layout_t layout = alsa_layout();
    bool a64 = layout == ALSA_LAYOUT_LP64;
    size_t u = a64 ? 8 : 4;
    // snd_pcm_sync_ptr has no leading pad on ILP32/time32 (s at 4), but the
    // packed 64-bit variant does (pad1, s at 8). c follows the 64-byte union.
    size_t sOff = (layout == ALSA_LAYOUT_ILP32) ? 4 : 8;
    size_t cOff = sOff + 64;
    // On little-endian the 64-bit control layout's __pad_before_uframe is
    // empty, so appl_ptr and avail_min sit next to each other as 4-byte
    // fields; only the status layout pads hw_ptr to 8.
    uint32_t flags = alsa_rd32(p, 0);

    uint64_t userAppl = alsa_rd_uframes(p, cOff);
    uint64_t userAvailMin = alsa_rd_uframes(p, cOff + u);
    uint64_t captureAvail = self.isCapture ? [self captureAvailFrames] : 0;

    lock(&_lock, 0);
    if (!(flags & 0x2u)) { // SNDRV_PCM_SYNC_PTR_APPL clear: apply
        if (!self.isCapture) {
            uint64_t queued = _applPtr - _hwPtr;
            uint64_t boundary = _boundary ? _boundary : 0x40000000;
            uint64_t cur = _applPtr % boundary;
            int64_t delta = (int64_t) (userAppl - cur);
            // Both values are modulo a power-of-two boundary, so the plain
            // difference is ambiguous across the wrap; take the short way.
            int64_t half = (int64_t) (boundary / 2);
            if (delta > half)
                delta -= (int64_t) boundary;
            else if (delta < -half)
                delta += (int64_t) boundary;
            uint64_t newAppl = _applPtr + (uint64_t) delta;
            if (newAppl < _hwPtr)
                newAppl = _hwPtr;
            if (newAppl > _hwPtr + _bufferSize)
                newAppl = _hwPtr + _bufferSize;
            _applPtr = newAppl;
            (void) queued;
        }
    }
    if (!(flags & 0x4u) && userAvailMin != 0) { // AVAIL_MIN clear: apply
        _availMin = userAvailMin;
    }
    uint64_t appl = _applPtr;
    uint64_t hw = self.isCapture ? _applPtr + captureAvail : _hwPtr;
    uint64_t boundary = _boundary ? _boundary : 0x40000000;
    uint64_t availMin = _availMin;
    unlock(&_lock);

    alsa_wr_uframes(p, cOff, appl % boundary);
    alsa_wr_uframes(p, cOff + u, availMin);
    (void) hw;
    [self fillMmapStatus:p + sOff layout:layout];
    return 0;
}

#pragma mark Transfers

- (ssize_t)writeFrames:(const uint8_t *)src frames:(unsigned)frames nonBlocking:(BOOL)nonBlocking {
    unsigned total = 0;
    size_t fb = _frameBytes;
    if (fb == 0)
        return _EINVAL;
    if (_ring == NULL)
        return _EBADFD;

    while (total < frames) {
        BOOL startAfterUnlock = NO;
        lock(&_lock, 0);
        while (_ringUsedBytes >= _ringCapacityBytes && !_closing) {
            if (nonBlocking) {
                unlock(&_lock);
                return total > 0 ? (ssize_t) total : _EAGAIN;
            }
            int err = wait_for(&_spaceAvailable, &_lock, NULL);
            if (err < 0) {
                unlock(&_lock);
                return total > 0 ? (ssize_t) total : err;
            }
        }
        if (_closing) {
            unlock(&_lock);
            return total > 0 ? (ssize_t) total : _EPIPE;
        }
        size_t spaceFrames = (_ringCapacityBytes - _ringUsedBytes) / fb;
        unsigned chunk = frames - total;
        if (chunk > spaceFrames)
            chunk = (unsigned) spaceFrames;
        if (chunk == 0) {
            unlock(&_lock);
            continue;
        }
        size_t bytes = (size_t) chunk * fb;
        size_t srcOff = (size_t) total * fb;
        size_t first = MIN(bytes, _ringCapacityBytes - _ringWriteOffset);
        memcpy(_ring + _ringWriteOffset, src + srcOff, first);
        _ringWriteOffset = (_ringWriteOffset + first) % _ringCapacityBytes;
        if (bytes > first) {
            size_t rest = bytes - first;
            memcpy(_ring + _ringWriteOffset, src + srcOff + first, rest);
            _ringWriteOffset = (_ringWriteOffset + rest) % _ringCapacityBytes;
        }
        _ringUsedBytes += bytes;
        _applPtr += chunk;
        if (_streamState == PCM_STATE_PREPARED) {
            uint64_t queued = _applPtr - _hwPtr;
            uint64_t threshold = _startThreshold ? _startThreshold : 1;
            if (threshold > _bufferSize)
                threshold = _bufferSize;
            if (queued >= threshold)
                startAfterUnlock = YES;
        }
        unlock(&_lock);
        total += chunk;
        if (startAfterUnlock) {
            if (![self startPlayback])
                return total > 0 ? (ssize_t) total : _EIO;
            lock(&_lock, 0);
            if (_streamState == PCM_STATE_PREPARED)
                _streamState = PCM_STATE_RUNNING;
            unlock(&_lock);
        }
    }
    return total;
}

- (ssize_t)readFrames:(void *)dst frames:(unsigned)frames nonBlocking:(BOOL)nonBlocking {
    size_t fb;
    lock(&_lock, 0);
    fb = _frameBytes;
    unlock(&_lock);
    if (fb == 0)
        return _EINVAL;
    AudioCapture *capture = [self captureReference];
    if (capture == nil)
        return _EBADF;
    lock(&_lock, 0);
    unsigned bufferSize = _bufferSize;
    unlock(&_lock);
    if (bufferSize != 0 && frames > bufferSize)
        frames = bufferSize;
    size_t want = (size_t) frames * fb;
    ssize_t got = [capture readIntoBuffer:dst size:want nonBlocking:nonBlocking];
    if (got < 0)
        return got;
    size_t gotFrames = (size_t) got / fb;
    lock(&_lock, 0);
    _applPtr += gotFrames;
    unlock(&_lock);
    return (ssize_t) gotFrames;
}

- (int)transferWrite:(uint8_t *)p {
    bool a64 = alsa_abi64();
    guest_addr_t guestBuf = a64 ? alsa_rd64(p, 8) : alsa_rd32(p, 4);
    uint64_t frames = alsa_rd_uframes(p, a64 ? 16 : 8);
    if (frames == 0)
        return 0;
    if (frames > 1024 * 1024)
        return _EINVAL;
    size_t bytes = (size_t) frames * _frameBytes;
    if (bytes == 0)
        return _EINVAL;
    uint8_t *temp = malloc(bytes);
    if (temp == NULL)
        return _ENOMEM;
    if (user_read(guestBuf, temp, bytes)) {
        free(temp);
        return _EFAULT;
    }
    ssize_t written = [self writeFrames:temp
                                 frames:(unsigned) frames
                            nonBlocking:(self.guestFD->flags & O_NONBLOCK_) != 0];
    free(temp);
    if (written < 0)
        return (int) written;
    alsa_wr_uframes(p, 0, (uint64_t) written);
    return 0;
}

- (int)transferRead:(uint8_t *)p {
    bool a64 = alsa_abi64();
    guest_addr_t guestBuf = a64 ? alsa_rd64(p, 8) : alsa_rd32(p, 4);
    uint64_t frames = alsa_rd_uframes(p, a64 ? 16 : 8);
    if (frames == 0)
        return 0;
    if (frames > 1024 * 1024)
        return _EINVAL;
    size_t bytes = (size_t) frames * _frameBytes;
    if (bytes == 0)
        return _EINVAL;
    uint8_t *temp = malloc(bytes);
    if (temp == NULL)
        return _ENOMEM;
    ssize_t got = [self readFrames:temp
                            frames:(unsigned) frames
                       nonBlocking:(self.guestFD->flags & O_NONBLOCK_) != 0];
    if (got < 0) {
        free(temp);
        return (int) got;
    }
    size_t gotBytes = (size_t) got * _frameBytes;
    if (gotBytes != 0 && user_write(guestBuf, temp, gotBytes)) {
        free(temp);
        return _EFAULT;
    }
    free(temp);
    alsa_wr_uframes(p, 0, (uint64_t) got);
    return 0;
}

- (ssize_t)writeBytes:(const void *)buf size:(size_t)size nonBlocking:(BOOL)nonBlocking {
    if (self.isCapture)
        return _EBADF;
    size_t fb = _frameBytes;
    if (fb == 0)
        return _EINVAL;
    unsigned frames = (unsigned) (size / fb);
    if (frames == 0)
        return 0;
    ssize_t written = [self writeFrames:buf frames:frames nonBlocking:nonBlocking];
    if (written < 0)
        return written;
    return written * (ssize_t) fb;
}

- (ssize_t)readBytes:(void *)buf size:(size_t)size nonBlocking:(BOOL)nonBlocking {
    if (!self.isCapture)
        return _EBADF;
    size_t fb = _frameBytes;
    if (fb == 0)
        return _EINVAL;
    unsigned frames = (unsigned) (size / fb);
    if (frames == 0)
        return 0;
    ssize_t got = [self readFrames:buf frames:frames nonBlocking:nonBlocking];
    if (got < 0)
        return got;
    return got * (ssize_t) fb;
}

#pragma mark Stream state

- (void)prepareStream {
    [self stopPlayback];
    AudioCapture *capture = [self captureReference];
    if (capture != nil) {
        // Discard pre-prepare bytes so a capture starts at the current
        // position, as Linux's prepare does.
        uint8_t scratch[4096];
        while ([capture readIntoBuffer:scratch size:sizeof(scratch) nonBlocking:YES] > 0)
            ;
    }
    lock(&_lock, 0);
    [self resetPointersLocked];
    _streamState = PCM_STATE_PREPARED;
    unlock(&_lock);
}

- (void)resetStream {
    [self stopPlayback];
    lock(&_lock, 0);
    [self resetPointersLocked];
    _streamState = PCM_STATE_SETUP;
    unlock(&_lock);
}

- (int)startStream {
    if (self.isCapture) {
        if (self.capture == nil)
            return _EBADFD;
        lock(&_lock, 0);
        _streamState = PCM_STATE_RUNNING;
        unlock(&_lock);
        return 0;
    }
    if (_ring == NULL)
        return _EBADFD;
    lock(&_lock, 0);
    bool alreadyRunning = _streamState == PCM_STATE_RUNNING;
    uint64_t queued = _applPtr - _hwPtr;
    unlock(&_lock);
    // Already running because writeFrames auto-started when the threshold was
    // reached; the client's own START is then a no-op.
    if (alreadyRunning)
        return 0;
    // Linux refuses to start a playback stream with nothing queued (-EPIPE),
    // and alsa-lib relies on that answer.
    if (queued == 0)
        return _EPIPE;
    if (![self startPlayback])
        return _EIO;
    lock(&_lock, 0);
    _streamState = PCM_STATE_RUNNING;
    unlock(&_lock);
    return 0;
}

- (void)dropStream {
    [self stopPlayback];
    lock(&_lock, 0);
    [self resetPointersLocked];
    _streamState = PCM_STATE_SETUP;
    unlock(&_lock);
}

- (int)drainStream {
    if (self.isCapture)
        return 0;
    // A stream shorter than one buffer never reached start_threshold, so its
    // data is still in the ring and no AudioQueue is consuming it. Start now,
    // or drain would discard audio that aplay/paplay already handed us.
    lock(&_lock, 0);
    BOOL needStart = _output == nil && _ringUsedBytes != 0;
    unlock(&_lock);
    if (needStart && ![self startPlayback])
        return _EIO;

    lock(&_lock, 0);
    if (_output != nil) {
        _streamState = PCM_STATE_DRAINING;
        while (_ringUsedBytes != 0 && !_closing) {
            int err = wait_for(&_drained, &_lock, NULL);
            if (err < 0) {
                unlock(&_lock);
                return err;
            }
        }
    }
    [self resetPointersLocked];
    _streamState = PCM_STATE_SETUP;
    BOOL wasRunning = _output != nil;
    unsigned frameBytes = _frameBytes ? (unsigned) _frameBytes : 1;
    unsigned rate = _sampleRate ? (unsigned) _sampleRate : 48000;
    unlock(&_lock);

    // The ring empties as the AudioQueue pulls from it, but the queue still
    // holds up to AudioOutput's three 4096-byte buffers. Without this the last
    // ~70 ms of a stream would be cut off by the stop below, which is audible
    // at the end of every aplay run.
    if (wasRunning) {
        unsigned long long us = (3ULL * 4096 * 1000000ULL) / ((unsigned long long) frameBytes * rate);
        if (us > 0)
            usleep((useconds_t) us);
    }
    [self stopPlayback];
    return 0;
}

- (int)pauseStream:(int)pause {
    if (pause) {
        [self stopPlayback];
        lock(&_lock, 0);
        _streamState = PCM_STATE_PAUSED;
        unlock(&_lock);
    } else {
        if (!self.isCapture && ![self startPlayback])
            return _EIO;
        lock(&_lock, 0);
        _streamState = PCM_STATE_RUNNING;
        unlock(&_lock);
    }
    return 0;
}

- (int)rewindStream:(uint64_t)frames {
    if (self.isCapture)
        return 0;
    lock(&_lock, 0);
    uint64_t queued = _applPtr - _hwPtr;
    if (frames > queued)
        frames = queued;
    _applPtr -= frames;
    unlock(&_lock);
    return (int) frames;
}

- (int)forwardStream:(uint64_t)frames {
    uint64_t captureAvail = self.isCapture ? [self captureAvailFrames] : 0;
    lock(&_lock, 0);
    if (self.isCapture) {
        if (frames > captureAvail)
            frames = captureAvail;
        _applPtr += frames;
    } else {
        uint64_t queued = _applPtr - _hwPtr;
        uint64_t space = _bufferSize > queued ? _bufferSize - queued : 0;
        if (frames > space)
            frames = space;
        _applPtr += frames;
    }
    unlock(&_lock);
    return (int) frames;
}

- (void)closeStream {
    lock(&_lock, 0);
    _closing = YES;
    unlock(&_lock);
    [self stopPlayback];
    [self releaseCaptureIfAny];
    notify(&_spaceAvailable);
    notify(&_dataAvailable);
    notify(&_drained);
    notify(&_stateChanged);
    if (self.guestFD != NULL)
        poll_wakeup(self.guestFD, POLL_WRITE | POLL_READ | POLL_ERR | POLL_HUP);
}

#pragma mark Info and poll

- (void)fillPCMInfo:(uint8_t *)p {
    memset(p, 0, 288);
    alsa_wr32(p, 0, 0); // device
    alsa_wr32(p, 4, 0); // subdevice
    alsa_wr32(p, 8, self.isCapture ? 1 : 0); // stream
    alsa_wr32(p, 12, 0); // card
    alsa_put_string(p, 16, 64, "AOK");
    alsa_put_string(p, 80, 80, self.isCapture ? "AOK Audio Capture" : "AOK Audio Playback");
    alsa_put_string(p, 160, 32, "AOK PCM");
    alsa_wr32(p, 192, 0); // dev_class GENERIC
    alsa_wr32(p, 196, 0); // dev_subclass GENERIC_MIX
    alsa_wr32(p, 200, 1); // subdevices_count
    alsa_wr32(p, 204, 1); // subdevices_avail
}

- (int)pollMask {
    if (_closing)
        return POLL_ERR;

    if (self.isCapture) {
        AudioCapture *capture = [self captureReference];
        if (capture == nil)
            return POLL_ERR;
        lock(&_lock, 0);
        size_t fb = _frameBytes ? _frameBytes : 1;
        unsigned bufferSize = _bufferSize;
        uint64_t min = _availMin ? _availMin : 1;
        unlock(&_lock);
        uint64_t bytes = [capture bytesAvailable];
        uint64_t avail = bytes / fb;
        if (bufferSize != 0 && avail > bufferSize)
            avail = bufferSize;
        return avail >= min ? POLL_READ : 0;
    }

    lock(&_lock, 0);
    size_t fb = _frameBytes ? _frameBytes : 1;
    uint64_t freeFrames = (_ringCapacityBytes - _ringUsedBytes) / fb;
    uint64_t min = _availMin ? _availMin : 1;
    int mask = freeFrames >= min ? POLL_WRITE : 0;
    unlock(&_lock);
    return mask;
}

- (size_t)audioOutput:(AudioOutput *)output renderIntoBuffer:(void *)buffer capacity:(size_t)capacity {
    (void) output;
    size_t fb = _frameBytes;
    if (fb == 0)
        return 0;

    BOOL wake = NO;
    BOOL drained = NO;
    lock(&_lock, 0);
    if (_ring == NULL) {
        unlock(&_lock);
        return 0;
    }
    size_t available = MIN(capacity, _ringUsedBytes);
    available -= available % fb;
    size_t first = MIN(available, _ringCapacityBytes - _ringReadOffset);
    memcpy(buffer, _ring + _ringReadOffset, first);
    _ringReadOffset = (_ringReadOffset + first) % _ringCapacityBytes;
    if (available > first) {
        size_t rest = available - first;
        memcpy((uint8_t *) buffer + first, _ring + _ringReadOffset, rest);
        _ringReadOffset = (_ringReadOffset + rest) % _ringCapacityBytes;
    }
    _ringUsedBytes -= available;
    _hwPtr += available / fb;
    wake = available != 0;
    drained = _ringUsedBytes == 0;
    unlock(&_lock);

    if (wake) {
        notify(&_spaceAvailable);
        if (self.guestFD != NULL)
            poll_wakeup(self.guestFD, POLL_WRITE);
    }
    if (drained)
        notify(&_drained);
    return available;
}

- (void)audioCaptureDidProduceBytes:(AudioCapture *)capture {
    (void) capture;
    if (self.guestFD != NULL)
        poll_wakeup(self.guestFD, POLL_READ);
}

#pragma mark Ioctl

- (int)ioctl:(int)cmd arg:(void *)arg size:(size_t)size {
    uint8_t *p = arg;
    // Every command that carries a structure must carry at least the fields
    // this handler writes. A malformed (or wrong-ABI) command is refused
    // rather than read past the copy fd_ioctl made for it.
    bool a64 = alsa_abi64();
    size_t u = a64 ? 8 : 4;
    // Every structure the handlers below touch must arrive with exactly the
    // size its guest ABI gives it. The 32-bit guest has two possible STATUS and
    // SYNC_PTR sizes (32- or 64-bit time_t); both are accepted and the layout
    // is chosen by size.
    switch (ALSA_NR(cmd)) {
        case 0x00: // PVERSION
        case 0x02: // TSTAMP
        case 0x03: // TTSTAMP
        case 0x04: // USER_PVERSION
            if (size != 4)
                return _EINVAL;
            break;
        case 0x01: // INFO
            if (size != 288)
                return _EINVAL;
            break;
        case 0x10: // HW_REFINE
        case 0x11: // HW_PARAMS
            if (size != (a64 ? 608u : 604u))
                return _EINVAL;
            break;
        case 0x13: // SW_PARAMS
            if (size != (a64 ? 136u : 104u))
                return _EINVAL;
            break;
        case 0x20: // STATUS
        case 0x24: // STATUS_EXT
            if (size != (a64 ? 152u : 108u))
                return _EINVAL;
            break;
        case 0x21: // DELAY
        case 0x46: // REWIND
        case 0x49: // FORWARD
            if (size != u)
                return _EINVAL;
            break;
        case 0x23: // SYNC_PTR
            if (size != (a64 ? 136u : 132u))
                return _EINVAL;
            break;
        case 0x50: // WRITEI_FRAMES
        case 0x51: // READI_FRAMES
            if (size != (a64 ? 24u : 12u))
                return _EINVAL;
            break;
        default:
            break;
    }
    switch (ALSA_NR(cmd)) {
        case 0x00: // SNDRV_PCM_IOCTL_PVERSION
            alsa_wr32(p, 0, SNDRV_PCM_VERSION_);
            return 0;
        case 0x01: // SNDRV_PCM_IOCTL_INFO
            [self fillPCMInfo:p];
            return 0;
        case 0x02: // TSTAMP
        case 0x03: // TTSTAMP
        case 0x04: // USER_PVERSION
            return 0;
        case 0x10: // HW_REFINE
            return [self refineParams:p];
        case 0x11: // HW_PARAMS
            return [self applyParams:p];
        case 0x12: // HW_FREE
            [self hwFree];
            return 0;
        case 0x13: // SW_PARAMS
            return [self applySWParams:p];
        case 0x20: // STATUS
        case 0x24: // STATUS_EXT
            [self fillStatus:p size:size];
            return 0;
        case 0x21: // DELAY
            if (alsa_uframes_size() == 8)
                alsa_wr64(p, 0, (uint64_t) [self delayFrames]);
            else
                alsa_wr32(p, 0, (uint32_t) [self delayFrames]);
            return 0;
        case 0x22: // HWSYNC
            return 0;
        case 0x23: // SYNC_PTR
            return [self syncPtr:p size:size];
        case 0x32: // CHANNEL_INFO
            return _ENOTTY;
        case 0x40: // PREPARE
            [self prepareStream];
            return 0;
        case 0x41: // RESET
            [self resetStream];
            return 0;
        case 0x42: // START
            return [self startStream];
        case 0x43: // DROP
            [self dropStream];
            return 0;
        case 0x44: // DRAIN
            return [self drainStream];
        case 0x45: // PAUSE (by value, see alsa_pcm_ioctl_size)
            return [self pauseStream:(int) (uintptr_t) p];
        case 0x46: { // REWIND
            uint64_t frames = alsa_rd_uframes(p, 0);
            int rewound = [self rewindStream:frames];
            alsa_wr_uframes(p, 0, (uint64_t) rewound);
            return 0;
        }
        case 0x47: // RESUME
            return 0;
        case 0x48: // XRUN
            return 0;
        case 0x49: { // FORWARD
            uint64_t frames = alsa_rd_uframes(p, 0);
            int forwarded = [self forwardStream:frames];
            alsa_wr_uframes(p, 0, (uint64_t) forwarded);
            return 0;
        }
        case 0x50: // WRITEI_FRAMES
            return [self transferWrite:p];
        case 0x51: // READI_FRAMES
            return [self transferRead:p];
        case 0x52: // WRITEN_FRAMES
        case 0x53: // READN_FRAMES
            return _ENOTTY;
        default:
            return _ENOTTY;
    }
}

@end

#pragma mark - Device entry points

static int alsa_pcm_open(int major, int minor, struct fd *fd) {
    (void) major;
    BOOL capture;
    if (minor == DEV_SND_PCM_PLAYBACK_MINOR)
        capture = NO;
    else if (minor == DEV_SND_PCM_CAPTURE_MINOR)
        capture = YES;
    else
        return _ENODEV;

    AudioPCMStream *stream = [AudioPCMStream new];
    if (stream == nil)
        return _ENOMEM;
    stream.isCapture = capture;
    stream.guestFD = fd;
    fd->data = (void *) CFBridgingRetain(stream);
    return 0;
}

static int alsa_pcm_close(struct fd *fd) {
    void *retained = fd->data;
    AudioPCMStream *stream = (__bridge AudioPCMStream *) retained;
    fd->data = NULL;
    [stream closeStream];
    // The fd is about to be freed; dealloc must not touch it.
    stream.guestFD = NULL;
    CFBridgingRelease(retained);
    return 0;
}

static ssize_t alsa_pcm_write(struct fd *fd, const void *buf, size_t bufsize) {
    AudioPCMStream *stream = (__bridge AudioPCMStream *) fd->data;
    return [stream writeBytes:buf size:bufsize nonBlocking:(fd->flags & O_NONBLOCK_) != 0];
}

static ssize_t alsa_pcm_read(struct fd *fd, void *buf, size_t bufsize) {
    AudioPCMStream *stream = (__bridge AudioPCMStream *) fd->data;
    return [stream readBytes:buf size:bufsize nonBlocking:(fd->flags & O_NONBLOCK_) != 0];
}

static int alsa_pcm_poll(struct fd *fd) {
    AudioPCMStream *stream = (__bridge AudioPCMStream *) fd->data;
    return [stream pollMask];
}

static ssize_t alsa_pcm_ioctl_size(int cmd) {
    if (ALSA_TYPE(cmd) != ALSA_TYPE_PCM)
        return -1;
    // PAUSE is the one PCM command whose argument is the value itself, not a
    // pointer: snd_pcm_hw_pause() calls ioctl(fd, PAUSE, enable) and the
    // kernel reads it back as (unsigned long)arg. Reporting size 0 keeps
    // fd_ioctl from user_read()ing the small integer as an address and hands
    // the value straight to ->ioctl.
    if (ALSA_NR(cmd) == 0x45)
        return 0;
    return ALSA_SIZE(cmd);
}

static int alsa_pcm_ioctl(struct fd *fd, int cmd, void *arg) {
    AudioPCMStream *stream = (__bridge AudioPCMStream *) fd->data;
    return [stream ioctl:cmd arg:arg size:ALSA_SIZE(cmd)];
}

const struct dev_ops alsa_pcm_playback_dev = {
    .open = alsa_pcm_open,
    .fd.write = alsa_pcm_write,
    .fd.poll = alsa_pcm_poll,
    .fd.ioctl_size = alsa_pcm_ioctl_size,
    .fd.ioctl = alsa_pcm_ioctl,
    .fd.close = alsa_pcm_close,
};

const struct dev_ops alsa_pcm_capture_dev = {
    .open = alsa_pcm_open,
    .fd.read = alsa_pcm_read,
    .fd.poll = alsa_pcm_poll,
    .fd.ioctl_size = alsa_pcm_ioctl_size,
    .fd.ioctl = alsa_pcm_ioctl,
    .fd.close = alsa_pcm_close,
};

// ---- controlC0 ----------------------------------------------------------

static int alsa_control_open(int major, int minor, struct fd *fd) {
    (void) major;
    (void) fd;
    if (minor != DEV_SND_CONTROL_MINOR)
        return _ENODEV;
    return 0;
}

static void alsa_fill_card_info(uint8_t *p) {
    memset(p, 0, 376);
    alsa_wr32(p, 0, 0); // card
    alsa_wr32(p, 4, 0); // pad
    alsa_put_string(p, 8, 16, "AOK");
    alsa_put_string(p, 24, 16, "AOK-Workstation");
    alsa_put_string(p, 40, 32, "AOK Audio");
    alsa_put_string(p, 72, 80, "AOK-Workstation virtual audio device");
    alsa_put_string(p, 168, 80, "AOK");
    alsa_put_string(p, 248, 128, "AOK");
}

static ssize_t alsa_control_ioctl_size(int cmd) {
    if (ALSA_TYPE(cmd) != ALSA_TYPE_CTL)
        return -1;
    return ALSA_SIZE(cmd);
}

static int alsa_control_ioctl(struct fd *fd, int cmd, void *arg) {
    (void) fd;
    uint8_t *p = arg;
    size_t size = ALSA_SIZE(cmd);
    switch (ALSA_NR(cmd)) {
        case 0x00: // PVERSION
            if (size < 4) return _EINVAL;
            alsa_wr32(p, 0, SNDRV_CTL_VERSION_);
            return 0;
        case 0x01: // CARD_INFO
            if (size < 376) return _EINVAL;
            alsa_fill_card_info(p);
            return 0;
        case 0x10: // ELEM_LIST
            if (size < 16) return _EINVAL;
            alsa_wr32(p, 8, 0);  // used
            alsa_wr32(p, 12, 0); // count
            return 0;
        case 0x30: { // SNDRV_CTL_IOCTL_PCM_NEXT_DEVICE
            if (size < 4) return _EINVAL;
            int32_t device = (int32_t) alsa_rd32(p, 0);
            alsa_wr32(p, 0, device < 0 ? 0 : (uint32_t) -1);
            return 0;
        }
        case 0x31: { // SNDRV_CTL_IOCTL_PCM_INFO
            if (size < 288) return _EINVAL;
            uint32_t device = alsa_rd32(p, 0);
            uint32_t stream = alsa_rd32(p, 8);
            if (device != 0)
                return _ENODEV;
            if (stream > 1)
                return _EINVAL;
            memset(p, 0, 288);
            alsa_wr32(p, 0, 0);
            alsa_wr32(p, 4, 0);
            alsa_wr32(p, 8, stream);
            alsa_wr32(p, 12, 0);
            alsa_put_string(p, 16, 64, "AOK");
            alsa_put_string(p, 80, 80, stream == 1 ? "AOK Audio Capture" : "AOK Audio Playback");
            alsa_put_string(p, 160, 32, "AOK PCM");
            alsa_wr32(p, 192, 0);
            alsa_wr32(p, 196, 0);
            alsa_wr32(p, 200, 1);
            alsa_wr32(p, 204, 1);
            return 0;
        }
        case 0x32: // SNDRV_CTL_IOCTL_PCM_PREFER_SUBDEVICE
            if (size < 4) return _EINVAL;
            return 0;
        case 0x16: // SNDRV_CTL_IOCTL_SUBSCRIBE_EVENTS
            if (size < 4) return _EINVAL;
            return 0;
        case 0xd0: // SNDRV_CTL_IOCTL_POWER
            if (size < 4) return _EINVAL;
            return 0;
        case 0xd1: // SNDRV_CTL_IOCTL_POWER_STATE
            if (size < 4) return _EINVAL;
            alsa_wr32(p, 0, 0); // SNDRV_CTL_POWER_D0
            return 0;
        default:
            return _ENOTTY;
    }
}

const struct dev_ops alsa_control_dev = {
    .open = alsa_control_open,
    .fd.ioctl_size = alsa_control_ioctl_size,
    .fd.ioctl = alsa_control_ioctl,
    .fd.poll = NULL,
};
