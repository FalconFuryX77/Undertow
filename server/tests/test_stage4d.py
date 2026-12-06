"""Stage 4d: revoking a phone now, or after it has sent what it holds.

"Restricted" (revoke after it has sent what it holds): no full login from
the moment it is set, the upload-only logins keep working until the last
of them expires or the phone reports its queue empty, then it is revoked.
A revoked phone is told so (410), distinctly from an expired login.
"""

from __future__ import annotations

import os
import sqlite3
from datetime import timedelta

import pytest

import app.db as dbmod
import app.main as mainmod
from app.db import Token, make_sessionmaker
from app.security import hash_token
from conftest import piece_id


class Clock:
    """Moves the server's clock (both modules read it)."""

    def __init__(self, monkeypatch):
        self.offset = timedelta(0)
        real = dbmod.utcnow
        self._real = real
        monkeypatch.setattr(dbmod, "utcnow", lambda: real() + self.offset)
        monkeypatch.setattr(mainmod, "utcnow", lambda: real() + self.offset)

    def advance(self, **kw):
        self.offset += timedelta(**kw)


@pytest.fixture
def clock(monkeypatch):
    return Clock(monkeypatch)


def restrict(account, dev, **kw):
    return account.client.post(
        f"/v1/accounts/{account.id}/devices/{dev}/restrict",
        headers=account.recovery_header(f"restrict-device:{dev}", **kw),
    )


def revoke(account, dev):
    return account.client.delete(
        f"/v1/accounts/{account.id}/devices/{dev}", headers=account.recovery_header(f"revoke-device:{dev}")
    )


def upload_login(account, auth) -> dict:
    r = account.client.post("/v1/auth/upload-token", headers=auth)
    assert r.status_code == 200, r.text
    return {"Authorization": f"Bearer {r.json()['token']}"}


def put(account, headers, content: bytes) -> int:
    return account.client.put(f"/v1/pieces/{piece_id(content)}", content=content, headers=headers).status_code


def rows(account, auth=None) -> dict:
    """The device list, as the first device (the new phone) sees it now."""
    if auth is None:
        auth = account.login(next(iter(account.devices)))
    r = account.client.get(f"/v1/accounts/{account.id}/devices", headers=auth)
    assert r.status_code == 200, r.text
    return {d["device_id"]: d for d in r.json()}


@pytest.fixture
def two(phone):
    """The new phone (this one, kept) and the old one, with an upload login."""
    account, new, new_auth = phone
    old = account.add_device()
    old_auth = account.login(old)
    return account, new_auth, old, old_auth, upload_login(account, old_auth)


def test_restricting_needs_the_recovery_signature(two):
    account, _, old, old_auth, _ = two
    r = account.client.post(f"/v1/accounts/{account.id}/devices/{old}/restrict")
    assert r.status_code == 401
    # Signed for another operation (revoke) or another device: refused.
    r = account.client.post(
        f"/v1/accounts/{account.id}/devices/{old}/restrict", headers=account.recovery_header(f"revoke-device:{old}")
    )
    assert r.status_code == 401
    assert account.client.get("/v1/log", headers=old_auth).status_code == 200
    assert restrict(account, "0" * 32).status_code == 404


def test_restricted_phone_loses_its_full_login_at_once_and_keeps_uploading(two):
    account, new_auth, old, old_auth, old_up = two
    r = restrict(account, old)
    assert r.status_code == 200, r.text
    assert r.json()["state"] == "restricted" and r.json()["revoke_by"]
    # The full login it held: refused at once, for reading and for adding.
    assert account.client.get("/v1/log", headers=old_auth).status_code in (401, 403)
    assert put(account, old_auth, b"with the full login") in (401, 403)
    # No new full login, and no new upload login (that needs a full one).
    n = account.nonce()
    from conftest import b64
    from app.security import signed_message

    sig = account.devices[old].sign(signed_message(f"login:{old}", account.id, n, b""))
    r = account.client.post(
        "/v1/auth/token", json={"account_id": account.id, "device_id": old, "nonce": n, "signature": b64(sig)}
    )
    assert r.status_code == 403 and "restricted" in r.text
    # The upload-only login still adds pieces and log records.
    assert put(account, old_up, b"queued while offline") == 201
    r = account.client.post("/v1/log", json={"counter": 1, "record": b64(b"rec")}, headers=old_up)
    assert r.status_code == 201, r.text
    # And can still read nothing.
    assert account.client.get("/v1/log", headers=old_up).status_code == 403
    # The other phone is untouched.
    assert account.client.get("/v1/log", headers=new_auth).status_code == 200


def test_restricted_phone_is_revoked_when_its_upload_login_expires(two, clock):
    account, new_auth, old, _, old_up = two
    restricted = restrict(account, old).json()
    row = rows(account, new_auth)[old]
    assert row["state"] == "restricted" and row["revoked"] is False
    assert row["revoke_by"] == restricted["revoke_by"]
    # The deadline is the upload login's own expiry (14 days, rounded down
    # to the day): 12 days on, it still uploads.
    clock.advance(days=12)
    assert rows(account)[old]["state"] == "restricted"
    assert put(account, old_up, b"day 12") == 201
    clock.advance(days=3)
    row = rows(account)[old]
    assert row["state"] == "revoked" and row["revoked"] is True and row["revoke_by"] is None
    # Revoked on the day its time ran out, not the day someone looked.
    assert row["revoked_at"].startswith(restricted["revoke_by"][:10])
    # Its upload login has expired by then (the phone stops on its own at
    # that time) and may already be deleted: refused either way.
    assert put(account, old_up, b"too late") in (401, 410)


def test_the_deadline_is_never_later_than_an_upload_login_lifetime(two, settings):
    account, new_auth, old, old_auth, _ = two
    restricted = restrict(account, old).json()
    from datetime import datetime

    by = datetime.fromisoformat(restricted["revoke_by"])
    assert by <= dbmod.utcnow() + timedelta(seconds=settings.upload_token_ttl_seconds)


def test_restricting_a_phone_without_an_upload_login_revokes_it_at_once(phone):
    account, new, new_auth = phone
    old = account.add_device()
    account.login(old)
    r = restrict(account, old)
    assert r.status_code == 200 and r.json()["state"] == "revoked"
    assert rows(account, new_auth)[old]["revoked"] is True


def test_an_empty_queue_report_revokes_a_restricted_phone(two):
    account, new_auth, old, _, old_up = two
    restrict(account, old)
    # Something still queued: nothing changes.
    assert account.client.post("/v1/checkin", json={"queue": "pending"}, headers=old_up).status_code == 200
    assert rows(account, new_auth)[old]["state"] == "restricted"
    r = account.client.post("/v1/checkin", json={"queue": "empty"}, headers=old_up)
    assert r.status_code == 410
    row = rows(account, new_auth)[old]
    assert row["state"] == "revoked" and row["revoked_at"]
    assert put(account, old_up, b"after the report") == 410


def test_a_report_from_an_active_phone_changes_nothing(phone):
    account, dev, auth = phone
    up = upload_login(account, auth)
    assert account.client.post("/v1/checkin", json={"queue": "empty"}, headers=up).status_code == 200
    assert account.client.post("/v1/checkin", json={"queue": "empty", "later": 1}, headers=auth).status_code == 200
    assert rows(account, auth)[dev]["state"] == "active"
    assert account.client.post("/v1/checkin", json={"queue": "empty"}).status_code == 401


def test_a_revoked_phone_is_told_so_distinctly_from_an_expired_login(two, clock):
    account, new_auth, old, _, old_up = two
    assert revoke(account, old).status_code == 204
    r = account.client.post("/v1/checkin", json={"queue": "empty"}, headers=old_up)
    assert r.status_code == 410
    assert put(account, old_up, b"after revoke") == 410
    # An expired login of a phone that is not revoked: 401, as before.
    up = upload_login(account, new_auth)
    clock.advance(days=15)
    assert put(account, up, b"expired") == 401


def test_revoking_again_keeps_the_first_day(two, clock):
    account, new_auth, old, _, _ = two
    revoke(account, old)
    first = rows(account, new_auth)[old]["revoked_at"]
    clock.advance(days=3)
    assert revoke(account, old).status_code == 204
    assert rows(account)[old]["revoked_at"] == first
    # Restricting a revoked phone does not bring it back either.
    r = restrict(account, old)
    assert r.status_code == 200 and r.json()["state"] == "revoked"
    assert rows(account)[old]["revoked_at"] == first


def test_restricting_twice_keeps_the_first_deadline(two):
    account, _, old, _, _ = two
    first = restrict(account, old).json()
    assert restrict(account, old).json() == first


def test_a_login_of_any_other_scope_can_not_upload(phone, settings):
    """require_uploader took any scope: a login of a scope added later (one
    that may only ask for orders, say) would have been able to upload."""
    account, dev, auth = phone
    token = "some-other-scope-token"
    Session = make_sessionmaker(settings.db_url)
    with Session() as db:
        db.add(
            Token(
                token_hash=hash_token(token),
                account_id=account.id,
                device_id=dev,
                expires_at=dbmod.utcnow() + timedelta(days=1),
                scope="order",
            )
        )
        db.commit()
    other = {"Authorization": f"Bearer {token}"}
    assert put(account, other, b"from another scope") == 403
    # Stage 4d part 2: an order-only login may check in (and nothing else).
    assert account.client.post("/v1/checkin", json={}, headers=other).status_code == 200
    assert account.client.get("/v1/log", headers=other).status_code == 403


def test_device_list_says_the_state_and_the_last_day_it_sent(two):
    account, new_auth, old, old_auth, _ = two
    from conftest import b64

    account.client.post("/v1/log", json={"counter": 1, "record": b64(b"x")}, headers=old_auth)
    row = rows(account, new_auth)[old]
    assert row["state"] == "active" and row["revoke_by"] is None
    assert row["last_sent"] == dbmod.utcnow().date().isoformat()
    me = [r for d, r in rows(account, new_auth).items() if d != old][0]
    assert me["last_sent"] is None


def test_old_databases_gain_the_device_state_columns(tmp_path):
    path = tmp_path / "old.db"
    con = sqlite3.connect(path)
    con.execute(
        "CREATE TABLE devices (id VARCHAR(32) PRIMARY KEY, account_id VARCHAR(32), public_key BLOB, "
        "created_at DATETIME, revoked_at DATETIME, last_counter INTEGER)"
    )
    con.execute("INSERT INTO devices VALUES ('d', 'a', x'00', '2026-01-01 00:00:00', NULL, 0)")
    con.commit()
    con.close()
    make_sessionmaker(f"sqlite:///{path.as_posix()}")
    con = sqlite3.connect(path)
    assert con.execute("SELECT restricted_at, revoke_by FROM devices WHERE id = 'd'").fetchone() == (None, None)
    con.close()


def test_restricting_deletes_the_full_logins_and_refuses_any_left(two, settings):
    """Two locks: the full logins are deleted, and one that is still there
    (taken in the moment the restriction was set) is refused too."""
    account, _, old, _, _ = two
    restrict(account, old)
    Session = make_sessionmaker(settings.db_url)
    with Session() as db:
        from sqlalchemy import select

        scopes = db.scalars(select(Token.scope).where(Token.device_id == old)).all()
        assert "full" not in scopes and "upload" in scopes
        db.add(
            Token(
                token_hash=hash_token("late-full-login"),
                account_id=account.id,
                device_id=old,
                expires_at=dbmod.utcnow() + timedelta(minutes=10),
                scope="full",
            )
        )
        db.commit()
    late = {"Authorization": "Bearer late-full-login"}
    r = account.client.get("/v1/log", headers=late)
    assert r.status_code == 403 and "restricted" in r.text
    assert put(account, late, b"late full login") == 403
