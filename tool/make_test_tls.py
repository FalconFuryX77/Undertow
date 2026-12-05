"""Makes the TEST-ONLY certificates and keys in packages/sync_core/test/tls/.

They exist only so the tests (Dart, Kotlin, the device run) can stand up a
real TLS server and check certificate pinning against it. The keys are made
here, fresh, are used nowhere else, and protect nothing: never use them for
a real server.

    python tool/make_test_tls.py packages/sync_core/test/tls

Writes:
  ca.pem                  a test CA (its key is not kept)
  right.pem, right.key    the server's certificate (CA-signed; 127.0.0.1 and localhost)
  impostor.pem, impostor.key
                          another key with a certificate from the same CA for
                          the same names: "valid, but not the server's key"
  selfmade.pem, selfmade.key
                          a self-signed certificate for the same names
  backup.key              a key for a backup pin (no certificate)
  pins.json               the pin (SHA-256 of the public key, base64url) of each
"""

from __future__ import annotations

import datetime
import ipaddress
import json
import os
import sys

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "server"))
from tools.print_pin import pin_of_public_key  # noqa: E402

NOT_BEFORE = datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc)
NOT_AFTER = datetime.datetime(2046, 1, 1, tzinfo=datetime.timezone.utc)
NAMES = x509.SubjectAlternativeName([x509.DNSName("localhost"), x509.IPAddress(ipaddress.ip_address("127.0.0.1"))])


def key():
    return ec.generate_private_key(ec.SECP256R1())


def name(cn: str) -> x509.Name:
    return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn)])


def cert(subject_key, cn: str, issuer_key=None, issuer_cn: str | None = None, ca: bool = False):
    b = (
        x509.CertificateBuilder()
        .subject_name(name(cn))
        .issuer_name(name(issuer_cn or cn))
        .public_key(subject_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(NOT_BEFORE)
        .not_valid_after(NOT_AFTER)
        .add_extension(x509.BasicConstraints(ca=ca, path_length=None), critical=True)
    )
    if not ca:
        b = b.add_extension(NAMES, critical=False)
    return b.sign(issuer_key or subject_key, hashes.SHA256())


def write(path: str, data: bytes) -> None:
    with open(path, "wb") as f:
        f.write(data)


def pem_key(k) -> bytes:
    return k.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())


def pem_cert(c) -> bytes:
    return c.public_bytes(serialization.Encoding.PEM)


def main(out: str) -> None:
    os.makedirs(out, exist_ok=True)
    ca_key = key()
    ca = cert(ca_key, "TEST ONLY CA", ca=True)
    write(os.path.join(out, "ca.pem"), pem_cert(ca))
    pins = {}
    for label in ("right", "impostor"):
        k = key()
        c = cert(k, f"TEST ONLY {label}", ca_key, "TEST ONLY CA")
        write(os.path.join(out, f"{label}.key"), pem_key(k))
        write(os.path.join(out, f"{label}.pem"), pem_cert(c))
        pins[label] = pin_of_public_key(k.public_key())
    k = key()
    write(os.path.join(out, "selfmade.key"), pem_key(k))
    write(os.path.join(out, "selfmade.pem"), pem_cert(cert(k, "TEST ONLY selfmade")))
    pins["selfmade"] = pin_of_public_key(k.public_key())
    k = key()
    write(os.path.join(out, "backup.key"), pem_key(k))
    pins["backup"] = pin_of_public_key(k.public_key())
    pins["note"] = "TEST ONLY. Made by tool/make_test_tls.py; these keys protect nothing."
    write(os.path.join(out, "pins.json"), (json.dumps(pins, indent=1) + "\n").encode())
    print(json.dumps(pins, indent=1))


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "packages/sync_core/test/tls")
