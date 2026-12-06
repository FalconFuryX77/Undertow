"""Erase orders and their receipts (Stage 4d): the formats the server checks.

An order is made and signed on the new phone with the account's recovery
key; the old phone checks the signature against the recovery public key it
was given while it held the recovery code. The server only stores and
hands it out. It checks the signature too, so that it never stores an
order the recovery key did not make (a forged one is refused by the phone
anyway). A receipt is signed by a key only the old phone holds; the server
can't check it, only that it names the order it answers.

    order   = account(16) | device(16) | order id(16) | mode(1) | flags(1)
              | valid until (u32, days since 1970-01-01, UTC) | Ed25519 signature(64)
              signed over ORDER_TAG | the first 54 bytes
    receipt = account(16) | device(16) | order id(16) | steps(1) | signature(64)
              signed over RECEIPT_TAG | the first 49 bytes

Both have one fixed size, so their size says nothing.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass
from datetime import datetime, timedelta

from .security import verify_signature

ORDER_TAG = b"undertow/erase-order/v1"
RECEIPT_TAG = b"undertow/erase-receipt/v1"
ORDER_BODY = 54
ORDER_LEN = ORDER_BODY + 64
RECEIPT_BODY = 49
RECEIPT_LEN = RECEIPT_BODY + 64
MODES = {0: "now", 1: "after-drain"}
EPOCH = datetime(1970, 1, 1)


@dataclass
class Order:
    account: str
    device: str
    order_id: str
    mode: str
    erase: bool
    valid_until: datetime
    raw: bytes


def parse_order(raw: bytes) -> Order:
    if len(raw) != ORDER_LEN:
        raise ValueError("an order is %d bytes" % ORDER_LEN)
    mode = MODES.get(raw[48])
    if mode is None:
        raise ValueError("unknown mode")
    (days,) = struct.unpack(">I", raw[50:54])
    return Order(
        account=raw[0:16].hex(),
        device=raw[16:32].hex(),
        order_id=raw[32:48].hex(),
        mode=mode,
        erase=bool(raw[49] & 1),
        valid_until=EPOCH + timedelta(days=days),
        raw=raw,
    )


def order_signed_by(raw: bytes, public_key: bytes) -> bool:
    return len(raw) == ORDER_LEN and verify_signature(public_key, raw[ORDER_BODY:], ORDER_TAG + raw[:ORDER_BODY])


def receipt_names(raw: bytes, account: str, device: str, order_id: str) -> bool:
    """Whether [raw] is a receipt-shaped answer to this order (not whether
    its signature is good: only the new phone can tell)."""
    return (
        len(raw) == RECEIPT_LEN
        and raw[0:16].hex() == account
        and raw[16:32].hex() == device
        and raw[32:48].hex() == order_id
    )
