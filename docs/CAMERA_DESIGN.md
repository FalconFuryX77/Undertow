# Vault camera and export of several items: design

Design, 2026-12-24. What of it is built is said in the
[changelog](../CHANGELOG.md), not here.

## 1. Export of several items

Select items in the vault, pick **one folder** in Android's folder picker,
and each item is written there exactly as it is stored: no re-encoding.

| Question | Choice |
|---|---|
| PIN | With "Ask for the PIN when exporting" on (off at first), this vault's PIN is asked before the picker opens, for one item as for several. |
| Is the copy right? | The bytes are hashed (SHA-256) as they are handed to Android. The finished file is then read back: size and hash must match, or the copy is deleted and named in the report. This shows what Android gives back when asked, not that the flash memory is sound. |
| Same name twice, or already in the folder | " (2)", " (3)"… before the ending. Nothing is overwritten. |
| Log | Each copy is listed in "What I exported" before its first byte is written, one by one. |
| Lock, Cancel | Stops at once. The file being written is deleted and taken off the list; files already finished and checked stay, and are listed. After a lock nothing is said. |
| Full size only in the backup | Said before anything starts: fetch them first, or leave them out. One that can't be fetched is left out and named. |
| Sealed items | Once released they are not listed in the vault, so they can't be chosen, and this phone could not read them. One not yet released is exported like any other. |
| Notes | Not files; left out, and the dialog says how many. |
| Permission | One lasting permission for the folder (one per file would run into Android's limit), given back when no listed copy is left in it. Android's own list then names the folder. |

## 2. What the camera can offer

Everything is read from the phone (Camera2; CameraX would add a large
library and hides raw sensor data and the encoder). A control the phone
doesn't have is not shown.

**Video levels.** Size, frame rate and bit rate must be offered by both the
camera and an encoder of the phone, else the next lower one is taken.

| Level | At most | About, per minute | 2 GB last |
|---|---|---|---|
| Small | 720p 30, H.264, 2.5 Mbit/s | 19 MB | 1 h 45 |
| Standard (as until now) | 1080p 30, H.264, 8.3 Mbit/s | 63 MB | 32 min |
| High | 1080p 60, H.265, 25 Mbit/s | 190 MB | 10 min |
| Best | 4K 60, H.265, 120 Mbit/s | 900 MB | 2 min 10 |

- **Uncompressed video is not practical**: 1080p at 30 frames is about
  5.6 GB a minute, more than a phone can encrypt and store. "Best" is the
  least compressed the phone's encoder does in real time.
- **10 bit** (HLG, H.265 Main 10) is a switch of its own, off at first: not
  every player shows it right.
- **Less processing**, a switch: the phone's noise reduction and sharpening
  are turned off where it allows that. More noise, more of what the sensor saw.
- **Sound**: Small and Standard as until now (mono, 44.1 kHz, 96 kbit/s);
  High and Best 48 kHz stereo at 256 kbit/s, from the unprocessed source if
  the phone has one, else the camera one, else mono.
- Left out: slow motion, 8K, and the special full-resolution mode of 50 to
  200 megapixel sensors (apps get it on few phones, and none is here to try).

**Photos.** Small (3 MP), Standard (12.6 MP, quality 92, as until now), Full
(the largest JPEG the camera lists, quality 98). **Raw** adds a DNG next to
the JPEG. A DNG is large (about 25 MB at 12 MP) and is written straight into
an encrypted waiting file, as videos are, never whole in memory.

**Controls.** Flash off, automatic or on for photos; the light, for photos and
video, with its strength where offered. *Flash and light are off whenever
the camera opens*: a flash gives away who holds the phone. Zoom, over all the
phone says it has, from its widest lens to the end, however much of that is
only enlarged; the screen says from where on it is. A stop for each lens; the
phone changes lenses by itself where it can, else they are cameras of their
own, which the Zoom button opens. That would end a video, so during one only
the lenses of the open camera are offered. Tap: focus and exposure there. Hold: they stay locked
until the next tap. Brightness, in the camera's own steps.

**Capture keys.** Same keys, same rules. They use the vault's chosen levels,
handed over when the recorder is armed. If the camera refuses a level the next
lower one is tried, down to 720p: a worse recording beats none. No raw
photos (too slow and too much memory for a press that has to count), and
never flash or light.

**The cover's camera** may get flash, zoom, focus and brightness. It gets no
levels, no raw, and no word that a gallery's camera would not have.

### 2.1 Photos during a video

A photo during a video should be as large as any other. Whether a camera can
do that beside the video is worked out once for each level, before a video
begins and never by trying during one. In this order, the first that goes:

1. The screen, the video and a photo of the size chosen in the settings.
2. For videos up to 1080p without 10 bit: the same, with one stream shared by
   the screen and the video.
3. The same two with a photo no larger than the camera's largest video.
4. The same two with a photo of this video's size.
5. No photos during this video. The button and the tap for it are then gone;
   the button's place stays empty (2.2).

From Android 10 on, the camera is asked (`isSessionConfigurationSupported`).
Where it can't be asked, only what Android's tables promise is used: photos up
to the size of the camera's largest video on every camera except the oldest
kind (LEGACY), and the full size only on cameras of level FULL or higher, up
to 1080p and without 10 bit. That one stream can be shared is promised by no
table, so there it is not tried. With 10 bit it isn't either: the screen would
show wrong colours.

**Whether the video keeps its frame rate** beside such photos is only asked
for from Android 15 on, and only with cameras that answer it (query version
35, the frame rate among the session's keys); the session is then begun with
the same rate. With every other phone a yes means that the pictures go
together, not how fast: "High" (60 a second) with photos in full size is
promised by nobody there.

One photo at a time, with a request of its own; the one that keeps the video
going is not touched. A photo that is refused, or has not come after five
seconds, is said to have failed, and the video goes on. No raw photos and no
flash during a video.

**Stop with a photo still on its way** waits for it, 1.5 seconds at most.
Until then both the video's pictures and its sound go on, so **such a video
runs up to 1.5 seconds past the press**, with what was seen and said in that
time. The same holds when the camera is closed, for example because the vault
locks. With the capture keys a video goes on until the photos pressed before
Stop are there, ten seconds at most for each; mostly that is far less.

The picture of a photo that was given up may still come, and must not be
taken for the next one. While that is possible, a picture only counts if its
time stamp is the one the camera gave when it took the photo (PhotoMatch.kt;
for all photos, those of the capture keys too).

**Full storage.** Before a photo is taken, its size at most is compared with
what is free: on the phone, where it can wait, or in the vault. A JPEG is
counted as large as the same picture not packed (1.5 bytes for each point, 64
MB at most). If neither has that much, none is taken, and the screen says why.
Should the phone fill up after that, before the photo is kept, it is lost, and
that is said. A raw photo that finds no room is left out; its JPEG is taken.
The capture keys compare with the phone alone, as they can't see the vault.
They have no screen, but a buzz of its own for a photo that failed or was
refused: a rattle of six short ticks (20 ms each, 20 ms apart). Refused at the
press, it comes instead of the photo's tick; failed later, after it. With
vibration off nothing is felt, and only the vault shows, once it is opened,
that the photo is missing.

A photo that arrives after its vault has locked is kept encrypted to that
vault, like a recording, and moves in at its next unlock. After a lock the
app's process ends (see "A lock doesn't wait" in section 3): a photo that
hasn't arrived by then is lost.

At 60 pictures a second a photo in full size may cost a picture of the video.
Only a real phone shows that.

### 2.2 The screen

One screen for photos and videos, without modes.

- **Top:** close, how long a video can still be (while recording: how long it
  has been, and how much is left), the settings. During a video there are no
  settings: most of them would end it.
- **Bottom:** Light, Zoom, Dark; under them Photo and Video. While recording,
  Stop is exactly in Video's place, on every phone. Where no photos can be
  taken during the video, Photo's place stays empty: if Stop took the whole
  width, a press on Photo out of habit would end the video.
- **A tap on the picture** starts a video, takes a photo or only focuses, as
  chosen. During a video it takes a photo, or focuses if that was chosen. It
  never ends one.
- **Nothing a thumb may be on moves.** What is said, a progress bar and
  "Focus held" lie over the picture and take no room; a long message ends
  beside the zoom, not over it. The Zoom button keeps its place when there is
  no lens to go to. On a phone with one lens there is no such button.
- **Dark:** all black, and the recording goes on. A tap anywhere only brings
  the picture back. The phone's status bar is hidden meanwhile, and what is in
  the navigation bar is asked for in dark on black (Android 8 and later). Both
  are as before with the picture, when the camera is left, and at a lock.
  The navigation bar is not hidden, because Android then lays its own bright
  panel ("Viewing full screen") over the top third, each time until "Got it"
  was pressed on it once on this phone, in whatever app.
  What stays visible: Android's own green dot for a camera or microphone in use
  (Android 12 and later), in the upper right corner, which no app can hide; and
  the thin line at the bottom that gestures have instead of buttons. Android
  gives it its colour itself, light by its source code, and it stayed light on
  the emulator (Android 16). Three buttons were dark grey on black there. The
  green dot is in none of the pictures taken there; that says nothing about a
  real phone. The text in the dark names the dot and the line for its first
  three seconds.
- **Record as soon as the camera opens** (off at first): once there is a
  picture. It asks nothing by itself: without the microphone's permission it
  doesn't begin, and says so. Only at the first opening, not when the camera
  is changed.
- **A buzz** when a video starts and two when it ends, unless switched off.
- What was chosen is kept inside the vault, for each vault its own. The video
  level and photo size are also the capture keys'.
- Where photos were taken is asked for after the first shot, when the screen
  was left alone for four seconds. That first shot therefore has no place.
  Once it is allowed, the phone's location service is asked from the camera's
  opening until it closes: every second until the place is known to 25 m, or
  for 30 seconds, then every ten, and every second again while the phone moves
  faster than on foot. A photo gets the place that is likely the nearest by
  then: an exact one counts less the older it is and the faster the phone
  moved. Android may show its location icon all the while: it does so for any
  request for the satellites' place that comes more often than every five
  minutes. Without the permission nothing is asked.
- During a video the phone's screen stays on, and the vault does not lock
  because nobody touches it. It locks as ever when the app is left; with "Lock
  when I leave the app" switched off, after the idle time, which counts again
  as soon as the app is no longer in front, and while the phone sleeps. The
  video ends there, and what was stored of it is kept.
  After Stop the vault stays open in the same way until the video is finished,
  but for a minute at most (`CameraScreen.finishing`), so that a camera that
  hangs can't hold it open. That is a little over what the phone's side allows
  itself for it: 1.5 seconds for a last photo, 40 for the file, and 10 until
  the camera shows its picture again. A camera that hangs may be tried several
  times for that; the minute doesn't wait for it, the video is finished by then.
  What that means for a phone put down while it films:
  [THREAT_MODEL.md](THREAT_MODEL.md), "A phone put down while it films".

## 3. Long recordings

- **Parts.** A recording waits in one encrypted file until it moves into the
  vault, and that file had no limit: at 120 Mbit/s it would pass 4 GB in under
  5 minutes. It is now cut at 2,000,000,000 bytes, at a key frame, without
  stopping the encoder, so no picture is lost between parts. Each part is an
  item of its own, "(part 2)" in its name.
- **Free space.** Moving a part in needs its size a second time. Recording
  stops by itself, and is kept, when what is free falls below the largest
  part plus 300 MB. Until now a whole recording was needed twice.
- **Room in the vault.** Without storage pieces the vault holds 3 GB: at most
  3 minutes of Best, 15 of High, 47 of Standard, less what is in it. A part
  that doesn't fit is not lost; it waits, encrypted. See section 3.1.
- **Write speed.** Best is 15 MB a second, encrypted and flushed to the flash
  four times a second. Writing gets its own thread and a queue of at most
  64 MB, so that one slow flush costs no pictures. If the queue is full,
  pictures are lost, and the app says so at the end.
- **Sound.** One thread does nothing but read the microphone; another gives the
  encoder what was read, and waits for it as long as it takes (`SoundFeed`).
  In between at most 10 seconds wait, in memory: 0.9 MB, or 1.9 MB in stereo.
  Each bit is wiped once the encoder has it, and all of it however the
  recording ends. If that is full, the microphone's own buffer fills: 4
  seconds, or less on a phone that refuses so much. That one belongs to
  Android, and the app can't wipe it. Only when it runs over is sound lost.
- **The end of the sound.** At Stop the microphone has not delivered the last
  bit yet. It is waited for, one second in all, so that a microphone that
  gives nothing more can't hold up Stop. What was recorded until Stop is still
  encoded, as long as something moves on: after five seconds in which nothing
  did (three in the sound recorder) an encoder counts as stuck, and after 15
  seconds the file is closed in any case (`EndLimit`). What the microphone
  records after Stop is not in the video. On the emulator Stop takes as long as
  before: 0.3 seconds for a video, 0.16 for a sound recording. Before the
  storage is waited for, the microphone is off and what waited is wiped.
- **A lock doesn't wait for any of that.** The vault closes while the camera is
  still finishing: 4 milliseconds on the emulator, 50 with the emulator kept
  busy, when the camera took 4.6 seconds. Then the app's process ends, and with
  it the camera, the microphone and what waited in memory. If that comes before
  the file is finished, the end of the video is missing; what was stored until
  then is kept, encrypted. The capture keys' recorder has a process of its own
  and goes on, as before.
- **Why sound was lost before.** What the encoder has finished is taken by the
  thread that also takes the pictures, and it took one piece of sound each
  time round. On the emulator that was too slow: with the queue, but still one
  piece at a time, all 10 seconds of it filled up within a minute, three times
  out of three. Taking all of the sound first is no way out: while it caught
  up, no picture was taken for up to 2.6 seconds (6 on a slower emulator), and
  the camera had to wait. So they take turns (`Turns`, SoundFeed.kt): at most
  four pieces of sound, then a look for a picture. And the thread has the
  priority that Android gives sound. Without that the queue was full in three
  of nine videos on the slower emulator, with it in none of ten.
- **Sound that is still lost.** On the emulator at its normal speed: none, in
  videos of a minute and in one that ended by itself. With two busy loops for
  each of its cores it makes 6 pictures a second instead of 29. Of twelve
  videos of a minute one lacked 1.9 seconds, in five gaps, and three their last
  sound, up to 3 seconds; before the count went up to the last picture (see
  below) the names of these three said too little, one of them nothing. Of
  five recordings that ended by themselves, because the storage was full, each
  lacked its last sound, 1 to 18 seconds. In the three of them that were
  looked at closely most of it was from before the end. In two of these it was
  also seen that the queue was nearly empty then, and that the microphone gave
  nothing in the second that it is waited for. Why it was so far behind is not
  known; the emulator's own microphone reports errors in that state.
- **Pictures after the end.** When the end is told to the encoder of the
  pictures, that returns at once, but an encoder that is seconds behind goes on
  taking pictures until the camera has really stopped. After Stop that was up
  to 0.3 seconds under that load. When the recording ends by itself nobody
  stops the camera until the screen asks the next time: up to 3.8 seconds.
  These pictures stay in the video and have no sound. So the sound counts as
  missing up to the last picture, if that is later than the end
  (`SoundGaps.atEnd`). If the last picture is earlier, the name can say a
  little more than the file lacks.
- **Not said rightly: a video in parts.** What is missing at the end is in the
  name of the last part. Under that load a first part had 62 seconds of
  pictures and 44 of sound, and its name said nothing; the message at the end
  gave the whole of it, 18.5 seconds.
- **Sound that is missing** is told from the times of what was recorded: what
  comes after it is late. The seconds are counted, kept with the recording,
  encrypted, and told at the end and in the item's name: nobody sees the end
  if the vault locks first, or if a recording has to wait for room. In the
  video it is a gap in its place: the frame before it lasts until the next one
  begins (`Mp4Writer`, Mp4Export.kt). It counts as a gap when the sound would
  otherwise be heard more than 35 ms before its picture, however that came
  about; from 45 ms on it is noticed (ITU-R BT.1359). Else the frames stay
  evenly spaced, as the encoder made them. A sound recording has no times;
  there what comes after moves up.
- **Where the gap is.** Android says when the newest sound was recorded, not
  the sound that is read next. Once the microphone's buffer has run over, that
  time is at once later by the whole gap, though up to 4 seconds from before
  the gap are still to be read. Measured on the emulator, with six seconds in
  which nothing was read. So a later time counts only from the moment it was
  given for (`SoundClock`). Before, those seconds would have been moved behind
  the gap.
- **Sound that is behind at a cut.** A part should have the sound of its own
  pictures. If the sound is a second or more behind, the part goes on until it
  has caught up, over three more key frames at most, about three seconds.
- **Heat.** From Android's "severe" the screen says the phone is getting hot
  and names a lower level. The app doesn't stop: every second is already
  stored, and if Android takes the camera away the file is finished and kept.

### 3.1 The true time left

Decided on 26 December 2026: shown in every vault, a decoy too.

**One number, the smaller of two:** until the phone's storage is too full to
go on, and until the vault can't take all of what is being recorded. The
vault's own room is what is free in it plus what it may still grow by,
storage pieces included, as far as the phone has the storage for that growth
(a new piece's spare copies grow with it). It is an estimate and reads as
one: rounded down, at the rate the encoder is told to keep to. A quiet scene
takes less.

A recording **does not stop** when the vault is full. Losing what is
happening is worse than letting it wait, encrypted, in the app's storage.
It stops only for the phone's storage.

| When | The screen says | Built |
|---|---|---|
| Before | Room for about 34 min | yes, for the level in use |
| Before, under 10 minutes | Storage almost full · room for about 8 min (amber; red under one minute) | yes |
| Before, under 10 seconds on the phone | The phone's storage is too full for a video. (None is begun.) | yes |
| Before, the vault is full | No room in the vault. What you record is kept, encrypted, and moves in when there is room. | yes |
| During | about 32 min left | yes |
| During, under 5 minutes | Storage almost full · about 4 min left (amber; red under one minute) | yes |
| During, once the vault can't take it | waits for room · about 31 min left | yes |
| The phone's storage ends it | The phone's storage is full. The video ended here and is kept. | yes |
| After, all of it is in | Video saved to the vault. / Video saved to the vault, in 3 parts. | yes |
| After, some of it waits | 1 of 3 parts is in the vault. 2 wait, encrypted, until it has more room: add storage pieces in Settings, or delete something. | yes |
| In the vault, while something waits | 2 recordings wait for room (3.4 GB). **[Make room]** | yes, also on the camera before a video |

At the top it is short ("about 34 min left", "32 min left"). The whole sentence
stands under it once there is something to say: storage almost full, or none.

**Make room** opens a small sheet, the same in every
vault: *Delete something*, the vault's list with the largest first, and *Add
storage pieces*. The first works everywhere; the second needs Android to
allow this app to install apps.

What waits moves in by itself: when a piece is added, when something is
deleted, at the next unlock. A photo that finds no room waits in the same way.

**Only the open vault's own is counted.** A waiting file's header is hidden
under its vault's public key, so the open vault can tell its own by its
public keys. Two kinds can't be told that way: files of version 2.1.0, which
are tried with the vault's private key, and damaged ones, which are not
counted. That there are files that aren't its own is said nowhere.

**In a decoy the number says something.** A decoy that holds little and yet
has "room for about 40 s" shows that something else takes the space. The
screen therefore gives the number without saying whether the phone or the
vault is the limit, and names the vault only once it is full. That does not
hide it from somebody who compares it with the phone's free space. Settings,
Storage pieces, already shows the file's full size in every vault, and an
import that doesn't fit already says so.

**Nothing readable reaches the storage.** Video, sound and DNG go from memory
into the waiting file, sealed to the vault's public key; a JPEG stays in
memory until the vault has it. There are no temporary files.

### 3.2 Touches

In `lib/camera/picture_touch.dart`. A tap on the picture starts a video or
takes a photo, so nothing that is not a tap may count as one:

- **One finger, down and up:** a tap, when it lifts. It may slip up to 30
  (about 5 mm). Flutter's own limit is 18, meant for lists, where a drag
  scrolls; here a drag means nothing, and the hand is in a hurry.
- **It stays for half a second:** it focuses there, and lifting it is no tap.
- **It moves further:** nothing, even if it comes back.
- **A second finger touches,** early, late or during a hold: from then on
  nothing counts, on the picture or on a button, until every finger is off
  the screen. Two fingers zoom if at least one is on the picture.
- **Stop is a plain tap.** For half a second after it appears, a touch that
  begins there does nothing: it takes the place of the button that started
  the video, and a double tap would end what it has just begun. A tap on the
  picture never stops a recording.

The price: a finger of the hand that holds the phone, resting on the picture,
keeps the buttons from working until it is lifted, Stop too.

### 3.3 The seconds before the tap

A switch, **off at first**. A video then begins five seconds before it was
started, two at Best.

- For that the camera's picture and the microphone are encoded from the moment
  the camera opens, **before anything is pressed**. The switch says so.
- What is encoded is only in memory, and so is sound that waits for its
  encoder. What is older is overwritten with zeros and let go of; all of it is
  when the camera closes or the app is no longer in front. No file exists before a video is started.
- After a video the camera keeps the next ones by itself. If the app is left
  before the video has ended, the camera is told at once not to.
- Encoded pictures depend on the ones before them, so what is kept begins at
  one that stands on its own. They come every second: up to a second more is
  kept than said.
- Memory: about 6 MB at Standard, 19 at High, 45 at Best, worked out from the
  bit rates and not measured. Never more than 64 MB or a quarter of what
  Android gives the app; then it is less time.
- It costs battery and heat like a recording that is not written. How much is
  not measured.
- A phone that is hot or short of memory gives them up, and so does the camera
  while the capture keys record. The screen says so.
- Photos are then taken as during a video (2.1). With flash or raw, or where
  the phone takes no photos during a video, the seconds are given up for the
  photo and begin anew.

### 3.4 Replacing the oldest when everything is full

A switch, **off at first**, for each vault its own. Turning it on shows a
warning and, if there is no backup, a way to set one up; it takes a hold and
the vault's PIN. Turning it off takes the PIN too, as every setting about what
happens to the vault's data does. It is asked for each time.

**When.** Only once the phone is full and the vault has no free place. The
phone counts as full while 300 MB or less would be left, and for a video
sooner: when what is left is less than it records while a finished part moves
in. From then on the vault doesn't grow any more, as that would take the room
the video needs.

**What goes.** What this app's camera, sound recorder and capture keys
recorded, before the camera was opened, and that is whole on the phone. Never
favourites, notes or imported files, nor what is only in the backup already.
First what the backup has, then the rest; the oldest first in each. If all of
it together is not enough, nothing goes, and the recording ends as in a vault
without the switch.

"Before the camera was opened" goes by the phone's clock. If that is set back
in between, it doesn't hold: something recorded since may then go too.

**How a video goes on.** The vault's file never gets smaller, and a running
video is written outside it. So deleting alone gives the phone nothing back:

1. The recorder ends its part at the next picture that stands on its own and
   goes on with the next one. Parts get as small as 64 MB.
2. The oldest recordings are deleted, as many as this part needs. That and the
   note of it are one commit of the vault.
3. The part moves into their place, and its file outside is deleted. Only that
   gives the phone room again.

Something goes only when the finished part that takes its place is there, and
has been opened: one that moved in before, is empty, can't be read or belongs
to another vault costs nothing. It is one after the other: a photo taken while
a part moves in waits, in the phone's memory, until that is done. If
the app dies between 2 and 3, the part is still outside, encrypted, and moves
in at the next unlock.

**How fast.** Replacing writes everything twice: random data over the old, then
the new. The recorder counts on 5 MB a second for both together, and cuts so
that it has twice the time it needs. That is an assumption, not a measurement.
By calculation a video of 3 MB a second then never ends for want of room; one
at Best (15 MB a second) ends by itself unless the phone is faster.

**Who may.** Only a recording its owner began in the open vault. One that began
by itself ("Record as soon as the camera opens") never does, whatever is
pressed meanwhile: that happens in a pocket too. Nor does a photo pressed
during it: that moves in if there is room, and waits otherwise. Nothing is
replaced while the vault is locked: the capture keys need no PIN, and whoever
holds the locked phone could push out what is in it. After the unlock a line asks, but only if
the phone is full as well; otherwise storage can be added to the vault. It
shows which would go, and of each whether it stays in the backup or is gone for
good. Only those shown may then go, and only in that way: if they turn out not
to be enough (one was made a favourite, or the backup
hasn't got it after all), nothing else goes instead, and the line asks again.

**The backup is never told to delete.** Of what it has, only the phone's copy
goes; the item stays in the vault's list and can be fetched back. A photo
leaves its small copy; of a video or sound none is made, as that would take the
encoder the new video needs. The ids of all that is gone for good are kept in
the vault, and the backup sends no deletion for them, whatever its own notes
say.

What the backup has is known from what the phone noted when it sent it. The
server is asked as well, for ten seconds at most each time something has to give
way: whether that version is still the current one and every piece is there. It
isn't asked if the vault is backed up by hand only, or while a backup is
running. If it answers no, the item stays on the phone, and something else goes.

That is less than "Free up space" does, which reads back what the server holds
before anything leaves the phone. So such an item has its own mark and words, in
the list and when opened: "The backup says it has all of it (asked on …)", or
"In the backup when last seen on …" if the server wasn't asked or didn't answer.
That date is when the backup took it. If a fetch, or the backup's own
look at what is only there, finds a piece missing or damaged, the item says so
instead, with the date, and an alarm is raised (`gave-way`); until that is marked
as read, nothing more is left to this server. The item stays in the list, and the
fetch can be tried again. Nothing looks for this by itself: a missing piece shows
only when the item is fetched, renamed, tagged or made a favourite.

An item stays as well if it can't be told what the backup has of it: half sent,
renamed since, still in the queue, or while an alarm about the server stands.
So does all that the backup has once it has told this phone that its access is
revoked, or that it may only finish sending: it could fetch nothing back.
Backups made by earlier versions lack one note this needs; the first backup with
a connection after the switch was turned on fills it in. Until then those items
stay.

**Afterwards** the vault says how many were replaced, which, from when, and what
became of each, until the list is cleared.

**Not covered.** At Best a video may still end by itself once everything is full
(see above). A sound recording always ends when the phone is full, as before.
Whether a real phone reaches 5 MB a second isn't tried; the emulator says
nothing about it.

## 4. What a file gives away

| | JPEG | MP4 | DNG |
|---|---|---|---|
| Phone make and model | yes | yes | yes |
| Time | yes | yes | yes |
| Place, if the app may use it | yes | yes (where it began) | yes |
| Lens, exposure, ISO | yes | no | yes |
| Android version and build | depends on the phone | no | yes, as "Software" |
| The sensor's calibration and noise profile | no | no | yes |
| Serial number | the app writes none; a phone's own camera software may | no | the app writes none |

This is kept as today: it is evidence, encrypted in the vault, and an export
carries it. Photos and video of any kind can also be traced to one sensor by
its noise; raw data makes that easier. The cover's camera and the capture keys
record no place.

## 5. Tests

- **On the computer:** which level a phone gets, from lists of what cameras and
  encoders offer; the way from a tap to a place on the sensor, for every
  rotation, mirrored and zoomed; cutting into parts (none too large, none
  missing, each playable); the H.265 header; the free space rule; what waits
  for room (over a restart, after room was made, weeks later); sound with gaps,
  also at a cut, with its picture; what gives way
  when everything is full, and what never does; the export's
  rules, each with a lock, a cancel and a copy that doesn't match.
- **On the emulator:** export through Android's real folder picker; recording
  at the levels it has; parts, with a small limit; a video going on while old
  recordings give way, on a phone that only says it is full (debug builds), with
  smaller parts than on a full one; DNG if its camera makes one;
  pictures of the screen, also of Dark, and of the phone's bars after a tap,
  after Home and after a lock.
- **Only on a real phone:** 4K, 60 frames, hardware H.265, 10 bit, several
  lenses, a real flash, heat, write speed, unprocessed sound. Untested until
  someone tries them.
