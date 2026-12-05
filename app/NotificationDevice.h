//
//  NotificationDevice.h
//  AOK-Workstation
//
//  /dev/notification: write a JSON notification, iOS shows it.
//

#ifndef NotificationDevice_h
#define NotificationDevice_h

#include "fs/dev.h"

// The /dev/notification character device. Writing a JSON object to it posts a
// local notification through UNUserNotificationCenter. The device is write-only,
// like /dev/url: reads return nothing and poll says POLL_WRITE.
//
// This is a device rather than a command for the same reason /dev/url and
// /dev/clipboard are: it is "something only the host can do", it composes with
// redirection the way a shell expects, and it needs no binary in the guest
// filesystem.
extern struct dev_ops notification_dev;

// Install the UNUserNotificationCenter delegate that presents a notification
// while the app is in the foreground (banner + Notification Center entry + sound
// by default, or whatever the most recent "present" field asked for). Call once
// from the app delegate at launch; it is idempotent and also called lazily from
// the device's open().
void notification_install_delegate(void);

#endif /* NotificationDevice_h */
