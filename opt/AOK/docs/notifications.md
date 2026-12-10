# Notifications: `/dev/notification`

Write a JSON object to `/dev/notification` and iOS shows it as a notification,
like any other app's — a banner, a sound, an entry in Notification Center. It
is how a long build, a download or a cron job tells you it has finished while
you are in another app.

```sh
echo '{"title":"Build","body":"make finished"}' > /dev/notification
make && echo '{"title":"make","body":"done"}' > /dev/notification
echo '{"title":"Tea","body":"Ready","delay":180}' > /dev/notification   # in three minutes
```

JSON needs double quotes, so put the whole object in single quotes. To build
one from shell variables, `jq` does the quoting for you:

```sh
jq -nc --arg t "$host" --arg b "$msg" '{title:$t, body:$b}' > /dev/notification
```

## The fields

| field | type | what it does |
| --- | --- | --- |
| `title` | string | the notification's title; one of `title` or `body` is required |
| `subtitle` | string | a second, smaller line under the title |
| `body` | string | the text under it |
| `message`, `text` | string | aliases for `body` |
| `sound` | `true`, `false`, or a path | `true` plays the default sound, `false` (or leaving it out) is silent; a path names a CAF, AIFF or WAV file in the guest filesystem to play instead |
| `badge` | integer | the app icon's badge number; `0` clears it |
| `level` | `"passive"`, `"active"`, `"timeSensitive"` | how urgently iOS may interrupt |
| `relevance` | number, 0 to 1 | orders the notification in a summary |
| `thread` | string | groups notifications together |
| `summary` | string | text used in a grouped summary (iOS 15 and later ignore it) |
| `summaryCount` | integer | the count used in that summary |
| `target` | string | a target content identifier, for app deep links |
| `id` | string | a later write with the same `id` replaces it, so a progress message updates in place instead of piling up |
| `delay` | number of seconds | shows it that long from now instead of at once |
| `repeat` | `true` | repeats every `delay` seconds; `delay` must be at least 60 |
| `at` | ISO 8601 string or unix timestamp | delivers at a time instead of after a delay; do not use with `delay` |
| `url` | string | opened when the notification is tapped |
| `image` | https URL | a PNG, JPEG or GIF to attach |
| `imageBase64` | base64 string | the same image as data (at most 10 MB) |
| `actions` | array | up to 10 buttons, described below |
| `data` | object | any JSON object, stored in the notification's `userInfo`; no `null` values |
| `present` | array | how notifications show while AOK-Workstation is on screen: any of `"banner"`, `"sound"`, `"badge"`, `"list"` |
| `clear` | `true` | removes every notification this app posted or scheduled, clears the icon badge and empties the Notifications applet list; it must be the only field |

A write with neither `title` nor `body` is a **present-only** write: it sets the
foreground presentation (and posts nothing). It may contain only `present`;
anything that describes a notification (a `sound`, `actions`, `data`, …) is
rejected rather than silently dropped. Every other write needs at least one
non-empty title or body, so a title-only or body-only notification is fine.

## Clearing everything

`{"clear":true}` is a write that removes notifications instead of adding one:

```sh
echo '{"clear":true}' > /dev/notification
```

It removes the ones iOS is still holding for later — `delay`, `at` and every
`repeat` — and the ones already delivered in Notification Center, so nothing
arrives afterwards and none are left to tap. It also sets the icon badge back
to `0`, which iOS does not do when a notification is removed: without it the red
dot stays. The Notifications applet's own list is emptied too, so it agrees with
what the system now has.

It is not atomic against a post already in flight: a notification that another
process handed to iOS at the same moment can still appear, because the removal
covers what iOS is holding when the clear runs. Clear again if that happens.

`clear` has to be the only field, because "post this" and "remove everything" in
one write have no sensible order; `{"clear":true,"title":"x"}` is `EINVAL`.
`{"clear":false}` is a no-op that returns success, so a script can pass a
variable without a branch. Clearing is not affected by Mute — removing
notifications is not something to mute — and it does not need notification
permission.

It is also the way to reset a slow device: Notification Center keeps what it was
given, and once it is holding many multi-megabyte notifications, posting the
next one takes seconds instead of milliseconds, which shows up as
`ETIMEDOUT`. Clearing drops them and the write is quick again.

`present` is remembered: it applies to every notification after it, until the
app quits. Without one, a notification shows as a banner and in Notification
Center, with its sound if it has one, even while you are looking at the app.
A write that has only `present` sets it and posts nothing:

```sh
echo '{"present":["list"]}' > /dev/notification   # foreground: Notification Center only, no banner
```

## Scheduling

`delay` is seconds from now. `repeat` needs a `delay` of at least 60 seconds,
which is the shortest repeating interval iOS accepts. `at` takes an ISO 8601
time with an offset, or a unix timestamp in seconds; it cannot be combined with
`delay` or `repeat`. A time less than a second ahead is moved to the next
second, because a calendar trigger fires on whole seconds.

```sh
echo '{"title":"Stand up","body":"move","delay":3600,"repeat":true}' > /dev/notification
echo '{"title":"Release","body":"1.4.0","at":"2026-11-21T18:30:00+03:00"}' > /dev/notification
echo '{"title":"Release","body":"1.4.0","at":1763751000}' > /dev/notification
```

A repeating notification keeps the same `id` by default only if you give it
one; otherwise every write creates a separate repeating request.

## Buttons

`actions` is an array of up to 10 objects. `id` and `title` are required; the
rest are optional:

| key | type | meaning |
| --- | --- | --- |
| `id` | string | the action's identifier; unique within the list |
| `title` | string | the button's label |
| `url` | string | opened when the button is tapped; the button brings the app forward |
| `destructive` | boolean | shows the button in red |
| `foreground` | boolean | opens the app when tapped |
| `auth` | boolean | requires the device to be unlocked first |

```sh
echo '{"title":"Deploy?","body":"main is green","actions":[
  {"id":"yes","title":"Deploy","url":"https://example.com/deploy"},
  {"id":"no","title":"Not now","destructive":true}
]}' > /dev/notification
```

Tapping the notification itself opens its `url`, if it has one. A button with a
`url` also opens it; a button without one just opens the app (or does nothing,
if `foreground` is false). A button's URL is remembered across app launches, so
a notification that was scheduled before a restart still opens the right link.

## Your own sound

`sound` also takes a path to a sound file in the guest's own filesystem, which
is read when you write and played instead of the default:

```sh
echo '{"title":"Build","body":"failed","sound":"/root/alert.caf"}' > /dev/notification
echo '{"title":"Build","body":"failed","sound":"./alert.wav"}' > /dev/notification
```

A relative path is resolved from the writer's current directory, exactly as for
any other file the process opens; there is no shell expansion, so `~` is not
special. The file's contents decide the format — CAF, AIFF/AIFC and WAV are
accepted, and the name and extension do not matter — and it must be at most
8 MB. iOS decodes linear PCM, MA4, µLaw and aLaw inside those containers; any
other encoding, or a sound longer than 30 seconds, plays as the default sound.

The file is copied into the app's own `Library/Sounds` under a unique name, so
editing or deleting the guest file afterwards does not change a notification
that is already scheduled. Copies are pruned to the newest 32, and only ones
more than a minute old are removed, so a burst of sound writes briefly keeps
more than 32. A notification scheduled far enough ahead — or repeating for long
enough — can outlive its copy: once 32 newer sounds have been installed, the old
copy is removed and that notification plays the default sound instead. Images do
not have this problem: iOS copies an attachment into the request when it is
added.

## Images and links

`image` must be an `https` URL; the image is downloaded while the write waits,
and a PNG, JPEG or GIF is accepted. Redirects have to stay on `https`, and the
download is abandoned once it passes 10 MB. `imageBase64` supplies the bytes
directly (with or without a `data:image/...;base64,` prefix) and is limited to
10 MB. Use one or the other, not both.

```sh
echo '{"title":"Chart","body":"last 24 hours","image":"https://example.com/chart.png"}' > /dev/notification
```

If the guest process is in a private network namespace (CLONE_NEWNET), the
image fetch fails with `ENETUNREACH` — only the initial namespace can reach the
host network.

A JSON object that does not fit in one `write()` (a large `imageBase64`, or a
file piped in) is buffered as it arrives, so `cat` and pipelines work. The
buffer belongs to the open descriptor: a second `>` redirect starts a new
document, and a document that is never completed is discarded when the
descriptor closes. A partial document that is not completed within 10 seconds
is dropped so a stale buffer does not swallow later writes; the next write then
starts a new document, and a write of nothing but whitespace on that descriptor
is a no-op rather than a continuation of the document just dropped.

Writes on one descriptor take turns, and closing it waits for a write already in
flight: while a write is waiting for iOS, both a second write and a `close()` on
the same descriptor wait behind it, so either can take as long as that write
does. Another descriptor is not affected.

A **single** small write — under 512 bytes — that ends in whitespace is the
writer stopping, which is what `echo` and `printf` always do; if the object is
still incomplete it is rejected with `EINVAL` instead of waiting, so a typo is
an error rather than a write that silently does nothing. Everything else that
is incomplete is held for the rest: a chunk of a longer document is a chunk
whatever its size, so `cat`, `dd` and `jq` work at any block size, indentation
included, and a chunk boundary that falls inside a string keeps the space or
newline it landed on. That is what lets a pretty-printed file be piped in — no
compacting step is needed.

The one thing that cannot be seen is a stream whose *first* chunk is under 512
bytes and ends in whitespace: those bytes are identical to a truncated `echo`,
so it is rejected. A writer that emits a document a short line at a time into
one descriptor should send at least 512 bytes first, or write it in one go.

The opposite cost is in the same place: a single write of 512 bytes or more
that is cut short also looks like a chunk, so it is held and then discarded
when the descriptor closes or after 10 seconds — the write succeeds and nothing
is posted. Below 512 bytes a typo is an error; at 512 bytes and above it is
silent, so a large one-shot write that must not be missed is better checked by
the notification arriving than by the exit status.

The buffer holds **one** document, so a second document written onto a
descriptor whose previous one is still incomplete is appended to it rather than
starting a new one: `{"title":"a"` followed by `{"title":"b"}` is the single
malformed document `{"title":"a"{"title":"b"}`, which never closes, is dropped
at close, and is never posted — and both writes return success. Complete
documents in sequence are fine (the first is posted and the buffer is emptied),
so this only bites a writer that writes the next document while the previous one
is still short. Give each document its own open, or close the descriptor between
them when the previous one may not have been complete.

`url` is stored in the notification's `userInfo` under `"url"`, and opens when
the notification is tapped. It works with any URL scheme iOS can open, so it
can return to a Shortcut or another app as well as a web page.

## Extra data

`data` is copied into `userInfo` unchanged, so a notification can carry
whatever a Shortcut or the app needs. Its values have to be property-list
types, so `null` is refused — a `userInfo` containing one is not a valid
notification. If `data` also has a `"url"` key, the top-level `url` wins.

```sh
echo '{"title":"Build","body":"done","data":{"job":"nightly","number":42}}' > /dev/notification
```

## Permission

The first write that posts something asks iOS for permission. That write waits
up to five seconds for your answer and then fails with "connection timed out"
— but if you then allow notifications, its notification still appears. Every
write after that works at once. A badge needs the badge permission, which is
part of the same request.

On a Mac the request is a banner that disappears after a few seconds. If you
miss it, answer it from Notification Center, or turn on **Allow
notifications** in System Settings > Notifications > Workstation. On an iPhone
or iPad the setting is in Settings > Notifications > Workstation.

`level: "timeSensitive"` asks iOS to break through Focus. iOS only honours it
when the app has the Time Sensitive Notifications capability; without it the
notification still posts, but it is treated as a normal one.

## The Notifications applet

**Notifications** (the Status group in Utilities, the Launcher, or
`ws-notifications`) is the Workspace's view of this device:

- **Permission** says whether iOS lets AOK-Workstation post, with **Open
  Settings** when it does not.
- **Mute** stops notifications from showing without breaking the scripts that
  send them: a write still succeeds and is listed, but nothing appears. It is
  kept across launches, and it leaves Notify When Done alone.
- **History** lists what has been sent since the app started, newest first:
  the title, the text, the program and its process ID, the time, and what
  became of it — Shown, Scheduled for a later time, Muted, Not allowed or
  Failed. **Clear** empties it. The list is kept in memory only and holds the
  last 200. A [`{"clear":true}`](#clearing-everything) write empties it too,
  along with the system's notifications and the badge.

## Notify When Done

A Terminal window's ☰ menu has **Notify When Done**. Choose it while a command
is running and you get a notification when that command finishes; choose it
at the prompt and you get one when the next command you run finishes. The
notification is titled with the command's name and says which window it ran in
and how long it took. It is one notification: the watch ends with it, and until
then the menu offers **Cancel Notify When Done**.

It needs nothing in the guest and works with any shell, so it is the way to be
told about a command you have already started.

## Things worth knowing

- **A failed write says why.** The shell prints the error and `$?` is
  non-zero:
  - "invalid argument" (`EINVAL`): not one JSON object; a truncated JSON
    object sent as one write under 512 bytes that ended in whitespace; neither
    a title nor a body (or both empty); a present-only write carrying anything
    else; a `clear` that is not `true`/`false`, or any other field beside
    `clear`; a field of the wrong type; a `data` object containing `null`; an
    unknown `present`
    or `level` value; a negative `delay`; `repeat` without a `delay` of at
    least 60; `at` in the past or combined with `delay`; both `image` and
    `imageBase64`; an image that is not `https`, not PNG/JPEG/GIF, or over
    10 MB; a `sound` path that is not a regular file (a directory or a FIFO),
    whose file is not CAF, AIFF or WAV, or that is over 8 MB; more than 10
    buttons, a button without an `id` or `title`, or duplicate button ids; more
    than 64 MiB of unfinished documents held across all descriptors at once; or
    a write over 16 MiB;
  - "operation not permitted" (`EPERM`): notifications are not allowed;
  - "connection timed out" (`ETIMEDOUT`): iOS did not answer within five
    seconds — normally the first write, while the permission request is up — or
    an `image` URL did not finish downloading. The five seconds cover the image
    download and the post together, not each. A notification carrying
    multi-megabyte text, `data` or an image can need more than that to hand
    over, and it needs longer still when Notification Center is already holding
    many large notifications; [`{"clear":true}`](#clearing-everything) empties
    those and makes the next write fast again.
  - "input/output error" (`EIO`): an `image` URL could not be fetched, a
    `sound` file could not be read or opened (other than the two cases below),
    or iOS refused the notification request itself;
  - "network unreachable" (`ENETUNREACH`): an `image` fetch was attempted from
    a private network namespace (only the initial namespace can reach the
    host network);
  - "no such file" (`ENOENT`), "permission denied" (`EACCES`): a `sound` path
    could not be opened.
- **Mute does not fail a write.** A muted write returns success, so a script
  cannot tell; the Notifications applet lists it as Muted. A muted write does
  not resolve an `image` or read a `sound` file, so it neither downloads nor
  fails on one.
- **A trailing newline is fine**, so `echo` works without `-n`. A write that is
  only a newline does nothing — including on a descriptor whose earlier write
  left a document incomplete: the stale partial is dropped, and the newline is
  not mistaken for a continuation of it.
- **Reading it returns nothing** — end of file at once.
- **It exists only in the app.** The command-line build has no iOS to ask.

It is a device rather than a command for the same reason
[/dev/url](shortcuts.md#the-other-direction-devurl) is: it works from any root,
in a pipeline, a cron job or someone else's script, with nothing to install.
