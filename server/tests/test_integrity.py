"""Stage 4a: an upload-only login (the locked phone's queue, or whoever
lifted it from the phone) must not be able to occupy a piece id with junk
for good, or overwrite anything; replacing junk loses nothing; the server
dates log records with its own clock."""

from __future__ import annotations

import hashlib
import os
import sqlite3

from conftest import b64


def sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def digest_header(b: bytes) -> str:
    return f"sha-256=:{b64(hashlib.sha256(b).digest())}:"


def upload_login(account, auth) -> dict:
    t = account.client.post("/v1/auth/upload-token", headers=auth).json()["token"]
    return {"Authorization": f"Bearer {t}"}


def test_junk_from_an_upload_login_does_not_block_the_real_piece(phone):
    account, _, auth = phone
    up = upload_login(account, auth)
    pid = "ab" * 32
    junk, real = os.urandom(900), os.urandom(900)
    # The thief is first, with the upload-only login.
    r = account.client.put(f"/v1/pieces/{pid}", content=junk, headers=up)
    assert r.status_code == 201
    # The phone uploads the real piece: the server says it already has one,
    # and which digest it holds, so the phone can tell it isn't its own.
    r = account.client.put(f"/v1/pieces/{pid}", content=real, headers=auth)
    assert r.status_code == 200
    assert r.json()["sha256"] == sha(junk)
    # A full login sees the digests of what is stored; an upload login only
    # what is missing, as before.
    r = account.client.post("/v1/pieces/missing", json={"ids": [pid, "cd" * 32]}, headers=auth)
    assert r.json() == {"missing": ["cd" * 32], "digests": {pid: sha(junk)}}
    assert "digests" not in account.client.post("/v1/pieces/missing", json={"ids": [pid]}, headers=up).json()
    # The phone replaces it, naming what it replaces.
    hdr = {**auth, "Content-Digest": digest_header(real), "Replace-Digest": digest_header(junk)}
    r = account.client.put(f"/v1/pieces/{pid}", content=real, headers=hdr)
    assert r.status_code == 200, r.text
    assert r.json()["sha256"] == sha(real)
    assert account.client.get(f"/v1/pieces/{pid}", headers=auth).content == real
    # The junk is set aside, not deleted: nothing is ever destroyed this way.
    assert account.client.get(f"/v1/pieces/{pid}/asides", headers=auth).json() == {"asides": [sha(junk)]}
    assert account.client.get(f"/v1/pieces/{pid}", params={"aside": sha(junk)}, headers=auth).content == junk
    # Replaced once, it is final.
    hdr = {**auth, "Replace-Digest": digest_header(real)}
    assert account.client.put(f"/v1/pieces/{pid}", content=junk, headers=hdr).status_code == 409


def test_an_upload_login_can_never_replace_or_read_aside(phone):
    account, _, auth = phone
    up = upload_login(account, auth)
    pid = "ef" * 32
    first, second = os.urandom(500), os.urandom(500)
    assert account.client.put(f"/v1/pieces/{pid}", content=first, headers=up).status_code == 201
    hdr = {**up, "Replace-Digest": digest_header(first)}
    assert account.client.put(f"/v1/pieces/{pid}", content=second, headers=hdr).status_code == 403
    # Without the header: already stored, unchanged, and (since Stage 4b)
    # an upload login is not told the digest of what is stored.
    r = account.client.put(f"/v1/pieces/{pid}", content=second, headers=up)
    assert r.status_code == 200 and r.json() == {"created": False}
    assert account.client.get(f"/v1/pieces/{pid}/asides", headers=up).status_code == 403
    assert account.client.get(f"/v1/pieces/{pid}", headers=auth).content == first


def test_a_piece_a_full_login_stored_cannot_be_replaced(phone):
    account, _, auth = phone
    pid = "12" * 32
    mine, other = os.urandom(400), os.urandom(400)
    assert account.client.put(f"/v1/pieces/{pid}", content=mine, headers=auth).status_code == 201
    hdr = {**auth, "Replace-Digest": digest_header(mine)}
    assert account.client.put(f"/v1/pieces/{pid}", content=other, headers=hdr).status_code == 409
    # Naming the wrong digest is refused too.
    up = upload_login(account, auth)
    pid2 = "34" * 32
    account.client.put(f"/v1/pieces/{pid2}", content=mine, headers=up)
    hdr = {**auth, "Replace-Digest": digest_header(other)}
    assert account.client.put(f"/v1/pieces/{pid2}", content=other, headers=hdr).status_code == 409


def test_pieces_sent_in_parts_by_an_upload_login_are_replaceable_too(phone):
    account, _, auth = phone
    up = upload_login(account, auth)
    pid = "56" * 32
    junk, real = os.urandom(3000), os.urandom(3000)
    r = account.client.patch(
        f"/v1/uploads/{pid}",
        content=junk,
        headers={**up, "Upload-Offset": "0", "Upload-Length": "3000", "Piece-Digest": digest_header(junk)},
    )
    assert r.status_code == 201, r.text
    hdr = {**auth, "Replace-Digest": digest_header(junk)}
    assert account.client.put(f"/v1/pieces/{pid}", content=real, headers=hdr).status_code == 200
    assert account.client.get(f"/v1/pieces/{pid}", headers=auth).content == real


def test_deleting_a_piece_or_the_account_removes_what_was_set_aside(client, phone, settings):
    account, _, auth = phone
    up = upload_login(account, auth)
    pid = "78" * 32
    junk, real = os.urandom(700), os.urandom(700)
    account.client.put(f"/v1/pieces/{pid}", content=junk, headers=up)
    account.client.put(f"/v1/pieces/{pid}", content=real, headers={**auth, "Replace-Digest": digest_header(junk)})
    raw = ('{"ids": ["%s"]}' % pid).encode()
    hdr = {**auth, "Content-Type": "application/json", **account.recovery_header("delete-pieces", raw)}
    assert account.client.post("/v1/pieces/delete", content=raw, headers=hdr).json() == {"deleted": 1}
    assert account.client.get(f"/v1/pieces/{pid}/asides", headers=auth).json() == {"asides": []}
    blobs = [f for _, _, fs in os.walk(settings.blob_dir) for f in fs]
    assert blobs == []


def test_the_server_dates_log_records_itself(phone):
    account, _, auth = phone
    assert account.client.post("/v1/log", json={"counter": 1, "record": b64(b"x" * 64)}, headers=auth).status_code == 201
    rec = account.client.get("/v1/log", headers=auth).json()["records"][0]
    assert "created_at" in rec and rec["created_at"][:4].isdigit()


def test_old_databases_gain_the_provisional_column(tmp_path):
    db = tmp_path / "old.db"
    c = sqlite3.connect(db)
    c.execute(
        "CREATE TABLE pieces (account_id VARCHAR(32) NOT NULL, id VARCHAR(64) NOT NULL, size INTEGER, "
        "sha256 VARCHAR(64), created_at DATETIME, PRIMARY KEY (account_id, id))"
    )
    c.execute("INSERT INTO pieces VALUES ('a', 'b', 1, 'c', '2026-01-01 00:00:00')")
    c.commit()
    c.close()
    from app.db import make_sessionmaker

    make_sessionmaker(f"sqlite:///{db}")
    cols = [r[1] for r in sqlite3.connect(db).execute("PRAGMA table_info(pieces)")]
    assert "provisional" in cols
    # Pieces stored before the column existed are taken as final.
    assert sqlite3.connect(db).execute("SELECT provisional FROM pieces").fetchone()[0] in (0, False)
