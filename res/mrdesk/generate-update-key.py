"""Create an independent encrypted MRDesk update signing key offline."""
import argparse
import base64
import getpass
import hashlib
import os
from pathlib import Path
import sys

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


def generate(directory, password):
    directory = Path(directory).resolve()
    if len(password) < 16:
        raise ValueError("Use a strong passphrase of at least 16 characters.")
    if any((p / ".git").exists() for p in (directory, *directory.parents)):
        raise ValueError("Choose secure storage outside every Git repository.")
    private = Ed25519PrivateKey.generate()
    public = private.public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    encrypted = private.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
        serialization.BestAvailableEncryption(password.encode("utf-8")))
    # Refuse existing destinations; never overwrite a key or write plaintext.
    directory.mkdir(mode=0o700, exist_ok=False)
    for name, data in (
        ("mrdesk-update-private.pem", encrypted),
        ("mrdesk-update-public.txt", base64.b64encode(public) + b"\n"),
    ):
        fd = os.open(directory / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as file:
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
    restored = serialization.load_pem_private_key(
        (directory / "mrdesk-update-private.pem").read_bytes(),
        password=password.encode("utf-8"))
    restored_public = restored.public_key().public_bytes(
        serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    if restored_public != public:
        raise RuntimeError("Key readback verification failed.")
    return base64.b64encode(public).decode("ascii"), hashlib.sha256(public).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="New offline key directory outside Git")
    args = parser.parse_args()
    if not sys.stdin.isatty():
        raise SystemExit("Run interactively in a trusted terminal; do not pipe passwords.")
    password = getpass.getpass("New update signing passphrase: ")
    if password != getpass.getpass("Confirm passphrase: "):
        raise SystemExit("Passphrases differ; no key generated.")
    public, fingerprint = generate(args.directory, password)
    print("UPDATE_KEY_READBACK_OK")
    print("MRDESK_UPDATE_PUBLIC_KEY=" + public)
    print("PUBLIC_KEY_SHA256=" + fingerprint)
    print("Keep the encrypted private PEM offline; never upload it to CI or GitHub.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError) as exc:
        print("Key generation failed: " + type(exc).__name__, file=sys.stderr)
        raise SystemExit(1)
