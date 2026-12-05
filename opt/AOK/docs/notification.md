# Notifications: `/dev/notification`

`/dev/notification` is a write-only device node. Write one JSON object to it and
iOS posts a local notification through `UNUserNotificationCenter`. Nothing has
to be installed in the guest, so it works from any root, any shell and any
architecture.

```sh
echo '{"title":"Build finished","body":"make exited 0"}' > /dev/notification
```

The first write that would post a notification asks for permission. iOS shows
the prompt; the write waits for the answer but may time out first (see
*Errors*). Nothing is requested at app launch, and a write that posts nothing —
a `present`-only write, or a bare newline — never prompts.

## Fields

| key | type | meaning |
| --- | --- | --- |
| `title` | string | the notification's title; required and non-empty unless this is a `present`-only write |
| `body` | string | the notification's body; required and non-empty unless this is a `present`-only write |
| `sound` | bool or string | `true` for the default sound; a string names a sound bundled with the app; `false` leaves the content's sound unset |
| `delay` | number | seconds before delivery (`UNTimeIntervalNotificationTrigger`); must be >= 0; absent or 0 posts immediately |
| `id` | string | request identifier; a later write with the same id replaces the pending or delivered notification |
| `present` | array | foreground presentation options: `banner`, `list`, `badge`, `sound` |

With no `present` key the foreground default is a banner, a Notification Center
entry and a sound. A write that has only `present` (no `title`/`body`) sets that
default for later notifications and posts nothing.

```sh
# a five-second reminder, replacing any earlier one with the same id
echo '{"title":"Tea","body":"Done steeping","delay":5,"id":"tea"}' > /dev/notification

# keep later notifications silent while the app is in front
echo '{"present":[]}' > /dev/notification
```

## Errors

A write returns the number of bytes written on success, or a negative errno:

- `EINVAL` — not UTF-8, not a single JSON object, a field of the wrong type or
  empty, an unknown `present` option, a negative `delay`, or more than 8192
  bytes. Trailing whitespace is trimmed, so an `echo` newline is fine; a write
  that is only whitespace is a successful no-op.
- `EPERM` — permission was denied, or notifications are switched off for the
  app.
- `ETIMEDOUT` — iOS had not answered within 5 seconds. The usual case is the
  permission prompt still waiting for an answer; the notification is posted once
  the user allows it, so a timeout on the very first write does not mean it was
  dropped.

Reads return end-of-file and `poll` reports `POLL_WRITE`, like `/dev/url`.

## Notes

The app registers the device at boot (`AppDelegate.m`); the command-line
emulator creates the standard nodes itself but has no iOS notification centre
to post to. `title` and `body` are shown exactly as sent — they are not
translated, so send whatever language you want.
