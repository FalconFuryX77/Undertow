# Changelog

Every release of Undertow (called SecretVault until v3.0.0), newest first.
Security-relevant changes are marked **security**.

## A vault left open locks in time (unreleased)

- **security** A vault left open could still be open hours later. Its time
  was kept by timers alone, and those stand still while the phone sleeps or
  Android has frozen the app; coming back into the app then started the time
  from zero. So it was with "Lock when I leave the app" turned off, and also
  with it on, if the app was left while Android's file picker or a
  permission question was open. Now Android tells the app how long it was
  away, sleep included, before anything is drawn, and a vault whose time is
  up locks at that moment: what comes on screen is the cover. **By their
  code, released versions have this too: v2.1.0 to v3.2.1.**
- **security** With "Lock when I leave the app" off, a vault left while a
  file picker or a permission question was open did not lock at all, even
  with the phone awake. It now locks after three minutes. (By their code,
  released versions have this too: v2.1.0 to v3.2.1.)
- The times themselves are the ones there were: with the switch on, the
  vault locks as the app is left, or after three minutes if such a screen of
  Android's was open; with it off, after the time set under "Lock when
  idle". With the switch off, an import, an export, a backup, or a recovery
  code being copied down (for ten minutes at most) still holds the lock off.
  A restore still gets the cover instead of a lock.
- **security** With the switch off, sound that was being recorded kept the
  vault open while the recorder's screen was open, also after the app was
  left or the screen went off, for as long as the recording ran. **In
  released versions too: v2.1.0 to v3.2.1.** Now that counts only while the
  app is in front. Once it is left the vault locks after its idle time, as
  above, and the recording goes on. The same holds for a video in the
  vault's camera, which ends at the lock; what was stored of it by then is
  kept.
- **security** A PIN takes about a second to check. If the app was left, or
  the phone fell asleep, in that second, and the app was back before the
  check had ended, the vault opened, however long that was. Now it opens
  nothing if "Lock when I leave the app" is on, or if the app was away
  longer than its time. The PIN has to be typed again; it does not count as
  a wrong one. The duress PIN, the stop code and a wrong PIN do what they
  always do, but the same is seen and felt after every PIN: no vibration, no
  message, and the app starts again at the cover (during a restore the cover
  just stays, except after the duress PIN). By their code, released versions
  have the fault too: v2.0.0 to v3.2.1.
- **security** Found on the emulator: a wrong PIN whose check was cut short
  like that did not count after all. The count was not yet on the phone's
  disk when the app's process ended; by the code, nor was the lockout after
  the fifth. Now the app waits until they are. No release has this fault.
- A message of the vault that was on screen at a lock slid out over the
  cover. It now goes at once.
- **security** If the vault locked just after a sheet, a dialog or a screen
  of it was closed, the vault stayed on screen until that had finished
  closing: up to half a second. If it locked while it was opening, its
  "Add" button stayed on the cover. Right after setup or a move in, the
  screen of that was seen under the cover sliding in. Now a lock ends all of
  that at once, and the next thing drawn is the cover. (By their code,
  released versions have this too: v2.1.0 to v3.2.1, the button since
  v3.0.0.) One case is left: a lock while setup is still waiting for a
  server. Setup then stays on screen until the app's process has ended.
- Tried on an emulator (Android 16): coming back after Home, after the
  screen was off, from the file picker and from a permission question, and
  after Android had frozen the app. An emulator doesn't really sleep; a
  phone that has is not tried yet.

## The vault's camera (unreleased)

Recording and storage:

- A long video is cut into parts of 2 GB at most, at a picture that stands
  on its own, without stopping: no picture is lost between them. Each part
  is an item of its own, "(part 2)" in its name. Before, one file grew
  without a limit.
- A recording stops by itself, and is kept, while there is still room to
  move its largest part into the vault.
- If Android takes the camera away during a video (another app, too hot),
  the video is finished and kept. Before, the vault's camera did not notice.
- Encrypting and writing have a thread of their own, with up to 64 MB
  waiting in memory, so that one slow moment of the storage costs no
  pictures.
- A video whose last bytes take long to write is no longer offered for the
  move into the vault before it is complete.
- **Sound is no longer thrown away when the phone is busy.** Videos of the
  vault's camera lost what the encoder had no room for, mostly because the
  app took too little at a time of what the encoder had finished. Now it takes
  more, in turns with the pictures; the microphone is read by a thread of its
  own, and up to 10 seconds of sound wait in memory for the encoder, and up to
  4 more in the microphone's own buffer if the phone allows that. What waits in
  the app is wiped once it is used, and however the recording ends. The videos
  of the capture keys, which no release has yet, are made the same way.
  **In released versions too: v3.0.0 to v3.2.1.** Measured only on an emulator,
  in videos of about a minute: before, 10 to 15 seconds of sound were missing
  from each of three; now nothing from three. The worst case is an emulator
  that makes about 6 pictures a second instead of 29. Before, on a night when
  it was that slow by itself, 24 to 25 seconds were missing from each of three;
  now, kept busy on purpose, up to 3 seconds from four of twelve. Recordings
  there that ended by themselves, because the storage was full, lacked more: 1
  to 18 seconds at the end, each of five. A phone that is as slow as that can
  still lose sound, above all at the end. A real phone was not tried, neither
  before nor after.
- **The end of the sound is no longer cut off.** When a video or a sound
  recording is stopped, the app waits for the last sound from the microphone, a
  second at most, and lets the encoder finish what waits as long as it gets on
  with it, 15 seconds at most; before, it had 5 seconds, or 3 in the sound
  recorder. On the emulator Stop takes no longer than before. Locking the vault
  waits for none of it.
- The same for the sound recorder, on its screen and with the volume keys.
  **The code that throws sound away is in v2.1.0 to v3.2.1.** It was not seen to
  happen: on the emulator nothing was missing from two recordings of a minute,
  neither before nor after.
- If sound is missing all the same, the app says so, with the seconds: at the
  end, like lost pictures, and always in the name in the vault, "(3.2 s of
  sound missing)". No notification says it. Less than a tenth of a second is
  not told, nor is up to 0.3 seconds at the very end.
- Pictures without sound at the end count as well. On a very slow phone the
  encoder goes on taking pictures after Stop, or after a recording that ends by
  itself, until the camera has really stopped. Measured on the emulator, kept
  busy on purpose: up to 0.3 seconds after Stop, up to 3.8 seconds when it
  ended by itself. These pictures stay in the video, but have no sound. In a
  video of several parts the seconds are in the name of the part in which the
  app noticed them; the part before may lack sound, too, and not say so.
- **Sound no longer runs ahead of the picture after a gap.** Where sound was
  missing, what came after was moved up to fill the gap, and so was heard too
  early until the end of the video. Now the gap stays where it was, and the
  sound after it is with its picture again, to within 35 milliseconds as far as
  the times that Android gives are right. That also holds for the seconds that
  were still in the microphone's own buffer when it ran over: they stay before
  the gap. A video without such a gap is the same file as before, byte for
  byte. **In released versions too: v3.0.0 to v3.2.1.** Videos that are already
  in the vault stay as they are, and what was not recorded stays missing; one
  that still waits, encrypted, is put right when it moves in.
- What the vault has no room for waits, encrypted, and now moves in by itself
  as soon as there is room: something was deleted, or storage was added.
  Before, only the next unlock tried again.
- Its key is kept as long as it waits. Before, a recording that waited for
  more than about a week could never be opened again.
- A photo that finds no room waits in the same way. Before, it was lost, with
  an error message. In the released versions (3.0.0 to 3.2.1) a vault is
  never full by itself, but a photo was lost, with the same message, when the
  phone had too little storage for the vault to grow (256 MB at a time).
- The vault no longer begins to grow when the phone has too little storage
  for it. Before, it filled up the phone first and then failed. Where there is
  too little for a whole step of 256 MB, it grows by 128, 64, 32 or 16 MB. A
  photo that still finds no room waits, encrypted, as long as the phone has
  room for the photo itself.
- A photo is no longer lost if the vault locks before it is stored, for
  example when the app is left right after pressing. It is kept, encrypted,
  and moves in at the next unlock. (Not if the camera is still busy with it
  when the app's process ends, which follows a lock at once if the app has
  been left. By the code, not tried.) **By their code, released versions lose
  it, without a word: v3.0.0 to v3.2.1.**
- When neither the vault nor the phone can hold a photo, none is taken, and
  the camera says that the storage is full. Before, it was taken and lost,
  with an error message. The same holds during a video, and for the capture
  keys.
- With the capture keys, a photo that failed or was refused has a buzz of its
  own, a short rattle. Before, it felt like one that was taken. With vibration
  off it still isn't noticed until the vault is opened.
- Stop pressed while a photo is still on its way: the video runs until the
  photo is there, 1.5 seconds at most, its pictures and its sound alike.
- The late picture of a photo that had failed can no longer be taken for the
  next photo. (By the code; never seen.)
- When something waits because the phone, and not the vault, is full, the
  camera says so, and no longer suggests adding storage pieces.
- The camera says how long a video can still be, before and during it, as an
  estimate ("Room for about 3 min"): until the phone's storage is full, or
  until the vault can't take all of it, whichever comes first. Once the vault
  is full it says that what is recorded waits. It warns that storage is
  almost full under 10 minutes before a video, under 5 minutes during it, and
  in red under one minute. With less than 10 seconds of storage on the phone a
  video is not begun. Nothing is deleted or overwritten to make room, unless
  that was switched on (below).
- A video that ends by itself (the phone's storage is full, the camera was
  taken away) is moved in at once, and the screen says why it ended. Before,
  the screen went on counting.
- Something that came while the vault was locked, and found no room then,
  keeps "(while locked)" in its name when it moves in later.
- A video recorded while others were still moving in is moved in right after
  them, not only at the next unlock.

The new screen:

- Photos and videos on one screen, without modes: large buttons for both, and
  a tap on the picture starts a video. In the camera's settings the tap can
  take a photo instead, or only focus. During a video it takes a photo; only
  Stop, or leaving the camera, ends a video.
- Photos can be taken during a video, in the size chosen for photos if the
  phone can do that, else smaller. The settings say how large for each video
  level. A photo that fails does not end the video.
- Four video levels, from 720p up to 4K at 60 pictures a second with H.265 and
  stereo sound, with what each takes per minute and how long it can be. Three
  photo sizes up to the camera's largest, raw photos (DNG, encrypted as they
  are made), 10 bits a colour, less noise reduction and sharpening, flash for
  photos, brightness. Only what the phone says it has is offered. The levels
  hold for the capture keys too.
- Zoom over the phone's whole range, with two fingers, a slider for one thumb,
  or a button that goes from lens to lens. Hold on the picture to focus there
  and keep it.
- The place of a photo taken on the move is the newest one. Before, a more
  exact one could be kept that was up to a minute old: in a car that can be a
  kilometre. The place is asked for every ten seconds instead of every second,
  except at first and while the phone moves faster than on foot.
- On Android 10 and older the app could end while the vault's camera was open
  with the place allowed: Android calls there what the app did not have. **In
  the released v3.2.1 too.** Found in the code; not tried on such a phone.
- Dark: the picture goes black and the recording goes on. The phone's status
  bar is hidden with it, and dark navigation buttons are asked for. Android's
  own green dot for a camera in use, and the thin line that gestures have
  instead of buttons, stay visible.
- Can be switched on: recording as soon as the camera opens.
- Can be switched on: a video begins five seconds before it was started (two
  at the best level). **security** The camera and the microphone then run from
  the moment the camera opens; those seconds are kept in memory only, and
  thrown away unless a video is started. When the app is left they are no
  longer kept until it is back, also if that is during a video.
- A buzz when a video starts and ends, which can be switched off.
- Can be switched on, and off again, with the vault's PIN: when the vault and
  the phone are both full, a recording goes on and replaces the oldest ones
  made with this app. **It deletes recordings that are not in the backup for
  good.** Never favourites, notes or imported files, never while the vault is
  locked or for a video that began by itself, and never in the backup. The
  vault then lists what was replaced. At the best
  level a video may still end by itself; a sound recording always does.
- "Make room", on the camera and in the vault, while something waits: delete
  something, the largest first, or add storage pieces.
- **A video no longer ends because nobody touches the phone.** Before, the
  vault locked after ten minutes without a touch at the latest, and that ended
  the video (it was kept); and the phone's screen could go dark during it. The
  vault does not lock for that reason either while a stopped video is still
  being finished, for a minute at most.
- Where photos were taken is asked for after the first one instead of before
  the camera opens, so that the question is not in the way. The first photo
  after installing the app therefore has no place.
- The camera's settings are kept inside the vault, for each vault its own. They
  are not part of the backup.

Not tried on a real phone yet: 4K, 60 pictures a second, H.265 in hardware,
10 bits, several lenses, a real flash, and photos in full size during a video.
The design: [CAMERA_DESIGN.md](docs/CAMERA_DESIGN.md).

## After a full-screen video (unreleased)

- On Android 9 and older the phone's status bar and navigation bar stayed
  hidden after a vault video had filled the screen, on the cover too. They now
  come back as they were when the app started, also if the vault locks
  meanwhile. **In released versions too, up to v3.2.1.** Found in the code; not
  tried on such a phone.

## Exporting several items (unreleased)

- Several items can be exported at once: long-press an item in the vault
  (or its menu, Select), pick others, and export them into one folder chosen
  in Android's own folder picker, with progress and Cancel. Each copy is
  byte for byte what the vault holds, whatever its size.
- Settings, "Ask for the PIN when exporting": off at first, so an export asks
  for no PIN, one file or several. Switched on, both ask for it before the
  place is chosen, and a wrong one counts towards the lockout. Switching it
  on or off needs the PIN, as other settings do (below). Each vault has its
  own switch, kept inside it; it is not part of the backup. Moving the whole
  vault out always asks. "Copy to phone" in a note never does.
- Each copy is read back when it is complete. One whose size or SHA-256
  differs is deleted, and the report names it.
- Nothing is overwritten: a name that is taken gets " (2)" and so on.
- Each copy is listed under "What I exported" before it is written. A lock
  or Cancel stops at once and deletes the copy being written; the finished
  ones stay and are listed.
- Items whose full size is only in the backup are left out unless you
  choose to fetch them first. Notes are left out. Both are said beforehand.
- Checked on an emulator with Android 16, through its folder picker
  (`tool/export_several_test.sh`). Not tried: an SD card, or a folder that
  a cloud app offers.

## Settings ask for the PIN (unreleased)

- **security** Changing a setting about getting into the vault, locking it,
  or what happens to its data now asks for the PIN of the vault that is
  open. Before, whoever held the phone with the vault open could turn the
  locks off, set another way in, disconnect the backup or turn off being
  erased remotely, with a tap. It asks for: "Lock when I leave the app"
  and "Lock when idle"; the way in from the cover; on the Backup screen
  connecting, disconnecting, starting over, automatic backup, uploading
  while locked, previews first, full size only on Wi-Fi, Tor, what this
  phone keeps, how long old versions are kept, the stop code, sealed mode,
  and revoking a phone; remote erase; adding storage pieces and their
  size; "Ask for the PIN when exporting"; and, in the camera's settings,
  replacing the oldest recordings.
- **security** The fifth PIN refused inside an open vault now locks it. That
  is a wrong one where the app asks for the PIN, or a new PIN that is
  already taken. They count together with the wrong ones at the lock
  screen, and the same lockout runs. In v2.1.0 to v3.2.1 the fifth started
  the lockout, but the vault stayed open, and whoever held the phone could
  go on trying which PINs are taken. What is running is cut off, as by any
  lock: an export, a move, a restore. As at the lock screen, wrong PINs are
  remembered for 24 hours after the last one, and the right PIN doesn't
  start the count again.
- **security** Putting away a backup alarm, or the warning that an older
  copy of the vault file was put back ("I have read this"), asks for the
  PIN too, so that nobody else can hide it from you. Anyone who has the
  vault open can still read them. "Later" closes the warning until the next
  unlock.
- It asks once for each visit to Settings, and again after the vault locks,
  the app is left or the phone's screen goes off, or two minutes pass
  without a touch. Changing the PIN, the decoy, the duress PIN, erasing and
  moving out ask every time, as before.
- A cancelled or wrong PIN leaves the setting as it was. It is the same in
  every vault.
- Not asked for: looking at settings, the launcher name and icon, the
  capture keys, backing up now, fetching and restoring.

## Uploading while locked, changed during a backup (unreleased)

- **security** "Keep uploading while locked" switched off, or a stop code
  set, changed or removed, just as a backup was setting up the upload queue:
  the change could be undone by that backup, without a word. The same could
  happen to the note that a stopped queue's login is still to be turned off
  on the server. A backup now leaves such changes alone, and does not set up
  a queue that was stopped meanwhile; the next one does. **By their code, in
  released versions too: v3.1.0 to v3.2.1.**
- Disconnecting during a backup leaves no upload queue behind.

## A lock while something is still running (unreleased)

- **security** The check that notices an older copy of the vault file put
  back in place could miss one. If a vault was opened (the same one, or
  the decoy after the real one) before the last lock had finished
  recording its last change, that lock wiped the key the newly opened
  vault records with. Its changes then went unrecorded until it was next
  opened, and an older copy put back in between was not noticed. Each lock
  now ends only its own, and an unlock waits for the record. **This is in
  released versions too: v3.0.0 to v3.2.1.**
- **security** The warning that an older copy of the vault file was put
  back could be lost: it was given once, even if the app was left while the
  PIN was being checked, or the vault locked before it was read. It is now
  given at each unlock of that vault until it has been put away there, and
  nothing outside that vault shows that it is due. **In released versions
  too: v3.0.0 to v3.2.1.**
- **security** A lock waited for the backup server. While an item's full
  size was being fetched back, or a backup restored, the vault could not
  finish closing until the server had answered. On a line that stopped or
  only dripped that could take many minutes, with the keys still in memory
  and the app's process still running (on an emulator it was still there
  after 166 seconds). A lock now drops the connection at once and keeps
  nothing of the item under way. Cancel while fetching does the same; on a
  dead line it did nothing before. **By their code, a restore in released
  versions has this too: v3.0.0 to v3.2.1.**
- A file that was just being opened when the vault locked was reported as
  modified or damaged. Nothing was wrong with it: the lock had wiped its key
  under the read. It now says that the vault is locked (by their code, in
  released versions too: v3.0.0 to v3.2.1).
- **security** If the vault locked while something was still running, what
  came at the end of it could be on the cover: a message about how it went
  (that a decoy vault was created, or the name of an imported file), or a
  question, such as "Start over" asking for the recovery code. A screen of
  the vault that a lock has taken away now opens and says nothing any
  more, whatever it was waiting for. An export that ends when another
  vault has been opened since says nothing there either. **The messages
  are in released versions too: v2.0.0 to v3.2.1.** In each of them a file
  shredded just before the app was left is reported on the cover when the
  app is opened again; the message that a decoy vault was created has no
  better guard in their code. The question for the recovery code is not in
  a released version.
- If the vault locked in the background during a move out, a decoy setup, a
  fetch from the backup, shredding an open file or saving a note, the end
  of that work closed the cover along with its own screen or dialog,
  leaving an empty screen. The cover stays.
- If the vault locked before a restore or a move in at setup had ended, its
  home screen was opened all the same (locked, and gone again at once), and
  a restore could go on asking about other phones or offer a "Try again"
  that could not work. The app now goes to its cover, as after any lock.
- **security** If the app was left while a new vault or a move in was still
  being made, the vault opened behind the user's back and stayed open until
  the inactivity lock. It is now made to the end and then locked at once.
  Coming back to the app, also from a system picker, no longer counts as
  leaving it.
- "Back" does nothing while a new vault is being made or restored. On a
  first start it could close the app in the middle of it (by their code, in
  released versions too: v3.0.0 to v3.2.1).
- A restore from the backup (at setup, "Restore files from the backup", or
  one version of a file) is no longer cut off when the app is left. It goes
  on **under the cover**: leaving the app, the screen going off and the
  inactivity lock put the cover over the vault instead of locking it, and
  only the PIN takes it away again. The restore's own progress no longer
  counts as somebody touching the app. When the restore ends under the
  cover, the vault locks at once.
  - **Until then the vault's keys stay in memory**, behind the cover. That
    is less than a lock gives.
  - A hard shake stops the restore, wipes the keys and ends the process.
    Nothing is erased: what is back stays, and "Restore files from the
    backup" goes on from there.
  - On the cover a wrong PIN counts toward the lockout and the duress PIN
    erases everything, as at any lock screen, also if the vault locks while
    the PIN is still being checked (a hard shake, say): the process then ends
    once that is done, or after ten seconds. A decoy's PIN closes the vault,
    ends the restore and the process, and is asked for **once more** by the
    new one.
  - **A notification while it runs.** Left alone, Android cut the app's
    network about 6 seconds after Home or the screen going off, and froze
    the app about 70 seconds after Home (measured on an emulator, Android
    16): no progress, and no shake could reach the keys any more. So while a
    restore runs, and only then, the app now runs as what Android calls a
    foreground service, with the notification that needs: the name and icon
    the launcher shows, "Running in the background", silent, nothing on the
    lock screen, no progress. The app asks for the lowest importance, but
    Android raises that by one step for such a service, so a small icon (two
    arrows, Android's own for syncing) stands in the status bar as well. A
    tap opens the cover. Measured the same way with it: files kept coming
    for the more than 5 minutes each run lasted, after Home and with the
    screen off, there also in Android's deep sleep; a shake ended the
    process within a second. The app
    does not ask for the notification permission for this. Without it
    (Android 13 and later) there is no notification, but the app is in the
    system's list of active apps, with a Stop button.
  - Where Android refuses that, or ends it (its limit of 6 hours in the
    background within 24, from Android 15 on; battery use set to
    "Restricted"), leaving the app **locks the vault** as at any other time,
    and a vault already under the cover locks at once. "Stop" in the list of
    active apps and swiping the app out of the recent apps end the process,
    and the restore with it. What is back stays.
  - A restore cut off between storing a file and noting that it is already
    in the backup sent that file to the server again at the next backup, as
    a second version in conflict with the first (by their code, in released
    versions too: v3.0.0 to v3.2.1). The two are now one step.
    An app killed at any moment of a restore leaves a vault that opens, with
    every file that was back whole (tested for every write to the vault's
    file).

## Hidden recorder (unreleased): sound on the assistant button

- With the **capture keys** on, the assistant button (if the vault allows
  it) now starts and stops a **sound-only** recording. Before, it stood in
  for volume-up and started a video. It has a vibration of its own: three
  ticks when the sound starts, two buzzes when it stops.
- Volume-down still takes photos while sound records. Volume-up ends the
  sound recording and starts a video as soon as that file is complete, so
  a moment between the two is not recorded; the buzz comes when the video
  has been started. During a video the assistant button does nothing: the
  video already has the sound.
- Without the capture keys the assistant button works as before.

## Unreleased: only the audio of a video

- **Save only the audio**: in the menu (⋯) of a video opened in the vault.
  The sound becomes an item of its own, an M4A next to the video, which
  stays as it was. It has the video's name and date; the sound of a video
  that arrived while the vault was locked says so too. It is backed up
  like any other item.
- The sound is copied as it is, not re-encoded, when it is AAC (what this
  app and most phones record). Other formats (tried: Opus, AMR) are
  converted to AAC, and the app says so when it is done.
- The M4A itself holds no date, place or phone: the date is kept in the
  vault, the rest only with the video. For evidence, keep the video.
- Nothing readable is written to storage: the sound waits in a file sealed
  to a key held only in memory, as previews do. Cancel, or a lock, ends it
  with nothing saved. (If a lock comes just after the sound was stored, it
  is in the vault and the app does not say so.) A video without sound, a
  format the phone can't read and a full phone are said as such. If the
  full size is only in the backup, the app asks to fetch it first; a sealed
  item can't be used.
- Fixed on the way: the phone running out of storage while a backup
  preview was being made could end the app; and sealed files left by a
  preview that was cut off are now removed at the next start of the app,
  not at the next preview.
- Checked on the emulator (Android 16) with short test videos and one of
  two hours (214 MB; its sound in 73 s, with memory use level). With the
  app killed midway, what was left held nothing readable and was gone at
  the next start. Not checked on a real phone, nor with a storage that is
  really full.

## Unreleased: a lock on a slow phone

- Locked with the app on screen, a slow phone could show its home screen
  instead of the cover: Android had not yet stopped the app's screen when
  the process ended, three seconds after the lock, and dropped it. The app
  now comes back by itself then too, also if it was opened by its icon, and
  however long Android takes to drop the screen. (Both failed until the
  tests opened the app by its icon. After a duress PIN the last of the
  erase then waited until the app was opened again; the keys were gone
  before that.) The three seconds are unchanged. Not in any released
  version: none ends its process on a lock.
- In the same case a newly chosen name and icon were not shown until a
  later lock.

## Unreleased: the camera's shutter

- Pressed while the camera was still opening (after changing between photo
  and video or between the two cameras, say), the shutter did nothing,
  though it looked ready. The press now counts as soon as the camera is
  ready: one photo, or one video begun, however often it was pressed.
  Such a photo first waits for the exposure to settle, 0.7 s at most: the
  first picture of a camera that has just opened is dark. The press is
  forgotten if the camera does not open, the screen is closed, the app is
  left or the vault locks. The cover's camera does the same. **Released
  versions lose such a press too, in the vault's camera: v3.0.0 to v3.2.1.**

## Stage 6 (unreleased): sealed mode

- **security** **Sealed mode** (off unless you set it up): the backup is
  sealed to a key held by a reader program on your computer
  (`packages/sync_core/bin/reader.dart`), so this phone can put material
  into the backup but cannot read it back. Once the backup is shown to
  hold an item, the phone keeps nothing readable of it by default: no
  copy, no title, no thumbnail. A phone that is taken, or hacked, then
  gives up only what had not yet reached the server, what is opened while
  someone watches, and what stays readable by design (below). Design and
  every limit: [docs/SEALED_DESIGN.md](docs/SEALED_DESIGN.md).
- How it is set up: `reader init` on the computer makes the key (and a
  reader code to write on paper: without the key file and that code, the
  sealed backup can't be opened, and the recovery code can't open it);
  `reader join` with the recovery code publishes the key in the backup's
  log, signed with the recovery code; the vault offers it at its next
  backup with a fingerprint to compare, and nothing changes until you
  confirm. A vault that already has a backup must then "Start over on a
  new account": what the old account holds is readable with the phone's
  keys, and nothing is released until it is closed. Then `reader join`
  again with the new code. `reader get` restores everything on the
  computer, `reader off` (with the recovery code) asks the phone to stop
  sealing; the phone has no switch of its own.
- What stays readable on the phone: **notes and favourites** (notes live
  inside the vault's index and are not released), anything not yet
  shown to be on the server, and recordings waiting from a locked phone.
  **The decoy is not sealed** unless you set it up the same way.
- Everything backed up while sealed is sealed in the backup, notes and
  favourites too: a new phone restoring from the recovery code gets none
  of it back (it says how many files it left sealed); only the reader can.
- The phone can't bring a sealed item back, ever, and can no longer
  "Start over" once items are sealed, so the recovery code can't be
  replaced from the phone after that. If the server loses a sealed item,
  it is gone.
- Use the server's **append-only mode** with it (advised, not enforced:
  the phone can't see the server's setting): without it, a phone in the
  wrong hands can delete pieces from the server before it is revoked.
- The reader shows in the phone list as "Reader (computer)", not as a
  phone, and is not offered the revoke or erase choices meant for phones.
- The server sees what it saw before, plus one more device (the reader),
  its logins and where it connects from, and its downloads when you read
  the archive. Piece sizes are the same as before.
- Docs: SYNC_DESIGN no longer says notes are inlined in the manifest; the
  code never did that.
## Stage 5 (unreleased): a gallery as the cover

- The cover is now a gallery of the phone's own photos and videos instead
  of a video trimmer: grouped by day, newest first; a photo opens full
  screen (pinch or double-tap to zoom, swipe to the next); a video plays;
  share, delete (with Android's own confirmation on Android 11 and later;
  the gallery asks itself before that), details, and the trimmer as a tool
  on a video (clips now go to Movies/Clips). A camera takes photos and
  videos into DCIM/Camera; it never records where they were taken.
- **Permission change**: the app now asks for access to photos and videos
  (READ_MEDIA_IMAGES and READ_MEDIA_VIDEO on Android 13+, with "only the
  ones I pick" on 14+; storage before that), with Android's own prompt
  the first time the gallery opens. Without it the gallery says so and
  offers the prompt again (or Settings, if refused for good).
- Three looks for the gallery, chosen in its own Settings: Night, Paper,
  Moss. Colours only.
- **security** A second way in, opted into in the vault's Settings,
  *Cover app*: the strip of the ten latest pictures at the top of the
  gallery, each of its ten places tapped once in your own order. The title
  then does nothing. Nothing on the cover reacts to a right or wrong tap.
  There is no fallback: forget the order and the vault can't be opened on
  that phone (a backup can still be restored elsewhere with the recovery
  code). The default stays three taps on the title.
- 42 launcher skins (name and icon), Pictures by default: plain names for a
  gallery, a camera or a clip tool, each with its own drawing, as adaptive
  icons (including the themed, one-colour kind). They are chosen from a
  grid in the vault's Settings, *Cover app*. A new choice shows once you
  leave the app. This helps against a person looking at the phone, not
  against a tool that scans it: the app's own name, in Android's Settings
  and permission prompts, is always "Pictures" whatever the skin; the
  whole list of skins can be read in the app's file; and package, signing
  certificate and internal names are the same on every phone. A
  home-screen shortcut of the old skin goes away.
- The skins come from one list (`lib/cover/skins.dart`); `tool/skins.py`
  writes the manifest, `Skins.kt` and the icons' wrappers from it, and a
  test checks that they agree.
- Fixed: a chosen skin was only put in place when the vault was locked with
  the app on screen. Leaving with the Home button locked the vault but kept
  the old name and icon; it now changes them too.
- The vault's starting size is chosen at setup: 128 MB, 256 MB (as
  before), 512 MB, 1 GB or 2 GB, with a note that a small vault grows
  sooner and each growth shows that more was stored.
- Debug builds keep a launcher entry on MainActivity (the Flutter tool
  needs one), so they show two icons; release builds show only the skin.
- The gallery says "No photos or videos yet" only once it knows there are
  none. At a start it could say so for a moment before the pictures came.
  If the pictures can't be read again, on coming back to the app for
  example, the ones already shown stay.

## Stage 4e (unreleased): storage shells for large vaults

- New: a vault that outgrows its main file (3 GB by default; Settings,
  Storage pieces, can make pieces of 2 GB, 1 GB or 500 MB) continues in
  **storage shells**: up to ten small helper apps bundled in the app and
  installed by it, one tap each in Android's installer (the first time,
  Android also asks to allow the app to install apps). A shell has no
  launcher icon, no activity and asks for no permissions; it holds one file
  that only an app signed with the same key can open. Two shells hold
  parity: the vault opens and reads with any two shells missing, and
  Storage pieces installs missing ones again (one tap each) and rebuilds
  them. Since this stage the app
  grows no file of the vault past 4,000,000,000 bytes. A vault that never
  needs shells stays one file, as before. Design and limits:
  [SHELLS_DESIGN.md](docs/SHELLS_DESIGN.md).
- **security** The duress PIN, "Erase everything" and an erase order
  overwrite every installed shell's file at its size, after the keys.
- Not hidden: Android's Settings lists every installed shell with its
  size, and the app's manifest names them and asks to install apps. If more
  than two are missing the vault does not open, and the lock screen counts
  that as a wrong PIN. The stop code does not wipe shells. A vault spread
  over shells moves to another phone **in parts**, none over 3 GB: the
  sender picks a place for each; the other phone says how many storage
  pieces it needs and writes nothing until they are there, then asks for
  each part (checked against its length and hash). A failure on either
  side leaves nothing half-written (SHELLS_DESIGN.md §10).
- Checked on the emulator with 8 MiB pieces (`tool/shells_test.sh`); not
  on a real phone, with a release build or at the production sizes.

## Stage 5 (unreleased): nothing telling inside the app file

- **security** A text search of the app file (`strings`, or a scanner
  looking for words) no longer finds what the app is. The texts that say
  it ("Decoy vault", "Duress PIN", "recovery code", and so on, 437 of them
  in Dart and Kotlin) are kept XOR-ed with a key made fresh at each
  release build and decoded when shown (`tool/texts.py`, from readable
  `texts.txt` files). Release builds obfuscate Dart names
  (`tool/build_release.sh`; keep the symbol files with each release) and
  run from a neutral path so the build folder's name does not get in.
  Internal names are neutral: method channels (`app.media/...`), the
  shells' asset folder, enum names, and the Kotlin package
  (`com.videotrimmer.local`, the same as the app's id, which does not
  change). `tool/apk_words_test.sh` checks a built APK: 1,851 hits in the
  last release-mode build before this change, none after, with an
  allow-list of library and engine names that every app carries, each
  with its reason. This stops a casual look, not an analyst: the key is in
  the app and the app shows every text.
- The app file no longer carries SQLite, a database library the app does
  not use. An old build had left it in the build folder, and it went into
  every file from v3.0.0 to v3.2.1 (1.7 MB, or 5 MB in the universal one).
  `tool/build_release.sh` now clears that folder and stops if the app file
  holds a library that is not expected (`tool/apk_libs.py`).
- After updating, set the assistant-button trigger again if you used it
  (Android names it by the class that moved), choose your launcher skin
  again (it returns to Pictures), and re-add a home-screen shortcut.

## Stage 4d (unreleased): erasing a phone remotely

- **Phone notification about erase orders** (Settings, Remote erase; off
  by default, marked not recommended): when the locked phone meets an
  erase order for itself, Android shows one short notification under the
  app's name, in the cover's words ("A request could not be completed."
  for an order it ignores, "Cleanup started." for one it carries out).
  Off, orders are mentioned only inside the vault, as before. On, it can
  show on the lock screen that the app has something to say. Android 13
  and later ask to allow notifications when it is turned on.

- **security** When you revoke another phone (after a restore, from the
  Backup screen's phone rows), you can also **erase this app's data on
  it**: an order signed with your recovery code, which that phone carries
  out the next time it reaches the backup server, locked or open, without
  its PIN: the same erase as the duress PIN. It can act for 365 days; the
  last day is shown before you make it. The new phone then shows where it
  stands: ordered, received, confirmed on a given day (a receipt signed
  with that phone's own key, checked here), or a confirmation that does
  not check out. The dialog says plainly what it cannot do: a phone that
  is off, offline, shielded, force-stopped, stopped with the stop code or
  opened as a decoy does not get the order; a copy of the phone made
  before is out of reach; a confirmation means the app did the erase, not
  that no copy exists.
- **Behaviour change**: a phone that can be erased remotely now contacts
  the backup server while locked about once an hour (1, 3, 6, 12 or 24
  hours, in Settings, Remote erase; Android may stretch it), **also with
  "Upload while locked" off**, whenever it has a network: one small
  request, the same size whether or not anything is waiting, which anyone
  who can see the phone's traffic can see. Measured on the emulator: 2,339
  bytes with TLS per check-in, so about 1.7 MB a month at once an hour
  (560 KB at 3 hours, 280 KB at 6, 140 KB at 12, 70 KB at 24), plus
  TCP/IP headers. Battery use was not measured (an emulator can't). Turn on "This phone cannot be
  erased remotely" (off by default) to stop it: the phone then never
  carries out an order, stops asking, and the other phones see that it
  cannot be erased.
- The order, the receipt and the check-in, on the phone: the order is
  checked (Ed25519, in plain Kotlin, against the recovery public key the
  phone was given while it held the code; this account, this phone, not
  past its day) before anything is destroyed; anything else is ignored and
  said inside the vault. What the receipt needs survives the erase in one
  small file sealed under a hardware key of its own; it is sent after the
  keys, the vault file and every folder are gone, retried for the chosen
  window (30 days by default; 1, 3 or 6 hours at the shortest) if there is
  no network, then removed with its key, sent or not, also on a phone that
  never gets a network again.
- Opening a decoy vault or using the stop code stops the listening, until
  the real vault is opened again with its own PIN. The stop code and "Clear
  cache" do not wait for a check-in that is under way, and an upload queue
  that was still waiting to be set up as an erase began is not set up after
  it.
- Other phones of the backup are told, inside their vault only, when an
  erase was ordered for one of them, with the advice to start over if it
  was not you.
- "Start over" says when an erase order has not reached its phone yet:
  that phone can still receive it, but no confirmation will be seen.
- A revoked phone with an order waiting checks in for it before it stops.
  Only its listener's order-only login is handed the order, so
  "received" on the new phone means the listener got it; its upload login
  is told it is revoked, as before.
- An erase can only be ordered together with the revoke: a phone revoked
  earlier without an order has stopped listening for good.
- A phone whose backup was set up earlier shows "cannot be erased
  remotely" on the other phones until its recovery code is typed on it
  once.
- Servers older than this can't pass on an order: the phone says so and
  changes nothing.

## Stage 4d (unreleased): erasing everything on the phone

- **security** The duress PIN now erases everything this app keeps on the
  phone: every vault in the container (the real one and every decoy),
  recordings waiting to be filed, the upload queue and its login, previews,
  caches and the lock screen's stored counters. Nothing opens; the app
  goes back to its cover as it does at a lock, and from then on it is only
  the cover: the hidden entrance does nothing and no setup is offered.
  Before, it destroyed only the vault that set it and opened that vault's
  decoy. A duress PIN set by an earlier version does the new thing at
  once; the vault says so once, and asks for it to be set again (its old
  slot held the vault's key). It no longer needs a decoy, and no longer
  goes when the decoy is removed.
- **Erase everything on this phone**, in Settings, Erase: the same erase,
  after the vault's PIN is typed again.
- The erase empties every folder the app can write to by rule, keeping
  only the container (overwritten) and what Android or WorkManager keep
  (WorkManager's database, emptied). So a file no version names goes too,
  including decrypted exports made before v3.4 into the app's own folders
  and a vault copy being moved in, which the first build of this stage,
  erasing a list of names, left behind.
- How the erase works: the hardware keys go first (after that nothing left
  can be opened, on any phone); then the vault file is overwritten with
  random bytes and kept at its size; then the rest is overwritten and
  deleted. Interrupted at any point, it finishes at the next start. Flash
  storage may keep old blocks, so the overwrite is a second layer; files
  exported or shared, and a copy of the phone made before, are out of
  reach. To use a vault on that phone again, clear the app's data or
  reinstall it.
- **security** Every PIN typed at the lock screen now costs the same work
  whether it is the vault's, a decoy's, the duress PIN or wrong: the
  duress slots are always tried (before, a PIN that opened a vault skipped
  them; the difference was a few AES-GCM attempts, not hardware work).
- New PINs (vault, decoy, duress) are 8 to 10 characters. Longer PINs and
  passphrases set earlier keep working, are never asked to change, and are
  kept when a vault moves to another phone.
- Removed with the old duress behaviour: opening a decoy in the destroyed
  vault's place and the destroyed vault's clean-up afterwards (shredding
  recordings left for it), the rule that a session opened by the duress
  PIN released nothing (no such session exists now), the duress PIN's need
  for a decoy, and its removal with the decoy.

## Stage 4d (unreleased): what happens to the other phone after a restore

- After a restore, the new phone lists the account's other phones (the
  day each was added and last sent something) and asks, with nothing
  chosen beforehand: keep it, revoke it now, or revoke it after it has
  sent what it holds. The last: from that moment it can no longer read or
  change the backup; what its locked queue holds may still arrive for up
  to 14 days (until its upload login expires), or until it reports its
  queue empty; then the server revokes it. "Decide later" leaves them
  fully active. The same choices are on the Backup screen's phone rows. A
  server older than this offers only keep and revoke now, and says why.
- **security** A revoked phone stops for good. Before, the server answered
  it as it answers an expired login, and its locked upload job tried again
  every 15 minutes for up to 14 days. Now it is told it is revoked; the
  job shreds its queue and login and cancels itself, and the vault says so
  once at its next unlock.
- Opening the vault of a phone being revoked no longer throws away what
  its locked queue still holds (that queue may still send it).
- Server: revoking again no longer moves the revoked date to today; a
  login of any scope other than full or upload-only can no longer upload.

## v3.4.0 (unreleased): a locked vault is locked in memory too

Every item marked **security** was a flaw in all earlier versions.

- **security** Locking now ends the app's main process. Before, a lock
  wiped the vault, index and file keys that the app held as bytes, but the
  process lived on for hours and kept what it could not wipe: the backup
  keys and the recorder's private keys (kept as text in the vault's
  settings), note text, the PIN as typed, and memory freed but not yet
  reused. Someone who seized the phone switched on, after the vault was
  locked, might have read them from memory. Now every lock (the lock
  button, a shake, the panic button, switching away, the inactivity
  timeout, the screen going off) ends the process once the vault has
  closed. On screen, the app's launch screen shows for a moment and the app
  starts again at the cover; in the background, the app starts afresh when
  it is next opened. Locking with no vault open leaves the process alone.
- **security** The hidden recorder now runs in a process of its own, so it
  keeps recording after the main process ends. That process is only ever
  given a vault's public key.
- **security** A lock, a shake above all, no longer waits for a long copy.
  Before, moving the vault out kept it open until the whole vault file had
  been copied, and exporting a large file went on after the lock, its
  half-written decrypted copy deleted only after the lock had finished.
  Now moving out stops at once and its partial copy is deleted, and an
  export stops within about a megabyte and deletes its partial copy before
  the lock completes. (Imports already stopped this way.) Setting up a
  decoy is still not interrupted: a lock waits for it.
- **security** A vault's recording private keys now go from the app's code
  to Android only to open a waiting recording that is theirs. Before, every
  private key of the open vault was sent for every waiting recording,
  other vaults' included. Whose a recording is now comes from the public
  keys alone. (Recordings made by v2.1.0 still need the old way.)
- **security** The PIN, as bytes, is overwritten once its key has been
  derived. Before, two copies stayed in memory until reused. The PIN as
  typed is text, which the app can't overwrite; ending the process on lock
  is what removes it.
- Test runs inside `flutter test` keep the process with
  `--dart-define=END_PROCESS_ON_LOCK=false` (the tool scripts pass it);
  `tool/lock_process_test.sh` checks, on a device, that a normal build ends
  it on every kind of lock while the recorder carries on.

### PIN strength, the keypad, "This phone" and exports (Stage 3b)

- **security** Every PIN guess now costs about a second of work in the
  phone's secure hardware. Before, the slow step (Argon2id) could be run on
  any computer and only one quick hardware operation had to run on the
  phone, so someone with root could try PINs about as fast as the phone's
  keystore answers: all 6-digit PINs in hours to days (an estimate). Now a
  guess also runs a chain of HMAC operations under a second hardware key
  (`db1`), each on the previous one's output, so they can't be run side by
  side or off the phone. How many is measured when the vault is created
  (or first opened by this version), to take about a second on that phone
  (at least 8, at most 20,000), and stored in the vault file. Right and
  wrong PINs cost the same. On the test emulator one operation took about
  4 to 7 ms (its keystore is software), so 146 to 240 of them, 0.75 to 1.2
  s; not yet measured on a real phone.
- **security** On Android 15 and later that key works only while the
  phone is unlocked, so nothing can try PINs on a locked phone. It is not
  done on Android 14 and older: Android's documentation lists bugs there
  that delete such keys when the screen lock is removed, which would lose
  every vault on the phone. StrongBox is used where the phone has it and
  one operation takes under 250 ms; otherwise the phone's TEE.
- **security** Vaults made by earlier versions open as before and are
  upgraded in place the first time their PIN is typed, in an order where a
  crash at any point leaves a vault that opens. Each vault upgrades with
  its own PIN (a decoy when it is opened or its PIN changed). A duress PIN
  set earlier can't be upgraded without being typed, which would destroy
  the vault, so it keeps the old, faster protection until it is set again;
  the vault says so in one line. A PIN slot is now always written twice
  (first to a spare place in its record, then over the old one), so a
  write cut off half-way can no longer leave a vault that no PIN opens.
  That was possible before, for any PIN change. Limits: the old key (`db0`)
  stays on the phone, because the rollback guard and slots not yet
  upgraded need it, so a copy of the vault file taken before the upgrade,
  with root on the same phone, can still be guessed at the old speed; the
  slow step protects a PIN from the moment its slot is rewritten. Until a
  duress PIN set earlier is set again, it can be guessed at the old speed,
  and it opens the vault that set it.
- **security** A failure of the phone's keystore is no longer a wrong PIN.
  Before, it counted towards the lockout like one. Now it is shown as "The
  phone's key store did not answer. Try again." and not counted. If the new
  key fails, a vault set up before v3.4 still opens with its PIN, without
  being upgraded (it upgrades at a later unlock), and nothing is written to
  its header. The app never makes a new hardware key over one that exists
  but can't be read just then (that would have lost every vault sealed
  under it); before, a `db0` that read as nothing was silently replaced.
- **security** PINs are typed on the app's own keypad, everywhere: the
  lock screen, setup, moving a vault in, the PIN check and new-PIN dialogs
  in Settings, and the stop code. Before, they went through the phone's
  keyboard app, which sees everything typed with it. The keypad has digits,
  and letters and symbols for passphrases (printable ASCII); it shows only
  dots, gives no sign on screen when a key is pressed, and gives nothing to
  accessibility services. The PIN is kept as bytes that are wiped once
  used, never as text. Existing PINs give the same keys (the bytes are the
  same as before); a passphrase set earlier with characters outside ASCII
  can't be typed any more.
- **security** New PINs, for the vault, a decoy and the duress PIN, need at
  least 8 digits (6 before). A shorter PIN set earlier keeps working; after
  such an unlock the vault suggests a longer one, in one line that can be
  dismissed. Moving a vault to another phone sets new PINs, so the minimum
  applies there too.
- **security** Exports go where you choose, with Android's "save as", and
  the vault keeps a list of them ("What I exported", in Settings, stored
  inside the vault) where each copy, or all of them, can be deleted. When a
  copy can't be reached any more (moved, renamed or deleted outside the
  app), it says so. Before, exports went into a folder of the app's own that
  the Files app doesn't show, and nothing ever removed them; that list also
  shows what is still there and deletes it. A lock still stops an export
  and deletes the half-written copy before the lock completes, now also
  when the copy is a picked document, and the copy is listed before its
  first byte is written, so none is left unlisted (checked on the emulator
  through Android's own picker, `tool/saf_export_test.sh`). Two traces:
  exports made before v3.4 are listed in every vault, a decoy included,
  because nothing says which vault made them; and Android's own list of
  the app's lasting document permissions (kept so a copy can be deleted
  after the app's process has ended) names each exported document until it
  is deleted from the vault's list.
- "This phone", in Settings: whether a screen lock is set, where the
  vault's hardware key lives (StrongBox, TEE or software), which
  accessibility services are on, which keyboard is in use and whether it
  came with the phone, and the Android version and security patch date,
  each with a sentence on why it matters. Read when it opens; nothing is
  stored or sent.
- **security** The recovery code's bytes are wiped once the backup account
  exists, or when the user backs out (the code shown on screen is text and
  goes with the process at the next lock).
- Uploading while locked: each request of the background job now has a
  deadline (a minute, plus 8 ms per KiB sent), after which it is given up
  and the job retried, and connections are not reused. Before, a
  connection that went quiet mid-upload could hold the job, with nothing
  sent, for as long as the process lived: on the emulator, after a lock
  ended the process mid-upload, the restarted job sent part of the queue
  and then nothing for over six minutes while Android still counted it as
  running. Checked on the emulator since (`tool/lock_upload_test.sh`, about
  24 MB through a relay slowed to 400 KB/s): Android starts the job again
  in a new process about a minute after the lock, it gets through the
  stalls the relay causes, and the queue is empty about nine and a half
  minutes after the lock, with the app not opened; the vault then finds
  everything on the server.
- Uploading while locked: one upload pass at a time. The one-off job
  started after an offline backup and the periodic job could run together,
  and each sent every piece, so each went up twice (seen on the emulator:
  every piece answered "created", then "already there"). A file lock now
  lets one pass run, across processes too; a job that finds one running
  tries again later.

### The backup server can no longer rewrite history (Stage 4a)

The backup server is not trusted: it may drop, reorder or replay what it
stores, or have things put into it. These are flaws of every earlier
version.

- **security** A server could roll back a phone's own backup history. If
  it dropped the newest records, the phone's next upload was refused, the
  phone took the server's shorter history as the truth and carried on on
  top of it: whatever the dropped records said was gone, unnoticed. It
  could also swap an older record for junk, or drop records while the
  phone was settling its locked-upload queue. Now each vault remembers,
  inside the vault, the last position of the backup's history the server
  confirmed, for every phone, with a digest of everything up to it. A
  history that is shorter, or differs anywhere before that point, is
  refused: nothing is sent on top, nothing on the phone changes, and the
  Backup screen says so until you have read it. Restore, version history
  and freeing space refuse it too. A phone that has never seen the
  backup (a new phone being restored) still can't tell.
- **security** The order of changes between phones was whatever the server
  said, so it could bring back a deleted file, undo an edit, or decide
  which of two edits won. Now the order comes from what each sealed change
  says it replaces: a version is replaced by any version that names it as
  its parent and ended by any deletion that names it, whatever order the
  server lists them in. When two phones edit the same version without
  seeing each other's edit, the one with the later time (as the phone that
  made it says, sealed) is current, the same on every phone, and the other
  is kept in Version history as a conflict copy, never pruned. An edit
  made while another phone deleted the same version survives the deletion.
  A restore says how many files had such a conflict.
- **security** Someone with the upload-only login (the locked phone's
  queue keeps one; with root it can be lifted, along with the names of the
  pieces waiting in the queue) could put junk under a piece's name before
  the phone uploaded it. The server then answered "already stored", the
  phone believed the file was backed up, and the file could not be
  restored. Now the phone checks what the server holds under every name
  against what it sealed (the digest; failing that, the piece must open
  with the backup's keys), during every backup and, for what the locked
  queue sent, at the next settling. Junk is replaced and an alarm says how
  many pieces were affected. The server lets a phone's full login replace
  only a piece that an upload-only login stored, and keeps the replaced
  bytes aside instead of deleting them (a restore falls back to them), so
  no login can destroy anything this way. Junk the server won't replace
  leaves that file not backed up, with its own alarm. Pieces stored before
  this version count as final.
- **security** "Start over" kept the same recovery code for the new
  account, so a recovery code that might have been seen could never be
  replaced, and keys never really rotated. Now "Start over" shows a new
  recovery code to write down and confirm, moves the vault to a new
  account with new keys, and closes the old account, so the old code and
  the old keys open nothing new. Before closing the old account it brings
  back into the vault the files only the backup held. Before anything
  changes it asks about two cases where closing the old account would
  delete files for good: files only the old backup holds that revoked
  phones saved (bring them back too, leave them, or cancel; the safe choice
  has the focus), and an old backup whose history fails its checks, so that
  nothing can be brought back from it (go on without it, or cancel). It then
  uploads everything (originals too, even with "Full size only
  on Wi-Fi" on), and checks the new backup is complete: every item current
  at the version this phone sent, with its manifest and every piece on the
  server. If anything is missing the old account is kept, and "Finish
  starting over" sends what was missing. Version history stays with the old
  account and goes with it.
- **security** A "Start over" interrupted after the code was checked but
  before the new account existed went on, the next time, to back up to the
  old account and then close it, emptying the only backup. It now makes the
  new account first.
- **security** When a recovery code opened more than one account on the
  server, the app restored the one the server listed last. Now it restores
  none and says why: one code opens one account since this version.
- **security** Pruning ("Free up server space") went by the dates the
  phones' clocks wrote into the history, so a phone with its clock set
  years back could make a deletion old enough to remove at once. It now
  goes by the server's own dates; a change the server didn't date is kept.
- "Ignore what a revoked phone did" was in the code but nowhere in the
  app. Restoring now offers it, and "Start over" uses it. A file restored
  that way, or as the backup was on an earlier date, is sent again by the
  next backup, so the backup holds what the vault holds.
- A deleted file stayed on the server until the next "Free up server
  space". Version history now has "Remove from the backup now" for a file
  deleted from the vault and the backup: its pieces (except those another
  file shares) are deleted at once, with the recovery code. The screen says
  what it can't do: a server that kept copies may still have the encrypted
  pieces, and the backup's history still shows that something was saved
  and deleted, and when.
- "Start over" never worked on a server that needs an invite code: the new
  account was asked for without one, and the server refused it. The vault
  now keeps the invite code it connected with (inside the vault) and uses
  it; a vault connected before this version is asked for it. Found on the
  emulator.
- The recovery-code prompt (revoking, starting over, freeing space) threw
  an error as it closed: its text field was released while the closing
  animation still drew it. Found on the emulator; fixed and tested.
- Nothing sealed changes: backups made by earlier versions restore (tested
  with one made by the previous code). A phone still on an earlier version
  writes the same records as this one, but reads the backup the old way and
  keeps the old weaknesses. The server gains a column and a table, created
  in place when it starts, and answers older apps as before.
- Update the server and the app together. With a server older than this
  version (no digests, no dates on the history), the app checks the safe
  way, which costs: each time a file is backed up, its pieces the server
  already holds are downloaded to check them, and so is everything the
  locked queue sent, when it is settled; and "Free up server space" removes
  no replaced or deleted version, only pieces no version mentions.

### The traffic and the server say less; a wrong key is refused (Stage 4b)

- **security** The server's own key can be pinned. The address the user
  pastes may end in `#pin=` and the SHA-256 of the server's public key (a
  second pin lets the operator change keys); `server/tools/print_pin.py`,
  or an openssl line in the server README, prints it. The app and the
  locked phone's background sender then accept only a server holding that
  key, through Tor too, checked in the TLS handshake before any request,
  login or token goes out. Before, anyone able to get a valid certificate
  for the server's name could sit in the middle and take a login token.
  A wrong key is its own error and an alarm, never "no network": it is not
  retried and nothing goes into the locked queue. The locked phone's
  sender sends nothing to such a server either, notes it for the vault
  to show at the next unlock, and keeps trying later, on this network or
  the next (a Wi-Fi login page answers with its own certificate; stopping
  there would end uploading from a phone that may never be unlocked). A pin on a plain
  `http://` address is refused (there is no certificate to check). Without
  a pin, the Backup screen says "Not pinned". Tested against real TLS
  servers with test-only certificates (a certificate from the same CA for
  the same name, with another key, is refused; without a pin it was
  accepted), in Dart, in Kotlin, and on the emulator.
- **security** A certificate the phone refuses (expired, self-made, for
  another name) was reported as "could not reach the server" and retried
  for hours, by the app and by the locked queue. It is now reported as a
  refused certificate, and not retried.
- **security** Pieces are no longer compressed: a compressed piece's size
  told text from media, and more. They are padded to one of 21 sizes up to
  1 MiB (4 KiB at least; Padme before, about 3% steps). Measured cost:
  11.4% more bytes for media (Padme: 1.3%); small files and manifests take
  at least 4 KiB each. Fewer separate requests: one question per round
  tells what is missing and what is stored (two before).
- **security** The server keeps dates to the day, not the second (pieces,
  log records, devices, revocations, the expiry of long-lived upload
  logins), so a seized database is no longer a log of when each phone was
  used. Dates that pruning goes by are rounded up, so nothing is ever
  deleted early; versions replaced today can be freed from tomorrow. An
  existing database is converted once when the server starts; nothing is
  deleted. Piece files on disk get day-only modification times.
- **security** A recovery lookup can't be replayed: it is signed over a
  single-use challenge from the server. Older apps still sign over the
  time; the server now takes each such lookup once.
- **security** An upload-only login (the locked phone's) is no longer told
  the size or digest of pieces already stored.
- **security** Tor: traffic goes to Orbot's proxy only when the Orbot app
  is the one seen when Tor was turned on (its signing certificate); another
  app installed under Orbot's name is refused, and nothing is sent. The
  port: Orbot 17.9.6 and later (September 2026) no longer tell other apps
  anything (their status answer was removed), so with them the port is
  Orbot's fixed 8118, as before, used only if something listens there.
  Only an older Orbot with "Allow background starts" on still names its
  port, and then that port is used. What remains: another app on the phone
  could listen on 8118 in Orbot's place (Android doesn't tell an app who
  owns a port); with a pinned address it sees the server's name and can
  block, nothing more. Orbot is not on the test emulator: this is
  unit-tested with stand-ins, not run against Orbot.
- Backups made before keep working: their pieces (compressed, Padme)
  still open, count as genuine and are not sent or fetched again (tested
  with a backup made by the code of b0d3bff). No format change.
- Update the server and the app together. An older app with this server:
  backs up and restores as before, but is not told the stored digest when
  its locked queue re-sends a piece (it doesn't use it). This app with an
  older server: lookups fall back to the old way.

### Keep less on the phone (Stage 4c)

- New, off by default: "Keep on this phone" (Backup screen) lets the full
  size of photos, videos and recordings go from the phone once the backup
  is shown to hold it, keeping a smaller copy (made the way the small copy
  that backup sends first is made). Everything (the default: nothing goes), Recent
  (items added in the last 30 days stay full size; optionally a cap on how
  much the full-size originals may take), or Previews only. Notes,
  documents, favourites and files under 1 MB always stay. Before it is
  turned on, the screen says what it means: the backup server then holds
  the only full copy and can lose it or refuse to hand it back; the
  smaller copies stay, so this saves space and does not make the phone
  safer if it is taken.
- An original goes only right after a backup that went through with this
  phone's own login, and only once the server is shown, at that moment, to
  hold exactly this item: the history passes its checks, its one current
  version is the one this phone sent, the server reports for every piece
  what this phone sealed, and pieces drawn at random are downloaded and
  checked. The vault checks the content once more before giving it up. It
  never goes on the word of the locked upload queue, while an alarm about
  the server stands (or since one was raised, until the setting is chosen
  again), while "Start over" is pending, after a duress PIN, or when the
  vault file was found rolled back.
- A released item shows its smaller copy, marked "Full size is in the
  backup", with Fetch. Opening full size and exporting fetch it first
  (with progress; it can be cancelled; a lock stops it with nothing
  changed). Offline: "Only the preview is on this phone." Renaming, a
  favourite or tags reach the backup without the content; a favourite is
  fetched back. Disconnecting and "Start over" wait until everything is
  fetched back. Shredding a released item says the backup holds its only
  full copy.
- If another phone changes or deletes a released item in the backup, the
  vault says so and fetches the full size back while the backup still has
  it, and keeps it.
- **The vault file never gets smaller** in this version: the space a
  released original took is reused for new items. A file that shrank when
  items left would also show what a decoy can't do (a decoy can't give
  back space above it, so it would not shrink where a lone vault would),
  which would tell them apart. Whether and how to give space back is open.
- Checked on the emulator (`tool/release_test.sh`, a local server through
  adb reverse): a photo and a video released with the real preview maker,
  their kept copies opened in the viewer (the photo at 1600 px, the video
  playing), the offline message, both fetched back byte for byte, and the
  vault file the same size throughout. Not yet on a real phone.

Fixes found while building it:

- **security** A file whose content can't be read on this phone (an entry
  in the vault's index with no key, from a damaged index or from a future
  version) was read as empty. Backup would have sent it as an empty file,
  the newest version of that file on the server, and "Start over" would
  have carried that empty file to the new account, found the backup
  complete and closed the old account, which held the real content. Now
  reading such an entry fails: backup leaves it out and says how many it
  left out, the server keeps what it had, "Start over" stops and keeps the
  old account, and export refuses it before listing or writing anything.
  Such entries don't arise in this version.
- A video playing, an export or a preview being made while the vault's
  files moved inside the vault file (setting up a decoy moves them) read
  the old place, already overwritten, and failed partway. Each read now
  looks up where the file is at that moment. A file edited or deleted
  meanwhile still stops the read.
- **security** The Backup screen kept one alarm: a newer one of another
  kind replaced the one there before the user saw it (a server rolling
  back history, then a Wi-Fi login page refused by the locked phone's
  sender, left only the second). Every alarm not yet read is now kept and
  shown, each with its own "I have read this"; one raised again counts up.
  An alarm stored by an earlier version is still read. Nothing clears an
  alarm except reading it (a code comment had said a rollback alarm went
  once a backup got through; no code did that).

## v3.3.0 (unreleased): what runs while locked, and what it gives away

Every item marked **security** was a flaw in all earlier versions.

- **security** The upload queue and the hidden recorder now belong to the
  vault that was open last. Before, the first vault to set up uploading
  while locked kept the queue: it survived a duress PIN, pointing at the
  vault that had just been destroyed, and with the decoy open it showed an
  upload login that wasn't the decoy's. The recorder stayed armed for a
  vault other than the open one. Now, opening any vault wipes a queue that
  isn't its own (with its login and stop code) and switches off a recorder
  armed for another vault, at once and without a connection. Each comes
  back by itself when its own vault is next opened. Nothing is lost: what a
  wiped queue held is sent directly at the next backup.
- **security** A duress PIN now shreds recordings left waiting for the
  vault it destroyed. They could never be opened again, and they showed
  that a vault had been there.
- **security** The file that detects a rolled-back vault kept each vault's
  commit number readable to anyone able to use the phone's keystore, so the
  number of vaults could be counted. The numbers are now hidden under each
  vault's own key. Old files are read and rewritten.
- **security** One record in the backup's log that could not be read made
  the whole backup unrestorable from the app, and stopped the phone from
  adding to it. Anyone holding the phone's upload-only login could add
  such a record. It is now left out and reported, and everything else
  restores. Records that were dropped or swapped are still caught.
- **security** Turning on Tor did not reach the queue that uploads while
  locked, which went on sending directly until it was next set up, and
  Disconnect left the queue and its login on the phone. Both now take
  effect at once, the login is turned off on the server, and the queue
  always uses Tor for an onion address.
- **security** Recordings and videos that arrive while the vault is locked
  are named "(while locked)". The place they wait in accepts anything
  sealed to the vault's public key, so someone with root could plant a
  file there; the name says the vault did not see it being made.
- New: **capture keys** for the hidden recorder. With the switch on and
  the screen off, volume-up starts a video with sound at once and
  volume-up again stops it; volume-down takes a photo, every press
  another, also while a video is recording. A button held down counts as
  one press. Nothing depends on how quickly presses follow each other, and
  there is no audio-only mode on these keys. The back camera is used with
  no preview on the screen and no place recorded. Photos and videos are
  sealed to the vault's public key as they are taken, wait until the vault
  is next opened, and move in named "(while locked)".
- Uploading while locked no longer stays off after the stop code or "Clear
  cache": it is set up again at the vault's next backup with a connection.
- Honest messages: a stop code saved before the queue exists says it isn't
  in force yet, and a backup that couldn't queue everything says so instead
  of "Backup finished: 0 sent".
- The recorder's device test had been failing since the app was renamed
  (it called the assistant activity by its old name). Fixed in the test.

## v3.2.2 (unreleased): first batch of fixes from the December review

Every item here was a flaw in all earlier versions. If you run one, upgrade.

- **security** Another app on the phone could start the app with engine
  switches that made it write what it draws to disk. The app now takes no
  switches from outside.
- **security** Changing the PIN, setting up or removing a decoy or a duress
  PIN, and moving the vault out now ask for the vault's PIN again. Before,
  an open vault was enough, so an app able to drive the screen (one granted
  the Accessibility permission) could have copied the whole vault out.
- **security** Where the app shows the recovery code or the transfer code,
  accessibility services can no longer read it, and a screen reader says
  nothing for it. (Where a code is typed in, they still can.)
- **security** Holding to confirm (shred a file, remove a decoy, close a
  backup account) could be triggered by a tap when the phone's animations
  were switched off. It now always takes its full time.
- **security** Messages left by vault screens ("Encrypted report.pdf…")
  stayed on the cover app for several seconds after a lock. A lock now
  clears them.
- **security** Text copied from the text and Word viewers went to the
  ordinary clipboard, which a lock never clears, and the menu offered
  Share. Both viewers now use the vault's clipboard and offer neither.
- **security** The vault now has its own clipboard. Before, Copy inside the
  vault put the text on the phone's clipboard for up to a minute, where the
  keyboard and the app in front could read it. Copy, Cut and Paste now stay
  in the app's memory, dropped on lock. Text from outside can still be
  pasted in ("Paste from phone"; the phone's clipboard is left as it was),
  and text leaves only through a separate "Copy to phone", marked sensitive
  and removed after a minute or on lock.
- **security** The readable copy the file picker makes of an imported file
  could be left in the app's cache if the vault locked while the picker was
  open, or if the app was killed mid-import. It is now removed in both
  cases, and swept at start-up.
- **security** An onion backup address was contacted directly, and for an
  `http://` address unencrypted, when the Tor switch was off. Onion
  addresses now always go through Tor.
- **security** Setup, restore and move-in screens block screenshots and the
  recents preview, like the lock screen. Autofill is off throughout, and on
  Android 12 and later other apps' floating windows are hidden over vault
  screens.
- The app and its background uploader send one fixed client name. Before,
  one named the Dart runtime and the other the phone's model and build.
- The recovery-words note turns off keyboard suggestions and autocorrect.
- Backup screen: the result of a restore or of freeing up space is shown
  where you can see it (it appeared at the top of the list while its
  button is further down).
- Server: the open `/docs`, `/redoc` and `/openapi.json` pages are gone;
  expired logins and challenges are deleted; a piece id ending in a newline
  and a malformed `Piece-Digest` are refused cleanly.
- Docs corrected where they claimed more than the code does: how long a
  6-digit PIN holds, what the app's storage and memory reveal, Tor and
  upload-while-locked, and how many keystore keys exist.
- Tests now run automatically on every change.
- The unused iOS project is removed. Undertow is Android only; an iOS
  version would need its own design.
- The app now declares the `HIDE_OVERLAY_WINDOWS` permission (granted at
  install, no prompt), which Android needs before it will hide other apps'
  floating windows.

Not fixed in this release, and marked "Not yet" in the threat model: the
upload-while-locked queue and deniability, keys left in memory after a
lock, PIN guessing cost, and what a hostile backup server can do.

## v3.2.1 (2026-11-17)

- The in-vault camera keeps metadata, as evidence of where a picture came
  from. Photos keep the camera's EXIF (time, phone, settings) plus where
  they were taken; videos record when they started, where, and the phone's
  make and model in the MP4, as a phone's own camera would. Location is
  asked for when the camera opens; without it, photos and videos just don't
  record a place. Exported copies carry all of this, so remove it before
  sharing a file if the place could expose someone.
- The last labels from before the redesign are in sentence case ("Set up a
  decoy vault", "Set up a duress PIN", "Rename", "Export", "Untitled
  note"), and every icon button has a name for screen readers and on long
  press (the camera's buttons, PDF search and its arrows, clearing the
  search, leaving full screen; "Lock", "Panic lock", "Show as a grid").
- Website: the PIN field of the phone on the page no longer sits low.

## v3.2.0 (2026-11-16): a calmer, native design

- A new look for the whole vault. Warm greys with one amber colour for the
  action and anything live; red only where something gets destroyed.
  Android's own typeface for text and a monospaced one for sizes, dates and
  codes. Settings are grouped rows with plain, sentence-case labels instead
  of a card and a coloured tile per row. The rules are in
  [docs/DESIGN.md](docs/DESIGN.md).
- The vault shows its size as a meter split by kind of file, and filters
  are text tabs with counts.
- **security** Shredding a file and removing the decoy vault now take a held
  press (about a second): letting go early cancels, so a slip under pressure
  can't destroy anything. Screen readers confirm with a long press.
- The lock screen says where it stands in its title ("Enter your PIN.",
  "Not recognised.") and the field shakes on a wrong PIN.
- Recorder: one large button with a red dot, a large clock and a slowly
  blinking REC light. Hidden recorder: the volume button and the number of
  presses are picked like a hardware switch.
- The website's phone shows the new design and can be tried: filters,
  search, hold to shred, the Add sheet, Settings, panic, and the trimmer's
  "Clear cache".
- Nothing changed in the vault format, encryption, backup or server: a
  vault from v3.1 opens as it is.

## v3.1.1 (2026-11-16)

- Fixed: with "Keep uploading while locked" on, a change made in the last
  half-minute before the vault locked (by default it locks after 30 s idle)
  only reached the queue at the next unlock. A change now goes to the server
  or the queue 3 seconds after it's made.
- Fixed: after the emergency stop, the vault kept saying locked upload was on
  until it next got online, while queueing nothing. It now notices the stop
  as soon as it's unlocked, offline too, and turns the old login off on the
  server once it's online.
- Each vault that backs up has its own account and recovery code, by design
  (the server is yours; a decoy's code can never reach the real vault's
  backup). The docs no longer list a shared account as missing.
- A three-minute demo video of every feature, attached to the release and
  linked from the README and the website.

## v3.1.0 (2026-11-16): uploading while locked

- **Keeps uploading while locked** (on by default, with an off switch in
  Settings → Backup). When backup can't reach the server, what's left is
  sealed into a queue that the phone sends whenever a network appears, even
  with the vault locked, in order, through Tor if the vault uses it. The
  next online backup settles it: anything that didn't arrive goes again.
- **security** The phone keeps only an upload-only login for this: the
  server lets it add pieces and log records, never read, list or delete
  anything. It's renewed at each backup and revoked when no longer used.
- **security** Emergency stop, without unlocking anything: "Clear cache" in
  Video Trimmer's menu, or a stop code typed on the lock screen (it looks
  like a wrong PIN). Either wipes the queue, its state and login. Nothing in
  the vault or on the server is touched, and locked upload stays off until
  it's turned on again inside the vault.
- The queue uses at most 1 GiB, or a tenth of the free space, and always
  leaves 2 GiB free. Only one vault on a phone uses it at a time.
- Server: upload-only tokens (`POST`/`DELETE /v1/auth/upload-token`), with
  read and delete endpoints refusing them; older databases are upgraded.
- **security** The file a vault is moved out to is suggested as
  `trim-projects.bak` instead of a name with "vault" in it.

## v3.0.0 (2026-11-16): Undertow

The app is renamed Undertow and shows up as a working **Video Trimmer**,
under a new package name (`com.videotrimmer.local`) and signed with a
permanent release key (certificate SHA-256
`120bc48910582d88bca8bd3068b726974672d2b678ee24d4fa252b64a0c51de1`).
It can't update the old app in place: see
[Moving from the old app](docs/RELEASING.md#moving-from-the-old-app-secretvault--files-up-to-v210).

### Capture
- Hidden recorder trigger is configurable: volume-down or volume-up, 2–6
  presses; pressing the other button resets the count.
- Opt-in assistant-button trigger (the "4th button" on some phones). It
  accepts only the system as its caller, so other apps can't start it.
- Camera inside the vault: photos (location and device metadata stripped,
  only orientation kept) and video (H.264 + AAC, encrypted while it's
  recorded, turned into an MP4 as a stream into the vault). Front and back
  cameras, torch. Nothing touches the gallery. A video cut off by a lock
  moves into the vault at the next unlock.
- **security** Recording keys rotate daily (old ones kept for 7 days so
  pending recordings still open). Staged recordings no longer have any
  visible structure: headers and segment lengths are masked, so they look
  like random data.

### Vault
- **security** Container index format 2: a vault's own data no longer says
  whether it's the real vault or a decoy. Every vault keeps to its own
  space by the same rules, a vault hosting a decoy fills from the top, and
  each vault protects every vault below it before writing into its space.
- Any vault can host a decoy, a decoy too: chains of up to four vaults.
  Hosting a decoy first moves the host's files to the top of its space,
  crash-safely. Removing a decoy removes everything below it.
- Format 1 vaults are upgraded on their first unlock (tested byte for byte
  against a vault made by the old code).
- **security** Duress PIN (opt-in, behind a warning): entered on the lock
  screen, it overwrites the record and index of the vault that set it and
  opens its decoy, which takes over its space.
- **security** A damaged decoy no longer stops the real vault opening; the
  real vault then writes only where the decoy can't be.
- **security** Passphrases are Unicode-normalised (NFC), so every keyboard
  gives the same key; ones set before are still accepted and re-stored.
- **security** Rollback detection: an older copy of the vault file put back
  in place is noticed at the next unlock.
- **security** Images are decoded in the isolated process, like PDFs.
- **security** Text copied out of the vault is marked sensitive (kept out
  of clipboard previews) and cleared after a minute or when the vault locks.
- Move a vault to another phone or app: a copy of the vault file plus a
  one-time transfer code; the other side sets its own PINs.
- The vault's role ("real" or "decoy") is no longer known anywhere in the
  app, so no screen can behave differently because of it.

### Backup
- Automatic backup while a vault is open: on every change, at unlock, and
  as soon as a network appears, with retries and backoff.
- Restore in the app from the recovery code: set up a new phone, bring back
  deleted files, or restore the backup as it was on a given day, skipping a
  revoked phone's changes.
- Phones with access: list them, revoke a lost one, or start over on a new
  account (everything uploaded again; the old account closed).
- Version history: every version of every file, current, replaced or
  deleted; any version still on the server comes back as a copy.
- Free up server space: removes old versions after a retention period you
  choose; needs the recovery code; verifies everything before deleting.
- Small previews first: new photos (1600 px JPEG), videos (480p) and
  recordings (32 kbit/s) go up as small copies before the originals, made
  without writing plaintext anywhere. Originals can wait for Wi-Fi.
- Backup over Tor, through the Orbot app.
- **security** Log records are padded (so their size doesn't show what they
  hold); every phone's chain is checked against the positions seen before
  (so a server can't quietly roll back or drop records).
- Very large files (over ~2 GB) are backed up, with their piece list split
  across several manifests.
- Server: HTTPS through Caddy (with no access logs), S3 storage
  (SeaweedFS), account lookup by recovery code, account deletion, a public
  deployment guide.

### Viewers
- Spreadsheets (`.xlsx`, `.ods`), slides (`.pptx`, `.odp`), old Word
  (`.doc`) and `.odt`, read by memory-safe Dart code.
- Password-protected PDFs; search inside PDFs (Android 15+).
- Full-screen landscape video.

### Cover app
- A real video trimmer: pick a video, choose start and end, keep or drop
  the sound, save (lossless cut). Clips land in Movies/Video Trimmer.
- The old file manager and its storage permissions are gone: the app asks
  for nothing it doesn't use.

### Docs and tooling
- New: audit brief, release guide, deployment guide, this changelog;
  measured backup numbers in the sync design.
- Test helpers no longer change a storage app-op that made Android kill the
  app as tests started.

## v2.1.0 (2026-11-16): record into the vault

- Record audio inside the vault, encrypted as it's captured.
- Hidden recorder: with the screen off, volume-down ×3 starts and stops
  recording, without unlocking.
- Records while the vault is locked, to a key only the vault holds; the
  recording moves in at the next unlock. The decoy never sees it.
- Crash-safe: saved every second, long recordings split into parts.
- **security** Fixes from an adversarial review: a lock during a save could
  lose both versions; decoy space and crash-safety gaps; decoy Settings and
  PIN-change tells; lockouts skippable by changing the clock; vault content
  visible after a lock; crashes from long recordings and hostile PDFs;
  backup edits, quota and request-size issues; the recovery code is
  confirmed before the account exists and never stored.

## v2.0.0 (2026-11-15): PIN-only vault with a decoy

- One container file of ciphertext and random filler; Argon2id + a
  hardware-bound key; AES-256-GCM in 64 KB chunks with tamper detection.
- PIN-only unlock with a real decoy vault (gesture and fingerprint unlock
  removed).
- In-vault viewers: video and audio streamed from memory, PDFs in an
  isolated process, Word documents and text (editable).
- No keyboard learning, no screenshots inside the vault.
- Self-hosted, end-to-end encrypted backup (manual).
- Cover app: a file manager showing the phone's real storage.

## v1.1.0 (2026-08-30)

Secure notes with motion-gesture unlock; a stabilised gesture engine.

## v1.0.0 (2026-04-14)

First release: notes protected by fingerprint plus a motion gesture.
