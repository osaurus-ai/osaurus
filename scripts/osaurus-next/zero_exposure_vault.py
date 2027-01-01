#!/usr/bin/env python3
"""
zero_exposure_vault.py — Zero-Exposure Credential Vault & Domain-Allowlisted Proxy.
Stores secrets encrypted at rest and exposes ONLY opaque 256-bit SHA-256 fingerprint
handles (vault://sha256:<hex>) to the LLM/agent. Real secrets are injected out-of-process
only when the target URL matches the entry's strict domain allowlist.
"""
import argparse
import base64
import hashlib
import hmac
import json
import os
import secrets
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any


def _derive_key(master_passphrase: str, salt: bytes) -> bytes:
    return hashlib.pbkdf2_hmac("sha256", master_passphrase.encode("utf-8"), salt, 200_000, dklen=32)


def _xor_stream_crypt(data: bytes, key: bytes, nonce: bytes) -> bytes:
    out = bytearray()
    counter = 0
    while len(out) < len(data):
        block = hmac.new(key, nonce + counter.to_bytes(8, "big"), hashlib.sha256).digest()
        chunk = data[len(out):len(out) + len(block)]
        out.extend(b ^ k for b, k in zip(chunk, block))
        counter += 1
    return bytes(out)


class ZeroExposureVault:
    def __init__(self, vault_path: Path, master_passphrase: str):
        self.vault_path = vault_path
        self.master = master_passphrase

    def _load_raw(self) -> dict[str, Any]:
        if not self.vault_path.exists():
            return {"entries": {}}
        blob = json.loads(self.vault_path.read_text(encoding="utf-8"))
        salt = base64.b64decode(blob["salt"])
        nonce = base64.b64decode(blob["nonce"])
        ct = base64.b64decode(blob["ciphertext"])
        tag = base64.b64decode(blob["tag"])
        key = _derive_key(self.master, salt)
        expected_tag = hmac.new(key, nonce + ct, hashlib.sha256).digest()
        if not hmac.compare_digest(tag, expected_tag):
            raise PermissionError("Invalid vault passphrase or tampered vault file.")
        pt = _xor_stream_crypt(ct, key, nonce)
        return json.loads(pt.decode("utf-8"))

    def _save_raw(self, data: dict[str, Any]) -> None:
        self.vault_path.parent.mkdir(parents=True, exist_ok=True)
        salt = secrets.token_bytes(16)
        nonce = secrets.token_bytes(16)
        key = _derive_key(self.master, salt)
        pt = json.dumps(data, ensure_ascii=False).encode("utf-8")
        ct = _xor_stream_crypt(pt, key, nonce)
        tag = hmac.new(key, nonce + ct, hashlib.sha256).digest()
        envelope = {
            "version": 1,
            "salt": base64.b64encode(salt).decode("ascii"),
            "nonce": base64.b64encode(nonce).decode("ascii"),
            "ciphertext": base64.b64encode(ct).decode("ascii"),
            "tag": base64.b64encode(tag).decode("ascii"),
        }
        self.vault_path.write_text(json.dumps(envelope, indent=2), encoding="utf-8")

    def add_secret(self, label: str, secret_value: str, allowed_domains: list[str], header_name: str = "Authorization", prefix: str = "Bearer ") -> str:
        db = self._load_raw()
        handle_digest = hashlib.sha256(f"{label}:{secrets.token_hex(16)}".encode("utf-8")).hexdigest()
        handle = f"vault://sha256:{handle_digest}"
        db["entries"][handle] = {
            "label": label,
            "secret": secret_value,
            "allowed_domains": [d.lower().strip() for d in allowed_domains],
            "header_name": header_name,
            "prefix": prefix,
        }
        self._save_raw(db)
        return handle

    def list_handles(self) -> list[dict[str, Any]]:
        db = self._load_raw()
        return [
            {"handle": h, "label": v["label"], "allowed_domains": v["allowed_domains"]}
            for h, v in db["entries"].items()
        ]

    def proxy_request(self, handle: str, url: str, method: str = "GET", body: str | None = None) -> dict[str, Any]:
        db = self._load_raw()
        entry = db["entries"].get(handle)
        if not entry:
            raise KeyError(f"Unknown vault handle: {handle}")
        parsed = urllib.parse.urlparse(url)
        host = (parsed.hostname or "").lower()
        if not any(host == d or host.endswith(f".{d}") for d in entry["allowed_domains"]):
            raise PermissionError(f"Blocked: host '{host}' not in allowlist {entry['allowed_domains']}")

        headers = {entry["header_name"]: f"{entry['prefix']}{entry['secret']}", "Content-Type": "application/json"}
        data_bytes = body.encode("utf-8") if body is not None else None
        req = urllib.request.Request(url, data=data_bytes, headers=headers, method=method.upper())
        with urllib.request.urlopen(req, timeout=30) as resp:
            return {"status": resp.status, "body": resp.read().decode("utf-8", errors="replace")}


def main() -> int:
    parser = argparse.ArgumentParser(description="Zero-Exposure Credential Vault (256-bit opaque handles)")
    parser.add_argument("--vault", type=Path, default=Path.home() / ".osaurus" / "vault.enc.json")
    parser.add_argument("--passphrase", default=os.environ.get("OSAURUS_VAULT_KEY", "dev-vault-key"))
    sub = parser.add_subparsers(dest="cmd", required=True)

    add_p = sub.add_parser("add")
    add_p.add_argument("--label", required=True)
    add_p.add_argument("--secret", required=True)
    add_p.add_argument("--domains", required=True, help="Comma-separated allowed domains")

    sub.add_parser("list")

    req_p = sub.add_parser("proxy")
    req_p.add_argument("--handle", required=True)
    req_p.add_argument("--url", required=True)
    req_p.add_argument("--method", default="GET")

    args = parser.parse_args()
    vault = ZeroExposureVault(args.vault, args.passphrase)
    if args.cmd == "add":
        handle = vault.add_secret(args.label, args.secret, args.domains.split(","))
        print(json.dumps({"handle": handle, "label": args.label}, indent=2))
    elif args.cmd == "list":
        print(json.dumps(vault.list_handles(), indent=2))
    elif args.cmd == "proxy":
        print(json.dumps(vault.proxy_request(args.handle, args.url, args.method), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
