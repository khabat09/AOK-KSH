#ifndef FS_CAMERA_H
#define FS_CAMERA_H

#include <stdbool.h>

// Whether /dev/video0 and /dev/video1 exist in this build on this device.
//
// The nodes are the app's (app/CameraDevice.m), and the app registers each
// one only where that camera is present; the core needs to know, because their
// sysfs identity is published by fs/proc/root.c, and v4l2-ctl refuses a node
// it cannot find under /sys/dev/char before it issues any ioctl at all.
// `front` selects which node: false is /dev/video0 (the back camera), true is
// /dev/video1. fs/camera.c has the rest.
bool camera_sysfs_available(bool front);

#endif
