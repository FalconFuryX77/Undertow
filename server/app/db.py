"""Database models. The server stores only opaque ciphertext plus the
minimum metadata needed to serve it (see docs/THREAT_MODEL.md, A5).

Dates are kept to the day (UTC), not the second (Stage 4b): a seized
database must not be a log of when each phone was used. See [utcday] and
[utcday_after].
"""

from __future__ import annotations

from datetime import datetime, timedelta, timezone

from sqlalchemy import (
    JSON,
    BigInteger,
    Boolean,
    DateTime,
    ForeignKey,
    Integer,
    LargeBinary,
    String,
    UniqueConstraint,
    create_engine,
)
from sqlalchemy.sql.expression import false
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column, sessionmaker


def utcnow() -> datetime:
    return datetime.now(timezone.utc).replace(tzinfo=None)


def utcday(t: datetime | None = None) -> datetime:
    """The start of the UTC day of [t] (now): the day something happened,
    for dates nothing is ever deleted by (devices, accounts)."""
    t = utcnow() if t is None else t
    return t.replace(hour=0, minute=0, second=0, microsecond=0)


def utcday_after(t: datetime | None = None) -> datetime:
    """[t] (now) rounded *up* to a day boundary: never earlier than the real
    time. For dates that decide what is old enough to delete (pieces, log
    records): a coarse date can make something look younger, so it is kept
    longer, never older, so it could go early."""
    t = utcnow() if t is None else t
    day = utcday(t)
    return day if day == t else day + timedelta(days=1)


def coarse_expiry(ttl_seconds: int, now: datetime | None = None) -> datetime:
    """When a login issued [now] with [ttl_seconds] stops working, rounded
    *down* (never later than asked): to the day for ttls of two days or
    more, to the hour for two hours or more, else not rounded. So a
    long-lived login doesn't record the second it was issued."""
    now = utcnow() if now is None else now
    exact = now + timedelta(seconds=ttl_seconds)
    if ttl_seconds >= 2 * 86400:
        return utcday(exact)
    if ttl_seconds >= 2 * 3600:
        return exact.replace(minute=0, second=0, microsecond=0)
    return exact


class Base(DeclarativeBase):
    pass


class Account(Base):
    __tablename__ = "accounts"

    id: Mapped[str] = mapped_column(String(32), primary_key=True)
    #: The day (see utcday).
    created_at: Mapped[datetime] = mapped_column(DateTime, default=utcday)
    append_only: Mapped[bool] = mapped_column(Boolean, default=True)
    #: Exactly N Ed25519 public keys (base64). Unused ones are real keys whose
    #: private half was discarded, so the count never reveals vault count.
    recovery_keys: Mapped[list] = mapped_column(JSON)
    #: Exactly N opaque fixed-size slots (base64): SRKs wrapped under RS.
    escrow: Mapped[list] = mapped_column(JSON)
    #: 64-bit: a 32-bit column overflowed at 2 GiB on PostgreSQL, so every
    #: account stopped backing up there (the default quota is 20 GiB).
    bytes_used: Mapped[int] = mapped_column(BigInteger, default=0)


class Device(Base):
    __tablename__ = "devices"

    id: Mapped[str] = mapped_column(String(32), primary_key=True)
    account_id: Mapped[str] = mapped_column(ForeignKey("accounts.id"), index=True)
    public_key: Mapped[bytes] = mapped_column(LargeBinary(32))
    #: Both to the day (see utcday).
    created_at: Mapped[datetime] = mapped_column(DateTime, default=utcday)
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime, nullable=True)
    #: Stage 4d: "revoke after it has sent what it holds". From the day in
    #: [restricted_at] the device gets no full login (it can't read, list or
    #: delete anything); its upload-only logins keep working until
    #: [revoke_by] (when the last of them expires), or until it reports its
    #: queue empty, whichever comes first. Then it is revoked.
    restricted_at: Mapped[datetime | None] = mapped_column(DateTime, nullable=True)
    revoke_by: Mapped[datetime | None] = mapped_column(DateTime, nullable=True)
    #: Last accepted log counter for this device's chain.
    last_counter: Mapped[int] = mapped_column(Integer, default=0)


class Challenge(Base):
    __tablename__ = "challenges"

    nonce: Mapped[str] = mapped_column(String(64), primary_key=True)
    account_id: Mapped[str] = mapped_column(String(32), index=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime)


class Token(Base):
    __tablename__ = "tokens"

    token_hash: Mapped[str] = mapped_column(String(64), primary_key=True)
    account_id: Mapped[str] = mapped_column(String(32), index=True)
    device_id: Mapped[str] = mapped_column(String(32), index=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime)
    # "full", or "upload": a token a phone keeps for uploading while its
    # vault is locked, which can add pieces and log records but read or
    # delete nothing.
    scope: Mapped[str] = mapped_column(String(8), default="full", server_default="full")


class Piece(Base):
    __tablename__ = "pieces"

    account_id: Mapped[str] = mapped_column(String(32), primary_key=True)
    id: Mapped[str] = mapped_column(String(64), primary_key=True)
    size: Mapped[int] = mapped_column(Integer)
    sha256: Mapped[str] = mapped_column(String(64))
    #: The day boundary after it was stored (see utcday_after): pruning goes
    #: by it, so it must never look older than it is.
    created_at: Mapped[datetime] = mapped_column(DateTime, default=utcday_after)
    #: Stored by an upload-only login (the locked phone's queue, or whoever
    #: holds that login). A phone's full login may replace such a piece if
    #: it holds something else than the phone sealed; the old bytes are set
    #: aside (PieceAside), never deleted. Pieces stored by a full login, and
    #: pieces stored before this column existed, are final.
    provisional: Mapped[bool] = mapped_column(Boolean, default=False, server_default=false())


class PieceAside(Base):
    """Bytes that were stored under a piece id until a phone replaced them
    (see Piece.provisional). Kept, counted in the quota, and deleted with
    the piece or the account."""

    __tablename__ = "piece_asides"

    account_id: Mapped[str] = mapped_column(String(32), primary_key=True)
    id: Mapped[str] = mapped_column(String(64), primary_key=True)
    sha256: Mapped[str] = mapped_column(String(64), primary_key=True)
    size: Mapped[int] = mapped_column(Integer)
    created_at: Mapped[datetime] = mapped_column(DateTime, default=utcday_after)


class LogRecord(Base):
    __tablename__ = "log"
    __table_args__ = (UniqueConstraint("account_id", "device_id", "counter"),)

    seq: Mapped[int] = mapped_column(Integer, primary_key=True, autoincrement=True)
    account_id: Mapped[str] = mapped_column(String(32), index=True)
    device_id: Mapped[str] = mapped_column(String(32))
    counter: Mapped[int] = mapped_column(Integer)
    record: Mapped[bytes] = mapped_column(LargeBinary)
    #: The day boundary after the server took it (see utcday_after). Phones
    #: prune by it, so it must never look older than it is.
    created_at: Mapped[datetime] = mapped_column(DateTime, default=utcday_after)


class Order(Base):
    """An erase order for a device (Stage 4d; see app/orders.py), signed with
    the account's recovery key, handed to the device once it is revoked."""

    __tablename__ = "orders"

    id: Mapped[str] = mapped_column(String(32), primary_key=True)
    account_id: Mapped[str] = mapped_column(String(32), index=True)
    device_id: Mapped[str] = mapped_column(String(32), index=True)
    blob: Mapped[bytes] = mapped_column(LargeBinary)
    mode: Mapped[str] = mapped_column(String(12))
    #: Days (see utcday).
    valid_until: Mapped[datetime] = mapped_column(DateTime)
    created_at: Mapped[datetime] = mapped_column(DateTime, default=utcday)
    delivered_at: Mapped[datetime | None] = mapped_column(DateTime, nullable=True)
    cancelled_at: Mapped[datetime | None] = mapped_column(DateTime, nullable=True)
    #: As the phone sent it; only the new phone can check its signature.
    receipt: Mapped[bytes | None] = mapped_column(LargeBinary, nullable=True)
    receipt_at: Mapped[datetime | None] = mapped_column(DateTime, nullable=True)


class OrderTombstone(Base):
    """An order not yet handed out when its account was closed ("Start
    over"): kept under the hashes of the device's logins that can still ask
    for it, until they expire. Nothing else of the account is kept."""

    __tablename__ = "order_tombstones"

    token_hash: Mapped[str] = mapped_column(String(64), primary_key=True)
    order_id: Mapped[str] = mapped_column(String(32))
    blob: Mapped[bytes] = mapped_column(LargeBinary)
    expires_at: Mapped[datetime] = mapped_column(DateTime)


class ServerMeta(Base):
    """One-time upgrades already done to this database."""

    __tablename__ = "server_meta"

    key: Mapped[str] = mapped_column(String(32), primary_key=True)
    value: Mapped[str] = mapped_column(String(64))


def make_sessionmaker(db_url: str):
    if db_url.startswith("sqlite"):
        connect_args = {"check_same_thread": False}
    elif db_url.startswith("postgresql"):
        # A request stuck behind a lock fails instead of hanging the worker.
        connect_args = {"options": "-c lock_timeout=10000 -c statement_timeout=60000"}
    else:
        connect_args = {}
    engine = create_engine(db_url, connect_args=connect_args, future=True)
    Base.metadata.create_all(engine)
    _migrate(engine)
    return sessionmaker(engine, expire_on_commit=False, future=True)


def _migrate(engine) -> None:
    """In-place upgrades for databases created by older versions. Each runs
    only when needed (an ALTER takes an exclusive lock on the table)."""
    from sqlalchemy import inspect, text

    if "scope" not in {c["name"] for c in inspect(engine).get_columns("tokens")}:
        with engine.begin() as conn:
            conn.execute(text("ALTER TABLE tokens ADD COLUMN scope VARCHAR(8) NOT NULL DEFAULT 'full'"))
    if "provisional" not in {c["name"] for c in inspect(engine).get_columns("pieces")}:
        with engine.begin() as conn:
            conn.execute(text("ALTER TABLE pieces ADD COLUMN provisional BOOLEAN NOT NULL DEFAULT false"))
    device_cols = {c["name"] for c in inspect(engine).get_columns("devices")}
    for col in ("restricted_at", "revoke_by"):
        if col not in device_cols:
            with engine.begin() as conn:
                conn.execute(text(f"ALTER TABLE devices ADD COLUMN {col} TIMESTAMP NULL"))
    _coarsen_dates(engine)
    if engine.dialect.name == "postgresql":
        from sqlalchemy import text

        with engine.begin() as conn:
            kind = conn.execute(
                text(
                    "SELECT data_type FROM information_schema.columns "
                    "WHERE table_schema = current_schema() AND table_name = 'accounts' "
                    "AND column_name = 'bytes_used'"
                )
            ).scalar()
            if kind == "integer":
                conn.execute(text("ALTER TABLE accounts ALTER COLUMN bytes_used TYPE BIGINT"))


def _coarsen_dates(engine) -> None:
    """Once (Stage 4b): the dates a database kept to the second are cut to
    the day, as new rows are: up to the day boundary after (pieces, set-aside
    bytes, log records: what pruning goes by never looks older than it is),
    or down to the day (accounts, devices), and long-lived logins' expiry
    down to the day. Nothing is deleted. Rows are read and written back in
    batches, so it works the same on SQLite and PostgreSQL."""
    from sqlalchemy import select, update
    from sqlalchemy.orm import Session

    with Session(engine) as db:
        if db.get(ServerMeta, "coarse_dates") is not None:
            return
        jobs = [
            (Piece, ("account_id", "id"), "created_at", utcday_after),
            (PieceAside, ("account_id", "id", "sha256"), "created_at", utcday_after),
            (LogRecord, ("seq",), "created_at", utcday_after),
            (Account, ("id",), "created_at", utcday),
            (Device, ("id",), "created_at", utcday),
            (Device, ("id",), "revoked_at", utcday),
        ]
        for model, keys, col, fn in jobs:
            column = getattr(model, col)
            rows = db.execute(select(*[getattr(model, k) for k in keys], column).where(column.is_not(None))).all()
            for row in rows:
                old = row[-1]
                new = fn(old)
                if new != old:
                    cond = [getattr(model, k) == row[i] for i, k in enumerate(keys)]
                    db.execute(update(model).where(*cond).values({col: new}))
        # Upload-only logins live for days: their expiry said when they were
        # issued. Full logins last minutes and are deleted when they expire.
        for tok in db.scalars(select(Token).where(Token.scope == "upload")).all():
            tok.expires_at = utcday(tok.expires_at)
        db.add(ServerMeta(key="coarse_dates", value="1"))
        db.commit()
