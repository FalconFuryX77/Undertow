"""Stage 4d part 2: erase orders, order-only logins, the check-in that hands
an order out, receipts, cancelling, and orders that outlive a closed
account (tombstones)."""

from __future__ import annotations

import base64
import json
import os
import sqlite3
import struct
from datetime import timedelta

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

import app.db as dbmod
import app.main as mainmod
from app.db import make_sessionmaker
from app.orders import ORDER_TAG, RECEIPT_TAG
from conftest import b64, piece_id


class Clock:
    def __init__(self, monkeypatch):
        self.offset = timedelta(0)
        real = dbmod.utcnow
        monkeypatch.setattr(dbmod, "utcnow", lambda: real() + self.offset)
        monkeypatch.setattr(mainmod, "utcnow", lambda: real() + self.offset)

    def advance(self, **kw):
        self.offset += timedelta(**kw)


@pytest.fixture
def clock(monkeypatch):
    return Clock(monkeypatch)


def make_order(key, account, device, *, mode="now", erase=True, days=30, order_id=None) -> bytes:
    today = (dbmod.utcnow() - dbmod.utcnow().replace(year=1970, month=1, day=1, hour=0, minute=0, second=0, microsecond=0)).days
    body = (
        bytes.fromhex(account)
        + bytes.fromhex(device)
        + (order_id or os.urandom(16))
        + bytes([0 if mode == "now" else 1, 1 if erase else 0])
        + struct.pack(">I", today + days)
    )
    return body + key.sign(ORDER_TAG + body)


def make_receipt(key, account, device, order_id: str, steps=0xFF) -> bytes:
    body = bytes.fromhex(account) + bytes.fromhex(device) + bytes.fromhex(order_id) + bytes([steps])
    return body + key.sign(RECEIPT_TAG + body)


def send_order(account, dev, blob, *, op=None):
    raw = json.dumps({"order": b64(blob)}).encode()
    return account.client.post(
        f"/v1/accounts/{account.id}/devices/{dev}/order",
        content=raw,
        headers={"Content-Type": "application/json", **account.recovery_header(op or f"order-device:{dev}", raw)},
    )


def checkin(account, headers, queue="waits"):
    return account.client.post("/v1/checkin", json={"queue": queue}, headers=headers)


def token(account, auth, kind, **body):
    r = account.client.post(f"/v1/auth/{kind}-token", json=body, headers=auth)
    assert r.status_code == 200, r.text
    return {"Authorization": f"Bearer {r.json()['token']}"}


def rows(account) -> dict:
    auth = account.login(next(iter(account.devices)))
    r = account.client.get(f"/v1/accounts/{account.id}/devices", headers=auth)
    assert r.status_code == 200, r.text
    return {d["device_id"]: d for d in r.json()}


@pytest.fixture
def two(phone):
    """The new phone (first device) and the old one, armed: an upload-only
    login and an order-only login, as its locked queue holds them."""
    account, new, new_auth = phone
    old = account.add_device()
    old_auth = account.login(old)
    return account, old, token(account, old_auth, "upload"), token(account, old_auth, "order", days=90), old_auth


def order_of(r) -> bytes | None:
    o = r.json()["order"]
    return base64.b64decode(o) if o else None


def test_an_order_needs_the_recovery_signature(two):
    account, old, _, _, _ = two
    blob = make_order(account.recovery[0], account.id, old)
    raw = json.dumps({"order": b64(blob)}).encode()
    r = account.client.post(f"/v1/accounts/{account.id}/devices/{old}/order", content=raw, headers={"Content-Type": "application/json"})
    assert r.status_code == 401
    assert send_order(account, old, blob, op=f"revoke-device:{old}").status_code == 401
    assert rows(account)[old]["state"] == "active"


def test_an_order_not_made_with_the_recovery_key_is_stored_by_nobody(two):
    account, old, _, listen, _ = two
    forged = make_order(Ed25519PrivateKey.generate(), account.id, old)
    r = send_order(account, old, forged)
    assert r.status_code == 400 and "recovery key" in r.text
    row = rows(account)[old]
    assert row["order"] is None and row["state"] == "active", "nothing changed"
    assert order_of(checkin(account, listen)) is None


def test_an_order_naming_another_device_or_past_its_day_is_refused(two):
    account, old, _, _, _ = two
    other = account.add_device()
    assert send_order(account, old, make_order(account.recovery[0], account.id, other)).status_code == 400
    assert send_order(account, old, make_order(account.recovery[0], account.id, old, days=-1)).status_code == 400
    assert send_order(account, old, b"\x00" * 10 if False else make_order(account.recovery[0], account.id, old)[:-1]).status_code == 400
    assert rows(account)[old]["order"] is None


def test_revoke_now_and_erase_hands_the_order_out_at_the_next_check_in(two):
    account, old, up, listen, _ = two
    blob = make_order(account.recovery[1], account.id, old, mode="now")  # any of the four keys
    r = send_order(account, old, blob)
    assert r.status_code == 200, r.text
    assert r.json()["state"] == "revoked" and r.json()["order"]["delivered"] is None
    # Its upload-only login can no longer upload (revoked), and its check-in
    # is told so (410), as before erase orders: it is never handed the order.
    assert account.client.put(f"/v1/pieces/{piece_id(b'x')}", content=b"x", headers=up).status_code == 410
    assert checkin(account, up).status_code == 410
    assert rows(account)[old]["order"]["delivered"] is None, "not received: the listener has not asked"
    assert order_of(checkin(account, listen)) == blob, "handed to its order-only login"
    row = rows(account)[old]
    assert row["order"]["delivered"] == dbmod.utcnow().date().isoformat()


def test_only_the_order_only_login_is_handed_the_order_and_marks_it_received(two):
    account, old, up, listen, _ = two
    send_order(account, old, make_order(account.recovery[0], account.id, old))
    for _ in range(3):
        assert checkin(account, up).status_code == 410
    assert rows(account)[old]["order"]["delivered"] is None
    oid = rows(account)[old]["order"]["id"]
    rec = make_receipt(Ed25519PrivateKey.generate(), account.id, old, oid)
    assert account.client.post(f"/v1/orders/{oid}/receipt", json={"receipt": b64(rec)}, headers=up).status_code == 404,         "no receipt for an order never handed out"
    with_order = checkin(account, listen)
    assert order_of(with_order) is not None and len(with_order.content) == 256
    assert rows(account)[old]["order"]["delivered"] is not None


def test_an_order_only_login_can_do_nothing_else(two):
    account, old, _, listen, _ = two
    assert checkin(account, listen).status_code == 200
    for method, path, kw in [
        ("put", f"/v1/pieces/{piece_id(b'y')}", {"content": b"y"}),
        ("post", "/v1/log", {"json": {"counter": 1, "record": b64(b"r")}}),
        ("post", "/v1/pieces/missing", {"json": {"ids": []}}),
        ("get", "/v1/log", {}),
        ("get", f"/v1/accounts/{account.id}/devices", {}),
        ("post", "/v1/auth/upload-token", {}),
        ("post", "/v1/auth/order-token", {"json": {"days": 9}}),
        ("get", f"/v1/accounts/{account.id}/escrow", {}),
    ]:
        assert getattr(account.client, method)(path, headers=listen, **kw).status_code == 403, path


def test_every_check_in_answer_has_one_size(two):
    account, old, up, listen, _ = two
    sizes = {len(checkin(account, listen).content), len(checkin(account, up).content)}
    send_order(account, old, make_order(account.recovery[0], account.id, old))
    with_order = checkin(account, listen)
    assert order_of(with_order) is not None
    sizes.add(len(with_order.content))
    assert sizes == {256}, sizes


def test_another_devices_order_is_not_handed_out(two):
    account, old, _, _, _ = two
    third = account.add_device()
    third_listen = token(account, account.login(third), "order", days=30)
    send_order(account, old, make_order(account.recovery[0], account.id, old))
    assert order_of(checkin(account, third_listen)) is None
    # Revoked too, without an order of its own: told it is revoked, never
    # handed the other one.
    account.client.delete(f"/v1/accounts/{account.id}/devices/{third}", headers=account.recovery_header(f"revoke-device:{third}"))
    assert checkin(account, third_listen).status_code == 410
    # Nor can it send a receipt for it.
    oid = rows(account)[old]["order"]["id"]
    r = account.client.post(
        f"/v1/orders/{oid}/receipt", json={"receipt": b64(make_receipt(Ed25519PrivateKey.generate(), account.id, third, oid))}, headers=third_listen
    )
    assert r.status_code == 404


def test_after_drain_the_order_waits_until_the_queue_is_empty(two):
    account, old, up, listen, _ = two
    blob = make_order(account.recovery[0], account.id, old, mode="after-drain")
    assert send_order(account, old, blob).json()["state"] == "restricted"
    assert order_of(checkin(account, up, "waits")) is None
    assert account.client.put(f"/v1/pieces/{piece_id(b'q')}", content=b"q", headers=up).status_code == 201
    assert checkin(account, up, "empty").status_code == 410, "revoked now; the upload login is told so"
    assert rows(account)[old]["state"] == "revoked"
    assert rows(account)[old]["order"]["delivered"] is None
    assert order_of(checkin(account, listen)) == blob


def test_after_drain_the_order_is_handed_out_at_the_deadline(two, clock):
    account, old, up, listen, _ = two
    blob = make_order(account.recovery[0], account.id, old, mode="after-drain", days=60)
    send_order(account, old, blob)
    assert order_of(checkin(account, listen)) is None
    clock.advance(days=15)
    assert order_of(checkin(account, listen)) == blob, "its upload login expired; the order-only one still listens"


def test_a_receipt_is_kept_once_and_shown(two):
    account, old, _, listen, _ = two
    send_order(account, old, make_order(account.recovery[0], account.id, old))
    oid = rows(account)[old]["order"]["id"]
    rk = Ed25519PrivateKey.generate()
    # Not before the order was handed out.
    early = account.client.post(f"/v1/orders/{oid}/receipt", json={"receipt": b64(make_receipt(rk, account.id, old, oid))}, headers=listen)
    assert early.status_code == 404
    checkin(account, listen)
    bad = account.client.post(f"/v1/orders/{oid}/receipt", json={"receipt": b64(b"nonsense")}, headers=listen)
    assert bad.status_code == 400
    first = make_receipt(rk, account.id, old, oid)
    assert account.client.post(f"/v1/orders/{oid}/receipt", json={"receipt": b64(first)}, headers=listen).status_code == 204
    again = make_receipt(rk, account.id, old, oid, steps=1)
    assert account.client.post(f"/v1/orders/{oid}/receipt", json={"receipt": b64(again)}, headers=listen).status_code == 204
    row = rows(account)[old]["order"]
    assert base64.b64decode(row["receipt"]) == first, "the first is kept"
    assert row["receipt_day"] == dbmod.utcnow().date().isoformat()


def test_cancelling_before_it_is_handed_out(two):
    account, old, _, listen, _ = two
    send_order(account, old, make_order(account.recovery[0], account.id, old))
    r = account.client.delete(f"/v1/accounts/{account.id}/devices/{old}/order", headers=account.recovery_header(f"cancel-order:{old}"))
    assert r.status_code == 200 and r.json()["order"]["cancelled"]
    assert checkin(account, listen).status_code == 410, "revoked, and no order"
    assert r.json()["state"] == "revoked", "the revocation stays"


def test_cancelling_after_it_was_handed_out_is_refused(two):
    account, old, _, listen, _ = two
    send_order(account, old, make_order(account.recovery[0], account.id, old))
    checkin(account, listen)
    r = account.client.delete(f"/v1/accounts/{account.id}/devices/{old}/order", headers=account.recovery_header(f"cancel-order:{old}"))
    assert r.status_code == 409


def test_a_newer_order_replaces_one_not_yet_handed_out(two):
    account, old, _, listen, _ = two
    first = make_order(account.recovery[0], account.id, old, mode="after-drain")
    second = make_order(account.recovery[0], account.id, old, mode="now")
    send_order(account, old, first)
    send_order(account, old, second)
    assert order_of(checkin(account, listen)) == second


def test_the_same_order_twice_is_refused(two):
    account, old, _, _, _ = two
    blob = make_order(account.recovery[0], account.id, old)
    assert send_order(account, old, blob).status_code == 200
    assert send_order(account, old, blob).status_code == 409


def test_an_order_without_erase_only_revokes(two):
    account, old, _, listen, _ = two
    r = send_order(account, old, make_order(account.recovery[0], account.id, old, erase=False))
    assert r.status_code == 200 and r.json()["state"] == "revoked" and r.json()["order"] is None
    assert checkin(account, listen).status_code == 410


def test_a_revoked_device_without_an_order_is_still_told_so(two):
    account, old, up, listen, _ = two
    account.client.delete(f"/v1/accounts/{account.id}/devices/{old}", headers=account.recovery_header(f"revoke-device:{old}"))
    assert checkin(account, up).status_code == 410
    assert checkin(account, listen).status_code == 410


def test_an_order_outlives_its_closed_account_for_the_logins_that_can_ask(two, clock):
    account, old, up, listen, old_auth = two
    blob = make_order(account.recovery[0], account.id, old, mode="after-drain", days=200)
    send_order(account, old, blob)
    r = account.client.delete(f"/v1/accounts/{account.id}", headers=account.recovery_header("delete-account"))
    assert r.status_code == 204
    assert order_of(checkin(account, listen)) == blob
    assert checkin(account, up).status_code == 401, "an upload login is gone with the account, as before"
    oid = blob[32:48].hex()
    rec = make_receipt(Ed25519PrivateKey.generate(), account.id, old, oid)
    assert account.client.post(f"/v1/orders/{oid}/receipt", json={"receipt": b64(rec)}, headers=listen).status_code == 204
    assert account.client.post(f"/v1/orders/{'0' * 32}/receipt", json={"receipt": b64(rec)}, headers=listen).status_code == 404
    assert account.client.get("/v1/log", headers=old_auth).status_code == 401, "nothing else of the account"
    clock.advance(days=100)
    assert checkin(account, listen).status_code == 401, "kept only while its login lasts"


def test_an_order_only_login_lasts_what_is_asked_at_most_the_server_limit(two, settings):
    account, old, _, _, old_auth = two
    settings.order_token_max_days = 30
    r = account.client.post("/v1/auth/order-token", json={"days": 400}, headers=account.login(old))
    assert r.status_code == 200
    assert r.json()["expires_in"] <= 30 * 86400


def test_old_databases_gain_the_order_tables(tmp_path):
    path = tmp_path / "old.db"
    make_sessionmaker(f"sqlite:///{path.as_posix()}")
    con = sqlite3.connect(path)
    con.execute("DROP TABLE orders")
    con.execute("DROP TABLE order_tombstones")
    con.commit()
    con.close()
    make_sessionmaker(f"sqlite:///{path.as_posix()}")
    con = sqlite3.connect(path)
    names = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    assert {"orders", "order_tombstones"} <= names
    con.close()
