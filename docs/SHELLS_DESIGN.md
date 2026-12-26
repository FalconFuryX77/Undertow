# Storage shells (Stage 4e): design

One vault spread over several apps on the same phone. This is the design;
§9 says what of it is built and what has been checked, and where.
It has run on the emulator only, never on a real phone.

## 1. The rules this follows (the owner's decisions)

- **No single piece on the phone is ever larger than 4 GB.** Every file the
  vault occupies, in the main app or in a shell, stays at or under
  4,000,000,000 bytes (Android's Settings counts in thousands, so this is
  what it shows as "4 GB").
- One vault (one container, `CONTAINER_FORMAT.md`), spread over several
  pieces. Separate from having several vaults (real, decoy): every vault in
  the container is spread the same way, and none of them can tell.
- The main app stays an ordinary-looking app of at most about 4 GB. The
  rest goes into **shells**: separate apps with no permissions and no
  launcher icon, installed by the main app, one tap each.
- **Any two shells can be lost and the vault still opens.**
- Fewest pieces, filled one after another (7 GB as 3 + 3 + 1, not
  2 + 2 + 2 + 1); an advanced setting lets the user choose the piece size.
- The duress PIN, the on-phone erase and the remote erase wipe every shell.

## 2. Pieces and the container

The container's bytes (its *logical* bytes, as `CONTAINER_FORMAT.md`
describes them) are cut into consecutive pieces:

```
logical container:  [chunk 0 | main's data ......][shell data 1 ......][shell data 2 ...]...
main app's file:    [chunk 0 | main's data ......]                        (thumbnails.cache)
shell A's file:                                    [shell data 1 ......]
shell B's file:                                                         [shell data 2 ...]
shell P's file:     parity P over shell data 1, 2, ...  (byte i from byte i of each)
shell Q's file:     parity Q over shell data 1, 2, ...
```

- **The main piece** is the main app's own container file, exactly as
  today: chunk 0 (the header, with the PIN slots, superblocks and the piece
  table) and then the first part of the data. A vault that has never needed
  shells is only this piece, byte for byte the container of earlier
  versions.
- **Data shells** hold the following parts, in order. Each has a fixed
  *capacity*, decided when it is first used and kept in the piece table.
  Pieces fill one after another: the main piece to its capacity, then the
  first data shell, and so on. The last one in use is the one that grows.
- **Two parity shells**, P and Q, hold dual parity over the data shells
  (§4). The main piece is not in the parity group (§4.1).

The container itself does not know about pieces. It reads and writes
logical offsets through one file-like object; under a vault with shells
that object sends each byte range to the right piece and keeps the parity
right (`lib/vault/shells/piece_store.dart`). Without a piece table it is the
plain file, as before.

### 2.1 Sizes

| Name | Production | Meaning |
|---|---|---|
| cap | 4,000,000,000 bytes, rounded down to whole 64 KiB chunks (3,999,989,760) | the hard limit for every piece file; checked before every growth |
| fill | 3,000,000,000 bytes, rounded down to chunks (2,999,975,936) | how far a piece is filled before the next one starts (automatic setting) |

The fill is below the cap on purpose: the main app also holds its own code
(about 60 MB) and caches, so with a full main piece it still shows about
3 GB in Settings, never 4. Both are parameters (`PieceSizes`): tests and the
debug build on the 12 GB emulator use a cap of 8 MiB (fill 6 MiB), so a
vault of a few tens of MB spans many shells.

**The split rule.** A vault of `V` bytes of data uses `ceil(V / fill)` data
pieces: as many full pieces as fit, and the rest in the last one. 7 GB
gives 3 + 3 + 1 (the main piece and two data shells), plus P and Q of 3 GB
each. This is the fewest pieces under the cap with whole-gigabyte room to
spare. The **advanced setting** "Size of each storage piece" offers
automatic (3 GB), 2 GB, 1 GB and 500 MB; smaller pieces mean more shells.
It applies to pieces not yet started; a piece already holding data keeps
its capacity (changing it would mean moving gigabytes).

**When shells start.** The main piece never grows past its fill. A vault
that needs more room without enough shells installed stops growing and
says so ("This vault needs more room"); the import is refused, nothing is
lost. From 2 GB on (the owner's "over about 2 GB") the Storage pieces screen
suggests adding them ahead of time (nothing prompts the user elsewhere). Shells installed early stay empty until the main piece is full.

### 2.2 How much space

Parity must be as large as the largest data shell, so:

| Vault | Pieces (GB) | Total on the phone |
|---|---|---|
| 3 GB | main 3 | 3 |
| 4 GB | main 3, data 1, P 1, Q 1 | 6 |
| 7 GB | main 3, data 3 + 1, P 3, Q 3 | 13 |
| 12 GB | main 3, data 3 + 3 + 3, P 3, Q 3 | 18 (1.5 ×) |
| 24 GB | main 3, data 7 × 3, P 3, Q 3 | 30 (1.25 ×) |

The note's "four data shells plus two parity, about 1.5 times the space" is
the 12 GB line. Below that the parity costs more, relative to the vault,
because "fewest pieces" makes the pieces as large as allowed and parity has
to match the largest. Choosing equal small pieces instead (four data shells
always) would cost less space for small vaults but break "fewest pieces"
and make every shell the same size; we chose the owner's split and say the
cost here. A smaller piece size in the advanced setting lowers the cost for
a mid-sized vault (more shells, smaller parity).

## 3. The piece table

Kept in chunk 0 of the main piece, in its random tail, in two slots (A at
`0xA000`, B at `0xB000`, 4096 bytes each), so a write cut off half-way
always leaves the other:

```
slot  = seal(K_map, plain (4068 bytes), aad = "sv/pieces" ‖ slot number)
plain = generation (u64 BE) ‖ length (u16 BE) ‖ JSON ‖ zero padding
K_map = HKDF( HMAC_db1(salt ‖ "sv/hw-slot"), salt, info = "sv/pieces" )
```

The higher generation of the slots that open wins. `K_map` comes from the
same single hardware operation as the hardware-cost slot's key (§4 of
`CONTAINER_FORMAT.md`), so opening a container costs no extra hardware
work, needs no PIN (the table has to be read before the PIN slots'
superblocks point into the shells), and is unreadable once the eraser has
deleted the hardware keys. Neither slot opens in a container without
shells: they are random bytes, as before.

JSON fields:

| Field | Meaning |
|---|---|
| `v` | 1 |
| `cap` | the hard cap in bytes (8 MiB in tests) |
| `L` | the logical length of the container (bytes) |
| `d` | data pieces in order: `[shell, capacity]`; the first is the main piece (`shell` = -1), the others are shell numbers |
| `p` | `[P, Q]`: the parity shells' numbers |
| `rc` | the dirty-region size in chunks (§5) |
| `x` | dirty regions (§5) |

A **shell number** is the index of one of the bundled shell apps (§6).
Which shell is lost is never stored: it is found at each opening (§4.2).

## 4. Parity

Reed-Solomon over GF(2⁸) (polynomial 0x11D, generator g = 2), the RAID-6
construction, with two check pieces. For data shells `D0 … Dm-1` (m ≤ 253)
and every byte offset `i`:

```
P[i] = D0[i] ⊕ D1[i] ⊕ … ⊕ Dm-1[i]
Q[i] = g⁰·D0[i] ⊕ g¹·D1[i] ⊕ … ⊕ gᵐ⁻¹·Dm-1[i]
```

A data shell shorter than `i` (or not filled that far) counts as zeros
there; P and Q are as long as the longest data shell. Any two of the
`m + 2` shells can be rebuilt from the rest: one data shell from P (or from
Q if P is lost too), two data shells from P and Q together, parity by
computing it again (`lib/vault/shells/parity.dart`; every combination is
tested byte for byte).

**On every write** to a data shell the old bytes are read, and the change
`Δ = old ⊕ new` is applied to P (`P ⊕= Δ`) and to Q (`Q ⊕= gʲ·Δ`). Growth
is a write over zeros.

### 4.1 Why the main piece is outside the parity

The main piece can't be lost on its own: it is the main app, and without
the main app (its hardware keys) nothing opens anyway. Leaving it out keeps
P and Q as small as the largest *shell* (with it in, a vault just past 3 GB
would need two 3 GB parity shells for a few MB in its first data shell),
and it keeps the piece table, which lives in the main piece, out of the
parity, so writing the table never touches a shell.

### 4.2 Lost shells

At every opening, before the PIN, each shell in the table is checked: still
installed, signed with the main app's key, and its file at least as long
as its part of the logical length says. A shell that fails any check is
**lost** for this session.

- **Up to two lost:** the vault opens. Reads from a lost data shell are
  rebuilt on the fly from the others; writes keep the remaining parity
  right (the change is computed from the rebuilt old bytes), so nothing
  written meanwhile is lost either. The vault's settings say that pieces
  are missing and offer to restore them.
- **Restoring:** the missing shell is installed again (one tap), or another
  bundled shell takes its place; its file is emptied and rebuilt from the
  others, front to back, then synced. A rebuild cut off half-way leaves a
  file shorter than it should be, which reads as lost at the next opening:
  the rebuild starts again. Nothing else is written during a rebuild.
- **More than two lost:** the vault can't open; the app says how many
  pieces are missing. Nothing is changed, so reinstalling shells from a
  copy (if the user has one) could still help.

Parity rebuilds missing shells; it can't tell which shell holds *wrong*
bytes. A shell whose file was altered (rather than removed) is caught by
the container itself: every chunk is AES-GCM sealed, so the item reads as
damaged instead of as wrong data.

## 5. Crash safety

The rule: a kill at any moment leaves a vault that opens, with every
committed change. What the container already guarantees (copy-on-write
commits, `CONTAINER_FORMAT.md` §9) holds unchanged, because the piece layer
writes each byte exactly where the container wrote it. What the piece layer
adds:

- **The parity "write hole".** A write lands in a data shell and in P and Q
  one after another; killed in between, the parity no longer matches. Before
  the first write into a *region* (the parity space is cut into at most 64
  regions; `rc` chunks each, 62.5 MB in production), the region is added
  to the dirty list `x` and the table is written and synced. At the next
  opening, with every shell present, each dirty region's P and Q are
  computed again from the data, then the list is cleared. The list is also
  cleared at locking, and at a sync once a few seconds have passed since
  the table was last written.
- **Growth:** the new bytes (and their parity) are written and synced
  before the table's `L` is raised. Killed before that, the extra bytes are
  beyond `L` and ignored (and counted as zeros by the parity once the
  dirty region is recomputed); nothing referred to them yet.
- **The table:** two slots, the other one always whole (§3).
- **Turning shells on** is one table write: before it, the container is the
  plain file it was; after it, it has pieces, all still empty.
- **Rebuild:** §4.2.

**The one window that is not covered:** a kill in the middle of a write,
*and then* a shell lost before the app has been opened again with every
shell present. The dirty regions' parity can then be wrong, and data in
those regions of the lost shell rebuilt wrongly. Those chunks fail their
AES-GCM check and read as damaged; nothing else is affected. The window is
a few seconds of writing plus the time until the next opening.

## 6. The shell apps

- A fixed set of 10 shell apps is built with the main app, each with its
  own package (Android needs one per app), and bundled inside the main APK
  as assets. Each is one small Java class (a `ContentProvider`) and a
  manifest: no permissions, no activity (so no launcher icon), no backup,
  no code from Flutter or Kotlin.
- Each holds one file in its private storage and opens it for the main app
  (`openFile`, read-write). The provider is exported but guarded by a
  **signature-level permission** that the main app and each shell declare:
  Android lets only an app signed with the same key use it. The main app
  checks a shell's signature too before using it, so an app installed
  under a shell's name by someone else is treated as missing.
- The main app receives a file descriptor and reads and writes the shell's
  file directly (positioned reads and writes through `dart:ffi`); the
  shell's process does nothing more after handing it over.
- Package names and labels (final, by the owner's decision of 2026-12-23;
  in one list in `android/shell/build.gradle.kts` and one in
  `lib/vault/shells/shell_apps.dart`): `<app id>.fx`, `.codecs`,
  `.filters`, `.fonts`, `.stickers`, `.transitions`, `.music`, `.titles`,
  `.overlays`, `.presets`, labelled as add-on packs of the cover ("Effects
  Pack", …). They are signed by the same signing configuration as the main
  app, in debug and in release.

### 6.1 Installing

The main app writes the shell's APK into its cache and hands it to
Android's package installer (`PackageInstaller` session). Android then
shows its own confirmation, **one tap per shell**. Silent installation is
not possible for an ordinary app (only the system, a device owner, or an
app store with special status can install without asking), so one tap is
the least there is. Also:

- **The first time,** Android asks the user to allow the main app to
  install apps ("Install unknown apps" in Settings) — a switch in Settings,
  once. This needs the permission `REQUEST_INSTALL_PACKAGES` in the main
  app's manifest, **which anyone can see** in the manifest and in Settings
  (as "Install unknown apps" under the app's special access).
- Play Protect may scan the APK and show its own dialog.
- The manifest also names the shell packages (`<queries>`, needed to see
  whether they are installed on Android 11 and later) and the shared
  permission: **an examiner who reads the main app's manifest sees the list
  of possible shells.**

### 6.2 Uninstalling

An ordinary app can't uninstall another without the user confirming each
one. The erase does not uninstall shells (§7); a user who wants them gone
removes them in Settings like any app.

## 7. Erase

The eraser (`Eraser.kt`) gets one more step, **SHELLS**, after CONTAINER:
every bundled shell that is installed and signed with the main app's key is
opened and its file overwritten in place with random bytes (the same
AES-CTR keystream as the container), kept at the same size, and synced. It
probes every shell, not only those in the table: by then the table can't
be read (the keys are gone). Like every step it is safe to run again, and an
erase killed during it starts the step again at the next start. Order:
FLAG, PROCESSES, KEYS, CONTAINER, SHELLS, FILES, RECEIPT, WORK, DONE.

As for the container, what protects is the key step: after it nothing in
any shell can be read on any phone; the overwrite is a second layer, with
the same flash-storage limits (`CONTAINER_FORMAT.md` §13).

The duress PIN, "Erase everything on this phone" and an erase order all run
this eraser, so all of them wipe the shells.

**The stop code does not wipe the shells, and erases nothing.** The owner's
note asked that the stop code wipe every shell. Today the stop code only
stops the uploads made while the phone is locked (the queue, its login
and its key go); it leaves the vault alone, in the main app and in every
shell. Wiping the shells alone would leave a vault that is half there (its
first 3 GB in the main app, the rest gone), which helps no one. The owner
decided on 2026-12-23 that it stays so: the duress PIN and "Erase everything
on this phone" are what erase.

## 8. What an examiner sees

- **In Settings > Apps, every installed shell is listed**, with its name,
  icon (Android's default) and its size (up to about 3 GB each). There is
  no way for an ordinary app to hide from that list. A shell has no
  launcher icon and asks for no permissions.
- The main app's manifest lists the shells' package names, the install
  permission and the shared signature permission (§6.1).
- All shells and the main app are signed with the same key: anyone who
  compares certificates sees they come from the same developer.
- Each shell's file is random-looking bytes from the first byte to the
  last, with no header; parity shells look the same. The sizes follow the
  split rule, so they hint at how much is stored.
- Without the hardware keys (after an erase, or on another phone), the
  piece table can't be read: which shell holds what can't be learned from
  the files.

## 9. Status (2026-12-07)

**Built:** everything in §2 to §7: the parity maths, the split rule and
cap, the piece table, the piece layer under the container, attaching and
rebuilding shells, the 10 shell apps bundled in the main APK, installing
them through Android, the erase step, and Settings > Storage pieces (with
the piece-size setting). An import refused for lack of room says to add
storage pieces.

**Checked on this computer** (`flutter test`; the Storage pieces screen in
`test/storage_screen_test.dart`): every combination of two
lost pieces rebuilt byte for byte; 7 GB splits 3 + 3 + 1; no piece over the
cap for any vault size or setting; a vault over shells with every pair of
shells lost, written while two are missing, rebuilt; three lost refused;
killed at many points of a write, then two shells lost, still exact (the
same test with the dirty marks switched off fails); killed while shells are
first taken in. `EraserShellsTest` (JVM): shells overwritten at their size
after the keys, a broken shell skipped, killed around the step and
finished.

**Checked on the emulator** (emulator-5554, `tool/shells_test.sh`, once,
debug build, cap 8 MiB): only the main app has a launcher entry; a shell
declares no activity and asks for no permission; a vault of 8 items spread
over the main piece, 5 data shells and P and Q; two shells uninstalled: it
opened and read, and once they were installed again it rebuilt them and
opened whole; killed (kill -9) twice in the middle of writes: it opened
and read; one shell installed by the app through Android's installer (the
script tapped "Install", after granting the install switch with `appops`);
an erase overwrote every shell at its size, and the PIN opened nothing
after. A second run (same day) added: the duress PIN, passed to
the same call the lock screen uses, overwrote every shell in use at its
size and nothing opened after; and Settings > Storage pieces on the phone,
"Add storage pieces" tapped, Android's Install tapped three times: three
shells installed and taken in.

**Not built, or limits:**
- Moving a vault spread over shells is built (§10), but only checked on
  the emulator with 8 MiB pieces, both ends on the same phone.
- When more than two shells are missing the vault does not open, and the
  lock screen treats it like a wrong PIN (a failed attempt); it does not
  say that pieces are missing.
- A piece size changed in the setting applies only to shells added later.
- The stop code does not wipe shells (§7); nor does it touch the vault.
- The first install needs Android's "Install unknown apps" switch for the
  app; Play Protect may add its own dialog. Neither was seen on the
  emulator (the switch was set by the script).

**Not verified:** a release build (shells signed with the release key, the
signature permission between release-signed apps); a real phone (only the
emulator, Android image as installed there); the 4 GB production sizes on
a device (only 8 MiB pieces were used; the cap is checked by unit tests);
how long a rebuild or an erase of gigabyte shells takes; Play Protect;
what Settings shows for a shell's size and name.

## 10. Moving a vault spread over shells (Stage 4e)

"Move to another phone or app" works as before for a vault in one file.
A vault spread over shells moves **in parts**, so that no file on either
phone or on the storage between them is larger than the cap:

- **Parts.** Part 1 is the main piece's range of the container (chunk 0
  and its data, at most 3 GB plus 64 KiB); every further part is the next
  3 GB (the fill) or less. The sender picks a place for each, one after
  the other (named `trim-projects-<k>-of-<n>.bak`); all places are picked
  before anything is written, and a cancelled pick deletes the documents
  already made. A 7 GB vault makes 3 files: 3 GB, 3 GB and 1 GB.
- **Reading.** The container is read through the piece layer, so a vault
  with up to two shells missing is moved whole (the missing ones rebuilt
  on the fly); nothing in the vault changes. The native writer
  (`FileMover.kt`: openOut, writeOut, closeOut, discardOut) writes each
  block Dart hands it to the picked document.
- **The transfer slot**, in part 1 as for one file, also seals the parts:
  the container's length, where part 1 ends, the part size, and each
  further part's SHA-256. Parts 2 on are written first, so their hashes
  are known when part 1 (with the slot) is written last. Any failure, or a
  lock meanwhile, deletes every part written, and no code is shown.
- **Receiving.** Part 1 is copied in as the one file is today (the
  `.move` copy, at most the cap). The transfer code opens the slot; the
  app then says how many storage pieces this phone needs (two for parity
  and enough data shells for the rest) and how many are there, and offers
  to install the missing ones (one tap each). **Until they are there,
  nothing more is written**: no shell, no vault. With them, the PINs are
  checked first, then the copy gets a piece table of this phone's, and
  each further part is asked for (any order of picking is caught: each is
  checked against its length and hash), copied in to a temporary file
  (`.part`, at most 3 GB) and written through the piece layer into the
  shells, then deleted. The move then finishes as for one file (new PIN
  slots, the transfer slot erased, duress PINs cleared), and only then
  does the copy become the vault.
- **A failure or a kill on the receiver** leaves it as it was: no vault
  (the copy becomes one only at the end); the shells it took may hold
  random-looking bytes, and are emptied when taken again. Trying again
  from part 1 works.
- **Limits.** The main app briefly holds the `.move` copy (up to 3 GB) and
  one `.part` file (up to 3 GB) at once, so the phone needs that room
  free, and Settings shows the app that large meanwhile. Each part copy
  is a separate pick on both phones. A vault whose main file grew past
  the cap under an earlier version can't be moved this way (refused).
