# Threat Model

Status legend: **Built** = in the code today · **Server** = built and tested
on the server or in the sync engine, with no app screen for it yet ·
**Planned** = designed in [SYNC_DESIGN.md](SYNC_DESIGN.md), not built yet.

Backup, automatic upload, upload while locked, and in-app restore are all
built (Settings → Backup). Where a row below says **Not yet**, the code does
not deliver that property today, whatever earlier versions of this page said.

## 1. Who this is for

People who carry sensitive material on a phone in places where the phone may
be inspected or seized: journalists and fixers in conflict zones, human-rights
documenters, people crossing hostile checkpoints or borders. Their main risks
are being made to unlock the phone, the phone being taken, and losing the
material before it reaches someone safe.

The design priorities, in order:

1. Nothing harmful is visible to a casual inspection of the phone.
2. Being forced to unlock reveals only harmless content.
3. Material that has left the phone can't be read or erased by whoever takes it.
4. Material gets off the phone even over slow, intermittent connections.

## 2. What we protect

| Asset | Example |
|---|---|
| File contents | Photos, video, audio, documents, notes |
| File metadata | Names, types, sizes, dates, how many files there are |
| Existence of the real vault | That there is more than the decoy |
| Evidence that material was captured or sent | Timing and volume of uploads (partly: see A5, A6) |
| Sync identity | Which server and account the material goes to (partly: see A3, A6) |

## 3. Adversaries

### A1. Casual inspector
A soldier or official scrolls through the unlocked phone at a checkpoint,
possibly for a few minutes. No tools, no prior knowledge of this app.

| Defence | Status |
|---|---|
| App opens as a working cover app with no vault UI, buttons or wording: since Stage 5 a gallery of the phone's own photos and videos, with a camera and a trimmer (before, a video trimmer), under a neutral package name. It asks for access to photos and videos the first time it opens, as a gallery does, so that permission, and camera and microphone, have an everyday reason | Built (Stage 5). Not yet checked on a real phone by anyone but us |
| Vault entry is a covert triple-tap on the cover app's title; or, opted into inside the vault, ten taps on the strip of the ten latest pictures in the user's own order (places, not pictures; the title then does nothing). Neither shows anything for a right or wrong tap: no ripple, sound, vibration or change on screen (tested) | Built (strip: Stage 5). The order is kept in the app's sealed settings; with root and the app's keystore key it can be read. Ten places in an order give about 3.6 million orders, a second layer before the PIN, not a replacement |
| No telling words as plain text in the app file: texts such as "Decoy vault", "Duress PIN", "recovery code" are kept XOR-ed with a key made at each release build and decoded when shown; Dart names are obfuscated; internal names (Kotlin package, method channels, asset folders, enum names) are neutral; the build path does not get in. `tool/apk_words_test.sh` unpacks the APK and fails on any of about forty words, as UTF-8 or UTF-16, in any file or file name; what it allows (names inside the Flutter engine, Android, Java and library code that are the same in every app using them) is listed in `tool/apk_words.py` with the reason for each | Built (Stage 5). Stops `strings`, a text search and a scanner looking for words. Not an analyst: the key is in the app, the app shows every text, and the code's structure (an encrypted container, Argon2 in the crypto library, a Tor client lookup in the manifest's package queries) is still there to be read |
| Launcher name and icon can be one of 42 skins, chosen inside the vault: plain names that fit a gallery with a camera and a trimmer, so there is no single icon to look for | Built (Stage 5). Helps against a person looking at the phone, not a tool that scans it: the package, the signing certificate (the same on every phone) and the internal names are unchanged, the whole list of skins can be read in the app's file (forty-two launcher entries in one app are themselves unusual), Android's Settings and permission prompts show the fixed name "Pictures", and a debug build shows a second icon |
| The motion sensor is read only while a vault is open; the cover app never reacts to movement | Built |
| A vault larger than its main piece (3 GB by default) is spread over storage shells: separate helper apps with no launcher icon and no permissions, named as add-on packs of the cover | Built (Stage 4e), used only when a vault outgrows its main piece. **Not hidden:** Android's Settings › Apps lists every installed shell with its size, and the main app's manifest names the shells and asks to install apps ([SHELLS_DESIGN.md](SHELLS_DESIGN.md) §8) |
| Someone who takes the phone with the vault open can look at its settings, but not change those about getting in, locking, or what happens to the data: each needs the PIN of the vault that is open, whether it makes things stricter or looser. That is: both lock settings; the way in from the cover; connecting, disconnecting, starting over, how and when the backup runs, what is kept, the stop code, sealed mode, remote erase, revoking a phone; adding or sizing storage pieces; whether an export asks for the PIN; whether a recording may replace the oldest (in the camera's settings); and putting away a backup alarm, or the warning that an older copy of the vault was put back (anyone may read them). It is asked once for each visit to Settings (for that warning, which comes at the unlock, and for the camera's setting, each time), and again after the vault locks, the app is left or the phone's screen goes off, or two minutes pass without a touch. Changing the PIN, the decoy, the duress PIN, erasing and moving out ask every time. A wrong PIN changes nothing and counts (next row). The same in every vault | Built (unreleased). A test reads the code for a setting that doesn't ask, and for one nobody has decided about |
| PINs can't be guessed at inside an open vault: one that is refused there (not this vault's, or a new one that is taken) counts together with the wrong ones at the lock screen. The fifth locks the vault, as any lock does, and starts the lockout | Built (unreleased). In v2.1.0 to v3.2.1 the fifth started the lockout but left the vault open, where guessing could go on |
| Vault screens set `FLAG_SECURE` (no screenshots, blank in the recents list) | Built |
| Vault locks when the app is backgrounded, on inactivity, and on a hard shake. **Not on inactivity while the vault's camera films and the app is in front:** the screen then stays on and the vault open, though nobody touches the phone (see "A phone put down while it films" in [section 6](#6-known-gaps-and-open-decisions)). After Stop that goes on until the video is finished, for a minute at most. Nor, also only in front, while a video or sound from the vault plays, unless it repeats, or while the recorder's screen is open during a recording of its own. An import, export or backup that is running is not cut off by the idle time, in front or not | Built. **A restore from the backup is another exception:** leaving the app and inactivity then only put the cover over the vault, which needs the PIN as ever, and it locks when the restore ends, or when Android no longer lets the app run on. Until then its keys stay in memory (§3, A3). A hard shake still locks. **Nor is it locked at once** if "Lock when I leave the app" is turned off, or if one of Android's own screens that the app opened (a file picker, a permission question) is up as the app is left: then it locks after 15 seconds to 3 minutes, and later if the phone sleeps, but before it could be seen again (§3, A3) |

**Residual risk:** someone who watches you open the vault, or who knows this
app, isn't fooled by the cover. That's what the decoy (A2) is for.

**An open vault in someone else's hands** is still an open vault. The PIN
in Settings doesn't stop them from:
- reading, adding, deleting and exporting files, backing up, restoring,
  switching the capture keys, or changing the launcher name and icon;
- changing settings while the PIN is remembered, if the phone is taken with
  Settings open just after the user typed it (but not what asks every
  time);
- trying PINs, up to four (fewer if wrong ones were typed in the last 24
  hours: the right PIN doesn't start the count again);
- locking the vault by typing five wrong ones, which also cuts off what is
  running in it (an export, a restore).

The two lock settings and the way in belong to the phone, not to one
vault, so the PIN of any vault on it, a decoy's too, is enough to change
them. Asking for the real vault's PIN there would show which vault is the
decoy.

### A2. Coercer
Forces you to "open the vault" or hand over the PIN, under threat.

| Defence | Status |
|---|---|
| Decoy vault opened by its own PIN, typed into the same field as the real one | Built |
| No fingerprint unlock: a finger can be pressed to the sensor by force, and a fingerprint can't choose between the real vault and the decoy | Built |
| Nothing in the decoy's UI or settings shows that another vault exists | Built |
| Nothing in the app's storage shows that another vault exists | **Partly** (v3.3). The upload-while-locked queue and the hidden recorder belong to the vault that was open last: opening any other vault, by its PIN, wipes the queue with its login and switches the recorder off. (A duress PIN, since Stage 4d, opens nothing and erases everything.) The rollback record no longer shows which of its slots are in use. **Still visible with root after an ordinary decoy unlock:** sealed recordings waiting for another vault (they are kept, because deleting them would destroy what was recorded), and the layout hints in [CONTAINER_FORMAT.md](CONTAINER_FORMAT.md) §11. |
| Container has 4 key records whether 1 or 2 are in use; unused ones are random bytes | Built |
| Decoy can never be made to reveal the real vault's key: only the real vault knows about the decoy, not the other way round | Built |
| A decoy can host a real decoy of its own, up to four vaults in a chain; every vault follows the same rules, so none can tell whether it is someone's decoy | Built |
| Optional duress PIN (Stage 4d): typed at the lock screen it erases everything this app keeps on the phone (every vault, decoys included; every storage shell's file, since Stage 4e; waiting recordings; the upload queue; previews; caches; the lock screen's counters) and nothing opens; the app returns to its cover as at a lock, and stays only the cover. Every guess, real, decoy, duress or wrong, costs the same hardware work until the erase starts. Opt-in behind a warning. Until Stage 4d it destroyed only the vault that set it and opened its decoy | Built |
| "Erase everything on this phone" inside a vault, after its PIN is typed again: the same erase | Built (Stage 4d) |
| The erase empties every folder the app can write to by rule, so a file no version names goes too: among them decrypted exports earlier versions left in the app's own folders, and a vault copy being moved in. What each folder held in each version: [CONTAINER_FORMAT.md](CONTAINER_FORMAT.md) §13 | Built (Stage 4d) |
| Each vault has its own recording key and sees only its own recordings and recorder state; opening the decoy never reveals the real vault's recordings | Built |
| The hidden recorder belongs to the vault that was open last: opening another vault stops a recording in progress (it is kept, sealed) and switches the recorder off; opening its own vault switches it back on | Built (v3.3) |
| A recording or video that arrived while the vault was locked says so in its name ("while locked"). The staging area takes anything sealed to the vault's public key, so someone with root could put a file there: while locked it is the phone, not the vault, that vouches for it. That goes too for a video recorded in the open vault that found no room and moves in after a later unlock | Built (v3.3) |
| Settings look the same in every vault: the same decoy section, the same duress and erase options. Only the fourth vault in a chain (no record left to give) shows a stand-in decoy whose PIN opens nothing: someone who tests it can tell | Built |
| Refused PIN changes say nothing about why and count as failed unlock attempts; failures expire after 24 h instead of being reset by any successful unlock (so the decoy PIN can't be used to reset guesses at the real one) | Built |

**Residual risk:** the coercer may not believe there is only one vault. The
cryptography can't prove that a second vault *doesn't* exist, but it also
can't prove that it does. Whether to rely on that is the user's call. If the
coercer demands the real PIN and gets it, everything in the real vault is
exposed. Nothing on the device can prevent that. Backup (A5) keeps a copy
off the phone, so the material isn't lost with it. "Keep on this phone"
(Stage 4c, off by default) gives up full-size originals once the server is
shown to hold them, but keeps a smaller readable copy of each, so it hides
nothing from someone who opens the vault. Sealed mode (Stage 6, off unless
set up, [SEALED_DESIGN.md](SEALED_DESIGN.md)) keeps nothing readable of
such items, not even their titles; notes and favourites, and whatever has
not yet reached the server, stay readable.

### A3. Forensic examiner with the device
Full file-system extraction (e.g. a commercial phone-forensics tool), possibly
after forcing an unlock of the phone itself, with time and tools.

| Defence | Status |
|---|---|
| All vault data in one file of AES-256-GCM ciphertext and random filler; no headers, magic bytes or plaintext fields | Built |
| File size reveals neither how much is stored nor how many vaults exist (pre-allocated, grows in 256 MiB random-filled steps) | Built |
| The PIN is never stored; it derives keys via Argon2id and then a chain of HMAC operations under a non-exportable hardware key (Android Keystore, StrongBox where the phone has a fast enough one), measured to take about a second on the phone (v3.4) | Built |
| Offline brute force is impossible: every guess must run on this phone's secure hardware, and since v3.4 each guess costs about a second of it, for right and wrong PINs alike | Built. On the test emulator: 146 to 240 rounds of about 4 to 7 ms each (its Keystore is software); not yet measured on a phone with a TEE or StrongBox |
| On Android 15 and later the hardware key works only while the phone is unlocked (`setUnlockedDeviceRequired`), so no guess can be tried on a locked phone (v3.4) | Built; not set on Android 14 and older (see the limits below) |
| PINs are typed on the app's own keypad: the keyboard app never sees them, nothing is offered to accessibility services, and a pressed key shows nothing on screen (v3.4) | Built |
| New PINs (real, decoy, duress) are 8 to 10 characters (the maximum since Stage 4d); a shorter PIN set earlier still works, and the vault suggests a longer one; a longer one set earlier keeps working and is never asked to change | Built |
| Deleted files' ciphertext and old index copies are overwritten with random data; their keys are dropped | Built |
| App data excluded from Android cloud backup and device-to-device transfer | Built |
| Viewing a file never writes a decrypted copy to storage: media is streamed from memory, documents are opened in memory (checked on a phone: no new files after every viewer ran) | Built |
| Recordings made while the vault is locked are encrypted to the vault's public key (ECDH P-256 + AES-256-GCM, a fresh key per recording). The phone can write them but can't read them back; the private key exists only inside the encrypted vault index | Built |
| The keyboard is asked not to learn anything typed in the vault (`IME_FLAG_NO_PERSONALIZED_LEARNING`), so notes don't end up in its suggestions. Gboard and most keyboards honour this; a keyboard app is free to ignore it | Built |

**What the examiner still learns:**
- The app is installed, and it holds a large high-entropy file. We don't hide
  that encrypted data exists, only how much and how many vaults.
- With the decoy PIN *and* a copy of the file system, an examiner can read
  the decoy's own index. Since format 2 it no longer says "decoy", but its
  numbers still hint at one: a ceiling below the end of the file with
  nothing grown above it, and fewer than three spare records (see
  [CONTAINER_FORMAT.md](CONTAINER_FORMAT.md) §11). A casual inspector, or a
  coercer without forensic tools, doesn't get this.
- **After an erase** (duress PIN, Erase everything; Stage 4d): the app is
  installed and holds a file of random bytes the size of the old vault file,
  as a set-up phone does; the phone's keystore no longer holds the app's
  keys, which a tool that can list the keystore sees (a set-up phone has
  them). No PIN opens anything, on any phone: every PIN slot needs those
  keys. An examiner who imaged the phone *before* the erase still has that
  image; with it *and* this phone they can try PINs only if the deleted
  keys can be brought back, which depends on the phone's keystore (Android
  offers apps no way to ask for keys that can't be restored from an old
  copy). Overwriting is not guaranteed to reach the flash blocks that held
  the old file. Files exported or shared from the vault are not reached.
- If uploading while locked is on, the queue of the vault that was open
  last: its size, the server address and an upload-only token (the phone can
  open the sealed state, so root can too). The emergency stop removes it,
  and so does opening any other vault.
- Recordings waiting to move into a vault sit encrypted in the app's private
  storage: until the next unlock, or, if the vault has no room for them,
  until it has, which can be weeks. Somebody who reads that storage (root,
  or a copy of the phone) sees for each file:
  - its size, which is that of the recording. A long video is several files
    of 2 GB and a smaller last one;
  - when it was last written, which is when the recording, or that part of
    it, ended. The times and sizes of the parts of one video together give
    about how long it was, when it was made and at which quality;
  - a random name and random-looking bytes: not what it is, what is in it,
    or which vault it is for. While the hidden recorder is armed, its
    process holds that vault's public key; with it, one can tell which files
    are for that vault, not open them.

  So they show that something was recorded, and about when. With a decoy's
  PIN besides, they show recordings that the decoy can't open: another
  vault's, or its own from before a key was forgotten. The app itself says
  in no vault that another one's recordings wait. Android's Settings count
  them in the app's size, which can then pass the 4 GB the vault's own
  pieces keep to; no single file does. As long as a recording waits, the
  vault keeps the key pair it needs, longer than the week a replaced pair is
  kept otherwise. An erase deletes the files.
- While the hidden recorder is armed, Android lists the app as running, and
  the system privacy log records microphone use. With the capture keys,
  each photo and video also uses the camera: Android shows its camera (and,
  for video, microphone) indicator while it is in use and records each use
  in the privacy log. The assistant button then records sound only, which
  shows the microphone indicator alone. No place is recorded for these hidden captures.
  Their photos and videos wait sealed to the vault's public key, like
  recordings, until the vault is next opened.
- The keystore holds the device-binding keys (`db0`, made by every
  version, and `db1`, made by v3.4 and later), a key the settings storage
  creates at first start, and, once upload-while-locked has been used, its
  key (`rc0`). (Keys from the old fingerprint unlock, `k0`–`k3`, are
  deleted on start.)
- **Exports.** Since v3.4 each export goes where the user picks, and the
  vault lists it (inside the vault) so it can be deleted from there. To be
  able to delete it after the app's process has ended, the app keeps
  Android's lasting permission for that document until it is deleted from
  the vault's list. Android keeps its own list of such permissions, outside
  the app, and it names the exported documents (as the documents
  themselves do) until then; a copy the user deletes or moves elsewhere
  stays in Android's list until it is removed from the vault's list.
  Exports made before v3.4 sit in the app's own folder on shared storage
  (`Android/data/…/files/Download`), which the Files app doesn't show;
  "What I exported" lists them and deletes them. They are listed in
  **every vault, a decoy included**, because nothing says which vault made
  them: someone shown the decoy sees their names.
- **Whoever holds the phone while the vault is open can export files from
  it.** What protects then is the lock: shaking the phone, leaving the app,
  the time limit. With "Ask for the PIN when exporting" (Settings, off at
  first, each vault's own) they need the vault's PIN as well, for one file or
  several, and to switch it on or off. It does not protect what is on the
  screen of the open vault from a second camera, nor "Copy to phone" in a
  note, nor the copies already exported. Moving the whole vault out always needs the PIN.
- **Several items exported at once** go into one folder the user picks.
  Each copy is listed before its first byte is written, and read back
  when it is complete: one whose size or SHA-256 is not what was handed
  to Android is deleted and named. That shows what Android gives back,
  not that the storage is sound. A lock or Cancel deletes the copy being
  written; those already finished stay, and are listed. If a copy can't
  be deleted it stays on the list, and the app says so. The lasting
  permission is for the folder, so Android's own list names the folder
  and not each file, and the app could read everything else in that
  folder (it reads only the names, so as not to write over anything). It
  is given back once this vault lists no copy there; whatever Android
  lets the app do in that folder until the app is closed can't be given
  back earlier. The permission belongs to the app, not to a vault: if
  two vaults exported into the same folder and one deletes its last copy
  there, the other can no longer delete its own from its list.
- If the phone is seized **while the vault is unlocked**, keys are in RAM:
  every file key, the decoy's keys, the backup keys and the recording keys
  are loaded when the vault opens (**not yet** loaded per file), and Dart
  can't guarantee every copy is wiped.
- **After a lock** (v3.4), the vault no longer stays in the app's memory.
  Locking (the lock button, a shake, the panic button, switching away, the
  inactivity timeout, the screen going off) closes the session, wipes the
  keys held as bytes, and then ends the app's main process, which takes
  with it what Dart can't wipe: the backup and recording keys kept as text
  in the vault's settings, note text and the PIN as typed. On screen, the
  app comes back by itself at the cover; otherwise it starts afresh when
  next opened. The hidden recorder runs in a process of its own that is
  only ever given the vault's public key, and carries on. Checked on an
  emulator (`tool/lock_process_test.sh`): the main process is gone within
  seconds of each kind of lock, the recorder's process stays. (That test
  locks a vault with nothing running; for the rest, see the next two points.)
  Not checked: whether memory freed by the ended process can still be read
  before Android reuses it, by an attacker able to read the phone's
  physical memory; nobody has tried a memory dump of this app.
- A lock does not wait for a long copy: moving the vault out stops at once
  and deletes its partial copy, an export stops within about a megabyte and
  deletes its partial decrypted copy before the lock completes, and an
  import stops at its next batch with nothing committed. Nor does it wait
  for the backup server: fetching an item back and restoring a backup drop
  their connection at once, whatever the server or the line does, and keep
  nothing of the item under way (tests on a computer, with a server that
  stops answering, drips or refuses in the middle of a piece). An upload
  does not hold a lock up either (tested with a server that stops
  answering). Nor does it wait for the vault's camera: a video being filmed
  is kept, encrypted, as far as it was stored when the app's process ends.
  Its last moment can be missing, more of it on a slow phone (by the code,
  not tried). What a lock does wait for is work already begun on the
  phone's own storage: a save, overwriting the place of a deleted file
  (longer the larger the file), rebuilding a storage shell, setting up a
  decoy. Until that ends, the keys stay in memory.
- **A vault can be left open, for a limited time.** With "Lock when I leave
  the app" on (as it is at first), leaving the app locks at once, except
  from one of Android's own screens that the app opened, a file picker or a
  permission question: then after 3 minutes. With it off, the vault locks
  after the time set under "Lock when idle" (15 seconds to 2 minutes; the
  app offers no "never"), or after 3 minutes if it was left from such a
  screen. With the switch off, an import, an export, a backup, or a recovery
  code being copied down (for ten minutes at most) holds the lock off
  meanwhile. A video being filmed, or sound being recorded, does not: that
  counts as use only while the app is in front. So does a stopped video that
  is still being finished, for a minute at most.
  The time counts the phone's sleep, but **nothing can lock the vault while
  the phone sleeps** or Android has frozen the app: no timer runs then. It
  locks when the app next runs, at the latest on the way back to the screen,
  before anything of it is drawn: Android says how long the app was away
  before the app may draw. Until then the keys stay in the memory of the
  sleeping phone, for hours if need be, and an attacker who can read that
  memory gets them.
  A PIN that is being checked meanwhile, which takes about a second, opens
  nothing if the app was left at all (switch on), or was away for its time
  (switch off), also if it is back on screen before the check has ended. It
  has to be typed again and does not count as wrong. What a PIN does besides
  opening it still does: the duress PIN erases, the stop code stops the
  upload, a wrong one is counted. Whichever it was, the same is seen and
  felt: the cover, no vibration, and the app starts again. (A right one may
  take a moment longer. During a restore the app does not start again, except
  after the duress PIN.) The same goes if in that second, with the cover over
  a restore, the vault locks for another reason: a hard shake; or, with the
  app away, the restore ending or Android no longer keeping the app running.
  The vault's keys are wiped at once, as at any lock. The app's process,
  which ends after a lock, waits until the PIN has done what it does, but
  not longer than ten seconds, so that a check that hangs can't keep it
  alive; an erase that has begun gets ten seconds of its own. How long a
  check takes on a slow phone has not been measured. An erase that has begun
  is finished at the next start.
  **Cases are left where a PIN just typed does nothing**, the duress PIN and
  the stop code included. By the code, not tried: the app is swiped out of
  the recent apps in that second; Android ends the app by itself; the check
  takes longer than the ten seconds. Tried on the emulator (Android 16): the
  phone itself locks in that second, with the power button, say. From Android
  15 on the hardware key works only while the phone is unlocked, so the check
  fails: in 24 tries of 24 the duress PIN erased nothing, the stop
  code stopped nothing, a wrong PIN was not counted and the right one opened
  nothing. It has to be typed again.
  Tested on a computer, where the test plays Android's part, and on an
  emulator (Android 16), also with the app frozen by Android. Of what is said
  here of a PIN being checked, the emulator has shown this: with the app left
  by the power button (no screen lock set) the duress PIN erases, the stop
  code stops the upload, a wrong PIN counts, the fifth starts the lockout,
  and the right one leaves the vault closed. The rest on the computer only.
  Not tried: a phone that has really slept, which an emulator doesn't do.
- **During a restore from the backup, leaving the app is not a lock.** A
  lock would cut the restore off, so the cover comes over the open vault
  instead. The person holding the phone sees a locked vault, but its keys
  stay in the app's memory until the restore ends, and an attacker who can
  read that memory gets them. A large backup can take hours. A hard shake,
  also with the app in the background, stops the restore, wipes the keys and
  ends the process.
  So that Android doesn't freeze the app meanwhile (a frozen app holds its
  memory, runs no timer and sees no shake), it runs as a foreground service
  for as long as the restore does. Refused that, or once Android ends it,
  the vault locks instead of staying open under the cover. It is asked for,
  not guaranteed: phone makers add battery savers of their own that can stop
  or freeze such an app too, and whether the motion sensor reports with the
  screen off depends on the phone. **This is visible:** somebody looking at
  the phone during a restore can see that the app is running, in the
  notification (and by its small icon in the status bar, two arrows) if
  notifications are allowed for it, and otherwise in the
  system's list of active apps (Android 13 and later), which shows it as
  "Pictures" whatever name the launcher shows. Neither says what it is
  doing. Other apps with notification access see the notification too. If
  the restore ends under the cover with the app on screen, the vault closes
  and the keys held as bytes are wiped at once, but the process ends only
  when the app is left or the screen goes off (ending it at once would make
  the screen flicker with nobody touching the phone). Until then what Dart
  can't wipe stays in its memory: the backup and recording keys kept as text
  in the vault's settings, note text and the PIN as typed. A
  decoy's PIN on that cover ends the process before the decoy can be
  opened, so the two vaults are never in one process; it has to be typed a
  second time. **Somebody who watches that, and knows this app, can tell**
  that the first PIN was not the one of the vault being restored.
- On flash storage, overwriting is best effort at the physical level. The
  security of deleted data rests on its keys being gone, not on the overwrite.
- **Storage shells** (Stage 4e), when a vault has grown past its main
  piece: each installed shell holds one file of random-looking bytes with
  no header, and the sizes follow the split rule, so they hint at how much
  is stored. All shells and the main app are signed with the same key.
  Which shell holds what is in a table sealed under the hardware key; after
  an erase it can't be read. An erase overwrites every installed shell's
  file at its size; the stop code does not touch them; shells are never
  uninstalled by the app.
- **Sealed mode** (Stage 6): with the real PIN, an examiner sees how many
  items are sealed, their dates, types and sizes, the reader key's
  fingerprint and the server address, but not their content or titles
  ([SEALED_DESIGN.md](SEALED_DESIGN.md) §6).
- **Released originals** ("Keep on this phone", off by default): the
  phone keeps a smaller copy of each, which shows the same scene, so
  releasing does not hide anything from someone who opens the vault. With
  the real PIN and a connection, they can also fetch the full size back
  (the vault holds the backup's login). Sealed mode is the exception: there
  no copy and no title stays, and nothing on the phone can fetch it back. What is gone from the phone is the
  full-size file: its key is dropped and its chunks overwritten, as for a
  deleted file. The vault file keeps its size (the space is reused), so it
  doesn't show that anything was released.
- A weak PIN can still be guessed by someone with root on the phone,
  through the phone's own hardware. Before v3.4 that was fast: the slow
  step (Argon2id) could be computed on other hardware, and only one quick
  keyed operation had to run on the phone, so all 1 million 6-digit PINs
  could fall in hours to days (an estimate; never measured), not the "few
  weeks" this page once said. Since v3.4 each guess also costs about a
  second of sequential work in the phone's hardware, so 1 million guesses
  take about 12 days of the phone doing nothing else, and 100 million
  (8 digits) about three years. These are estimates from the emulator's
  calibration target, not measurements on a phone. The app's lockout only
  slows the app's own UI. Use a passphrase.
- **Not yet upgraded.** A vault set up before v3.4 is upgraded the first
  time its PIN is typed in v3.4. Until then, and for a decoy whose PIN
  hasn't been typed or changed since, and for a duress PIN set before v3.4
  (it can't be upgraded without being typed, which erases everything),
  guesses at that PIN still cost one fast hardware operation. The vault
  suggests setting such a duress PIN again. A duress PIN set before Stage
  4d holds the vault's key in its slot (it opened the vault to destroy it):
  with a modified app, that PIN would open the vault as its PIN would. The
  vault says once that the duress PIN now erases everything and asks for it
  to be set again, which replaces the slot with one that holds no key.
- **A copy taken before the upgrade.** The old key `db0` stays on the
  phone (the rollback guard's state file is sealed under it, and slots not
  yet upgraded need it). So a copy of the vault file taken before the
  upgrade, together with root on the same phone, can still be guessed at
  the old speed: one fast `db0` operation per guess. The slow step protects
  a PIN from the moment its slot is rewritten, and only copies made after
  that.
- **If the phone's keystore fails** on the new key (it refuses, or can't
  make it), a vault set up before v3.4 still opens with its PIN, without
  being upgraded, and is upgraded at a later unlock. Such a failure is
  shown as an error ("The phone's key store did not answer") and is not
  counted as a wrong PIN, so it never starts a lockout; it also means that
  while the keystore keeps failing, PINs tried at the lock screen are not
  counted either.
- **Android 14 and older:** the hardware key keeps working while the phone
  is locked, because Android's documentation lists bugs in Android 12 to 14
  where keys made "unlocked only" were deleted when the screen lock was
  removed, and with that key goes every vault on the phone. A key made on
  Android 14 keeps working while locked after an update to 15 (the setting
  is fixed when the key is made).
- A hardware-keystore vulnerability on a given phone model would weaken the
  device binding back to "Argon2id only".

### A4. Thief / lost phone
A weaker A3 with no particular interest in you. Covered by the A3 defences.
If the phone still runs the app and reaches a network, revoking it with an
erase order (A7) erases what this app keeps on it. An examiner who keeps
the phone offline (or shielded) from the start is not reached by it.

### A5. Sync server operator, or someone who seizes the server
Runs or seizes the server that stores synced material.

| Defence | Status |
|---|---|
| Client-side encryption; the server never sees keys, file names or contents | Built |
| Content pieces named by a keyed hash, so the server can't test whether you hold a known file | Built |
| Content-defined piece boundaries are keyed, so piece sizes don't fingerprint known files | Built |
| Piece sizes padded to buckets: since Stage 4b 21 sizes up to 1 MiB (4 KiB floor, powers of two to 64 KiB, four per doubling above), at about 11% more bytes for media; before, Padmé (about 3% steps) | Built |
| Pieces not compressed, so a piece's size doesn't say whether it holds text or media | Built (Stage 4b). Before, text was deflated: a page of a note was a few hundred bytes |
| The database keeps dates to the day, not the second: pieces, log records, devices, revocations, the expiry of long-lived logins; existing rows converted once | Built (Stage 4b). Before, a seized database dated every upload and every unlock with a connection to the second |
| A recovery lookup can't be replayed: it is signed over a single-use challenge | Built (Stage 4b). Before, one seen could be sent again for five minutes (by the server, or someone in the middle without pinning). Older apps still sign over the time; the server now takes each such lookup once |
| An upload-only login is not told the size or digest of stored pieces | Built (Stage 4b). Before, it could read the size of any piece whose name it had |
| Change log records chained per device, so reordering or dropping records in the middle is detected (checked on restore) | Built |
| Each vault remembers the last position of every phone's chain the server confirmed, with a digest of everything before it; a log that is shorter or differs before that point is refused with an alarm, and nothing is added on top | Built (v3.4). Before, a server that dropped the newest records made the phone carry on from the shorter history, and an earlier record swapped for junk went unnoticed |
| Which version is current comes from what each sealed change says it replaces, not from the order the server lists changes in | Built (v3.4). Before, the server's order decided, so it could bring back a deleted file or undo an edit |
| What the server holds under each piece name is checked against what the phone sealed, during backup and for what the locked queue sent; junk is replaced (the server keeps the replaced bytes aside) and an alarm raised | Built (v3.4). Before, junk put there first by an upload-only login made a file unrestorable while the phone reported it backed up |
| Pruning goes by the server's dates, not a phone's clock | Built (v3.4) |
| A recovery code that opens more than one account restores none, so the server can't choose which account comes back | Built (v3.4) |
| "Append-only" server mode (the default): phones can upload but not delete; only the recovery key can delete | Built |
| "Keep on this phone" (off by default) gives up a full-size original only after the server is shown, at that moment and with the phone's own login, to hold exactly it (history checked, one current version, every piece's digest, pieces downloaded at random); an alarm about the server stops it until the user chooses again | Built (Stage 4c). **The server then holds the only full copy:** it can withhold or lose it, and no check can prove it will keep it. Append-only mode stops a phone from deleting, not the server |

**What the server learns:** the account, the registered devices, IP addresses
and timing of every request, which released items are fetched back and
when (their pieces have the same names as when they went up), the number and padded sizes of stored pieces,
total storage used, and which pieces were uploaded together (timing
correlation). What a running server sees, it can log however it likes; the
day-grain dates only limit what the reference server keeps by itself (no
access log in its Docker image). Even so, a seized database still shows the
order of log records across the whole server (their sequence numbers), each
phone's number of records, and on which day each piece and record arrived;
the piece files carry the file system's change time, which can't be set,
and an S3 store keeps its own dates. It can refuse service, delete data (unless append-only mode is on
and the operator is honest), or withhold the newest records. Withholding is
detected only against a state the vault has already seen: a phone being
restored from the recovery code has seen nothing, so a server that keeps an
old copy of an account (or of all of it, under a new id) can hand that copy
to a new phone undetected. It can also show different phones different but
self-consistent histories; each phone only checks against what it saw.
Closing an account ("Start over") asks the server to delete it; a server
that keeps copies still has them, encrypted under keys that no longer
open anything new.

### A6. Network observer
ISP, state-level monitoring, or a hostile Wi-Fi network.

| Defence | Status |
|---|---|
| Release builds accept only `https://` servers (the server needs a TLS proxy in front; the public Compose stack includes one, Caddy). The one exception is plain `http://` to the phone's own `127.0.0.1`, which only reaches a server through a USB tunnel and never crosses a network | Built |
| Certificate pinning: the server's own key, carried in the address (`#pin=...`, a backup pin for key changes); checked in the TLS handshake by the app and by the locked phone's background sender, also through Tor, before any request, login or token is sent. A mismatch is a distinct error and an alarm, never retried and never queued as "offline" | Built (Stage 4b), when the operator gives a pinned address. Without one the Backup screen says "Not pinned", and anyone who can get a valid certificate for the server's name (a state, a compromised CA) can sit in the middle: they still can't read files, but see what the server sees and can take a login token |
| A certificate the phone refuses (expired, self-made, wrong name) is reported as such, not as "no network", and not retried with the vault open. The locked phone's sender sends nothing to it, notes it for the vault to show, and tries again later (on this network or the next), so a Wi-Fi login page can't end uploading for good | Built (Stage 4b). Before, it looked like a dropped connection, in the open and from the locked queue |
| Padded piece sizes, nothing compressed, fewer separate requests (one question per round instead of two) | Built (Stage 4b); see A5 |
| Routing over Tor (through Orbot), per vault | Built. The upload-while-locked queue follows the switch as soon as it is changed (v3.3). An onion address always goes through Tor, with the vault open (v3.2.2) and from the queue (v3.3). Since Stage 4b only through the Orbot app seen when Tor was turned on (its signing certificate). The port is Orbot's fixed 8118 (Orbot 17.9.6 and later no longer tell other apps theirs); an older Orbot that answers names its own |

**What the observer learns:** the phone talks to the sync server's address, when,
and roughly how much. Since Stage 4d a phone that can be erased remotely
also checks in about once per its interval (1 hour by default) while
locked, with "Upload while locked" off too: one small request whose
answer always has the same size, with an order or without, so an
observer learns that the app is installed and set up to back up, and its
interval, not whether an order came; a revoked phone with no order gets
a shorter answer (and then stops connecting). The server's name is visible to the network even over
HTTPS: in the TLS handshake (SNI) and in the phone's DNS lookup; over Tor
only Tor's exit, or nobody for an onion address, sees it. Sizes: how many
pieces go up and in which of about 21 sizes each falls, so a large file's
size to within a piece or so, and when (a file still goes as a burst of
requests). That is enough to guess "a video of about this size went up at
this time", not to tell text from media in a small file. The cover app should have a plausible reason to talk to a
server (e.g. a gallery's cloud backup).

### A7. Seized phone used against the sync account
The adversary has the phone and the real vault's PIN, so they hold the sync key
and the device's credentials.

| Defence | Status |
|---|---|
| Devices never hold the recovery secret (shown once when backup is set up); only it can revoke devices or let a revoked one back in | Built |
| Revocation lists every registered device, so any device the seized phone paired before revocation can be cut off too | Built |
| Revoking the seized device from another device stops all further server access | Built |
| After a restore, the new phone asks what happens to each other phone: keep, revoke now, or revoke after it has sent what it holds (no full login from then on; its locked queue may finish within at most 14 days, then it is revoked). Nothing is chosen beforehand | Built (Stage 4d) |
| A revoked phone is told it is revoked (410) and its locked sender stops for good, instead of knocking every 15 minutes for up to 14 days | Built (Stage 4d) |
| A revoked phone can also be ordered erased, with the recovery code: it erases this app's data (every vault, decoys, waiting recordings, the queue) the next time it reaches the server, locked or open, without its PIN, and sends back a receipt signed with its own key that the new phone checks | Built (Stage 4d). Only a phone that runs the app and reaches the server gets it: off, offline, shielded, force-stopped, stopped with the stop code, opened as a decoy, or not opened online for the "keep listening" days (90 by default), it does not. A copy of the phone made before is out of reach. A receipt means the app did the erase, not that no copy exists. An order can act for 365 days. It can only be ordered together with the revoke: a phone revoked earlier without an order has stopped listening for good |
| Rotating the keys protects everything uploaded afterwards: "Start over" moves the vault to a new account with a new sync key, device key and recovery code, checks the new backup is complete, then closes the old account | Built (v3.4). Before, "Start over" kept the old recovery code, so a code that had been seen stayed good |
| Append-only mode stops the seized device from deleting server copies | Built |
| Sealed mode ([SEALED_DESIGN.md](SEALED_DESIGN.md)): the backup is sealed to a reader key held on a computer; the phone, its PIN and its sync key open none of it, and items the backup is shown to hold leave nothing readable on the phone (no copy, title or thumbnail) | Built (Stage 6), off unless set up. Still exposed: notes and favourites (kept readable), what has not reached the server, recordings waiting from a locked phone, what is opened while watched; the backup's shape (how many items, their sizes, types and dates, when each was saved or deleted); and, with the server, whether a file someone already has is in the backup. The phone can't start over once items are sealed, so a seen recovery code can't be replaced from it. Without append-only mode a seized phone can delete pieces before it is revoked. The decoy is not sealed unless set up the same way |

**Residual risk:** anything the seized device could already read stays exposed.
Revocation stops *future* access; it can't take back what was already
downloaded or what was on the phone. A remote erase (above) reaches only
what is still on the phone, and only if the app gets to run with a network.

**What the recovery code can do (since Stage 4d).** Restore the backup on
any phone, revoke phones, free up space and delete from the backup, start
over on a new account, and now **erase this app's data on every phone of
the account that listens for an order**. Someone who learns the code can
therefore erase your phones (and your backup, as before). Accepted: the
code is shown once and never kept on a phone; every other phone is told,
inside its vault, when an erase was ordered for one of them, with the
advice to start over (which makes a new code); and "This phone cannot be
erased remotely", per phone, keeps a phone out of reach of any order. A
seized phone with the vault's PIN can't make an order: phones never hold
the recovery code.

### A8. Booby-trapped file
Someone sends you a document or recording crafted to exploit the software
that opens it, hoping to reach the vault's keys.

| Defence | Status |
|---|---|
| Vault files are only ever opened inside the app, never handed to another app | Built |
| PDFs are parsed and drawn in an **isolated process**: its own throwaway uid, no permissions, no network, no access to the app's files, the vault or its keys. It receives the document as an in-memory file, returns pixels through shared memory, and is killed when the viewer closes | Built (verified on a phone: the renderer runs as `u0_i…`, the app as `u0_a…`) |
| Word documents and text are parsed by memory-safe Dart code, with size limits against zip bombs and no DTD processing | Built |
| Audio and video are unpacked by ExoPlayer's Java extractors (memory-safe) and decoded by Android's media codecs, which run in their own sandboxed system process. Making a backup preview and "Save only the audio" use the same extractors and codecs (Media3), and first ask Android's own media service, outside the app's process, whether the file has sound or how large its picture is | Built (platform) |
| A file that fails its integrity check is refused, not opened | Built |
| Images are decoded in the isolated renderer process on Android 11 and later; on older Android, inside the app process by Flutter's codecs | Built (Android 11+) |

**What the attacker still gets:** a PDF renderer exploit can read the one
document it was given. Reaching the vault would take a second bug that
escapes Android's process sandbox. While media plays, a socket listens on a
random 127.0.0.1 port; other apps on the phone could notice it, but without
the 256-bit path in the URL they can't read from it.

## 4. Out of scope

- **Spyware or a compromised OS** (e.g. state-grade implants). If the phone
  itself is compromised, it can read the screen, the keyboard and memory.
  Nothing an app does survives that.
- **Hardware attacks on the secure element** beyond what the vendor defends against.
- **Being watched while unlocking** the real vault (camera, shoulder-surfing
  the PIN). The PIN field shows only dots and the keypad shows nothing when
  a key is pressed, but the fingers on the keypad can be watched. A long
  passphrase is harder to shoulder-surf than 8 digits.
- **Proving the decoy is the only vault.** Deniability means "can't be proven",
  not "will be believed".
- **iOS.** There is no iOS version.

## 5. Assumptions

- The phone has a secure lock screen, so the hardware keystore is protected at rest
  (and, on Android 15 and later, the vault's hardware key can't be used while it is locked).
  "This phone", in the vault's settings, says whether one is set.
- The hardware keystore behaves as documented by the vendor.
- The real and decoy PINs are different from each other and from the phone's
  own unlock PIN. (The app rejects a decoy PIN equal to the real one.)
- The user fills the decoy with believable content. An empty decoy is a tell.

## 6. Known gaps and open decisions

| Gap | Notes |
|---|---|
| A decoy with little room | A vault that needs more room says so, in a decoy too. A decoy that holds little and yet has no room for a video shows that something else fills the container. The camera's estimate of the time left does the same ("Room for about 40 s"); it doesn't say whether the phone or the vault is the limit, but the phone's free storage can be compared with it. The number of recordings that wait counts only the open vault's own. Settings, *Storage pieces* shows the container's size in every vault. |
| Decoy layout tells | With the decoy's PIN and a copy of the file, its index shows a ceiling below the file's end and fewer than three spare records. Hiding them would mean dropping the rules that stop vaults overwriting each other. See [CONTAINER_FORMAT.md](CONTAINER_FORMAT.md) §11. |
| Stand-in decoy | Only for the fourth vault in a chain: its decoy PIN opens nothing, which a coercer can test. |
| Duress PIN and Erase everything | Erase every vault on the phone (decoys too), at once and for good, and leave only the cover. Someone who saw the vault before may notice it's gone; someone who knew the app hid a vault sees that no PIN screen exists any more. The keys are deleted first; overwriting the file is a second layer flash storage may not honour. A copy of the phone made before, and files exported or shared, are not reached. The cover after an erase differs from a set-up phone only in the keystore. A duress PIN set inside a decoy erases the real vault too. |
| Hidden recorder visible to other apps | While armed with the screen off, the recorder holds an active media session. Apps with notification access (smartwatch companions, automation apps) can see it, and could start a recording with volume commands. |
| Rollback guard | A rolled-back container is detected from a small state file kept beside it (sealed under the hardware binding). Rolling back the container *and* that file together isn't detected. |
| Clipboard | Copy inside the vault stays in the vault's own clipboard, in the app's memory, and is dropped on lock. Text sent out with "Copy to phone" is marked sensitive and cleared after a minute or on lock, but a keyboard's own clipboard history may keep it. Text pasted in from outside stays on the phone's clipboard, and in any keyboard history, as it was. The recovery code can't be copied. |
| Typed codes | Accessibility services can't read a recovery or transfer code where the app shows it, but they can where one is typed in (restoring a backup, moving a vault in, giving or checking the recovery code later): those are ordinary text fields, and the phone's keyboard app sees what is typed too. |
| Backup accounts per vault (by design) | Each vault that backs up has its own account, so whoever runs the server can count them (from the same address, unless over Tor). Acceptable because the server is yours; nothing on the phone shows it, and a decoy's recovery code can only reach the decoy's account. See [SYNC_DESIGN.md §11](SYNC_DESIGN.md#11-decoys-and-sync). |
| Pruning with several phones | Freeing up server space deletes pieces that only old versions used. If another phone backs up the same content at that very moment and finds those pieces still there, its new version can lose them; a restore then refuses that file (every file is checked end to end) rather than return it wrong. |
| Conflicting edits | When two phones edit the same version of a note without seeing each other's edit, the later one by the phones' own (sealed) clocks is current; a phone whose clock runs ahead wins such conflicts. The other edit is kept in Version history as a conflict copy and is never pruned. |
| Pieces stored before v3.4 | The server marks which pieces an upload-only login stored only from v3.4 on. Junk stored that way before cannot be replaced: the phone finds it, raises an alarm and does not mark that file backed up. "Start over" moves the vault to a clean account. |
| Replaced pieces | A phone's full login can replace a piece an upload-only login stored. The server keeps the old bytes aside (counted in the account's space) and a restore falls back to them, so nothing is lost, but a phone in the wrong hands can make the server hold junk under such a name until the owner's next backup replaces it again. |
| Moving a vault | Anyone holding the moved copy *and* its transfer code can open the vaults in it without a PIN until the new phone finishes the move. The code is shown once and never stored. |
| Tor | Backups over Tor go through Orbot's local HTTP proxy, only when the Orbot app is the one seen when Tor was turned on (by its signing certificate), and only if something listens on its port; otherwise nothing is sent rather than falling back. The port is Orbot's fixed 8118, as before Stage 4b: Orbot 17.9.6 and later (September 2026) no longer answer other apps; only an older Orbot with "Allow background starts" on names its port. Android does not let an app check which app listens on a port of 127.0.0.1 (or which app sent a broadcast, unless the sender opts in), so another app on the phone could listen on 8118 in Orbot's place. With a pinned address it sees the server's name and can block, nothing more; without a pin, see "Unpinned addresses". The first Orbot seen is trusted (no fixed signing key is built in). Not tried with Orbot on a phone (the test emulator has none): the logic is unit-tested with stand-ins. |
| Unpinned addresses | A server address without `#pin=` is checked only as any HTTPS site is: a valid certificate for the name from any trusted CA is accepted. The Backup screen says so. Pinning needs the operator to hand out the pinned address (`server/tools/print_pin.py`) and to keep a backup pin when changing keys; a certificate renewal that makes a new key (certbot's default) breaks a pinned address unless the new key's pin was added first or `--reuse-key` is used. |
| Sealed mode | The reader's key file and its paper code are the only way to open the sealed backup; losing both loses it, and a compromised reader computer gives up all of it. The reader is a device of the account: the server sees its logins, where it connects from and when it reads. Every phone of the account must run a version that seals, or it uploads readable pieces (the sealed phone then refuses them). Deterministic sealing (the throwaway key derived from the content) is a known pattern but not a standard one. See [SEALED_DESIGN.md §6](SEALED_DESIGN.md#6-what-an-attacker-with-the-unlocked-phone-still-gets-and-every-other-limit). |
| Storage shells | Listed in Android's Settings with their sizes; the main app's manifest names them and asks to install apps; each install needs a tap in Android's installer (and once, the "Install unknown apps" switch). More than two missing shells and the vault does not open, and the lock screen counts that as a wrong PIN. The stop code does not wipe them. A vault over shells moves to another phone in parts (each at most 3 GB), each a file the user picks; the parts sit wherever the user put them until deleted. Checked on the emulator with 8 MiB pieces only; production sizes, a release build and a real phone untried. See [SHELLS_DESIGN.md](SHELLS_DESIGN.md) §8 and §9. |
| Container format needs external review | It is a composition of standard primitives (see [CONTAINER_FORMAT.md](CONTAINER_FORMAT.md)) and hasn't been reviewed by a third party. |
| Where photos and videos were taken | Since v3.2.1 the in-vault camera keeps each photo's and video's metadata, including where it was taken when location is allowed, because it's evidence. Inside the vault it's encrypted with the file; an exported copy carries it, so remove it before sharing a file if the place could expose you or a source. Deny the app location in Android to record no place. |
| The camera runs before anything is pressed | Only with the switch "The seconds before the tap", off at first, for each vault its own. From the moment the vault's camera opens, picture and sound are then encoded without a press: up to about six seconds (three at the level Best), unencrypted, in the app's memory only. No file is made until a video is started. What gets older is overwritten with zeros, and all of it when the camera closes or the app is left; copies that Android's encoder makes are out of the app's reach. Without the switch the microphone is off until a video starts. In both cases Android shows its camera indicator while the camera is open; with the switch the microphone's too, and the privacy log records it. |
| Recording as soon as the camera opens | Off at first. Whoever opens the vault's camera then films at once, on purpose or not, also when showing the vault to somebody. The screen shows it, and a buzz says it unless that is switched off. |
| Old recordings can be pushed out | Only with the switch "When everything is full, replace the oldest", off at first; turning it on or off takes the vault's PIN. Whoever has the open vault in their hands can then film until its oldest recordings are gone. (They could also delete them.) Favourites, notes and imported files never go, and nothing does while the vault is locked. What the backup has stays there: replacing never sends it a deletion. It leaves the phone on the server's word alone, not read back as with "Free up space": a server that lies, or has lost a piece without knowing, can cost that recording. The item says so once a fetch finds it. Once this phone has been told that its access to the backup is revoked, nothing leaves it for the backup any more. Unless the vault is backed up by hand only, the server is asked at that moment what it still has, so it sees that the phone is in use then. The vault lists what was replaced until that list is cleared, and whoever has the open vault can clear it. |
| A phone put down while it films | During a video in the vault's camera the phone's screen stays on, and the vault does not lock because nobody touches it: a lock would end the video. A phone that is put down while it films, or taken out of someone's hand, therefore lies there with the vault open, for whoever picks it up. That lasts until somebody shakes it hard, presses the power button or leaves the app; or until the video ends (Stop, or the storage is full), is finished (that holds the lock off for a minute at most), and then the idle time has passed, 30 seconds unless it was changed. Dark doesn't help: a tap brings the picture back. With "Lock when I leave the app" switched off, the power button and leaving the app don't lock it at once, but after the idle time; the video ends there, and what was stored of it is kept. (Tested on the computer, not on a phone.) With the screen off Android may let the phone sleep; it then locks later, at the latest on the way back to the screen, before anything of the vault is drawn (§3, A3). |
| Uploading while locked | On by default. With root, an examiner can see the queue, its size, the server address and an upload-only token (which can add to the account, never read or delete). "Clear cache" in the cover app, or the stop code on the lock screen, wipes all of it; use one before handing the phone over. The queue belongs to the vault that was open last: opening another vault wipes it too, and its own vault sets it up again at its next backup with a connection. See [SYNC_DESIGN.md §9.1](SYNC_DESIGN.md#91-as-built-v31). |

Closed since the review of 2026-11-16: duress PIN, rollback detection, PIN
normalisation, recording-key rotation (daily, with structureless staging
files), clipboard handling, padded backup log records, chain-head checks,
restore "as of" a time, manifests for very large
files, sandboxed image decoding, nested decoys, and (v3.4) ignoring a
revoked phone's changes when restoring.
