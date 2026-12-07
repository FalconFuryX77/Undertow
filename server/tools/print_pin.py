"""Prints the pin of a backup server's key, and the address to give phones.

A pin is the SHA-256 of the certificate's public key (its
SubjectPublicKeyInfo), base64url without padding. The app takes it after
the address:

    https://backup.example.org#pin=<pin>[,<backup pin>]

Usage:
    python tools/print_pin.py --cert fullchain.pem [--address https://backup.example.org]
    python tools/print_pin.py --connect backup.example.org:443
    python tools/print_pin.py --key next-key.pem      (a key you will move to: the backup pin)

--cert reads the first certificate in the file (the server's own, in a
fullchain file). --connect asks the running server for its certificate
(without trusting it: check the pin it prints against the certificate you
installed). The same pin with openssl:

    openssl x509 -in cert.pem -pubkey -noout | openssl pkey -pubin -outform der \
      | openssl dgst -sha256 -binary | openssl enc -base64

(that prints standard base64 with "=" padding; the app takes either form).
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import socket
import ssl
import sys

from cryptography import x509
from cryptography.hazmat.primitives import serialization


def pin_of_public_key(public_key) -> str:
    spki = public_key.public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    return base64.urlsafe_b64encode(hashlib.sha256(spki).digest()).decode().rstrip("=")


def pin_of_cert_pem(pem: bytes) -> str:
    return pin_of_public_key(x509.load_pem_x509_certificate(pem).public_key())


def pin_of_cert_der(der: bytes) -> str:
    return pin_of_public_key(x509.load_der_x509_certificate(der).public_key())


def pin_of_key_pem(pem: bytes) -> str:
    """For a private or public key in PEM: the pin a certificate for it will have."""
    try:
        key = serialization.load_pem_private_key(pem, password=None).public_key()
    except (ValueError, TypeError):
        key = serialization.load_pem_public_key(pem)
    return pin_of_public_key(key)


def fetch_cert_der(host: str, port: int, timeout: float = 10) -> bytes:
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    with socket.create_connection((host, port), timeout=timeout) as sock:
        with ctx.wrap_socket(sock, server_hostname=host) as tls:
            der = tls.getpeercert(binary_form=True)
    if not der:
        raise RuntimeError("the server sent no certificate")
    return der


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--cert", help="PEM certificate file (the first certificate is used)")
    src.add_argument("--connect", help="host:port of the running server")
    src.add_argument("--key", help="PEM key file (private or public), e.g. the next key for a backup pin")
    ap.add_argument("--address", help="the server address phones use, to print it with the pin")
    a = ap.parse_args(argv)
    if a.cert:
        with open(a.cert, "rb") as f:
            pin = pin_of_cert_pem(f.read())
    elif a.key:
        with open(a.key, "rb") as f:
            pin = pin_of_key_pem(f.read())
    else:
        host, _, port = a.connect.rpartition(":")
        pin = pin_of_cert_der(fetch_cert_der(host.strip("[]"), int(port)))
    print(pin)
    if a.address:
        print(f"{a.address.split('#')[0]}#pin={pin}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
