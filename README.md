# Undertow 🔒

An encrypted vault for Android, hidden inside a working photo gallery and camera, built with Flutter. It is for people whose phones may be searched or seized: one PIN opens the real vault, another opens a harmless decoy, and nothing on the phone shows how many vaults there are. It records audio, photos and video straight into the vault, and backs the vault up, end-to-end encrypted, to a server you run.

Website: **https://falconfuryx77.github.io/Undertow/** · **[Watch the demo](https://falconfuryx77.github.io/Undertow/#video)** (every feature, filmed in the real app)

**Status: v3.3.0 (in development; v3.2.1 is the latest download), an early release, with known gaps.** Two reviews in November and December 2026 found security problems in every earlier version; v3.2.2 and v3.3.0 fix the first two batches ([changelog](CHANGELOG.md)), so **upgrade when they are released**. Several findings are still open, mostly around what a seized phone's storage and memory can reveal, and what a hostile backup server can do. They are marked **Not yet** in the [threat model](docs/THREAT_MODEL.md) and are being worked through. The suites below run on every change, but they do not yet cover everything this page describes. None of that replaces an independent audit, which it hasn't had yet ([audit brief](docs/AUDIT_BRIEF.md)). Don't make it the only copy of anything that matters.

## Install 📲

Download the APK from the [latest release](https://github.com/FalconFuryX77/Undertow/releases/latest) and open it on the phone (Android 7 or newer). Check its SHA-256 against the release notes, and that it's signed by our key:

```
SHA-256 of the signing certificate:
120bc48910582d88bca8bd3068b726974672d2b678ee24d4fa252b64a0c51de1
```

* The app shows up as **Pictures**, a gallery of the phone's own photos and videos, and it is one: it asks for access to them the first time it opens, shows them by day, opens them full screen (zoom, swipe, play), shares and deletes them, takes photos and videos, and trims videos. Three quick taps on its title open the lock screen.
* Inside the vault, Settings → *Cover app* changes the launcher's name and icon (Pictures, Photo Album, Snapshots or My Camera; shown once you leave the app), and can make the way in a strip of the ten latest pictures, tapped in your own order, instead of the title. There is no other way in then: if you forget the order, the vault can't be opened on that phone. The gallery's own Settings switch its look (Night, Paper, Moss).
* **Limits of the cover.** A new name and icon fool a glance, not a tool that scans phones: the app's package (`com.videotrimmer.local`), its signing certificate and its internal names are the same on every phone. Android's Settings and its permission prompts always call the app "Pictures".
* The vault lives inside the app's private storage. **Uninstalling the app erases it.** To move a vault to another phone or app, use Settings → *Move to another phone or app*.
* **Coming from the old app** (SecretVault, which showed up as "Files")? It can't be updated in place. Follow [Moving from the old app](docs/RELEASING.md#moving-from-the-old-app-secretvault--files-up-to-v210).

## How it protects your files 🔐

* **Your PIN is the key.** Nothing about it is stored. The PIN goes through Argon2id (64 MiB) and then a chain of HMAC operations under a non-exportable key in the phone's secure hardware (Android Keystore; StrongBox where it is fast enough), measured to take about a second on your phone. So a copied vault can't be brute-forced on another machine, and every guess on the phone itself, right or wrong, costs that second. On Android 15 and later the key works only while the phone is unlocked. Vaults from earlier versions are upgraded the first time their PIN is typed (see the [changelog](CHANGELOG.md)).
* **The app's own keypad.** PINs are typed on a keypad the app draws, never through the phone's keyboard app, and kept as bytes that are wiped once used. It shows only dots, nothing changes on screen when a key is pressed, and nothing is given to accessibility services. New PINs need at least 8 digits; a passphrase (letters and symbols on the keypad) is stronger.
* **Everything opens inside the app**, and nothing decrypted is ever written to storage:
  * **Video and audio** play through the phone's own media engine, fed from a private stream on `127.0.0.1` (random port, 256-bit secret path, closed with the player). Video goes full screen in landscape.
  * **PDFs and images** are decoded by Android in an *isolated process*: its own throwaway user id with no permissions, no network and no access to the vault. A booby-trapped file that compromises the decoder gets nothing. Password-protected PDFs open; on Android 15+ PDFs can be searched.
  * **Word (`.docx` and old `.doc`), spreadsheets (`.xlsx`, `.ods`), slides (`.pptx`, `.odp`), `.odt` and text** are read by memory-safe Dart code with limits against zip bombs. Text files can be edited in place.
  * The vault has its own clipboard. Copy and paste inside the vault never touch the phone's clipboard, which the keyboard and other apps can read. Text from outside can be pasted in ("Paste from phone"), and leaves only through "Copy to phone", which marks it sensitive (kept out of clipboard previews) and removes it after a minute or when the vault locks.
* **Capture straight into the vault.** Take photos and record video and audio from inside the vault; nothing touches the gallery. Photos and videos keep their metadata as evidence: when, where (if location is allowed) and with which phone. Or arm the *hidden recorder*: with the screen off, press volume-down or volume-up 2–6 times (your choice) to start and stop recording, or use the phone's assistant button. Or switch on its *capture keys*: with the screen off, volume-up starts a video with sound and stops it, and volume-down takes a photo (every press another, also during a video), with nothing shown on the screen. Recordings, photos and videos are encrypted as they're captured to a key only the vault can open, so recording works while the vault is locked, the phone can't play them back, and they move into the vault at the next unlock, named "(while locked)". Recording keys rotate daily.
* **No screenshots, no keyboard learning.** Vault screens are blocked from screenshots, screen recording and the recent-apps preview, and the keyboard is told not to learn anything typed in the vault. On Android 12 and later, other apps' floating windows are hidden while a vault screen is showing.
* **Authenticated encryption.** Files are streamed in 64 KB chunks, each sealed with AES-256-GCM under a per-file key. Any modified, swapped, reordered or truncated chunk is detected and refused, never shown.
* **One container, no tells.** Every vault and all metadata live in a single pre-allocated file of ciphertext and random filler, with no headers or markers. Its size doesn't track how much you store, and there are always 4 key slots whether 1 or 4 are in use.
* **Storage pieces for large vaults** (since Stage 4e). Since this stage the app grows no file of the vault past 4 GB (a vault file that grew larger under an earlier version keeps its size). A vault that outgrows its main file (3 GB by default) continues in *storage shells*: small helper apps installed by the app, one tap each in Android's installer, with no launcher icon and no permissions, each holding one file of random-looking bytes. Two of them hold parity, so the vault still opens if any two shells are lost. Settings → *Storage pieces*. The duress PIN and every erase overwrite them too.
* **Decoys.** A second PIN opens a separate, ordinary-looking vault, and a decoy can have a decoy of its own (up to four vaults). No vault records whether it's "real": each follows the same rules and protects the vaults below it without being able to see the ones above.
* **Duress PIN** (opt-in, behind a warning; since Stage 4d). Typed on the lock screen, it erases everything this app keeps on the phone, every vault and decoy included, and nothing opens: the app goes back to its cover, as when it locks, and from then on it is only the cover. A decoy PIN is different: it opens a second vault.
* **Erase everything on this phone** (Settings, Erase; needs the vault's PIN again). The same erase. What really erases is that the phone's hardware keys for the vault are deleted first: after that nothing left can be opened, on any phone. The vault file is then overwritten and kept at its size (flash storage may keep old blocks; the deleted keys are what protects). Files exported or shared from the vault, and any copy of the phone made before, are out of reach. To use a vault again on that phone, clear the app's data or reinstall it. If the hidden entrance ever does nothing and you did not erase (the phone lost the app's keys, which some Android versions do when the screen lock is removed), the vault on the phone can't be opened any more: clear the app's data and restore from your backup.
* **Rollback detection.** Restoring an older copy of the vault file is noticed and reported at the next unlock.
* **Exports you can find and delete.** An export goes where you choose, and the vault lists it (Settings → What I exported), where the copy can be deleted later.
* **This phone** (Settings): whether a screen lock is set, where the vault's hardware key lives, which apps can read the screen, which keyboard is in use, and how old the security patch is.
* **Secure delete.** Deleted files and old index copies are overwritten with random data, and their keys are dropped. Flash storage and its file system may write the new bytes elsewhere and keep the old blocks for a while, so the overwrite is a second layer at best; what protects is that the keys are gone.
* **Lockout & panic.** After 5 failed attempts it locks out for 30 s, doubling each time up to 1 h. A hard shake locks an open vault and wipes the keys from memory. Every lock also ends the app's process, so what can't be wiped (text such as the typed PIN) goes with it; the hidden recorder runs apart and carries on. It also locks on app switch or inactivity, and Android's cloud and device-to-device backups are off.

## Backup ☁️

Settings → Backup sends the open vault to a server you run ([server/README.md](server/README.md), [deployment guide](docs/DEPLOY.md): Docker, with HTTPS through Caddy). The server only ever sees sealed pieces of random-looking data.

* **Automatic** while the vault is open: on every change, at unlock, and as soon as a network appears, retrying through drops. Pieces resume where they stopped, so a few seconds of signal count.
* **Keeps uploading while locked:** with no connection, what's left waits in a sealed queue that the phone sends when a network appears, even with the vault locked. The phone keeps only a login that can add to the backup, never read or delete it. In a tense moment, "Clear cache" in the gallery's menu, or a stop code typed on the lock screen (it looks like a wrong PIN), wipes the queue and that login. So does opening a different vault: the queue belongs to the vault that was open last. The stop code erases nothing else: the vault and its storage pieces stay.
* **Small previews first:** new photos, videos and recordings go up as a small copy, then in full; full-size originals can wait for Wi-Fi.
* **Keep less on the phone** (off by default): once the backup is shown to hold them, the full size of photos, videos and recordings can go from the phone, keeping a smaller copy; fetch the full size back when you need it. The server then holds the only full copy, and the smaller copies stay on the phone, so it saves space but doesn't make the phone safer if it is taken. The vault file doesn't get smaller; the space is reused (since v3.4).
* **Sealed mode** (since Stage 6, off unless set up): the backup is sealed to a key held by a reader program on your computer, so the phone can put material in but can't read it back; once the backup holds an item, nothing readable of it stays on the phone. The reader restores everything on the computer. [How it works and what it doesn't do](docs/SEALED_DESIGN.md).
* **Restore in the app** with the recovery code: set up a new phone, bring back deleted files, or go back to how the backup was on a given day.
* **Version history:** every version of every file, kept until you free up space (which needs the recovery code, so a taken phone can't erase the backup). A deleted file can be removed from the server at once.
* **Phones with access:** see them, revoke a lost one, restore without what a revoked phone did, or start over on a fresh account with new keys and a new recovery code (the new backup is checked complete before the old one is closed).
* **Erase a lost phone remotely** (since Stage 4d): when revoking it, also order it erased with the recovery code. It erases this app's data the next time it reaches the server, locked or open, and confirms it with a receipt the new phone checks. It cannot reach a phone that stays off or offline, has the app force-stopped, or had its stop code used or a decoy opened, nor a copy made before. It can only be ordered together with the revoke: a phone revoked earlier without an order has stopped listening for good. To be reachable, a phone checks in with the server about once an hour while locked (Settings, Remote erase: 1 to 24 hours), even with "Upload while locked" off; "This phone cannot be erased remotely" turns that off. By default an order is mentioned only inside the vault; an opt-in Android notification (off by default, not recommended: it can show on the lock screen) says only "A request could not be completed." or "Cleanup started." under the app's name.
* **A server that misbehaves is caught:** if it shows an older or altered history than the vault saw before, reorders changes between phones, or holds something other than what the phone sent, the app notices, says so, and doesn't build on it (since v3.4).
* **Every vault can back up**, each to its own account with its own recovery code, so a decoy's code can never reach the real vault's backup.
* **Over Tor**, through the Orbot app, if you choose. Only through the Orbot app that was there when you turned Tor on, and nothing is sent if its proxy is not running.
* **Pinned to your server's key:** paste the address with `#pin=...` that whoever runs the server gives you, and the phone talks only to the server holding that key, even through Tor and while locked. Without a pin, the Backup screen says the connection is not pinned.
* **Says less on the wire and on the server:** pieces are padded to a few sizes and no longer compressed, and the server keeps dates to the day, not the second (since v3.4).

### Known limits
* Nothing here stops someone who forces you to open the *real* vault. Use a decoy, or the duress PIN (which erases everything on the phone).
* Someone with a decoy's PIN *and* forensic tools can see hints in its numbers that another vault may exist ([details](docs/CONTAINER_FORMAT.md#11-limits-and-open-items)). A casual look shows nothing.
* The locked-upload queue and the hidden recorder work for one vault at a time: the one that was open last. If you open the decoy, the real vault uploads and records while locked again only after you next open it. With root, someone can see that a queue exists and how big it is, unless the emergency stop was used first.
* After a decoy unlock, recordings still waiting for another vault stay on the phone, sealed. Someone with root can see that they exist. A duress PIN, or Erase everything, deletes them with everything else.
* New PINs (vault, decoy, duress) are 8 to 10 characters (since Stage 4d). Longer PINs and passphrases set earlier keep working and are never asked to change.
* Unlock is PIN-only by design: a finger can be pressed to a sensor by force, and it can't tell the real vault from a decoy.
* The hidden recorder shows up the way Android requires: the green microphone dot while recording (and the camera dot while the capture keys use the camera), and the app listed as running while armed. Photos and videos from the capture keys record no place. If music or a video is playing, the volume keys control that instead. On Samsung phones, set the app's battery use to Unrestricted.
* A vault notices a backup server that rolls back or alters what it showed that vault before. A new phone being restored has seen nothing yet, so it can't tell an old copy of the backup from the current one.
* Storage shells are **not hidden**: Android's Settings lists each one with its size, and the app's manifest names them and asks to install apps. If more than two are missing the vault does not open (the lock screen counts that as a wrong PIN). The stop code doesn't wipe them. A vault spread over shells moves to another phone as several files, none over 3 GB. Tested on the emulator with small pieces only.
* Sealed mode leaves **notes and favourites readable** on the phone, and everything not yet shown to be on the server. **The decoy is not sealed** unless set up the same way. The phone can never bring a sealed item back, and can't "Start over" once items are sealed. Everything backed up while sealed is sealed, notes and favourites too: a new phone restores none of it; the reader does. Lose the reader's key file and its paper code and the sealed backup can't be opened (the recovery code can't). Use the server's **append-only mode** with it: advised, not enforced. The reader appears in the phone list as a reader.
* On Android 7–10, images are decoded inside the app instead of the isolated process, and PDFs can't be opened.
* Android only. There is no iOS version: iOS works too differently for this design to carry over, and it would need its own.

### Design docs
* [Threat model](docs/THREAT_MODEL.md): who this protects against, what each adversary still learns, and what's out of scope.
* [Container format](docs/CONTAINER_FORMAT.md): the on-device storage format, byte by byte.
* [Sealed mode](docs/SEALED_DESIGN.md): a backup the phone can't read back, opened by a reader on a computer.
* [Sync design](docs/SYNC_DESIGN.md): end-to-end encrypted, resumable backup for slow and intermittent connections, with [measurements](docs/SYNC_DESIGN.md#measured-2026-11-16).
* [Audit brief](docs/AUDIT_BRIEF.md): what to check, and where.
* [Changelog](CHANGELOG.md), [Roadmap](docs/ROADMAP.md) and [Releasing](docs/RELEASING.md).

## How to run it 🚀
You'll need a standard Flutter development environment and an Android device or emulator.

```bash
flutter pub get
flutter run
```

## Tests 🧪

| Suite | Command | What it covers |
|---|---|---|
| Unit / widget (desktop) | `flutter test` | Container format (including the format 1 migration, the v3.4 upgrade with crashes at every step, chains of decoys, duress), the hardware cost of a guess, the minimum PIN length, the keypad, crypto, tamper detection, unlock flow, lockout, exports and their list, backup against a real server (history, pruning, previews, restore, Tor with a stand-in Orbot, a rollback and junk raising alarms, start over with a new code, remove now, a pinned address with the right and a wrong server key over TLS) |
| Sync engine | `cd packages/sync_core && dart test` | End to end against the real server through a flaky link; dedup, resume, padding, chain checks, pruning; a server that rolls back, reorders or pre-fills (`attack_test.dart`); backups made by earlier code still restore and carry on (`fixture_test.dart`); certificate pinning against real TLS servers, directly and through a CONNECT proxy, with test-only certificates (`pinning_test.dart`) |
| Sync server | `cd server && python -m pytest -q -s` | API, auth, append-only, log ordering, recovery, resumability; what an upload-only login can and can't do to stored pieces or learn about them; dates kept to the day; replayed lookups (`test_stage4b.py`) |
| On-device core | `bash tool/device_test.sh integration_test/vault_device_test.dart <device>` | Real Keystore binding and the hardware chain (measured), upgrading a vault written the v3.4 way, a wrong PIN costing the full chain, native AES-GCM, production Argon2id, exports through the native writer, "This phone", timings |
| Stage 3b in the app | `bash tool/stage3b_shots.sh <device>` | A vault left by v3.4 opened through the keypad and upgraded, the suggestions, "This phone", an export listed and deleted from the vault, earlier exports removed; screenshots into `build/tmp/stage3b_shots/` |
| Exports into picked documents | `bash tool/saf_export_test.sh <device>` | Presses Save in Android's own picker: an export into a `content://` document, listed, deleted, reported gone; a lock during such an export deletes it before the lock completes |
| Upload cut off by a lock | `bash tool/lock_upload_test.sh <device> [server log]` | Needs the sync server on the PC's port 8080 (or, with `TARGET_PORT=8443 SERVER_SCHEME=https SERVER_PIN=<pin>`, a pinned TLS server). A lock ends the process mid-upload (Home); without the app being opened, the queue's background job finishes in a new process; the vault then finds everything on the server |
| Pinned server | `bash tool/pinning_test.sh <device>` | Starts two TLS servers on the PC with the test-only certificates (the real one and an impostor with a valid certificate for the same name) behind a switch. The app and the background sender with the right key and a wrong one: refused, nothing reaches the impostor, an alarm; the sender keeps trying and empties its queue once the real server answers again, with no unlock |
| On-device UI flow | `bash tool/device_test.sh integration_test/app_flow_test.dart <device> [--dart-define=SYNC_SERVER=…]` | Setup → note → lock → covert reopen → wrong PIN → decoy → duress PIN → sandboxed image, screenshot protection; with a server, backup |
| Viewers | `bash tool/device_test.sh integration_test/viewers_device_test.dart <device>` | Video/audio over the private stream, PDFs (locked, search), office files, text editing, tampered file refused, nothing left behind |
| Recorder | `bash tool/recorder_phone_test.sh <device>` | Volume triggers with the screen on and off, the assistant button, recording while locked, staging format, moving into the vault |
| Capture keys | `bash tool/capture_keys_test.sh <device>` | Volume-down photos (several, a held button counts once), volume-up video with sound and a photo during it, with the screen on and really off; everything moves into the vault as decodable JPEGs and videos with picture and sound, nothing left in staging. On an emulator the script presses the keys as hardware events (root, `sendevent`); on a phone the held-button and screen-off phases are skipped |
| Camera | `bash tool/camera_test.sh <device>` | Photos and video into the vault with their metadata and place, front camera, preview orientation |
| Previews | `bash tool/device_test.sh integration_test/preview_device_test.dart <device>` | Photo, video and recording previews, with no readable plaintext on disk |
| Window protections | `bash tool/hardening_test.sh <device>` | From outside the app: screenshots blocked and other apps' floating windows hidden on vault screens and not on the cover, autofill off, launch switches from other apps ignored |
| Lock ends the process | `bash tool/lock_process_test.sh <device>` | From outside the app, in a normal build: the lock button, Home, the screen going off and the panic button each end the app's main process; on screen the app comes back at the cover; the hidden recorder's own process stays, still armed; no crash dialog |
| Sealed mode, PC only | `bash tool/sealed_reader_test.sh` | The reader program against the real server: a stand-in phone seals to the key it finds in the log, the reader restores every file byte for byte, the phone's own keys restore none of it, a wrong passphrase opens nothing, "off" is published |
| Sealed mode, phone and PC | `bash tool/sealed_phone_test.sh <device>` | The phone seals exactly as the PC does (fixed vectors); a vault takes the reader key from its log, starts over sealed and releases what the backup holds, leaving no title anywhere in the vault; the reader on the PC restores every file byte for byte |
| Storage shells | `bash tool/shells_test.sh <device>` | Builds and installs the app and nine shells (8 MiB pieces): no shell in the launcher, with an activity or a permission; a vault spread over them; two uninstalled and it still opens, then rebuilt; killed twice mid-write; a shell installed through Android's installer; an erase overwrites every shell at its size |
| Everything together | `bash tool/together_test.sh <device>` | One vault: in through the title door and the strip door, spread over shells, a sealed backup to a reader key made on the PC, two shells lost and reopened, then the duress PIN (no PIN opens anything, every shell overwritten, the cover still a gallery); the reader restores every file byte for byte |
| Restore, move, cover | `integration_test/restore_flow_test.dart`, `move_device_test.dart`, `cover_device_test.dart` (through `tool/device_test.sh`) | New-phone restore, moving a vault between installs (and a lock stopping a move at once, leaving no copy); the gallery lists and opens the phone's pictures, the trimmer trims, the strip way in, the launcher skins switch |

The first three suites run on GitHub for every pull request and every push to master (the Android unit tests below have a job there too, not yet run) ([tests.yml](.github/workflows/tests.yml)). The on-device suites need an emulator or a phone and are run by hand; nothing checks them automatically.

Android unit tests (JVM, no device): `flutter build apk --debug --config-only` once (it writes `android/gradlew`, which is not committed), then `cd android && ./gradlew :app:testDebugUnitTest`. Among others they check the capture keys' rules (`CaptureKeys.kt`: what each press does, a held button, a video that fails to start), which process each part of the app runs in, finding a waiting recording's owner from public keys alone, that a background upload whose connection goes quiet ends by its deadline, the eraser's steps (also over shells) and interruptions, the Ed25519 check of erase orders, the pins and Orbot checks of the background sender, and the launcher skins. A job for them is in the workflow (`android-unit`: `flutter build apk --debug --config-only`, then that Gradle task); it has not run on GitHub yet.

`flutter test` uninstalls the app when a device run ends, which erases its data. The `tool/` scripts therefore refuse to run if the app on the phone holds a vault (`tool/phone_guard.sh`).

## Tech Stack 🛠️
* **Dart / Flutter**, `provider`
* `cryptography` + `cryptography_flutter` (AES-256-GCM, HKDF, Argon2id; native AES on Android)
* Kotlin: Android Keystore device binding, batched AES-GCM, Camera2 and MediaCodec capture, an MP4 writer, Media3 Transformer for previews, the isolated renderer (`PdfRenderService.kt`)
* `video_player` (ExoPlayer) for audio and video; `archive` + `xml` for office documents
* Backup: `packages/sync_core` (Dart sync engine) and `server/` (FastAPI, PostgreSQL or SQLite, local disk or S3)

Core code lives in `lib/vault/` (container format, crypto, platform keys); the viewers in `lib/viewers/`; backup in `lib/sync/`; the cover app in `lib/cover/`.

## License

MIT, see [LICENSE](LICENSE). The two bundled typefaces, Fira Code and Outfit, are under the SIL Open Font License; their licences sit next to them in `assets/fonts/`. The website also serves a cut of Inter, under the same licence (`site/fonts/Inter-OFL.txt`).
