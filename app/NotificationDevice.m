//
//  NotificationDevice.m
//  AOK-Workstation
//
//  /dev/notification: write a JSON object, iOS posts a local notification.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#include <CoreFoundation/CoreFoundation.h>
#include <ctype.h>
#include <math.h>
#include <os/lock.h>
#include <string.h>
#include "fs/dev.h"
#include "fs/fd.h"
#include "fs/poll.h"
#include "kernel/errno.h"
#include "kernel/fs.h"
#include "kernel/task.h"
#include "kernel/net_ns.h"
#import "NotificationDevice.h"

// The longest JSON object we will look at. The old 8 KB cap was enough for
// text; "imageBase64" allows a 10 MB image, whose base64 encoding is about
// 13.4 MB, so the cap is raised. A guest still cannot make the kernel allocate
// more than this on a write, and the decoded image has its own 10 MB limit.
#define NOTIFICATION_MAX_LEN (16 * 1024 * 1024)
#define NOTIFICATION_MAX_IMAGE_BYTES (10 * 1024 * 1024)

// Whether an incomplete document that ended in whitespace is a truncated
// document or a chunk of a longer one. The bytes cannot tell: `echo
// '{"title":"abc"'` and a `cat` block that happens to end after indentation are
// the same shape. Size can: a write below 512 bytes is one deliberate write
// (an echo or printf of a truncated object is far smaller), while 512 is the
// smallest PIPE_BUF POSIX guarantees, so a write at least that large can be --
// and from cat, dd or jq usually is -- a chunk of a stream. Below this, an
// incomplete write that ends in whitespace is rejected; at or above it, the
// write is held for the rest of the document, which is what lets a
// pretty-printed file be piped in.
#define NOTIFICATION_SINGLE_WRITE_MAX 512

// Fetched images and sounds share the same idea: the guest names a resource,
// the device resolves it and hands iOS bytes. A sound is small, so its limit
// is far below the image one.
#define NOTIFICATION_MAX_SOUND_BYTES (8 * 1024 * 1024)

// Distinct button sets the writer can create. Each is a category plus its
// action-URL table, kept in memory so a later identical write reuses it. The
// system already stores the categories a pending notification needs, so
// evicting an old in-memory copy only costs a re-registration later.
#define NOTIFICATION_REGISTRY_LIMIT 128

// One write is normally a complete JSON document, but a large one (a 10 MB
// imageBase64 is about 13.4 MB of JSON) arrives split across several write()
// calls when it comes from cat reading a file or pumping a pipe. An
// unterminated document is held per open descriptor until the rest arrives.
// This bounds the total held across descriptors.
#define NOTIFICATION_BUFFER_TOTAL_LIMIT (64 * 1024 * 1024)

// A partial document that is not completed within this many seconds is
// discarded, so a descriptor left with an incomplete object does not swallow
// all later writes. The age is checked on each new write.
#define NOTIFICATION_BUFFER_MAX_AGE_SEC 10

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

// Categories for notification buttons. The system stores categories itself,
// so a category registered for a pending notification survives an app restart;
// registration below merges with what the system already has rather than
// replacing it. The action-URL table is how a tapped button finds the URL it
// was created with (UNNotificationAction has no userInfo of its own).
static NSLock *g_registry_lock = nil;
// Guards the NSUserDefaults read-modify-write of the action-URL table. It is
// separate from g_registry_lock because that one must not be held during disk
// I/O, and two concurrent writes with different button sets would otherwise
// both read the old table and the later setObject would drop the other's URLs.
static NSLock *g_defaults_lock = nil;
static dispatch_queue_t g_registry_queue = nil;
static NSMutableDictionary<NSString *, UNNotificationCategory *> *g_categories = nil;
static NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *g_action_urls = nil;
static NSMutableSet<NSString *> *g_registered_categories = nil;

// Category registration is get -> merge -> set, and the system has no
// synchronous getter. These queue the whole triple so one registration
// finishes before the next starts; otherwise two writers merge into the same
// snapshot and the later set drops the other's category.
typedef void (^AOKCategoryJob)(void (^done)(void));
static NSMutableArray<AOKCategoryJob> *g_category_jobs = nil;
static BOOL g_category_job_active = NO;

// Custom buttons are delivered after the app may have been killed, so their
// URLs are kept in NSUserDefaults as well as in memory. The system keeps the
// category itself; this is only the action-id-to-URL table that goes with it.
static NSString *const kNotificationActionURLsDefaultsKey = @"AOKNotificationActionURLs";

static void notification_registry_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_registry_lock = [NSLock new];
        g_defaults_lock = [NSLock new];
        g_registry_queue = dispatch_queue_create("app.ish.iSH-AOK.notification-categories",
                                                 DISPATCH_QUEUE_SERIAL);
        g_categories = [NSMutableDictionary dictionary];
        g_action_urls = [NSMutableDictionary dictionary];
        g_registered_categories = [NSMutableSet set];
        g_category_jobs = [NSMutableArray array];
    });
}

// Runs on g_registry_queue.
static void notification_category_pump(void) {
    if (g_category_job_active || g_category_jobs.count == 0)
        return;
    g_category_job_active = YES;
    AOKCategoryJob job = g_category_jobs.firstObject;
    [g_category_jobs removeObjectAtIndex:0];
    job(^{
        dispatch_async(g_registry_queue, ^{
            g_category_job_active = NO;
            notification_category_pump();
        });
    });
}

// Caller holds g_registry_lock. Bound every table a writer can grow.
// Collect victims first to avoid mutating during enumeration.
static void notification_registry_trim(NSString *keep) {
    NSMutableArray<NSString *> *victims = [NSMutableArray array];
    
    for (NSString *key in g_categories) {
        if (![key isEqualToString:keep])
            [victims addObject:key];
    }
    for (NSString *victim in victims) {
        if (g_categories.count <= NOTIFICATION_REGISTRY_LIMIT)
            break;
        [g_categories removeObjectForKey:victim];
        [g_action_urls removeObjectForKey:victim];
        [g_registered_categories removeObject:victim];
    }
    victims = [NSMutableArray array];
    
    for (NSString *key in g_registered_categories) {
        if (![key isEqualToString:keep])
            [victims addObject:key];
    }
    for (NSString *victim in victims) {
        if (g_registered_categories.count <= NOTIFICATION_REGISTRY_LIMIT)
            break;
        [g_registered_categories removeObject:victim];
    }
}

// The UNUserNotificationCenter delegate. The app does not set a delegate
// anywhere today (verified by grep over the whole app tree), so this is the
// sole delegate. willPresentNotification answers with the most recent "present"
// options so a banner can show while iSH is on screen; the response method
// opens the "url" of a tapped notification or action.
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

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
 didReceiveNotificationResponse:(UNNotificationResponse *)response
          withCompletionHandler:(void (^)(void))completionHandler {
    notification_registry_init();

    NSString *category = response.notification.request.content.categoryIdentifier;
    NSString *action = response.actionIdentifier;
    NSString *urlString = nil;

    if ([action isEqualToString:UNNotificationDefaultActionIdentifier]) {
        // A plain tap: the notification's own "url", stored in userInfo.
        id value = response.notification.request.content.userInfo[@"url"];
        if ([value isKindOfClass:[NSString class]])
            urlString = value;
    } else if (![action isEqualToString:UNNotificationDismissActionIdentifier]) {
        // A custom button: the URL is in the category's action table.
        [g_registry_lock lock];
        urlString = g_action_urls[category][action];
        [g_registry_lock unlock];
        if (urlString == nil) {
            // The notification may have been delivered after an app restart;
            // fall back to the copy kept in NSUserDefaults.
            NSDictionary *stored = [NSUserDefaults.standardUserDefaults
                dictionaryForKey:kNotificationActionURLsDefaultsKey];
            id value = stored[category][action];
            if ([value isKindOfClass:[NSString class]])
                urlString = value;
        }
    }

    if (urlString.length > 0) {
        NSURL *url = [NSURL URLWithString:urlString];
        if (url != nil) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
            });
        }
    }
    completionHandler();
}
@end

// Everything a write describes, parsed but not yet posted. content is nil for
// a present-only write, which sets the foreground options and posts nothing.
@interface AOKNotificationSpec : NSObject
@property (nonatomic) UNMutableNotificationContent *content;
@property (nonatomic) NSTimeInterval delay;
@property (nonatomic) BOOL repeats;
@property (nonatomic) NSDate *at;
@property (nonatomic) NSString *identifier;
@property (nonatomic) NSURL *imageURL;
@property (nonatomic) NSData *imageData;
// A guest path, resolved through the VFS when the write is processed. Kept as
// a path rather than bytes so a muted write does no filesystem I/O.
@property (nonatomic) NSString *soundPath;
// A clear-only write: removes every pending and delivered notification, the
// icon badge and the app's own history. content is nil for it too.
@property (nonatomic) BOOL clears;
@end

@implementation AOKNotificationSpec
@end

static int notification_string_value(id value, NSString **out) {
    if (value == nil) {
        *out = nil;
        return 0;
    }
    if (![value isKindOfClass:[NSString class]])
        return _EINVAL;
    *out = value;
    return 0;
}

static int notification_bool_value(id value, BOOL *out) {
    if (![value isKindOfClass:[NSNumber class]])
        return _EINVAL;
    *out = [value boolValue];
    return 0;
}

// JSON true/false arrive as NSNumber too. Fields that mean a number must not
// quietly turn `true` into 1.
static BOOL notification_is_boolean(id value) {
    return [value isKindOfClass:[NSNumber class]] &&
           CFGetTypeID((__bridge CFTypeRef) value) == CFBooleanGetTypeID();
}

static int notification_uint_value(id value, unsigned long long *out) {
    if (![value isKindOfClass:[NSNumber class]] || notification_is_boolean(value))
        return _EINVAL;
    double number = [value doubleValue];
    if (!isfinite(number) || number < 0 || number != floor(number) ||
            number >= (double) NSIntegerMax)
        return _EINVAL;
    *out = (unsigned long long) number;
    return 0;
}

// userInfo must be a property list: strings, numbers, dates, data, and arrays
// or dictionaries of those. JSON's null is not one, and iOS rejects a request
// carrying it rather than dropping the value, so it is refused up front.
static BOOL notification_plist_safe(id value) {
    if ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNumber class]] ||
            [value isKindOfClass:[NSDate class]] || [value isKindOfClass:[NSData class]])
        return YES;
    if ([value isKindOfClass:[NSArray class]]) {
        for (id entry in value) {
            if (!notification_plist_safe(entry))
                return NO;
        }
        return YES;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        for (id key in value) {
            if (![key isKindOfClass:[NSString class]] || !notification_plist_safe(value[key]))
                return NO;
        }
        return YES;
    }
    return NO;  // NSNull in particular
}

static void notification_hash_string(uint64_t *hash, NSString *string) {
    const char *byte = string.UTF8String;
    while (byte != NULL && *byte != '\0') {
        *hash ^= (uint64_t) (unsigned char) *byte++;
        *hash *= 1099511628211ULL;
    }
    *hash ^= 0x1f;
    *hash *= 1099511628211ULL;
}

// A category identifier that is stable for the same set of buttons, so a later
// write with the same actions reuses the category instead of piling up new
// ones. The system stores categories across launches; the identifier must not
// depend on anything process-local.
static NSString *notification_category_identifier(NSArray *actions) {
    uint64_t hash = 1469598103934665603ULL;
    for (NSDictionary *action in actions) {
        for (NSString *key in @[@"id", @"title", @"url"]) {
            id value = action[key];
            if ([value isKindOfClass:[NSString class]])
                notification_hash_string(&hash, value);
            else
                notification_hash_string(&hash, @"");
        }
        for (NSString *key in @[@"destructive", @"foreground", @"auth"])
            notification_hash_string(&hash, [action[key] boolValue] ? @"1" : @"0");
    }
    return [NSString stringWithFormat:@"aok.actions.%016llx", (unsigned long long) hash];
}

static int notification_parse_actions(id raw, AOKNotificationSpec *spec) {
    if (![raw isKindOfClass:[NSArray class]])
        return _EINVAL;
    NSArray *array = raw;
    if (array.count > 10)
        return _EINVAL;
    if (array.count == 0)
        return 0;

    NSMutableArray<UNNotificationAction *> *actions =
        [NSMutableArray arrayWithCapacity:array.count];
    NSMutableDictionary<NSString *, NSString *> *urls = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    for (id entry in array) {
        if (![entry isKindOfClass:[NSDictionary class]])
            return _EINVAL;
        NSDictionary *button = entry;

        NSString *identifier = nil;
        NSString *title = nil;
        NSString *urlString = nil;
        int err = notification_string_value(button[@"id"], &identifier);
        if (err != 0)
            return err;
        err = notification_string_value(button[@"title"], &title);
        if (err != 0)
            return err;
        err = notification_string_value(button[@"url"], &urlString);
        if (err != 0)
            return err;
        if (identifier.length == 0 || title.length == 0)
            return _EINVAL;
        if ([seen containsObject:identifier])
            return _EINVAL;
        [seen addObject:identifier];

        BOOL destructive = NO;
        BOOL foreground = NO;
        BOOL auth = NO;
        if (button[@"destructive"] != nil) {
            err = notification_bool_value(button[@"destructive"], &destructive);
            if (err != 0)
                return err;
        }
        if (button[@"foreground"] != nil) {
            err = notification_bool_value(button[@"foreground"], &foreground);
            if (err != 0)
                return err;
        }
        if (button[@"auth"] != nil) {
            err = notification_bool_value(button[@"auth"], &auth);
            if (err != 0)
                return err;
        }

        UNNotificationActionOptions options = 0;
        if (destructive)
            options |= UNNotificationActionOptionDestructive;
        if (foreground)
            options |= UNNotificationActionOptionForeground;
        if (auth)
            options |= UNNotificationActionOptionAuthenticationRequired;
        if (urlString != nil) {
            if (urlString.length == 0)
                return _EINVAL;
            NSURL *url = [NSURL URLWithString:urlString];
            if (url.scheme.length == 0)
                return _EINVAL;
            urls[identifier] = urlString;
            // A button with a URL has to bring the app forward to open it.
            options |= UNNotificationActionOptionForeground;
        }

        [actions addObject:[UNNotificationAction actionWithIdentifier:identifier
                                                                title:title
                                                              options:options]];
    }

    NSString *categoryIdentifier = notification_category_identifier(array);
    UNNotificationCategory *category =
        [UNNotificationCategory categoryWithIdentifier:categoryIdentifier
                                               actions:actions
                                     intentIdentifiers:@[]
                                               options:UNNotificationCategoryOptionNone];
    notification_registry_init();
    [g_registry_lock lock];
    g_categories[categoryIdentifier] = category;
    g_action_urls[categoryIdentifier] = urls;
    notification_registry_trim(categoryIdentifier);
    [g_registry_lock unlock];

    spec.content.categoryIdentifier = categoryIdentifier;
    return 0;
}

// Accept both a bare base64 string and a data: URI. 10 MB decoded, matching
// the documented imageBase64 limit.
static NSData *notification_base64_image(NSString *string) {
    if ([string hasPrefix:@"data:"]) {
        NSRange comma = [string rangeOfString:@","];
        if (comma.location == NSNotFound)
            return nil;
        string = [string substringFromIndex:comma.location + 1];
    }
    NSData *data = [[NSData alloc] initWithBase64EncodedString:string
                                                       options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (data.length == 0 || data.length > NOTIFICATION_MAX_IMAGE_BYTES)
        return nil;
    return data;
}

static NSDate *notification_parse_date(NSString *string) {
    NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
    formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime |
                              NSISO8601DateFormatWithFractionalSeconds;
    NSDate *date = [formatter dateFromString:string];
    if (date == nil) {
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
        date = [formatter dateFromString:string];
    }
    return date;
}

// Parse a single top-level JSON object into an AOKNotificationSpec. Returns 0
// and fills *out_spec, or a negated errno on failure.
//
// Recognized fields (title/body are required unless this is a present-only
// write):
//   title, subtitle, body        -- text; "message" and "text" alias "body"
//   sound                        -- true for the default sound, or a path to a
//                                   CAF/AIFF/WAV file in the guest filesystem
//                                   (relative to the writer's directory)
//   badge                        -- integer; 0 clears
//   level                        -- passive/active/timeSensitive
//   relevance                    -- 0 to 1
//   thread                       -- group identifier
//   summary, summaryCount        -- grouped-summary text and count
//   target                       -- target content identifier
//   id                           -- replaces an earlier notification with the same id
//   delay                        -- seconds; repeat requires at least 60
//   repeat                       -- repeat every delay seconds
//   at                           -- ISO 8601 or unix seconds; not with delay
//   url                          -- opened when the notification is tapped
//   image                        -- https URL of a PNG/JPEG/GIF
//   imageBase64                  -- the same image as data (max 10 MB)
//   actions                      -- up to 10 {id,title,url,destructive,foreground,auth}
//   data                         -- a JSON object stored in the notification's userInfo
//   present                      -- banner/sound/badge/list; a write with ONLY this
//                                   sets the foreground presentation and posts nothing
//   clear                        -- true wipes every pending and delivered
//                                   notification, the icon badge and the history;
//                                   it must be the only field
static int notification_parse(NSDictionary *obj,
        AOKNotificationSpec **out_spec,
        UNNotificationPresentationOptions *out_present,
        BOOL *out_present_is_set) {
    *out_spec = nil;
    *out_present = NOTIFICATION_DEFAULT_PRESENT;
    *out_present_is_set = NO;

    // A clear-only write removes everything instead of posting. It has to stand
    // alone: a write that also names a notification would be two jobs with no
    // sane order ("post this" and "remove everything"). clear:false is a no-op
    // so a script can pass a variable without a branch.
    id clear = obj[@"clear"];
    if (clear != nil) {
        if (!notification_is_boolean(clear))
            return _EINVAL;
        if (obj.count > 1)
            return _EINVAL;
        AOKNotificationSpec *spec = [AOKNotificationSpec new];
        spec.clears = [clear boolValue];
        *out_spec = spec;
        return 0;
    }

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

    NSString *title = nil;
    NSString *subtitle = nil;
    NSString *body = nil;
    NSString *message = nil;
    NSString *text = nil;
    int err;
    if ((err = notification_string_value(obj[@"title"], &title)) != 0)
        return err;
    if ((err = notification_string_value(obj[@"subtitle"], &subtitle)) != 0)
        return err;
    if ((err = notification_string_value(obj[@"body"], &body)) != 0)
        return err;
    if ((err = notification_string_value(obj[@"message"], &message)) != 0)
        return err;
    if ((err = notification_string_value(obj[@"text"], &text)) != 0)
        return err;
    if (body == nil)
        body = message;
    if (body == nil)
        body = text;

    // A present-only write sets the foreground presentation and posts nothing.
    // Anything else needs at least one of title/body, per the documented schema.
    if (title == nil && body == nil) {
        if (!*out_present_is_set)
            return _EINVAL;
        // Nothing is posted, so a field describing a notification here would be
        // silently discarded. Reject it instead of pretending it did something.
        for (NSString *key in @[@"subtitle", @"sound", @"badge", @"level",
                                @"relevance", @"thread", @"summary", @"summaryCount",
                                @"target", @"actions", @"data", @"image",
                                @"imageBase64", @"delay", @"repeat", @"at", @"id",
                                @"url"]) {
            if (obj[key] != nil)
                return _EINVAL;
        }
        *out_spec = [AOKNotificationSpec new];
        return 0;
    }
    if (title.length == 0 && body.length == 0)
        return _EINVAL;

    AOKNotificationSpec *spec = [AOKNotificationSpec new];
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    spec.content = content;
    content.title = title ?: @"";
    content.subtitle = subtitle ?: @"";
    content.body = body ?: @"";

    id sound = obj[@"sound"];
    if (sound != nil) {
        if ([sound isKindOfClass:[NSNumber class]]) {
            // true => default sound; false => leave the content's sound unset
            // (the system default), i.e. a valid "no explicit sound override".
            if ([sound boolValue])
                content.sound = [UNNotificationSound defaultSound];
        } else if ([sound isKindOfClass:[NSString class]]) {
            // A path in the guest's own filesystem. It is read and installed
            // when the write is processed, not here: parsing stays pure, and a
            // muted write must not touch the filesystem.
            if ([sound length] == 0)
                return _EINVAL;
            spec.soundPath = sound;
        } else {
            return _EINVAL;
        }
    }

    id badge = obj[@"badge"];
    if (badge != nil) {
        unsigned long long value;
        if ((err = notification_uint_value(badge, &value)) != 0)
            return err;
        content.badge = @(value);
    }

    id level = obj[@"level"];
    if (level != nil) {
        if (![level isKindOfClass:[NSString class]])
            return _EINVAL;
        if ([level isEqualToString:@"passive"])
            content.interruptionLevel = UNNotificationInterruptionLevelPassive;
        else if ([level isEqualToString:@"active"])
            content.interruptionLevel = UNNotificationInterruptionLevelActive;
        else if ([level isEqualToString:@"timeSensitive"])
            content.interruptionLevel = UNNotificationInterruptionLevelTimeSensitive;
        else
            return _EINVAL;
    }

    id relevance = obj[@"relevance"];
    if (relevance != nil) {
        if (![relevance isKindOfClass:[NSNumber class]] || notification_is_boolean(relevance))
            return _EINVAL;
        double value = [relevance doubleValue];
        if (!isfinite(value) || value < 0 || value > 1)
            return _EINVAL;
        content.relevanceScore = value;
    }

    NSString *thread = nil;
    if ((err = notification_string_value(obj[@"thread"], &thread)) != 0)
        return err;
    if (thread != nil) {
        if (thread.length == 0)
            return _EINVAL;
        content.threadIdentifier = thread;
    }

    NSString *summary = nil;
    if ((err = notification_string_value(obj[@"summary"], &summary)) != 0)
        return err;
    if (summary != nil) {
        if (summary.length == 0)
            return _EINVAL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        content.summaryArgument = summary;
#pragma clang diagnostic pop
    }
    id summaryCount = obj[@"summaryCount"];
    if (summaryCount != nil) {
        unsigned long long count;
        if ((err = notification_uint_value(summaryCount, &count)) != 0)
            return err;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        content.summaryArgumentCount = (NSUInteger) count;
#pragma clang diagnostic pop
    }

    NSString *target = nil;
    if ((err = notification_string_value(obj[@"target"], &target)) != 0)
        return err;
    if (target != nil) {
        if (target.length == 0)
            return _EINVAL;
        content.targetContentIdentifier = target;
    }

    NSMutableDictionary *userInfo = nil;
    id data = obj[@"data"];
    if (data != nil) {
        if (![data isKindOfClass:[NSDictionary class]] || !notification_plist_safe(data))
            return _EINVAL;
        userInfo = [data mutableCopy];
    }
    NSString *urlString = nil;
    if ((err = notification_string_value(obj[@"url"], &urlString)) != 0)
        return err;
    if (urlString != nil) {
        if (urlString.length == 0)
            return _EINVAL;
        NSURL *url = [NSURL URLWithString:urlString];
        if (url.scheme.length == 0)
            return _EINVAL;
        if (userInfo == nil)
            userInfo = [NSMutableDictionary dictionary];
        userInfo[@"url"] = urlString;  // the top-level url wins over data's
    }
    if (userInfo != nil)
        content.userInfo = userInfo;

    if (obj[@"actions"] != nil) {
        if ((err = notification_parse_actions(obj[@"actions"], spec)) != 0)
            return err;
    }

    id image = obj[@"image"];
    id imageBase64 = obj[@"imageBase64"];
    if (image != nil && imageBase64 != nil)
        return _EINVAL;
    if (image != nil) {
        if (![image isKindOfClass:[NSString class]] || [image length] == 0)
            return _EINVAL;
        NSURL *url = [NSURL URLWithString:image];
        if (![url.scheme.lowercaseString isEqualToString:@"https"])
            return _EINVAL;
        spec.imageURL = url;
    }
    if (imageBase64 != nil) {
        if (![imageBase64 isKindOfClass:[NSString class]] || [imageBase64 length] == 0)
            return _EINVAL;
        NSData *decoded = notification_base64_image(imageBase64);
        if (decoded == nil)
            return _EINVAL;
        spec.imageData = decoded;
    }

    id delay = obj[@"delay"];
    if (delay != nil) {
        if (![delay isKindOfClass:[NSNumber class]] || notification_is_boolean(delay))
            return _EINVAL;
        NSTimeInterval value = [delay doubleValue];
        if (value < 0)
            return _EINVAL;
        spec.delay = value;
    }
    BOOL repeats = NO;
    if (obj[@"repeat"] != nil) {
        if ((err = notification_bool_value(obj[@"repeat"], &repeats)) != 0)
            return err;
    }
    if (repeats) {
        // UNTimeIntervalNotificationTrigger requires at least 60 seconds for a
        // repeating trigger, and repeat has no meaning without a delay.
        if (delay == nil || spec.delay < 60)
            return _EINVAL;
        spec.repeats = YES;
    }
    id at = obj[@"at"];
    if (at != nil) {
        if (delay != nil || repeats)
            return _EINVAL;
        NSDate *date = nil;
        if ([at isKindOfClass:[NSNumber class]])
            date = [NSDate dateWithTimeIntervalSince1970:[at doubleValue]];
        else if ([at isKindOfClass:[NSString class]])
            date = notification_parse_date(at);
        else
            return _EINVAL;
        if (date == nil)
            return _EINVAL;
        NSTimeInterval delta = [date timeIntervalSinceNow];
        if (delta <= 0)
            return _EINVAL;
        // A calendar trigger matches at whole seconds. A time less than a
        // second ahead truncates into the past and never fires, so move it to
        // the next whole second instead.
        if (delta < 1)
            date = [NSDate dateWithTimeIntervalSinceNow:1];
        spec.at = date;
    }

    NSString *identifier = nil;
    if ((err = notification_string_value(obj[@"id"], &identifier)) != 0)
        return err;
    if (identifier != nil) {
        if (identifier.length == 0)
            return _EINVAL;
        spec.identifier = identifier;
    }

    *out_spec = spec;
    return 0;
}

#pragma mark - History

NSString *const AOKNotificationHistoryDidChangeNotification = @"AOKNotificationHistoryDidChangeNotification";
static NSString *const kNotificationsMutedDefaultsKey = @"ISHGuestNotificationsMuted";
static const NSUInteger kNotificationHistoryLimit = 200;

@interface AOKNotificationRecord ()
@property (nonatomic, readwrite) NSDate *date;
@property (nonatomic, readwrite) NSString *title;
@property (nonatomic, readwrite) NSString *body;
@property (nonatomic, readwrite, nullable) NSString *command;
@property (nonatomic, readwrite) int pid;
@property (nonatomic, readwrite) NSTimeInterval delay;
@property (nonatomic, readwrite) AOKNotificationOutcome outcome;
@end

@implementation AOKNotificationRecord
@end

@implementation AOKNotificationHistory {
    NSMutableArray<AOKNotificationRecord *> *_records;
}

+ (AOKNotificationHistory *)shared {
    static AOKNotificationHistory *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [AOKNotificationHistory new];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self != nil)
        _records = [NSMutableArray array];
    return self;
}

- (void)postChange {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:AOKNotificationHistoryDidChangeNotification object:self];
    });
}

// From a guest write, `current` is the writer; from the app it is NULL.
- (AOKNotificationRecord *)addRecordWithTitle:(NSString *)title body:(NSString *)body
                                        delay:(NSTimeInterval)delay fromGuest:(BOOL)fromGuest {
    AOKNotificationRecord *record = [AOKNotificationRecord new];
    record.date = [NSDate date];
    record.title = title;
    record.body = body;
    record.delay = delay;
    record.outcome = AOKNotificationOutcomePending;
    struct task *task = fromGuest ? current : NULL;
    if (task != NULL) {
        char comm[sizeof(task->comm) + 1] = {0};
        memcpy(comm, task->comm, sizeof(task->comm));
        record.command = [NSString stringWithUTF8String:comm] ?: @"?";
        record.pid = (int) task->tgid;
    }
    @synchronized (self) {
        [_records insertObject:record atIndex:0];
        if (_records.count > kNotificationHistoryLimit)
            [_records removeLastObject];
    }
    [self postChange];
    return record;
}

- (void)setOutcome:(AOKNotificationOutcome)outcome forRecord:(AOKNotificationRecord *)record {
    @synchronized (self) {
        record.outcome = outcome;
    }
    [self postChange];
}

- (NSArray<AOKNotificationRecord *> *)records {
    @synchronized (self) {
        return [_records copy];
    }
}

- (void)clear {
    @synchronized (self) {
        [_records removeAllObjects];
    }
    [self postChange];
}

- (BOOL)muted {
    return [NSUserDefaults.standardUserDefaults boolForKey:kNotificationsMutedDefaultsKey];
}

- (void)setMuted:(BOOL)muted {
    [NSUserDefaults.standardUserDefaults setBool:muted forKey:kNotificationsMutedDefaultsKey];
    [self postChange];
}

@end

#pragma mark - Posting

// Whether authorization has been asked for in this run. Guarded by
// g_present_lock.
static BOOL g_auth_requested = NO;

// Hand a request to iOS, asking for permission first if this run has not yet.
// `completion` runs once, on whatever queue iOS answers on, with whether the
// request was accepted; the record's outcome is updated before it.
//
// Authorization is requested lazily, the first time something actually needs
// to post (never at app launch). requestAuthorization presents a prompt; its
// completion handler does not fire until the user answers, which is usually
// longer than a write's timeout. So the post is chained INTO that completion
// handler: the write itself returns _ETIMEDOUT while the prompt is pending
// (per the timeout contract), but the notification still comes through once
// the user allows it -- otherwise the one write that triggered the prompt
// would silently drop its notification.
// Register the category a request needs, merging with what the system already
// knows so categories for pending notifications from an earlier launch are not
// dropped. setNotificationCategories replaces the set, hence the merge. Jobs
// are pumped one at a time so no two merges start from the same snapshot.
static void notification_register_category(NSString *categoryIdentifier, void (^completion)(void)) {
    if (categoryIdentifier.length == 0) {
        completion();
        return;
    }
    notification_registry_init();
    AOKCategoryJob job = ^(void (^done)(void)) {
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        [center getNotificationCategoriesWithCompletionHandler:^(NSSet<UNNotificationCategory *> *categories) {
            // Bound the system's copy as the in-memory tables are bounded: a
            // guest that writes a new button set every time must not grow the
            // app's persisted category store without limit. Categories this run
            // has registered are kept first and the rest fill what is left;
            // dropping one only costs the buttons of a notification the system
            // still has pending, which is rarer than the growth.
            [g_registry_lock lock];
            UNNotificationCategory *category = g_categories[categoryIdentifier];
            BOOL registered = [g_registered_categories containsObject:categoryIdentifier];
            if (category == nil || registered) {
                [g_registry_lock unlock];
                dispatch_async(dispatch_get_main_queue(), completion);
                done();
                return;
            }
            NSSet<NSString *> *known = [g_registered_categories copy];
            [g_registry_lock unlock];
            NSUInteger room = NOTIFICATION_REGISTRY_LIMIT - 1;  // one slot for this category
            NSMutableArray<UNNotificationCategory *> *all = [NSMutableArray array];
            for (UNNotificationCategory *existing in categories) {
                if ([existing.identifier isEqualToString:categoryIdentifier])
                    continue;
                if (all.count < room && [known containsObject:existing.identifier])
                    [all addObject:existing];
            }
            for (UNNotificationCategory *existing in categories) {
                if ([existing.identifier isEqualToString:categoryIdentifier])
                    continue;
                if (all.count < room && ![known containsObject:existing.identifier])
                    [all addObject:existing];
            }
            [all addObject:category];
            [center setNotificationCategories:[NSSet setWithArray:all]];
            [g_registry_lock lock];
            [g_registered_categories addObject:categoryIdentifier];
            notification_registry_trim(categoryIdentifier);
            [g_registry_lock unlock];
            dispatch_async(dispatch_get_main_queue(), completion);
            done();
        }];
    };
    dispatch_async(g_registry_queue, ^{
        [g_category_jobs addObject:[job copy]];
        notification_category_pump();
    });
}

static void notification_deliver(UNNotificationRequest *request, AOKNotificationRecord *record,
                                 void (^completion)(int error)) {
    notification_install_delegate();
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    AOKNotificationHistory *history = AOKNotificationHistory.shared;

    [g_present_lock lock];
    BOOL needsAuth = !g_auth_requested;
    g_auth_requested = YES;
    [g_present_lock unlock];

    void (^postIfAuthorized)(BOOL) = ^(BOOL granted) {
        if (!granted) {
            [history setOutcome:AOKNotificationOutcomeNotAllowed forRecord:record];
            completion(_EPERM);
            return;
        }
        [center addNotificationRequest:request
                 withCompletionHandler:^(NSError *requestError) {
            [history setOutcome:requestError == nil ? AOKNotificationOutcomeDelivered : AOKNotificationOutcomeFailed
                      forRecord:record];
            // _EPERM is reserved for "notifications are not allowed"; a request
            // iOS refused for any other reason is a plain I/O failure.
            completion(requestError == nil ? 0 : _EIO);
        }];
    };

    // Both requestAuthorization and addNotificationRequest must run on the
    // main thread; a guest write arrives on whichever task thread made the
    // syscall. When the content has buttons, register its category first: the
    // system needs it before the notification can be delivered.
    dispatch_async(dispatch_get_main_queue(), ^{
        void (^start)(void) = ^{
            if (needsAuth) {
                [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                                      completionHandler:^(BOOL granted, NSError *authError) {
                    postIfAuthorized(granted);
                }];
            } else {
                // Already asked before; read the current status and post if
                // authorized. NotDetermined here means a concurrent write raised
                // the prompt and the user has not answered yet (this write saw
                // g_auth_requested already set), so ask too rather than failing
                // this one with EPERM; iOS coalesces the prompt. Provisional and
                // Ephemeral also deliver, so they count as authorized.
                [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
                    UNAuthorizationStatus status = settings.authorizationStatus;
                    if (status == UNAuthorizationStatusNotDetermined) {
                        [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                                              completionHandler:^(BOOL granted, NSError *authError) {
                            postIfAuthorized(granted);
                        }];
                    } else {
                        postIfAuthorized(status == UNAuthorizationStatusAuthorized ||
                                         status == UNAuthorizationStatusProvisional ||
                                         status == UNAuthorizationStatusEphemeral);
                    }
                }];
            }
        };
        notification_register_category(request.content.categoryIdentifier, start);
    });
}

void notification_post_from_app(NSString *title, NSString *body) {
    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = title;
    content.body = body;
    content.sound = [UNNotificationSound defaultSound];
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:[[NSUUID UUID] UUIDString]
                                                                          content:content
                                                                          trigger:nil];
    AOKNotificationRecord *record = [AOKNotificationHistory.shared addRecordWithTitle:title body:body delay:0 fromGuest:NO];
    notification_deliver(request, record, ^(__unused int error) {});
}

#pragma mark - The device

// iOS picks the attachment type from the file extension, so the bytes must be
// identified before they are written. Only the three documented formats are
// accepted; anything else is EINVAL rather than a notification with a broken
// attachment.
static NSString *notification_image_extension(NSData *data) {
    const unsigned char *bytes = data.bytes;
    NSUInteger length = data.length;
    if (length >= 8 && memcmp(bytes, "\x89PNG\r\n\x1a\n", 8) == 0)
        return @"png";
    if (length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF)
        return @"jpg";
    if (length >= 6 &&
        (memcmp(bytes, "GIF87a", 6) == 0 || memcmp(bytes, "GIF89a", 6) == 0))
        return @"gif";
    return nil;
}

// A bounded, streaming fetch. NSURLSession's convenience method buffers a
// whole response before returning, so a hostile or merely large body would be
// downloaded in full before the size check; the delegate caps it as it
// arrives. Redirects are re-checked hop by hop, so an https URL cannot bounce
// the fetch to http or file.
@interface AOKNotificationImageFetcher : NSObject <NSURLSessionDataDelegate>
@property (nonatomic) NSMutableData *data;
@property (nonatomic) dispatch_semaphore_t done;
@property (nonatomic) NSURLSessionTask *task;
@property (nonatomic) BOOL finished;
@property (nonatomic) BOOL tooLarge;
@property (nonatomic) BOOL insecureRedirect;
@property (nonatomic) BOOL badStatus;
@property (nonatomic) NSInteger statusCode;
@end

@implementation AOKNotificationImageFetcher
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _data = [NSMutableData data];
        _statusCode = 200;
    }
    return self;
}

- (void)finish {
    if (self.finished)
        return;
    self.finished = YES;
    dispatch_semaphore_signal(self.done);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
 didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        self.statusCode = ((NSHTTPURLResponse *) response).statusCode;
        if (self.statusCode < 200 || self.statusCode >= 300) {
            self.badStatus = YES;
            completionHandler(NSURLSessionResponseCancel);
            return;
        }
        if (response.expectedContentLength > NOTIFICATION_MAX_IMAGE_BYTES) {
            self.tooLarge = YES;
            completionHandler(NSURLSessionResponseCancel);
            return;
        }
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask
 didReceiveData:(NSData *)data {
    [self.data appendData:data];
    if (self.data.length > NOTIFICATION_MAX_IMAGE_BYTES) {
        self.tooLarge = YES;
        [dataTask cancel];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
 willPerformHTTPRedirection:(NSHTTPURLResponse *)response
         newRequest:(NSURLRequest *)request
  completionHandler:(void (^)(NSURLRequest *))completionHandler {
    if (![request.URL.scheme.lowercaseString isEqualToString:@"https"]) {
        self.insecureRedirect = YES;
        completionHandler(nil);
        return;
    }
    completionHandler(request);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
 didCompleteWithError:(NSError *)error {
    [self finish];
}
@end

// Fetch an https image with the write's shared deadline. The redirect and size
// limits live in the delegate; the error contract is EINVAL for an image that
// breaks a rule, EIO for a fetch that fails, ETIMEDOUT for the deadline.
// A task in a private network namespace cannot reach the host network.
static NSData *notification_fetch_image(NSURL *url, NSDate *deadline, int *out_err) {
    *out_err = 0;
    if (!current_net_is_host()) {
        *out_err = _ENETUNREACH;
        return nil;
    }
    if (![url.scheme.lowercaseString isEqualToString:@"https"]) {
        *out_err = _EINVAL;
        return nil;
    }
    NSTimeInterval remaining = [deadline timeIntervalSinceNow];
    if (remaining <= 0) {
        *out_err = _ETIMEDOUT;
        return nil;
    }

    AOKNotificationImageFetcher *fetcher = [AOKNotificationImageFetcher new];
    fetcher.done = dispatch_semaphore_create(0);
    NSURLSessionConfiguration *configuration =
        [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.URLCache = nil;
    configuration.timeoutIntervalForRequest = MAX(remaining, 0.25);
    configuration.timeoutIntervalForResource = MAX(remaining, 0.25);
    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    queue.maxConcurrentOperationCount = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration
                                                         delegate:fetcher
                                                    delegateQueue:queue];
    fetcher.task = [session dataTaskWithURL:url];
    [fetcher.task resume];

    dispatch_time_t wait = dispatch_time(DISPATCH_TIME_NOW,
        (int64_t) (remaining * NSEC_PER_SEC));
    long timedOut = dispatch_semaphore_wait(fetcher.done, wait);
    [session invalidateAndCancel];
    if (timedOut != 0) {
        *out_err = _ETIMEDOUT;
        return nil;
    }
    if (fetcher.tooLarge || fetcher.insecureRedirect) {
        *out_err = _EINVAL;
        return nil;
    }
    if (fetcher.badStatus || fetcher.data.length == 0) {
        *out_err = _EIO;
        return nil;
    }
    return fetcher.data;
}

// Remove the oldest files with a given prefix once enough have accumulated.
// The system copies an attachment when the request is added, and a custom
// sound is played by name when the notification fires, so neither may be
// deleted the moment the write returns: a notification scheduled for later
// still needs them. Old ones are pruned instead.
static void notification_prune_files(NSURL *directory, NSString *prefix, NSUInteger keep) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSError *enumError = nil;
    NSArray<NSURL *> *entries =
        [manager contentsOfDirectoryAtURL:directory
               includingPropertiesForKeys:@[NSURLContentModificationDateKey]
                                  options:NSDirectoryEnumerationSkipsHiddenFiles
                                    error:&enumError];
    if (enumError != nil)
        return;
    NSMutableArray<NSURL *> *ours = [NSMutableArray array];
    for (NSURL *url in entries) {
        if ([url.lastPathComponent hasPrefix:prefix])
            [ours addObject:url];
    }
    if (ours.count <= keep)
        return;
    [ours sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        NSDate *dateA = nil;
        NSDate *dateB = nil;
        [a getResourceValue:&dateA forKey:NSURLContentModificationDateKey error:NULL];
        [b getResourceValue:&dateB forKey:NSURLContentModificationDateKey error:NULL];
        return [dateA compare:dateB];
    }];
    // A write that timed out may still have its request in flight, and iOS
    // copies the attachment when the request is added; deleting the file under
    // it would lose the image. Anything written in the last minute is left
    // alone -- twelve times the five-second write deadline -- so only files no
    // in-flight request can still need are removed. The cost is that a burst
    // of image writes inside one minute is not pruned until later, so the
    // directory can briefly hold more than `keep` files; the next write after
    // the minute is past brings it back down.
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-60];
    for (NSUInteger index = 0; index + keep < ours.count; index++) {
        NSDate *date = nil;
        [ours[index] getResourceValue:&date forKey:NSURLContentModificationDateKey error:NULL];
        if (date == nil || [date compare:cutoff] == NSOrderedDescending)
            continue;  // too new to be safe to delete
        [manager removeItemAtURL:ours[index] error:NULL];
    }
}

// The system copies an attachment when the request is added, so a temporary
// file is enough and stays in NSTemporaryDirectory().
static NSURL *notification_attachment_url(NSData *data, int *out_err) {
    *out_err = 0;
    notification_prune_files([NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES],
                             @"aok-notification-", 64);
    NSString *extension = notification_image_extension(data);
    if (extension == nil) {
        *out_err = _EINVAL;
        return nil;
    }
    NSString *name = [NSString stringWithFormat:@"aok-notification-%@.%@",
                      [[NSUUID UUID] UUIDString], extension];
    NSURL *url = [NSURL fileURLWithPath:
        [NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    NSError *writeError = nil;
    if (![data writeToURL:url options:NSDataWritingAtomic error:&writeError]) {
        *out_err = _EIO;
        return nil;
    }
    return url;
}

// iOS plays a custom notification sound only from the app bundle or from the
// Library/Sounds directory of the app's container, so a guest file cannot be
// named where it is: it is copied there and played by its new name. The name
// is unique, so editing the guest file later does not change what an already
// pending notification will play.
//
// Only a directory that exists is cached. A failure (a full disk, say) is
// tried again on the next sound, rather than turning sounds off until the
// app restarts. Two writers creating it at once is harmless: creating a
// directory that already exists succeeds.
static NSURL *notification_sounds_directory(void) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static NSURL *cachedDirectory = nil;
    os_unfair_lock_lock(&lock);
    NSURL *directory = cachedDirectory;
    os_unfair_lock_unlock(&lock);
    if (directory != nil)
        return directory;

    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *library = [manager URLForDirectory:NSLibraryDirectory
                                     inDomain:NSUserDomainMask
                            appropriateForURL:nil
                                       create:YES
                                        error:NULL];
    if (library == nil)
        return nil;
    directory = [library URLByAppendingPathComponent:@"Sounds" isDirectory:YES];
    if (![manager createDirectoryAtURL:directory
           withIntermediateDirectories:YES
                            attributes:nil
                                 error:NULL])
        return nil;
    os_unfair_lock_lock(&lock);
    cachedDirectory = directory;
    os_unfair_lock_unlock(&lock);
    return directory;
}

// The container format decides the extension iOS needs, and rejects a file
// that only claims to be a sound. Within these containers the system decodes
// linear PCM, MA4, uLaw and aLaw; any other encoding, and anything longer than
// 30 seconds, is played as the default sound.
static NSString *notification_sound_extension(NSData *data) {
    const unsigned char *bytes = data.bytes;
    NSUInteger length = data.length;
    if (length >= 4 && memcmp(bytes, "caff", 4) == 0)
        return @"caf";
    if (length >= 12 && memcmp(bytes, "FORM", 4) == 0 &&
            (memcmp(bytes + 8, "AIFF", 4) == 0 || memcmp(bytes + 8, "AIFC", 4) == 0))
        return @"aiff";
    if (length >= 12 && memcmp(bytes, "RIFF", 4) == 0 &&
            memcmp(bytes + 8, "WAVE", 4) == 0)
        return @"wav";
    return nil;
}

// Read a guest path through iSH's own filesystem. A host open() would look in
// the app's sandbox, not where the guest means; generic_open resolves the path
// exactly as the writing process would, relative paths included. This runs on
// the guest task that wrote, so that task's filesystem context is current.
static NSData *notification_read_guest_file(NSString *path, int *out_err) {
    *out_err = 0;
    if (current == NULL) {
        *out_err = _EIO;
        return nil;
    }
    // Use O_NONBLOCK to avoid blocking on a FIFO; the S_ISREG check after
    // open will still catch it and return EINVAL, but without hanging.
    struct fd *fd = generic_open(path.fileSystemRepresentation, O_RDONLY_ | O_NONBLOCK_, 0);
    if (IS_ERR(fd)) {
        int err = (int) PTR_ERR(fd);
        // EPERM is deliberately not passed through: the write path already
        // returns EPERM for "notifications are not allowed", so surfacing it
        // for a sound open would be read as the authorization error. Anything
        // other than a missing file or denied permission is a generic EIO.
        if (err == _ENOENT || err == _EACCES)
            *out_err = err;
        else
            *out_err = _EIO;
        return nil;
    }
    if (!S_ISREG(fd->type)) {
        // A directory, fifo or device would block, or never end.
        fd_close(fd);
        *out_err = _EINVAL;
        return nil;
    }
    NSMutableData *data = [NSMutableData data];
    char buffer[65536];
    for (;;) {
        ssize_t got = generic_read(fd, buffer, sizeof(buffer));
        if (got < 0) {
            fd_close(fd);
            *out_err = _EIO;
            return nil;
        }
        if (got == 0)
            break;
        if (data.length + (NSUInteger) got > NOTIFICATION_MAX_SOUND_BYTES) {
            fd_close(fd);
            *out_err = _EINVAL;
            return nil;
        }
        [data appendBytes:buffer length:(NSUInteger) got];
    }
    fd_close(fd);
    if (data.length == 0) {
        *out_err = _EINVAL;
        return nil;
    }
    return data;
}

static NSString *notification_install_sound(NSData *data, int *out_err) {
    *out_err = 0;
    NSString *extension = notification_sound_extension(data);
    if (extension == nil) {
        *out_err = _EINVAL;
        return nil;
    }
    NSURL *directory = notification_sounds_directory();
    if (directory == nil) {
        *out_err = _EIO;
        return nil;
    }
    NSString *name = [NSString stringWithFormat:@"aok-sound-%@.%@",
                      [[NSUUID UUID] UUIDString], extension];
    if (![data writeToURL:[directory URLByAppendingPathComponent:name]
                  options:NSDataWritingAtomic
                    error:NULL]) {
        *out_err = _EIO;
        return nil;
    }
    notification_prune_files(directory, @"aok-sound-", 32);
    return name;
}

// Partial-document state, one entry per open /dev/notification descriptor. It
// is keyed by the struct fd pointer, which is stable for the descriptor's life,
// and dropped by notification_close. The entry holds the buffered data, the
// time it was started so a stuck partial can be aged out, and the structural
// scan position. The scan is advanced over each write as it arrives rather than
// re-read from the start: a document arriving in many small writes would
// otherwise cost time quadratic in its size, which for the largest allowed
// image is long enough to trip the ten-second purge and reject a good document.
typedef NS_ENUM(NSInteger, AOKNotificationScan) {
    AOKNotificationScanOpen,     // inside a string or a container, may continue
    AOKNotificationScanClosed,   // the outer object is balanced
    AOKNotificationScanInvalid,  // cannot become one object any more
};

@interface AOKNotificationBuffer : NSObject
@property (nonatomic) NSMutableData *data;
@property (nonatomic) NSDate *started;
// Structural scan position: whether the first non-whitespace byte has been
// seen (and was '{'), whether a string is open, whether the last byte escapes
// the next one, the container nesting depth, and whether the outer object has
// already closed.
@property (nonatomic) BOOL scanStarted;
@property (nonatomic) BOOL scanInString;
@property (nonatomic) BOOL scanEscaped;
@property (nonatomic) NSInteger scanDepth;
@property (nonatomic) BOOL scanClosed;
@end

@implementation AOKNotificationBuffer
@end

static NSLock *g_buffer_lock = nil;
static NSMutableDictionary<NSValue *, AOKNotificationBuffer *> *g_buffers = nil;
static NSUInteger g_buffer_bytes = 0;

static void notification_buffer_init(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_buffer_lock = [NSLock new];
        g_buffers = [NSMutableDictionary dictionary];
    });
}

// Remove a buffer older than NOTIFICATION_BUFFER_MAX_AGE_SEC entirely.
// Caller must hold g_buffer_lock. Returns YES if a buffer was purged.
// By removing the buffer entirely, the next write creates a fresh buffer,
// preventing an old partial from being completed by a later write.
static BOOL notification_buffer_purge_if_old(NSValue *key) {
    AOKNotificationBuffer *buffer = g_buffers[key];
    if (buffer == nil)
        return NO;
    NSDate *now = [NSDate date];
    NSTimeInterval age = [now timeIntervalSinceDate:buffer.started];
    if (age >= NOTIFICATION_BUFFER_MAX_AGE_SEC && buffer.data.length > 0) {
        g_buffer_bytes -= buffer.data.length;
        [g_buffers removeObjectForKey:key];
        return YES;
    }
    return NO;
}

// Advance the structural scan over one write's bytes and say what the document
// looks like now. This decides whether a failed parse means "only part of the
// document is here" (hold it for the rest) or "this can never be one object"
// (reject it), without asking NSJSONSerialization: it reports both under error
// 3840 with wording that depends on the OS and on where the cut fell. A write()
// boundary can fall inside a string, a number or a keyword, and all of those
// are still completable, so the bytes decide: the document is a prefix only
// while a string or a container is still open. A balanced object followed by
// anything non-whitespace is trailing garbage, which is malformed, not a
// prefix. The state lives in the buffer, so each write is scanned once.
static AOKNotificationScan notification_scan_advance(AOKNotificationBuffer *buffer,
                                                     const unsigned char *bytes, size_t len) {
    for (size_t i = 0; i < len; i++) {
        unsigned char c = bytes[i];
        if (buffer.scanInString) {
            if (buffer.scanEscaped)
                buffer.scanEscaped = NO;
            else if (c == '\\')
                buffer.scanEscaped = YES;
            else if (c == '"')
                buffer.scanInString = NO;
            continue;
        }
        if (isspace(c))
            continue;
        if (!buffer.scanStarted) {
            // The only document this device accepts is a top-level object.
            if (c != '{')
                return AOKNotificationScanInvalid;
            buffer.scanStarted = YES;
            buffer.scanDepth = 1;
            continue;
        }
        if (buffer.scanClosed)
            return AOKNotificationScanInvalid;  // non-whitespace after the object
        if (c == '"') {
            buffer.scanInString = YES;
        } else if (c == '{' || c == '[') {
            buffer.scanDepth++;
        } else if (c == '}' || c == ']') {
            buffer.scanDepth--;
            if (buffer.scanDepth < 0)
                return AOKNotificationScanInvalid;  // more closers than openers
            if (buffer.scanDepth == 0)
                buffer.scanClosed = YES;
        }
        // Any other byte is part of a value (number, true/false/null) and
        // cannot by itself prove the document malformed at a cut.
    }
    if (!buffer.scanStarted || buffer.scanInString || buffer.scanDepth > 0)
        return AOKNotificationScanOpen;
    return AOKNotificationScanClosed;
}

// Drop the bytes and the scan position together; keeping one without the other
// would make the next write continue a document that is no longer buffered.
// Caller holds @synchronized(buffer) and g_buffer_lock, and has already taken
// the dropped bytes out of g_buffer_bytes.
static void notification_buffer_reset(AOKNotificationBuffer *buffer) {
    [buffer.data setLength:0];
    buffer.scanStarted = NO;
    buffer.scanInString = NO;
    buffer.scanEscaped = NO;
    buffer.scanDepth = 0;
    buffer.scanClosed = NO;
}

// Wipe every notification this app owns: the scheduled ones (delay, at and
// repeating included), the delivered ones in Notification Center, the icon
// badge, and the app's own history list. The badge is the part iOS does not
// clear by itself: removing a delivered notification leaves the red dot until
// the count is set back to zero. Not subject to Mute -- removing notifications
// is not something to be muted.
static void notification_clear_all(void) {
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    // Removing requests is safe from any thread, so do it here and now: a busy
    // main queue must not delay the part that makes a scheduled or repeating
    // notification stop.
    [center removeAllPendingNotificationRequests];
    [center removeAllDeliveredNotifications];

    // The badge is the part iOS leaves alone, and the pre-iOS-16 fallback is
    // UIApplication state and main-thread only, so the badge update runs there.
    // The write waits briefly so the dot is already gone when the script's
    // write() returns; a starved main queue must not turn a clear into a long
    // wait, hence the short cap.
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (@available(iOS 16.0, *)) {
            [center setBadgeCount:0 withCompletionHandler:^(NSError *error) {
                dispatch_semaphore_signal(done);
            }];
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            UIApplication.sharedApplication.applicationIconBadgeNumber = 0;
#pragma clang diagnostic pop
            dispatch_semaphore_signal(done);
        }
    });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
        (int64_t) (2 * NSEC_PER_SEC)));
    [AOKNotificationHistory.shared clear];
}

static ssize_t notification_process(NSDictionary *object, size_t size, NSDate *deadline) {
    AOKNotificationSpec *spec = nil;
    UNNotificationPresentationOptions present = NOTIFICATION_DEFAULT_PRESENT;
    BOOL present_is_set = NO;
    int err = notification_parse(object, &spec, &present, &present_is_set);
    if (err != 0)
        return err;

    if (spec.clears) {
        notification_clear_all();
        return (ssize_t) size;
    }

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
    if (spec.content == nil)
        return (ssize_t) size;

    // Recorded for the Notifications applet whatever happens next. The record is
    // made before the image is resolved so a muted write does no network I/O.
    NSTimeInterval historyDelay = spec.delay;
    if (spec.at != nil)
        historyDelay = [spec.at timeIntervalSinceNow];
    AOKNotificationHistory *history = AOKNotificationHistory.shared;
    AOKNotificationRecord *record = [history addRecordWithTitle:spec.content.title ?: @""
                                                          body:spec.content.body ?: @""
                                                         delay:historyDelay fromGuest:YES];
    if (history.muted) {
        // Mute promises not to fail a write, so it must come before anything
        // that can fail -- an image fetch or a sound file read in particular.
        [history setOutcome:AOKNotificationOutcomeMuted forRecord:record];
        return (ssize_t) size;
    }

    // Store action URLs in NSUserDefaults now that we know this is not a muted
    // write and parsing succeeded. If validation fails later, the category is
    // already registered (the system keeps it for pending notifications), and
    // the URL table is bounded by NOTIFICATION_REGISTRY_LIMIT.
    // Copy URLs under the lock, then persist outside to avoid holding the lock
    // during disk I/O.
    NSDictionary *urlsToPersist = nil;
    if (spec.content.categoryIdentifier.length > 0) {
        [g_registry_lock lock];
        urlsToPersist = g_action_urls[spec.content.categoryIdentifier];
        if (urlsToPersist != nil)
            urlsToPersist = [urlsToPersist copy];
        [g_registry_lock unlock];
    }
    if (urlsToPersist != nil && urlsToPersist.count > 0) {
        notification_registry_init();
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        [g_defaults_lock lock];
        NSDictionary *stored = [defaults dictionaryForKey:kNotificationActionURLsDefaultsKey];
        NSMutableDictionary *all = stored != nil ? [stored mutableCopy] : [NSMutableDictionary dictionary];
        all[spec.content.categoryIdentifier] = urlsToPersist;
        while (all.count > NOTIFICATION_REGISTRY_LIMIT) {
            // Drop some category other than the one just stored; a category no
            // pending notification refers to any more is harmless to lose.
            for (NSString *key in all.allKeys) {
                if (![key isEqualToString:spec.content.categoryIdentifier]) {
                    [all removeObjectForKey:key];
                    break;
                }
            }
        }
        [defaults setObject:all forKey:kNotificationActionURLsDefaultsKey];
        [g_defaults_lock unlock];
    }

    // A string sound names a file in the guest filesystem. It is read and
    // installed before the request is built, so a missing, oversized or
    // undecodable file fails the write instead of posting silently.
    if (spec.soundPath != nil) {
        NSData *soundData = notification_read_guest_file(spec.soundPath, &err);
        if (soundData == nil) {
            [history setOutcome:AOKNotificationOutcomeFailed forRecord:record];
            return err;
        }
        if ([deadline timeIntervalSinceNow] <= 0) {
            [history setOutcome:AOKNotificationOutcomeFailed forRecord:record];
            return _ETIMEDOUT;
        }
        NSString *soundName = notification_install_sound(soundData, &err);
        if (soundName == nil) {
            [history setOutcome:AOKNotificationOutcomeFailed forRecord:record];
            return err;
        }
        spec.content.sound = [UNNotificationSound soundNamed:soundName];
    }

    // An attached image has to be a local file before the request is created.
    // URL images are fetched within the same deadline as the post; a malformed,
    // oversized or insecure image is EINVAL, a fetch failure EIO.
    if (spec.imageURL != nil || spec.imageData != nil) {
        NSData *image = spec.imageData;
        if (image == nil)
            image = notification_fetch_image(spec.imageURL, deadline, &err);
        if (image == nil) {
            [history setOutcome:AOKNotificationOutcomeFailed forRecord:record];
            return err;
        }
        NSURL *fileURL = notification_attachment_url(image, &err);
        if (fileURL == nil) {
            [history setOutcome:AOKNotificationOutcomeFailed forRecord:record];
            return err;
        }
        NSError *attachmentError = nil;
        UNNotificationAttachment *attachment =
            [UNNotificationAttachment attachmentWithIdentifier:@"image"
                                                            URL:fileURL
                                                        options:nil
                                                          error:&attachmentError];
        if (attachment == nil) {
            [history setOutcome:AOKNotificationOutcomeFailed forRecord:record];
            return _EINVAL;
        }
        spec.content.attachments = @[attachment];
    }

    // A request needs a non-nil identifier. When the write carried no "id", make
    // a unique one so every notification is its own request.
    NSString *requestId = spec.identifier;
    if (requestId == nil)
        requestId = [[NSUUID UUID] UUIDString];

    UNNotificationRequest *request;
    if (spec.at != nil) {
        // A calendar trigger keeps the promised wall-clock time if the device
        // clock changes; a delay is an interval by definition.
        NSDateComponents *components = [[NSCalendar currentCalendar]
            components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay |
                        NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond)
            fromDate:spec.at];
        UNCalendarNotificationTrigger *trigger =
            [UNCalendarNotificationTrigger triggerWithDateMatchingComponents:components
                                                                      repeats:NO];
        request = [UNNotificationRequest requestWithIdentifier:requestId
                                                       content:spec.content
                                                       trigger:trigger];
    } else if (spec.delay > 0) {
        UNTimeIntervalNotificationTrigger *trigger =
            [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:spec.delay
                                                               repeats:spec.repeats];
        request = [UNNotificationRequest requestWithIdentifier:requestId
                                                       content:spec.content
                                                       trigger:trigger];
    } else {
        request = [UNNotificationRequest requestWithIdentifier:requestId
                                                       content:spec.content
                                                       trigger:nil];
    }

    // The result is shared with the async completion handler. It is an object,
    // not a stack BOOL, so that after a timeout (this function returns, the
    // handler still runs later) it mutates live storage rather than a dangling
    // variable.
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    notification_deliver(request, record, ^(int error) {
        result[@"error"] = @(error);
        dispatch_semaphore_signal(done);
    });

    // The image fetch above spent part of the same budget, so the post gets
    // only what is left. One deadline, five seconds end to end.
    NSTimeInterval remaining = [deadline timeIntervalSinceNow];
    if (remaining <= 0)
        return _ETIMEDOUT;
    dispatch_time_t wait = dispatch_time(DISPATCH_TIME_NOW,
        (int64_t) (remaining * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(done, wait) != 0)
        return _ETIMEDOUT;

    // notification_deliver's completion handler already set the outcome to
    // Delivered or Failed; don't overwrite it here. Its error says why the
    // post failed: EPERM for no permission, EIO for a request iOS refused.
    int deliveryError = [result[@"error"] intValue];
    return deliveryError == 0 ? (ssize_t) size : deliveryError;
}

static ssize_t notification_write(struct fd *fd, const void *buf, size_t size) {
    if (size == 0)
        return 0;
    if (size > NOTIFICATION_MAX_LEN)
        return _EINVAL;

    // A write of nothing but whitespace. On a descriptor with no document in
    // progress that is `echo ""` and must stay a no-op. Inside a document it is
    // part of it -- a JSON string can contain spaces -- so it has to be
    // appended like any other chunk, or a chunk boundary that isolates a run of
    // spaces would silently shorten the text.
    const char *bytes = buf;
    size_t visible = size;
    while (visible > 0 && isspace((unsigned char) bytes[visible - 1]))
        visible--;
    notification_buffer_init();
    NSValue *key = [NSValue valueWithPointer:fd];

    [g_buffer_lock lock];
    AOKNotificationBuffer *buffer = g_buffers[key];
    // Drop an expired partial before this write is judged, so "no document in
    // progress" means what the writer sees: a descriptor whose last attempt
    // went quiet ten seconds ago has no document, and a newline-only write on
    // it is `echo ""`, not a continuation of bytes that are about to be
    // discarded. Judging idleness before the purge made that newline look like
    // a truncated document -- the one shape that contradicted the rule above.
    if (buffer != nil && buffer.data.length > 0 &&
            notification_buffer_purge_if_old(key)) {
        buffer = nil;  // removed from the dictionary; this write starts afresh
    }
    if (visible == 0 && (buffer == nil || buffer.data.length == 0)) {
        [g_buffer_lock unlock];
        return (ssize_t) size;
    }
    if (buffer == nil) {
        buffer = [AOKNotificationBuffer new];
        buffer.data = [NSMutableData data];
        g_buffers[key] = buffer;
    }
    // Set the started timestamp when the first bytes of a document go in. This
    // way a long-lived descriptor doesn't purge its own buffer.
    if (buffer.data.length == 0)
        buffer.started = [NSDate date];
    [g_buffer_lock unlock];

    // Where a writer stopped and where a stream chunk happened to cut look the
    // same; only the trailing whitespace itself is visible from here.
    BOOL endedInWhitespace = (visible < size);

    // Serialize writers on one descriptor: a second write while the first is
    // still posting would otherwise append to the same document.
    @synchronized (buffer) {
        [g_buffer_lock lock];
        if (g_buffers[key] != buffer) {
            // Closed while this write was waiting; there is nowhere to put it.
            [g_buffer_lock unlock];
            return (ssize_t) size;
        }
        if (buffer.data.length + size > NOTIFICATION_MAX_LEN ||
                g_buffer_bytes + size > NOTIFICATION_BUFFER_TOTAL_LIMIT) {
            g_buffer_bytes -= buffer.data.length;
            [g_buffers removeObjectForKey:key];
            [g_buffer_lock unlock];
            return _EINVAL;
        }
        BOOL firstWrite = (buffer.data.length == 0);
        // Scan only this write's bytes: the position carried in the buffer is
        // where the previous write left off, so a document arriving in many
        // small writes costs one pass over its bytes in total, not one pass per
        // write.
        AOKNotificationScan scan = notification_scan_advance(buffer, (const unsigned char *) bytes, size);
        [buffer.data appendBytes:bytes length:size];
        g_buffer_bytes += size;
        NSData *document = (scan == AOKNotificationScanClosed) ? [buffer.data copy] : nil;
        [g_buffer_lock unlock];

        if (scan != AOKNotificationScanClosed) {
            // Not a whole object yet. Hold it unless this is a single small
            // write that ended in whitespace: echo and printf always add the
            // newline, so an object still incomplete at that point is truncated
            // rather than continued, and saying EINVAL turns a typo into an
            // error instead of a harness that silently does nothing. Three
            // things together identify it -- this write is the whole document so
            // far, it ended in whitespace, and it is under 512 bytes, the
            // smallest PIPE_BUF POSIX guarantees, so anything larger can be a
            // chunk.
            //
            // Testing that this write is the whole document, not just that it is
            // small, is what lets a piped document survive a chunk boundary that
            // lands after a space or newline: by then the writer has already
            // shown it is streaming, and a short chunk mid-document is a chunk,
            // not a typo.
            BOOL truncatedOneShot = firstWrite && endedInWhitespace &&
                                    (size < NOTIFICATION_SINGLE_WRITE_MAX);
            if (scan == AOKNotificationScanOpen && !truncatedOneShot)
                return (ssize_t) size;
            [g_buffer_lock lock];
            if (g_buffers[key] == buffer)
                g_buffer_bytes -= buffer.data.length;
            notification_buffer_reset(buffer);
            [g_buffer_lock unlock];
            return _EINVAL;
        }

        // The structure is balanced, so this is the one parse of the document.
        // A failure here is malformed JSON, not a document that is still
        // arriving: no further bytes could make a balanced object valid.
        NSError *jsonError = nil;
        id parsed = [NSJSONSerialization JSONObjectWithData:document options:0 error:&jsonError];
        if (parsed == nil) {
            [g_buffer_lock lock];
            if (g_buffers[key] == buffer)
                g_buffer_bytes -= buffer.data.length;
            notification_buffer_reset(buffer);
            [g_buffer_lock unlock];
            return _EINVAL;
        }

        // Consumed: the next write starts a new document.
        [g_buffer_lock lock];
        if (g_buffers[key] == buffer)
            g_buffer_bytes -= buffer.data.length;
        notification_buffer_reset(buffer);
        [g_buffer_lock unlock];

        if (![parsed isKindOfClass:[NSDictionary class]])
            return _EINVAL;  // must be a single JSON object

        // One deadline covers the image fetch and the post, so a write never
        // takes longer than the documented five seconds.
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:NOTIFICATION_POST_TIMEOUT_SEC];
        return notification_process(parsed, size, deadline);
    }
}

static int notification_close(struct fd *fd) {
    notification_buffer_init();
    NSValue *key = [NSValue valueWithPointer:fd];
    [g_buffer_lock lock];
    AOKNotificationBuffer *buffer = g_buffers[key];
    [g_buffer_lock unlock];
    if (buffer == nil)
        return 0;
    @synchronized (buffer) {
        [g_buffer_lock lock];
        if (g_buffers[key] == buffer) {
            g_buffer_bytes -= buffer.data.length;
            [g_buffers removeObjectForKey:key];
        }
        [g_buffer_lock unlock];
    }
    return 0;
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
    .fd.close = notification_close,
    .fd.poll = notification_poll,
};
