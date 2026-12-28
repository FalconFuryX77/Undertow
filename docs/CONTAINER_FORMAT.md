# Vault Container Format

This describes the on-device storage format as implemented in
[`lib/vault/vault_container.dart`](../lib/vault/vault_container.dart) and
[`lib/vault/vault_index.dart`](../lib/vault/vault_index.dart). It is a
composition of standard primitives. Nothing here is a new cipher, but the
composition itself has not been externally reviewed.

The file layout is v1's with two additions in v3.4: a **hardware-cost
slot** in the header (§3, §4) and a **pending PIN slot** position in each
record (§3, §5). The **index format** is 2 (since v3.0): it no longer
records which vault is "real", and any vault can host a decoy. Format 1
indexes are migrated the first time they're opened (§6.1). How a container
written before v3.4 is upgraded: §4.1.

## 1. Goals

- Every byte on disk is ciphertext or random filler: no headers, magic numbers
  or version fields in the clear.
- Up to 4 independent vaults ("records") share one file. You can't tell how
  many are in use.
- No vault can tell, from its own data, whether it is someone's decoy: every
  vault follows the same rules (§8).
- The file size doesn't track how much is stored.
- Keys come from the user's secrets plus device hardware. No key is stored in
  the clear anywhere.
- Large files stream through without being loaded into memory.
- A crash at any point leaves the previous consistent state readable.

## 2. Primitives

| Purpose | Primitive | Parameters |
|---|---|---|
| Authenticated encryption | AES-256-GCM | 96-bit random nonce, 128-bit tag |
| Password stretching | Argon2id | 64 MiB, 3 passes, p=1 · 32-byte output |
| Device binding (since v3.4) | HMAC-SHA256 under a non-exportable Android Keystore key (`db1`), applied *n* times in a row (§4) | StrongBox if available and fast enough, else TEE; usable only while the phone is unlocked on Android 15+ |
| Device binding (before v3.4) | One HMAC-SHA256 under a non-exportable Android Keystore key (`db0`, StrongBox if available) | still read (§4.1) |
| Key derivation | HKDF-SHA256 | 32-byte output |
| Random filler | AES-256-GCM keystream under a throwaway random key | |
| PIN encoding | The bytes typed on the app's own keypad (printable ASCII) | |

`seal(key, plaintext, aad)` produces `nonce(12) ‖ ciphertext ‖ tag(16)`, a
28-byte overhead.

## 3. Layout

The file is a sequence of **64 KiB chunks**. Chunk 0 is the header; every
other chunk is either a data/index chunk or random filler.

```
Chunk 0 (header, 65536 bytes)
  0x0000  salt            32 bytes   random, fixed for the container's life
  0x0020  (random)        32 bytes
  0x0040  record 0      8192 bytes
  0x2040  record 1      8192 bytes
  0x4040  record 2      8192 bytes
  0x6040  record 3      8192 bytes
  0x8040  hardware-cost slot  92 bytes   seal(K_hw, [1, n (u32 BE), 0…], aad="sv/hw-slot")  (§4)
  0x809C  (random)      to end of chunk
  0x9000  transfer slot 2076 bytes   only in a copy made to move the vault (§8.4)
  0xA000  piece table A 4096 bytes   only in a vault spread over storage shells (§14)
  0xB000  piece table B 4096 bytes   the same, the other copy

Record r (8192 bytes, at 0x40 + r·8192)
  +0      PIN slot         60 bytes   seal(KEK_pin, VK, aad=[0x01, r])
  +64     Duress slot      60 bytes   seal(KEK_duress, 32 random bytes, aad=[0x02, r])   (§8.3; held VK before Stage 4d)
  +124    (random)          4 bytes
  +128    Pending PIN slot 60 bytes   a PIN slot being written (§5); random otherwise
  +188    (reserved)       68 bytes   random filler (see §12)
  +256    Superblock A   2076 bytes   seal(K_super, S, aad=[0x03, r, 0])
  +2332   Superblock B   2076 bytes   seal(K_super, S, aad=[0x03, r, 1])
  rest    random
```

Unused records and slots are random bytes, written when the container is
created, and they can't be told apart from used ones. The hardware-cost
slot opens only with this phone's hardware key, and says nothing about how
many vaults there are.

## 4. Keys

```
salt          = header[0:32]
A             = Argon2id("p:" ‖ PIN, salt, pin params)
chain(x, n)   = HMAC_db1( … HMAC_db1( HMAC_db1(x) ) … )     n times, each on the last output
K_hw          = HKDF( chain(salt ‖ "sv/hw-slot", 1), salt, info="sv/hw-slot" )
n             = from the hardware-cost slot (opened with K_hw)
KEK_pin       = HKDF( chain(A, n), salt, info="sv/pin-kek/2" )          (since v3.4)
KEK_pin_old   = HKDF( HMAC_db0(A), salt, info="sv/pin-kek" )            (before v3.4)
KEK_duress    = the same, from the duress PIN
VK            = 32 random bytes per vault (never stored in the clear)
K_super       = HKDF(VK, salt="sv/vault", info="superblock")
K_index       = HKDF(VK, salt="sv/vault", info="index")
K_file        = 32 random bytes per stored file, kept in the index
```

`PIN` is the bytes typed on the app's keypad. Each round of `chain` is one
HMAC-SHA256 operation inside the phone's Keystore hardware, on the previous
round's output, so the rounds can't run side by side, and the key can't
leave the phone, so they can't run anywhere else.

**The hardware cost `n`** is chosen once per container on the phone that
writes it: one round is timed, and `n = round(1 s / one round)`, never fewer
than 8 or more than 20,000. It is stored in the hardware-cost slot before
any PIN slot depends on it, and never changed afterwards (PIN slots written
under it would stop opening). On the test emulator one round cost about 4
to 7 ms (its Keystore is software), giving 146 to 240 rounds, 0.75 to 1.2
s. Phones with a TEE or StrongBox will differ; each sets its own `n`.

**Keys.** `db1` is HMAC-SHA256, purpose sign, never bound to user
authentication. StrongBox is asked for first; a StrongBox key whose single
operation takes over 250 ms is replaced by a TEE key at once, before
anything depends on it. On Android 15 and later it is made with
`setUnlockedDeviceRequired(true)`: it works only while the phone is
unlocked. It is not set on older versions, because Android's own
documentation lists bugs in Android 12 to 14 where removing the screen lock
deleted such keys, and losing `db1` loses every vault on the phone. `db0`
(made by every earlier version) is kept: PIN slots not yet rewritten, and
the rollback guard's state file, use it.

Before v3.4 the app normalised the PIN text (Unicode NFC) first. PINs now
come from the app's keypad, which types only printable ASCII, which NFC
never changes, so the bytes are the same and existing PINs open as before.
A passphrase set earlier with characters outside ASCII can't be typed on
the keypad.

### 4.1 Containers written before v3.4

They have no hardware-cost slot (random bytes there), and their PIN and
duress slots are under `KEK_pin_old`. Unlocking derives both keys from the
same Argon2id output and tries both (§5). When a PIN slot opens under the
old key, it is upgraded in place:

1. the container gets its hardware cost: `n` measured, the slot written and
   flushed;
2. the PIN slot is written again under `KEK_pin` (the two-step write of §5).

A crash at any point leaves a slot that opens: before step 1 completes
nothing has changed; after it, the old slot still opens under the old key
(tried at every unlock); during step 2, §5 applies. Each vault's PIN slot
is upgraded when its own PIN is typed (a decoy's when the decoy is opened
or its PIN changed); a duress slot only when the duress PIN is set again,
because typing it destroys the vault. Until then those slots open with one
fast hardware operation per guess, as before. A vault whose duress PIN was
set before v3.4 says so in one line, and suggests setting it again
(`duress.2` in its settings marks one set since).

A stop code set before v3.4 is a MAC under its `KEK_pin_old`; a wrong PIN
is checked against the upload queue with the tags of both keys.

## 5. Unlocking

Read `n` from the hardware-cost slot (one hardware HMAC), derive `A` once,
then `KEK_pin` (the whole chain) and `KEK_pin_old` (one more HMAC), and try
both against the PIN slot **and** the pending PIN slot of **all 4
records**. Everything is always tried, so timing doesn't reveal which
record matched or under which key. The first success yields `(r, VK)`;
then read both superblocks of record `r` and keep the valid one with the
higher generation. A slot that opened under `KEK_pin_old`, or only in the
pending position, is written again (§4.1).

The same keys are always tried against the **duress slots** of all 4
records too (§8.3), whether or not a PIN slot opened (since Stage 4d;
before, only when none did). A wrong PIN costs the same as a right one, a
decoy's or a duress PIN: one Argon2id, `n + 2` hardware HMACs, and the
AES-GCM attempts. (A container
with no hardware cost yet runs no chain until its first upgrade.)

**Writing a PIN slot** (setup, a PIN change, a decoy, a move, an upgrade)
never leaves a moment where neither the old nor the new slot is whole on
disk: the new slot is written to the record's pending position and
flushed, then over the PIN slot and flushed, then the pending position goes
back to random bytes. Before v3.4 the slot was overwritten in place, so a
write cut off half-way could leave a vault that no PIN opened.

## 6. Superblock and index

Superblock plaintext `S` (2048 bytes):
`len(2) ‖ JSON {"g": generation, "l": index byte length, "e": [[start, count], …]} ‖ zero pad`

The **index** is the vault's encrypted catalogue. It is JSON, stored across the
chunks listed in `e`, each sealed under `K_index` with:

```
aad = 0x04 ‖ generation (u64 BE) ‖ sequence (u32 BE) ‖ is_last (u8)
```

Binding the generation into the AAD means index chunks from an older commit
can't be spliced into a newer one.

Index JSON, format 2 (`"v": 2`). Every vault has exactly these fields:

| Field | Meaning |
|---|---|
| `c` | Ceiling: the vault writes only below this chunk… |
| `g` | …or at and above this one (space it grew itself; absent if none) |
| `s` | Spare records: records this vault may give to a decoy (§8.2) |
| `e` | Entries: item metadata, file key, chunk extents, byte length |
| `l` | Links: `{record, VK}` of the decoy this vault hosts (at most one) |
| `x` | Settings (backup configuration, recording key, …), optional |

### 6.1 Format 1

Format 1 (`"v": 1`, or no `v`) also had `t`: `true` for the real vault,
`false` for its decoy. That flag was the problem: with the decoy's PIN, a
forensic examiner could decrypt its index and read `t: false`, proof that a
real vault existed.

When a format 1 index is opened it is rewritten as format 2: the vault that
had `t: true` was set up alone and used the whole file, so it gets
`c` = the file's size in chunks, no `g`, and every other record as a spare;
a format 1 decoy keeps its ceiling and gets no spares (it can show only the
stand-in decoy, §8.2). The migration is a normal commit (§9).

## 7. File data

A file of `n` bytes uses `max(1, ⌈n / 65508⌉)` chunks. Chunk `i` holds
`seal(K_file, bytes[i·65508 : …], aad)`, padded with random filler to 64 KiB:

```
aad = 0x05 ‖ item id (UTF-8) ‖ 0x00 ‖ sequence (u32 BE) ‖ is_last (u8)
```

The item id, the position and the last-chunk flag are all authenticated, so
a reader detects any flipped bit, any chunk swapped in from another file,
reordering, or truncation, and refuses the file.

### 7.1 Released entries (Stage 4c)

The container can hold an item whose original is only in the backup: a
*released* entry. "Keep on this phone" makes them (off by default,
[SYNC_DESIGN.md](SYNC_DESIGN.md) §8.2); this section describes what the
index holds.

Such an entry has no `k`; `b` is still the original's length, and `x` lists
the chunks of a small copy kept in its place (empty if none was kept). It
adds `rl`:

| Field | Meaning |
|---|---|
| `m` | The backup manifest's id for this version (a keyed hash of its content) |
| `v` | The backup's version id |
| `mac` | HMAC-SHA256 of the whole original under the backup's identity key, hex |
| `s` | The original's length |
| `pk` | The kept copy's own file key (absent if none) |
| `pb` | The kept copy's length |
| `pt` | The kept copy's type, optional |

The kept copy's chunks are sealed like file data under `pk`, with type
byte `0x06` instead of `0x05`:

```
aad = 0x06 ‖ item id (UTF-8) ‖ 0x00 ‖ sequence (u32 BE) ‖ is_last (u8)
```

so a chunk of the kept copy can never be read as part of the original or of
any file, and the reverse. Releasing first reads the original and refuses
unless its length and its HMAC under the backup's identity key are the ones
given (the item may have changed since the backup was checked); then it
writes the kept copy, commits the index without the original's key, and
overwrites the original's chunks;
bringing it back writes the original under a new key and checks its length
and `mac` before the commit that makes the item whole, and overwrites the
kept copy only after it. A crash at any point leaves the item whole, or
released with its kept copy (§9). A released entry's `m` and `v` can be
pointed at another version of the backup with the same `mac` and `s` (one
commit; the kept copy is untouched): a rename makes a new version with the
same pieces, and the old one's manifest goes when the server is pruned.

The kept copy's chunks are in `x` so that every version's allocator, which
counts `x`, keeps them safe. What earlier versions do with a released entry
(the index `v` stays 2, so they open it): code from bd67138 (Stage 4c
groundwork) on sees a file whose key is missing, refuses to read it and
leaves it out of backups. Code before it (for example b0d3bff) takes an
entry without `k` for a note: it reads it as empty, and its next backup
sends it as an empty note, a new version of that file on the server (the
real one stays in the backup's history until pruned). There is no way to
stop older code from doing that; a vault with released entries must not be
opened by a version before bd67138.

## 8. Allocation (how vaults share the file without seeing each other)

Vaults form a **chain**: a vault set up alone, its decoy, the decoy's own
decoy, and so on (at most 4, one per record). Each vault knows the vaults
*below* it (it holds their keys in `l`) and nothing about the ones above.
Every vault follows the same rules, so none can tell where it sits.

- **Its space.** A vault writes only to chunks below its ceiling `c`, or at
  and above `g` (space it added by growing the file). A vault set up alone
  starts with `c` = the file's size, so its space is the whole file.
- **Direction.** A vault hosting a decoy allocates from the top of its space
  downward; any other vault from the bottom upward.
- **Protecting what's below.** A vault that's open knows every chunk of every
  vault below it and never touches them. Before it writes into the space of
  a vault below (under that vault's `c`, or above its `g`), it lowers that
  vault's ceiling (and clears its `g`) in that vault's index **first**, so a
  crash can never leave the lower vault free to overwrite the new data.
- **Keeping ceilings in step.** Each time a vault opens, and after each
  commit, it walks the chain below: each vault's ceiling becomes the lowest
  chunk used by any vault above it, kept inside the space of the vault
  directly above, and its `g` is cleared (the vault above knows those chunks
  now).
- **Taking back grown space.** When a vault below grew the file on its own,
  the space from its `g` to the end holds only its chunks and free ones (any
  vault above that wrote there would have cleared that `g` first). The vault
  that opens takes it into its own space by lowering its own `g`.
- **Growth.** When space runs out, the file grows by 256 MiB of random
  filler, and the vault that grew it sets `g` (if unset) to where it began.
  Where the phone or the storage pieces have less room than that, it grows
  by 128, 64, 32 or 16 MiB: the largest there is room for. A file whose size
  is not a whole number of 256 MiB steps beyond its first size says that the
  storage was nearly full at some time, not what was put in.

### 8.1 Hosting a decoy

Setting up a decoy first moves the host's files to the **top** of its space
(a vault without a decoy filled from the bottom). Each moved chunk is copied
to a free chunk; the old copies stay reserved until the host's index, now
pointing at the new copies, is committed, and are then overwritten. A crash
at any point leaves the host's committed index pointing at intact data.

The decoy gets the ceiling of the host's lowest chunk, a record, and the
host's remaining spare records as its own spares.

### 8.2 Records and nesting

`s` lists the records a vault may give away. A vault set up alone has the
other three; the decoy it hosts gets one of them and the remaining two as
its spares, and so on. A vault with no spare left (the fourth in a chain, or
a decoy migrated from format 1) can't host a real decoy; its Settings offer
the **stand-in** decoy, which accepts a PIN and shows the decoy controls but
opens nothing.

Removing a decoy removes everything below it: the PIN and duress slots of
every record the vault gave away are overwritten first, then the link is
committed away, then those records and every chunk the removed vaults used
are overwritten. A decoy that can't be read (damaged index or superblocks)
is removed the same way: its own decoys can't be seen, but their records
are among the ones given away.

### 8.3 Duress PIN

Since Stage 4d any vault may set a duress PIN; no decoy is needed. Its
duress slot holds 32 random bytes sealed under `KEK_duress`: only whether
it opens matters. When it opens at the lock screen, nothing is unlocked;
the app erases everything on the phone (§13). The container is not changed
by the unlock itself.

A duress PIN set before Stage 4d holds the vault's own key (`VK`) in its
slot: until then the duress PIN destroyed the vault that set it (its record,
then its index chunks) and opened its decoy in its place, with the
destroyed vault's space. That behaviour is gone; such a slot now opens the
same erase. It cannot be rewritten without the duress PIN, so the vault
says once that the meaning changed and asks for the duress PIN to be set
again (`duress.erase` in its settings marks a slot written since; the
notice, once read, sets `duress.notice`).

The duress PIN must differ from every PIN and duress PIN in the container
(checked the same way as PINs). It no longer goes with the decoy. Moving
the vault to another phone clears it, because the duress slot is bound to
the old phone's hardware like the PIN slots.

### 8.4 Transfer slot

Moving a vault to another phone or app copies the whole file. The copy (and
only the copy) carries a **transfer slot** at 0x9000 in chunk 0, inside its
random tail: `seal(K_transfer, JSON {v, vaults: [{r, k}, …]}, aad="sv/transfer")`
with `K_transfer = HKDF(code, salt, info="sv/transfer")` from a 16-byte
transfer code shown once. It lists the moved vault and every vault below it.
The new install opens the slot with the code, measures its own hardware
cost (the copy's hardware-cost slot was written with the old phone's key
and can't be read there), writes new PIN slots under its own hardware
binding, and overwrites the slot. New PINs there follow the minimum length
(8 digits).

## 9. Commits (crash safety)

Every change to a vault's index is copy-on-write:

1. Write the new index into freshly allocated chunks, then flush.
2. Write the superblock (generation + 1) into the *other* slot (A↔B), then flush.
3. Overwrite the old index chunks with random filler.

A crash before step 2 leaves the old superblock and index intact; the new
chunks are just unreferenced ciphertext. A crash during step 2 leaves one
valid superblock.

## 10. Deletion

1. Remove the entry from the index and commit.
2. Overwrite its chunks with random filler and drop `K_file` from memory.

Old index copies are also overwritten (§9 step 3), so no stale index still
holds the deleted file's key. On flash storage the overwrite is best effort;
the guarantee rests on the key being gone.

## 11. Limits and open items

- **Rollback** of the whole file to an older copy is detected by a separate
  state file (`thumbnails.idx`), not by the container itself: see the threat
  model. It holds four 32-byte slots, one per record, sealed together under
  a key bound to the phone. A slot in use is the vault's commit number XORed
  with the first 8 bytes of `HMAC(rollback key, "rb2/mask")`, then the first
  24 bytes of `HMAC(rollback key, "rb2/tag" ‖ number)`; an unused slot is
  random. Before v3.3 the number was stored as it is, so anyone able to use
  the phone's keystore could open the file and count the slots holding small
  numbers. Old slots are still read, and rewritten at the vault's next
  commit. Once an older copy has been noticed, the number stored is 1000
  ahead of the vault's own until the warning is put away in that vault,
  so every unlock until then notices it again.
- **Superblock extent list** is capped by its 2 KiB plaintext (roughly 100+
  extents). A very fragmented index fails to commit with `index too fragmented`.
  Index chunks are allocated contiguously where possible.
- **Layout tells with a decoy's PIN.** The index no longer names a role, but
  its numbers still say something to an examiner who has the decoy's PIN and
  decrypts its index: a ceiling below the file's end with nothing grown
  (space above that belongs to someone else), and fewer than three spare
  records (a vault set up alone has three; each level of decoy has one
  fewer). The gap also gives a size: the decoy's ceiling is the lowest
  chunk the vault above it uses (§8), and that vault's files were moved to
  the top of the file when the decoy was set up (§8.1), so the file's size
  minus the ceiling is roughly how much the hidden vault holds (more, if it
  has deleted files since, or grown the file). Hiding these would mean
  giving up the safety rules that keep vaults from overwriting each other;
  we chose safety.
- **Versioning:** the format version lives only inside encrypted structures
  (`v` in the index). A future format must be detectable by trial decryption.

## 12. History: the removed gesture slot

An earlier version stored a second slot at record offset +64 (156 bytes):
a blob sealed under a key derived from a motion gesture, which a
biometric-bound Android Keystore key (`k0`–`k3`) then unwrapped into VK.
Gesture and fingerprint unlock were removed; unlock is PIN-only.

Bytes +64 to +123 now hold the duress slot, and +128 to +187 the pending
PIN slot (since v3.4). A blob left there by the gesture
version can't open as a duress slot (different key and associated data), so
it reads as an unused slot, and the app deletes the `k0`–`k3` keystore keys
on startup, so the blob can no longer be opened by anyone.

## 13. After an erase (Stage 4d)

The eraser (`Eraser.kt`) deletes every keystore key the app holds first
(`db0`, `db1`, `rc0`, the legacy ones, flutter_secure_storage's): every PIN
slot and the hardware-cost slot need `db1` or `db0` (§4), so from that
moment no PIN opens anything, on any phone. Then it overwrites the
container in place with random bytes (an AES-CTR keystream under a
throwaway key) and **keeps it at the same size**, so the app still finds a
container; then every folder the app can write to is emptied **by rule**
(each file overwritten, then deleted), keeping only what is listed below,
so a file no version names is erased too; then background work is
cancelled and pruned. An erase ordered from another phone (Stage 4d)
does the same, with one more file: before the flag, `no_backup/tr`, sealed
under a keystore key of its own, `rc2`, which the key step and the sweep
keep, so that a receipt can be signed and sent after everything else is
gone (see SYNC_DESIGN.md §10, "The phone's side"); then both go. A flag written
before anything is destroyed says which step was last done; an interrupted
erase is finished at the next start (before Flutter runs) or by the upload
job, and every step is safe to repeat.

The app tells the three states apart without storing anything for it: no
container (never set up, or data cleared: setup), a container and its keys
(set up: the cover, whose hidden entrance leads to the PIN screen), a
container without the keys (erased: the cover only; the hidden entrance
does nothing and setup is not offered). A random file of the container's
size reads as a container written before v3.4 whose PINs are all wrong
(the hardware-cost slot doesn't open), so even a build that ignored the
state would only ever say "wrong PIN". Clearing the app's data or
reinstalling removes the file: the app starts at setup.

Overwriting in place is a second layer only: flash storage and its file
system may write the new bytes to other blocks and keep the old ones for a
while. What protects is that the keys are gone, for everything that was
sealed; for the two kinds of file that were never sealed (exports made
before v3.4 into the app's own folders, and file-picker copies left by a
killed import), only the overwrite and the deletion reach them.

What the app can have on the phone, by version, and what an erase does
with it (checked on the emulator with `tool/erase_kill_test.sh` and
`integration_test/erase_device_test.dart`, which drop a file nobody names
into every folder and find it gone):

| Where | What | Versions | After an erase |
|---|---|---|---|
| `files/thumbnails.cache` | the container | all | overwritten, kept at its size |
| Storage shells (other apps, Stage 4e) | parts of the container and its parity (SHELLS_DESIGN.md) | Stage 4e | every installed shell signed with the app's key: overwritten in place, kept at its size (step SHELLS); the apps stay installed |
| `files/thumbnails.cache.tmp` | a container being made | all | erased |
| `files/thumbnails.cache.move` | a vault being moved in: its transfer code opens it without this phone's keys | since moving vaults in | erased (missed by the first Stage 4d build, which erased a list of names) |
| `files/thumbnails.idx`, `.tmp` | rollback state, sealed under `db0` | since rollback detection | erased |
| `files/profileInstalled` | Android's profile installer marker | all | erased; Android writes it again at the next start, as on any install |
| `no_backup/media_cache` | waiting recordings, photos, videos | since the hidden recorder | erased |
| `no_backup/pv` | preview staging | since v3.0 | erased |
| `no_backup/rc` | the upload queue and its login | since v3.1 | erased |
| `no_backup/androidx.work.workdb*` | WorkManager's database (open while the app runs) | since v3.1 | kept, emptied: every job cancelled and pruned (on the emulator: no job and no name left) |
| `no_backup/tc` | the eraser's own flag | Stage 4d | removed last |
| `no_backup/tr` | after an erase by an order only: what the receipt needs (server, pins, the order-only login, account, device, order id, receipt seed, the last moment to try), sealed under `rc2` | Stage 4d | kept by the sweep; overwritten and deleted once the receipt is sent, refused, or its window is over |
| `cache/` | file-picker copies; engine caches | all | erased |
| `code_cache/` | the Android runtime's | all | not touched: the app writes nothing there (empty on the emulator) |
| `app_flutter/` | Flutter's documents folder: decrypted exports fell back to it before v3.4; engine assets in debug builds | exports v3.0 to v3.3 | erased, but the engine's assets |
| `shared_prefs/` | flutter_secure_storage: the lock screen's counters and settings, and their key | since v3.0 | erased; the plugin writes its key file again at the next start, as on any install |
| `databases/` | nothing the app writes | — | erased |
| `Android/data/<app>/files/Download` (shared storage) | decrypted exports | v3.0 to v3.3 | erased (missed by the first Stage 4d build) |
| `Android/data/<app>/cache` | nothing the app writes | — | erased |
| Exports since v3.4 | decrypted copies in folders the user chose | since v3.4 | out of reach; the vault's list of them goes with the vault |
| `Movies/Clips` (before Stage 5: `Movies/Video Trimmer`) | the cover's own trimmed clips | all | not touched: the cover's work, not the vault's |
| The keystore | `db0`, `db1`, `rc0`, `k0`–`k3`, flutter_secure_storage's key | | deleted |
| The keystore | `rc2`, the waiting receipt's key (an erase by an order only) | Stage 4d | kept by the key step; deleted with `no_backup/tr` |
| The notification channel "Background tasks" | the recorder's, and that of a restore from the backup | since the hidden recorder | stays (a system setting the app can delete but would make again at the next arming or restore; not deleted) |

**A container with no keys that the app did not erase** reads as erased.
That happens if the phone's keystore loses the app's keys (Android's own
documentation lists bugs on Android 12 to 14 where removing the screen
lock deleted some keys; a factory reset; a tool that copies app data to a
new phone without its keystore). Moving a vault in cannot cause it: the
copy becomes the container only after this phone's keys are made. The
owner then sees the cover with a hidden entrance that does nothing. The
vault on the phone could not be opened anyway (the keys are gone); the
backup can still be restored: clear the app's data (or reinstall), and
restore at setup with the recovery code. Nothing in the app says this, on
purpose: an erased phone must not differ from it.

## 14. Storage shells (Stage 4e)

A vault larger than the main piece is spread over other apps (shells),
with dual parity: see [SHELLS_DESIGN.md](SHELLS_DESIGN.md). The container
format above is unchanged: its bytes are cut into pieces underneath it, and
a piece table in chunk 0 (0xA000 and 0xB000) says where each is. Without
shells both table slots are random bytes and the file is the whole
container, as before. The main file never grows past 3 GB of data (3 GB
plus chunk 0); a vault that needs more asks for shells. Versions before
Stage 4e can't open a vault spread over shells (they read only the main
file).
