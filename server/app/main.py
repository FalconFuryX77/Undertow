"""Sync server API (v1). Design: docs/SYNC_DESIGN.md §7.

The server is deliberately dumb: it stores opaque, content-named pieces and an
append-only log of opaque records, and enforces only authentication, quotas,
per-device log ordering and (optionally) append-only retention.
"""


import base64
import hashlib
import json
import os
import time
import re
from datetime import timedelta
from pathlib import Path
from typing import Annotated

from fastapi import Depends, FastAPI, Header, HTTPException, Query, Request, Response
from pydantic import BaseModel, Field
from sqlalchemy import String, cast, delete, func, select, update
from sqlalchemy import delete as sa_delete
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import Session
from starlette.concurrency import run_in_threadpool
from starlette.requests import ClientDisconnect

from .blobstore import BlobStore, LocalBlobStore, S3BlobStore
from .config import Settings
from .db import (
    Account,
    Challenge,
    Device,
    LogRecord,
    Order,
    OrderTombstone,
    Piece,
    PieceAside,
    Token,
    coarse_expiry,
    make_sessionmaker,
    utcday,
    utcnow,
)
from .orders import ORDER_LEN, order_signed_by, parse_order, receipt_names
from .security import (
    b64d,
    b64e,
    hash_token,
    is_valid_public_key,
    new_id,
    new_nonce,
    new_token,
    signed_message,
    verify_signature,
)

# \Z, not $: "$" also matches just before a trailing newline.
PIECE_ID = re.compile(r"[0-9a-f]{64}\Z")
MAX_MISSING_BATCH = 1000
MAX_PAGE = 1000


# ─── Request / response bodies ───────────────────────────────────────────


class CreateAccount(BaseModel):
    invite_code: str | None = None
    recovery_keys: list[str]
    escrow: list[str]
    append_only: bool | None = None


class ChallengeRequest(BaseModel):
    account_id: str


class TokenRequest(BaseModel):
    account_id: str
    device_id: str
    nonce: str
    signature: str


class AddDevice(BaseModel):
    public_key: str


class MissingRequest(BaseModel):
    ids: list[str] = Field(max_length=MAX_MISSING_BATCH)


class DeleteRequest(BaseModel):
    ids: list[str] = Field(max_length=MAX_MISSING_BATCH)


class AppendLog(BaseModel):
    counter: int
    record: str


# ─── App factory ─────────────────────────────────────────────────────────


MAX_OPEN_UPLOADS = 64
LOG_HEADROOM_BYTES = 16 * 1024 * 1024
STAGING_TTL_SECONDS = 24 * 3600


def _clean_staging(folder: Path, remove_all: bool = False) -> None:
    """Deletes partial uploads untouched for a day (or all of them)."""
    if not folder.is_dir():
        return
    cutoff = float("inf") if remove_all else time.time() - STAGING_TTL_SECONDS
    for f in folder.iterdir():
        try:
            if f.stat().st_mtime < cutoff:
                f.unlink()
        except OSError:
            pass


class _BodyLimit:
    """ASGI middleware: refuses a request body over the limit for its path,
    by Content-Length up front and by counting what actually arrives."""

    def __init__(self, app, limit_for):
        self.app = app
        self.limit_for = limit_for

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        limit = self.limit_for(scope["path"])
        for k, v in scope.get("headers", []):
            if k == b"content-length":
                try:
                    too_big = int(v) > limit
                except ValueError:
                    too_big = True
                if too_big:
                    await send({"type": "http.response.start", "status": 413,
                                "headers": [(b"content-type", b"application/json")]})
                    await send({"type": "http.response.body", "body": b'{"detail":"request too large"}'})
                    return
        seen = 0

        async def limited():
            nonlocal seen
            msg = await receive()
            if msg["type"] == "http.request":
                seen += len(msg.get("body", b""))
                if seen > limit:
                    raise HTTPException(413, "request too large")
            return msg

        await self.app(scope, limited, send)


def create_app(settings: Settings | None = None, blobs: BlobStore | None = None) -> FastAPI:
    settings = settings or Settings()
    SessionLocal = make_sessionmaker(settings.db_url)
    if blobs is None:
        blobs = (
            S3BlobStore(settings.s3_endpoint, settings.s3_bucket, settings.s3_access_key, settings.s3_secret_key)
            if settings.s3_endpoint
            else LocalBlobStore(settings.blob_dir)
        )

    if not settings.invite_codes or "dev-invite" in settings.invite_codes:
        import logging

        logging.getLogger("uvicorn.error").warning(
            "SYNC_INVITE_CODES is %s: anyone who can reach this server can create accounts. "
            "Set it to a secret of your own before exposing the server.",
            "empty" if not settings.invite_codes else "the development code 'dev-invite'",
        )
    # No interactive docs or schema: they would tell anyone who finds the
    # address what this server is and list every route, without logging in.
    app = FastAPI(title="server", version="1", docs_url=None, redoc_url=None, openapi_url=None)
    app.state.settings = settings
    app.state.blobs = blobs

    # Bodies are capped before anything reads them, including on endpoints
    # that read the body before checking auth: without this, anyone could
    # make the server buffer arbitrarily large requests in memory.
    piece_limit = settings.max_piece_bytes + 4096
    log_limit = settings.max_piece_bytes * 4 // 3 + 4096  # base64 in JSON

    def body_limit(path: str) -> int:
        if path.startswith("/v1/pieces/") and not path.startswith("/v1/pieces/missing") \
                and not path.startswith("/v1/pieces/delete"):
            return piece_limit
        if path.startswith("/v1/uploads/"):
            return piece_limit
        if path == "/v1/log":
            return log_limit
        if path.startswith("/v1/pieces/missing") or path.startswith("/v1/pieces/delete"):
            return 256 * 1024
        return 64 * 1024

    app.add_middleware(_BodyLimit, limit_for=body_limit)

    @app.exception_handler(ClientDisconnect)
    async def _client_gone(request: Request, exc: ClientDisconnect):
        # The phone lost signal mid-upload. Nothing was stored (pieces are only
        # recorded after the full body arrives); the client will ask what's
        # missing next time. Not an error.
        return Response(status_code=499)

    def get_db():
        db = SessionLocal()
        try:
            yield db
        finally:
            db.close()

    DB = Annotated[Session, Depends(get_db)]

    # ── helpers ──

    def account_or_404(db: Session, account_id: str) -> Account:
        acct = db.get(Account, account_id)
        if acct is None:
            raise HTTPException(404, "unknown account")
        return acct

    def consume_challenge(db: Session, account_id: str, nonce: str) -> None:
        ch = db.get(Challenge, nonce)
        if ch is None or ch.account_id != account_id:
            raise HTTPException(401, "unknown or used challenge")
        db.delete(ch)  # single use, even if the signature turns out bad
        db.commit()
        if ch.expires_at < utcnow():
            raise HTTPException(401, "challenge expired")

    def require_recovery(db: Session, acct: Account, header: str | None, op: str, body: bytes) -> None:
        """X-Recovery-Auth: <key index>.<nonce>.<base64 signature>"""
        if not header:
            raise HTTPException(401, "recovery signature required")
        try:
            idx_s, nonce, sig_b64 = header.split(".", 2)
            idx = int(idx_s)
            sig = b64d(sig_b64)
            pub = b64d(acct.recovery_keys[idx])
        except (ValueError, IndexError):
            raise HTTPException(401, "malformed recovery signature")
        consume_challenge(db, acct.id, nonce)
        if not verify_signature(pub, sig, signed_message(op, acct.id, nonce, body)):
            raise HTTPException(401, "bad recovery signature")

    def settle(db: Session, dev: Device) -> None:
        """A restricted device whose time is up is revoked (Stage 4d), on
        the day its time ran out. Done whenever the device is looked at;
        nothing runs on a timer."""
        if dev.revoked_at is None and dev.revoke_by is not None and dev.revoke_by <= utcnow():
            dev.revoked_at = utcday(dev.revoke_by)
            revoked_now(db, dev)
            db.commit()

    def pending_order(db: Session, dev: Device) -> Order | None:
        """The erase order waiting for [dev] (Stage 4d): not cancelled, not
        past its day. One at a time: a newer one cancels the older."""
        return db.scalars(
            select(Order)
            .where(
                Order.device_id == dev.id,
                Order.cancelled_at.is_(None),
                Order.valid_until >= utcday(),
            )
            .order_by(Order.created_at.desc())
            .limit(1)
        ).first()

    def revoked_now(db: Session, dev: Device) -> None:
        """What goes when a device is revoked: its full logins. Its other
        logins stay until they expire, refused (410), so that its locked
        phone hears it is revoked. An erase order (Stage 4d) is handed only
        to its order-only login, the one its listener holds."""
        db.execute(delete(Token).where(Token.device_id == dev.id, Token.scope == "full"))

    def state_of(dev: Device) -> str:
        if dev.revoked_at is not None:
            return "revoked"
        return "restricted" if dev.restricted_at is not None else "active"

    def _device_token(db: Session, authorization: str | None) -> tuple[Token, Device]:
        if not authorization or not authorization.startswith("Bearer "):
            raise HTTPException(401, "bearer token required")
        tok = db.get(Token, hash_token(authorization[7:]))
        if tok is None:
            raise HTTPException(401, "invalid or expired token")
        dev = db.get(Device, tok.device_id)
        if dev is None:
            raise HTTPException(401, "invalid or expired token")
        settle(db, dev)
        # Stage 4d: a revoked device is told so, distinctly from an expired
        # login, so that its locked phone stops for good instead of trying
        # again every 15 minutes until the login expires. Only the holder
        # of one of the device's logins ever hears it. Its upload-only
        # logins are kept until they expire for that reason (refused).
        if dev.revoked_at is not None:
            raise HTTPException(410, "device revoked")
        if tok.expires_at < utcnow():
            raise HTTPException(401, "invalid or expired token")
        return tok, dev

    def require_device(
        db: DB, authorization: Annotated[str | None, Header()] = None
    ) -> tuple[str, str]:
        tok, dev = _device_token(db, authorization)
        if tok.scope != "full":
            raise HTTPException(403, "this token can only upload")
        if dev.restricted_at is not None:
            raise HTTPException(403, "device restricted")
        return tok.account_id, tok.device_id

    def require_uploader(
        db: DB, authorization: Annotated[str | None, Header()] = None
    ) -> tuple[str, str, str]:
        tok, dev = _device_token(db, authorization)
        # Only the two scopes that may add anything: a login of any other
        # scope (Stage 4d: none yet, but the next stage adds one that may
        # only ask for orders) uploads nothing.
        if tok.scope == "full" and dev.restricted_at is None:
            return tok.account_id, tok.device_id, "full"
        if tok.scope == "upload":
            return tok.account_id, tok.device_id, "upload"
        raise HTTPException(403, "this token can not upload")

    def listener(db: Session, authorization: str | None) -> tuple[Token | None, Device | None, OrderTombstone | None]:
        """For the check-in and the receipt (Stage 4d): any of the device's
        logins (full, upload-only, order-only), also from a revoked device,
        which may have an order waiting; or, for an account closed since, a
        login an order was kept for."""
        if not authorization or not authorization.startswith("Bearer "):
            raise HTTPException(401, "bearer token required")
        h = hash_token(authorization[7:])
        tok = db.get(Token, h)
        if tok is None:
            tomb = db.get(OrderTombstone, h)
            if tomb is not None and tomb.expires_at >= utcnow():
                return None, None, tomb
            raise HTTPException(401, "invalid or expired token")
        dev = db.get(Device, tok.device_id)
        if dev is None or tok.expires_at < utcnow():
            raise HTTPException(401, "invalid or expired token")
        if tok.scope not in ("full", "upload", "order"):
            raise HTTPException(403, "this token can not check in")
        settle(db, dev)
        if tok.scope == "full" and dev.restricted_at is not None and dev.revoked_at is None:
            raise HTTPException(403, "device restricted")
        return tok, dev, None

    # Everything, or (Uploader) only adding pieces and log records. An
    # Uploader is (account, device, scope): "full" or "upload".
    Caller = Annotated[tuple[str, str], Depends(require_device)]
    Uploader = Annotated[tuple[str, str, str], Depends(require_uploader)]

    def check_piece_id(piece_id: str) -> None:
        if not PIECE_ID.match(piece_id):
            raise HTTPException(400, "piece id must be 64 lowercase hex characters")

    # ── health ──

    @app.get("/health")
    def health():
        return {"ok": True}

    # ── accounts & auth ──

    @app.post("/v1/accounts", status_code=201)
    def create_account(body: CreateAccount, db: DB):
        if settings.invite_codes and body.invite_code not in settings.invite_codes:
            raise HTTPException(403, "invite code required")
        if len(body.recovery_keys) != settings.recovery_keys:
            raise HTTPException(400, f"exactly {settings.recovery_keys} recovery keys required")
        if len(body.escrow) != settings.escrow_slots:
            raise HTTPException(400, f"exactly {settings.escrow_slots} escrow slots required")
        try:
            keys = [b64d(k) for k in body.recovery_keys]
            escrow = [b64d(e) for e in body.escrow]
        except ValueError:
            raise HTTPException(400, "invalid base64")
        if not all(is_valid_public_key(k) for k in keys):
            raise HTTPException(400, "recovery keys must be Ed25519 public keys")
        if any(len(e) != settings.escrow_slot_bytes for e in escrow):
            raise HTTPException(400, f"escrow slots must be {settings.escrow_slot_bytes} bytes")
        acct = Account(
            id=new_id(),
            recovery_keys=[b64e(k) for k in keys],
            escrow=[b64e(e) for e in escrow],
            # A client may ask for append-only, but can't opt out of the
            # operator's default (a seized phone creating accounts mustn't
            # get deletable ones).
            append_only=settings.append_only_default or bool(body.append_only),
        )
        db.add(acct)
        db.commit()
        return {"account_id": acct.id, "append_only": acct.append_only}

    def purge_expired(db) -> None:
        """Expired logins and challenges are useless to the server, and kept
        they are a record of every time a phone signed in."""
        now = utcnow()
        db.execute(sa_delete(Token).where(Token.expires_at < now))
        db.execute(sa_delete(Challenge).where(Challenge.expires_at < now))
        db.execute(sa_delete(OrderTombstone).where(OrderTombstone.expires_at < now))

    @app.post("/v1/challenges")
    def challenge(body: ChallengeRequest, db: DB):
        account_or_404(db, body.account_id)
        purge_expired(db)
        nonce = new_nonce()
        db.add(
            Challenge(
                nonce=nonce,
                account_id=body.account_id,
                expires_at=utcnow() + timedelta(seconds=settings.challenge_ttl_seconds),
            )
        )
        db.commit()
        return {"nonce": nonce, "expires_in": settings.challenge_ttl_seconds}

    @app.post("/v1/auth/token")
    def login(body: TokenRequest, db: DB):
        account_or_404(db, body.account_id)
        consume_challenge(db, body.account_id, body.nonce)
        dev = db.get(Device, body.device_id)
        if dev is None or dev.account_id != body.account_id:
            raise HTTPException(401, "unknown or revoked device")
        try:
            sig = b64d(body.signature)
        except ValueError:
            raise HTTPException(401, "bad signature")
        msg = signed_message(f"login:{dev.id}", body.account_id, body.nonce, b"")
        if not verify_signature(dev.public_key, sig, msg):
            raise HTTPException(401, "bad signature")
        # Only after the device's own signature: whether a device is
        # revoked or restricted is told to that device alone (Stage 4d).
        settle(db, dev)
        if dev.revoked_at is not None:
            raise HTTPException(410, "device revoked")
        if dev.restricted_at is not None:
            raise HTTPException(403, "device restricted")
        token = new_token()
        db.add(
            Token(
                token_hash=hash_token(token),
                account_id=body.account_id,
                device_id=dev.id,
                expires_at=utcnow() + timedelta(seconds=settings.token_ttl_seconds),
            )
        )
        db.commit()
        return {"token": token, "expires_in": settings.token_ttl_seconds}

    @app.post("/v1/auth/upload-token")
    def upload_token(caller: Caller, db: DB):
        """A long-lived token that can only upload (see Token.scope), for a
        phone to keep while its vault is locked. Needs a full token."""
        token = new_token()
        now = utcnow()
        # Not to the second: kept for days, that would date the unlock that
        # asked for it. Rounded down, so it never lasts longer than set.
        expires = coarse_expiry(settings.upload_token_ttl_seconds, now)
        db.add(
            Token(
                token_hash=hash_token(token),
                account_id=caller[0],
                device_id=caller[1],
                expires_at=expires,
                scope="upload",
            )
        )
        db.commit()
        return {"token": token, "expires_in": max(0, int((expires - now).total_seconds()))}

    class OrderTokenRequest(BaseModel):
        #: How long the locked phone keeps listening for an order without
        #: its vault being opened online (the phone's own setting).
        days: int = Field(default=90, ge=1, le=3650)

    @app.post("/v1/auth/order-token")
    def order_token(body: OrderTokenRequest, caller: Caller, db: DB):
        """Stage 4d: a login that can only check in and send a receipt, for
        the locked phone to listen for an erase order with. Needs a full
        login. Lasts the days asked, at most the server's limit, rounded
        down to the day."""
        days = min(body.days, settings.order_token_max_days)
        token = new_token()
        now = utcnow()
        expires = coarse_expiry(days * 86400, now)
        db.add(Token(token_hash=hash_token(token), account_id=caller[0], device_id=caller[1], expires_at=expires, scope="order"))
        db.commit()
        return {"token": token, "expires_in": max(0, int((expires - now).total_seconds()))}

    @app.delete("/v1/auth/order-token", status_code=204)
    def revoke_order_tokens(caller: Caller, db: DB):
        """Every order-only login of the calling device stops working."""
        db.execute(delete(Token).where(Token.device_id == caller[1], Token.scope == "order"))
        db.commit()

    @app.delete("/v1/auth/upload-token", status_code=204)
    def revoke_upload_tokens(caller: Caller, db: DB):
        """Every upload-only token of the calling device stops working."""
        db.execute(delete(Token).where(Token.device_id == caller[1], Token.scope == "upload"))
        db.commit()

    # ── devices (recovery-key operations) ──

    @app.post("/v1/accounts/{account_id}/devices", status_code=201)
    async def add_device(
        account_id: str,
        request: Request,
        db: DB,
        x_recovery_auth: Annotated[str | None, Header()] = None,
    ):
        raw = await request.body()
        acct = account_or_404(db, account_id)
        require_recovery(db, acct, x_recovery_auth, "add-device", raw)
        try:
            pub = b64d(AddDevice.model_validate_json(raw).public_key)
        except ValueError:
            raise HTTPException(400, "invalid public key")
        if not is_valid_public_key(pub):
            raise HTTPException(400, "invalid public key")
        dev = Device(id=new_id(), account_id=account_id, public_key=pub)
        db.add(dev)
        db.commit()
        return {"device_id": dev.id}

    @app.get("/v1/accounts/{account_id}/devices")
    def list_devices(account_id: str, caller: Caller, db: DB):
        if caller[0] != account_id:
            raise HTTPException(404, "unknown account")
        rows = db.scalars(
            select(Device).where(Device.account_id == account_id).order_by(Device.created_at, Device.id)
        ).all()
        # The day each device last added to the log: records are dated to
        # the day boundary after they arrived, so the day before that.
        last = dict(
            db.execute(
                select(LogRecord.device_id, func.max(LogRecord.created_at))
                .where(LogRecord.account_id == account_id)
                .group_by(LogRecord.device_id)
            ).all()
        )
        for d in rows:
            settle(db, d)
        return [device_row(d, last.get(d.id), latest_order(db, d.id)) for d in rows]

    def latest_order(db: Session, device_id: str) -> Order | None:
        return db.scalars(
            select(Order).where(Order.device_id == device_id).order_by(Order.created_at.desc(), Order.id).limit(1)
        ).first()

    def order_row(o: Order | None) -> dict | None:
        if o is None:
            return None
        day = lambda t: t.date().isoformat() if t else None  # noqa: E731
        return {
            "id": o.id,
            "mode": o.mode,
            "ordered": day(o.created_at),
            "valid_until": day(o.valid_until),
            "delivered": day(o.delivered_at),
            "cancelled": day(o.cancelled_at),
            "receipt": b64e(o.receipt) if o.receipt else None,
            "receipt_day": day(o.receipt_at),
        }

    def device_row(d: Device, last_record: "datetime | None" = None, order: Order | None = None) -> dict:
        return {
            # Stage 4d: the latest erase order for it, if any.
            "order": order_row(order),
            "device_id": d.id,
            "created_at": d.created_at.isoformat(),
            "revoked": d.revoked_at is not None,
            "revoked_at": d.revoked_at.isoformat() if d.revoked_at else None,
            # Stage 4d: "active", "restricted" or "revoked"; for a restricted
            # device, the day it is revoked at the latest.
            "state": state_of(d),
            "revoke_by": d.revoke_by.isoformat() if d.revoke_by and d.revoked_at is None else None,
            "last_sent": utcday(last_record - timedelta(days=1)).date().isoformat() if last_record else None,
        }

    @app.delete("/v1/accounts/{account_id}/devices/{device_id}", status_code=204)
    async def revoke_device(
        account_id: str,
        device_id: str,
        request: Request,
        db: DB,
        x_recovery_auth: Annotated[str | None, Header()] = None,
    ):
        raw = await request.body()
        acct = account_or_404(db, account_id)
        require_recovery(db, acct, x_recovery_auth, f"revoke-device:{device_id}", raw)
        dev = db.get(Device, device_id)
        if dev is None or dev.account_id != account_id:
            raise HTTPException(404, "unknown device")
        settle(db, dev)
        # Revoking again keeps the day it was first revoked (Stage 4d: before,
        # every repeat moved it to today).
        if dev.revoked_at is None:
            dev.revoked_at = utcday()
        # Its other logins stay until they expire, refused with "device
        # revoked", so its locked phone hears that and stops (Stage 4d).
        revoked_now(db, dev)
        db.commit()
        return Response(status_code=204)

    def restrict(db: Session, dev: Device) -> None:
        """See restrict_device. Not committed."""
        if dev.revoked_at is not None or dev.restricted_at is not None:
            return
        now = utcnow()
        latest = db.scalar(
            select(func.max(Token.expires_at)).where(
                Token.device_id == dev.id, Token.scope == "upload", Token.expires_at > now
            )
        )
        cap = coarse_expiry(settings.upload_token_ttl_seconds, now)
        dev.restricted_at = utcday(now)
        db.execute(delete(Token).where(Token.device_id == dev.id, Token.scope == "full"))
        if latest is None:
            dev.revoked_at = utcday(now)  # nothing left that could send
            revoked_now(db, dev)
        else:
            dev.revoke_by = min(latest, cap)

    @app.post("/v1/accounts/{account_id}/devices/{device_id}/restrict")
    async def restrict_device(
        account_id: str,
        device_id: str,
        request: Request,
        db: DB,
        x_recovery_auth: Annotated[str | None, Header()] = None,
    ):
        """Stage 4d: "revoke after it has sent what it holds". Recovery key
        only. At once, the device gets no full login (reading, listing,
        deleting, renewing its upload login); its upload-only logins keep
        working until the last of them expires (at most the upload login's
        lifetime), or until it reports its queue empty (/v1/checkin); then
        it is revoked. A device with no upload login is revoked at once.
        Repeating it changes nothing; a revoked device stays revoked."""
        raw = await request.body()
        acct = account_or_404(db, account_id)
        require_recovery(db, acct, x_recovery_auth, f"restrict-device:{device_id}", raw)
        dev = db.get(Device, device_id)
        if dev is None or dev.account_id != account_id:
            raise HTTPException(404, "unknown device")
        settle(db, dev)
        restrict(db, dev)
        db.commit()
        return device_row(dev, order=latest_order(db, dev.id))

    class Checkin(BaseModel):
        #: "empty": the locked phone's queue has nothing left to send.
        #: Anything else (the phone sends "waits", the same length) reports
        #: nothing. Unknown fields are ignored, so later versions can add.
        queue: str | None = Field(default=None, max_length=16)

    #: Every answer to a check-in is this long, with an order or without.
    CHECKIN_ANSWER = 256

    def checkin_answer(order: bytes | None) -> Response:
        body = {"order": b64e(order) if order else "", "p": ""}
        body["p"] = "0" * (CHECKIN_ANSWER - len(json.dumps(body, separators=(",", ":"))))
        return Response(content=json.dumps(body, separators=(",", ":")), media_type="application/json")

    @app.post("/v1/checkin")
    def checkin(
        body: Checkin,
        db: DB,
        authorization: Annotated[str | None, Header()] = None,
    ):
        """The locked phone's check-in, with any of its logins (Stage 4d).

        - A restricted device that reports its queue empty has sent what it
          held: it is revoked now.
        - A revoked device's order-only login (its listener's) gets an
          erase order waiting for it (and the day it was first handed out is
          noted). Any other of its logins, or one without an order, is told
          it is revoked (410), so that it stops (its upload pass then has the
          listener check in).
        - Any other gets no order. The answer, with an order or without, is
          always CHECKIN_ANSWER bytes of JSON.
        - A login an order was kept for when its account was closed gets
          that order."""
        tok, dev, tomb = listener(db, authorization)
        if tomb is not None:
            return checkin_answer(tomb.blob)
        if body.queue == "empty" and dev.restricted_at is not None and dev.revoked_at is None:
            dev.revoked_at = utcday()
            revoked_now(db, dev)
            db.commit()
        if dev.revoked_at is not None:
            # Only the listener's login is handed the order (and only then is
            # it "received"); any other login is told it is revoked, as before.
            order = pending_order(db, dev) if tok.scope == "order" else None
            if order is None:
                raise HTTPException(410, "device revoked")
            if order.delivered_at is None:
                order.delivered_at = utcday()
                db.commit()
            return checkin_answer(order.blob)
        return checkin_answer(None)

    class ReceiptBody(BaseModel):
        receipt: str = Field(max_length=256)

    @app.post("/v1/orders/{order_id}/receipt", status_code=204)
    def order_receipt(
        order_id: str,
        body: ReceiptBody,
        db: DB,
        authorization: Annotated[str | None, Header()] = None,
    ):
        """The erased phone's receipt for an order it was handed (Stage 4d),
        with any of its logins. Kept as sent (the first one), with its day:
        only the new phone can check its signature. For an account closed
        since, it is taken and kept nowhere (nobody could read it)."""
        tok, dev, tomb = listener(db, authorization)
        try:
            raw = b64d(body.receipt)
        except ValueError:
            raise HTTPException(400, "invalid base64")
        if tomb is not None:
            if tomb.order_id != order_id:
                raise HTTPException(404, "no such order")
            return Response(status_code=204)
        order = db.get(Order, order_id)
        if order is None or order.device_id != dev.id or order.delivered_at is None:
            raise HTTPException(404, "no such order")
        if not receipt_names(raw, order.account_id, dev.id, order_id):
            raise HTTPException(400, "not a receipt for this order")
        if order.receipt is None:
            order.receipt = raw
            order.receipt_at = utcday()
            db.commit()
        return Response(status_code=204)

    class OrderBody(BaseModel):
        order: str = Field(max_length=256)

    @app.post("/v1/accounts/{account_id}/devices/{device_id}/order")
    async def order_device(
        account_id: str,
        device_id: str,
        request: Request,
        db: DB,
        x_recovery_auth: Annotated[str | None, Header()] = None,
    ):
        """Stage 4d: revoke a device now or after it has sent what it holds,
        as the order says, and (if it says so) erase it: the order waits for
        the device until it is revoked, and is handed to it at its next
        check-in. Recovery key only, twice over: the request is signed with
        it, and so is the order, which the server checks against the
        account's recovery keys before storing it. A newer order for the
        device cancels an older one not yet handed out."""
        raw = await request.body()
        acct = account_or_404(db, account_id)
        require_recovery(db, acct, x_recovery_auth, f"order-device:{device_id}", raw)
        try:
            blob = b64d(OrderBody.model_validate_json(raw).order)
            o = parse_order(blob)
        except ValueError:
            raise HTTPException(400, "not an order")
        if o.account != account_id or o.device != device_id:
            raise HTTPException(400, "the order names another account or device")
        if not any(order_signed_by(blob, b64d(k)) for k in acct.recovery_keys):
            raise HTTPException(400, "the order is not signed with this account's recovery key")
        if o.valid_until < utcday():
            raise HTTPException(400, "the order has expired")
        dev = db.get(Device, device_id)
        if dev is None or dev.account_id != account_id:
            raise HTTPException(404, "unknown device")
        if db.get(Order, o.order_id) is not None:
            raise HTTPException(409, "that order exists")
        settle(db, dev)
        if o.erase:
            for old in db.scalars(
                select(Order).where(Order.device_id == device_id, Order.cancelled_at.is_(None), Order.delivered_at.is_(None))
            ).all():
                old.cancelled_at = utcday()
            db.add(
                Order(
                    id=o.order_id,
                    account_id=account_id,
                    device_id=device_id,
                    blob=blob,
                    mode=o.mode,
                    valid_until=o.valid_until,
                )
            )
            db.flush()
        if o.mode == "now":
            if dev.revoked_at is None:
                dev.revoked_at = utcday()
            revoked_now(db, dev)
        else:
            restrict(db, dev)
            if dev.revoked_at is not None:
                revoked_now(db, dev)
        db.commit()
        return device_row(dev, order=latest_order(db, dev.id))

    @app.delete("/v1/accounts/{account_id}/devices/{device_id}/order")
    async def cancel_order(
        account_id: str,
        device_id: str,
        request: Request,
        db: DB,
        x_recovery_auth: Annotated[str | None, Header()] = None,
    ):
        """Cancels the erase order waiting for a device, if it has not been
        handed out yet (Stage 4d; recovery key only). The revocation stays.
        A server that kept a copy could still hand it out until its day:
        cancelling needs the server's cooperation."""
        raw = await request.body()
        acct = account_or_404(db, account_id)
        require_recovery(db, acct, x_recovery_auth, f"cancel-order:{device_id}", raw)
        dev = db.get(Device, device_id)
        if dev is None or dev.account_id != account_id:
            raise HTTPException(404, "unknown device")
        order = pending_order(db, dev)
        if order is None:
            raise HTTPException(404, "no order waiting")
        if order.delivered_at is not None:
            raise HTTPException(409, "already handed out")
        order.cancelled_at = utcday()
        db.commit()
        return device_row(dev, order=latest_order(db, dev.id))

    # ── finding and closing accounts (recovery-key operations) ──

    class Lookup(BaseModel):
        public_key: str = Field(max_length=64)
        #: A challenge from /v1/recovery/challenge (Stage 4b), or, from
        #: older apps, the current time.
        nonce: str | None = Field(default=None, max_length=64)
        ts: int | None = None
        signature: str = Field(max_length=128)

    LOOKUP_ACCOUNT = "-"
    LOOKUP_SEEN = "~lookup"  # signatures over a time, already used once

    @app.post("/v1/recovery/challenge")
    def lookup_challenge(db: DB):
        """A single-use challenge for /v1/recovery/lookup, which has no
        account to ask one for."""
        purge_expired(db)
        nonce = new_nonce()
        db.add(
            Challenge(
                nonce=nonce,
                account_id=LOOKUP_ACCOUNT,
                expires_at=utcnow() + timedelta(seconds=settings.challenge_ttl_seconds),
            )
        )
        db.commit()
        return {"nonce": nonce, "expires_in": settings.challenge_ttl_seconds}

    @app.post("/v1/recovery/lookup")
    def lookup_accounts(body: Lookup, db: DB):
        """Which accounts list this recovery key. The request is signed with
        the key itself, over a single-use challenge, so only someone holding
        the recovery secret can ask, and a request seen once (by whoever
        could read it) can't be sent again. A new phone then needs only the
        server address and the recovery code.

        Apps before Stage 4b sign over the current time instead; that is
        still taken, once: the same signature again is refused."""
        try:
            pub = b64d(body.public_key)
            sig = b64d(body.signature)
        except ValueError:
            raise HTTPException(400, "invalid encoding")
        pub_b64 = b64e(pub)
        if body.nonce is not None:
            consume_challenge(db, LOOKUP_ACCOUNT, body.nonce)
            signed_over = body.nonce
        elif body.ts is not None:
            if abs(int(time.time()) - body.ts) > 300:
                raise HTTPException(401, "stale lookup")
            signed_over = str(body.ts)
        else:
            raise HTTPException(400, "nonce required")
        if not verify_signature(pub, sig, signed_message(f"lookup:{pub_b64}", LOOKUP_ACCOUNT, signed_over, b"")):
            raise HTTPException(401, "bad signature")
        if body.nonce is None:
            # Remembered until the time it was signed over is stale anyway.
            seen = hashlib.sha256(b"lookup|" + pub + b"|" + signed_over.encode() + b"|" + sig).hexdigest()
            if db.get(Challenge, seen) is not None:
                raise HTTPException(401, "this lookup was already used")
            purge_expired(db)
            db.add(Challenge(nonce=seen, account_id=LOOKUP_SEEN, expires_at=utcnow() + timedelta(seconds=660)))
            try:
                db.commit()
            except IntegrityError:
                db.rollback()
                raise HTTPException(401, "this lookup was already used")
        # Oldest first, always: the app takes the newest when there are two.
        rows = db.scalars(
            select(Account)
            .where(cast(Account.recovery_keys, String).like(f"%{pub_b64}%"))
            .order_by(Account.created_at, Account.id)
        ).all()
        return {"accounts": [a.id for a in rows if pub_b64 in a.recovery_keys]}

    @app.delete("/v1/accounts/{account_id}", status_code=204)
    async def delete_account(
        account_id: str,
        request: Request,
        db: DB,
        x_recovery_auth: Annotated[str | None, Header()] = None,
    ):
        """Deletes the account and everything stored in it. Recovery key only:
        after a phone is seized, the owner starts a fresh account and closes
        this one, which the seized phone's credentials belonged to."""
        raw = await request.body()
        acct = account_or_404(db, account_id)
        require_recovery(db, acct, x_recovery_auth, "delete-account", raw)

        def _delete() -> None:
            # Stage 4d: an erase order not yet handed out outlives the account
            # ("Start over"), kept under the device's remaining logins only.
            now = utcnow()
            for o in db.scalars(
                select(Order).where(
                    Order.account_id == account_id,
                    Order.cancelled_at.is_(None),
                    Order.delivered_at.is_(None),
                    Order.valid_until >= utcday(),
                )
            ).all():
                for t in db.scalars(
                    select(Token).where(
                        Token.device_id == o.device_id, Token.scope == "order", Token.expires_at > now
                    )
                ).all():
                    if db.get(OrderTombstone, t.token_hash) is None:
                        db.add(OrderTombstone(token_hash=t.token_hash, order_id=o.id, blob=o.blob, expires_at=t.expires_at))
            db.execute(delete(Order).where(Order.account_id == account_id))
            for pid in db.scalars(select(Piece.id).where(Piece.account_id == account_id)).all():
                blobs.delete(account_id, pid)
            delete_asides(db, account_id)
            db.execute(delete(Piece).where(Piece.account_id == account_id))
            db.execute(delete(LogRecord).where(LogRecord.account_id == account_id))
            db.execute(delete(Token).where(Token.account_id == account_id))
            db.execute(delete(Challenge).where(Challenge.account_id == account_id))
            db.execute(delete(Device).where(Device.account_id == account_id))
            db.delete(acct)
            db.commit()
            _clean_staging(staging_root / account_id, remove_all=True)

        await run_in_threadpool(_delete)
        return Response(status_code=204)

    # ── escrow ──

    @app.get("/v1/accounts/{account_id}/escrow")
    async def get_escrow(
        account_id: str,
        request: Request,
        db: DB,
        authorization: Annotated[str | None, Header()] = None,
        x_recovery_auth: Annotated[str | None, Header()] = None,
    ):
        acct = account_or_404(db, account_id)
        if x_recovery_auth:  # restoring from the phrase, before any device exists
            require_recovery(db, acct, x_recovery_auth, "get-escrow", b"")
        else:
            caller = require_device(db, authorization)
            if caller[0] != account_id:
                raise HTTPException(404, "unknown account")
        return {"slots": acct.escrow}

    @app.put("/v1/accounts/{account_id}/escrow/{slot}", status_code=204)
    async def put_escrow(
        account_id: str,
        slot: int,
        request: Request,
        db: DB,
        x_recovery_auth: Annotated[str | None, Header()] = None,
    ):
        raw = await request.body()
        acct = account_or_404(db, account_id)
        require_recovery(db, acct, x_recovery_auth, f"put-escrow:{slot}", raw)
        if not 0 <= slot < settings.escrow_slots or len(raw) != settings.escrow_slot_bytes:
            raise HTTPException(400, "bad slot or size")
        slots = list(acct.escrow)
        slots[slot] = b64e(raw)
        acct.escrow = slots
        db.commit()
        return Response(status_code=204)

    # ── pieces ──

    # ── resumable uploads (within one piece) ──
    #
    # For links too slow or short-lived to carry a whole piece in one go:
    # the client appends parts at the offset the server reports, and the
    # piece is committed only once the whole thing matches its digest.

    staging_root = Path(settings.staging_dir)

    def staging_path(account_id: str, piece_id: str) -> Path:
        return staging_root / account_id / piece_id

    def reserve_quota(db: Session, account_id: str, n: int, headroom: int = 0) -> None:
        """Adds [n] bytes to the account's usage in one SQL statement, so
        concurrent uploads can't overwrite each other's update and slip past
        the quota. Part of the caller's transaction: a rollback releases it."""
        res = db.execute(
            update(Account)
            .where(Account.id == account_id, Account.bytes_used + n <= settings.max_account_bytes + headroom)
            .values(bytes_used=Account.bytes_used + n)
        )
        if res.rowcount != 1:
            db.rollback()
            raise HTTPException(413, "account quota exceeded")

    def store_piece(db: Session, acct: Account, piece_id: str, data: bytes, digest: bytes, provisional: bool = False) -> dict:
        reserve_quota(db, acct.id, len(data))
        try:
            blobs.put(acct.id, piece_id, data)
        except Exception:
            db.rollback()
            raise
        db.add(Piece(account_id=acct.id, id=piece_id, size=len(data), sha256=digest.hex(), provisional=provisional))
        try:
            db.commit()
        except IntegrityError:
            db.rollback()
            existing = db.get(Piece, (acct.id, piece_id))
            return {"done": True, "created": False, "sha256": existing.sha256 if existing else digest.hex()}
        return {"done": True, "created": True, "sha256": digest.hex()}

    def aside_key(piece_id: str, sha: str) -> str:
        return f"{piece_id}.aside.{sha}"

    def replace_piece(db: Session, acct: Account, existing: Piece, data: bytes, digest: bytes) -> dict:
        """Puts [data] under the piece id in place of what an upload-only
        login stored there. The old bytes are set aside, never deleted: an
        append-only account loses nothing, whoever asks."""
        reserve_quota(db, acct.id, len(data))
        old = blobs.get(acct.id, existing.id)
        try:
            if old is not None:
                blobs.put(acct.id, aside_key(existing.id, existing.sha256), old)
            blobs.put(acct.id, existing.id, data)
        except Exception:
            db.rollback()
            raise
        if old is not None and db.get(PieceAside, (acct.id, existing.id, existing.sha256)) is None:
            db.add(PieceAside(account_id=acct.id, id=existing.id, sha256=existing.sha256, size=len(old)))
        existing.sha256 = digest.hex()
        existing.size = len(data)
        existing.provisional = False
        db.commit()
        return {"sha256": digest.hex(), "created": False, "replaced": True}

    def delete_asides(db: Session, account_id: str, piece_id: str | None = None) -> int:
        """Deletes set-aside bytes (of one piece, or the whole account);
        returns how many bytes they took."""
        q = select(PieceAside).where(PieceAside.account_id == account_id)
        if piece_id is not None:
            q = q.where(PieceAside.id == piece_id)
        freed = 0
        for a in db.scalars(q).all():
            blobs.delete(account_id, aside_key(a.id, a.sha256))
            freed += a.size
            db.delete(a)
        return freed

    def told(caller: tuple[str, str, str], existing: Piece, **extra) -> dict:
        """What a caller is told about a piece already stored: a full login
        its size and digest; an upload-only login (which can only add) that
        it is there, nothing more (Stage 4b: before, it could read every
        stored piece's size)."""
        if caller[2] == "full":
            return {**extra, "sha256": existing.sha256, "offset": existing.size}
        return {**extra, "offset": 0}

    @app.get("/v1/uploads/{piece_id}")
    def upload_offset(piece_id: str, caller: Uploader, db: DB):
        check_piece_id(piece_id)
        existing = db.get(Piece, (caller[0], piece_id))
        if existing is not None:
            return told(caller, existing, done=True)
        p = staging_path(caller[0], piece_id)
        return {"offset": p.stat().st_size if p.exists() else 0, "done": False}

    @app.patch("/v1/uploads/{piece_id}")
    async def upload_part(
        piece_id: str,
        request: Request,
        response: Response,
        caller: Uploader,
        db: DB,
        upload_offset: Annotated[int, Header()],
        upload_length: Annotated[int, Header()],
        piece_digest: Annotated[str, Header()],
    ):
        check_piece_id(piece_id)
        account_id = caller[0]
        existing = db.get(Piece, (account_id, piece_id))
        if existing is not None:
            return told(caller, existing, done=True, created=False)
        if not 0 < upload_length <= settings.max_piece_bytes:
            raise HTTPException(413, "piece too large")
        m = re.fullmatch(r"\s*sha-256=:([A-Za-z0-9+/=]+):\s*", piece_digest)
        if not m:
            raise HTTPException(400, "Piece-Digest must be sha-256=:<base64>:")
        try:
            expected_digest = base64.b64decode(m.group(1), validate=True)
        except ValueError:
            raise HTTPException(400, "Piece-Digest must be sha-256=:<base64>:")
        if len(expected_digest) != 32:
            raise HTTPException(400, "Piece-Digest must be sha-256=:<base64>:")
        # Read the whole part before touching the staging file: a part cut
        # off mid-way leaves the offset exactly where it was.
        part = await request.body()
        path = staging_path(account_id, piece_id)
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.exists():
            # A new upload: drop abandoned ones, and cap how many can be open,
            # so staging (which isn't counted in the quota) can't fill the disk.
            await run_in_threadpool(_clean_staging, path.parent)
            if sum(1 for _ in path.parent.iterdir()) >= MAX_OPEN_UPLOADS:
                raise HTTPException(429, "too many unfinished uploads")
        current = path.stat().st_size if path.exists() else 0
        if upload_offset != current:
            raise HTTPException(409, {"error": "offset mismatch", "offset": current})
        if current + len(part) > upload_length:
            path.unlink(missing_ok=True)
            raise HTTPException(400, "part runs past Upload-Length")
        with open(path, "ab") as f:
            f.write(part)
            f.flush()
            os.fsync(f.fileno())
        new_offset = current + len(part)
        if new_offset < upload_length:
            return {"done": False, "offset": new_offset}
        data = path.read_bytes()
        digest = hashlib.sha256(data).digest()
        path.unlink(missing_ok=True)
        if digest != expected_digest:
            raise HTTPException(422, "assembled piece does not match Piece-Digest; start again")
        acct = account_or_404(db, account_id)
        result = await run_in_threadpool(store_piece, db, acct, piece_id, data, digest, caller[2] == "upload")
        response.status_code = 201 if result["created"] else 200
        if not result["created"] and caller[2] != "full":
            return {"done": True, "created": False, "offset": 0}
        return {**result, "offset": len(data)}

    @app.post("/v1/pieces/missing")
    def missing(body: MissingRequest, caller: Uploader, db: DB):
        """Which of the ids the server lacks. A full login also gets the
        SHA-256 of what is stored under the others, to check against what
        it sealed: an upload-only login can put anything under any id."""
        for pid in body.ids:
            check_piece_id(pid)
        have = {
            p.id: p.sha256
            for p in db.scalars(select(Piece).where(Piece.account_id == caller[0], Piece.id.in_(body.ids))).all()
        }
        out: dict = {"missing": [pid for pid in body.ids if pid not in have]}
        if caller[2] == "full":
            out["digests"] = have
        return out

    @app.put("/v1/pieces/{piece_id}")
    async def put_piece(
        piece_id: str,
        request: Request,
        response: Response,
        caller: Uploader,
        db: DB,
        content_digest: Annotated[str | None, Header()] = None,
        replace_digest: Annotated[str | None, Header()] = None,
    ):
        check_piece_id(piece_id)
        if replace_digest is not None and caller[2] != "full":
            raise HTTPException(403, "this token can only upload")
        data = await request.body()
        if len(data) > settings.max_piece_bytes:
            raise HTTPException(413, "piece too large")
        digest = hashlib.sha256(data).digest()
        if content_digest is not None:
            m = re.fullmatch(r"\s*sha-256=:([A-Za-z0-9+/=]+):\s*", content_digest)
            if not m or base64.b64decode(m.group(1)) != digest:
                raise HTTPException(400, "Content-Digest mismatch (corrupted in transit)")
        account_id = caller[0]
        existing = db.get(Piece, (account_id, piece_id))
        if existing is not None and replace_digest is not None:
            # A phone found something else than it sealed under this id.
            m = re.fullmatch(r"\s*sha-256=:([A-Za-z0-9+/=]+):\s*", replace_digest)
            try:
                named = base64.b64decode(m.group(1), validate=True).hex() if m else None
            except ValueError:
                named = None
            if named != existing.sha256:
                raise HTTPException(409, "the stored piece is not the one named in Replace-Digest")
            if existing.sha256 == digest.hex():
                return {"sha256": existing.sha256, "created": False}
            if not existing.provisional:
                raise HTTPException(409, "piece is final")
            acct = account_or_404(db, account_id)
            return await run_in_threadpool(replace_piece, db, acct, existing, data, digest)
        if existing is not None:
            # Same content name: already stored. Never overwritten this way;
            # the digest tells a full login whether it is what it sent.
            response.status_code = 200
            out = told(caller, existing, created=False)
            out.pop("offset", None)
            return out
        acct = account_or_404(db, account_id)
        # One worker thread does reserve → write → commit: the quota UPDATE
        # holds the account row's lock until the commit, and holding it across
        # an await let a second upload block the event loop on that lock.
        result = await run_in_threadpool(store_piece, db, acct, piece_id, data, digest, caller[2] == "upload")
        response.status_code = 201 if result["created"] else 200
        if not result["created"] and caller[2] != "full":
            return {"created": False}
        return {"sha256": result["sha256"], "created": result["created"]}

    @app.get("/v1/pieces/{piece_id}/asides")
    def piece_asides(piece_id: str, caller: Caller, db: DB):
        """SHA-256s of bytes set aside under this id when it was replaced."""
        check_piece_id(piece_id)
        rows = db.scalars(
            select(PieceAside)
            .where(PieceAside.account_id == caller[0], PieceAside.id == piece_id)
            .order_by(PieceAside.created_at, PieceAside.sha256)
        ).all()
        return {"asides": [a.sha256 for a in rows]}

    @app.get("/v1/pieces/{piece_id}")
    async def get_piece(
        piece_id: str,
        caller: Caller,
        db: DB,
        range: Annotated[str | None, Header()] = None,
        aside: str | None = None,
    ):
        check_piece_id(piece_id)
        if aside is not None:
            if not re.fullmatch(r"[0-9a-f]{64}", aside) or db.get(PieceAside, (caller[0], piece_id, aside)) is None:
                raise HTTPException(404, "no such piece")
            key = aside_key(piece_id, aside)
        else:
            if db.get(Piece, (caller[0], piece_id)) is None:
                raise HTTPException(404, "no such piece")
            key = piece_id
        data = await run_in_threadpool(blobs.get, caller[0], key)
        if data is None:
            raise HTTPException(404, "no such piece")
        headers = {"Accept-Ranges": "bytes", "Content-Type": "application/octet-stream"}
        if range is None:
            return Response(content=data, headers=headers)
        span = _parse_range(range, len(data))
        if span is None:
            return Response(status_code=416, headers={"Content-Range": f"bytes */{len(data)}"})
        start, end = span
        headers["Content-Range"] = f"bytes {start}-{end}/{len(data)}"
        return Response(content=data[start : end + 1], status_code=206, headers=headers)

    @app.get("/v1/pieces")
    def list_pieces(
        caller: Caller,
        db: DB,
        after: str = "",
        limit: Annotated[int, Query(ge=1, le=MAX_PAGE)] = MAX_PAGE,
    ):
        rows = db.scalars(
            select(Piece)
            .where(Piece.account_id == caller[0], Piece.id > after)
            .order_by(Piece.id)
            .limit(limit)
        ).all()
        return {
            "pieces": [{"id": p.id, "size": p.size, "created_at": p.created_at.isoformat()} for p in rows],
            "next": rows[-1].id if len(rows) == limit else None,
        }

    @app.post("/v1/pieces/delete")
    async def delete_pieces(
        request: Request,
        caller: Caller,
        db: DB,
        x_recovery_auth: Annotated[str | None, Header()] = None,
    ):
        raw = await request.body()
        body = DeleteRequest.model_validate_json(raw)
        acct = account_or_404(db, caller[0])
        if acct.append_only:
            # A seized phone must not be able to erase what already got out.
            require_recovery(db, acct, x_recovery_auth, "delete-pieces", raw)
        for pid in body.ids:
            check_piece_id(pid)

        def _delete() -> int:
            deleted = 0
            for pid in body.ids:
                p = db.get(Piece, (acct.id, pid))
                if p is None:
                    continue
                blobs.delete(acct.id, pid)
                freed = p.size + delete_asides(db, acct.id, pid)
                db.execute(
                    update(Account).where(Account.id == acct.id).values(bytes_used=Account.bytes_used - freed)
                )
                db.delete(p)
                deleted += 1
            db.commit()
            return deleted

        return {"deleted": await run_in_threadpool(_delete)}

    # ── change log ──

    @app.post("/v1/log", status_code=201)
    def append_log(body: AppendLog, caller: Uploader, db: DB):
        account_id, device_id = caller[0], caller[1]
        try:
            record = b64d(body.record)
        except ValueError:
            raise HTTPException(400, "invalid base64")
        if not record or len(record) > settings.max_piece_bytes:
            raise HTTPException(413, "record too large")
        dev = db.scalars(select(Device).where(Device.id == device_id).with_for_update()).one()
        expected = dev.last_counter + 1
        if body.counter != expected:
            raise HTTPException(409, {"error": "counter out of order", "expected": expected})
        # Log records take space too; they count toward the quota.
        # Headroom so that, at quota, deletions can still be recorded.
        reserve_quota(db, account_id, len(record), headroom=LOG_HEADROOM_BYTES)
        rec = LogRecord(account_id=account_id, device_id=device_id, counter=body.counter, record=record)
        db.add(rec)
        dev.last_counter = body.counter
        try:
            db.commit()
        except IntegrityError:
            db.rollback()
            raise HTTPException(409, {"error": "counter out of order", "expected": expected})
        return {"seq": rec.seq}

    @app.get("/v1/log")
    def read_log(
        caller: Caller,
        db: DB,
        after: int = 0,
        limit: Annotated[int, Query(ge=1, le=MAX_PAGE)] = 500,
    ):
        rows = db.scalars(
            select(LogRecord)
            .where(LogRecord.account_id == caller[0], LogRecord.seq > after)
            .order_by(LogRecord.seq)
            .limit(limit)
        ).all()
        return {
            "records": [
                {
                    "seq": r.seq,
                    "device_id": r.device_id,
                    "counter": r.counter,
                    "record": b64e(r.record),
                    # The server's own clock: what pruning goes by, since a
                    # phone's clock can be wrong or set back on purpose.
                    "created_at": r.created_at.isoformat(),
                }
                for r in rows
            ]
        }

    return app


def _parse_range(header: str, size: int) -> tuple[int, int] | None:
    """Single byte range per RFC 9110: bytes=a-b | a- | -n."""
    m = re.fullmatch(r"\s*bytes=(\d*)-(\d*)\s*", header)
    if not m or (m.group(1) == "" and m.group(2) == ""):
        return None
    if m.group(1) == "":
        n = int(m.group(2))
        if n == 0:
            return None
        return max(0, size - n), size - 1
    start = int(m.group(1))
    end = int(m.group(2)) if m.group(2) else size - 1
    if start >= size or end < start:
        return None
    return start, min(end, size - 1)

