#include "fs/dev.h"

// /dev/video0 and /dev/video1: a V4L2 capture node backed by the iOS camera.
// One dev_ops serves both; the minor number chooses which camera. The device
// is a thin V4L2 surface over CameraCapture, which owns the session, the
// permission and the frames.
extern const struct dev_ops video_dev;

// Whether those nodes exist in this build on this device: the app registers
// them at boot, and only where a camera is present. The command-line build has
// no camera and no CameraDevice.m, so it never links this. Its answer reaches
// the core through camera_sysfs_available() (fs/camera.c), which fs/proc/root.c
// uses for the nodes' sysfs identity -- the /sys/dev/char/<maj>:<min>/uevent
// v4l2-ctl reads before it will touch the node at all.
bool camera_nodes_available(bool front);
