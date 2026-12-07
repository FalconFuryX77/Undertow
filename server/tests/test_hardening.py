"""What the server gives away or keeps that it shouldn't."""
from __future__ import annotations

import os
from datetime import timedelta

from sqlalchemy import select, update

from app.db import Challenge, Token, make_sessionmaker, utcnow
from conftest import Account, piece_id
from test_api import _lookup, _part_headers


def test_no_docs_or_schema_without_logging_in(client):
    # These pages named the server and listed every route to anyone who found it.
    for path in ("/docs", "/redoc", "/openapi.json"):
        assert client.get(path).status_code == 404, path


def test_piece_id_with_a_trailing_newline_is_refused(phone):
    account, _, auth = phone
    data = os.urandom(64)
    pid = piece_id(data)
    r = account.client.get(f"/v1/uploads/{pid}%0A", headers=auth)
    assert r.status_code == 400, r.text


def test_malformed_piece_digest_is_a_client_error_not_a_crash(phone):
    account, _, auth = phone
    data = os.urandom(2000)
    pid = piece_id(data)
    for bad in ("sha-256=:AAA:", "sha-256=:QUJD:"):  # not base64; base64 of 3 bytes
        h = {**_part_headers(auth, 0, len(data), data), "Piece-Digest": bad}
        r = account.client.patch(f"/v1/uploads/{pid}", content=data, headers=h)
        assert r.status_code == 400, (bad, r.status_code, r.text)


def test_expired_logins_and_challenges_are_deleted(settings, phone):
    account, dev, _ = phone
    db = make_sessionmaker(settings.db_url)()
    try:
        assert len(db.scalars(select(Token)).all()) >= 1
        account.nonce()  # an unused challenge
        long_ago = utcnow() - timedelta(days=1)
        db.execute(update(Token).values(expires_at=long_ago))
        db.execute(update(Challenge).values(expires_at=long_ago))
        db.commit()
        # The next sign-in clears everything that has expired.
        account.login(dev)
        db.expire_all()
        tokens = db.scalars(select(Token)).all()
        assert len(tokens) == 1 and tokens[0].expires_at > utcnow()
        assert db.scalars(select(Challenge)).all() == []
    finally:
        db.close()


def test_lookup_lists_accounts_oldest_day_first(client, settings):
    # Two accounts under the same recovery keys ("start over" does this).
    first = Account(client)
    import app.main  # noqa: F401  (the route is the thing under test)

    body_keys = first.recovery
    second = Account.__new__(Account)
    second.client, second.recovery, second.devices = client, body_keys, {}
    from conftest import b64, pub_bytes

    r = client.post(
        "/v1/accounts",
        json={"recovery_keys": [b64(pub_bytes(k)) for k in body_keys], "escrow": [b64(os.urandom(128)) for _ in range(4)]},
    )
    assert r.status_code == 201, r.text
    second.id = r.json()["account_id"]
    # Dates are kept to the day (Stage 4b): two accounts made the same day
    # can't be told apart by age. One made a day earlier is listed first.
    from app.db import Account as AccountRow

    db = make_sessionmaker(settings.db_url)()
    try:
        row = db.get(AccountRow, first.id)
        row.created_at = row.created_at - timedelta(days=1)
        db.commit()
    finally:
        db.close()
    for _ in range(5):
        assert _lookup(client, body_keys[0]).json()["accounts"] == [first.id, second.id]
