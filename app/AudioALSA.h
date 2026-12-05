#ifndef AUDIO_ALSA_H
#define AUDIO_ALSA_H

#include "fs/dev.h"

// /dev/snd: a small ALSA surface over the same audio cores /dev/dsp and
// /dev/mic already use. Three dynamic devices:
//
//   controlC0   card/PCM enumeration, the ioctls alsa-lib issues while it
//               opens a hw PCM (snd_ctl_hw_open + prefer_subdevice)
//   pcmC0D0p    playback, S16_LE, 8-48 kHz, 1-2 channels, RW interleaved
//   pcmC0D0c    capture, the same, over AudioCapture
//
// The ioctl subset is the one alsa-lib's `hw` plugin needs (and therefore
// every plugin above it: plug, default, dmix...). `mmap` is deliberately not
// offered: the status and control pages are exposed through SYNC_PTR instead,
// which alsa-lib falls back to automatically when mmap fails.
extern const struct dev_ops alsa_control_dev;
extern const struct dev_ops alsa_pcm_playback_dev;
extern const struct dev_ops alsa_pcm_capture_dev;

#endif
