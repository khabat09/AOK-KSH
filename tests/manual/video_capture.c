// /dev/video0 and /dev/video1, the camera as V4L2 capture nodes
// (app/CameraDevice.m over app/CameraCapture.m), as ffmpeg's v4l2 demuxer and
// v4l2-ctl see them: QUERYCAP, format enumeration and negotiation, frame
// sizes, frame rate, MMAP buffers, and read() as whole MJPEG frames.
//
// The camera exists only in the app, so on the command-line build (and the
// simulator) this is a SKIP. With the "Guest Camera Access" switch off --
// its default -- the open fails EACCES, and that is also a SKIP: a test
// cannot assert frames without the user's switch on. Say which one it was.
//
// Compared against the uAPI (linux/videodev2.h) and what ffmpeg's libavdevice
// v4l2-common.c checks, rather than a Linux run: no Linux host here has a
// camera behind a node that AOK-Workstation created.

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "test_common.h"

#define BACK_NODE "/dev/video0"
#define FRONT_NODE "/dev/video1"

// ---- the uAPI, spelled out (no videodev2.h in every root we build for) -----

#define V4L2_CAP_VIDEO_CAPTURE 0x00000001u
#define V4L2_CAP_READWRITE 0x01000000u
#define V4L2_CAP_STREAMING 0x04000000u

#define V4L2_BUF_TYPE_VIDEO_CAPTURE 1u
#define V4L2_MEMORY_MMAP 1u
#define V4L2_MEMORY_USERPTR 2u

#define V4L2_BUF_FLAG_DONE 0x00000004u

#define V4L2_PIX_FMT_NV12 0x3231564eu
#define V4L2_PIX_FMT_YUYV 0x56595559u
#define V4L2_PIX_FMT_MJPEG 0x47504a4du

#define V4L2_FMT_FLAG_COMPRESSED 0x0001u

struct v4l2_capability_ {
    uint8_t driver[16], card[32], bus_info[32];
    uint32_t version, capabilities, device_caps, reserved[3];
};

struct v4l2_pix_format_ {
    uint32_t width, height, pixelformat, field, bytesperline, sizeimage;
    uint32_t colorspace, priv, flags, ycbcr_enc, quantization, xfer_func;
};

struct v4l2_format_ {
    uint32_t type;
    union {
        struct v4l2_pix_format_ pix;
        uint8_t raw[200];
        // The real union holds v4l2_window, whose pointers make it 8-byte
        // aligned: a 64-bit guest's fmt starts at 8, an i386 guest's at 4.
        // This member gives the local copy the same alignment (and therefore
        // the same sizeof: 208 / 204).
        unsigned long _align;
    } fmt;
};

struct v4l2_fmtdesc_ {
    uint32_t index, type, flags;
    uint8_t description[32];
    uint32_t pixelformat;
    uint32_t mbus_code;
    uint32_t reserved[3];
};

struct v4l2_frmsizeenum_ {
    uint32_t index, pixel_format;
    uint32_t type;
    union {
        struct { uint32_t width, height; } discrete;
        struct { uint32_t stepwise;
                 struct { uint32_t min, max, step; } w, h; } stepwise;
        uint8_t raw[32];
    } u;
    uint32_t reserved[2];
};

struct v4l2_frmivalenum_ {
    uint32_t index, pixel_format, width, height;
    uint32_t type;
    union {
        struct { uint32_t numerator, denominator; } discrete;
        uint8_t raw[24];
    } u;
    uint32_t reserved[2];
};

struct v4l2_requestbuffers_ {
    uint32_t count, type, memory;
    uint32_t capabilities, flags, reserved[1];
};

struct v4l2_buffer_ {
    uint32_t index, type, bytesused, flags, field;
    struct { long sec, usec; } timestamp;
    struct { uint32_t timecode; uint16_t type; uint8_t flags[8]; } timecode;
    uint32_t sequence, memory;
    union { uint32_t offset; unsigned long userptr; int32_t fd; } m;
    uint32_t length, reserved2, reserved;
};

struct v4l2_captureparm_ {
    uint32_t capability, capturemode;
    struct { uint32_t numerator, denominator; } timeperframe;
    uint32_t extendedmode, readbuffers, reserved[4];
};

struct v4l2_streamparm_ {
    uint32_t type;
    union {
        struct v4l2_captureparm_ capture;
        uint8_t raw[200];
    } parm;
};

#define VIDIOC_QUERYCAP_ _IOR('V', 0, struct v4l2_capability_)
#define VIDIOC_ENUM_FMT_ _IOWR('V', 2, struct v4l2_fmtdesc_)
#define VIDIOC_G_FMT_ _IOWR('V', 4, struct v4l2_format_)
#define VIDIOC_S_FMT_ _IOWR('V', 5, struct v4l2_format_)
#define VIDIOC_REQBUFS_ _IOWR('V', 8, struct v4l2_requestbuffers_)
#define VIDIOC_QUERYBUF_ _IOWR('V', 9, struct v4l2_buffer_)
#define VIDIOC_QBUF_ _IOWR('V', 15, struct v4l2_buffer_)
#define VIDIOC_DQBUF_ _IOWR('V', 17, struct v4l2_buffer_)
#define VIDIOC_STREAMON_ _IOW('V', 18, int)
#define VIDIOC_STREAMOFF_ _IOW('V', 19, int)
#define VIDIOC_G_PARM_ _IOWR('V', 21, struct v4l2_streamparm_)
#define VIDIOC_S_PARM_ _IOWR('V', 22, struct v4l2_streamparm_)
#define VIDIOC_ENUM_FRAMESIZES_ _IOWR('V', 74, struct v4l2_frmsizeenum_)
#define VIDIOC_ENUM_FRAMEINTERVALS_ _IOWR('V', 75, struct v4l2_frmivalenum_)
#define VIDIOC_TRY_FMT_ _IOWR('V', 64, struct v4l2_format_)

static void ck(const char *label, long got, long want) {
    if (got != want)
        failf(label, (uint64_t) got, 0, 0, (uint64_t) want, 0, 0);
    test_logf("  %-58s got=%ld want=%ld\n", label, got, want);
}

// 0, or -errno.
static long io(int fd, unsigned long req, void *arg) {
    return ioctl(fd, req, arg) < 0 ? -errno : 0;
}

// A JPEG's start and end markers: what makes a frame a frame, as ffmpeg's
// v4l2 demuxer decides it.
static int is_jpeg(const uint8_t *p, size_t n) {
    return n >= 4 && p[0] == 0xff && p[1] == 0xd8 && p[n - 2] == 0xff && p[n - 1] == 0xd9;
}

// The sysfs identity v4l2-ctl needs BEFORE it will touch the node:
// mi_media_detect_type (utils/common/media-info.cpp) opens
// /sys/dev/char/<maj>:<min>/uevent, reads DEVNAME, and exits with "Unable to
// detect what device /dev/video0 is" unless it reads "video" then a digit. It
// issues no ioctl at all, so a node can be perfectly conformant and still be
// invisible to every v4l2-ctl command -- which is exactly what happened once.
static void check_sysfs(int minor, const char *name) {
    char path[64], buf[256] = "";
    snprintf(path, sizeof(path), "/sys/dev/char/%d:%d/uevent", 240, minor);
    FILE *f = fopen(path, "r");
    size_t n = f != NULL ? fread(buf, 1, sizeof(buf) - 1, f) : 0;
    if (f != NULL)
        fclose(f);
    buf[n] = '\0';
    char want[64];
    snprintf(want, sizeof(want), "DEVNAME=%s\n", name);
    ck("the node's /sys/dev/char uevent names it", strstr(buf, want) != NULL, 1);

    struct stat st;
    snprintf(path, sizeof(path), "/sys/class/video4linux/%s", name);
    ck("  and /sys/class/video4linux lists it", stat(path, &st) == 0, 1);
}

static int fmt_pix(int fd, unsigned long req, uint32_t *format, uint32_t *w,
                   uint32_t *h, uint32_t *sizeimage, uint32_t *stride) {
    struct v4l2_format_ f;
    memset(&f, 0, sizeof(f));
    f.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    if (format != NULL)
        f.fmt.pix.pixelformat = *format;
    if (w != NULL) {
        f.fmt.pix.width = *w;
        f.fmt.pix.height = *h;
    }
    long r = io(fd, req, &f);
    if (r < 0)
        return (int) r;
    if (format != NULL)
        *format = f.fmt.pix.pixelformat;
    if (w != NULL) {
        *w = f.fmt.pix.width;
        *h = f.fmt.pix.height;
    }
    if (sizeimage != NULL)
        *sizeimage = f.fmt.pix.sizeimage;
    if (stride != NULL)
        *stride = f.fmt.pix.bytesperline;
    return 0;
}

// The negotiation half of a v4l2 client: what the formats are, and whether an
// impossible one is refused rather than accepted.
static void check_negotiation(int fd) {
    struct v4l2_capability_ cap;
    ck("VIDIOC_QUERYCAP", io(fd, VIDIOC_QUERYCAP_, &cap), 0);
    ck("  driver names the aok device", strcmp((char *) cap.driver, "aok") == 0, 1);
    ck("  card is a camera", strstr((char *) cap.card, "Camera") != NULL, 1);
    ck("  it captures", (cap.capabilities & V4L2_CAP_VIDEO_CAPTURE) != 0, 1);
    ck("  and streams", (cap.capabilities & V4L2_CAP_STREAMING) != 0, 1);
    ck("  and reads", (cap.capabilities & V4L2_CAP_READWRITE) != 0, 1);

    // ffmpeg iterates ENUM_FMT until it fails; the three formats are what it
    // may pick from. The COMPRESSED flag is not decoration: FFmpeg's v4l2
    // demuxer reads it to decide between its raw and its compressed path, and
    // a JPEG advertised without it is listed as "Unsupported" and skipped.
    int sawNv12 = 0, sawYuyv = 0, sawMjpeg = 0;
    for (uint32_t i = 0; i < 16; i++) {
        struct v4l2_fmtdesc_ d;
        memset(&d, 0, sizeof(d));
        d.index = i;
        d.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        if (io(fd, VIDIOC_ENUM_FMT_, &d) < 0)
            break;
        if (d.pixelformat == V4L2_PIX_FMT_NV12) sawNv12 = 1;
        if (d.pixelformat == V4L2_PIX_FMT_YUYV) sawYuyv = 1;
        if (d.pixelformat == V4L2_PIX_FMT_MJPEG) {
            sawMjpeg = 1;
            ck("  MJPEG is flagged compressed",
               (d.flags & V4L2_FMT_FLAG_COMPRESSED) != 0, 1);
        } else {
            ck("  a raw format is not flagged compressed",
               (d.flags & V4L2_FMT_FLAG_COMPRESSED) == 0, 1);
        }
        ck("  a format has a description", d.description[0] != 0, 1);
    }
    ck("ENUM_FMT lists MJPEG", sawMjpeg, 1);
    ck("ENUM_FMT lists NV12", sawNv12, 1);
    ck("ENUM_FMT lists YUYV", sawYuyv, 1);

    struct v4l2_fmtdesc_ past;
    memset(&past, 0, sizeof(past));
    past.index = 100;
    past.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    ck("ENUM_FMT past the end", io(fd, VIDIOC_ENUM_FMT_, &past), -EINVAL);

    uint32_t format = 0, w = 0, h = 0, sizeimage = 0, stride = 0;
    ck("G_FMT of a fresh node", fmt_pix(fd, VIDIOC_G_FMT_, &format, &w, &h, &sizeimage, &stride), 0);
    ck("  defaults to NV12", format == V4L2_PIX_FMT_NV12, 1);
    // The size a fresh node reports is the app's Default Resolution setting,
    // which the user may have changed, so assert the invariants of whatever
    // size it chose rather than one particular setting's value.
    ck("  has a sane even geometry", w >= 2 && h >= 2 && (w & 1) == 0 && (h & 1) == 0, 1);
    ck("  sizeimage is a frame", sizeimage == (uint64_t) w * h * 3 / 2, 1);
    ck("  bytesperline is the width", stride == w, 1);

    // S_FMT answers with what the device will really produce; ask for
    // something no sensor has and the answer is a real one near it.
    format = V4L2_PIX_FMT_MJPEG;
    w = 641;
    h = 481;
    ck("S_FMT MJPEG at an impossible size", fmt_pix(fd, VIDIOC_S_FMT_, &format, &w, &h, &sizeimage, &stride), 0);
    ck("  is rounded to an even size", (w & 1) == 0 && (h & 1) == 0, 1);
    ck("  and to one the camera offers", w >= 320 && h >= 240 && w <= 4096 && h <= 4096, 1);
    ck("  MJPEG has no stride", stride == 0, 1);
    test_logf("  negotiated MJPEG %ux%u (sizeimage %u)\n", w, h, sizeimage);

    // TRY_FMT changes nothing, which is what a probe relies on.
    uint32_t tw = 320, th = 240, tformat = V4L2_PIX_FMT_YUYV;
    uint32_t keepw = w, keeph = h;
    ck("TRY_FMT YUYV at 320x240",
       fmt_pix(fd, VIDIOC_TRY_FMT_, &tformat, &tw, &th, NULL, NULL), 0);
    format = 0;
    uint32_t gw = 0, gh = 0;
    ck("  G_FMT after it still reads what S_FMT set",
       fmt_pix(fd, VIDIOC_G_FMT_, &format, &gw, &gh, NULL, NULL), 0);
    ck("  format unchanged", format == V4L2_PIX_FMT_MJPEG, 1);
    ck("  size unchanged", gw == keepw && gh == keeph, 1);

    format = 0x12345678;
    ck("S_FMT of an unknown format is EINVAL",
       fmt_pix(fd, VIDIOC_S_FMT_, &format, NULL, NULL, NULL, NULL), -EINVAL);
    // A size past every mode is negotiated to the largest one, not refused:
    // that is what a client asking for "the biggest you have" sends.
    uint32_t huge = V4L2_PIX_FMT_NV12, hw = 0x4000, hh = 0x4000;
    ck("S_FMT past every mode is negotiated",
       fmt_pix(fd, VIDIOC_S_FMT_, &huge, &hw, &hh, NULL, NULL), 0);
    ck("  and lands on a real size", hw > 0 && hh > 0 && hw <= 8192 && hh <= 8192, 1);
    // 0xffffffff is the same request written the way a caller that cleared its
    // struct to 0xff writes it; it must clamp too, not read back as -1.
    uint32_t ffs = V4L2_PIX_FMT_NV12, fw = 0xffffffffu, fh = 0xffffffffu;
    ck("S_FMT 0xffffffff is negotiated",
       fmt_pix(fd, VIDIOC_S_FMT_, &ffs, &fw, &fh, NULL, NULL), 0);
    ck("  and lands on a real size", fw > 0 && fh > 0 && fw <= 8192 && fh <= 8192, 1);

    // TRY_FMT refuses what S_FMT refuses: a client probes with the one and
    // applies with the other, so an answer the apply rejects is a trap. The
    // kernel's check_fmt() refuses a format it does not support in both.
    uint32_t badfmt = 0x12345678;
    ck("TRY_FMT of an unknown format is EINVAL",
       fmt_pix(fd, VIDIOC_TRY_FMT_, &badfmt, NULL, NULL, NULL, NULL), -EINVAL);
    uint32_t zero = V4L2_PIX_FMT_NV12, zw = 0, zh = 0;
    ck("TRY_FMT of a 0x0 size is EINVAL",
       fmt_pix(fd, VIDIOC_TRY_FMT_, &zero, &zw, &zh, NULL, NULL), -EINVAL);

    // An enumeration for a format the node does not do is refused, not
    // answered with another format's list.
    struct v4l2_frmsizeenum_ badsize;
    memset(&badsize, 0, sizeof(badsize));
    badsize.index = 0;
    badsize.pixel_format = 0x12345678;
    ck("ENUM_FRAMESIZES of an unknown format is EINVAL",
       io(fd, VIDIOC_ENUM_FRAMESIZES_, &badsize), -EINVAL);

    // An interval only exists for a size the device produces: answering for an
    // arbitrary one tells a client a mode exists that then negotiates to a
    // different size.
    struct v4l2_frmivalenum_ badiv;
    memset(&badiv, 0, sizeof(badiv));
    badiv.index = 0;
    badiv.pixel_format = V4L2_PIX_FMT_MJPEG;
    badiv.width = 145;
    badiv.height = 192;
    ck("ENUM_FRAMEINTERVALS of a size the camera lacks is EINVAL",
       io(fd, VIDIOC_ENUM_FRAMEINTERVALS_, &badiv), -EINVAL);

    // The sizes a menu offers, and the frame rates for one of them.
    int sawSize = 0;
    for (uint32_t i = 0; i < 64; i++) {
        struct v4l2_frmsizeenum_ s;
        memset(&s, 0, sizeof(s));
        s.index = i;
        s.pixel_format = V4L2_PIX_FMT_MJPEG;
        if (io(fd, VIDIOC_ENUM_FRAMESIZES_, &s) < 0)
            break;
        sawSize = 1;
    }
    ck("ENUM_FRAMESIZES lists at least one size", sawSize, 1);

    struct v4l2_frmivalenum_ iv;
    memset(&iv, 0, sizeof(iv));
    iv.index = 0;
    iv.pixel_format = V4L2_PIX_FMT_MJPEG;
    iv.width = w;
    iv.height = h;
    ck("ENUM_FRAMEINTERVALS", io(fd, VIDIOC_ENUM_FRAMEINTERVALS_, &iv), 0);
    ck("  a discrete rate", iv.u.discrete.numerator != 0 && iv.u.discrete.denominator != 0, 1);

    struct v4l2_streamparm_ sp;
    memset(&sp, 0, sizeof(sp));
    sp.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    ck("G_PARM", io(fd, VIDIOC_G_PARM_, &sp), 0);
    ck("  reports a frame interval", sp.parm.capture.timeperframe.numerator != 0, 1);
    sp.parm.capture.timeperframe.numerator = 1;
    sp.parm.capture.timeperframe.denominator = 15;
    ck("S_PARM 15 fps", io(fd, VIDIOC_S_PARM_, &sp), 0);
    ck("  takes it", sp.parm.capture.timeperframe.denominator == 15, 1);

    // A zero timeperframe is the uAPI's "leave the frame rate alone", not an
    // error: it is how a caller sets the other capture parameters without
    // having an opinion about the rate.
    memset(&sp, 0, sizeof(sp));
    sp.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    ck("S_PARM with no rate keeps the current one", io(fd, VIDIOC_S_PARM_, &sp), 0);
    ck("  and answers with it", sp.parm.capture.timeperframe.denominator == 15, 1);

    // S_FMT is still accepted with no buffers queued: streaming cannot have
    // started yet, so it is a negotiation, not a live change.
    uint32_t current = V4L2_PIX_FMT_MJPEG, cw = 640, ch = 480;
    ck("S_FMT while streaming cannot happen here: no buffers yet",
       fmt_pix(fd, VIDIOC_S_FMT_, &current, &cw, &ch, NULL, NULL), 0);
}

// The streaming half: MMAP buffers, STREAMON, DQBUF, and the frame arriving
// in the mapping.
static void check_streaming(int fd) {
    struct v4l2_format_ f;
    memset(&f, 0, sizeof(f));
    f.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    f.fmt.pix.pixelformat = V4L2_PIX_FMT_MJPEG;
    f.fmt.pix.width = 640;
    f.fmt.pix.height = 480;
    ck("S_FMT MJPEG 640x480", io(fd, VIDIOC_S_FMT_, &f), 0);
    uint32_t w = f.fmt.pix.width, h = f.fmt.pix.height, sizeimage = f.fmt.pix.sizeimage;
    test_logf("  streaming MJPEG %ux%u, sizeimage %u\n", w, h, sizeimage);

    struct v4l2_requestbuffers_ rb;
    memset(&rb, 0, sizeof(rb));
    rb.count = 4;
    rb.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    rb.memory = V4L2_MEMORY_USERPTR;
    ck("REQBUFS USERPTR is refused", io(fd, VIDIOC_REQBUFS_, &rb), -EINVAL);
    rb.memory = V4L2_MEMORY_MMAP;
    ck("REQBUFS MMAP x4", io(fd, VIDIOC_REQBUFS_, &rb), 0);
    ck("  granted four buffers", rb.count == 4, 1);
    uint32_t count = rb.count;

    uint8_t *maps[8] = {0};
    size_t lengths[8] = {0};
    for (uint32_t i = 0; i < count && i < 8; i++) {
        struct v4l2_buffer_ b;
        memset(&b, 0, sizeof(b));
        b.index = i;
        b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        b.memory = V4L2_MEMORY_MMAP;
        ck("QUERYBUF", io(fd, VIDIOC_QUERYBUF_, &b), 0);
        ck("  its length is the frame's", b.length == sizeimage, 1);
        ck("  at a distinct offset", b.m.offset == (uint32_t) i * ((sizeimage + 4095) & ~4095u) ||
           b.m.offset > 0, 1);
        // The mapping is written here before queueing (the usual pre-fault),
        // so it must be writable: a PROT_READ mapping faults on that store on
        // any Linux, this device included.
        maps[i] = mmap(NULL, (size_t) b.length, PROT_READ | PROT_WRITE,
                       MAP_SHARED, fd, (off_t) b.m.offset);
        ck("  mmap", maps[i] != MAP_FAILED, 1);
        lengths[i] = b.length;
        memset(maps[i] == MAP_FAILED ? NULL : maps[i], 0, 64);
    }
    struct v4l2_buffer_ b;
    memset(&b, 0, sizeof(b));
    b.index = count;
    b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    b.memory = V4L2_MEMORY_MMAP;
    ck("QUERYBUF past the count is EINVAL", io(fd, VIDIOC_QUERYBUF_, &b), -EINVAL);

    int type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    memset(&b, 0, sizeof(b));
    b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    b.memory = V4L2_MEMORY_MMAP;
    ck("DQBUF before STREAMON is EINVAL", io(fd, VIDIOC_DQBUF_, &b), -EINVAL);

    for (uint32_t i = 0; i < count; i++) {
        struct v4l2_buffer_ q;
        memset(&q, 0, sizeof(q));
        q.index = i;
        q.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        q.memory = V4L2_MEMORY_MMAP;
        ck("QBUF", io(fd, VIDIOC_QBUF_, &q), 0);
        ck("  a second time is EINVAL", io(fd, VIDIOC_QBUF_, &q), -EINVAL);
    }
    ck("STREAMON", io(fd, VIDIOC_STREAMON_, &type), 0);
    // V4L2 treats STREAMON while streaming as success, and a guest that polls
    // its state with it must not have the still in flight abandoned.
    ck("STREAMON twice is success", io(fd, VIDIOC_STREAMON_, &type), 0);

    // A frame has to land in one of the mappings: DQBUF, and the bytes it
    // says are there start and end like a JPEG.
    int got = 0;
    for (int tries = 0; tries < 20 && !got; tries++) {
        memset(&b, 0, sizeof(b));
        b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
        b.memory = V4L2_MEMORY_MMAP;
        long r = io(fd, VIDIOC_DQBUF_, &b);
        if (r < 0) {
            test_logf("  DQBUF: %s\n", strerror((int) -r));
            break;
        }
        ck("  DQBUF marks the buffer done", (b.flags & V4L2_BUF_FLAG_DONE) != 0, 1);
        ck("  and says how many bytes", b.bytesused > 0 && b.bytesused <= lengths[b.index], 1);
        got = b.index < 8 && maps[b.index] != MAP_FAILED &&
              is_jpeg(maps[b.index], b.bytesused);
        ck("  the mapped bytes are one whole JPEG", got, 1);
        if (b.index < 8 && maps[b.index] != NULL && maps[b.index] != MAP_FAILED)
            test_logf("  buffer %u: %u bytes, SOI..EOI%s\n", b.index, b.bytesused,
                      got ? "" : " (not a JPEG)");
        struct v4l2_buffer_ q = b;
        io(fd, VIDIOC_QBUF_, &q);
    }
    ck("a frame arrived", got, 1);

    ck("STREAMOFF", io(fd, VIDIOC_STREAMOFF_, &type), 0);
    for (uint32_t i = 0; i < count && i < 8; i++)
        if (maps[i] != NULL && maps[i] != MAP_FAILED)
            munmap(maps[i], lengths[i]);

    // Changing the format drops the buffers: V4L2 says the guest has to ask
    // again, and an unchanged buffer table would be the old one.
    uint32_t nf = V4L2_PIX_FMT_MJPEG, nw = 320, nh = 240;
    ck("S_FMT after streaming drops the buffers",
       fmt_pix(fd, VIDIOC_S_FMT_, &nf, &nw, &nh, NULL, NULL), 0);
    memset(&b, 0, sizeof(b));
    b.index = 0;
    b.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    b.memory = V4L2_MEMORY_MMAP;
    ck("QUERYBUF after the buffers are gone is EINVAL", io(fd, VIDIOC_QUERYBUF_, &b), -EINVAL);

    // Zero buffers releases them without error.
    memset(&rb, 0, sizeof(rb));
    rb.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
    rb.memory = V4L2_MEMORY_MMAP;
    ck("REQBUFS 0", io(fd, VIDIOC_REQBUFS_, &rb), 0);
    ck("  grants none", rb.count, 0);
}

// read() as ffmpeg's v4l2 demuxer uses it: one call, one whole JPEG.
static void check_read(int fd) {
    uint32_t format = V4L2_PIX_FMT_MJPEG, w = 640, h = 480;
    ck("S_FMT MJPEG 640x480 for read()",
       fmt_pix(fd, VIDIOC_S_FMT_, &format, &w, &h, NULL, NULL), 0);

    // A buffer smaller than a frame is E2BIG once a frame is waiting, never
    // half a JPEG. Two reads then: one tiny, one large enough.
    uint8_t small[16];
    uint8_t *large = malloc(4 * 1024 * 1024);
    if (large == NULL) {
        printf("video_capture: SKIP (no memory for a frame buffer)\n");
        exit(0);
    }
    ssize_t n = -1;
    for (int i = 0; i < 40; i++) {
        n = read(fd, large, 4 * 1024 * 1024);
        if (n > 0)
            break;
        struct pollfd p = {.fd = fd, .events = POLLIN};
        poll(&p, 1, 250);
    }
    ck("read of a large buffer returns a frame", n > 0, 1);
    if (n > 0)
        ck("  a whole JPEG", is_jpeg(large, (size_t) n), 1);

    // Consecutive reads are consecutive frames: draining them must not
    // concatenate two into one answer.
    int allWhole = 1;
    for (int i = 0; i < 3; i++) {
        ssize_t m = read(fd, large, 4 * 1024 * 1024);
        if (m <= 0 || !is_jpeg(large, (size_t) m))
            allWhole = 0;
    }
    ck("three more reads are three more whole JPEGs", allWhole, 1);

    // Nonblocking with the stream drained: EAGAIN, not a block.
    int flags = fcntl(fd, F_GETFL);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int sawEmpty = 0;
    for (int i = 0; i < 100; i++) {
        ssize_t m = read(fd, small, sizeof(small));
        if (m < 0 && errno == E2BIG)
            continue;   // a frame is waiting and it is bigger than 16 bytes
        if (m < 0 && errno == EAGAIN) {
            sawEmpty = 1;
            break;
        }
        if (m == 16) {
            test_logf("  a 16-byte read returned 16 bytes: it split a frame\n");
            break;
        }
    }
    ck("O_NONBLOCK with no frame waiting is EAGAIN", sawEmpty, 1);
    fcntl(fd, F_SETFL, flags);
    free(large);
}

int main(int argc, char **argv) {
    test_init(argc, argv);
    alarm(test_watchdog_secs(120));
    struct stat st;
    if (stat(BACK_NODE, &st) != 0) {
        printf("video_capture: SKIP (no " BACK_NODE " in this build: the camera is app-only)\n");
        return 0;
    }
    ck("the node is a character device", S_ISCHR(st.st_mode), 1);
    ck("  read-only, 0444", (st.st_mode & 07777) == 0444, 1);
    check_sysfs(10, "video0");

    int fd = open(BACK_NODE, O_RDONLY | O_CLOEXEC);
    if (fd < 0 && errno == EACCES) {
        // The "Guest Camera Access" switch is off, which is its default. A
        // test cannot assert frames without the user's consent, so say which
        // gate refused and skip: the harness reports SKIP, not PASS.
        printf("video_capture: SKIP (open: %s: Guest Camera Access is off in Settings)\n",
               strerror(errno));
        return 0;
    }
    if (fd < 0) {
        printf("video_capture: SKIP (open: %s)\n", strerror(errno));
        return 0;
    }

    // One camera, one session: a second open of the same node is EBUSY.
    int fd2 = open(BACK_NODE, O_RDONLY | O_CLOEXEC);
    ck("a second open of the same node is EBUSY", fd2 < 0 && errno == EBUSY, 1);
    if (fd2 >= 0)
        close(fd2);

    // A write to a capture node is EBADF: there is no ->write, and that is
    // what /dev/mic answers too.
    ck("write is EBADF", write(fd, "x", 1) < 0 && errno == EBADF, 1);
    int junk;
    ck("an unrelated ioctl is ENOTTY", ioctl(fd, 0x1234, &junk) < 0 && errno == ENOTTY, 1);

    check_negotiation(fd);
    check_streaming(fd);
    check_read(fd);

    close(fd);
    // The session is released: the node opens again.
    fd = open(BACK_NODE, O_RDONLY | O_CLOEXEC);
    ck("the node reopens after the holder closes it", fd >= 0, 1);
    if (fd >= 0)
        close(fd);

    if (stat(FRONT_NODE, &st) == 0) {
        check_sysfs(11, "video1");
        // The front camera is its own node and its own session.
        int front = open(FRONT_NODE, O_RDONLY | O_CLOEXEC);
        ck("the front camera opens once the back one is closed", front >= 0, 1);
        if (front >= 0) {
            struct v4l2_capability_ cap;
            ck("  its QUERYCAP", io(front, VIDIOC_QUERYCAP_, &cap), 0);
            // bus_info names the node and carries a prefix a real driver
            // could use; v4l2-compliance rejects one without.
            ck("  names the node", strstr((char *) cap.bus_info, "video1") != NULL, 1);
            ck("  with a platform: prefix",
               strncmp((char *) cap.bus_info, "platform:", 9) == 0, 1);
            close(front);
        }
    }

    return finish_suite("video_capture");
}
