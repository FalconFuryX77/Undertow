"""Stage 4b: what a seized server keeps and what an upload login can learn.

N11: dates kept to the day, never so that pruning could delete early.
N12: a recovery lookup seen once can't be sent again; an upload-only login
can't read the sizes or digests of what is stored.
"""
from __future__ import annotations

import os
import sqlite3
from datetime import datetime, timedelta

import pytest
from sqlalchemy import select

import app.db as dbmod
from app.db import LogRecord, Piece, Token, make_sessionmaker, utcday, utcday_after
from conftest import Account, b64, piece_id
from test_api import _lookup, _part_headers, digest_header


def _db(settings):
    return make_sessionmaker(settings.db_url)()


# ─── N11: coarse dates ───────────────────────────────────────────────────


def test_rounding_never_makes_anything_older():
    for t in (
        datetime(2026, 12, 6, 23, 59, 59, 999999),
        datetime(2026, 12, 6, 0, 0, 0, 1),
        datetime(2026, 12, 6, 12, 0, 0),
    ):
        assert utcday_after(t) >= t
        assert utcday_after(t) == datetime(2026, 12, 7)
        assert utcday(t) == datetime(2026, 12, 6)
    midnight = datetime(2026, 12, 6)
    assert utcday_after(midnight) == midnight  # already on the boundary


def test_pieces_and_log_records_are_dated_to_the_day_after(phone, settings, monkeypatch):
    # The server's clock reads one minute before midnight.
    late = datetime(2026, 12, 6, 23, 59, 0)
    monkeypatch.setattr(dbmod, "utcnow", lambda: late)
    account, _, auth = phone
    data = os.urandom(300)
    pid = piece_id(data)
    assert account.client.put(f"/v1/pieces/{pid}", content=data, headers={**auth, **digest_header(data)}).status_code == 201
    assert account.client.post("/v1/log", json={"counter": 1, "record": b64(b"r" * 64)}, headers=auth).status_code == 201
    listed = account.client.get("/v1/pieces", headers=auth).json()["pieces"][0]["created_at"]
    logged = account.client.get("/v1/log", headers=auth).json()["records"][0]["created_at"]
    # Not 23:59: the next day boundary, which is later than the real time,
    # so a retention period counted from it can only end later.
    assert listed == logged == "2026-12-07T00:00:00"
    db = _db(settings)
    try:
        for row in [*db.scalars(select(Piece)).all(), *db.scalars(select(LogRecord)).all()]:
            assert row.created_at == datetime(2026, 12, 7)
            assert row.created_at >= late
    finally:
        db.close()


def test_pruning_by_server_dates_cannot_delete_early(phone, monkeypatch):
    """A phone keeps everything stored within [retention] of now, by the
    date the server reports (SyncEngine.prune: deleted only if
    created_at < now - retention). With dates rounded up, a piece stored at
    23:59 is still kept a full retention period later."""
    stored_at = datetime(2026, 12, 6, 23, 59, 0)
    monkeypatch.setattr(dbmod, "utcnow", lambda: stored_at)
    account, _, auth = phone
    data = os.urandom(100)
    pid = piece_id(data)
    account.client.put(f"/v1/pieces/{pid}", content=data, headers={**auth, **digest_header(data)})
    reported = datetime.fromisoformat(account.client.get("/v1/pieces", headers=auth).json()["pieces"][0]["created_at"])
    retention = timedelta(days=30)
    for age in (timedelta(0), timedelta(minutes=2), retention - timedelta(seconds=1)):
        now = stored_at + age
        assert not reported < now - retention, f"would be pruned at age {age}"


def test_devices_and_revocations_are_dated_to_the_day(phone, settings):
    account, dev, auth = phone
    other = account.add_device()
    account.client.delete(f"/v1/accounts/{account.id}/devices/{other}", headers=account.recovery_header(f"revoke-device:{other}"))
    rows = account.client.get(f"/v1/accounts/{account.id}/devices", headers=auth).json()
    for d in rows:
        assert d["created_at"].endswith("T00:00:00")
    assert [d for d in rows if d["device_id"] == other][0]["revoked_at"].endswith("T00:00:00")


def test_upload_logins_expire_on_a_day_boundary_never_later(phone, settings):
    account, _, auth = phone
    before = dbmod.utcnow()
    r = account.client.post("/v1/auth/upload-token", headers=auth)
    assert r.status_code == 200
    ttl = settings.upload_token_ttl_seconds
    db = _db(settings)
    try:
        tok = [t for t in db.scalars(select(Token)).all() if t.scope == "upload"][0]
        assert tok.expires_at == utcday(tok.expires_at)
        assert tok.expires_at <= before + timedelta(seconds=ttl + 5)
        assert tok.expires_at > before + timedelta(seconds=ttl) - timedelta(days=1, seconds=5)
    finally:
        db.close()
    # The phone is told the real (shorter) lifetime.
    assert ttl - 86400 - 5 <= r.json()["expires_in"] <= ttl


def test_an_old_database_is_coarsened_once_and_loses_nothing(tmp_path):
    from app.config import Settings
    from fastapi.testclient import TestClient

    from app.main import create_app

    url = f"sqlite:///{tmp_path / 'old.db'}"
    settings = Settings(db_url=url, blob_dir=str(tmp_path / "b"), staging_dir=str(tmp_path / "s"), invite_codes=[])
    client = TestClient(create_app(settings))
    account = Account(client)
    dev = account.add_device()
    auth = account.login(dev)
    data = os.urandom(50)
    pid = piece_id(data)
    client.put(f"/v1/pieces/{pid}", content=data, headers={**auth, **digest_header(data)})
    client.post("/v1/log", json={"counter": 1, "record": b64(b"z" * 64)}, headers=auth)
    # As an older server wrote them: to the second, and no upgrade done.
    c = sqlite3.connect(tmp_path / "old.db")
    c.execute("UPDATE pieces SET created_at = '2026-11-20 13:14:15.123456'")
    c.execute("UPDATE log SET created_at = '2026-11-20 13:14:16.000000'")
    c.execute("UPDATE devices SET created_at = '2026-11-19 08:00:01.000000'")
    c.execute("UPDATE accounts SET created_at = '2026-11-19 07:59:00.000000'")
    c.execute("DELETE FROM server_meta")
    c.commit()
    c.close()
    make_sessionmaker(url)  # starting the server upgrades it
    c = sqlite3.connect(tmp_path / "old.db")
    assert c.execute("SELECT created_at FROM pieces").fetchone()[0].startswith("2026-11-21 00:00:00")
    assert c.execute("SELECT created_at FROM log").fetchone()[0].startswith("2026-11-21 00:00:00")
    assert c.execute("SELECT created_at FROM devices").fetchone()[0].startswith("2026-11-19 00:00:00")
    assert c.execute("SELECT created_at FROM accounts").fetchone()[0].startswith("2026-11-19 00:00:00")
    assert c.execute("SELECT count(*) FROM pieces").fetchone()[0] == 1
    assert c.execute("SELECT count(*) FROM log").fetchone()[0] == 1
    # Done once: a later date written to the second (by hand) stays.
    c.execute("UPDATE pieces SET created_at = '2026-11-22 01:02:03.000000'")
    c.commit()
    c.close()
    make_sessionmaker(url)
    c = sqlite3.connect(tmp_path / "old.db")
    assert c.execute("SELECT created_at FROM pieces").fetchone()[0].startswith("2026-11-22 01:02:03")
    c.close()


def test_stored_pieces_on_disk_carry_the_day_not_the_second(phone, settings):
    account, _, auth = phone
    data = os.urandom(80)
    pid = piece_id(data)
    account.client.put(f"/v1/pieces/{pid}", content=data, headers={**auth, **digest_header(data)})
    path = os.path.join(settings.blob_dir, account.id, pid[:2], pid)
    assert os.stat(path).st_mtime % 86400 == 0
    assert os.stat(os.path.dirname(path)).st_mtime % 86400 == 0


# ─── N12: replayed lookups, sizes through an upload login ───────────────


def test_a_seen_lookup_cannot_be_sent_again(client, account):
    """The attack: whoever saw one lookup request (the server's operator, or
    someone in the middle of the connection) sends it again later to find
    the accounts of that recovery key."""
    from conftest import pub_bytes
    from app.security import signed_message

    key = account.recovery[1]
    p = b64(pub_bytes(key))
    nonce = client.post("/v1/recovery/challenge").json()["nonce"]
    body = {"public_key": p, "nonce": nonce, "signature": b64(key.sign(signed_message(f"lookup:{p}", "-", nonce, b"")))}
    first = client.post("/v1/recovery/lookup", json=body)
    assert first.status_code == 200 and first.json()["accounts"] == [account.id]
    replay = client.post("/v1/recovery/lookup", json=body)
    assert replay.status_code == 401, replay.text
    # A lookup's challenge can't log in to or sign for an account.
    n2 = client.post("/v1/recovery/challenge").json()["nonce"]
    sig = key.sign(signed_message("get-escrow", account.id, n2, b""))
    r = client.get(f"/v1/accounts/{account.id}/escrow", headers={"X-Recovery-Auth": f"1.{n2}.{b64(sig)}"})
    assert r.status_code == 401


def test_a_lookup_from_an_older_app_is_taken_once(client, account):
    import time

    from conftest import pub_bytes
    from app.security import signed_message

    key = account.recovery[0]
    p = b64(pub_bytes(key))
    ts = int(time.time())
    body = {"public_key": p, "ts": ts, "signature": b64(key.sign(signed_message(f"lookup:{p}", "-", str(ts), b"")))}
    assert client.post("/v1/recovery/lookup", json=body).json()["accounts"] == [account.id]
    assert client.post("/v1/recovery/lookup", json=body).status_code == 401
    # The app's own helper (a new signature each time) still works.
    assert _lookup(client, key).json()["accounts"] == [account.id]


def test_an_upload_login_learns_nothing_about_stored_pieces(phone):
    """The attack: someone holding the locked phone's upload-only login asks
    about piece names (from the queue on the phone) to learn the sizes and
    digests of what the backup holds."""
    account, _, auth = phone
    data = os.urandom(12345)
    pid = piece_id(data)
    assert account.client.put(f"/v1/pieces/{pid}", content=data, headers={**auth, **digest_header(data)}).status_code == 201
    up = {"Authorization": f"Bearer {account.client.post('/v1/auth/upload-token', headers=auth).json()['token']}"}
    r = account.client.get(f"/v1/uploads/{pid}", headers=up).json()
    assert r == {"offset": 0, "done": True}
    other = os.urandom(10)
    r = account.client.put(f"/v1/pieces/{pid}", content=other, headers={**up, **digest_header(other)})
    assert r.status_code == 200 and r.json() == {"created": False}
    r = account.client.patch(f"/v1/uploads/{pid}", content=other, headers=_part_headers(up, 0, len(other), other)).json()
    assert r == {"done": True, "created": False, "offset": 0}
    assert "digests" not in account.client.post("/v1/pieces/missing", json={"ids": [pid]}, headers=up).json()
    # A full login is still told, to check what is stored.
    full = account.client.get(f"/v1/uploads/{pid}", headers=auth).json()
    assert full["offset"] == 12345 and full["done"] is True and len(full["sha256"]) == 64
    assert account.client.put(f"/v1/pieces/{pid}", content=other, headers={**auth, **digest_header(other)}).json()["sha256"]


def test_an_upload_login_still_uploads(phone):
    account, _, auth = phone
    up = {"Authorization": f"Bearer {account.client.post('/v1/auth/upload-token', headers=auth).json()['token']}"}
    data = os.urandom(500)
    pid = piece_id(data)
    r = account.client.put(f"/v1/pieces/{pid}", content=data, headers={**up, **digest_header(data)})
    assert r.status_code == 201 and r.json()["created"] is True
