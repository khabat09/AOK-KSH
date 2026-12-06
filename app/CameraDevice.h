#include "fs/dev.h"

// /dev/video0 and /dev/video1: a V4L2 capture node backed by the iOS camera.
// One dev_ops serves both; the minor number chooses which camera. The device
// is a thin V4L2 surface over CameraCapture, which owns the session, the
// permission and the frames.
extern const struct dev_ops video_dev;
