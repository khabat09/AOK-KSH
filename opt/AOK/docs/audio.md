# Audio: `/dev/dsp`, `/dev/mic` and ALSA `/dev/snd`

AOK-Workstation gives the guest three ways to make and take audio. They all run on
the same two host audio cores (`AudioOutput` for playback, `AudioCapture` for
recording), so whichever one a program picks, it is talking to the iOS audio
session underneath.

The nodes are created on the app's main root at boot (`AppDelegate.m`); the
command-line emulator creates the standard set itself but not these.

## `/dev/dsp` — OSS playback

A raw OSS-style playback device. Open it, optionally set format/speed/channels
with `SNDCTL_DSP_SETFMT`, `SNDCTL_DSP_SPEED`, `SNDCTL_DSP_CHANNELS` (or
`SNDCTL_DSP_STEREO`), then write PCM bytes. It also understands
`SNDCTL_DSP_GETOSPACE`, `SNDCTL_DSP_GETBLKSIZE`, `SNDCTL_DSP_GETFMTS`,
`SNDCTL_DSP_RESET`, `SNDCTL_DSP_SYNC` and `SNDCTL_DSP_POST`. A written buffer
that begins with a RIFF/WAVE header is recognised and its `fmt ` chunk is
applied, so `cat file.wav > /dev/dsp` works. Only signed 16-bit little-endian
is accepted; 8–48 kHz, one or two channels.

```sh
cat tune.wav > /dev/dsp
```

## `/dev/mic` — raw capture

Read-only, 0444. 48 kHz mono signed 16-bit little-endian, no ioctls. Every
reader shares one capture stream; the first `open()` asks for microphone
permission. Handy for quick tests, awkward for anything that needs a specific
sample rate.

```sh
dd if=/dev/mic of=rec.raw bs=4096 count=100
```

## `/dev/snd` — ALSA

This is the one most guest audio software speaks. Three nodes:

| node | purpose |
| --- | --- |
| `/dev/snd/controlC0` | card and PCM enumeration (`aplay -l`, `snd_card_next`) |
| `/dev/snd/pcmC0D0p` | playback (`aplay`, `paplay`, games, browsers) |
| `/dev/snd/pcmC0D0c` | capture (`arecord`) |

It advertises a single PCM device (card 0, device 0) with:

- signed 16-bit little-endian, **interleaved** samples;
- one or two channels;
- 8000–48000 Hz.

`mmap` is deliberately not offered; the kernel status/control pages are
served through `SNDRV_PCM_IOCTL_SYNC_PTR`, which alsa-lib falls back to on its
own when `mmap` fails. Everything above the `hw` plugin still works, and the
`default` device is `plug` → `hw`, so `aplay file.wav` converts any common
format/sample-rate/channel count to the above. `plughw:0,0` and `hw:0,0` are
both available.

`alsa-utils` is enough to try it:

```sh
apk add alsa-utils        # Alpine;  apt install alsa-utils  on Devuan/Ubuntu
aplay -l                  # lists card 0, "AOK Audio"
speaker-test -c 2 -t sine -l 1
aplay tune.wav
arecord -d 5 -f S16_LE -r 48000 -c 1 rec.wav
```

Notes:

- Only one capture stream exists. If `/dev/mic` (or a second capture client)
  already holds it at a different rate or channel count, opening
  `pcmC0D0c` fails with `EBUSY` rather than silently changing the running
  stream.
- The "hardware" is a pull-based AudioQueue that renders silence when nothing
  is queued, so a momentarily empty playback buffer is not reported as an
  underrun.
- Programs that write straight to `/dev/snd/pcmC0D0p` with `write(2)` are
  supported too; they do not have to go through alsa-lib.
