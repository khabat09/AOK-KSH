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
| `VIDIOC_ENUM_FMT` / `G_FMT` / `S_FMT` / `TRY_FMT` | `NV12`, `YUYV`, `MJPEG` |
| `VIDIOC_ENUM_FRAMESIZES` | the sizes the camera can deliver |
| `VIDIOC_G_PARM` / `S_PARM` | frame rate |
| `VIDIOC_ENUMINPUT` / `G_INPUT` / `S_INPUT` | one input: the node |
| `VIDIOC_REQBUFS` / `QUERYBUF` / `QBUF` / `DQBUF` | `MMAP` only, up to 32 buffers |
| `VIDIOC_STREAMON` / `STREAMOFF`, `mmap` | streaming capture |
| `read(2)` | `MJPEG` frames, one JPEG per call |
| `VIDIOC_EXPBUF`, controls, tuner, standards, events | `EINVAL` (not offered) |

Defaults: **`NV12`** (the camera's native format, so no conversion), 640×480,
30 fps. `S_FMT` takes the nearest size the camera supports, the way a real
driver does — ask for 800×600 and the answer is a real sensor mode, not a
math problem. The answer is always what the device will actually produce, so
check `S_FMT`'s result rather than assuming the request.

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
# one still, from the back camera
cat /dev/video0 | head -c 200000 > frame.bin   # crude: may cut the last JPEG

# the honest way — let ffmpeg handle framing
ffmpeg -f v4l2 -i /dev/video0 -frames:v 1 back.jpg
```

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

### `v4l2-ctl --all` segfaults: use the individual flags

`v4l2-ctl --all` crashes with `SIGSEGV` on both nodes, at the same instruction
every time. Each query it makes answers correctly when asked on its own —
`--info`, `--get-fmt-video`, `--list-formats`, `--list-formats-ext`,
`--list-ctrls`, `--list-inputs`, `--get-parm`, `--list-framesizes`,
`--get-standard`, `--get-cropcap` — and runs that list the same flags
explicitly, without `--all`, complete cleanly. Only the aggregate flag dies, in
a null dereference inside the guest's libc.

Nothing captures through `--all`: it is a human-facing "describe this device"
dump, and a capture path is `S_FMT` → `REQBUFS` → `mmap` → `STREAMON` →
`DQBUF`, which never calls it. `ffmpeg`, OpenCV and any ordinary V4L2 client
are unaffected. Until the cause is found, ask for the parts:

```sh
v4l2-ctl -d /dev/video0 --info --get-fmt-video --list-formats-ext --list-ctrls
```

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
landscape frame is the top of the phone when it is held in portrait.

## What it is not

- **No raw sensor.** iOS exposes no bayer pattern, no exposure registers, no
  gain. `VIDIOC_G_CTRL` for brightness or exposure answers `EINVAL`: those are
  the system camera's, applied by iOS, invisible to the guest.
- **No other app's camera.** While another app is using the camera, iOS gives
  this one nothing and the session fails to start (`EIO`).
- **Not the app's own viewfinder.** The app has no camera UI of its own today;
  these nodes are the only route to the camera.

## Not in the Sound applet

A program holding a camera does **not** appear in the Workspace **Sound**
applet's list of open devices, and its **Stop** doesn't end a capture. The
gates are the two above: the iOS prompt, and the Settings switch — turning
**Guest Camera Access** off ends every capture immediately, which is the
device-level equivalent of the applet's **Stop** for audio. Closing the node
does the same for that one program.
