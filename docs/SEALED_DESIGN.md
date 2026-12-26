# Sealed mode — design

**Status:** built (Stage 6), steps 1 to 5 of §7; where the build differs
from the design below, §10 says so. The design text is kept as it was
agreed. Where it says what the code did before this stage, it was read in
this branch (`stage-6-sealed`) and the file and function are named;
anything not read is marked *assumed* (§10 says which of those were
checked since).
Related: [SYNC_DESIGN.md](SYNC_DESIGN.md), [CONTAINER_FORMAT.md](CONTAINER_FORMAT.md),
[THREAT_MODEL.md](THREAT_MODEL.md).

## 0. The goal, and the design in ten lines

A hacked or seized phone must not be able to open the archive, because the
key that opens it is not on the phone.

1. A **reader** program on a computer (Dart, in `packages/sync_core`) makes an X25519 key pair; the private half never leaves that computer.
2. The reader joins the vault's backup account as one more device, with the recovery code, and publishes its public key in the backup log, signed with the recovery code's key.
3. The phone checks that signature against the recovery public key it already keeps (Stage 4d), shows the key's fingerprint, and the owner confirms it on the phone.
4. From then on every piece and every file's details (title, type, dates, tags) are sealed to the reader's public key; the phone keeps only what it needs to name, resume, check and prune uploads.
5. Sealing is deterministic (same content, same bytes), so resuming, deduplication and the junk checks keep working.
6. Turning it on for a vault that already has a backup means "Start over" on a new account: everything is uploaded again, sealed, and the old account is closed.
7. Once the server is shown to hold an item (the existing "keep on this phone" checks), the phone drops it: by default nothing readable is left, not even its title or thumbnail.
8. The phone can no longer fetch such an item back; the reader opens the archive on the computer and can export files to bring back.
9. What a seized phone still gives up: what had not yet reached the server, favourites, notes, what was opened while the attacker watched, and the backup's shape (counts, sizes, dates).
10. The server sees what it sees today, plus one more device (the reader) and its downloads.

## 1. Who holds the private key

**Recommendation: a reader command-line program on a computer**, in
`packages/sync_core` (a new `bin/reader.dart` and `lib/src/sealed.dart`,
`lib/src/reader_state.dart`), not a separate package.

Why it fits the code (verified by reading):

- `packages/sync_core` is pure Dart (`pubspec.yaml`: only `cryptography` and
  `http`), so the same sealing code runs on the phone and on a computer.
- A PC-side restore already exists: `bin/sync_cli.dart` has `recover`
  (`recoverAccess` in `lib/src/setup.dart`: registers a new device from the
  recovery code and unwraps the sync root key, SRK, from the escrow) and
  `restore` (`SyncEngine.restoreAll`), and `tool/sync_phone_test.sh` already
  restores a phone's backup on the PC from the recovery code and compares
  SHA-256s. The reader is that path plus a private key.
- The reader needs the SRK too (to read the log and the outer manifests,
  and to check piece names). `recoverAccess` gives it exactly that.

What must change for it: `sync_cli.dart` says it is "NOT for real secrets"
and keeps its state as plain JSON. The reader keeps its state encrypted
(§4.6) and is a separate program, so the test tool stays as it is.

Rejected:

- *A second phone with a "reader" mode.* More app and screen work, and a
  phone is the thing that gets seized. Possible later on the same package.
- *A hardware token (YubiKey and the like).* New dependency and driver work
  on three desktop systems; X25519 decryption on tokens is not universal.
- *Derive the reader key from the recovery code.* One paper secret would be
  simpler, but the recovery code is typed into the phone (restore, revoke,
  "free up space", "remove now", Start over). A phone watched at that moment
  would give up the whole archive, which is what sealed mode exists to
  prevent. So the reader key is separate and has its own paper copy (§4.6).
- *The server holds it.* Defeats the purpose.

## 2. What stays viewable on the phone, and for how long

Tied to the existing "Keep on this phone" setting (`lib/sync/keep_less.dart`,
`KeepSettings`, `KeepMode`; the release pass is `VaultSync._keepLess` in
`lib/sync/vault_sync.dart`). No parallel setting.

**An item stays fully readable on the phone until the server is shown to
hold it**, by the same checks as today: an online backup with the full
login, then `SyncEngine.verifyForRelease` (journal says committed, the log
passes the rollback check and has exactly this version current, the
manifest matches a fresh plan of the content, the server reports for every
piece the digest this phone would seal, random pieces downloaded and
compared), then the container's own check in `VaultSession.release`. Then it
is released under the setting:

| Setting | Today | In sealed mode |
|---|---|---|
| `everything` | nothing released (default) | **not offered**: it would keep everything readable and make sealed mode pointless |
| `recent` | items newer than 30 days stay | kept as is, with the days choosable (1, 7, 30) |
| `previewsOnly` | release, keep a small preview | kept as is ("keep a small preview"); says plainly that a preview is a readable copy |
| new: `nothing` | — | **default in sealed mode**: release with no kept copy (`preview: null`, which `VaultSession.release` already accepts: `KeptCopy? preview`), and clear what the index and journal still say about the item (below) |

What changes in eligibility (`KeepSettings.eligible`) when sealed:

- Any **file** may be released, of any size and kind: documents and PDFs
  too, not only photos, videos and recordings of 1 MB or more. Only media
  get a preview under `previewsOnly`; other files get none.
- **Favourites stay readable** (as today). They are the owner's way to keep
  something on the phone on purpose. Shown as such.
- **Notes stay readable** in this build. A note's text lives inside the
  index item (`VaultItem.content`, backed up through a `MemorySyncSource` in
  `VaultSync._run`), not in file chunks, so releasing it needs new container
  work. Said plainly in the vault: "Notes are not sealed."
- Items "fetched back within 7 days" no longer exist in sealed mode (nothing
  can be fetched back), so that rule falls away.

**What a released sealed item leaves on the phone** with `nothing`: an index
entry with no file key (format of CONTAINER_FORMAT §7.1, unchanged), its
`rl` proof (manifest id, version, MAC, size), its creation date and type.
The title, tags and thumbnail are cleared in the index item
(`upsertItem` with a neutral title, no tags, `thumbnailBase64: null`) and
the item's `meta` in the sync journal (`jobs[id].meta`, kept in the vault's
extras by `VaultJournalStore`) is replaced by `{"sealed": true}`. Without
that second step the journal would keep every title for good: today it
stores `_metaFor(entry)` for every item it ever backed up. The vault list
shows one row, "N items sealed, last on <date>", not one row per item.
*Assumed, to check in build step 4:* that `upsertItem` accepts an entry with
no file key, and that no other extras key (exports list, search history)
holds per-item titles.

Because the phone can't rebuild a sealed item's details, release steps 2
and 3 of `_keepLess` (metadata-only versions for renamed released items,
and fetching back released favourites) are skipped for sealed items, and
step 1 (another phone changed or deleted it) raises the `changed` alarm
without fetching back.

## 3. How it fits with the rest

**Decoys.** Each vault has its own account, keys and settings (SYNC_DESIGN
§11), so sealed mode is per vault, set inside that vault (`sync.sealed` in
its extras). Default: the decoy is not sealed, so it can show believable
content. Nothing about the real vault's sealed mode is visible from the
decoy. A tell, stated: someone who forces the *real* vault open sees the
"N items sealed" row and learns that an archive exists elsewhere.

**Duress PIN and remote erase.** Unchanged. Both erase the phone
(`Eraser.kt`); what was sealed and confirmed was already gone from the
phone and stays safe on the server. They fit well: sealed mode is what
makes erasing the phone cost the owner little.

**Recovery code.** Still does what it does today (register and revoke
devices, unwrap the SRK from the escrow, sign erase orders, free up space).
New: it signs the reader-key announcement (on the computer, §4.4). It does
**not** open the sealed archive: the SRK alone opens nothing sealed.

**Restore to a new phone.** The new phone restores with the recovery code as
today (`VaultSync.recoverInto`). It reads the reader-key announcement from
the log, checks it against the recovery public key from the code just
typed, and asks the owner to confirm the fingerprint; then it continues in
sealed mode. It restores only what it can read: files from before sealed
mode (none, after Start over) and nothing sealed. Sealed files are counted
("N sealed items are in the backup; open them with the reader") and
skipped by `_restore`, `restoreMissing`, `restoreVersion` and Version
history. To bring items back onto a phone: export them with the reader
(`reader get`) and import them into the vault like any file. The import
uploads nothing new: same content, same piece names, same sealed bytes.

**Revoke.** Unchanged. The reader is a device of the account, so it appears
in the device list and in the Stage 4d "other phones" prompt. It is labelled
"Reader (computer)" there (a device that published a reader key), so the
owner doesn't revoke it by mistake. Revoking it only stops it from
downloading; `reader join` with the recovery code registers it again.

**Upload while locked.** Unchanged on the Kotlin side. The locked queue is
fed by the same engine through `QueueSyncApi` (`lib/sync/outbox.dart`), so
what it holds is sealed to the reader while the vault is open, and
`Outbox.kt` sends bytes it can't read either way.

**Recordings made while locked.** Unchanged: while staged they are sealed to
the vault's own P-256 recording key (`RecordingFormat`, `SegmentWriter` in
`RecordingFormat.kt`; key pair kept in the vault's extras under `rec.key`
by `RecordingKeys` in `lib/recorder/vault_recorder.dart`), imported at the
next unlock, then backed up sealed and released like anything else. So a
staged recording can be read by whoever gets the vault's PIN before it is
uploaded. Sealing recordings straight to the reader was rejected for now:
the recorder is Kotlin, Android offers X25519 only from Android 13 and the
app runs from Android 7; and a reader key on P-256 would need a new
dependency on the computer, because the pure-Dart `Ecdh.p256` in
`package:cryptography` is not implemented (read in the pub cache, version
2.7.0, `lib/src/dart/ecdh.dart`: "throws UnimplementedError"; the lock file
pins 2.9.0, assumed the same). It would also need a new upload path for
files the vault can't read.

**Storage shells.** Nothing in sealed mode depends on where the container
keeps its chunks; it uses only `release`, `upsertItem`, `entries` and the
released-entry format, which stay the same. Sealed mode makes the vault
smaller, so fewer shells are needed. Duress and the stop code must still
wipe every shell; that is the shells' work, not this one's.

**Start over and Disconnect.** Today both are refused while any item is
released (`ReleasedItemsException` in `startOver` and `disconnect`),
because they need the originals back first. Sealed items can't come back
to the phone, so:

- *Disconnect* gets its own path in sealed mode: allowed after a warning
  that the sealed items then exist only on the server and on the reader; the
  placeholders are removed from the vault without sending deletions.
- *Start over* stays refused while sealed items exist. This means the
  recovery code can't be changed from the phone once items are sealed (§6).

## 4. Cryptography

Everything below uses primitives already in `packages/sync_core/lib/src/crypto.dart`:
`seal` / `open` (AES-256-GCM, `nonce(12) ‖ ciphertext ‖ tag(16)`, caller
may pass the nonce), `hkdf` (HKDF-SHA256, 32 bytes, optional salt),
`hmacSha256`, `sha256`; plus from `package:cryptography` (already a
dependency): `X25519` (new use; nothing in the code uses it yet),
`Ed25519` (used by `RecoveryKeys` in `keys.dart` and `EraseOrder` in
`orders.dart`), `DartArgon2id` (used by `CryptoPrimitives.argon2id` in
`lib/vault/crypto_primitives.dart`). **No new dependency.**

### 4.1 Keys

| Key | Type | Where |
|---|---|---|
| Reader key `R` | X25519 key pair; `R_pub` 32 bytes | Private half only in the reader's state file and on paper (the "reader code") |
| SRK and its keys (`SyncKeys.derive`) | as today | Phone (vault index), escrow, and now the reader |
| `K_mask` (new) | `hkdf(SRK, 'sync/sealed-mask/e<epoch>')` | Derived wherever SRK is |
| Recovery signing key | Ed25519 from the recovery code (`RecoveryKeys.fromSecret`) | Never stored; typed into the reader at `join`/`off` |

What the phone still holds in sealed mode, and why: `K_id` (piece names and
the whole-file MAC), `K_cdc` (piece boundaries), `K_nonce` (deterministic
sealing), `K_log` (the change log: chains, rollback checks, conflicts,
pruning) and `K_manifest` (the outer manifest: piece lists for pruning and
release checks). None of these opens content. `K_piece` is no longer used
for new content.

Fingerprint shown on both sides: the first 10 bytes of
`sha256("undertow/reader-fp/v1" ‖ R_pub)`, as five groups of four hex
digits.

### 4.2 A sealed piece

Same plaintext layout and padding as `PieceCodec.seal`
(`codec(1)=0 ‖ length(4) ‖ data ‖ zeros`), but the data is padded to
`pieceBucket(len + 32) − 32`, so the 32 extra bytes below come out of the
padding and **every sealed piece has one of the same 21 sizes as
non-sealed pieces**: sizes don't show that the account is sealed. So that
the largest piece doesn't grow past 1 MiB, a sealed engine creates its
chunker with `maxSize` 1 MiB − 32 bytes (`Chunker.keyed` already takes
`maxSize`; the boundaries change, which is harmless because sealed mode
starts on a new SRK anyway, §5).

```
aad    = "spiece:" ‖ id                        (today: "piece:" ‖ id)
d      = sha256(inner)
n      = hmacSha256(K_nonce, aad ‖ d)[0:12]                      as PieceCodec._sealInner
e_sk   = hmacSha256(K_nonce, "undertow/sealed-eph/v1" ‖ aad ‖ d) 32 bytes, X25519 clamps it
e_pub  = X25519 public key of e_sk
z      = X25519(e_sk, R_pub)                   refuse if all zero
k      = hkdf(z, "undertow/sealed/v1 piece", salt: e_pub ‖ R_pub)
mask   = hmacSha256(K_mask, "undertow/sealed-mask/v1" ‖ n)       32 bytes
piece  = n ‖ (e_pub XOR mask) ‖ AES-GCM(k, n, inner, aad) ‖ tag
```

This is the recorder's construction (ephemeral key, ECDH with the owner's
public key, HKDF; `RecordingFormat.fileKey`) on X25519, made deterministic:
the ephemeral key comes from the content, so sealing the same bytes again
gives the same piece. That keeps resuming after a restart, deduplication
and the digest checks of SYNC_DESIGN §8 working. The phone can rebuild
`e_sk` only from the plaintext, so it can open a piece only if it already
has what is inside. The mask hides `e_pub`, which would otherwise be
recognisable (a Curve25519 point, not random bytes); the reader has SRK
and removes it.

**Version.** There is no version byte in the clear, as in the container
(CONTAINER_FORMAT §1 and §11): a clear byte would tell the server which
pieces are sealed. The version is in the domain strings (`v1`) and the
`codec` byte inside the encryption; a later format gets new strings and is
found by trial decryption. The reader tries sealed v1, then the non-sealed
`PieceCodec.open`, so it reads mixed archives.

Reading (reader only): `n` = first 12 bytes; `e_pub` = next 32 XOR `mask`;
`z = X25519(R_priv, e_pub)`; `k` as above; `open(k, …, aad)`; then the
existing name check (`idFor(plain) == id`, with `K_id`) and, per file, the
existing whole-file MAC check in `SyncEngine.contentOf`.

### 4.3 A sealed manifest

The manifest stays one piece sealed under `K_manifest` (as today, by
`PieceCodec.seal(..., manifest: true)`), so the phone can still read the
piece list, size and MAC. What it says about the file moves into a box
sealed to the reader:

```json
{ "file": "...", "version": "...", "parent": "...",
  "meta": {"sealed": 1},
  "sm": "<base64 of the sealed details>",
  "size": 123, "mac": "...", "pieces": [["<id>", 262144], ...] }
```

`sm` is built like a piece (§4.2) with `aad = "smeta:" ‖ file ‖ ":" ‖ version`
and the HKDF label `"undertow/sealed/v1 meta"`; its plaintext is
`0x01 ‖ length(4) ‖ JSON(meta) ‖ zeros` to `padme`, at least 512 bytes. The
whole manifest is still padded to its 4 KiB bucket, so details of any
length up to that don't change its size. Deterministic, like everything
else, so `_verifyStored` can compare the manifest's digest.

Manifest parts of very large files (`Manifest.parts`) hold only piece ids
and lengths, and stay under `K_manifest`.

An older engine reads such a manifest (it ignores `sm`), finds no `kind`
in `meta` and fails to open the pieces: the file is listed as not restored.
It never mistakes it for something else.

### 4.4 The reader-key announcement

A record in the change log, like the Stage 4d receipt key
(`LogOp.receiptKey`, `SyncEngine.publishReceiptKey`, `receiptKeys`), so it
is sealed under `K_log` and ordered by the reader device's own chain:

```
op   = {"t": "rd", "f": "~reader-key", "v": hex(body)}
body = version(1)=0x01 ‖ on(1) ‖ R_pub(32, zeros when off) ‖ issued (u64 seconds, UTC) ‖ signature(64)
signature = Ed25519 with the recovery signing key over
            "undertow/reader-key/v1" ‖ account(16) ‖ body[0:42]
```

The phone accepts the newest announcement (by `issued`) whose signature
checks against the recovery public key it keeps (`rpk` in the vault's
backup settings, written by `connect`, `recoverInto` and
`captureRecoveryKey`), names this account, and is not dated in the future
by more than a day. It never acts on one silently: a new key, or "off",
shows the fingerprint and waits for the owner's confirmation inside the
vault. Engines before this change skip the record (they act only on
`put`, `del` and `rk`, read in `_replay` and `receiptKeys`; to be proved
with `tool/old_engine_reads_new_log.sh`, §7 step 2).

### 4.5 What the server sees

The same API, no new endpoint. Pieces and manifests of the same sizes as
before (§4.2), random-looking bytes, under names it can't compute. New: one
more registered device (the reader), its logins, the times and network
address it connects from, its one log record per `join` or `off`, and its
downloads when the archive is read (when, from where, how much). A server
operator who reads the reader's traffic learns when the archive is opened.
Running the reader through Tor hides where from; nothing hides when.

### 4.6 The reader's state file

```
file = version(1)=0x01 ‖ salt(16) ‖ m (u32 KiB) ‖ t (u32) ‖ seal(K, JSON, aad = "undertow/reader-state/v1")
K    = DartArgon2id(passphrase, salt, memory m = 64 MiB, iterations t = 3, parallelism 1)
JSON = { "reader": hex(R_priv), "server": "...", "identity": SyncIdentity.toJson() }
```

The private key is also shown once at `init` as the **reader code** (64 hex
digits in groups, like the recovery code, `formatRecoverySecret`), to write
on paper. `reader init --from-code` rebuilds the state file from it.
Losing both the file and the paper loses the sealed archive for good:
nothing else can open it. The recovery code can't.

## 5. Turning it on, and off

**On (a vault that already has a backup):**

1. On the computer: `reader init` (key pair, passphrase, reader code on paper).
2. `reader join --server URL#pin=… --code <recovery code>`: registers the
   reader as a device of the account (`findAccounts`, `recoverAccess`) and
   appends the signed announcement (§4.4).
3. In the vault, at the next online backup: "A reader key was published for
   this backup. Fingerprint 3f9a-…. Seal this vault to it?" with what it
   means (§6) and the fingerprint to compare with the computer's.
4. Confirming starts **Start over on a new account** in sealed mode: a new
   SRK, device key and recovery code (shown and confirmed, as today), every
   item uploaded sealed, the new backup checked complete, the old account
   closed (`VaultSync.startOver`). The reader key carries over: it is
   already confirmed.
5. `reader join` again with the **new** recovery code. The phone sees the
   same key and asks nothing.
6. Releasing starts after the next confirmed backups, per §2.

**Why Start over is required, not optional.** Piece names are
`HMAC(K_id, content)` and don't change with sealed mode. Everything already
on the server under those names is sealed under `K_piece`, which the phone
holds, and the server never overwrites a piece a full login stored
(SYNC_DESIGN §7, `Replace-Digest` only for upload-only pieces). Sealing in
place would therefore leave most content readable with the phone's keys,
silently. A new SRK gives new names. Start over also replaces the recovery
code and closes the old account. What the server did with the old
account's data is up to the server, as today (THREAT_MODEL A5).

A vault with no backup yet: connect, then the same steps; Start over is
then cheap.

**Off.** Only from the reader: `reader off --code <recovery code>` appends
an announcement with `on = 0`; the phone asks the owner to confirm. There is
no switch on the phone, so someone holding the phone and its PIN can't
quietly make future captures readable, and the recovery code is never typed
into the phone for it. What off means, honestly: items from then on are
backed up readable by the phone's keys again, like before. Nothing sealed
becomes readable on the phone; it stays openable only with the reader. The
reader reads both kinds.

## 6. What an attacker with the unlocked phone still gets, and every other limit

**With the phone and the vault's PIN (or a hack that reads the open vault):**

- Everything still on the phone: items not yet shown to be on the server
  (just captured, made offline, originals waiting for Wi-Fi, a backup
  stopped by an alarm), favourites, notes, what the keep setting keeps
  (recent days, previews), and recordings staged while locked.
- Everything opened or captured while they watch, and everything captured
  after, as long as they hold the phone.
- The shape of the backup: from the log (`K_log`), when each file was saved,
  changed or deleted and by which device; from the outer manifests, each
  file's size and pieces; from the vault, the number of sealed items, their
  dates, types and sizes, and the reader key's fingerprint and the server
  address.
- **Confirmation of known content.** With `K_id`, `K_nonce` and the server
  (the device's login until revoked, or the queue's upload-only login, which
  may ask which pieces are missing) they can test whether a file they
  already have is in the archive. Short notes and other low-entropy items
  can be guessed the same way. Removing this would cost deduplication and
  resumable sealing; not in this design.
- **Deleting the archive**, if the server is not in append-only mode: a
  device login may delete pieces (`POST /v1/pieces/delete`, refused only in
  append-only mode, `server/app/main.py`). Sealed mode should be used with
  append-only mode; the setup text says so.
- Publishing a new reader key needs the recovery code. If they also have
  the recovery code (watched while typed), they can announce their own key;
  the phone still asks the owner, but on a phone they control that question
  is theirs to answer. That only reaches what is captured afterwards.

**They don't get:** the content, titles, tags or thumbnails of anything
released before they got the phone, from the phone or from the server.

**Other limits:**

- **The reader key is a single point.** Lose the state file and the paper
  code and the sealed archive is gone. A compromised reader computer gives
  up everything sealed. Use a computer that stays in a safe place, with
  full-disk encryption.
- **The phone can't open sealed items**, ever: no Fetch, no restore, no
  Version history of their details. A new phone after a loss shows none of
  them until the owner exports from the reader and imports.
- **If the server loses data**, a sealed item released with `nothing` is
  lost: the release check is a spot check of what the server held then
  (SYNC_DESIGN §8.2). Today a preview at least stays on the phone; with the
  default it doesn't. The server's own backups matter more.
- **The recovery code can't be replaced from the phone once items are
  sealed**, because Start over is refused while released items exist. After
  a seizure: revoke the phone (it never held a content key), but a code that
  was seen stays valid. A reader-side "move to a new account", or a server
  call that replaces the recovery key, would fix this; neither is in this
  design.
- **Every phone of the account must run the sealed version.** An older one
  would upload readable pieces and raise junk alarms on the new one.
- **Notes and favourites stay readable** (§2).
- **Staged recordings** are readable with the PIN until imported and sent.
- The server can tell that a reader device exists and when it reads.
- Not reviewed by anyone outside. Deterministic X25519 ephemerals are a
  known pattern but not a standard one; the review brief should name it.

## 7. Build plan

About two days for one engineer, in this order. Each step lands with its
tests; "fails without" names the test that must be shown failing with the
fix taken out. Device tests run on the emulator only (`tool/phone_guard.sh`
as in the other scripts), never on the owner's phone, since `flutter test`
reinstalls the app.

**Step 1 — the sealed format** (half a day)
Files: `packages/sync_core/lib/src/sealed.dart` (new: `ReaderKey` with
generation, fingerprint, announcement sign/verify; `SealedCodec` with
`seal`, `open` for the reader, `sealMeta`/`openMeta`), `keys.dart`
(`K_mask` in `SyncKeys`), `piece.dart` (padding helper for §4.2),
`sync_core.dart` (exports).
Tests (`test/sealed_test.dart`): fixed-input vectors for a piece, a meta box
and an announcement; sealing twice gives the same bytes; sealed size equals
one of the 21 non-sealed sizes for 50 lengths across every bucket, none over 1 MiB; the reader opens; a
codec with every phone key but no reader key can't open a sealed piece
(`IntegrityException`); a piece box doesn't open as a meta box and the
reverse; one flipped bit anywhere is refused; an all-zero shared secret is
refused; an announcement signed with another key, for another account, or
with a changed byte is refused.
Fails without: "phone keys can't open" (if `seal` falls back to `K_piece`);
"same bytes twice" (if the ephemeral key is random).

**Step 2 — the engine** (half a day)
Files: `engine.dart` (`SyncEngine.create(sealTo:)` for the phone,
`SyncEngine.reader(...)` for the reader; manifests with `sm`;
`_verifyStored`, `checkStored` and `verifyForRelease` step 6 compare
digests instead of opening when sealed, and accept no "legacy" digest when
sealed; `commitMetaOnly` refuses for sealed files; `publishReaderKey`,
`readerKeys` like the receipt-key pair), `log.dart` (`LogOp.readerKey`).
Tests: `test/unit_test.dart` additions; `test/e2e_test.dart` against the
real server: a sealed backup, the phone engine refuses to restore it, the
reader engine restores it byte for byte with the MAC checked, a mixed
archive (half before, half after) reads in full on the reader; resume after
a cut mid-piece sends no piece twice; `tool/old_engine_reads_new_log.sh`
with a fixture holding an `rd` record (new
`test/old_engine_reads_reader_key_test.dart`).
Fails without: a server pre-seeded (full login) with a non-sealed piece
under a name the sealed backup uses must make that file
`UntrustedPieceException`, not "backed up" (fails if legacy digests are
still accepted when sealed).

**Step 3 — the reader program** (half a day)
Files: `bin/reader.dart` (new: `init [--from-code]`, `join`, `list`,
`get OUT_DIR [--as-of DATE]`, `off`), `lib/src/reader_state.dart` (new,
§4.6).
Tests: `test/reader_state_test.dart` (wrong passphrase refused, a flipped
byte refused, `--from-code` gives the same key); `test/live_server_test.dart`
additions (`join` registers a device and publishes a key that verifies;
`off`); `tool/sealed_reader_test.sh` (new, PC only, in the style of
`tool/with_server_test.sh`: start the local server, back up a folder with a
sealed engine, `reader get`, compare SHA-256s, and check that
`sync_cli restore` with the same account's SRK restores nothing sealed).
Fails without: the state file test that the private key does not appear in
the file's bytes.

**Step 4 — the app** (half a day)
Files: `lib/sync/vault_sync.dart` (`sync.sealed` in extras; `_engine`
passes `sealTo`; reading announcements at each online backup and raising a
"confirm reader key" notice; Start over in sealed mode; `_keepLess` sealed
branch: `KeepMode.nothing`, wider eligibility, `preview: null`, clearing
title, tags, thumbnail and journal meta, skipping its steps 2 and 3;
`_restore`, `restoreMissing`, `restoreVersion`, `history`, `fetchBack`
skip or refuse sealed files with a plain message; Disconnect path),
`lib/sync/keep_less.dart` (`KeepMode.nothing`, `eligible(sealed:)`), the
Backup and keep screens and the vault list row.
Tests: `test/keep_less_test.dart` (eligibility when sealed: documents yes,
notes and favourites no; `everything` not offered); `test/vault_sync_test.dart`
(an announcement with a bad signature raises nothing and changes nothing;
confirming starts Start over; after a sealed release the vault's decrypted
index and extras contain none of the item's title, tags or thumbnail; Start
over and Disconnect behave as in §3); `test/release_container_test.dart`
(release with no kept copy, then `upsertItem` on that entry).
Fails without: "no title anywhere in the decrypted index and extras after a
sealed release" (fails if only the item is cleared and the journal's meta
is left).

**Step 5 — on the emulator** (a quarter day)
Files: `integration_test/sealed_device_test.dart` (new),
`tool/sealed_phone_test.sh` (new, in the style of `tool/sync_phone_test.sh`).
The phone fills a vault (photo, video, PDF, note, a locked recording),
connects to the PC's server through `adb reverse`, the script runs
`reader init` and `reader join`, the phone confirms the key, Start over,
backs up, releases with `nothing`; the script then runs `reader get` and
compares every SHA-256 with the phone's; on the phone the test checks the
released items have no key and no title, the note and a favourite are still
readable, and Fetch is refused. Also proves on Android that `X25519`
through `cryptography_flutter` gives the same bytes as on the PC (the fixed
vectors of step 1), which is not known today.
Fails without: run once with the step-4 clearing removed; the title check
must fail.

**Step 6 — documents** (with the steps above, not before)
SYNC_DESIGN (a "Sealed mode" section, and the key table of §3), THREAT_MODEL
(A3, A7 and §6 rows from §6 here), the README line, each only in the commit
that makes it true. Also correct SYNC_DESIGN §5's "Notes under 16 KiB are
inlined in the manifest": no such code was found (`inline` appears nowhere
in `packages/sync_core/lib` or `lib/sync`).

Not in the two days: sealing notes, QR codes, reader-key rotation (the
format allows it: the reader would keep old private keys and try each),
replacing the recovery code with sealed items, sealing recordings straight
to the reader, a reader mode on a phone, reading from an exported file
instead of the server.

## 8. Choices the owner may want to overrule

| # | Choice | Default here |
|---|---|---|
| 1 | Who holds the private key | A reader program on a computer |
| 2 | Reader key separate from the recovery code, with its own paper code | Separate |
| 3 | How the phone gets the public key | Signed record in the backup log, fingerprint confirmed on the phone (no typing, no QR) |
| 4 | What stays on the phone after an item is on the server | Nothing: no copy, no title, no thumbnail; one count row |
| 5 | Favourites | Stay readable on the phone |
| 6 | Notes | Stay readable on the phone, said in the vault; in the backup only the reader opens them (settled by the owner, 2026-12-23) |
| 7 | Turning on for an existing vault | Through Start over (required for the reason in §5) |
| 8 | Turning off | Only from the reader, with the recovery code; confirmed on the phone |
| 9 | Append-only server mode | Strongly advised in the setup text, not enforced (the phone can't see the server's setting) |
| 10 | Decoy | Not sealed |
| 11 | Recordings made while locked | Stay sealed to the vault's own key until imported |
| 12 | Getting sealed items back onto a phone | Export with the reader, import into the vault |

## 9. What made this harder than expected

Found by reading the code:

1. **Piece names don't depend on the mode.** Everything already on the
   server stays readable by the phone's keys and can't be replaced, so
   sealing in place is impossible: Start over is required (§5).
2. **The engine checks by opening.** `_verifyStored`, `checkStored`,
   `_fetchOpen` and `verifyForRelease` (step 6) open pieces to decide
   whether they are genuine, and accept "legacy" digests. In sealed mode
   the phone can't open, and accepting legacy pieces would accept readable
   ones; all of these need a sealed branch.
3. **"Recordings are already sealed" holds only while they are staged.**
   The private half is in the vault's extras (`rec.key`) and the vault opens
   them at unlock. And the curve (P-256 in Kotlin) can't be read by the
   pure-Dart library on the computer, while X25519 is not available in
   Kotlin on the app's oldest Android.
4. **Titles are kept in two places for every item ever backed up:** the
   index item and the sync journal (`jobs[id].meta`). Release keeps both
   today by design, and metadata-only versions are driven by comparing
   them.
5. **Start over and Disconnect depend on fetching back.** With sealed items
   that is impossible, so the recovery code can't be changed from the phone.
6. **Notes live inside the index**, so "keep less" can't release them
   without new container work.
7. **X25519 is not used anywhere yet**, and the app registers
   `cryptography_flutter`; whether it gives the same results on Android as
   pure Dart has to be proved (step 5).
8. **A seized phone can delete server pieces** unless the server is in
   append-only mode.
9. **The device list assumes every device is a phone** (Stage 4d prompts).
10. **The sync CLI keeps keys in plain JSON** by design, so the reader
    needs its own encrypted state.

## 10. As built (Stage 6)

Where the build differs from the text above, or settles what it left open:

- **X25519 is the pure-Dart one** (`DartX25519`, named in
  `packages/sync_core/lib/src/sealed.dart`), on the phone as on the
  computer, so `cryptography_flutter` can't route it to platform code. The
  fixed vectors (`sealedVectors`, `expectedSealedVectors`) give the same
  bytes on the PC and on the emulator (Android, x86_64), and the reader's
  public key for a fixed private key matches OpenSSL's (through Python).
- **The reader's commands:** `init [--from-code]`, `join`, `list`, `get
  [--as-of]`, `off`, `fingerprint` (also prints the public key). The
  passphrase comes from `UNDERTOW_READER_PASSPHRASE` or is typed; codes can
  come from a file (`--code-file`). No Tor and no QR code in the reader.
- **When Start over is needed:** when the vault's sync journal has any
  item in it at the moment the key is confirmed. Until Start over has
  finished, everything new is sealed but nothing is released.
- **Disconnect** with sealed items is allowed; the sealed placeholders stay
  in the vault (hidden from the list, counted), rather than being removed.
  The reader key setting goes with the account.
- **The vault list** hides sealed items and shows their number in the
  meter's caption ("· 2 sealed"); the Backup screen has a "N items sealed"
  row, the sealed key and its fingerprint, and the offer with "Seal to this
  key" / "Not now". A declined offer is not shown again; a newer
  announcement is.
- **Restore on a new phone** restores what it can read and says how many
  files it left sealed, at setup (a dialog before the vault opens) and in
  "Restore files from the backup". Everything backed up since sealing is
  sealed, notes and favourites too, so a new phone restores none of it:
  notes and favourites are readable only on the phone that made them.
- **The reader is never asked about** in the prompt for other phones
  (`askOtherPhones` leaves it out, whoever calls it), and its row on the
  Backup screen has no revoke or erase choice.
- **The vault list** follows a release made in the background: it listens
  to the vault's commits.
- **The export list** ("What I exported") keeps its records of sealed
  items, retitled "Sealed item", since they are how the decrypted copy
  outside the vault is found and deleted. Their location (a `content://`
  document) is kept and may name the file; the exported copy itself is
  plaintext outside the vault either way.
- **A server without piece digests** (older than v3.4): a sealed phone
  cannot check what it holds, so a file is not committed there
  (`UntrustedPieceException`). Sealed mode needs a server from v3.4 on.

The *assumed* points of the design, checked since:

- `upsertItem` on a released entry changes only the item and keeps the
  entry's release record and missing key (read in `VaultContainer.upsertItem`;
  exercised by `test/sealed_mode_test.dart`).
- Per-item titles in the vault's settings: every extras key the app
  writes was read; only the sync journal and the export list held titles,
  and both are cleared (the test puts export records of both kinds in and
  then searches every extras value and every item for the titles and
  tags).
- The legacy-digest path (pieces sealed as before Stage 4b) is refused in
  sealed mode, by backup and by the release check
  (`packages/sync_core/test/sealed_legacy_test.dart`).
- Pure-Dart P-256 is unimplemented in the locked `cryptography` 2.9.0 too
  (read in its `lib/src/dart/ecdh.dart`).

Where it was run: the sync engine, reader and app tests on the PC against
the real server (`dart test`, `flutter test`, `tool/sealed_reader_test.sh`),
and `tool/sealed_phone_test.sh` on the emulator (Android, x86_64): the phone
took the key from its log, started over sealed, released the video and the
PDF with no title left in the vault, kept the note and the favourite, and
the reader on the PC restored all four byte for byte. Not run on a real
phone.
