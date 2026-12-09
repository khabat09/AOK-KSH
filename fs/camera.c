#include <stdbool.h>

#include "fs/camera.h"

// Whether /dev/video0 (front = false, the back camera) and /dev/video1
// (front = true) exist.
//
// The nodes themselves are the app's (app/CameraDevice.m over
// app/CameraCapture.m), because iOS gives an app no sensor, only an
// AVCaptureSession: the command-line build has nothing to back a camera node
// with and never creates one. What the core still has to know is whether they
// are there, because their sysfs identity lives in fs/proc/root.c -- and that
// identity is not cosmetic. v4l2-ctl does not probe a node: it opens
// /sys/dev/char/<maj>:<min>/uevent and refuses outright, with "Unable to
// detect what device /dev/video0 is", if DEVNAME there does not name a video
// device (utils/common/media-info.cpp, mi_media_detect_type). ffmpeg asks
// QUERYCAP directly and never looks.
//
// So this follows the build flag the way the GPU's follows ISH_VIRTGPU: the
// app sets -Dcamera (AOK_CAMERA in app/iSH.xcconfig), and everything else --
// the CLI, the Simulator's meson build -- answers no. It is a build fact
// rather than a runtime probe on purpose: without the app there is no
// AVFoundation to ask, and a node that cannot open would be a lie about the
// hardware.
#ifdef ISH_CAMERA
#include "CameraDevice.h"   // the app's: hardwareAvailableForPosition, at boot

bool camera_sysfs_available(bool front) {
    // The same per-position test AppDelegate uses to decide what to register,
    // so /sys never describes a node that is not in /dev.
    return camera_nodes_available(front);
}
#else
bool camera_sysfs_available(bool front) {
    (void) front;
    return false;
}
#endif
