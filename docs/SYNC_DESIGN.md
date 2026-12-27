# Sync Design

**Status:** built and tested: the server, the sync engine, backup in the app (by hand, automatically while the vault is open, and while it is locked through the upload queue, §9.1), previews (§5), restore in the app (a new phone, missing files, as of a date, version history), and start over on a new account. Pairing a new phone by QR code is not built. Threat model: [THREAT_MODEL.md](THREAT_MODEL.md).
On-device format: [CONTAINER_FORMAT.md](CONTAINER_FORMAT.md).

**Problem:** get material off a phone and onto a server the user trusts, over
connections that are slow and keep dropping, without the server being able to
read it. Then restore it on another phone, and keep it safe if a phone is lost
or seized.

## 1. Goals and non-goals

**Goals**
1. **End-to-end encryption.** The server stores ciphertext only; keys live on
   the user's devices and in their recovery phrase.
2. **Progress survives anything.** A dropped connection, an app kill or a
   reboot loses at most the piece that was in flight.
3. **Smallest useful upload first.** A watchable preview reaches the server
   long before the full original.
4. **Restore and recovery.** A new phone can restore everything. A lost or
   seized phone can be cut off.
5. **Version history**, with clear rules for deletes and conflicts.
6. **Don't weaken the on-device protections**: decoy deniability and the cover app.
7. **Measured, not claimed.** Every reliability property has a failure test
   and a number.

**Non-goals (for now):** real-time collaboration, sharing with other people,
iOS background upload, using third-party clouds directly.

## 2. Where sync sits

Sync is a layer *on top of* the vault. The container stays a local format; it
is never uploaded as a file (see §13 for why).

```mermaid
flowchart LR
  subgraph Phone
    V[Vault container<br/>local, device-bound] -->|decrypted stream, while unlocked| E[Sync engine<br/>chunk · pad · encrypt]
    E --> J[(Upload journal<br/>inside the vault)]
    E --> O[(Outbox<br/>sealed pieces + log records)]
    O --> U[Background uploader<br/>no vault keys]
  end
  U -->|HTTPS| API[API server<br/>FastAPI]
  API --> PG[(PostgreSQL<br/>accounts, devices, piece index, log)]
  API --> S3[(MinIO / S3<br/>piece bytes)]
```

The sync engine itself (chunking, encoding, journal, scheduling logic) is a
**pure-Dart package** (`packages/sync_core`), so it runs in the Flutter app
and in a headless CLI used by the failure-test harness and CI.

## 3. Keys and identities

| Secret | What it is | Where it lives |
|---|---|---|
| **RS** (recovery secret) | 256 random bits, shown once as a 24-word phrase (BIP-39 wordlist) | Paper, memory, or a trusted editor. **Never stored on a device.** |
| **SRK** (sync root key) | 256 random bits per vault, per epoch | Inside that vault's encrypted index; on the server only wrapped under RS |
| **Device key** | Ed25519 keypair, generated on each phone | Sealed under a hardware keystore key (§9) |
| **Recovery key** | Ed25519 keypair derived from RS | Derived on demand when the phrase is typed in; never stored |

Derived from SRK (HKDF-SHA256, distinct `info` per purpose, epoch bound in):

| Key | Used for |
|---|---|
| `K_cdc` | Seeds the chunker, so piece boundaries depend on a secret |
| `K_id` | Piece names: `id = HMAC-SHA256(K_id, plaintext)` |
| `K_piece` | Encrypting pieces |
| `K_manifest` | Encrypting file manifests |
| `K_log` | Encrypting change-log records |

Derived from RS: `K_wrap` (wraps SRK for the server-side escrow) and the
recovery keypair (registers and revokes devices).

**Why RS isn't kept on the phone:** a seized phone with the real PIN gives an
attacker SRK, so they can read the data, but not RS. Without RS they can't
re-register themselves once revoked, rotate keys, or delete data in
append-only mode.

## 4. Turning files into pieces

1. **Chunking.** FastCDC content-defined chunking with min 64 KiB, average
   256 KiB and max 1 MiB. The gear table is generated from `K_cdc`. Unkeyed
   chunking would let piece sizes fingerprint known files.
2. **Naming.** `id = HMAC-SHA256(K_id, plaintext piece)`. The same content
   always gets the same name, so it is uploaded once (deduplication), but the
   server can't compute names for content it wants to look for.
3. **No compression** (since Stage 4b). Before, text, documents and
   manifests were deflated when that saved 10%; that made a piece's size
   depend on what it said (a page of text shrank to a few hundred bytes,
   media didn't), so an observer could tell text from media, and more.
   Nothing is compressed now. Pieces stored compressed by older versions
   still open (codec 1 in the header) and are never rewritten.
4. **Padding.** Plaintext = `codec(1) ‖ length(4) ‖ data ‖ zeros`. Since
   Stage 4b the data is padded to one of few sizes (`pieceBucket` in
   `piece.dart`): 4 KiB for anything up to 4 KiB; the next power of two up
   to 64 KiB; above that, four sizes per doubling (1, 1.25, 1.5 and 1.75
   times a power of two). Up to the largest piece (1 MiB, which is not
   padded past itself) that is 21 sizes in all. Measured on 40 files of
   random bytes of 1 to 8 MiB (619 pieces), the padding costs 11.4% more
   bytes (Padmé, before: 1.3%), and the pieces fell into 18 sizes (Padmé:
   92); on 2,000 small files of 50 B to 60 KiB, 61% more (mostly the 4 KiB
   floor; Padmé: 2.6%) in 5 sizes (Padmé: 145); every manifest of up to
   4 KiB is now 4 KiB. The number is one constant to change if the cost is
   too high. Log records keep Padmé (§6). Pieces padded with Padmé by
   older versions still open: the length field says where the data ends.

   What this does not hide: how many pieces a file has, so a large file's
   size to within a piece or so, and when they were sent (THREAT_MODEL A6).
5. **Encryption.** `seal(K_piece, padded, aad = "piece" ‖ id)`, using AES-256-GCM.
   The AAD binds each ciphertext to its name, so the server can't serve one
   piece under another's name. The nonce is **deterministic, SIV-style**:
   `HMAC(K_nonce, aad ‖ SHA-256(padded))[0:12]`. Sealing the same bytes
   again gives identical ciphertext, so an interrupted upload can resume
   byte-for-byte even after an app restart, and every device produces the
   same digest for the same piece. A nonce can only repeat for byte-identical
   input, so it's never reused for different plaintext. (It reveals that
   two pieces are equal, which content naming already reveals.)
6. **Verification on read.** After decrypting, the client recomputes the
   name from the plaintext and checks it matches, so a valid ciphertext of
   *other* content stored under this name is still refused.

Pieces are **immutable** and **named by content**. That one property gives us
resumability, safe retries and deduplication without per-upload server state.

## 5. Manifests and previews

A **manifest** describes one version of one file. It is sealed under
`K_manifest` and stored as a piece itself:

```json
{
  "file": "<uuid>", "version": "<uuid>", "parent": "<version uuid | null>",
  "role": "original | preview", "previewOf": "<version uuid | null>",
  "meta": { "title": "...", "mime": "...", "category": "...", "created": "...", "tags": [] },
  "size": 123456789,
  "mac": "<HMAC-SHA256(K_id, whole plaintext file)>",
  "pieces": [["<id>", 262144], ["<id>", 198330]]
}
```

`mac` lets a restore verify the reassembled file end to end. A note's
text goes up as pieces like any file's content. (An earlier version of
this document said notes under 16 KiB were inlined in the manifest; the
code does not do that.)

**Previews** are separate files with `role: "preview"`, made on the phone
before upload. Rough targets, to be tuned by measurement:

| Source | Preview | Typical reduction |
|---|---|---|
| Phone video (1080p, ~15–20 Mbit/s) | 480p H.264 ~600 kbit/s + AAC 64 kbit/s (Android Media3 Transformer) | ~25× |
| Photo (3–5 MB) | 1600 px long edge, JPEG q75 | ~10× |
| Audio recording | Mono AAC ~32 kbit/s | ~4–5× |

The preview is evidence that *arrives*. The original keeps full quality and
metadata for verification, and follows later.

**As built** ("Small previews first", on by default; Settings → Backup):

- Only for photos of 1 MB or more (up to 64 MB), videos of 4 MB or more and
  recordings of 2 MB or more that have never reached the backup. An edit
  or a rename of something already backed up gets no preview.
- Photo: decoded in the isolated renderer, at most 1600 px, JPEG quality 75.
  Video: H.264 at 600 kbit/s with AAC at 64 kbit/s, scaled down (never up)
  to a 480 px short side. Recording: AAC at 32 kbit/s. Video and audio go
  through Media3 Transformer, reading the item from the vault's loopback
  stream; its encoded samples go into a staging file sealed to a key pair
  that lives only in memory for that one preview, and the MP4 is streamed
  out of it. No plaintext is written. A preview not under 70% of the
  original's size isn't sent.
- A preview is a file of its own in the backup (`<item id>~p`, meta
  `role: preview`, `previewOf`), sent before any original. Deleting the
  item deletes both.
- "Full size only on Wi-Fi" (off by default) holds back the originals of
  those items while the network is metered; they go on the next backup on
  Wi-Fi.
- Restore brings a preview back (titled "… (preview)") only when its
  original isn't in the backup; once the original arrives, a restore brings
  that too.

## 6. The change log

The server keeps an append-only log per account. Each record is sealed under
`K_log`:

```
record body = { device, counter, prevHash, time, ops: [...] }
ops         = PUT{file, version, manifestId, parent}
            | DEL{file, version}
            | CHECKPOINT{stateManifestId}
sealed with aad = "log" ‖ device ‖ counter
```

- **Per-device chains:** each device numbers its own records (`counter`) and
  links each to the previous one (`prevHash`). A record never depends on
  other devices' state, so it can be **sealed in advance** while the vault is
  unlocked and appended later by the background uploader (§9).
- The server assigns a global `seq` for paging (`GET /log?after=seq`) and
  rejects a `counter` that isn't the device's next one (409).
- **Tamper detection:** a missing counter or a broken `prevHash` link means
  the server dropped or reordered records, and the client raises an alarm.
  Withholding the *newest* records is only detectable against a state the
  client has already seen. That's the usual limit without a trusted third party.
- **Confirmed positions** (v3.4). Each vault's journal (inside the vault)
  keeps, for every phone's chain, the last position the server confirmed:
  by accepting an append, or by showing it in a log that verified. With it
  goes a digest of the whole chain up to there (SHA-256 over the previous
  digest and each record's hash), so the position pins every record
  before it, not only the last one. A log that is shorter than a confirmed
  position, or differs anywhere before it, raises `RollbackException`:
  nothing is appended on top and nothing is remembered from it, and the app
  shows an alarm. Records only put in the locked queue are not confirmed,
  so the server may be behind them when the queue is settled; it may not be
  behind what it confirmed. Before v3.4 the phone, when the server refused
  an append because it had dropped records, took the server's shorter
  chain as the truth and appended over the gap; the settling of the queue
  dropped this phone's remembered position altogether; and an earlier
  record swapped for junk passed, because only the last record's hash was
  remembered and the record after junk isn't link-checked (below). A
  journal kept by earlier code is settled the old way once (its position
  for this phone may count queued records), then the new way.
- **Order between phones** (v3.4). What is current comes from the sealed
  records, never from the order the server lists them in: a version is
  replaced by any `PUT` that names it as `parent`, ended by any `DEL` that
  names it, and a phone's later version (by its own counter) replaces its
  earlier one. What is left are the file's *heads*. One head is the
  current version. Several heads are a real conflict (two phones edited
  without seeing each other's edit): the one with the latest sealed time,
  then device, counter and version id, is current, so every phone picks
  the same; the others are conflict copies (see §12). Before v3.4 the log
  was replayed in the server's order, so the server could put a deletion
  before the version it deleted (the file came back), an edit before the
  version it replaced (the edit was undone), or pick the winner of a
  conflict. The server's own dates (`created_at` on each record) are used
  for pruning only.
- **Versions.** v3.4 changed nothing that is sealed: records, manifests and
  pieces are as before, and a backup written before restores (a test keeps
  one made by the previous code). A phone still on an earlier version
  writes the same records, but it replays the log in the server's order
  and has none of the checks above.
- **Records that can't be read** (v3.3). Anyone holding an upload-only
  login (§9), or the server, can append a record that isn't sealed under
  `K_log`. Until v3.3 one such record made the whole log fail to verify, so
  nothing could be restored and the phone could no longer append. Now it is
  left out and counted, it keeps its place in its device's chain (the next
  record is chained onto it), and a restore says how many there were. The
  record that follows one is accepted without the `prevHash` check, since
  what it was chained to may be the record that went missing. Everything
  else still holds: a gap in the counters, a real record swapped for another,
  and a record this client saw before being replaced are all still caught.
  What a junk record displaced (one save or deletion) is lost from the log;
  the phone that wrote it notices at its next backup and sends it again.
- **Checkpoints:** a periodic CHECKPOINT points to a manifest listing the full
  current state, so a new device doesn't replay years of log.

## 7. Server API (v1)

All bodies are opaque ciphertext except where noted. Requests carry a
short-lived bearer token obtained by signing a server challenge with the
device key.

| Method & path | Purpose |
|---|---|
| `POST /v1/accounts` | Create an account from an invite code. Body: the 4 recovery public keys (§11) |
| `POST /v1/auth/challenge` · `POST /v1/auth/token` | Challenge-response login with the device key |
| `POST /v1/devices` | Register a device. Authorised by a recovery-key signature or a one-time pairing code |
| `DELETE /v1/devices/{id}` | Revoke a device (recovery-key signature) |
| `POST …/devices/{id}/restrict` | Stage 4d, "revoke after it has sent what it holds" (recovery-key signature): no full login from then on (no reading, listing, deleting, or renewing the upload login); the device's upload-only logins keep working until the last of them expires, or until it reports its queue empty; then it is revoked. A device with no upload login is revoked at once |
| `POST /v1/checkin` | Stage 4d: the locked phone's check-in, `{"queue": "empty"}` or `{"queue": "waits"}` (one size), with any of its logins (full, upload-only, order-only). A restricted device that reports its queue empty is revoked then. A revoked device's order-only login (its listener's) gets an erase order waiting for it, and only then is the order marked received; any other of its logins, or one with no order waiting, gets `410`, as before erase orders. Every other answer is `{"order": ""}`. Every 200 answer is 256 bytes of JSON, with an order or without |
| `POST /v1/auth/order-token` · `DELETE …` | Stage 4d: a login that can only check in and send a receipt, for the locked phone to listen for an erase order with; lasts the days the phone asks (its "listen" setting), at most `SYNC_ORDER_TOKEN_MAX_DAYS` (365) |
| `POST /v1/accounts/{id}/devices/{d}/order` · `DELETE …` | Stage 4d: an erase order (recovery-key signature on the request, and the order itself signed with a recovery key, checked by the server before it stores anything): revokes the device now or once it has sent what it holds, and once revoked hands it the order at its next check-in. A newer order replaces one not yet handed out. `DELETE` cancels one not yet handed out (the revocation stays) |
| `POST /v1/orders/{id}/receipt` | Stage 4d: the erased phone's receipt for an order it was handed, with any of its logins; kept as sent (the first), with its day. Only the new phone can check it |
| `POST /v1/pairing` · `…/{code}/exchange` | One-time pairing code; relays an X25519 key exchange so SRK never appears in a QR image |
| `GET/PUT /v1/escrow` | 4 fixed escrow slots holding SRKs wrapped under each vault's RS (writes need a recovery-key signature) |
| `POST /v1/pieces/missing` | Body: up to 500 ids. Returns the ones the server doesn't have, and (full logins only, v3.4) `digests`: the SHA-256 of what it holds under the others. An upload-only login is told only which are missing (Stage 4b: and `GET /v1/uploads/{id}`, `PUT`, `PATCH` no longer tell it the size or digest of a stored piece) |
| `PUT /v1/pieces/{id}` | Upload one piece. Idempotent: `201` new, `200` already stored, never overwritten, and the stored digest is echoed. Request carries `Content-Digest: sha-256=…`; the server verifies it. With `Replace-Digest: sha-256=…` (full logins only, v3.4) it replaces a piece an upload-only login stored, if that is the digest stored; the old bytes are set aside, not deleted (`409` for any other piece, `403` from an upload-only login) |
| `GET /v1/pieces/{id}/asides` · `GET /v1/pieces/{id}?aside=…` | Digests of bytes set aside under the id, and those bytes (full logins only, v3.4) |
| `GET /v1/uploads/{id}` · `PATCH /v1/uploads/{id}` | Resume *within* a piece: the server reports how many bytes it holds; `PATCH` appends a part at `Upload-Offset` (409 with the right offset if wrong). Once `Upload-Length` is reached, the whole piece must match `Piece-Digest` (else 422 and the partial data is discarded) before it is committed |
| `GET /v1/pieces/{id}` | Download, with `Range` support for resuming |
| `GET /v1/pieces?after=…` | Paged listing (id, size, created), used for pruning |
| `POST /v1/pieces/delete` | Delete unreferenced pieces. Refused for device tokens in append-only mode |
| `POST /v1/log` · `GET /v1/log?after=seq` | Append a record / read records (each with the server's `created_at`, v3.4; to the day since Stage 4b, see below) |
| `POST /v1/recovery/challenge` · `POST /v1/recovery/lookup` | Which accounts list a recovery key. The lookup is signed with that key over a single-use challenge (Stage 4b), so a lookup seen once can't be sent again. Older apps sign over the time instead; the server takes such a lookup once |

Storage: PostgreSQL holds accounts, devices, tokens, the piece index
(`account, id, size, sha256, created`) and the log.

**Dates to the day** (Stage 4b). So that a seized database is not a log of
when each phone was used, the server keeps no time of day: pieces, set-aside
bytes and log records are dated to the day boundary after they arrived
(UTC midnight, never earlier than the real time); accounts, devices and
revocations to the day they happened; upload-only logins expire on a day
boundary, rounded down (never later than set; the phone is told the real
lifetime). Phones prune by the piece and record dates (§12): rounded up,
something can only look younger than it is, so it is kept up to a day
longer, never deleted early. An existing database is converted once, at
start, the same way (`server_meta` notes it); nothing is deleted. Full
logins (15 minutes) keep their exact expiry, and are deleted once expired.
The piece files' own modification times are set to the day too; the file
system's change time can't be, and an object store keeps its own dates.

### 7.1 Pinning the server's key (Stage 4b)

The address the user pastes can carry the server's own public key:

    https://backup.example.org#pin=<pin>[,<backup pin>]

A pin is the SHA-256 of the certificate's SubjectPublicKeyInfo, in base64url
without padding (standard base64 with padding, as `openssl` prints it, is
taken too). The part after `#` is never sent: HTTP doesn't send fragments.
`server/tools/print_pin.py` prints it (or the `openssl` line in the server
README). Up to four pins; two let the operator move to a new key: add the
new key's pin, then change the key.

With a pin, the phone (the app's own connections, and the background
sender of §9) accepts a connection only from a server presenting one of
the pinned keys, checked in the TLS handshake before anything is written: a
server with another key never receives a request, a login or a token. The
certificate then doesn't also have to be trusted by the phone (a server may
use a self-made one): the pin is the stronger check, and the name in the
certificate isn't checked either. Through Tor the app opens the CONNECT
tunnel itself so the same check holds. A refusal is its own error ("the
server's key is not the one this vault was given"), never "no network": it
is not retried, nothing goes into the locked queue, and the app raises an
alarm. The background sender (§9), which works while the vault is locked,
sends nothing to such a server either, notes the refusal for the vault to
show at its next unlock, and keeps trying later with WorkManager's backoff,
on this network or the next: a Wi-Fi login page in a hotel or an airport
answers with its own certificate, and stopping for good there would end
uploading from a phone that may never be unlocked again. A later success
does not erase the note. The same holds for an app answering in Orbot's
place.

A pin on a plain `http://` address (including `http://127.0.0.1`, which the
tests and a USB tunnel use) is refused: there is no certificate to check,
so it would look safer than it is.

Without a pin nothing changes, except that the Backup screen says the
connection is not pinned, and that a certificate the phone refuses
(expired, self-made, for another name) is now reported as such instead of
as "could not reach the server", and is not retried either.

What a pin does not protect: the server's name (it is in the TLS handshake
and the DNS lookup), and what the server itself sees. MinIO holds piece bytes
under `account/id`. Everything ships as a Docker Compose stack, so a newsroom
or NGO can run its own.

## 8. Upload pipeline

When a file is added (or a note saved) with the vault unlocked:

1. Stream the file out of the vault, chunk it, name the pieces and record the
   boundaries and ids in the **upload journal**. The journal is stored inside
   the vault and checkpointed every ~5 s or 2 MB, not on every piece.
2. Build the preview, if there is one, and chunk it the same way.
3. Seal pieces and log records into the outbox (§9), or upload directly if
   connected.
4. `POST /pieces/missing` in batches, then `PUT` only the missing pieces.
5. Upload the manifest, then append the log record. A file counts as backed
   up only once its log record is acknowledged.

**The server is the source of truth for which pieces exist.** If the journal
loses progress (crash between checkpoints), the next "missing?" query costs a
few hundred bytes and nothing is re-sent.

**But not for what they hold** (v3.4). Anyone with an upload-only login
(§9), or the server, can put anything under any piece name. Sealing is
deterministic (§4), so the phone knows the SHA-256 of what it would send.
For every piece the server says it has, the phone compares the stored
digest with its own; if they differ it downloads the piece and tries to
open it (a genuine piece sealed another way, by an older version, still
opens and matches its name). Anything else is junk: it is counted, raises
an alarm in the app, and is replaced (`Replace-Digest`, §7). The server
allows that only for a piece an upload-only login stored, and keeps the
replaced bytes aside; a restore that finds a piece that won't open tries
them. A piece the server won't replace means the file is not committed
(`UntrustedPieceException`) and the app says the backup can't be trusted
to hold it. Before v3.4 "already stored" was believed, and such a file was
reported backed up but could not be restored.

**Pieces sealed before Stage 4b** (compressed, Padmé-padded) have
different digests from what the phone seals now for the same content.
Sealing is deterministic, so the phone also works out what an older
version would have sealed (with and without compression) and accepts that
digest as genuine without downloading anything; a backup made at b0d3bff
continued by the new code sends none of those pieces again and fetches
none of them (`test/fixture_test.dart`, `backup_b0d3bff.json`). No format
marker is needed: the piece header already says how each piece is encoded.

**Fewer separate requests** (Stage 4b). One `POST /v1/pieces/missing`
answers both "which are missing" and "what do you hold under the others"
(before, two requests); and when every piece sent was taken whole and the
server answered with exactly the digest the phone sealed, the round of
asking again is skipped. A small new file now takes: one question, one
piece, one question about the manifest, the manifest, the log record.

**Update the server and the app together.** A server older than v3.4
reports no digests and dates no log records, and the app keeps to the safe
side with it, at a cost: every time a file is backed up, each of its pieces
the server already holds is downloaded and opened to check it, and when the
locked queue is settled, every piece the queue sent is downloaded the same
way. "Free up server space" then removes no replaced or deleted version
(none has a server date); it still removes pieces no version mentions once
the server dated them older than the retention period. "Remove from the
backup now" is not affected.

### 8.1 Riding short pockets of signal

| Mechanism | Detail |
|---|---|
| Wake on connectivity | `ConnectivityManager` callback starts work the moment a network appears; WorkManager with a network constraint is the backstop, with exponential backoff from 30 s to 15 min |
| Priority queue | Log records and manifests → previews → small originals → large originals. "Send now" moves an item to the front |
| Metered data | Previews go on any network; originals wait for unmetered by default (configurable) |
| Small units | A 256 KiB piece takes ~33 s at 64 kbit/s, ~5.5 s at 384 kbit/s and ~1 s at 2 Mbit/s. A drop costs at most the part in flight |
| Adaptive parts | A piece larger than the current part size goes up in parts appended at the server's offset. Every drop halves the part size (to 16 KiB); four quick successes double it (to 1 MiB). **Measured necessity:** with 2 s pockets at 64 kB/s, whole-piece uploads never completed (a piece needs ~4 s); with adaptive parts, 1 MiB arrived in 62 s against a 41 s theoretical minimum |
| Adaptive concurrency | Start with 1 piece in flight; add one (up to 4) after each run of quick successes; drop back to 1 on any failure |
| Connection reuse | One kept-alive HTTP/2 connection with TLS 1.3 session resumption, so a pocket doesn't spend its first seconds on handshakes |

### 8.2 Offload: "delete from this phone once it's safe"

The first design follows; what is built (Stage 4c) differs and is
described after it, and is on the Backup screen as "Keep on this phone",
off by default.

This is opt-in, per item or globally. The local copy is deleted (with the
existing secure delete) only after:

1. The log record is acknowledged.
2. Every piece's stored SHA-256, as the server reports it, matches what this
   phone seals. Sealing is deterministic (§4), so a piece that was *already*
   on the server (uploaded earlier, or by another device with the same keys)
   has the same digest; a piece sealed the way versions before Stage 4b
   sealed it has a digest the phone can also work out (§8). Anything else is
   verified by downloading and opening it, as backup does (§8).
3. The manifest has been downloaded back, decrypted and compared.

If the vault is locked when this completes, the deletion is applied the next
time it is unlocked.

**In the sync engine (Stage 4c), called by "Keep on this phone" (below):**
`verifyForRelease` answers whether the phone may give up its copy of a
file, checked at that moment with the device's full login (never the
locked queue or an upload-only login): this phone's journal has that
content committed (not queued, nothing of it still being settled); the log,
read then, passes the rollback check (§6) and has exactly one current
version of the file, the one committed; its manifest opens and matches a
fresh plan of the content on the phone (size, MAC, every piece); the
server has the manifest and every piece and reports for each the digest
this phone would seal (§8; a server that reports none is refused); and
pieces drawn at random (at least three, more up to about 1 MiB, at most
eight) are downloaded and must be exactly that. A wrong digest is handled
as backup handles it (§8) and refused. None of this proves the server will
keep the file, only that it held it when asked: a server that lost one
piece of n is caught with probability (pieces drawn) / n at each check.
`commitMetaOnly` records a new version with new metadata and the same
pieces, online only, and returns the new version's proof (the old version
is retired, and its manifest goes when the server is pruned);
`currentReleaseProof` brings a stale proof up to date when this phone made
the newer version of the same content (it stopped before storing the new
proof), and says none for anything else; `fetchReleased` brings a file
back from its manifest id, MAC and size alone, without reading the log.

**In the app (Stage 4c), Backup screen, "Keep on this phone":** a setting
inside the vault, shown with its warning before it is turned on: everything (the default: nothing is
released), recent (items added within 30 days stay full size; with an
optional cap for originals, recent ones go too, oldest first, while over
it), or previews only. Only photos, videos and recordings of 1 MB or more
that the phone can make a preview of are ever released; never notes,
documents, favourites, or an item fetched back within the last 7 days.
Releasing runs only right after an online backup with the full login,
inside its lock, one item at a time, every condition checked again before
each: a backup connected, no alarm about the server standing, no alarm
hold (rollback, junk, untrusted, unserved and changed stop releasing until
the setting is chosen again, which survives a lock, and so does `gave-way`,
see CAMERA_DESIGN; a refused pin,
certificate or Orbot doesn't, since nothing was sent), no
"Start over" pending, not a vault file found rolled back (until Stage 4d
also: not a session opened by the duress PIN, which now opens nothing), `verifyForRelease` passed, and the container's own
check of the content. A failed spot check raises its own alarm
(`unserved`) and ends the run. At each online backup, released items are
kept in step: a stale proof is moved on (`currentReleaseProof`); a rename,
favourite or tags becomes a new version without its content (never through
the locked queue); a released favourite is fetched back; and an item
another phone changed or deleted raises an alarm (`changed`) and is
fetched back and kept while the backup still has it. Disconnecting and
"Start over" are refused while any original is only in the backup.

A released item shows its kept copy with "Full size is in the backup" and
Fetch; opening full size and exporting fetch first (streamed into
the vault, checked end to end, cancellable, allowed while an alarm
stands). The vault file keeps its size: freed chunks are reused for new
items. It does not shrink in this version because a decoy could not give
back space above it, so a file that shrank where a lone vault's would and
a decoy's wouldn't would tell them apart.

## 9. Decision D1: uploading while the vault is locked

Reading files and keys needs the vault unlocked, but pockets of signal come
while the phone is in a pocket. The options:

| Option | How | Cost |
|---|---|---|
| **A. Unlocked only** | Sync runs only while the vault is open | Misses most pockets. No extra trace on the phone |
| **B. Locked outbox** (recommended) | While unlocked, the engine pre-seals pieces and log records into an **outbox** of random-named files. A background uploader holding only a device credential uploads them. It never has SRK or file names | Pending material takes extra storage until sent (the outbox is capped, e.g. 2 GB; overflow waits for an unlock). A forensic examiner (A3) can see that an outbox and a credential exist, and how much is pending, but not which vault it belongs to or what it contains |

The background credential is sealed under a hardware keystore key that needs
no user authentication (`rc0`). An examiner with root can therefore recover the
server address and device credential. The credential reveals that the phone
backs up, not how many vaults it has: as built (§9.1), the queue serves one
vault at a time.

Users who want the strongest deniability can turn B off and run in mode A.

### 9.1 As built (v3.1)

Option B, "Keep uploading while locked" in Settings → Backup, on by default.

- **When it queues.** Backup always tries the server first. Only when it
  can't get through (the network is down or keeps dropping) does it seal
  what's left into the queue instead: the same pieces, manifests and log
  records it would have sent, already encrypted under the vault's keys. The
  log records keep their order and counters. Previews go in first; originals
  that should wait for Wi-Fi aren't queued, since the queue can't know what
  network it will be sent over.
- **The phone's side** (`Outbox.kt`): one file per queued item, plus a
  state file (server, token, order) sealed under a hardware-keystore key
  that needs no unlock. A WorkManager job sends the queue in order whenever
  a network is up, through Orbot if the vault uses Tor, and never reads
  anything back. Each request has a deadline (a minute plus 8 ms per KiB)
  after which it is given up and the job retried, and connections are not
  reused (since v3.4; before, a connection that went quiet mid-upload could
  hold the job indefinitely). A lock that ends the app's process mid-upload
  loses nothing: Android starts the job again in a new process (about a
  minute later on the emulator, `tool/lock_upload_test.sh`).
- **The login it keeps is upload-only.** At each backup the vault mints a
  token (14 days, renewed before it gets close) that the server accepts only
  for adding pieces and log records and asking which pieces it lacks. It
  can't download, list, read the log, delete, or mint another. Turning the
  feature off, or noticing it was stopped, revokes it on the server.
- **Timing.** With locked upload on, a change is sent or queued 3 seconds
  after it's made (instead of 30), so it gets in before the vault auto-locks.
  A change made in the last seconds before a lock, or a large file still
  being sealed when the vault locks, waits for the next unlock.
- **Settling.** The next time the vault backs up online, it first sends
  anything still queued itself, then reads its own chain from the server and
  checks which queued versions and deletions arrived. Whatever didn't (the
  queue was wiped, or a record was lost) is backed up again directly.
  Since v3.4 it also checks the pieces the queue sent: the vault noted the
  SHA-256 of each when it sealed it, and a file with a piece the server
  lacks or holds junk under (put there first with the same upload-only
  login) is backed up again as a newer version, whose upload replaces the
  junk (§8). The app raises an alarm when there was junk.
- **Emergency stop**, for a tense moment, without unlocking anything:
  "Clear cache" in the cover gallery's menu, or the stop code typed on the lock
  screen (it looks like a wrong PIN). Either shreds the queue and its state,
  deletes the keystore key and cancels the job. Nothing in the vault or on
  the server is touched. The vault notices as soon as it's unlocked
  (offline too); at its next backup with a connection the old login is
  turned off on the server and the queue is set up again with a new one.
  (Until v3.3 it stayed off until turned on by hand.)

  The stop code is set inside the vault. The queue keeps only an HMAC of it
  under the code's PIN key (Argon2id plus the hardware binding), so checking
  it costs the lock screen nothing extra and the queue holds nothing it
  could be guessed from off the phone. It must open no vault. Neither the
  code nor "Clear cache" waits for a check-in (§10.1) or for Orbot to
  answer, and a queue that was still waiting to be set up does not stay;
  nor is one set up after an erase that began while it was waiting.
- **Size.** The queue uses at most 1 GiB, or a tenth of the free space if
  that's smaller, and never leaves less than 2 GiB free. What doesn't fit
  waits for the next unlock.
- **It belongs to the vault that was open last** (v3.3). At every unlock,
  before anything else and without the network, a queue the opened vault
  didn't set up is wiped exactly as the emergency stop wipes it. So once a
  vault has been opened by its PIN, no queue, login or stop code on the
  phone belongs to any other vault. (A duress PIN, since Stage 4d, opens
  nothing and erases the queue with everything else.) The cost: after the
  decoy has been opened, the real vault uploads only while open until it is
  next unlocked, when it sends directly what its queue had held and sets the
  queue up again. (Until v3.3 the first vault to arm the queue kept it, a
  second vault could not use it, and it survived a duress PIN, where it
  pointed at the vault that had just been destroyed.)
- **Tor and Disconnect** (v3.3). Changing the vault's Tor switch changes the
  queue's route at once, and the sender always uses Tor for an onion
  address. Since Stage 4b both the vault and the sender use Tor only
  through the Orbot app seen when Tor was turned on (by its signing
  certificate). The port is Orbot's fixed 8118 as before (Orbot 17.9.6 and
  later no longer answer other apps); an older Orbot that answers names its
  own. Nothing is sent if nothing listens there. See THREAT_MODEL A6 for
  what Android can't check. Disconnecting the backup wipes the queue and turns its login off
  on the server if it can be reached; if not, the login stays valid there
  until it expires (14 days), but the phone no longer holds it.

What an examiner with root and the phone learns: that the app has a queue,
its size, and (from the sealed state, which the phone itself can open) the
server address and an upload-only token. With that token they could add
junk to the account, never read or remove anything. Using the emergency stop
before handing the phone over removes all of it.

## 10. Restore, pairing and losing a phone

**New phone, old phone in hand (pairing):** the old phone asks for a one-time
pairing code and shows a QR code (server, account, code). The new phone
registers, and the two run an X25519 key exchange relayed by the server. The
old phone then sends SRK encrypted to the new phone. SRK never appears in the
QR image itself.

**Old phone gone (recovery):** on a new phone, enter the server address and
the 24-word phrase. The phrase derives the recovery key, which registers this
device, and `K_wrap`, which unwraps SRK from the escrow by trial decryption.
The server is asked which accounts list the recovery key. Since v3.4 a code
opens one account ("start over" makes a new code for the new account), so
if the server names more than one, nothing is restored: choosing would be
up to the server, which could hand back an old account it kept. (Before,
the one the server listed last was taken.)
Then the phone reads the log from the latest checkpoint, downloads previews
first if bandwidth is poor, then originals (with `Range` resume), and checks
each file's `mac` before importing it into the local vault.

**Phone seized:**
1. On another device, type the phrase and revoke the seized device, plus any
   device you don't recognise in the list (the seized phone could have paired
   one before you acted). The server refuses their credentials from then on,
   and the attacker can't re-register because they don't have RS.
2. Rotate the keys: **"Start over on a new account"** (as built, v3.4). The
   vault gets a new account with a new SRK, a new device key and a new
   recovery code, shown and confirmed first. Before anything changes, the
   old code is checked and files only the old backup holds come back into
   the vault, leaving out what revoked phones wrote. If that would leave
   files behind (only the old backup has them, revoked phones saved them),
   it stops and the user chooses: bring them back too, leave them (they go
   with the old account), or cancel. If the old history fails its checks,
   nothing can come back from it, and it stops too: go on without it, or
   cancel. The choice is kept with the run, so finishing an interrupted one
   doesn't ask again. Then everything is
   uploaded under the new keys (originals too), the new backup is checked
   complete (every item current at the version this phone sent, its
   manifest and every piece on the server), and only then is the old
   account closed. Old versions are not carried over. After it, the old
   code and the old keys open nothing new; what the server did with the old
   account's data is up to the server (see THREAT_MODEL A5). Before v3.4
   the new account kept the old code, nothing checked the new backup, and
   a run interrupted before the new account existed later backed up to the
   old account and then closed it.
3. Anything the seized phone could already read (its own vault, and data it
   had downloaded) stays exposed. Revocation stops future access only.

### 10.1 After a restore: the other phones (Stage 4d)

At the end of a restore, while the recovery code is still in hand, the new
phone lists every other phone of the account that is neither revoked nor
being revoked (the server's device list: the day it was added, and the
day it last added to the log), with nothing chosen beforehand. For each:

- **Keep it**: nothing changes.
- **Revoke it now** (`DELETE …/devices/{id}`): the server refuses it from
  then on. What it saved while offline and had not sent never arrives.
- **Revoke it after it has sent what it holds** (`POST …/devices/{id}/restrict`):
  at once it gets no full login, so it can no longer read, list, delete,
  or renew its upload login; what its locked queue holds may still arrive
  with the upload-only login it has, until that login expires (at most 14
  days, the day is shown) or its queue reports empty after a pass that
  emptied it (`POST /v1/checkin`). Then the server revokes it. Nothing
  else can tell how much it still holds: the server and the new phone see
  only what arrives, and the report is the phone's own word (lying
  "empty" only ends its own time sooner; the deadline caps the rest).
  A phone whose queue was already empty never reports and is revoked at
  the deadline. A phone with no upload login is revoked at once.
- **Decide later**: nothing changes; the other phones stay fully active.
  The same choices are on the Backup screen's phone rows (with the code).

A server older than Stage 4d has no restricted state: only keep and revoke
now are offered there, and why.

**A revoked phone goes quiet.** Before Stage 4d the server answered a
revoked phone's upload login with the same 401 as an expired one, and the
locked phone tried again every 15 minutes until the login expired, up to
14 days. Now its own logins are answered `410 device revoked` (a login
only after the device's signature checks); the locked sender then shreds
its queue and login, cancels itself for good and keeps "revoked" for the
vault, which says so once at its next unlock. The vault opened online is
told the same (or "being revoked", 403) and automatic backup stops trying
until the next unlock. What a 410 tells a network observer: nothing the
status code itself shows (it is inside TLS); the size of the answer differs
from a 401's by a few bytes, and the phone then stops connecting, which
anyone watching its traffic could notice. The server learns nothing new.

**Erase orders (Stage 4d, server and protocol).** Formats, in
`server/app/orders.py` and `packages/sync_core/lib/src/orders.dart`:

    order   = account(16) | device(16) | order id(16) | mode(1) | flags(1)
              | valid until (u32 days since 1970, UTC) | Ed25519 signature(64)
              signed over "undertow/erase-order/v1" | the first 54 bytes
    receipt = account(16) | device(16) | order id(16) | steps(1) | Ed25519 signature(64)
              signed over "undertow/erase-receipt/v1" | the first 49 bytes

An order is signed with the account's recovery key: only the holder of the
recovery code can make one, and the phone checks it against the recovery
public key it was given while it held the code (at connect, at a restore,
at Start over, or at any prompt for the code the server accepted; a vault
set up earlier asks once for the code, inside the vault). It names the
account, the device and the last day it may be carried out, so it can't be
moved to another device or kept for later than that. A receipt is signed
with the old phone's receipt key, whose public half that phone writes into
its own (sealed) backup log records (`{"t": "rk", "f": "~receipt-key",
"v": <hex>}`; engines before Stage 4d skip it, checked with
`tool/old_engine_reads_new_log.sh`), so the server can neither forge a
receipt nor swap the key. When the account is closed ("Start over") with
an order not yet handed out, the server keeps that order, and nothing else,
under the hashes of the device's remaining order-only logins until they expire; a
receipt sent then is taken and kept nowhere.

**The phone's side (Stage 4d).** The vault hands its locked queue what it
listens with (sealed with the queue's state under `rc0`): the account and
device, the recovery public key, an order-only login (renewed at each
online unlock, lasting the "keep listening" setting, 90 days by default),
the receipt key's seed, and the check-in and retry settings. It does so
with "Upload while locked" off too (then the queue holds no upload login),
unless "This phone cannot be erased remotely" is on; then the queue does
not listen, and the phone writes an empty receipt key into its log so the
other phones show it as not erasable (written again when turned off).

- **Check-in.** The upload job (WorkManager, every 15 minutes at best,
  only with a network) checks in at most once per the chosen interval (1,
  3, 6, 12 or 24 hours, never under 15 minutes), also with nothing queued
  and after the upload login expired, as long as the order-only login
  lasts. Request: `{"queue":"empty"}` or `{"queue":"waits"}` (17 bytes);
  answer: always 256 bytes of JSON. Measured on the emulator through a
  counting relay, one check-in in a new process (full TLS 1.3 handshake,
  certificate included) is 2,339 bytes of TLS (634 sent, 1,705
  received), without TCP/IP headers and DNS (`tool/remote_erase_test.py`,
  case `measure`). A month of check-ins: about 1.7 MB every hour, 560 KB
  every 3 hours, 280 KB every 6, 140 KB every 12, 70 KB every 24.
  Battery use can't be measured on an emulator and was not. A revoked
  phone without an order is answered `410`, a shorter answer (1,477 bytes
  received instead of 1,706, measured the same way), so an observer who sees sizes can
  tell it apart from the 256-byte answer; the phone stops connecting then
  in any case.
- **The check.** `Orders.check` (Kotlin; Ed25519 in plain Kotlin, RFC 8032
  on `BigInteger`: the platform offers no Ed25519 at the app's minimum,
  Android 7, and a library would add more than these 141 lines): 118 bytes, signed with the recovery public key the phone
  holds, naming this account and this device, the erase flag set, and
  today (UTC days) not past its last day. Anything else is ignored: noted
  for the vault, which says inside it that the server handed over an order
  that was not made with the recovery code or not for this phone (once per
  new order id); the phone goes on as before.
- **The notification (opt-in, off by default, not recommended).** By
  default a phone says nothing outside the vault about orders. With
  "Phone notification about erase orders" on (Settings, Remote erase; it
  goes to the listener as `notify` at the next arming), the locked
  listener also posts one Android notification per order it meets, under
  the app's own name and in the cover's words: "A request could not be
  completed." for an order it ignores, "Cleanup started." for one it
  carries out (posted just before the erase; the erase does not remove a
  notification already shown). Neither says vault, erase, order or
  backup, but either can show on the lock screen, which tells anyone
  holding the phone that this app has something to say. Android 13 and
  later ask the user to allow notifications when it is turned on
  (`POST_NOTIFICATIONS`, in the manifest for this only); refused, nothing
  shows (`OrderNotice.kt`).
- **The erase.** The same eraser as the duress PIN, with one more file:
  before the flag, the queue writes what the receipt needs (server, pins,
  Tor, the order-only login, account, device, order id, receipt seed, the
  last moment to keep trying) to `no_backup/tr`, sealed (AES-GCM) under a
  keystore key of its own, `rc2`. The key step deletes every key but
  `rc2`; the folder sweep keeps `tr`. After the keys, the container and
  every folder are gone, the receipt is signed with the seed and sent;
  then work is cancelled. Sent, or refused for good (4xx), or past its
  window: `tr` is overwritten and deleted and `rc2` deleted. No network or
  a 5xx: kept, and the job tries again (WorkManager's backoff) until the
  window ends (1 hour to 90 days, 30 days by default). A second job, which
  needs no network, runs a minute after that and removes both, so a phone
  kept offline does not keep them (Android may run it later while the
  phone sleeps). The pending file reveals, to someone who can read the app's
  storage and use its keystore (root on that phone), the server's address
  and an order-only login that can only check in and send a receipt, the
  account and device ids, the order id, and the receipt seed (which can
  only sign receipts for this phone). Interrupted anywhere (the phone
  switched off right after the keys), the erase finishes at the next start
  or in the job, and the receipt goes after it.
- **An order while the vault is open.** The open vault learns that the
  phone was revoked (`410` to its full login) and makes the queue check in
  at once; an order that passes its check is carried out with the vault
  open: the process ends right after the keys are gone, and a one-time
  job, stored before the process ends and needing no network, finishes
  the rest. Should that job not run, the worst case is this: the keys are
  already gone (nothing on the phone can be opened any more), and the
  overwrite of the vault file, the folders and the receipt wait for the
  periodic job (within 15 minutes when there is a network, longer when
  Android defers it) or for the app's next start, whichever comes first.
- **What stops listening.** The stop code and opening a decoy wipe the
  queue (as before), its listening with it; it is set up again only when
  the real vault is next opened with its own PIN (online). After the
  "keep listening" days without that, the order-only login expires and
  the check-in stops. An erase can only be ordered together with the revoke: a
  phone revoked earlier without an order was told so (`410`) and has
  stopped listening for good.
- **A kill between the order's check and the flag.** The order's file is
  written before the flag, so a phone switched off between the two has
  the file, no flag, and its vault keys. That state counts as an
  unfinished erase: the next start or the job carries the erase out from
  the beginning, and only then is the receipt signed. Nothing signs a
  receipt while any of the vault's keys (`db0`, `db1`, `rc0`) exists.
- **The new phone.** Its phone rows show, from the server's list and the
  old phone's receipt key in the (checked) log: ordered (and the last day
  it can act), received, confirmed on a day (the receipt verifies against
  that key, for that order), a confirmation that does not check out, or
  "cannot be erased remotely" (no key, the key withdrawn, or an older
  server). The other phones of the account are told inside the vault,
  once per order, that an erase was ordered for one of them.

**Released items (Stage 4c).** A phone that is revoked or being revoked can
no longer fetch the full size of items it kept only as a preview. They stay
in the backup, and the new phone has them. The prompt says so: if the owner
still uses that phone, they open its vault and "Fetch everything back"
first, or choose Keep.

## 11. Decoys and sync

This mirrors the container's "4 records, can't tell how many are used":

- **One account per vault (decided).** The first design called for one
  account per phone, shared by its vaults, so that the *server* couldn't
  count vaults. We dropped it: the server is run by the user or their
  organisation and trusted with that much, and nothing on a seized phone
  shows how many vaults back up (each vault's backup settings are inside
  that vault's own encrypted data, and the locked-upload queue serves one
  vault at a time). Separate accounts are also safer: a decoy's recovery
  code, if it's forced out of you, can only touch the decoy's account.
- Each vault has its own RS, SRK and key set, so pieces and log records from
  different vaults can't be told apart.
- The account always has **exactly 4 recovery public keys** and **4 escrow
  slots**. Unused keys are real Ed25519 keys whose private half was discarded;
  unused escrow slots are random bytes.
- The decoy can sync too, ideally with believable content, so "yes, I back up
  this app" is a complete answer.
- **Remaining tell:** someone who forces their way into the *account* (not
  just the phone) can compare the total stored volume with what the decoy's
  manifests reference. Append-only mode and an org-run server reduce exposure;
  they don't remove it.

## 12. Versions, deletes, conflicts, pruning

- **Versions:** every PUT is a new version; pieces are shared between versions.
  History is the log.
- **Deletes:** a DEL hides the file. Its pieces stay until pruning, after a
  retention period (default 30 days).
- **Conflicts:** photos, video and audio never change after capture, so only
  notes (and renames) can conflict. Two phones editing the same version
  without seeing each other's edit leave two heads (§6): as built (v3.4),
  the one with the later sealed time is current on every phone, the other
  is listed in Version history as a conflict copy, can be restored as a
  copy, and is never pruned; a restore says how many files had one. Delete
  vs. edit → the edit wins, whatever order the server lists them in (never
  lose data silently).
- **Pruning** ("Free up server space" in the app): a device with SRK
  verifies the whole log, keeps every current version (conflict copies
  included) and every version replaced or deleted less than the retention
  period ago (7, 30, 90 or 365 days; 30 by default), reads all their
  manifests, then deletes every piece none of them references, and only if
  the server dated it before the retention cut-off too, so another phone's
  upload still under way keeps its pieces. If the log fails verification or
  a kept manifest can't be read, nothing is deleted. Only clients can do
  this; the server can't see references. The log itself is never pruned, so
  history still lists removed versions (as no longer on the server).
  When a version was replaced or deleted is the server's date of the record
  that did it (v3.4); a version the server didn't date is kept. Before, the
  date came from the writing phone's clock, so a phone with its clock set
  back could make a deletion old enough to prune at once. Since Stage 4b
  the server's dates are the day boundary after the event (§7), so pruning
  can wait up to a day longer than the retention period, never less.
- **Remove from the backup now** (v3.4, in Version history): for a file
  deleted from the vault and from the backup, deletes its manifests and
  every piece of it no version of another file uses, at once, with the
  recovery code. Refused while any version of it is current. A server that
  kept copies still has them, and the log still shows that a file was
  saved and deleted, and when.
- **Ignoring a revoked phone** (v3.4 in the app): "Restore files from the
  backup" can leave out everything written by phones the server lists as
  revoked; "Start over" does so when it brings files back. A file restored
  that way, or as of an earlier date, is not current in the backup, so the
  next backup sends it again as a newer version of what was restored.
- **Version history** (in the app): every file the log has seen, with each
  version current, replaced or deleted; any version still on the server can
  be restored as a copy next to the current file.
- **Append-only mode** (server setting, recommended for newsrooms): device
  tokens can upload but never delete. Pruning needs a recovery-key signature.
  A seized phone can't erase what has already reached the server.

## 13. Alternatives considered

| Alternative | Why not (for now) |
|---|---|
| Upload the container file | Gigabytes, mostly random filler, device-bound by design, and any change rewrites chunks all over the file |
| tus for whole files | Built for one large object with per-upload server state. Small immutable content-named pieces give resume, idempotency and dedup for free. A tus-like offset protocol is used only *within* a piece (`/v1/uploads`), where measurements showed it's needed |
| Pack files (as in restic) | Fewer requests and hidden piece sizes, but a drop loses a bigger unit, and pruning needs repacking. Revisit if per-request overhead dominates the measurements |
| Plain SHA-256 piece ids / convergent encryption | Lets the server confirm you hold a known file |
| Unkeyed content-defined chunking | Piece sizes fingerprint known files |
| Compress (text, documents, manifests) | Done until Stage 4b; dropped because a compressed piece's size tells what it holds |
| Use Google Drive / S3 directly | Possible later behind the same piece/log interface, but append-only and device revocation need a server we control |

## 14. Failure testing and measurements

The harness runs the headless Dart client against the Docker Compose stack
through **Toxiproxy** (bandwidth caps, latency, connection resets, timeouts,
data limits), plus `tc netem` in a Linux container for packet loss.

**Network profiles:** good 4G (10 Mbit/s, 50 ms) · poor 3G (384 kbit/s,
300 ms, 2% loss) · EDGE (64 kbit/s, 600 ms) · "pockets" (connected 20 s,
dropped 60 s, repeating).

**Scenarios**
- Kill uploads at random byte offsets, 1,000 runs per profile.
- Replay every request twice (idempotency).
- Flip bits in stored pieces in MinIO; the client must refuse the file.
- Two clients edit the same note offline, then sync.
- Lose the phone: restore from the phrase alone; revoke; confirm the old
  credentials fail.
- The server drops or reorders log records; the client must alarm.

**Metrics reported in the README:** wire bytes ÷ payload bytes; bytes wasted
per interruption, against restart-from-zero and against tus; time to first
safe copy (preview + log acknowledged) per profile; time to full sync; restore
integrity (SHA-256 match, target 100%); bytes saved by deduplication on
re-import.

No number goes in the README or a résumé until the harness has produced it.

### Measured (2026-11-16)

From `packages/sync_core/test/e2e_test.dart`: the real server (Python,
SQLite, local disk) and the Dart client on one PC, through the flaky TCP
proxy in `server/harness/`. Loopback, so these show the protocol's
overhead and resilience, not radio speeds.

| Scenario | Payload | On the wire | Notes |
|---|---|---|---|
| Link that cuts 30% of connections mid-stream | 3 MiB video | 1.05× | 10/10 pieces, 2 retries, restored byte for byte from the recovery code alone |
| "Pockets": up 2 s, down 3 s, 512 kbit/s | 1 MiB | 1.36× | 81 retries, 66 s; restored byte for byte |
| Same 2 MiB file again under another name | 2 MiB | 2.5 KB | 0/8 pieces sent (deduplication) |
| 1 MB of note text | 1 MB | 4.6 KB | compressed before sealing (before Stage 4b; no longer, see §4) |
| A 7-byte file | 7 B | 1.9 KB | fixed cost: manifest plus a log record padded to 1 KiB |
| Pruning a month later | — | — | 2 old versions dropped, their unshared pieces deleted, the current version still restores |

Restore integrity across every run: 100% (every file's SHA-256 and
end-to-end MAC matched).

**After Stage 4b** (2026-12-06, same test, no compression and bucket
padding, §4): 1 MB of note text 1.05 MB on the wire (1.01×); a 7-byte file
9.8 KB (a 4 KiB piece, a 4 KiB manifest, a log record, the questions);
the same 2 MiB file again 6.2 KB; 3 MiB of video through the cutting link
1.24× with 2 retries; the pockets run 1.56× with 87 retries. The padding
alone, on 619 pieces of random media: 11.4% (§4). Not measured yet: time to first safe copy over a
real phone network, and the previews' effect on it.

## 15. Milestones

| # | Deliverable |
|---|---|
| M0 | Commit the container work; test it on a real phone (keystore, decoy). **Done** |
| M1 | Server (Compose: FastAPI, Postgres, S3), piece + log API, failure harness, CLI client. **Done: 31 server tests; the Compose stack runs with Postgres and SeaweedFS (S3), and behind Caddy with HTTPS; a flaky-link proxy and a CLI client exist** |
| M2 | `sync_core` and automatic backup in the app (mode A). **Done: on change, on unlock, when a network appears, with retries; over Tor through Orbot** |
| M3 | Restore, recovery code, revocation, key rotation. **Done in the app (restore on a new phone, restore missing files "as of" a time or ignoring revoked phones, devices and revocation, "start over" on a new account with a new recovery code). Pairing by QR code is not built** |
| M4 | Previews. **Done (§5)** |
| M5 | Locked outbox (mode B) and offload. **Done: the locked outbox (§9.1); offload as "Keep on this phone" (Stage 4c, §8.2), off by default** |
| M6 | Version history UI, pruning, append-only mode; measurements published. **Done (§12, §14)** |

## 16. Open questions

1. Piece size: measure 128 / 256 / 512 KiB averages on each profile before fixing a default.
2. ~~Below ~50 kbit/s, do drops inside a piece dominate?~~ **Answered: yes.** Short pockets never fit a whole piece; resume within a piece was added (§7, §8.1).
3. Is HTTP/3 (QUIC) worth it on lossy links? Measure before adopting.
4. ~~Tor / onion-service support for the server connection.~~ Built (through Orbot; Stage 4b checks it is the same Orbot app).
5. How to show offloaded items: a placeholder reveals they existed, while showing nothing is cleaner for deniability. Probably a setting.
6. ~~zstd in Flutter~~ Moot: pieces are no longer compressed (Stage 4b, §4).
7. Recovery-phrase wordlists beyond English (Arabic, Ukrainian, Pashto, …) for the people this is for.
