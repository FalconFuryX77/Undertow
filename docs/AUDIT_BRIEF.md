# Audit brief

For an independent security review of Undertow. It says what the app
claims, what to attack, where each mechanism lives in the code, how to run
every test, and what has never been checked. Nothing here replaces reading
the code; every line should be checkable against it. Code is named by file
path and, where it helps, by class or function.

Who the app is for and what they face: [THREAT_MODEL.md](THREAT_MODEL.md).

## What it is

An Android app (Flutter, with Kotlin for the platform parts) that hides an
encrypted file vault behind a working photo gallery and camera (the
"cover", called Pictures by default). One PIN opens the real vault, another
a decoy; nothing on the phone shows how many vaults exist. It captures
audio, photos and video straight into the vault, also with the screen off
while the vault is locked. It backs the vault up, end-to-end encrypted, to a
server the user runs, and can upload while locked.

Added in the stages since v3.4, all unreleased:

- **The duress PIN and remote erase** (Stage 4d): a duress PIN typed at the
  lock screen, "Erase everything on this phone", and an erase order signed
  with the recovery code and handed out by the server all run the same
  eraser. Opt-in.
- **Storage shells** (Stage 4e): a vault larger than one piece (3 GB by
  default) is spread over up to ten small helper apps with no permissions
  and no launcher icon, with two parity shells, so any two can be lost.
  Used only when a vault outgrows its main piece.
- **The gallery cover** (Stage 5): a gallery of the phone's own photos and
  videos, with a camera and a trimmer. The way in is three quick taps on
  the title, or (opt-in) ten taps on a strip of the latest pictures in the
  user's own order. 42 launcher names and icons.
- **Sealed mode** (Stage 6): the backup is sealed to a key held by a reader
  program on a computer, so the phone can put material in but cannot read
  it back once the server is shown to hold it. Off unless set up.

## Claims to test

1. **Confidentiality at rest.** Without a PIN *and* the phone's hardware
   key, the container (and every shell's file) reveals nothing but its
   size. No plaintext, metadata or structure in the clear.
   ([CONTAINER_FORMAT.md](CONTAINER_FORMAT.md), [SHELLS_DESIGN.md](SHELLS_DESIGN.md))
2. **Guessing costs the phone's hardware.** Each PIN guess, right or wrong,
   runs Argon2id (64 MiB, 3 passes) and then about a second of HMAC rounds
   under a non-exportable Keystore key, so a copied container can't be
   attacked elsewhere. On Android 15 and later the key works only while the
   phone is unlocked.
3. **Deniability against a coercer.** With one vault's PIN, nothing in the
   app or its storage proves another vault exists. Known limits: the
   forensic layout tells in CONTAINER_FORMAT §11, the stand-in decoy, and
   recordings staged for another vault (THREAT_MODEL A2).
4. **No plaintext on disk.** Viewing, recording, transcoding previews,
   saving only the audio of a video, backing up and restoring never write
   decrypted content to storage.
   (Exporting does, on purpose, where the user picks.)
5. **Integrity.** Any change to the container, a shell, a backup piece, a
   manifest or the backup log is detected and refused, never shown or
   restored wrong. A server that rolls back or rewrites history a vault has
   already seen raises an alarm.
6. **Isolation of untrusted parsers.** PDFs and (on Android 11 and later)
   images are decoded in an isolated process with no permissions; office
   documents by memory-safe Dart with size limits.
7. **The server learns little and can't read or forge.** It stores sealed,
   padded pieces, padded log records and wrapped keys, dated to the day. It
   can withhold or drop data but not read it, and a vault detects a
   rolled-back or reordered log it has seen before. ([SYNC_DESIGN.md](SYNC_DESIGN.md))
8. **A seized phone can't erase the backup** on an append-only server, and
   a revoked phone is refused. The login a locked phone keeps for uploading
   can only add, never read or delete; the one it keeps for erase orders
   can only check in and send a receipt.
9. **Erase.** After the duress PIN, "Erase everything" or a verified erase
   order, no PIN opens anything on any phone: the hardware keys go first,
   then the container and every installed shell are overwritten at their
   size, then the app's folders are emptied. Every step can be interrupted
   and finishes at the next start or in the background job. An erase order
   is carried out only if it verifies against the recovery public key the
   phone holds, names this account and phone, and is within its last day.
10. **Shells.** Any two shells can be missing and the vault still opens and
    reads; a shell app signed by anyone else is treated as missing. The app grows
    no file of the vault past the cap (4,000,000,000 bytes in production);
    a vault file that grew larger under an earlier version keeps its size.
11. **Sealed mode.** After a sealed release nothing readable of the item is
    left on the phone (no content, title, tags or thumbnail, also not in the
    sync journal or the export list). The phone's keys, its PIN and the
    account's sync key open none of the sealed backup; only the reader's
    private key does. A reader key reaches the phone only in a log record
    signed with the recovery code, and is used only after the owner confirms
    its fingerprint.
12. **Crash safety.** A crash at any point leaves every vault openable with
    its previous or new state, also while hosting a decoy (which moves
    files), while writing over shells, and while releasing.

## Where to look

`android/…` below is `android/app/src/main/kotlin/com/videotrimmer/local/`.

| Area | Code | What to attack |
|---|---|---|
| Container, allocation, decoys, duress slot, release | `lib/vault/vault_container.dart` (`VaultContainer`, `VaultSession`: `unlockWithPin`, `release`, `rematerialize`, `setDuressPin`), `lib/vault/vault_index.dart` | No vault writes into another's space; the decoy chain; copy-on-write commits; released entries |
| PIN, keys, device binding | `lib/vault/crypto_primitives.dart` (`KdfParams.pin`, `argon2id`), `lib/vault/platform_keys.dart` (`AndroidDeviceBinding`, `HardwareCost`), `android/…/HardwareKey.kt` (`chain`, `measureRoundNanos`), `android/…/KeyGuard.kt`, `lib/vault/pin_policy.dart` | Argon2id parameters; the hardware chain and its calibration; StrongBox fallback; key loss |
| Rollback detection | `lib/vault/rollback_guard.dart` (`RollbackGuard`) | Rolling back the container and its state file together (known: not detected) |
| Lock screen, lockout | `lib/screens/lock_screen.dart`, `lib/services/auth_service.dart`, `lib/providers/unlock_provider.dart` | Counters; the stop code; what a wrong, decoy or duress PIN costs |
| Lock ends the process | `lib/config/features.dart`, `lib/providers/unlock_provider.dart` | What stays in memory after a lock |
| Erase | `android/…/Eraser.kt` (`Eraser`, steps FLAG, PROCESSES, KEYS, CONTAINER, SHELLS, FILES, RECEIPT, WORK, DONE), `lib/vault/eraser.dart` (`PhoneEraser`), `android/…/Orders.kt` (`Orders.check`), `android/…/Ed25519.kt` | Interruption at every step; the order check; the receipt file kept through the erase |
| Storage shells | `lib/vault/shells/` (`piece_store.dart`, `piece_table.dart`, `parity.dart`, `piece_sizes.dart`, `android_shells.dart`), `android/…/Shells.kt` (`usable`, `open`, `eraseHandles`), `android/shell/` (`Store.java` and its manifest), `lib/screens/storage_screen.dart` | Parity and rebuild; the piece table under the hardware key; the signature checks; the cap |
| Recording while locked | `android/…/RecordingFormat.kt`, `RecorderService.kt`, `CaptureKeys.kt`, `HiddenCamera.kt`, `lib/recorder/vault_recorder.dart` (`RecordingKeys`) | Encryption to the vault's P-256 key; staging format v2; key rotation |
| Assistant trigger | `android/…/AssistTriggerActivity.kt` (`fromSystem`) | Accepts only system callers |
| Camera and video export | `android/…/VaultCamera.kt`, `PlaceTracker.kt`, `Mp4Export.kt` | Metadata kept as evidence; the MP4 writer over sealed staging |
| Previews, and only the audio of a video | `android/…/PreviewMaker.kt`, `lib/sync/previews.dart`, `lib/viewers/video_sound.dart` | Transcoding (or copying the sound) from the loopback stream into sealed staging |
| Isolated renderer | `android/…/PdfRenderService.kt`, `PdfSandbox.kt`, `lib/viewers/pdf_sandbox.dart` | Replies treated as hostile; timeouts |
| Loopback media stream | `lib/viewers/vault_media_server.dart` | 127.0.0.1 only, random port, 256-bit path, ranges |
| Exports | `lib/services/export_store.dart` (`ExportLog`), `android/…/ExportWriter.kt` | Decrypted copies outside the vault, and the list of them |
| Moving a vault | `lib/vault/vault_container.dart` (`exportForTransfer`, `completeTransfer`; in parts, for a vault over shells: `exportPartsForTransfer`, `completePartsTransfer`, `MoveParts`), `lib/services/vault_mover.dart`, `android/…/FileMover.kt` | Transfer slot under a one-time code, which also seals the parts' sizes and SHA-256; a wrong, missing or swapped part |
| The cover and its doors | `lib/cover/` (`door.dart`: `TitleTaps`, `StripDoor`; `cover_settings.dart`: `SecureCoverStore`; `gallery_home_screen.dart`), `android/…/Gallery.kt`, `android/…/Skins.kt` | Silent doors; where the order is kept; launcher aliases |
| Window protections | `lib/services/security_channel_service.dart`, `android/…/MainActivity.kt` | `FLAG_SECURE` inside the vault only, hidden overlays, keyboard learning |
| Backup engine | `packages/sync_core/lib/src/` (`engine.dart`: `SyncEngine`, `verifyForRelease`; `piece.dart`: `PieceCodec`; `log.dart`: `verifyLog`; `keys.dart`; `setup.dart`; `orders.dart`; `net.dart`: pinning) | Piece naming, sealing, padding, chain and rollback checks, junk replacement, pruning, pins |
| Backup in the app | `lib/sync/vault_sync.dart` (`VaultSync`: `backupAll`, `_keepLess`, `_settleQueue`, `_keepArmed`, `startOver`, `applyChoices`), `lib/sync/keep_less.dart`, `lib/sync/auto_backup.dart` | What is released when; alarms; start over; revoke and erase choices |
| Uploading and listening while locked | `android/…/Outbox.kt`, `lib/sync/outbox.dart` (`QueueSyncApi`), `android/…/TorProxy.kt` | State sealed under a key that needs no unlock; the scope of the upload-only and order-only logins; Orbot identified by its signing certificate |
| Sealed mode | `packages/sync_core/lib/src/sealed.dart` (`sealBox`, `openBox`, `ReaderAnnouncement`), `packages/sync_core/lib/src/reader_state.dart`, `packages/sync_core/bin/reader.dart`, `lib/sync/sealed_mode.dart`, `lib/sync/vault_sync.dart` (`_noticeReaderKey`, `acceptReaderKey`, `_releaseSealed`) | Deterministic X25519 sealing; what the phone keeps; the signed announcement; the reader's key file |
| Server | `server/app/main.py`, `security.py`, `orders.py`, `db.py`, `blobstore.py` | Ed25519 challenge logins; recovery signatures; append-only; the scope of each login; quotas; day-grain dates; erase orders and receipts |

## Known limits

Disclosed in [THREAT_MODEL.md §6](THREAT_MODEL.md#6-known-gaps-and-open-decisions)
and in each design document. In short:

- With a decoy's PIN and forensic tools, its index numbers hint that
  another vault exists; the fourth vault's stand-in decoy can be tested.
- After a plain decoy unlock, recordings waiting for another vault stay on
  the phone, sealed; root can see that they exist.
- Rolling back the container and its rollback state file together is not
  detected.
- The recorder's media session is visible to apps with notification access.
- Each vault that backs up has its own account, which the server can count.
- A pruning race with several phones. A server can show different phones
  different consistent histories, and a phone restoring from the code has
  seen nothing to compare with.
- An erase order reaches only a phone that runs the app with a network and
  was not stopped with the stop code or opened as a decoy since; a copy of
  the phone made before is out of reach. Overwriting is best effort on
  flash storage; the deleted keys are what protects.
- Shells are listed in Android's Settings with their sizes, and the main
  app's manifest names them and asks to install apps. The stop code does not
  wipe shells. A vault over shells moves to another phone in parts of at most 3 GB. More
  than two missing shells and the vault does not open, which the lock
  screen counts as a wrong PIN.
- The cover fools a glance, not a tool: the package name, the signing
  certificate and the internal names are the same on every phone.
- Sealed mode leaves notes and favourites readable on the phone; the phone
  can't bring a sealed item back or start over once items are sealed; the
  reader's key file and its paper code are the only way in; append-only
  server mode is advised, not enforced; a decoy is not sealed unless set up
  the same way.
- An open vault holds every file key in memory; after a lock the app's
  process ends.

## Never verified

So that nobody reads more into the test results than they hold:

- **Real phones.** Stages 4d to 7 were checked on the Android emulator only
  (`emulator-5554`, x86_64). Some earlier checks ran on a phone; they are
  named where they are claimed (THREAT_MODEL, CHANGELOG).
- **Secure hardware.** The cost of a guess was measured only against the
  emulator's software Keystore (146 to 240 rounds of 4 to 7 ms). No phone
  with a TEE or StrongBox has been measured.
- **Tor.** The Orbot path is unit-tested with stand-ins; it has never run
  with Orbot on a phone (the test emulator has none).
- **A release build.** The stages since v3.4 were built and tested as debug
  builds. Shells signed with the release key, and the signature permission
  between release-signed apps, have not been tried.
- **Production sizes.** On a device only 8 MiB pieces were used; the
  4,000,000,000-byte cap and the 3 GB split are checked by unit tests only.
  How long a rebuild or an erase of gigabyte shells takes is unknown.
- **Battery and Doze.** The battery use of the locked check-in and the
  upload job was not measured, and how Doze and app standby stretch their
  intervals on real phones was not observed.
- **PostgreSQL and S3.** Every test suite runs the server on SQLite and
  local disk. The Compose stack with PostgreSQL and SeaweedFS (S3) ran once,
  at milestone M1 (SYNC_DESIGN §15), before the server changes of v3.4 and
  Stages 4b to 4d.
- **Play Protect**, and what Android's Settings shows for a shell, on a
  real phone.
- **The Android unit tests in CI** (`android-unit` in
  `.github/workflows/tests.yml`) have run only on a developer's machine, not
  on GitHub.
- **Outside review.** Nothing here has been reviewed by anyone outside the
  project.

## How to run it

On a computer, no phone:

| Suite | Command | Needs |
|---|---|---|
| App unit and widget tests | `flutter test` | Python with `server/requirements.txt` (the backup tests start the real server) |
| Static analysis | `flutter analyze` | |
| Sync engine | `cd packages/sync_core && dart test` | Python and the server's requirements |
| Server | `cd server && python -m pytest -q` | Python |
| Android unit tests (JVM) | `flutter build apk --debug --config-only`, then `cd android && ./gradlew :app:testDebugUnitTest` | JDK 17 |
| Older engines read new log records | `bash tool/old_engine_reads_new_log.sh [ref]` | git |
| Sealed mode, PC only | `bash tool/sealed_reader_test.sh` | Python, Dart |

On an emulator or a test phone. `flutter test` reinstalls the app and
uninstalls it at the end, which erases its data; every script refuses to
run if the app on the device holds a vault (`tool/phone_guard.sh`). Don't
run them on a phone whose data matters.

| Script | What it checks |
|---|---|
| `bash tool/device_test.sh integration_test/<file>.dart <device>` | Any one integration test, with permissions granted (e.g. `app_flow_test`, `vault_device_test`, `viewers_device_test`, `cover_device_test`, `restore_flow_test`, `move_device_test`, `preview_device_test`, `save_sound_device_test`, `erase_device_test`). `erase_device_test` runs one scenario at a time: once more for each of `--dart-define=ERASE_SCENARIO=inside`, `resume` and `job` |
| `bash tool/with_server_test.sh integration_test/<file>.dart <device>` | A device test against a sync server started on the PC |
| `bash tool/sync_phone_test.sh <device>` | A phone's backup, restored on the PC from the recovery code |
| `bash tool/lock_upload_test.sh <device>` | A lock mid-upload; the background job finishes |
| `bash tool/pinning_test.sh <device>` | A pinned server against an impostor, open and locked |
| `bash tool/release_test.sh [device]` | Keep on this phone: release, lock, fetch back |
| `bash tool/revoke_test.sh [device]` | Revoke after it has sent what it holds |
| `python tool/remote_erase_test.py [device]` | Erase orders and receipts, the check-in |
| `bash tool/erase_kill_test.sh [device]` | An erase interrupted after the keys, finished later |
| `bash tool/shells_test.sh [device]` | Shells: not in the launcher, spread, two lost and rebuilt, killed mid-write, installed through Android, erased |
| `bash tool/skins_test.sh [device]` | Launcher names and icons: one entry, the chosen one, after leaving the app |
| `bash tool/sealed_phone_test.sh [device]` | Sealed mode on the phone, the reader on the PC |
| `bash tool/together_test.sh [device]` | One vault: the cover's doors, shells, a sealed backup, two shells lost, the duress PIN, the reader restoring everything |
| `bash tool/recorder_phone_test.sh <device>`, `capture_keys_test.sh`, `camera_test.sh` | Recorder, capture keys, camera |
| `bash tool/hardening_test.sh <device>`, `lock_process_test.sh`, `saf_export_test.sh`, `stage3b_shots.sh` | Window protections, the lock ending the process, exports into picked documents, upgrade screens |

Build: `flutter build apk --release` (see [RELEASING.md](RELEASING.md)).

## Out of scope

A coercer who gets the *real* PIN; a compromised phone OS, keyboard, or
spyware in control of the phone; hardware attacks on the secure element; the
user's server host itself (the operator may be hostile, but the user's own
phone is assumed not to be).
