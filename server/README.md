# Undertow backup server

Reference implementation of the server in [docs/SYNC_DESIGN.md](../docs/SYNC_DESIGN.md) §7.
It stores opaque, content-named encrypted pieces and an append-only log of
opaque records. It never sees keys, file names or contents.

## Run the tests (no Docker needed)

```bash
cd server
pip install -r requirements.txt
python -m pytest -q -s
```

They use SQLite and a local folder for piece storage. Coverage:

- **Auth:** single-use challenge nonces, device login signatures, recovery-key
  signatures bound to the operation, the account and the exact request body.
  Replays, cross-account nonces and wrong keys are refused.
- **Devices:** registration needs a recovery-key signature; revocation cuts
  access immediately (live tokens included); any of the 4 recovery keys works.
- **Pieces:** "which are missing?" plus idempotent `PUT` (re-sends never
  overwrite), `Content-Digest` check against corruption in transit, `Range`
  downloads, per-piece size limit and account quota, cross-account isolation,
  strict piece-id format, paged listing.
- **Append-only mode:** device tokens can't delete; the recovery key can.
- **Log:** per-device counters enforced (409 with the expected counter), global
  sequence for paging, independent chains per device.
- **Escrow:** readable with the recovery key before any device exists; slot
  writes need the recovery key and a fixed size.
- **Resumability under a flaky link** (`tests/test_resume.py`): requests are
  dropped before sending, mid-upload, or after the server stored the piece but
  before the reply.
- **Resume within a piece** (`/v1/uploads`): parts append at the server's
  offset; a wrong offset gets 409 with the right one; the assembled piece must
  match its digest or it's discarded (422); partial uploads are per-account.
- **What a seized database keeps** (`tests/test_stage4b.py`): dates to the
  day, rounded up for what pruning goes by (never so anything is deleted
  early), the one-time conversion of an existing database, piece files'
  times; a recovery lookup replayed is refused; an upload-only login is not
  told the size or digest of stored pieces.

### Measurements

**End to end** (`packages/sync_core/test/e2e_test.dart`: real server on
localhost, real Dart client, and `harness/flaky_proxy.py` cutting TCP
connections mid-stream):

| Scenario | Result |
|---|---|
| 3 MB through a link that cuts 30% of connections | done in 2.4 s, 1.14× bytes on the wire, 2 recoveries; restored intact on a second device from the recovery secret alone |
| Pockets of signal: up 2 s / down 3 s at 64 kB/s, 1 MB | 62 s (theoretical minimum ~41 s), 1.35× bytes, 75 recoveries. **Before resumable parts: never finished** |
| Uploading an identical 2 MB file again | 1.6 KB on the wire (deduplication) |
| 1 MB of repetitive text | 3.5 KB (compression; measured before Stage 4b, which stopped compressing: now about 1 MB) |
| 7-byte file | 873 B (fixed per-file cost: query + manifest + log record; before Stage 4b's padding, which puts every piece and manifest at 4 KiB or more) |
| Server flips a bit in a stored piece / deletes a log record | refused on restore / chain break detected |

**Protocol only** (`tests/test_resume.py`, simulated drops, one seed):
re-sending after drops costs 1.21× bytes at a 30% drop rate and 1.07× at
15%, against 1.98× for restart-from-zero at 15%.

All on localhost, so bandwidth limits come from the proxy, not a real radio.
Numbers on real mobile links come next.

## Run it in Docker

**Single machine (tested):** the API and PostgreSQL, with the encrypted
pieces kept as ordinary files in a folder you choose.

```bash
cd server
docker compose -p vaultsync -f docker-compose.yml -f docker-compose.local.yml up -d --build db api
```

- API: `http://localhost:8080` (`/health`; there is no docs page, on purpose)
- Stored pieces: `D:/VaultSyncServer/pieces/<account>/` by default; set
  `SYNC_DATA_DIR` to put them elsewhere. Every file there is ciphertext.
- Stop it with `docker compose -p vaultsync down` (add `-v` to also drop the
  database volume).

**With an object store:** `docker-compose.yml` on its own also starts MinIO
and Toxiproxy. The MinIO image it names could not be pulled from Docker Hub
when this was tested, so that variant is currently untested; point
`SYNC_S3_ENDPOINT` at any S3-compatible store instead.

Before using this anywhere but your own machine: change every password in
`docker-compose.yml`, set `SYNC_INVITE_CODES` so only people you invite can
create accounts, and put a TLS reverse proxy (for example Caddy) in front of
the API. The app's release builds refuse plain `http://` servers.

## Pin your server's key (give phones a pinned address)

A phone given a pinned address talks only to a server holding that key,
whatever certificate anyone else can obtain for your server's name, and
the locked phone's background sender does the same. Give people the
address with the pin after it, in one string:

    https://backup.example.org#pin=<pin>

Print the pin of the certificate your TLS proxy serves:

```bash
python tools/print_pin.py --cert /path/to/fullchain.pem --address https://backup.example.org
python tools/print_pin.py --connect backup.example.org:443     # asks the running server
```

or with openssl (standard base64; the app takes that too):

```bash
openssl x509 -in cert.pem -pubkey -noout | openssl pkey -pubin -outform der \
  | openssl dgst -sha256 -binary | openssl enc -base64
```

`--connect` does not check the certificate it gets: compare its pin with
the one from your certificate file before handing it out.

**Changing keys.** The pin is of the key, not the certificate: a renewal
that keeps the key (certbot `--reuse-key`) keeps the pin. Before moving to
a new key, make it, print its pin (`python tools/print_pin.py --key
new-key.pem`) and give phones the address with both pins
(`#pin=<current>,<next>`); switch keys once they have it. A phone whose
pins match none of the server's keys refuses to connect and says so; it
has to be disconnected and connected again with the new address.

**What pinning doesn't hide:** the server's name (visible in the TLS
handshake and DNS), and anything the server itself sees. A pin on a plain
`http://` address is refused by the app.

To reach a server on your PC from a phone on the same Wi-Fi, the PC's
firewall has to allow incoming connections on port 8080. Without that, a
phone connected by USB can use `adb reverse tcp:8080 tcp:8080`.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `SYNC_DB_URL` | `sqlite:///./sync.db` | SQLAlchemy URL (`postgresql+psycopg://…` in Compose) |
| `SYNC_BLOB_DIR` | `./blobs` | Piece storage when no S3 endpoint is set |
| `SYNC_STAGING_DIR` | `./staging` | Partial uploads waiting to be completed |
| `SYNC_S3_ENDPOINT`, `SYNC_S3_BUCKET`, `SYNC_S3_ACCESS_KEY`, `SYNC_S3_SECRET_KEY` | unset | S3/MinIO piece storage |
| `SYNC_INVITE_CODES` | empty (open) | Comma-separated invite codes required to create an account |
| `SYNC_APPEND_ONLY_DEFAULT` | `true` | New accounts can't delete from devices |
| `SYNC_MAX_ACCOUNT_BYTES` | 20 GiB | Per-account quota |

## Signed message format

```
sv-sync-v1 | <operation> | <account id> | <server nonce> | <sha256 hex of request body>
```

Operations: `login:<device id>`, `add-device`, `revoke-device:<device id>`,
`restrict-device:<device id>` (Stage 4d),
`get-escrow`, `put-escrow:<slot>`, `delete-pieces`, and `lookup:<public key>`
(account `-`, over a challenge from `POST /v1/recovery/challenge`). Recovery-key requests
send `X-Recovery-Auth: <key index>.<nonce>.<base64 signature>`.

## Revoking a phone (Stage 4d)

- `DELETE /v1/accounts/{id}/devices/{device}` revokes at once. Revoking
  again keeps the first day.
- `POST /v1/accounts/{id}/devices/{device}/restrict` ("revoke after it has
  sent what it holds"): from that moment the device gets no full login;
  its upload-only logins keep working until the last of them expires (at
  most `SYNC_UPLOAD_TOKEN_TTL`), or until its locked phone reports its
  queue empty (`POST /v1/checkin`); then it is revoked. Nothing runs on a
  timer: a device is moved on whenever it is looked at.
- A revoked device's own logins are answered `410 device revoked` (a login
  only after the device's signature checks), so that its phone stops
  trying. An expired login is still `401`.
- `GET /v1/accounts/{id}/devices` adds `state` (`active`, `restricted`,
  `revoked`), `revoke_by` and `last_sent` (the day it last added to the
  log), and `order`: the latest erase order for the device (its id, mode,
  the days it was made, handed out, cancelled, and its receipt as sent).

## Erase orders (Stage 4d)

- `POST /v1/accounts/{id}/devices/{device}/order` (recovery signature,
  operation `order-device:<device id>`; body `{"order": <base64>}`). The
  order is checked against the account's recovery keys before anything is
  stored (format: `app/orders.py`). It revokes the device now or once it
  has sent what it holds, as it says; with its erase flag, it is handed to
  the device at its next check-in once the device is revoked.
- `DELETE` the same path (operation `cancel-order:<device id>`) cancels an
  order not yet handed out. The revocation stays.
- `POST /v1/auth/order-token` (full login; body `{"days": n}`): an
  order-only login, at most `SYNC_ORDER_TOKEN_MAX_DAYS` days (365). It can
  check in and send a receipt, nothing else.
- `POST /v1/checkin` answers `{"order": <base64 or "">, "p": <padding>}`,
  always 256 bytes, or `410` for a revoked device with no order.
- `POST /v1/orders/{order id}/receipt` (body `{"receipt": <base64>}`): kept
  once, as sent.
- Closing an account keeps each order not yet handed out under the hashes
  of the device's remaining upload-only and order-only logins, until they
  expire (table `order_tombstones`); nothing else of the account.

| Variable | Default | Meaning |
|---|---|---|
| `SYNC_ORDER_TOKEN_MAX_DAYS` | 365 | Longest order-only login |

## Not built yet

- Pairing codes and the X25519 key-exchange relay (M3).
- Cleanup of abandoned partial uploads in `SYNC_STAGING_DIR` on a timer:
  an account's are dropped, a day after their last part, only when it
  starts another upload.
- Rate limiting, metrics, and structured audit logs.
- TLS in the single-machine stack: only `docker-compose.public.yml` brings
  an HTTPS proxy, Caddy (uvicorn's `--ssl-keyfile`
  / `--ssl-certfile` work for a test; the pinning tests use them with
  test-only certificates).
- The MinIO / Toxiproxy Compose variant is untested (see above); failure
  injection is covered by `harness/flaky_proxy.py`.
