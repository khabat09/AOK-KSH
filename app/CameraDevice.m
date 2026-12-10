//
//  CameraDevice.m
//  AOK-Workstation
//
//  /dev/video0 and /dev/video1: a V4L2 capture node backed by the iOS camera.
//
//  The guest speaks V4L2 (videodev2.h); the phone speaks AVCaptureSession, in
//  CameraCapture. This file is the translation: the capture ioctls, the buffer
//  queue, the mmap of those buffers, and read() as an MJPEG stream. Nothing
//  above the ioctl layer knows the camera is not a Linux device; nothing below
//  it knows what a V4L2 buffer is.
//
//  Every guest ABI this tree has is little-endian (ppc64 here is ppc64le), so
//  V4L2's native-endian structs are copied by offset; only the i386 and 64-bit
//  sizes differ, and video_buffer_guest_size says which is which.
//
//  Buffers are host temp files (the trick tmpfs and virtgpu use): mmap maps
//  the same page cache the frame writes go into, so MAP_SHARED works and no
//  copy is needed between the host and the guest's view of a buffer.
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <Accelerate/Accelerate.h>
#import <UIKit/UIKit.h>   // NSValue's CGSizeValue

#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "CameraDevice.h"
#include "CameraCapture.h"
#include "emu/memory.h"
#include "fs/dev.h"
#include "fs/devices.h"
#include "fs/fd.h"
#include "fs/poll.h"
#include "fs/real.h"
#include "kernel/abi.h"
#include "kernel/calls.h"
#include "kernel/errno.h"
#include "kernel/task.h"
#include "util/sync.h"

bool camera_nodes_available(bool front) {
    return [CameraCapture hardwareAvailableForPosition:(front ? CameraCapturePositionFront
                                                              : CameraCapturePositionBack)];
}

static bool video_node_exists(CameraCapturePosition position) {
    return [CameraCapture hardwareAvailableForPosition:position];
}

// ---- the V4L2 uAPI (linux/videodev2.h) --------------------------------------
//
// Numbers, not headers: the host has no videodev2.h (and on a Mac, no Linux
// headers at all), and what matters here is the ioctl number's NR field and
// the field offsets inside each struct.

#define V4L2_CAP_VIDEO_CAPTURE 0x00000001u
#define V4L2_CAP_READWRITE 0x01000000u
#define V4L2_CAP_STREAMING 0x04000000u
#define V4L2_CAP_DEVICE_CAPS 0x80000000u
#define V4L2_CAP_TIMEPERFRAME 0x00001000u
#define V4L2_CAP_EXT_PIX_FORMAT 0x00200000u

#define V4L2_BUF_TYPE_VIDEO_CAPTURE 1u
#define V4L2_MEMORY_MMAP 1u
#define V4L2_MEMORY_USERPTR 2u
#define V4L2_MEMORY_DMABUF 3u

#define V4L2_FIELD_NONE 1u
#define V4L2_INPUT_TYPE_CAMERA 2u
#define V4L2_FRMSIZE_TYPE_DISCRETE 1u
#define V4L2_FRMIVAL_TYPE_DISCRETE 1u
#define V4L2_PRIORITY_NORMAL 2u

#define V4L2_BUF_FLAG_MAPPED 0x00000001u
#define V4L2_BUF_FLAG_QUEUED 0x00000002u
#define V4L2_BUF_FLAG_DONE 0x00000004u
#define V4L2_BUF_FLAG_KEYFRAME 0x00000008u
#define V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC 0x00002000u

#define V4L2_COLORSPACE_SRGB 8u
#define V4L2_YCBCR_ENC_601 1u
#define V4L2_QUANTIZATION_FULL_RANGE 2u
#define V4L2_XFER_FUNC_SRGB 8u

// A V4L2 private control: frames the camera produced that never reached a
// buffer (wrong size, conversion failed, or no buffer queued). It is the only
// way a reader can tell "the camera has not produced a frame yet" from "it is
// producing frames this device keeps throwing away", which are the same thing
// from a blocking read. It lives in the driver-private range because it is
// this device's own control, not one of the standard user controls; it also
// keeps v4l2-ctl reading it with VIDIOC_G_CTRL, since it only reaches for
// G_EXT_CTRLS on a control outside the user class and below this range.
#define V4L2_CID_AOK_DROPPED 0x08000000     // V4L2_CID_PRIVATE_BASE
#define V4L2_CTRL_TYPE_INTEGER 1u
#define V4L2_CTRL_FLAG_DISABLED 0x0002
#define V4L2_CTRL_FLAG_READ_ONLY 0x0004
#define V4L2_CTRL_FLAG_NEXT_CTRL 0x80000000u
// v4l2-ctl asks for the next control with NEXT_CTRL|NEXT_COMPOUND. Both are
// flags in the same id field, and the kernel masks both off before comparing,
// so a handler that strips only NEXT_CTRL sees 0x40000000 and thinks the walk
// is already past every control.
#define V4L2_CTRL_FLAG_NEXT_COMPOUND 0x40000000u
#define V4L2_CTRL_CLASS_CAMERA 0x009a0000

#define V4L2_PIX_FMT_NV12 0x3231564eu   /* 'NV12' */
#define V4L2_PIX_FMT_YUYV 0x56595559u   /* 'YUYV' */
#define V4L2_PIX_FMT_MJPEG 0x47504a4du  /* 'MJPG' */
#define V4L2_FMT_FLAG_COMPRESSED 0x0001u

// The three formats these nodes offer. Everything that takes a format goes
// through this, so the answer is the same everywhere: the kernel's
// check_fmt() refuses an unknown format with EINVAL for ENUM_FRAMESIZES,
// ENUM_FRAMEINTERVALS, G_FMT, S_FMT and TRY_FMT alike.
static bool video_pixel_format_supported(uint32_t pixelFormat) {
    return pixelFormat == V4L2_PIX_FMT_NV12 || pixelFormat == V4L2_PIX_FMT_YUYV ||
           pixelFormat == V4L2_PIX_FMT_MJPEG;
}

// Whether the camera really produces this size (either orientation, so a
// rotated node still answers for the sizes it advertises).
static bool video_size_supported(uint32_t width, uint32_t height,
                                 CameraCapturePosition position) {
    NSArray<NSValue *> *sizes =
        [CameraCapture.sharedCapture supportedFrameSizesIncludingPhoto:NO
                                                           forPosition:position];
    for (NSValue *value in sizes) {
        CGSize size = value.CGSizeValue;
        if ((uint32_t) size.width == width && (uint32_t) size.height == height)
            return true;
        if ((uint32_t) size.height == width && (uint32_t) size.width == height)
            return true;
    }
    return false;
}

// Whether a requested geometry means anything at all. TRY_FMT and S_FMT share
// it: a client probes with one and applies with the other, so an answer the
// apply refuses is a trap. Every size that does mean something -- odd sizes,
// sizes no sensor has, sizes past any mode -- is negotiated rather than
// refused, which is what the uAPI means by "the driver may adjust the format"
// and what a client asking for "as big as you can" relies on. Zero is the only
// geometry with no answer.
static bool video_geometry_valid(uint32_t width, uint32_t height) {
    return width > 0 && height > 0;
}

// A requested dimension as the int the rest of this file works in. Anything
// past the largest mode a phone sensor has is clamped there FIRST, so the
// conversion cannot overflow: 0xffffffff is a request for "the biggest you
// have", not a negative width.
#define VIDEO_GEOMETRY_CEILING 16384
static int video_geometry_clamp(uint32_t value) {
    if (value == 0)
        return 0;
    if (value > VIDEO_GEOMETRY_CEILING)
        return VIDEO_GEOMETRY_CEILING;
    return (int) value;
}

#define V4L2_NR_QUERYCAP 0
#define V4L2_NR_ENUM_FMT 2
#define V4L2_NR_G_FMT 4
#define V4L2_NR_S_FMT 5
#define V4L2_NR_REQBUFS 8
#define V4L2_NR_QUERYBUF 9
#define V4L2_NR_G_FBUF 10
#define V4L2_NR_S_FBUF 11
#define V4L2_NR_OVERLAY 14
#define V4L2_NR_QBUF 15
#define V4L2_NR_EXPBUF 16
#define V4L2_NR_DQBUF 17
#define V4L2_NR_STREAMON 18
#define V4L2_NR_STREAMOFF 19
#define V4L2_NR_G_PARM 21
#define V4L2_NR_S_PARM 22
#define V4L2_NR_G_STD 23
#define V4L2_NR_S_STD 24
#define V4L2_NR_ENUMSTD 25
#define V4L2_NR_ENUMINPUT 26
#define V4L2_NR_G_CTRL 27
#define V4L2_NR_S_CTRL 28
#define V4L2_NR_QUERYCTRL 36
#define V4L2_NR_G_INPUT 38
#define V4L2_NR_S_INPUT 39
#define V4L2_NR_G_PRIORITY 67
#define V4L2_NR_S_PRIORITY 68
#define V4L2_NR_LOG_STATUS 70
#define V4L2_NR_TRY_FMT 64
#define V4L2_NR_ENUM_FRAMESIZES 74
#define V4L2_NR_ENUM_FRAMEINTERVALS 75
#define V4L2_NR_DQEVENT 89
#define V4L2_NR_SUBSCRIBE_EVENT 90
#define V4L2_NR_UNSUBSCRIBE_EVENT 91
#define V4L2_NR_CREATE_BUFS 92
#define V4L2_NR_PREPARE_BUF 93
// Extended controls (Linux 2.6.32). The numbers are Linux's, but this device
// deliberately does not advertise them (they are absent from video_ioctl_size,
// so they answer ENOTTY): G_EXT_CTRLS carries a guest pointer to the control
// array, which this ioctl path cannot marshal, and v4l2-ctl falls back to the
// legacy QUERYCTRL/G_CTRL path when QUERY_EXT_CTRL is unsupported.
#define V4L2_NR_QUERY_EXT_CTRL 103
#define V4L2_NR_G_EXT_CTRLS 71
#define V4L2_NR_S_EXT_CTRLS 72
#define V4L2_NR_TRY_EXT_CTRLS 73
#define V4L2_NR_G_CROPCAP 58        // VIDIOC_CROPCAP
#define V4L2_NR_G_JPEGCOMP 61
#define V4L2_NR_G_ENC_INDEX 76
// Query menu for menu-type controls
#define V4L2_NR_QUERYMENU 37

#define V4L2_IOC_NR(cmd) ((unsigned) (cmd) & 0xffu)
#define V4L2_IOC_TYPE(cmd) (((unsigned) (cmd) >> 8) & 0xffu)
#define V4L2_IOC_SIZE(cmd) (((unsigned) (cmd) >> 16) & 0x3fffu)
#define V4L2_IOC_TYPE_VIDEO 'V'

// 32 buffers is the usual V4L2 ceiling and more than ffmpeg or v4l2-ctl asks
// for (4 and 4). A guest cannot ask the app to hold more than this.
#define VIDEO_MAX_BUFFERS 32

#define VIDEO_DEFAULT_WIDTH 640
#define VIDEO_DEFAULT_HEIGHT 480
#define VIDEO_DEFAULT_FPS 30.0

// A still is requested as soon as a buffer is ready, but not before the
// sensor has settled; this is how often the warm-up gate is re-checked. The
// gate itself has a ceiling, so the retries end.
static const int64_t kCameraPhotoSettleRetryNanoseconds = 100 * NSEC_PER_MSEC;

// ---- guest struct marshalling -----------------------------------------------
//
// Both layouts here are little-endian, so fields are copied by offset. The
// sizes differ: struct v4l2_buffer is 68 bytes on i386 and 88 on a 64-bit
// guest, because its timestamp is two longs, and the union after `memory` is
// aligned to the guest's pointer size.

struct aok_v4l2_buffer {
    uint32_t index;
    uint32_t type;
    uint32_t bytesused;
    uint32_t flags;
    uint32_t field;
    uint64_t timestamp_sec;
    uint64_t timestamp_usec;
    uint32_t sequence;
    uint32_t memory;
    uint64_t offset;
    uint32_t length;
};

static uint32_t video_rd32(const void *p) {
    uint32_t value;
    memcpy(&value, p, sizeof(value));
    return value;
}

static uint64_t video_rd64(const void *p) {
    uint64_t value;
    memcpy(&value, p, sizeof(value));
    return value;
}

static void video_wr32(void *p, uint32_t value) {
    memcpy(p, &value, sizeof(value));
}

static void video_wr64(void *p, uint64_t value) {
    memcpy(p, &value, sizeof(value));
}

static size_t video_buffer_guest_size(BOOL is32) {
    return is32 ? 68 : 88;
}

static void video_buffer_from_guest(const void *arg, size_t size, BOOL is32,
                                    struct aok_v4l2_buffer *out) {
    const uint8_t *p = arg;
    memset(out, 0, sizeof(*out));
    if (size < video_buffer_guest_size(is32))
        return;
    out->index = video_rd32(p + 0);
    out->type = video_rd32(p + 4);
    out->bytesused = video_rd32(p + 8);
    out->flags = video_rd32(p + 12);
    out->field = video_rd32(p + 16);
    if (is32) {
        out->timestamp_sec = video_rd32(p + 20);
        out->timestamp_usec = video_rd32(p + 24);
        out->sequence = video_rd32(p + 44);
        out->memory = video_rd32(p + 48);
        out->offset = video_rd32(p + 52);
        out->length = video_rd32(p + 56);
    } else {
        out->timestamp_sec = video_rd64(p + 24);
        out->timestamp_usec = video_rd64(p + 32);
        out->sequence = video_rd32(p + 56);
        out->memory = video_rd32(p + 60);
        out->offset = video_rd64(p + 64);
        out->length = video_rd32(p + 72);
    }
}

static void video_buffer_to_guest(void *arg, size_t size, BOOL is32,
                                  const struct aok_v4l2_buffer *in) {
    uint8_t *p = arg;
    if (size < video_buffer_guest_size(is32))
        return;
    video_wr32(p + 0, in->index);
    video_wr32(p + 4, in->type);
    video_wr32(p + 8, in->bytesused);
    video_wr32(p + 12, in->flags);
    video_wr32(p + 16, in->field);
    if (is32) {
        video_wr32(p + 20, (uint32_t) in->timestamp_sec);
        video_wr32(p + 24, (uint32_t) in->timestamp_usec);
        video_wr32(p + 44, in->sequence);
        video_wr32(p + 48, in->memory);
        video_wr32(p + 52, (uint32_t) in->offset);
        video_wr32(p + 56, in->length);
    } else {
        video_wr64(p + 24, in->timestamp_sec);
        video_wr64(p + 32, in->timestamp_usec);
        video_wr32(p + 56, in->sequence);
        video_wr32(p + 60, in->memory);
        video_wr64(p + 64, in->offset);
        video_wr32(p + 72, in->length);
    }
}

// struct v4l2_format: type at 0, then the union. The union is aligned to the
// widest member, and v4l2_window carries pointers, so on a 64-bit guest it
// starts at 8 and pix.width is at 8 -- not 4. i386 gets 4. Getting this wrong
// shifts every field by one slot, and the symptom is not an error: the guest
// reads our sizeimage as its height, and ffmpeg asks for a 640x<fourcc> frame
// ("Cannot find a proper format") while v4l2-ctl, which rewrites the structs
// through libv4l, keeps working and hides it.
#define V4L2_FORMAT_PIX_OFFSET_WIDE 8
#define V4L2_FORMAT_PIX_OFFSET_I386 4
// The bytes of struct v4l2_pix_format this device fills, from the union's start:
// 12 __u32 fields, the last being the quantization/xfer_func pair.
#define V4L2_PIX_FORMAT_SIZE 48

// ---- pixel conversion -------------------------------------------------------
//
// AVCapture hands back 32BGRA. NV12 and YUYV are computed here (the guest asked
// for them by name, and generating them from BGRA is what "software conversion"
// means for this device), and MJPEG is the system JPEG encoder fed the same
// BGRA, so all three paths start from one buffer.

static inline uint8_t video_clamp8(int value) {
    if (value < 0)
        return 0;
    if (value > 255)
        return 255;
    return (uint8_t) value;
}

// Rotate a BGRA frame 90 degrees CLOCKWISE into the SAME width x height
// rectangle, which is what the node promised in S_FMT: the scene is contained
// in the frame and the margins it does not cover are black.
//
// The direction is measured, not assumed. Held upright, this phone's sensor
// frame is the scene turned 90 degrees COUNTER-clockwise: the scene's
// bottom-left appears at the frame's bottom-right, and the scene's bottom-right
// at the frame's top-right (reported from an iPhone 16 Pro Max with the
// setting off). Undoing that is a 90 degree CLOCKWISE turn, so for destination
// pixel (u across, v down) this samples the frame at
//
//     srcRow = (1 - u) * height
//     srcCol = v * width
//
// The row comes from the ACROSS coordinate and the column from the DOWN one:
// that axis swap is what makes it a rotation rather than a flip. Three earlier
// versions failed for exactly that reason -- each paired a swap with a flip on
// both terms, which is a mirror, and each was caught only by drawing corner
// markers through the real function and comparing (see the commit message):
//
//     (u, v)          -> rotate 90 CCW of the input, i.e. no correction
//     (v, 1-u)        -> upside down (two turns the same way = 180)
//     (u, v) w/ col flip -> mirrored about the vertical axis
//     (1-u, v)        -> the correct clockwise turn used below
//
// Not an in-place rotation. A 640x480 frame turned 90 degrees needs 480x640 to
// hold it; inside a 640x480 rectangle it fits scaled into the centre, so this
// maps each destination pixel back to its source (inverse mapping, so no gaps)
// and writes black where the source rectangle does not reach. A program that
// wants the full resolution should leave the setting off and transpose itself.
static void video_rotate_bgra(const uint8_t *src, size_t srcStride,
                              int width, int height,
                              uint8_t *dst, size_t dstStride,
                              int dstWidth, int dstHeight) {
    // The rotated scene is height pixels wide and width pixels tall. Fit it
    // inside the destination canvas: the limiting axis is whichever of the two
    // ratios is smaller, and the other keeps the aspect ratio.
    //
    // When the canvas is exactly the scene -- dstWidth == height and
    // dstHeight == width -- the fit is 1.0 and nothing is scaled or blanked.
    // That is the normal case for a rotated node, whose dimensions are the
    // camera's swapped. A canvas of any other shape is letterboxed rather than
    // stretched, because a wrong aspect ratio is worse than margins.
    double fit = MIN((double) dstWidth / (double) height,
                     (double) dstHeight / (double) width);
    double sceneW = (double) height * fit;   // scene width  (comes from height)
    double sceneH = (double) width * fit;    // scene height (comes from width)
    double offX = ((double) dstWidth - sceneW) / 2.0;
    double offY = ((double) dstHeight - sceneH) / 2.0;

    memset(dst, 0, dstStride * (size_t) dstHeight);
    for (int y = 0; y < dstHeight; y++) {
        double v = ((double) y - offY) / sceneH;   // 0..1 down the scene
        if (v < 0.0 || v >= 1.0)
            continue;
        uint8_t *out = dst + (size_t) y * dstStride;
        for (int x = 0; x < dstWidth; x++) {
            double u = ((double) x - offX) / sceneW;   // 0..1 across the scene
            if (u < 0.0 || u >= 1.0)
                continue;
            // Counter-clockwise, per the derivation above.
            int srcRow = (int) ((1.0 - u) * (double) height);
            int srcCol = (int) (v * (double) width);
            if (srcRow < 0) srcRow = 0;
            if (srcRow >= height) srcRow = height - 1;
            if (srcCol < 0) srcCol = 0;
            if (srcCol >= width) srcCol = width - 1;
            const uint8_t *s = src + (size_t) srcRow * srcStride + (size_t) srcCol * 4;
            uint8_t *d = out + (size_t) x * 4;
            d[0] = s[0];
            d[1] = s[1];
            d[2] = s[2];
            d[3] = s[3];
        }
    }
}

// Full-range BT.601, which is what the device reports through
// V4L2_QUANTIZATION_FULL_RANGE and V4L2_YCBCR_ENC_601.
static void video_bgra_to_nv12(const uint8_t *src, size_t srcStride,
                               int width, int height, uint8_t *dst) {
    uint8_t *yPlane = dst;
    uint8_t *uvPlane = dst + (size_t) width * height;

    for (int y = 0; y < height; y++) {
        const uint8_t *row = src + (size_t) y * srcStride;
        uint8_t *out = yPlane + (size_t) y * width;
        for (int x = 0; x < width; x++) {
            int b = row[x * 4 + 0], g = row[x * 4 + 1], r = row[x * 4 + 2];
            out[x] = video_clamp8((77 * r + 150 * g + 29 * b + 128) >> 8);
        }
    }

    for (int y = 0; y + 1 < height; y += 2) {
        const uint8_t *row0 = src + (size_t) y * srcStride;
        const uint8_t *row1 = row0 + srcStride;
        uint8_t *out = uvPlane + (size_t) (y / 2) * width;
        for (int x = 0; x + 1 < width; x += 2) {
            int r = row0[x * 4 + 2] + row0[(x + 1) * 4 + 2] +
                    row1[x * 4 + 2] + row1[(x + 1) * 4 + 2];
            int g = row0[x * 4 + 1] + row0[(x + 1) * 4 + 1] +
                    row1[x * 4 + 1] + row1[(x + 1) * 4 + 1];
            int b = row0[x * 4 + 0] + row0[(x + 1) * 4 + 0] +
                    row1[x * 4 + 0] + row1[(x + 1) * 4 + 0];
            int u = ((-43 * r - 85 * g + 128 * b) >> 10) + 128;
            int v = ((128 * r - 107 * g - 21 * b) >> 10) + 128;
            out[x] = video_clamp8(u);
            out[x + 1] = video_clamp8(v);
        }
    }
}

static void video_bgra_to_yuyv(const uint8_t *src, size_t srcStride,
                               int width, int height, uint8_t *dst) {
    for (int y = 0; y < height; y++) {
        const uint8_t *row = src + (size_t) y * srcStride;
        uint8_t *out = dst + (size_t) y * width * 2;
        for (int x = 0; x + 1 < width; x += 2) {
            int b0 = row[x * 4 + 0], g0 = row[x * 4 + 1], r0 = row[x * 4 + 2];
            int b1 = row[(x + 1) * 4 + 0], g1 = row[(x + 1) * 4 + 1], r1 = row[(x + 1) * 4 + 2];
            int y0 = (77 * r0 + 150 * g0 + 29 * b0 + 128) >> 8;
            int y1 = (77 * r1 + 150 * g1 + 29 * b1 + 128) >> 8;
            int r = (r0 + r1) >> 1, g = (g0 + g1) >> 1, b = (b0 + b1) >> 1;
            int u = ((-43 * r - 85 * g + 128 * b) >> 8) + 128;
            int v = ((128 * r - 107 * g - 21 * b) >> 8) + 128;
            out[(x / 2) * 4 + 0] = video_clamp8(y0);
            out[(x / 2) * 4 + 1] = video_clamp8(u);
            out[(x / 2) * 4 + 2] = video_clamp8(y1);
            out[(x / 2) * 4 + 3] = video_clamp8(v);
        }
    }
}

// The system JPEG encoder, quality chosen once: high enough that a frame is
// still a photograph, low enough that a phone can do it at 30 fps.
static NSData *video_bgra_to_jpeg(const uint8_t *src, size_t srcStride,
                                  int width, int height) {
    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    // The size is the bytes the provider may read, and it is NOT optional: with
    // 0 here, CGImageCreate is told the image spans nothing while it is then
    // asked for width x height pixels, and reading one frame at 30 fps pegged a
    // core forever instead of failing. srcStride covers the rows the image
    // actually uses.
    CGDataProviderRef provider =
        CGDataProviderCreateWithData(NULL, src, srcStride * (size_t) height, NULL);
    // CGImageCreate reads through the provider for the lifetime of the image,
    // which is this function: the caller's pixel buffer stays locked until we
    // return, and CVPixelBuffer's memory does not move while locked.
    CGImageRef image = CGImageCreate((size_t) width, (size_t) height, 8, 32,
                                     srcStride, colorSpace,
                                     kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst,
                                     provider, NULL, false, kCGRenderingIntentDefault);
    NSData *result = nil;
    if (image != NULL) {
        NSMutableData *data = [NSMutableData data];
        CGImageDestinationRef destination =
            CGImageDestinationCreateWithData((__bridge CFMutableDataRef) data,
                                             CFSTR("public.jpeg"), 1, NULL);
        if (destination != NULL) {
            NSDictionary *properties = @{
                (__bridge NSString *) kCGImageDestinationLossyCompressionQuality : @0.72,
            };
            CGImageDestinationAddImage(destination, image,
                                       (__bridge CFDictionaryRef) properties);
            if (CGImageDestinationFinalize(destination))
                result = data;
            CFRelease(destination);
        }
        CGImageRelease(image);
    }
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(colorSpace);
    return result;
}

// The still pipeline hands back the sensor's own JPEG: landscape pixels plus an
// EXIF Orientation tag when the "Rotate Frames" switch is on. That is how
// AVFoundation expresses rotation without re-encoding 12 megapixels, and it is
// fine for an image viewer. It is not fine for this device: a V4L2 consumer
// sized its buffers from what G_FMT announced (the node's portrait geometry),
// so a payload whose coded size is transposed is a frame of the wrong shape.
//
// Baking the tag into the pixels makes the bytes the picture the node promised:
// the coded size equals G_FMT's answer and the orientation tag is gone. The
// transform is the same one a viewer would apply, so nothing is re-invented --
// only written down. Costs one decode and one encode per still, which is why
// only the still path does it (the video path rotates its own BGRA frames).
static NSData *video_jpeg_upright(NSData *jpeg) {
    if (jpeg.length == 0)
        return jpeg;
    CGImageSourceRef source =
        CGImageSourceCreateWithData((__bridge CFDataRef) jpeg, NULL);
    if (source == NULL)
        return jpeg;

    NSDictionary *properties = CFBridgingRelease(
        CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    NSNumber *orientation = [properties isKindOfClass:NSDictionary.class]
        ? properties[(__bridge NSString *) kCGImagePropertyOrientation] : nil;
    int value = orientation != nil ? orientation.intValue : 1;
    size_t width = 0, height = 0;
    if (properties != nil) {
        NSNumber *w = properties[(__bridge NSString *) kCGImagePropertyPixelWidth];
        NSNumber *h = properties[(__bridge NSString *) kCGImagePropertyPixelHeight];
        if (w != nil && h != nil) {
            width = w.unsignedIntegerValue;
            height = h.unsignedIntegerValue;
        }
    }
    // 1 is already upright, and it is the only value that needs no work.
    if (value <= 1 || value > 8 || width == 0 || height == 0) {
        CFRelease(source);
        return jpeg;
    }

    // "Always make a thumbnail" with a max size that is the image's own long
    // side: the transform is applied and nothing is scaled down.
    size_t longest = width > height ? width : height;
    NSDictionary *options = @{
        (__bridge NSString *) kCGImageSourceCreateThumbnailFromImageAlways : @YES,
        (__bridge NSString *) kCGImageSourceCreateThumbnailWithTransform : @YES,
        (__bridge NSString *) kCGImageSourceThumbnailMaxPixelSize : @(longest),
    };
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(
        source, 0, (__bridge CFDictionaryRef) options);
    CFRelease(source);
    if (image == NULL)
        return jpeg;   // nothing better to hand over than the original

    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination =
        CGImageDestinationCreateWithData((__bridge CFMutableDataRef) data,
                                         CFSTR("public.jpeg"), 1, NULL);
    if (destination == NULL) {
        CGImageRelease(image);
        return jpeg;
    }
    // Higher than the video encoder's 0.72: this JPEG was already compressed
    // once by the ISP, and a second pass at streaming quality would be visible
    // in a photograph that is meant to be looked at.
    NSDictionary *encode = @{
        (__bridge NSString *) kCGImageDestinationLossyCompressionQuality : @0.92,
    };
    CGImageDestinationAddImage(destination, image,
                               (__bridge CFDictionaryRef) encode);
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(image);
    return ok && data.length > 0 ? data : jpeg;
}

// The frame handler's input, normalised to packed BGRA. A camera that cannot
// deliver 32BGRA hands back its native 420v (two planar Y and CbCr buffers)
// instead, and every converter below takes one format, so the conversion
// happens once, here. vImage, not VTImageRotation or a pixel transfer
// session: those need iOS 16 and the app deploys to 15, and a 420v frame that
// silently becomes nothing would be a camera that opens and never produces.
static NSMutableData *video_frame_to_bgra(CVPixelBufferRef pixelBuffer) {
    int width = (int) CVPixelBufferGetWidth(pixelBuffer);
    int height = (int) CVPixelBufferGetHeight(pixelBuffer);
    OSType source = CVPixelBufferGetPixelFormatType(pixelBuffer);
    if (source == kCVPixelFormatType_32BGRA)
        return nil;   // already BGRA: the caller uses the buffer directly
    if (source != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
            source != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        return nil;
    if (CVPixelBufferGetPlaneCount(pixelBuffer) < 2)
        return nil;

    const uint8_t *luma = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
    const uint8_t *chroma = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);
    size_t lumaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
    size_t chromaStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
    if (luma == NULL || chroma == NULL)
        return nil;

    size_t dstStride = (size_t) width * 4;
    NSMutableData *result = [NSMutableData dataWithLength:dstStride * (size_t) height];
    if (result == nil)
        return nil;

    vImage_Buffer yBuf = {.data = (void *) luma, .height = (vImagePixelCount) height,
                          .width = (vImagePixelCount) width, .rowBytes = lumaStride};
    vImage_Buffer cBuf = {.data = (void *) chroma, .height = (vImagePixelCount) (height / 2),
                          .width = (vImagePixelCount) (width / 2), .rowBytes = chromaStride};
    vImage_Buffer dst = {.data = result.mutableBytes, .height = (vImagePixelCount) height,
                         .width = (vImagePixelCount) width, .rowBytes = dstStride};
    // BT.601, which is the matrix the device reports through
    // V4L2_YCBCR_ENC_601, built for the range the camera delivered.
    vImage_YpCbCrToARGB info;
    const vImage_YpCbCrPixelRange videoRange = {16, 128, 235, 240, 235, 240, 255, 0};
    const vImage_YpCbCrPixelRange fullRange = {0, 128, 255, 255, 255, 255, 255, 0};
    vImageConvert_YpCbCrToARGB_GenerateConversion(kvImage_YpCbCrToARGBMatrix_ITU_R_601_4,
            source == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? &fullRange : &videoRange,
            &info, kvImage420Yp8_CbCr8, kvImageARGB8888, kvImageNoFlags);
    const uint8_t permuteBGRA[4] = {3, 2, 1, 0};   // ARGB -> BGRA
    vImage_Error err = vImageConvert_420Yp8_CbCr8ToARGB8888(&yBuf, &cBuf, &dst, &info,
            permuteBGRA, 0xff, kvImageNoFlags);
    return err == kvImageNoError ? result : nil;
}

// ---- the per-fd state -------------------------------------------------------

typedef struct {
    bool queued;      // QBUF done: the driver may fill it
    bool filled;      // filled and waiting for DQBUF
    bool filling;     // a frame is being written into it right now
    uint32_t bytesused;
    uint32_t sequence;
    struct timespec timestamp;
} video_buffer_state;

@interface CameraDeviceFile : NSObject <CameraCaptureListener> {
    lock_t _lock;
    cond_t _frameReady;
    cond_t _readReady;

    int _hostFD;
    size_t _sizeimage;
    size_t _stride;
    video_buffer_state *_buffers;

    BOOL _streaming;
    BOOL _error;
    uint32_t _sequence;
    uint64_t _dropped;

    // The next whole frame for read(), consumed only by a read that is big
    // enough for it: a JPEG split across two read() calls is not a JPEG, and
    // ffmpeg's v4l2 demuxer takes one read as one packet.
    NSData *_readFrame;
    NSMutableData *_scratch;

    // Still-photo mode: the node's size is served by AVCapturePhotoOutput,
    // one capture per buffer, instead of by the video stream. _photoPending
    // keeps at most one capture in flight; _photoGeneration drops a photo
    // that arrives after S_FMT or STREAMOFF changed what it was for.
    BOOL _photoMode;
    BOOL _photoPending;
    BOOL _photoAllowed;
    BOOL _photoForRead;
    BOOL _rotationAtConfigure;
    uint64_t _photoGeneration;
    dispatch_queue_t _photoQueue;
}

@property (nonatomic, assign) struct fd *guestFD;
@property (nonatomic, assign) uint32_t bufferCount;
@property (nonatomic, assign) CameraCapturePosition position;
@property (nonatomic, assign) uint32_t pixelFormat;
@property (nonatomic, assign) int width;
@property (nonatomic, assign) int height;
@property (nonatomic, assign) double frameRate;

- (int)attach;
- (void)detach;

- (int)configureWidth:(int)width height:(int)height
           pixelFormat:(uint32_t)pixelFormat
              outWidth:(int *)outWidth outHeight:(int *)outHeight;
- (size_t)sizeImage;
- (size_t)bufferStride;

- (int)requestBuffers:(uint32_t)count memory:(uint32_t)memory;
- (int)queryBuffer:(struct aok_v4l2_buffer *)buffer;
- (int)queueBuffer:(const struct aok_v4l2_buffer *)buffer;
- (int)dequeueBuffer:(struct aok_v4l2_buffer *)buffer
         nonBlocking:(BOOL)nonBlocking;
- (BOOL)holdsGuestFD:(struct fd *)fd;
- (void)forgetGuestFD:(struct fd *)fd;
- (uint32_t)buffersGranted;
- (uint64_t)droppedFrames;
- (int)startStreaming;
- (int)stopStreaming;

- (int)mapOffset:(off_t)offset intoMem:(struct mem *)mem
            page:(page_t)start pages:(pages_t)pages
            prot:(int)prot flags:(int)flags;

- (ssize_t)readInto:(void *)buffer size:(size_t)size
        nonBlocking:(BOOL)nonBlocking;
- (int)pollMask;

- (void)requestPhotoIfNeeded;
- (void)beginPhotoCapture;
- (void)photoFinished:(NSData *)jpeg error:(int)error generation:(uint64_t)generation;
@end

@implementation CameraDeviceFile

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        lock_init(&_lock, "camera_device\0");
        cond_init(&_frameReady);
        cond_init(&_readReady);
        _hostFD = -1;
        _photoQueue = dispatch_queue_create("aok.camera.photo", DISPATCH_QUEUE_SERIAL);
        // NV12 is the node's default, and the camera's own format: S_FMT
        // answers from this until the guest asks for something else.
        _pixelFormat = V4L2_PIX_FMT_NV12;
        _width = VIDEO_DEFAULT_WIDTH;
        _height = VIDEO_DEFAULT_HEIGHT;
        _frameRate = VIDEO_DEFAULT_FPS;
    }
    return self;
}

- (void)dealloc {
    [self freeBuffers];
    cond_destroy(&_frameReady);
    cond_destroy(&_readReady);
}

- (void)freeBuffers {
    if (_hostFD >= 0) {
        close(_hostFD);
        _hostFD = -1;
    }
    free(_buffers);
    _buffers = NULL;
    self.bufferCount = 0;
    // A photo in flight was for these buffers; its completion must not fill
    // one of the next set.
    _photoGeneration++;
    _photoPending = NO;
}

- (int)attach {
    if (!video_node_exists(self.position))
        return _ENODEV;
    // The size a fresh node starts at: the user's Default Resolution setting if
    // one is stored, else 640x480. Until now this was bypassed entirely -- the
    // node always opened at the constant and only a guest's S_FMT moved it,
    // which made the setting do nothing. A program that asks for its own size
    // still overrules this immediately.
    CGSize preferred = [CameraCapture guestDefaultSize];
    if (preferred.width > 0 && preferred.height > 0) {
        self.width = (int) preferred.width;
        self.height = (int) preferred.height;
    }
    int err = [CameraCapture.sharedCapture startWithPosition:self.position
                                                     width:self.width
                                                    height:self.height
                                                 frameRate:self.frameRate
                                                  listener:self];
    if (err < 0)
        return err;
    // Adopt what the camera actually chose; the first S_FMT or G_FMT must
    // answer from that, not from the request.
    self.width = CameraCapture.sharedCapture.width;
    self.height = CameraCapture.sharedCapture.height;
    self.frameRate = CameraCapture.sharedCapture.frameRate;
    // attach() configures the video pipeline (a fresh node is NV12), so the
    // first MJPEG S_FMT is not "unchanged" and gets to choose the still path.
    lock(&_lock, 0);
    _photoMode = NO;
    _photoAllowed = NO;
    _rotationAtConfigure = [CameraCapture guestRotationEnabled];
    unlock(&_lock);
    return 0;
}

- (void)detach {
    [CameraCapture.sharedCapture releaseCapture:self];
}

// Accessors for the C-side helpers, which are not the class and may not touch
// its ivars directly.
- (BOOL)holdsGuestFD:(struct fd *)fd {
    // fd->data is read here without the lock on the descriptor's side: the
    // only writer is close(), which clears it, so a reader that is inside the
    // lock sees the clear and one that is not yet does not depend on it.
    return self.guestFD == fd && fd->data != NULL;
}

- (void)forgetGuestFD:(struct fd *)fd {
    lock(&_lock, 0);
    if (self.guestFD == fd)
        self.guestFD = NULL;
    unlock(&_lock);
}

- (uint32_t)buffersGranted {
    lock(&_lock, 0);
    uint32_t count = _hostFD >= 0 ? self.bufferCount : 0;
    unlock(&_lock);
    return count;
}

- (uint64_t)droppedFrames {
    lock(&_lock, 0);
    uint64_t dropped = _dropped;
    unlock(&_lock);
    return dropped;
}

#pragma mark - Geometry

- (size_t)sizeImage {
    size_t pixels = (size_t) self.width * (size_t) self.height;
    switch (self.pixelFormat) {
        case V4L2_PIX_FMT_NV12:
            return pixels * 3 / 2;
        case V4L2_PIX_FMT_YUYV:
            return pixels * 2;
        case V4L2_PIX_FMT_MJPEG:
        default:
            // A JPEG's upper bound is the raw 4:2:0 size plus headers; 2
            // bytes per pixel is the bound ffmpeg itself assumes for V4L2.
            return pixels * 2;
    }
}

- (size_t)bufferStride {
    // A multiple of the HOST page, not the guest's: host_fd_mmap aligns a
    // mapping's offset down to a host page and carries the slack as a
    // correction, which is right for one mapping but wrong for two mappings
    // of one file that share a host page -- both would own it, and that is the
    // invariant emu/memory.h relies on. A 640x480 MJPEG frame is 614400 bytes,
    // a whole number of 4 KiB pages and not of 16 KiB ones, so rounding to the
    // guest page alone put buffer 1 half way into the host page buffer 0 ends
    // on.
    size_t size = [self sizeImage];
    size_t page = real_page_size;
    if (page < (size_t) PAGE_SIZE)
        page = (size_t) PAGE_SIZE;
    return (size + page - 1) / page * page;
}

- (size_t)bytesPerLine {
    switch (self.pixelFormat) {
        case V4L2_PIX_FMT_NV12:
            return (size_t) self.width;
        case V4L2_PIX_FMT_YUYV:
            return (size_t) self.width * 2;
        default:
            return 0;
    }
}

- (int)configureWidth:(int)width height:(int)height
           pixelFormat:(uint32_t)pixelFormat
              outWidth:(int *)outWidth outHeight:(int *)outHeight {
    if (!video_pixel_format_supported(pixelFormat))
        return _EINVAL;
    // The width and height are a request, not a constraint: every size inside
    // what a sensor could plausibly do is negotiated down to the nearest mode
    // the camera produces, including odd ones and ones no sensor has. That is
    // what the uAPI means by "the driver may adjust the format", and it is what
    // v4l2-compliance checks (S_FMT at 1x1 and at 0x4000 must both succeed).
    // Refusing a size instead is how this node failed that test.

    // A still needs a format that can carry a JPEG. The app's switch makes
    // that opt-in, because the still pipeline produces one photo per capture
    // rather than a 30 fps stream, and the same size is also a video size.
    BOOL rotate = [CameraCapture guestRotationEnabled];
    BOOL includePhoto = (pixelFormat == V4L2_PIX_FMT_MJPEG &&
                         [CameraCapture guestStillPhotoEnabled]);

    lock(&_lock, 0);
    if (_streaming) {
        unlock(&_lock);
        return _EBUSY;
    }
    BOOL unchanged = (width == self.width && height == self.height &&
                      pixelFormat == self.pixelFormat &&
                      includePhoto == _photoAllowed &&
                      rotate == _rotationAtConfigure);
    unlock(&_lock);

    int actualWidth = width, actualHeight = height;
    if (!unchanged) {
        int err = [CameraCapture.sharedCapture reconfigureWidth:width
                                                         height:height
                                                 includingPhoto:includePhoto
                                                       outWidth:&actualWidth
                                                      outHeight:&actualHeight];
        if (err < 0)
            return err;
    }
    BOOL photo;
    if (unchanged) {
        lock(&_lock, 0);
        photo = _photoMode;
        unlock(&_lock);
    } else {
        photo = [CameraCapture.sharedCapture photoMode];
    }

    lock(&_lock, 0);
    self.width = actualWidth;
    self.height = actualHeight;
    self.pixelFormat = pixelFormat;
    _photoMode = photo;
    _photoAllowed = includePhoto;
    _rotationAtConfigure = rotate;
    // Anything already in flight was for the old geometry.
    _photoGeneration++;
    _photoPending = NO;
    // V4L2 frees the buffers when the format changes; the guest has to
    // REQBUFS again, and its old mappings stop being the device's.
    [self freeBuffers];
    _readFrame = nil;
    // V4L2 drops the stream on an S_FMT too: a buffer table that no longer
    // exists cannot be streaming.
    _streaming = NO;
    notify(&_frameReady);
    unlock(&_lock);

    if (outWidth != NULL)
        *outWidth = actualWidth;
    if (outHeight != NULL)
        *outHeight = actualHeight;
    return 0;
}

#pragma mark - Buffers

- (int)requestBuffers:(uint32_t)count memory:(uint32_t)memory {
    if (memory != V4L2_MEMORY_MMAP)
        return _EINVAL;   // USERPTR and DMABUF are not offered

    lock(&_lock, 0);
    if (_streaming) {
        unlock(&_lock);
        return _EBUSY;
    }
    [self freeBuffers];
    if (count == 0) {
        unlock(&_lock);
        return 0;
    }
    if (count > VIDEO_MAX_BUFFERS)
        count = VIDEO_MAX_BUFFERS;

    int hostFD = host_unlinked_tmpfd();
    if (hostFD < 0) {
        unlock(&_lock);
        return hostFD;
    }
    size_t sizeimage = [self sizeImage];
    size_t stride = [self bufferStride];
    if (ftruncate(hostFD, (off_t) (stride * count)) != 0) {
        close(hostFD);
        unlock(&_lock);
        return _ENOSPC;
    }
    video_buffer_state *buffers = calloc(count, sizeof(*buffers));
    if (buffers == NULL) {
        close(hostFD);
        unlock(&_lock);
        return _ENOMEM;
    }
    _hostFD = hostFD;
    _buffers = buffers;
    self.bufferCount = count;
    _sizeimage = sizeimage;
    _stride = stride;
    _sequence = 0;
    _dropped = 0;
    unlock(&_lock);
    return 0;
}

- (int)queryBuffer:(struct aok_v4l2_buffer *)buffer {
    lock(&_lock, 0);
    if (_hostFD < 0 || buffer->index >= self.bufferCount) {
        unlock(&_lock);
        return _EINVAL;
    }
    buffer->bytesused = 0;
    buffer->flags = V4L2_BUF_FLAG_MAPPED | V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC;
    buffer->field = V4L2_FIELD_NONE;
    buffer->memory = V4L2_MEMORY_MMAP;
    buffer->offset = (uint64_t) buffer->index * _stride;
    buffer->length = (uint32_t) _sizeimage;
    unlock(&_lock);
    return 0;
}

- (int)queueBuffer:(const struct aok_v4l2_buffer *)buffer {
    lock(&_lock, 0);
    if (_hostFD < 0 || buffer->index >= self.bufferCount || buffer->memory != V4L2_MEMORY_MMAP) {
        unlock(&_lock);
        return _EINVAL;
    }
    video_buffer_state *state = &_buffers[buffer->index];
    if (state->queued || state->filling) {
        unlock(&_lock);
        return _EINVAL;
    }
    state->queued = YES;
    state->filled = NO;
    state->bytesused = 0;
    unlock(&_lock);
    // In still mode a queued buffer is the request for the next photo.
    [self requestPhotoIfNeeded];
    return 0;
}

- (int)dequeueBuffer:(struct aok_v4l2_buffer *)buffer nonBlocking:(BOOL)nonBlocking {
    for (;;) {
        lock(&_lock, 0);
        if (_error) {
            unlock(&_lock);
            return _EIO;
        }
        if (!_streaming) {
            unlock(&_lock);
            return _EINVAL;
        }
        int found = -1;
        for (uint32_t i = 0; i < self.bufferCount; i++) {
            if (_buffers[i].filled) {
                found = (int) i;
                break;
            }
        }
        if (found >= 0) {
            video_buffer_state *state = &_buffers[found];
            buffer->index = (uint32_t) found;
            buffer->type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
            buffer->bytesused = state->bytesused;
            buffer->flags = V4L2_BUF_FLAG_DONE | V4L2_BUF_FLAG_KEYFRAME |
                            V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC;
            buffer->field = V4L2_FIELD_NONE;
            buffer->sequence = state->sequence;
            buffer->memory = V4L2_MEMORY_MMAP;
            buffer->offset = (uint64_t) found * _stride;
            buffer->length = (uint32_t) _sizeimage;
            buffer->timestamp_sec = (uint64_t) state->timestamp.tv_sec;
            buffer->timestamp_usec = (uint64_t) (state->timestamp.tv_nsec / 1000);
            state->filled = NO;
            state->queued = NO;
            state->bytesused = 0;
            unlock(&_lock);
            // One still per buffer: the next capture starts only once the
            // guest has taken this one, so a still node cannot run ahead of
            // its reader and fill every buffer with the same scene.
            [self requestPhotoIfNeeded];
            return 0;
        }
        if (nonBlocking) {
            unlock(&_lock);
            return _EAGAIN;
        }
        // The capture queue wakes this with a frame, or with the session's
        // stop. wait_for releases the lock, so frames land meanwhile.
        int err = wait_for(&_frameReady, &_lock, NULL);
        unlock(&_lock);
        if (err < 0)
            return err;
    }
}

- (int)startStreaming {
    lock(&_lock, 0);
    if (_hostFD < 0 || self.bufferCount == 0) {
        unlock(&_lock);
        return _EINVAL;
    }
    // STREAMON is idempotent in V4L2: "already streaming" is success, not
    // EBUSY, and re-entering the setup below would abandon the still that is
    // in flight.
    if (!_streaming) {
        // Anything captured for a read() no longer has a reader.
        _photoGeneration++;
        _photoPending = NO;
        _streaming = YES;
        _error = NO;
    }
    unlock(&_lock);

    // The session may have been interrupted by the app going to the
    // background; STREAMON is where a guest asks for frames again.
    if (!CameraCapture.sharedCapture.isRunning) {
        int err = [CameraCapture.sharedCapture resume];
        if (err < 0)
            return err;
    }
    // A still node produces nothing until asked, so STREAMON with a buffer
    // already queued asks now rather than waiting for a QBUF that may not
    // come.
    [self requestPhotoIfNeeded];
    return 0;
}

- (int)stopStreaming {
    lock(&_lock, 0);
    _streaming = NO;
    // A capture in flight belongs to the stream that just ended.
    _photoGeneration++;
    _photoPending = NO;
    for (uint32_t i = 0; i < self.bufferCount; i++) {
        _buffers[i].queued = NO;
        _buffers[i].filled = NO;
        _buffers[i].bytesused = 0;
    }
    notify(&_frameReady);
    unlock(&_lock);
    return 0;
}

- (int)mapOffset:(off_t)offset intoMem:(struct mem *)mem
            page:(page_t)start pages:(pages_t)pages
            prot:(int)prot flags:(int)flags {
    lock(&_lock, 0);
    if (_hostFD < 0 || offset < 0 || _stride == 0 ||
            (uint64_t) offset % _stride != 0 ||
            (uint64_t) offset / _stride >= self.bufferCount) {
        unlock(&_lock);
        return _EINVAL;
    }
    // PROT_WRITE is honoured. A V4L2 client maps capture buffers
    // PROT_READ|PROT_WRITE by default -- ffmpeg does it unconditionally -- so
    // refusing it shuts out every ordinary caller. The pages are a host temp
    // file the device writes into, and a guest that scribbles on its own
    // mapped frame scribbles on its own frame: the next DQBUF replaces what it
    // wrote, exactly as on a real driver.
    int hostFD = _hostFD;
    unlock(&_lock);
    // The host file outlives this call: the guest's mapping holds a reference
    // of its own, which is why REQBUFS can close the descriptor and the frames
    // stay visible to whoever mapped them. close() unmaps whatever the guest
    // still has mapped (kernel/mmap.c), so the host file is free then.
    return host_fd_mmap(hostFD, mem, start, pages, offset, prot, flags);
}


#pragma mark - Still photos

// Starts a capture when the node is in still mode, something wants a frame,
// and no capture is in flight. One outstanding capture keeps this a still
// device: a 12 MP photo takes long enough that a queue of them would be a
// backlog of stale scenes.
- (void)requestPhotoIfNeeded {
    BOOL need = NO;
    BOOL forRead = NO;
    lock(&_lock, 0);
    if (_photoMode && !_photoPending && !_error) {
        if (_streaming && _hostFD >= 0) {
            for (uint32_t i = 0; i < self.bufferCount; i++) {
                if (_buffers[i].queued && !_buffers[i].filled && !_buffers[i].filling) {
                    need = YES;
                    break;
                }
            }
        } else {
            // read() has no buffer table; the photo goes to _readFrame.
            need = (_readFrame == nil);
            forRead = need;
        }
        if (need) {
            _photoPending = YES;
            _photoForRead = forRead;
        }
    }
    unlock(&_lock);
    if (need)
        [self beginPhotoCapture];
}

- (void)beginPhotoCapture {
    // A retry can outlive the request: S_FMT, STREAMOFF or close clears the
    // pending flag, and there is nothing left to take the picture for.
    lock(&_lock, 0);
    BOOL live = _photoPending && _photoMode;
    unlock(&_lock);
    if (!live)
        return;

    // The photo pipeline runs its own focus and exposure, but the sensor's
    // loops are still converging after a fresh S_FMT. Wait on the same gate
    // the video path uses; its ceiling means this always ends.
    if (![CameraCapture.sharedCapture framesSettled]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kCameraPhotoSettleRetryNanoseconds),
                       _photoQueue, ^{
            [self beginPhotoCapture];
        });
        return;
    }

    uint64_t generation;
    lock(&_lock, 0);
    generation = _photoGeneration;
    unlock(&_lock);

    int err = [CameraCapture.sharedCapture capturePhotoWithCompletion:
        ^(NSData *jpeg, int error) {
            [self photoFinished:jpeg error:error generation:generation];
        }];
    if (err < 0) {
        lock(&_lock, 0);
        if (generation == _photoGeneration) {
            _photoPending = NO;
            _dropped++;
        }
        unlock(&_lock);
    }
}

- (void)photoFinished:(NSData *)jpeg error:(int)error generation:(uint64_t)generation {
    BOOL wake = NO;
    lock(&_lock, 0);
    // S_FMT or STREAMOFF happened while the sensor was working: this picture
    // is of a geometry the guest no longer has, and its pending flag now
    // belongs to a later request.
    if (generation != _photoGeneration) {
        unlock(&_lock);
        return;
    }
    _photoPending = NO;
    if (error < 0 || jpeg == nil) {
        _dropped++;
        unlock(&_lock);
        return;
    }
    // The still arrives with the rotation expressed as an EXIF tag. Bake it into
    // the pixels so the coded size is the node's own geometry, which is what a
    // V4L2 consumer sized its buffers for. Outside the lock: this is a 12 MP
    // decode and encode, and a frame arriving meanwhile must not wait on it.
    unlock(&_lock);
    jpeg = video_jpeg_upright(jpeg);
    lock(&_lock, 0);
    if (!_photoForRead) {
        if (!_streaming || _hostFD < 0) {
            // STREAMOFF while the sensor was working.
            _dropped++;
            unlock(&_lock);
            return;
        }
        int found = -1;
        for (uint32_t i = 0; i < self.bufferCount; i++) {
            if (_buffers[i].queued && !_buffers[i].filled && !_buffers[i].filling) {
                found = (int) i;
                break;
            }
        }
        if (found < 0) {
            _dropped++;
        } else {
            video_buffer_state *state = &_buffers[found];
            size_t frameLength = jpeg.length;
            if (frameLength > _sizeimage)
                frameLength = _sizeimage;
            ssize_t wrote = pwrite(_hostFD, jpeg.bytes, frameLength,
                                   (off_t) found * (off_t) _stride);
            if (wrote != (ssize_t) frameLength) {
                _dropped++;
            } else {
                state->bytesused = (uint32_t) frameLength;
                state->sequence = _sequence++;
                clock_gettime(CLOCK_MONOTONIC, &state->timestamp);
                state->filled = YES;
                notify(&_frameReady);
                wake = YES;
            }
        }
    } else if (_readFrame == nil) {
        if (_streaming) {
            // The node moved to buffer streaming while the write() photo was
            // being taken; this frame has no reader.
            _dropped++;
            unlock(&_lock);
            return;
        }
        _readFrame = jpeg;
        notify(&_readReady);
        wake = YES;
    } else {
        // A reader that has not taken the previous frame keeps it; this one
        // is the frame after it, as the video path treats a backlog.
        _dropped++;
    }
    unlock(&_lock);
    if (wake && self.guestFD != NULL)
        poll_wakeup(self.guestFD, POLL_READ);
}

#pragma mark - read()

- (ssize_t)readInto:(void *)buffer size:(size_t)size nonBlocking:(BOOL)nonBlocking {
    if (size == 0)
        return 0;
    for (;;) {
        // A still node has nothing waiting unless it was asked; read() is the
        // ask. In video mode this does nothing.
        [self requestPhotoIfNeeded];
        lock(&_lock, 0);
        if (_error) {
            unlock(&_lock);
            return _EIO;
        }
        if (self.pixelFormat != V4L2_PIX_FMT_MJPEG) {
            unlock(&_lock);
            // read() is the MJPEG path; NV12 and YUYV need buffers and
            // STREAMON. That is what the documentation promises.
            return _EINVAL;
        }
        if (_readFrame != nil) {
            // Whole frames only, and in order: the frame is handed over only
            // to a read with room for all of it. One too small gets _E2BIG --
            // the same answer Linux's compression-free capture drivers give
            // for a buffer smaller than the frame -- and the frame stays for
            // the read that has room.
            NSUInteger frameLength = _readFrame.length;
            if (size < frameLength) {
                unlock(&_lock);
                return _E2BIG;
            }
            NSData *frame = _readFrame;
            _readFrame = nil;
            unlock(&_lock);
            memcpy(buffer, frame.bytes, frameLength);
            return (ssize_t) frameLength;
        }
        if (nonBlocking) {
            unlock(&_lock);
            return _EAGAIN;
        }
        int err = wait_for(&_readReady, &_lock, NULL);
        unlock(&_lock);
        if (err < 0)
            return err;
    }
}

- (int)pollMask {
    int mask = 0;
    lock(&_lock, 0);
    if (_error) {
        mask = POLL_READ | POLL_ERR;
    } else if (_readFrame != nil) {
        mask |= POLL_READ;
    } else if (_streaming) {
        for (uint32_t i = 0; i < self.bufferCount; i++) {
            if (_buffers[i].filled) {
                mask |= POLL_READ;
                break;
            }
        }
    }
    unlock(&_lock);
    return mask;
}

#pragma mark - Frames

- (void)cameraCapture:(CameraCapture *)capture
    didProducePixelBuffer:(CVPixelBufferRef)pixelBuffer {
    (void) capture;
    int width = (int) CVPixelBufferGetWidth(pixelBuffer);
    int height = (int) CVPixelBufferGetHeight(pixelBuffer);
    if (width <= 0 || height <= 0)
        return;
    // In still mode the video stream is only the photo pipeline's live view:
    // the frame the guest gets comes from -capturePhotoWithCompletion:. Not
    // counted as dropped -- nothing the guest asked for was lost.
    BOOL photoMode;
    lock(&_lock, 0);
    photoMode = _photoMode;
    unlock(&_lock);
    if (photoMode)
        return;
    if (CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
        return;
    // What the converters below take: the buffer's own bytes when it is BGRA
    // (the usual case), or a converted copy when the camera delivered its
    // native 420v instead.
    NSMutableData *normalised = video_frame_to_bgra(pixelBuffer);
    const uint8_t *base = normalised != nil ? normalised.bytes
                                            : CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t srcStride = normalised != nil ? normalised.length / (size_t) height
                                         : CVPixelBufferGetBytesPerRow(pixelBuffer);
    if (base == NULL) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        return;
    }

    uint32_t format;
    int expectedWidth, expectedHeight;
    BOOL streaming, error;
    lock(&_lock, 0);
    format = self.pixelFormat;
    expectedWidth = self.width;
    expectedHeight = self.height;
    streaming = _streaming;
    error = _error;
    unlock(&_lock);

    // The rotate setting is read once per frame so a Settings change takes
    // effect on the next frame rather than needing the node reopened.
    BOOL rotate = [CameraCapture guestRotationEnabled];

    // A frame in flight while S_FMT reconfigures is not the size the guest
    // asked for; dropping it is what a driver does with a stale buffer. It is
    // counted: a stream that never yields is either a camera producing nothing
    // or one producing sizes this device refuses, and from the guest those
    // are identical.
    //
    // With rotation on the camera's frame is the node's turned upright, so the
    // pixel buffer legitimately arrives with the node's axes swapped.
    BOOL rightSize =
        (width == expectedWidth && height == expectedHeight) ||
        (rotate && width == expectedHeight && height == expectedWidth);
    if (error || !rightSize) {
        lock(&_lock, 0);
        _dropped++;
        unlock(&_lock);
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        return;
    }

    // The sensor's first frames are not focused, exposed or white balanced
    // yet. A live view hides that; a still capture does not, because read() and
    // ffmpeg's -frames:v 1 are given exactly one frame and it is the first one.
    // Those frames are withheld rather than delivered, so the one frame a
    // still capture gets is a photograph instead of the sensor warming up. Not
    // counted as dropped: nothing was lost, the camera had nothing to give yet.
    // Bounded by CameraCapture's warm-up ceiling.
    if (![CameraCapture.sharedCapture framesSettled]) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        return;
    }

    NSData *jpeg = nil;
    NSMutableData *scratch = nil;
    size_t length = 0;
    NSMutableData *rotated = nil;
    if (rotate) {
        // One BGRA copy, rotated, that every format below converts from. The
        // canvas is the node's own size -- the camera's frame turned upright --
        // so a format that is the exact swap maps 1:1: no scaling, no margins,
        // and none of the page cut off.
        int nodeWidth = expectedWidth;
        int nodeHeight = expectedHeight;
        size_t dstStride = (size_t) nodeWidth * 4;
        rotated = [NSMutableData dataWithLength:dstStride * (size_t) nodeHeight];
        if (rotated == nil) {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
            return;
        }
        // srcStride is the source's row length in both cases: the locked
        // CVPixelBuffer's own when it is BGRA, the normalised copy's when not.
        video_rotate_bgra(base, srcStride, width, height,
                          rotated.mutableBytes, dstStride,
                          nodeWidth, nodeHeight);
        base = rotated.bytes;
        srcStride = dstStride;
        // Everything below encodes the canvas, not the camera's frame.
        width = nodeWidth;
        height = nodeHeight;
    }
    if (format == V4L2_PIX_FMT_MJPEG) {
        jpeg = video_bgra_to_jpeg(base, srcStride, width, height);
        if (jpeg == nil) {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
            return;
        }
    } else {
        size_t needed = format == V4L2_PIX_FMT_NV12
            ? (size_t) width * height * 3 / 2
            : (size_t) width * height * 2;
        if (_scratch == nil || _scratch.length < needed)
            _scratch = [NSMutableData dataWithLength:needed];
        if (format == V4L2_PIX_FMT_NV12)
            video_bgra_to_nv12(base, srcStride, width, height, _scratch.mutableBytes);
        else
            video_bgra_to_yuyv(base, srcStride, width, height, _scratch.mutableBytes);
        scratch = _scratch;
        length = needed;
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

    BOOL wake = NO;
    lock(&_lock, 0);
    if (!_error) {
        if (streaming && _hostFD >= 0) {
            int found = -1;
            for (uint32_t i = 0; i < self.bufferCount; i++) {
                if (_buffers[i].queued && !_buffers[i].filled && !_buffers[i].filling) {
                    found = (int) i;
                    break;
                }
            }
            if (found < 0) {
                _dropped++;
            } else {
                video_buffer_state *state = &_buffers[found];
                const void *bytes = jpeg != nil ? jpeg.bytes : scratch.bytes;
                size_t frameLength = jpeg != nil ? jpeg.length : length;
                if (frameLength > _sizeimage)
                    frameLength = _sizeimage;
                // pwrite under the lock: the descriptor must not be closed by
                // REQBUFS/close while this frame is going into it.
                ssize_t wrote = pwrite(_hostFD, bytes, frameLength,
                                       (off_t) found * (off_t) _stride);
                if (wrote != (ssize_t) frameLength) {
                    _dropped++;
                } else {
                    state->bytesused = (uint32_t) frameLength;
                    state->sequence = _sequence++;
                    clock_gettime(CLOCK_MONOTONIC, &state->timestamp);
                    state->filled = YES;
                    notify(&_frameReady);
                    wake = YES;
                }
            }
        } else if (format == V4L2_PIX_FMT_MJPEG && jpeg != nil) {
            // One frame of backlog: a reader that fell behind gets the frame
            // after it, not a queue of them, and the count says how many it
            // missed. A read that has not taken the frame yet keeps it.
            if (_readFrame != nil)
                _dropped++;
            _readFrame = jpeg;
            notify(&_readReady);
            wake = YES;
        } else {
            _dropped++;
        }
    }
    unlock(&_lock);

    // The contract poll_wakeup has: no core lock held, and a poller that wakes
    // re-reads the state under its own.
    if (wake && self.guestFD != NULL)
        poll_wakeup(self.guestFD, POLL_READ);
}

- (void)cameraCaptureDidStop:(CameraCapture *)capture {
    (void) capture;
    lock(&_lock, 0);
    _error = YES;
    _streaming = NO;
    notify(&_frameReady);
    notify(&_readReady);
    unlock(&_lock);
    if (self.guestFD != NULL)
        poll_wakeup(self.guestFD, POLL_READ | POLL_ERR);
}

- (void)cameraCaptureDidStart:(CameraCapture *)capture {
    (void) capture;
    lock(&_lock, 0);
    _error = NO;
    notify(&_frameReady);
    notify(&_readReady);
    unlock(&_lock);
}

@end

static int video_open(int major, int minor, struct fd *fd) {
    (void) major;
    CameraCapturePosition position;
    if (minor == DEV_VIDEO_MINOR)
        position = CameraCapturePositionBack;
    else if (minor == DEV_VIDEO_FRONT_MINOR)
        position = CameraCapturePositionFront;
    else
        return _ENODEV;
    if (!video_node_exists(position))
        return _ENODEV;

    CameraDeviceFile *file = [CameraDeviceFile new];
    if (file == nil)
        return _ENOMEM;
    file.guestFD = fd;
    file.position = position;
    int err = [file attach];
    if (err < 0) {
        file.guestFD = NULL;
        return err;
    }
    fd->data = (void *) CFBridgingRetain(file);
    return 0;
}

// The fd's file object, pinned for the caller. A sibling thread blocked in
// ->read on this very descriptor can be inside the object when another thread
// closes it, and close() clears fd->data; CFRetain-bridging under the object's
// own lock and re-reading fd->data there is what orders the two. NULL when
// close won first: the caller's read then sees _EIO, which is what a read
// racing a close on the same description gets.
static CameraDeviceFile *video_file_for(struct fd *fd) {
    CameraDeviceFile *file = (__bridge CameraDeviceFile *) fd->data;
    if (file == nil)
        return nil;
    CFTypeRef pinned = CFBridgingRetain(file);
    if ([file holdsGuestFD:fd] == NO) {
        CFBridgingRelease(pinned);
        return nil;
    }
    return file;   // the caller releases with CFBridgingRelease((__bridge CFTypeRef) file)
}

static int video_close(struct fd *fd) {
    void *retained = fd->data;
    if (retained == NULL)
        return 0;
    CameraDeviceFile *file = (__bridge CameraDeviceFile *) retained;
    // fd->data is cleared before the device is torn down, so a frame still
    // arriving from the capture queue cannot poll_wakeup a descriptor that is
    // no longer this device's, and a sibling read that has not yet taken its
    // reference fails instead of starting from a cleared pointer.
    [file forgetGuestFD:fd];
    fd->data = NULL;
    [file detach];
    CFBridgingRelease(retained);
    return 0;
}

static ssize_t video_read(struct fd *fd, void *buf, size_t bufsize) {
    CameraDeviceFile *file = video_file_for(fd);
    if (file == nil)
        return _EIO;
    ssize_t ret = [file readInto:buf size:bufsize nonBlocking:(fd->flags & O_NONBLOCK_) != 0];
    CFBridgingRelease((__bridge CFTypeRef) file);
    return ret;
}

static int video_poll(struct fd *fd) {
    CameraDeviceFile *file = video_file_for(fd);
    if (file == nil)
        return POLL_ERR;
    int mask = [file pollMask];
    CFBridgingRelease((__bridge CFTypeRef) file);
    return mask;
}

static int video_mmap(struct fd *fd, struct mem *mem, page_t start, pages_t pages,
                      off_t offset, int prot, int flags) {
    CameraDeviceFile *file = video_file_for(fd);
    if (file == nil)
        return _EBADF;
    int err = [file mapOffset:offset intoMem:mem page:start pages:pages prot:prot flags:flags];
    CFBridgingRelease((__bridge CFTypeRef) file);
    return err;
}

// The ioctl commands this device answers. The command number carries a
// direction and a size as well as the NR, and both have to make sense: a
// request whose direction is not the one the handler takes, or whose size is
// smaller than the struct it reads, is ENOTTY. v4l2-compliance probes exactly
// those (_IOC(_IOC_READ, 'V', 0, 0x3fff) and friends), so a handler that only
// looks at the NR answers requests no driver would.
//
// The size is a MINIMUM, not an equality, but only up to the largest struct in
// the uAPI. A caller built against a different header may pass a slightly
// larger struct than this build knows, and the driver reads the prefix it does
// know -- demanding an exact size refused an ordinary REQBUFS whose header
// carried one more reserved field. A request far larger than any v4l2 struct is
// not one of these ioctls at all, and v4l2-compliance probes exactly that with
// _IOC(_IOC_READ|_IOC_WRITE, 'V', 0, 0x3fff). The minimum is per ABI because
// struct v4l2_format (its union holds v4l2_window) and struct v4l2_buffer
// (timeval plus a pointer-sized union) carry a pointer/long; everything else is
// u32 fields and is the same on i386.
#define VIDEO_IOCTL_MAX_SIZE 4096
struct video_ioctl_entry {
    unsigned nr;
    unsigned dir;
    ssize_t min64;
    ssize_t min32;
};

static const struct video_ioctl_entry video_ioctl_table[] = {
    {V4L2_NR_QUERYCAP, 2 /* _IOC_READ */, 104, 104},
    {V4L2_NR_ENUM_FMT, 3, 64, 64},
    {V4L2_NR_G_FMT, 3, 208, 204},
    {V4L2_NR_S_FMT, 3, 208, 204},
    {V4L2_NR_TRY_FMT, 3, 208, 204},
    {V4L2_NR_REQBUFS, 3, 20, 20},
    {V4L2_NR_QUERYBUF, 3, 88, 68},
    {V4L2_NR_QBUF, 3, 88, 68},
    {V4L2_NR_DQBUF, 3, 88, 68},
    {V4L2_NR_PREPARE_BUF, 3, 88, 68},
    {V4L2_NR_G_PARM, 3, 204, 204},
    {V4L2_NR_S_PARM, 3, 204, 204},
    {V4L2_NR_ENUMINPUT, 3, 80, 80},
    {V4L2_NR_G_INPUT, 2, 4, 4},
    {V4L2_NR_S_INPUT, 3, 4, 4},
    {V4L2_NR_ENUM_FRAMESIZES, 3, 44, 44},
    {V4L2_NR_ENUM_FRAMEINTERVALS, 3, 52, 52},
    {V4L2_NR_G_CTRL, 3, 8, 8},
    {V4L2_NR_S_CTRL, 3, 8, 8},
    {V4L2_NR_QUERYCTRL, 3, 68, 68},
    {V4L2_NR_QUERYMENU, 3, 44, 44},
    {V4L2_NR_STREAMON, 1 /* _IOC_WRITE */, 4, 4},
    {V4L2_NR_STREAMOFF, 1, 4, 4},
    {V4L2_NR_G_PRIORITY, 2, 4, 4},
    {V4L2_NR_S_PRIORITY, 1, 4, 4},
    {V4L2_NR_LOG_STATUS, 0 /* _IOC_NONE */, 0, 0},
};

static ssize_t video_ioctl_size(int cmd) {
    if (V4L2_IOC_TYPE(cmd) != V4L2_IOC_TYPE_VIDEO)
        return -1;
    unsigned nr = V4L2_IOC_NR(cmd);
    unsigned dir = ((unsigned) cmd >> 30) & 0x3u;
    ssize_t size = (ssize_t) V4L2_IOC_SIZE(cmd);
    for (size_t i = 0; i < sizeof(video_ioctl_table) / sizeof(video_ioctl_table[0]); i++) {
        const struct video_ioctl_entry *entry = &video_ioctl_table[i];
        if (entry->nr != nr || entry->dir != dir)
            continue;
        if (size > VIDEO_IOCTL_MAX_SIZE)
            return -1;
        if (size >= entry->min64 || size >= entry->min32)
            return size;
        return -1;
    }
    return -1;
}

static BOOL video_guest_is_32_bit(void) {
    return current != NULL && guest_abi_desc(current->abi).pointer_size == 4;
}

// Where struct v4l2_format's union starts for the calling guest: 8 on a
// 64-bit ABI (the union holds pointers), 4 on i386.
static size_t video_pix_offset(void) {
    return video_guest_is_32_bit() ? V4L2_FORMAT_PIX_OFFSET_I386
                                   : V4L2_FORMAT_PIX_OFFSET_WIDE;
}

static void video_write_pix_format(void *arg, size_t size, size_t pixOffset,
                                   const CameraDeviceFile *file) {
    if (size < pixOffset + V4L2_PIX_FORMAT_SIZE)
        return;
    uint8_t *p = arg;
    uint32_t pixelFormat = file.pixelFormat;
    uint32_t bytesPerLine = (pixelFormat == V4L2_PIX_FMT_YUYV)
        ? (uint32_t) file.width * 2
        : (pixelFormat == V4L2_PIX_FMT_NV12 ? (uint32_t) file.width : 0);
    video_wr32(p + pixOffset + 0, (uint32_t) file.width);
    video_wr32(p + pixOffset + 4, (uint32_t) file.height);
    video_wr32(p + pixOffset + 8, pixelFormat);
    video_wr32(p + pixOffset + 12, V4L2_FIELD_NONE);
    video_wr32(p + pixOffset + 16, bytesPerLine);
    video_wr32(p + pixOffset + 20, (uint32_t) [file sizeImage]);
    video_wr32(p + pixOffset + 24, V4L2_COLORSPACE_SRGB);
    video_wr32(p + pixOffset + 28, 0);   // priv
    video_wr32(p + pixOffset + 32, 0);   // flags
    video_wr32(p + pixOffset + 36, V4L2_YCBCR_ENC_601);
    video_wr32(p + pixOffset + 40, V4L2_QUANTIZATION_FULL_RANGE);
    video_wr32(p + pixOffset + 44, V4L2_XFER_FUNC_SRGB);
}

static int video_ioctl_locked(struct fd *fd, int cmd, void *arg, CameraDeviceFile *file) {
    if (V4L2_IOC_TYPE(cmd) != V4L2_IOC_TYPE_VIDEO)
        return _ENOTTY;
    unsigned nr = V4L2_IOC_NR(cmd);
    size_t size = V4L2_IOC_SIZE(cmd);

    switch (nr) {
        case V4L2_NR_LOG_STATUS:
            return 0;

        case V4L2_NR_QUERYCAP: {
            if (size < 104)
                return _EINVAL;
            uint8_t *p = arg;
            // Zero the entire buffer to avoid uninitialized memory reads
            memset(p, 0, size);
            snprintf((char *) p, 16, "aok");
            snprintf((char *) p + 16, 32, "AOK Camera");
            // A bus_info a real driver could report: v4l2-compliance rejects
            // anything without a known prefix (usb-, PCI:, platform:, ...),
            // and "aok:video0" matched none of them. The node is part of this
            // platform, so platform: is the honest prefix.
            snprintf((char *) p + 48, 32, "platform:aok-video%d",
                     file.position == CameraCapturePositionFront ? 1 : 0);
            // EXT_PIX_FORMAT is set by the core for every modern driver and
            // means pix_format's extended fields (ycbcr_enc, quantization,
            // xfer_func) are filled in, which this device does.
            uint32_t caps = V4L2_CAP_VIDEO_CAPTURE | V4L2_CAP_STREAMING |
                            V4L2_CAP_READWRITE | V4L2_CAP_DEVICE_CAPS |
                            V4L2_CAP_EXT_PIX_FORMAT;
            // device_caps is the same set MINUS V4L2_CAP_DEVICE_CAPS: the flag
            // marks capabilities[] as authoritative, so a device that repeats
            // it in device_caps is claiming the flag describes the device
            // (v4l2-compliance: "dcaps & V4L2_CAP_DEVICE_CAPS").
            uint32_t device_caps = caps & ~(uint32_t) V4L2_CAP_DEVICE_CAPS;
            video_wr32(p + 80, (6u << 16) | (1u << 8));   // KERNEL_VERSION(6,1,0)
            video_wr32(p + 84, caps);
            video_wr32(p + 88, device_caps);
            return 0;
        }

        case V4L2_NR_ENUM_FMT: {
            if (size < 64)
                return _EINVAL;
            uint8_t *p = arg;
            // index and type belong to the caller. v4l2-ctl enumerates by
            // incrementing index in the struct it passes in, so a memset that
            // takes the field with it restarts the walk from zero. (That hid
            // every format but the first until this was fixed.)
            uint32_t index = video_rd32(p + 0);
            uint32_t type = video_rd32(p + 4);
            if (type != V4L2_BUF_TYPE_VIDEO_CAPTURE)
                return _EINVAL;
            static const struct {
                uint32_t format;
                const char *name;
            } formats[] = {
                // The description is the uAPI's own string for the format, not
                // a free-form label: v4l2-compliance compares it against
                // pixfmt2s() and fails a driver that invents its own ("was
                // 'YUV 4:2:0 (NV12)', expected 'Y/UV 4:2:0'").
                {V4L2_PIX_FMT_NV12, "Y/UV 4:2:0"},
                {V4L2_PIX_FMT_YUYV, "YUYV 4:2:2"},
                {V4L2_PIX_FMT_MJPEG, "Motion-JPEG"},
            };
            if (index >= sizeof(formats) / sizeof(formats[0]))
                return _EINVAL;
            memset(p, 0, size);
            video_wr32(p + 0, index);
            video_wr32(p + 4, type);
            // A compressed format has to say so. FFmpeg's v4l2 demuxer picks
            // its raw path or its compressed path from this flag, and without
            // it MJPEG is listed as "Raw: Unsupported" and skipped, so
            // `-input_format mjpeg` has nothing to choose and the only way to
            // get a JPEG out is the raw path's full-frame drag.
            if (formats[index].format == V4L2_PIX_FMT_MJPEG)
                video_wr32(p + 8, V4L2_FMT_FLAG_COMPRESSED);
            snprintf((char *) p + 12, 32, "%s", formats[index].name);
            video_wr32(p + 44, formats[index].format);
            return 0;
        }

        case V4L2_NR_G_FMT: {
            size_t pixOffset = video_pix_offset();
            if (size < pixOffset + V4L2_PIX_FORMAT_SIZE)
                return _EINVAL;
            uint8_t *p = arg;
            // The caller names the buffer type it wants a format for, and a
            // type this device does not do has to be refused. v4l2-ctl --all
            // asks G_FMT for VIDEO_OUTPUT_OVERLAY (its capabilities have no
            // overlay either way) and, on seeing success, reads the union as
            // a v4l2_window: answering with a pix_format put colorspace|priv
            // where win.clips lives, and it free()d that pointer. The kernel
            // refuses any type the device lacks instead of filling one in.
            uint32_t type = video_rd32(p + 0);
            if (type != V4L2_BUF_TYPE_VIDEO_CAPTURE)
                return _EINVAL;
            // A guest's struct is the full ABI one (a 208-byte union), and
            // fd_ioctl copies the guest's bytes in first: every field past
            // the 48 this device writes would otherwise be the guest's own
            // garbage, read back by the next G_FMT as if the driver had put it
            // there.
            if (size > pixOffset + V4L2_PIX_FORMAT_SIZE)
                memset(p + pixOffset + V4L2_PIX_FORMAT_SIZE, 0,
                       size - pixOffset - V4L2_PIX_FORMAT_SIZE);
            video_wr32(p + 0, V4L2_BUF_TYPE_VIDEO_CAPTURE);
            video_write_pix_format(arg, size, pixOffset, file);
            return 0;
        }

        case V4L2_NR_S_FMT:
        case V4L2_NR_TRY_FMT: {
            size_t pixOffset = video_pix_offset();
            if (size < pixOffset + V4L2_PIX_FORMAT_SIZE)
                return _EINVAL;
            uint8_t *p = arg;
            uint32_t type = video_rd32(p + 0);
            uint32_t pixelFormat = video_rd32(p + pixOffset + 8);
            // The uAPI's width and height are unsigned, and a request larger
            // than any sensor is a negotiation ("the biggest you have"), not an
            // error. Reading them as int turned 0xffffffff -- what a caller
            // that cleared its struct to 0xff sends, and what v4l2-compliance
            // sends -- into -1 and refused a request that should be clamped.
            uint32_t width = video_rd32(p + pixOffset + 0);
            uint32_t height = video_rd32(p + pixOffset + 4);
            if (type != V4L2_BUF_TYPE_VIDEO_CAPTURE)
                return _EINVAL;
            // Zero is the one geometry with no answer: it names no picture at
            // all. Everything else, including sizes past every mode, is
            // negotiated down to a real one below.
            if (!video_pixel_format_supported(pixelFormat) || !video_geometry_valid(width, height))
                return _EINVAL;
            if (nr == V4L2_NR_TRY_FMT) {
                int actualWidth = video_geometry_clamp(width);
                int actualHeight = video_geometry_clamp(height);
                BOOL includePhoto = (pixelFormat == V4L2_PIX_FMT_MJPEG &&
                                     [CameraCapture guestStillPhotoEnabled]);
                if (![CameraCapture.sharedCapture nearestSizeToWidth:actualWidth
                                                              height:actualHeight
                                                      includingPhoto:includePhoto
                                                            outWidth:&actualWidth
                                                           outHeight:&actualHeight])
                    return _EINVAL;
                // TRY_FMT changes nothing: the answer is built from the
                // request, not written back into the live format.
                CameraDeviceFile *trial = [CameraDeviceFile new];
                trial.position = file.position;
                trial.width = actualWidth;
                trial.height = actualHeight;
                trial.pixelFormat = pixelFormat;
                video_wr32(p + 0, V4L2_BUF_TYPE_VIDEO_CAPTURE);
                video_write_pix_format(arg, size, pixOffset, trial);
                return 0;
            }

            int actualWidth = video_geometry_clamp(width);
            int actualHeight = video_geometry_clamp(height);
            int err = [file configureWidth:actualWidth height:actualHeight
                               pixelFormat:pixelFormat
                                  outWidth:&actualWidth outHeight:&actualHeight];
            if (err < 0) {
                // ffmpeg sees only "Cannot find a proper format" when an
                // S_FMT it tried is refused, so say which one and why here.
                NSLog(@"CameraDevice: S_FMT fmt=0x%08x %dx%d refused: %d",
                      pixelFormat, width, height, -err);
                return err;
            }
            video_wr32(p + 0, V4L2_BUF_TYPE_VIDEO_CAPTURE);
            video_write_pix_format(arg, size, pixOffset, file);
            return 0;
        }

        case V4L2_NR_REQBUFS: {
            if (size < 20)
                return _EINVAL;
            uint8_t *p = arg;
            uint32_t count = video_rd32(p + 0);
            uint32_t type = video_rd32(p + 4);
            uint32_t memory = video_rd32(p + 8);
            if (type != V4L2_BUF_TYPE_VIDEO_CAPTURE)
                return _EINVAL;
            int err = [file requestBuffers:count memory:memory];
            if (err < 0)
                return err;
            video_wr32(p + 0, [file buffersGranted]);
            return 0;
        }

        case V4L2_NR_QUERYBUF:
        case V4L2_NR_PREPARE_BUF: {
            BOOL is32 = video_guest_is_32_bit();
            if (size < video_buffer_guest_size(is32))
                return _EINVAL;
            struct aok_v4l2_buffer buffer;
            video_buffer_from_guest(arg, size, is32, &buffer);
            if (buffer.type != V4L2_BUF_TYPE_VIDEO_CAPTURE)
                return _EINVAL;
            int err = [file queryBuffer:&buffer];
            if (err < 0)
                return err;
            if (nr == V4L2_NR_QUERYBUF)
                video_buffer_to_guest(arg, size, is32, &buffer);
            return 0;
        }

        case V4L2_NR_QBUF: {
            BOOL is32 = video_guest_is_32_bit();
            if (size < video_buffer_guest_size(is32))
                return _EINVAL;
            struct aok_v4l2_buffer buffer;
            video_buffer_from_guest(arg, size, is32, &buffer);
            if (buffer.type != V4L2_BUF_TYPE_VIDEO_CAPTURE)
                return _EINVAL;
            return [file queueBuffer:&buffer];
        }

        case V4L2_NR_DQBUF: {
            BOOL is32 = video_guest_is_32_bit();
            if (size < video_buffer_guest_size(is32))
                return _EINVAL;
            struct aok_v4l2_buffer buffer;
            video_buffer_from_guest(arg, size, is32, &buffer);
            if (buffer.type != V4L2_BUF_TYPE_VIDEO_CAPTURE)
                return _EINVAL;
            buffer.type = V4L2_BUF_TYPE_VIDEO_CAPTURE;
            int err = [file dequeueBuffer:&buffer
                               nonBlocking:(fd->flags & O_NONBLOCK_) != 0];
            if (err < 0)
                return err;
            video_buffer_to_guest(arg, size, is32, &buffer);
            return 0;
        }

        case V4L2_NR_STREAMON:
        case V4L2_NR_STREAMOFF: {
            if (size < 4)
                return _EINVAL;
            uint32_t type = video_rd32(arg);
            if (type != V4L2_BUF_TYPE_VIDEO_CAPTURE)
                return _EINVAL;
            return nr == V4L2_NR_STREAMON ? [file startStreaming] : [file stopStreaming];
        }

        case V4L2_NR_G_PARM:
        case V4L2_NR_S_PARM: {
            if (size < 20)
                return _EINVAL;
            uint8_t *p = arg;
            uint32_t type = video_rd32(p + 0);
            if (type != V4L2_BUF_TYPE_VIDEO_CAPTURE)
                return _EINVAL;
            if (nr == V4L2_NR_S_PARM) {
                uint32_t numerator = video_rd32(p + 12);
                uint32_t denominator = video_rd32(p + 16);
                // Zero timeperframe is not an error, it is "keep the rate that
                // is in effect": the uAPI defines it as the way to set the
                // other capture parameters without touching the frame rate,
                // and v4l2-compliance sends exactly that on every S_PARM it
                // does not care about the rate for. Refusing it made a
                // conformant request fail the whole G/S_PARM test.
                if (numerator == 0 || denominator == 0)
                    goto parm_reply;
                double rate = (double) denominator / (double) numerator;
                // Zero means the capture is not this file's (closed under
                // it, or the switch was turned off): there is no rate to
                // set, and the answer below reports what is in effect.
                double applied = [CameraCapture.sharedCapture setFrameRate:rate];
                if (applied > 0)
                    file.frameRate = applied;
            }
        parm_reply:
            // Only zero the output fields, not the input
            video_wr32(p + 4, V4L2_CAP_TIMEPERFRAME);   // capture.capability
            video_wr32(p + 8, 0);                       // capturemode
            double rate = file.frameRate > 0 ? file.frameRate : VIDEO_DEFAULT_FPS;
            video_wr32(p + 12, 1);                      // timeperframe.numerator
            video_wr32(p + 16, (uint32_t) lround(rate));  // denominator
            // extendedmode at 20, readbuffers at 24, then reserved[4] at 28:
            // struct v4l2_captureparm is {capability, capturemode,
            // timeperframe, extendedmode, readbuffers, reserved[4]}. The guest
            // passes its own bytes in, and a driver that echoes them back is
            // handing out uninitialised memory (v4l2-compliance: "reserved not
            // zeroed"), so every field this device does not set is zeroed.
            // readbuffers is non-zero because the node advertises READWRITE and
            // read() really does deliver frames.
            video_wr32(p + 20, 0);                      // extendedmode
            video_wr32(p + 24, 2);                      // readbuffers
            memset(p + 28, 0, size > 28 ? size - 28 : 0);
            return 0;
        }

        case V4L2_NR_ENUMINPUT: {
            if (size < 76)
                return _EINVAL;
            uint8_t *p = arg;
            uint32_t index = video_rd32(p + 0);
            if (index != 0)
                return _EINVAL;
            memset(p, 0, size);
            video_wr32(p + 0, index);
            NSString *name = [CameraCapture nameForPosition:file.position];
            snprintf((char *) p + 4, 32, "%s", name.UTF8String ?: "Camera");
            video_wr32(p + 36, V4L2_INPUT_TYPE_CAMERA);
            return 0;
        }

        case V4L2_NR_G_INPUT:
        case V4L2_NR_S_INPUT: {
            if (size < 4)
                return _EINVAL;
            // One input per node: the node is the camera.
            if (nr == V4L2_NR_S_INPUT && video_rd32(arg) != 0)
                return _EINVAL;
            video_wr32(arg, 0);
            return 0;
        }

        case V4L2_NR_ENUM_FRAMESIZES: {
            if (size < 44)
                return _EINVAL;
            uint8_t *p = arg;
            // index and pixel_format are the caller's fields, and the caller
            // does not reset them between calls: it increments index to walk
            // the list. Zeroing the struct here made every call report the
            // second size forever (288x352 on the test device) because the
            // increment was undone each time.
            uint32_t index = video_rd32(p + 0);
            uint32_t pixelFormat = video_rd32(p + 4);
            if (!video_pixel_format_supported(pixelFormat))
                return _EINVAL;
            // The still size is a size the caller can ask for only when it
            // chooses MJPEG and has the app's still switch on; advertising it
            // for NV12 would be a size S_FMT then refuses.
            BOOL includePhoto = (pixelFormat == V4L2_PIX_FMT_MJPEG &&
                                 [CameraCapture guestStillPhotoEnabled]);
            NSArray<NSValue *> *sizes =
                [CameraCapture.sharedCapture supportedFrameSizesIncludingPhoto:includePhoto forPosition:file.position];
            if (index >= sizes.count)
                return _EINVAL;
            CGSize sz = sizes[index].CGSizeValue;
            memset(p, 0, size);
            video_wr32(p + 0, index);
            video_wr32(p + 4, pixelFormat);
            video_wr32(p + 8, V4L2_FRMSIZE_TYPE_DISCRETE);
            video_wr32(p + 12, (uint32_t) sz.width);
            video_wr32(p + 16, (uint32_t) sz.height);
            return 0;
        }

        case V4L2_NR_ENUM_FRAMEINTERVALS: {
            // struct v4l2_frmivalenum: index, pixel_format, width and height
            // are the caller's fields, and v4l2-ctl walks the list by
            // incrementing index. Keep them across the output zeroing, as with
            // the other enumerations.
            if (size < 52)
                return _EINVAL;
            uint8_t *p = arg;
            uint32_t index = video_rd32(p + 0);
            uint32_t pixelFormat = video_rd32(p + 4);
            uint32_t width = video_rd32(p + 8);
            uint32_t height = video_rd32(p + 12);
            if (!video_pixel_format_supported(pixelFormat))
                return _EINVAL;
            if (index != 0)
                return _EINVAL;
            // An interval is for a size the device actually produces. Answering
            // for 145x192 says "this mode exists", and a client that takes the
            // answer at face value asks for a size that is then negotiated to
            // something else (v4l2-compliance: "found frame intervals for
            // invalid size").
            if (!video_size_supported(width, height, file.position))
                return _EINVAL;
            double max = CameraCapture.sharedCapture.maxFrameRate;
            if (max <= 0)
                max = VIDEO_DEFAULT_FPS;
            memset(p, 0, size);
            video_wr32(p + 0, index);
            video_wr32(p + 4, pixelFormat);
            video_wr32(p + 8, width);
            video_wr32(p + 12, height);
            video_wr32(p + 16, V4L2_FRMIVAL_TYPE_DISCRETE);
            video_wr32(p + 20, 1);                        // numerator
            video_wr32(p + 24, (uint32_t) lround(max));   // denominator
            return 0;
        }

        case V4L2_NR_G_PRIORITY:
            video_wr32(arg, V4L2_PRIORITY_NORMAL);
            return 0;

        case V4L2_NR_S_PRIORITY: {
            uint32_t priority = video_rd32(arg);
            if (priority > V4L2_PRIORITY_NORMAL)
                return _EINVAL;
            return 0;
        }

        // One read-only control, for diagnosis: the drop count.
        // Only our custom control is exposed. Standard camera controls are not
        // advertised, so v4l2-ctl --all won't try to query them.
        case V4L2_NR_G_CTRL: {
            if (size < 8)
                return _EINVAL;
            uint8_t *p = arg;
            // id is the caller's input; it must be read before the output
            // zeroing or every request looks like id 0.
            uint32_t id = video_rd32(p + 0);
            if (id == V4L2_CID_AOK_DROPPED) {
                memset(p, 0, size);
                video_wr32(p + 0, id);
                video_wr32(p + 4, (uint32_t) [file droppedFrames]);
                return 0;
            }
            return _EINVAL;
        }
        case V4L2_NR_QUERYCTRL: {
            // struct v4l2_queryctrl, 68 bytes: id in, the rest out. v4l2-ctl
            // enumerates with either a walking id or the NEXT_CTRL flag; both
            // are answered here, and the id survives the zeroing.
            if (size < 68)
                return _EINVAL;
            uint8_t *p = arg;
            uint32_t id = video_rd32(p + 0);
            if (id & V4L2_CTRL_FLAG_NEXT_CTRL) {
                uint32_t after = id & ~(uint32_t) (V4L2_CTRL_FLAG_NEXT_CTRL |
                                                   V4L2_CTRL_FLAG_NEXT_COMPOUND);
                if (after >= V4L2_CID_AOK_DROPPED)
                    return _EINVAL;
                id = V4L2_CID_AOK_DROPPED;
            } else if (id != V4L2_CID_AOK_DROPPED) {
                return _EINVAL;
            }
            memset(p, 0, size);
            video_wr32(p + 0, id);
            video_wr32(p + 4, V4L2_CTRL_TYPE_INTEGER);
            snprintf((char *) p + 8, 32, "Frames Dropped");
            video_wr32(p + 40, 0);                // minimum
            video_wr32(p + 44, 0x7fffffffu);      // maximum
            video_wr32(p + 48, 1);                // step
            video_wr32(p + 56, V4L2_CTRL_FLAG_READ_ONLY);
            return 0;
        }

        // Extended controls: deliberately not advertised. G_EXT_CTRLS carries
        // a guest pointer to the control array, which this ioctl path cannot
        // marshal, and none of the extended-control requests are listed in
        // video_ioctl_size, so they answer ENOTTY. v4l2-ctl then falls back to
        // the legacy QUERYCTRL/G_CTRL path handled above. The cases stay for
        // the day the numbers are wired up.
        case V4L2_NR_G_EXT_CTRLS: {
            if (size < 16)
                return _EINVAL;
            uint8_t *p = arg;
            uint32_t ctrl_class = video_rd32(p + 0);
            if (ctrl_class != V4L2_CTRL_CLASS_CAMERA)
                return _EINVAL;
            // No controls in this class. Return success with count=0.
            video_wr32(p + 4, 0);
            video_wr32(p + 8, 0);   // error_idx = 0
            return 0;
        }
        case V4L2_NR_S_EXT_CTRLS:
        case V4L2_NR_TRY_EXT_CTRLS: {
            return _EINVAL;
        }

        // No tuner, no analog standard, no dmabuf export, no events. EXPBUF
        // and CREATE_BUFS are absent from the table for the same reason and
        // answer ENOTTY: the kernel's ioctl dispatch returns -ENOTTY for any
        // op the driver does not implement, and v4l2-compliance reads an
        // EINVAL there as "the op exists but is broken" and then fails the
        // whole buffer test on it.
        case V4L2_NR_S_CTRL:
        case V4L2_NR_G_STD:
        case V4L2_NR_S_STD:
        case V4L2_NR_ENUMSTD:
        case V4L2_NR_DQEVENT:
        case V4L2_NR_SUBSCRIBE_EVENT:
        case V4L2_NR_UNSUBSCRIBE_EVENT:
        case V4L2_NR_G_FBUF:
        case V4L2_NR_S_FBUF:
        case V4L2_NR_OVERLAY:
            return _EINVAL;
        // Crop capabilities, JPEG compression, encoder index - not supported.
        // Return success with zeroed buffer so v4l2-ctl --all doesn't crash
        // when it reads the uninitialized output structure.
        case V4L2_NR_G_CROPCAP:
        case V4L2_NR_G_JPEGCOMP:
        case V4L2_NR_G_ENC_INDEX: {
            if (size > 0) {
                uint8_t *p = arg;
                memset(p, 0, size);
            }
            return 0;
        }
        // QUERYMENU for menu-type controls (used by v4l2-ctl --list-ctrls-menus
        // which --all may invoke). We have no menu controls, so return EINVAL.
        case V4L2_NR_QUERYMENU:
            return _EINVAL;
    }
    return _ENOTTY;
}

static int video_ioctl(struct fd *fd, int cmd, void *arg) {
    CameraDeviceFile *file = video_file_for(fd);
    if (file == nil)
        return _EIO;
    int err = video_ioctl_locked(fd, cmd, arg, file);
    CFBridgingRelease((__bridge CFTypeRef) file);
    return err;
}

const struct dev_ops video_dev = {
    .fd.name = "videocapture",
    .open = video_open,
    .fd.read = video_read,
    .fd.poll = video_poll,
    .fd.mmap = video_mmap,
    .fd.ioctl_size = video_ioctl_size,
    .fd.ioctl = video_ioctl,
    .fd.close = video_close,
};
