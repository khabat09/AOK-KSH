//
//  NotificationDevice.m
//  AOK-Workstation
//
//  /dev/notification: write a JSON object, iOS posts a local notification.
//

#import <Foundation/Foundation.h>
#import <UserNotifications/UserNotifications.h>
#include <ctype.h>
#include <string.h>
#include "fs/dev.h"
#include "fs/fd.h"
#include "fs/poll.h"
#include "kernel/errno.h"
#import "NotificationDevice.h"

// The longest JSON object we will look at. An 8 KB cap matches /dev/url's and
// exists so a guest cannot make the kernel allocate arbitrarily on its say-so.
#define NOTIFICATION_MAX_LEN 8192

// How long a write waits for iOS to answer whether the notification posted.
// addNotificationRequest is asynchronous and answers on the main thread; the
// wait is what lets the write report the truth instead of a byte count it has
// not earned. Bounded because a guest write must never become an unkillable
// wait on the UI thread -- and because the authorization prompt, when pending,
// must not block the write past this timeout.
#define NOTIFICATION_POST_TIMEOUT_SEC 5

// The default foreground presentation options when a write carries no "present"
// field: a banner, a Notification Center entry, and a sound -- the modern
// equivalent of the old UNNotificationPresentationOptionAlert | Sound default
// (Alert was deprecated into List | Banner). Including List as well as Banner
// makes the notification show on screen AND land in Notification Center, so a
// foreground notification is never silently dropped.
#define NOTIFICATION_DEFAULT_PRESENT (UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList | UNNotificationPresentationOptionSound)

// The most recent "present" array a write supplied, and whether one has ever
// been set. Writes come from guest task threads; the UNUserNotificationCenter
// delegate runs on the main thread, so this is guarded by a lock.
static NSLock *g_present_lock = nil;
static UNNotificationPresentationOptions g_present_options = NOTIFICATION_DEFAULT_PRESENT;
static BOOL g_present_set = NO;

static ssize_t notification_read(struct fd *UNUSED(fd), void *UNUSED(buf), size_t UNUSED(bufsize)) {
    // There is nothing to read back. End of file, not an error, like /dev/url.
    return 0;
}

// The UNUserNotificationCenter delegate. The app does not set a delegate
// anywhere today (verified by grep over the whole app tree), so this is the
// sole delegate. willPresentNotification answers with the most recent "present"
// options so a banner can show while iSH is on screen.
@interface AOKNotificationDelegate : NSObject <UNUserNotificationCenterDelegate>
@end

@implementation AOKNotificationDelegate
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
        willPresentNotification:(UNNotification *)notification
          withCompletionHandler:(void (^)(UNNotificationPresentationOptions options))completionHandler {
    UNNotificationPresentationOptions options = NOTIFICATION_DEFAULT_PRESENT;
    [g_present_lock lock];
    if (g_present_set)
        options = g_present_options;
    [g_present_lock unlock];
    completionHandler(options);
}
@end

// Parse a single top-level JSON object into a UNMutableNotificationContent.
// Returns the content on success, or a negated errno on failure.
//
// Recognized fields:
//   "title"  (string, required)   -- the notification's title
//   "body"   (string, required)   -- the notification's body
//   "sound"  (bool or string)     -- true => default sound; a string names a sound
//   "delay"  (number, seconds)    -- UNTimeIntervalNotificationTrigger
//   "id"     (string)             -- an identifier, so a later write with the same
//                                    id replaces any pending/delivered notification
//   "present" (array)             -- banner/sound/badge/list; a write with ONLY this
//                                    sets the default foreground presentation and posts
//                                    nothing (nil content means "don't post")
//
// On success, *out_content is set to the content (may be nil when the write is a
// present-only default), *out_present receives the parsed presentation options,
// *out_present_is_set whether a "present" field was present at all, *out_delay the
// delay in seconds (0 if none), and *out_id the identifier (nil if none).
static int notification_parse(NSDictionary *obj,
        UNMutableNotificationContent **out_content,
        UNNotificationPresentationOptions *out_present,
        BOOL *out_present_is_set,
        NSTimeInterval *out_delay,
        NSString **out_id) {
    *out_content = nil;
    *out_present = NOTIFICATION_DEFAULT_PRESENT;
    *out_present_is_set = NO;
    *out_delay = 0;
    *out_id = nil;

    id present = obj[@"present"];
    if (present != nil) {
        if (![present isKindOfClass:[NSArray class]])
            return _EINVAL;
        UNNotificationPresentationOptions options = 0;
        for (id entry in present) {
            if (![entry isKindOfClass:[NSString class]])
                return _EINVAL;
            NSString *s = entry;
            if ([s isEqualToString:@"banner"])
                options |= UNNotificationPresentationOptionBanner;
            else if ([s isEqualToString:@"sound"])
                options |= UNNotificationPresentationOptionSound;
            else if ([s isEqualToString:@"badge"])
                options |= UNNotificationPresentationOptionBadge;
            else if ([s isEqualToString:@"list"])
                options |= UNNotificationPresentationOptionList;
            else
                return _EINVAL;  // unknown presentation option
        }
        *out_present = options;
        *out_present_is_set = YES;
    }

    // If there are no title/body, this is a present-only write: it sets the
    // default foreground presentation options and posts nothing.
    id title = obj[@"title"];
    id body = obj[@"body"];
    if (title == nil && body == nil)
        return 0;

    if (![title isKindOfClass:[NSString class]] || ![body isKindOfClass:[NSString class]])
        return _EINVAL;
    NSString *titleStr = title;
    NSString *bodyStr = body;
    if (titleStr.length == 0 || bodyStr.length == 0)
        return _EINVAL;

    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = titleStr;
    content.body = bodyStr;

    id sound = obj[@"sound"];
    if (sound != nil) {
        if ([sound isKindOfClass:[NSNumber class]]) {
            // true => default sound; false => leave the content's sound unset
            // (the system default), i.e. a valid "no explicit sound override".
            if ([sound boolValue])
                content.sound = [UNNotificationSound defaultSound];
        } else if ([sound isKindOfClass:[NSString class]]) {
            NSString *soundName = sound;
            if (soundName.length == 0)
                return _EINVAL;
            content.sound = [UNNotificationSound soundNamed:soundName];
        } else {
            return _EINVAL;
        }
    }

    id delay = obj[@"delay"];
    if (delay != nil) {
        if (![delay isKindOfClass:[NSNumber class]])
            return _EINVAL;
        NSTimeInterval d = [delay doubleValue];
        if (d < 0)
            return _EINVAL;
        *out_delay = d;
    }

    id ident = obj[@"id"];
    if (ident != nil) {
        if (![ident isKindOfClass:[NSString class]])
            return _EINVAL;
        NSString *idStr = ident;
        if (idStr.length == 0)
            return _EINVAL;
        *out_id = idStr;
    }

    *out_content = content;
    return 0;
}

static ssize_t notification_write(struct fd *UNUSED(fd), const void *buf, size_t size) {
    if (size == 0)
        return 0;
    if (size > NOTIFICATION_MAX_LEN)
        return _EINVAL;

    // Trim trailing whitespace so `echo '{"title":...}' > /dev/notification`
    // works without the caller remembering -n; a bare newline is a no-op.
    const char *bytes = buf;
    size_t len = size;
    while (len > 0 && isspace((unsigned char) bytes[len - 1]))
        len--;
    if (len == 0)
        return (ssize_t) size;  // a bare newline is a no-op, not an error

    NSString *string = [[NSString alloc] initWithBytes:bytes
                                               length:len
                                             encoding:NSUTF8StringEncoding];
    if (string == nil)
        return _EINVAL;

    NSError *jsonError = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:[string dataUsingEncoding:NSUTF8StringEncoding]
                                                options:0
                                                  error:&jsonError];
    if (parsed == nil)
        return _EINVAL;  // invalid JSON
    if (![parsed isKindOfClass:[NSDictionary class]])
        return _EINVAL;  // must be a single JSON object

    UNMutableNotificationContent *content = nil;
    UNNotificationPresentationOptions present = NOTIFICATION_DEFAULT_PRESENT;
    BOOL present_is_set = NO;
    NSTimeInterval delay = 0;
    NSString *ident = nil;
    int err = notification_parse(parsed, &content, &present, &present_is_set, &delay, &ident);
    if (err != 0)
        return err;

    // Record the presentation options for the foreground delegate when this write
    // carried a "present" field; a write without one leaves the stored value (and
    // the banner+sound default) untouched. Do this on the main thread (where the
    // delegate runs) under the lock, before we possibly post, so the delegate
    // always sees the most recent value.
    if (present_is_set) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [g_present_lock lock];
            g_present_options = present;
            g_present_set = YES;
            [g_present_lock unlock];
        });
    }

    // A present-only write (no title/body) sets the default presentation and
    // posts nothing; report success.
    if (content == nil)
        return (ssize_t) size;

    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];

    // A request needs a non-nil identifier. When the write carried no "id", make
    // a unique one so every notification is its own request.
    NSString *requestId = ident;
    if (requestId == nil)
        requestId = [[NSUUID UUID] UUIDString];

    UNNotificationRequest *request;
    if (delay > 0) {
        UNTimeIntervalNotificationTrigger *trigger =
            [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:delay repeats:NO];
        request = [UNNotificationRequest requestWithIdentifier:requestId
                                                       content:content
                                                       trigger:trigger];
    } else {
        request = [UNNotificationRequest requestWithIdentifier:requestId
                                                       content:content
                                                       trigger:nil];
    }

    // Authorization is requested lazily, the first time a write actually needs to
    // post (never at app launch). requestAuthorization presents a prompt; its
    // completion handler does not fire until the user answers, which is usually
    // longer than the write timeout. So the post is chained INTO that completion
    // handler: the write itself returns _ETIMEDOUT while the prompt is pending
    // (per the timeout contract), but the notification still comes through once
    // the user allows it -- otherwise the one write that triggered the prompt
    // would silently drop its notification.
    static BOOL authRequested = NO;
    BOOL needsAuth = NO;
    [g_present_lock lock];
    needsAuth = !authRequested;
    [g_present_lock unlock];

    // The result is shared with the async completion handlers. It is an object,
    // not a stack BOOL, so that after a timeout (this function returns, the
    // handlers still run later) they mutate live storage rather than a dangling
    // variable.
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);

    void (^postIfAuthorized)(BOOL) = ^(BOOL granted) {
        if (!granted) {
            result[@"posted"] = @NO;
            dispatch_semaphore_signal(done);
            return;
        }
        [center addNotificationRequest:request
                 withCompletionHandler:^(NSError *requestError) {
            result[@"posted"] = @(requestError == nil);
            dispatch_semaphore_signal(done);
        }];
    };

    if (needsAuth) {
        [g_present_lock lock];
        authRequested = YES;
        [g_present_lock unlock];
        // Both requestAuthorization and addNotificationRequest must run on the
        // main thread; a guest write arrives on whichever task thread made the
        // syscall.
        dispatch_async(dispatch_get_main_queue(), ^{
            [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                                  completionHandler:^(BOOL granted, NSError *authError) {
                postIfAuthorized(granted);
            }];
        });
    } else {
        // Already asked before; read the current status and post if authorized.
        dispatch_async(dispatch_get_main_queue(), ^{
            [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
                postIfAuthorized(settings.authorizationStatus == UNAuthorizationStatusAuthorized);
            }];
        });
    }

    dispatch_time_t deadline =
        dispatch_time(DISPATCH_TIME_NOW, (int64_t) NOTIFICATION_POST_TIMEOUT_SEC * NSEC_PER_SEC);
    if (dispatch_semaphore_wait(done, deadline) != 0)
        return _ETIMEDOUT;

    return [result[@"posted"] boolValue] ? (ssize_t) size : _EPERM;
}

static int notification_poll(struct fd *UNUSED(fd)) {
    // Write-only, like /dev/url: a write will never block.
    return POLL_WRITE;
}

// Install the foreground-presentation delegate and the lock that guards the
// stored options. Called once at app launch (AppDelegate's
// didFinishLaunchingWithOptions) so the delegate is in place before any
// notification is ever delivered; called again from open() as a safety net for
// the command-line build that does not run the app delegate. Idempotent.
//
// UNUserNotificationCenter.delegate is a WEAK property, so the delegate must be
// held by a strong static or it is deallocated the moment setup returns and
// willPresentNotification never fires -- a foreground notification with a nil
// delegate is suppressed entirely. Keeping it alive is what lets a notification
// show while iSH is on screen.
void notification_install_delegate(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_present_lock = [[NSLock alloc] init];
        // setDelegate is documented as an application/main-thread concern; a
        // guest open arrives on a task thread. Run it on the main thread now if
        // we are already there, otherwise queue it -- either way it lands before
        // any notification a guest write can produce (main queue is FIFO).
        void (^install)(void) = ^{
            // Held by a strong static: delegate is a WEAK property, so a local
            // would be freed on return and willPresentNotification would never
            // fire (a foreground notification with a nil delegate is dropped).
            static AOKNotificationDelegate *strongDelegate = nil;
            strongDelegate = [[AOKNotificationDelegate alloc] init];
            [[UNUserNotificationCenter currentNotificationCenter] setDelegate:strongDelegate];
        };
        if ([NSThread isMainThread])
            install();
        else
            dispatch_async(dispatch_get_main_queue(), install);
    });
}

static int notification_open(int UNUSED(major), int UNUSED(minor), struct fd *UNUSED(fd)) {
    // Ensure the foreground delegate is installed (already done at app launch in
    // the iOS app; this covers the command-line build).
    notification_install_delegate();
    return 0;
}

struct dev_ops notification_dev = {
    .open = notification_open,
    .fd.read = notification_read,
    .fd.write = notification_write,
    .fd.poll = notification_poll,
};
