# Camera: `/dev/video0` and `/dev/video1`

AOK-Workstation gives the guest two V4L2 capture nodes — the back camera on
`/dev/video0` and the front camera on `/dev/video1`. They are ordinary
character devices, so anything that speaks V4L2 talks to them: `v4l2-ctl`,
`ffmpeg -f v4l2`, `fswebcam`, `mjpg-streamer`, a browser's `getUserMedia`
through a V4L2 backend. Two nodes, one camera each, and only one program on a
camera at a time.

The nodes are created on the app's main root at boot (`app/AppDelegate.m`), and
only where the hardware exists: the iOS Simulator has no camera and gets no
node at all, so a program that probes `/dev` finds nothing rather than a node
that refuses to open.

## Two gates, both off by default

A program's first open asks for permission twice over:

1. **iOS**, through the system camera prompt the first time any program opens a
   node. Refused or restricted, `open()` fails with `EACCES`.
2. **The app's own switch**, iOS Settings → AOK-Workstation → **Camera** →
   **Guest Camera Access** (also in Workspace settings). It defaults to **off**,
   because a camera is not a microphone: passing the prompt once should not mean
   every program in the guest may watch through the lens forever. With the
   switch off, `open()` fails with `EACCES` without a prompt.

Turning the switch off while a program is capturing ends the capture under it:
reads fail with `EIO`, `poll` reports `POLLERR` so a waiter wakes rather than
waiting for a frame that will not come, and the camera indicator goes out.

## The V4L2 surface

| ioctl | support |
| --- | --- |
| `VIDIOC_QUERYCAP` | capture, streaming, read/write |
| `VIDIOC_ENUM_FMT` | `NV12`, `YUYV`, `MJPEG` (`MJPEG` flagged compressed) |
| `VIDIOC_G_FMT` / `S_FMT` / `TRY_FMT` | the same three; `S_FMT` negotiates odd and oversized requests down to a real sensor mode, and refuses only `0` |
| `VIDIOC_ENUM_FRAMESIZES` | the sizes the camera can deliver |
| `VIDIOC_G_PARM` / `S_PARM` | frame rate; `S_PARM` with a zero `timeperframe` keeps the current rate |
| `VIDIOC_ENUMINPUT` / `G_INPUT` / `S_INPUT` | one input: the node |
| `VIDIOC_REQBUFS` / `QUERYBUF` / `QBUF` / `DQBUF` | `MMAP` only, up to 32 buffers |
| `VIDIOC_STREAMON` / `STREAMOFF`, `mmap` | streaming capture (`STREAMON` twice is success, as in Linux) |
| `read(2)` | `MJPEG` frames, one JPEG per call |
| `VIDIOC_QUERYCTRL` / `G_CTRL` | one read-only control, `frames_dropped` |
| `VIDIOC_EXPBUF`, `CREATE_BUFS` | `EINVAL` (not offered) |
| everything else (`*_STD`, tuner, events, `*_EXT_CTRLS`, crop, selection, `DBG_*`) | `ENOTTY` (not in the device's ioctl table) |

Defaults: **`NV12`** (the camera's native format, so no conversion), 640×480,
30 fps. `S_FMT` takes the nearest size the camera supports, the way a real
driver does — ask for 800×600 and the answer is a real sensor mode, not a
math problem. The answer is always what the device will actually produce, so
check `S_FMT`'s result rather than assuming the request. A width or height past
every mode — including `0xffffffff`, which is what a caller that cleared its
struct to `0xff` asks for — is clamped to the largest one rather than refused;
only a zero width or height is `EINVAL`.

Every guest ABI this tree has is little-endian, so the structs are passed as
the guest laid them out; `struct v4l2_buffer` is 68 bytes on i386 and 88 on a
64-bit guest, and both work.

### `read()`

`read(2)` is the shortcut for a single frame, and it delivers whole JPEGs: one
`read` returns exactly one frame, never half of one. A buffer too small for the
frame that is waiting gets `E2BIG` and the frame stays for the next read with
room; a `read` with nothing waiting blocks (or gets `EAGAIN` with `O_NONBLOCK`).
If the program falls behind, it gets the newest frame rather than a queue of
old ones — a camera is live, not a recording.

```sh
# the honest way — let ffmpeg handle framing (it does the S_FMT for you)
ffmpeg -f v4l2 -input_format mjpeg -i /dev/video0 -frames:v 1 back.jpg
```

`read()` delivers a JPEG only when the node is in `MJPEG`, and a fresh node
starts in `NV12`, so a bare `cat /dev/video0` gets `EINVAL`: choosing the format
is an ioctl, not something a shell redirect can do. Anything that speaks V4L2
(a few lines with `VIDIOC_S_FMT` and `read`, or `ffmpeg`) is the way in.

### `mmap` and `STREAMON`

The usual zero-copy path: `REQBUFS` with `memory = V4L2_MEMORY_MMAP`, `QUERYBUF`
each index, `mmap` the buffer at its `offset`, `QBUF` each one, `STREAMON`,
then `DQBUF` in a loop and `QBUF` again. The buffers are `MAP_SHARED`-visible
pages backed by a host temporary file, so a frame the camera writes is in the
guest's mapping as soon as `DQBUF` returns it, without a second copy.

```sh
apk add v4l-utils        # or: apt install v4l-utils
v4l2-ctl --device=/dev/video0 --list-formats-ext
v4l2-ctl --device=/dev/video0 --set-fmt-video=width=1280,height=720,pixelformat=MJPG --stream-mmap --stream-count=10
```

`v4l2-ctl` finds a node through its sysfs identity, not by opening it: it reads
`/sys/dev/char/240:10/uevent`, takes `DEVNAME=video0` from it, and refuses
anything that is not named `videoN` before issuing a single ioctl. That identity
is published (see `/sys/class/video4linux`), so `v4l2-ctl` works; `ffmpeg` asks
`QUERYCAP` directly and never looks.

### `v4l2-ctl --all`

`v4l2-ctl --all` completes and exits 0, describing the node in one dump.
Earlier builds crashed in it: the video-overlay probe asks `G_FMT` for a buffer
type this device does not have, the device answered with a capture format
anyway, and `v4l2-ctl` read that answer as a `v4l2_window` and freed a field
that was not a pointer. `G_FMT` now refuses a type the device does not do, as a
capture-only driver should, so the probe skips cleanly.

`--all` is a human-facing "describe this device" dump; a capture path is
`S_FMT` → `REQBUFS` → `mmap` → `STREAMON` → `DQBUF`, which never calls it. The
individual flags remain the way to ask for one part:

```sh
v4l2-ctl -d /dev/video0 --info --get-fmt-video --list-formats-ext --list-ctrls
```

### Default resolution

Settings → AOK-Workstation → Camera → **Default Resolution** picks the size a
program is given when it opens a node **without** asking for one. It is
640×480 (VGA) by default: the smallest size every camera offers, and the
cheapest to convert.

This is a default, not a limit — `S_FMT` overrules it for that node. ffmpeg
picks 640×480 unless told otherwise, so ask for the size explicitly when you
want it:

```sh
ffmpeg -f v4l2 -input_format mjpeg -video_size 1920x1080 \
  -i /dev/video0 -frames:v 1 out.jpg
```

With **Rotate Frames** on, that request comes back as 1080×1920 and the JPEG is
portrait: the size names the camera mode, and the frame is that mode turned
upright (see [Orientation](#orientation)).

The cameras here advertise up to 4032×3024 — the 12 MP native still size — and
the picker offers it. 12 MP costs roughly 36× what VGA does per frame, because
every frame is converted and copied in the app, so the larger sizes trade
smoothness for sharpness; a 12 MP frame is a still, not a video frame rate.

That 4032×3024 is the largest size the **video** pipeline has. iOS can also take
**24 MP** photos (5712×4284), but not through a video format, and not in a form
this device can hand over — see [12 MP still photos](#12-mp-still-photos).

### 12 MP still photos

Settings → AOK-Workstation → Camera → **12 MP Still Photos (MJPEG)**, **off by
default**, serves a Motion-JPEG request for the largest size (4032×3024, or
3024×4032 upright with rotation on) from the camera's **still-photo pipeline**
instead of the video one. Same size, visibly cleaner picture: the camera
combines several exposures and reduces noise before handing over one JPEG.

It is one photo per capture, about one per second, because that is what a still
is. NV12, YUYV and every smaller MJPEG size keep the video pipeline, so ordinary
streaming is unchanged.

A still comes out **the size the node advertised**, with no EXIF orientation tag
left to interpret. AVFoundation expresses a rotated still as landscape pixels
plus an orientation tag; the device re-encodes that into the pixels, so the
JPEG's own dimensions are 3024×4032 on an upright node. A consumer that sized
its buffers from `G_FMT` and never looks at EXIF therefore gets the shape it was
promised. It costs one decode and one re-encode per still (quality 0.92, above
the video path's 0.72, since a photograph gets looked at):

```sh
ffmpeg -y -f v4l2 -input_format mjpeg -video_size 4032x3024 \
  -i /dev/video0 -frames:v 1 photo.jpg
```

Why not 24 MP? `AVCapturePhotoOutput.h` is explicit: the 5712×4284 setting
*"is only serviced as 24MP when opted-in to autoDeferredPhotoDeliveryEnabled"*.
Deferred delivery hands the app a low-resolution proxy at capture time; the
real image is rendered later by the Photos library, after a library permission
and at a time iOS chooses. A V4L2 read has to deliver bytes now, so 4032×3024 is
the largest still this node can produce. That is not a limit this device
imposes — it is where Apple's synchronous photo API ends.

### The first frames are withheld while the camera settles

Each `open()` starts a cold capture session, and a camera does not focus,
expose or white balance instantly. No frame is delivered until those loops
report themselves settled — with a 0.35 s floor and a 1.5 s ceiling. That is
why a single-shot capture is not instant.

It is deliberate: `read()` and `ffmpeg -frames:v 1` are given exactly one
frame, and without this they were given the sensor's first, unfocused one,
which is why pictures came out soft at every resolution. A streaming program
sees the same delay once, at the start, and nothing after it.

## Errors a program will actually see

| error | meaning |
| --- | --- |
| `EACCES` | the switch is off, or iOS refused the camera |
| `EBUSY` | another program already holds that camera (or its stream) |
| `EIO` | the capture stopped under the reader: app backgrounded, iOS reclaimed the camera, or the switch was turned off |
| `EBADF` | the node was opened, then that descriptor was closed |
| `E2BIG` | `read` buffer smaller than the waiting frame |

The camera is one session per process, because iOS will not let two sessions
share one: the second `open()` on the same node fails with `EBUSY` until the
first one closes.

When the app goes to the background, iOS stops camera capture, and so does
this: readers get `EIO` rather than a silent stall. Coming back to the
foreground, the program's own `STREAMON` (or its next `read`) starts the
stream again; a program that treats `EIO` as "the camera is gone" forever has to
reopen the node instead.

## Orientation

Frames arrive in **sensor orientation**: landscape, and unmirrored even on the
front camera. V4L2 has no rotation control and this device does not invent one,
so a portrait video needs rotating after the fact — `ffmpeg -vf transpose=1`,
or `immich`-style EXIF rotation — not a different ioctl. The left edge of a
landscape frame is the top of the phone when it is held in portrait. (Measured
on an iPhone 16 Pro Max held upright: a page of text comes out rotated 90°, the
text running bottom-to-top, and the scene's bottom-left corner appears at the
frame's bottom-right — i.e. the frame is the scene turned 90° counter-clockwise.)

That orientation is now **explicit** rather than inherited from CoreMedia. iOS
17's default is 0 for the back camera but 180 for the **front** camera on the
Spring-2024 iPads and later, so an unset connection delivers the front camera
upside down on those models. The device sets the rotation angle to 0 (the
pre-iOS-17 `videoOrientation = LandscapeRight` below 17) when it configures the
session, before the session starts, which is the only time
`AVCaptureVideoDataOutput` can change it.

### The "Rotate Camera Frames" switch

Settings → AOK-Workstation → Camera → **Rotate Frames 90° Clockwise**, **off by
default**, turns every captured frame 90 degrees clockwise. Turn it on and a
phone held upright gives upright pictures; leave it off and the device behaves
like every other V4L2 device, leaving orientation to the reader.

The rotation happens in the device, before the format conversion, so `NV12`,
`YUYV`, `MJPEG`, `read()` and `mmap` all get the same rotated picture.

**The frame's width and height swap, because turning a picture upright does.**
The camera's 1920×1080 frame turned 90° is 1080×1920, and that is what the node
delivers: a 1920×1080 or a 1080×1920 request both find the same camera mode and
come back as a 1080×1920 frame, reported by `G_FMT` and by the buffer sizes.
Each pixel maps 1:1 — nothing is scaled, nothing is cropped, and there are no
black margins.

That is the difference from a reader-side `ffmpeg -vf transpose=1`: both give
the same picture, but this switch also changes the frame size to match it, so a
landscape request does not leave a portrait scene letterboxed inside it.

`ENUM_FRAMESIZES` lists the transposed sizes while the switch is on, so a
program that enumerates and then asks for a listed size gets exactly that size.


## Recording video

All camera settings live in **iOS Settings → AOK-Workstation → Camera** (not
inside the app). The four controls are:

| Setting | Key | Default |
| --- | --- | --- |
| Guest Camera Access | `ISHGuestCameraAllowed` | off |
| Rotate Frames 90° Clockwise | `ISHGuestCameraRotate90` | off |
| Default Resolution | `ISHGuestCameraDefaultSize` | 640×480 |
| 12 MP Still Photos (MJPEG) | `ISHGuestCameraStillPhoto` | off |

### Video only (MJPEG, NV12, YUYV)

```sh
# 1080p @ 30fps, rotation OFF (landscape)
ffmpeg -f v4l2 -input_format mjpeg -video_size 1920x1080 \
  -i /dev/video0 -frames:v 300 -c:v copy video.mkv

# 1080p @ 30fps, rotation ON (upright 1080x1920)
# Settings → Rotate Frames 90° Clockwise = ON
ffmpeg -f v4l2 -input_format mjpeg -video_size 1920x1080 \
  -i /dev/video0 -frames:v 300 -c:v copy video.mkv

# Re-encode for seeking (copy breaks seek in MKV/MP4)
ffmpeg -f v4l2 -input_format mjpeg -video_size 1920x1080 \
  -i /dev/video0 -frames:v 300 \
  -c:v libx264 -preset ultrafast -tune zerolatency -crf 28 video.mp4
```

### Video + audio

Audio is a separate OSS device `/dev/dsp` (not on the video node). Use `-f oss`:

```sh
# 640x480 @ 30fps + audio, re-encoded (seekable)
ffmpeg -f v4l2 -input_format mjpeg -video_size 640x480 -i /dev/video0 \
       -f oss -i /dev/dsp \
       -c:v libx264 -preset ultrafast -tune zerolatency -crf 28 \
       -c:a aac -b:a 128k -af "aresample=async=1" -shortest video.mp4
```

- `-shortest` stops when either stream ends
- `-af "aresample=async=1"` resamples audio to match video clock (fixes drift)
- `/dev/dsp` is always available when the guest has audio; it's not gated by the camera switch

### Still photo (12 MP, MJPEG, requires toggle)

```sh
# Settings → 12 MP Still Photos (MJPEG) = ON
# Rotation OFF → 4032x3024 landscape
ffmpeg -f v4l2 -input_format mjpeg -video_size 4032x3024 \
  -i /dev/video0 -frames:v 1 -update 1 photo.jpg

# Rotation ON → 3024x4032 upright
ffmpeg -f v4l2 -input_format mjpeg -video_size 4032x3024 \
  -i /dev/video0 -frames:v 1 -update 1 photo.jpg
```

**Framerate notes:**
- 30fps available up to 1920×1080 (video pipeline)
- 4032×3024 video pipeline: ~1-10 fps (hardware limit)
- 4032×3024 still pipeline (toggle ON): ~1 photo/sec, processed (NR, multi-frame)


## What it is not

- **No raw sensor.** iOS exposes no bayer pattern, no exposure registers, no
  gain. `VIDIOC_G_CTRL` for brightness or exposure answers `EINVAL`: those are
  the system camera's, applied by iOS, invisible to the guest. The one control
  the node offers is a read-only diagnostic, `frames_dropped`: frames the
  camera produced that never reached a buffer, which is the only way a reader
  can tell "the camera has not produced a frame yet" from "it is producing
  frames this device keeps throwing away".
- **One program at a time.** A second `open()` of either node — another
  process, or the same one — is `EBUSY`, because iOS gives the app one
  `AVCaptureSession` and the camera is one physical device. There is no
  multi-open with per-file-handle formats; two programs cannot stream the
  sensor at once. Reopening after `close()` is fine.
- **No extended controls.** `VIDIOC_QUERY_EXT_CTRL` and
  `VIDIOC_G/S/TRY_EXT_CTRLS` answer `ENOTTY`. The legacy
  `QUERYCTRL`/`G_CTRL` pair is the supported route, and `v4l2-ctl` falls back
  to it on its own. `G_EXT_CTRLS` carries a guest pointer to a variable-length
  array of `struct v4l2_ext_control` (some of whose members are themselves
  pointers), which this ioctl path cannot marshal — the same seam that makes
  the device hand out plain `MMAP` buffers rather than dmabuf.
- **No control events.** `VIDIOC_SUBSCRIBE_EVENT`/`DQEVENT` are `ENOTTY`, so
  `frames_dropped` is polled rather than pushed. Read it with `VIDIOC_G_CTRL`
  whenever you want the current count.
- **`frames_dropped` is at `V4L2_CID_PRIVATE_BASE` (`0x08000000`).** That range
  is deprecated upstream and `v4l2-compliance` objects to it ("no
  V4L2_CID_PRIVATE_BASE allowed"), but the deprecated ids are also where
  `v4l2-ctl`'s legacy control walk looks for driver-defined controls, and
  moving the id would mean implementing the extended query to be found at all.
- **No crop, selection, tuner or standards.** `CROPCAP`, `G/S_CROP`,
  `G/S_SELECTION`, the `*_STD` family and the tuner ioctls are `ENOTTY`:
  there is nothing to crop (the sensor modes are the sizes) and no analog
  front end.
- **`v4l2-compliance` reports four failures by design.** Three are the
  single-session rule (`second /dev/videoX open`, `for unlimited opens`, and
  the buffer test's `node2`), which the suite assumes a multi-open device; one
  is the private-base control id above. Forty-two of forty-six checks pass on
  both nodes.
- **Not the app's own viewfinder.** The app has no camera UI of its own today;
  these nodes are the only route to the camera.

## Not in the Sound applet

A program holding a camera does **not** appear in the Workspace **Sound**
applet's list of open devices, and its **Stop** doesn't end a capture. The
gates are the two above: the iOS prompt, and the Settings switch — turning
**Guest Camera Access** off ends every capture immediately, which is the
device-level equivalent of the applet's **Stop** for audio. Closing the node
does the same for that one program.
