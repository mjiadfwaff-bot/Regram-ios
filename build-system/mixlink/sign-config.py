#!/usr/bin/env python3
"""
MixLink static /config Ed25519 signing & QR link generator.

Uses macOS/OpenSSL (no third-party Python packages required) to:
  1. Generate an Ed25519 keypair (`keygen`) and print the raw 32-byte base64 public key for RG_CONFIG.
  2. Sign a plaintext MixLink config JSON into a verified static `/config` envelope (`sign`).
  3. Verify a signed `/config` envelope (`verify`).
  4. Generate a `mixlink://node?data=...` QR deep link (`make-node-link`).
"""

import argparse
import base64
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")


def run_openssl(args: list[str], input_bytes: bytes | None = None) -> bytes:
    proc = subprocess.run(
        ["openssl", *args],
        input=input_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"openssl {' '.join(args)} failed: {proc.stderr.decode(errors='replace').strip()}")
    return proc.stdout


def extract_raw_pubkey_b64(private_pem_path: Path) -> str:
    pub_der = run_openssl(["pkey", "-in", str(private_pem_path), "-pubout", "-outform", "DER"])
    if not pub_der.startswith(ED25519_SPKI_PREFIX) or len(pub_der) != len(ED25519_SPKI_PREFIX) + 32:
        raise RuntimeError("Unexpected Ed25519 SubjectPublicKeyInfo DER layout")
    raw_32 = pub_der[len(ED25519_SPKI_PREFIX):]
    return base64.b64encode(raw_32).decode("ascii")


def raw_pubkey_b64_to_pem(raw_b64: str) -> bytes:
    raw = base64.b64decode(raw_b64)
    if len(raw) != 32:
        raise ValueError(f"Expected 32-byte raw Ed25519 public key, got {len(raw)} bytes")
    der = ED25519_SPKI_PREFIX + raw
    return run_openssl(["pkey", "-pubin", "-inform", "DER", "-outform", "PEM"], input_bytes=der)


def cmd_keygen(args: argparse.Namespace) -> None:
    out_priv = Path(args.private_out)
    out_priv.parent.mkdir(parents=True, exist_ok=True)
    run_openssl(["genpkey", "-algorithm", "ED25519", "-out", str(out_priv)])
    out_priv.chmod(0o600)
    pub_b64 = extract_raw_pubkey_b64(out_priv)
    print(f"Private key saved (chmod 600, DO NOT COMMIT): {out_priv}")
    print(f"Key ID: {args.key_id}")
    print(f"Raw Ed25519 Public Key (Base64): {pub_b64}")
    print("\nRG_CONFIG snippet (put inside build-config JSON's `rg_config` string):")
    snippet = {
        "mixlink_seed_endpoints": [args.seed_endpoint],
        "mixlink_config_public_keys": {args.key_id: pub_b64},
    }
    print(json.dumps(snippet, indent=2, ensure_ascii=False))


def cmd_sign(args: argparse.Namespace) -> None:
    payload_path = Path(args.input)
    private_key = Path(args.private_key)
    payload_obj = json.loads(payload_path.read_text(encoding="utf-8"))
    canonical_bytes = json.dumps(payload_obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")

    with tempfile.NamedTemporaryFile(delete=False) as tf:
        tf.write(canonical_bytes)
        tmp_in = Path(tf.name)
    try:
        sig = run_openssl(["pkeyutl", "-sign", "-inkey", str(private_key), "-rawin", "-in", str(tmp_in)])
    finally:
        tmp_in.unlink(missing_ok=True)

    envelope = {
        "payload_base64": base64.b64encode(canonical_bytes).decode("ascii"),
        "signature": base64.b64encode(sig).decode("ascii"),
        "key_id": args.key_id,
    }
    out_text = json.dumps(envelope, indent=2, ensure_ascii=False) + "\n"
    if args.output:
        Path(args.output).write_text(out_text, encoding="utf-8")
        print(f"Signed MixLink config written to {args.output}")
    else:
        sys.stdout.write(out_text)


def cmd_verify(args: argparse.Namespace) -> None:
    env = json.loads(Path(args.input).read_text(encoding="utf-8"))
    payload_bytes = base64.b64decode(env["payload_base64"])
    sig_bytes = base64.b64decode(env["signature"])
    pub_pem = raw_pubkey_b64_to_pem(args.public_key)

    with tempfile.NamedTemporaryFile(delete=False) as tf_in, \
         tempfile.NamedTemporaryFile(delete=False) as tf_sig, \
         tempfile.NamedTemporaryFile(delete=False) as tf_pub:
        tf_in.write(payload_bytes)
        tf_sig.write(sig_bytes)
        tf_pub.write(pub_pem)
        p_in, p_sig, p_pub = Path(tf_in.name), Path(tf_sig.name), Path(tf_pub.name)
    try:
        run_openssl(["pkeyutl", "-verify", "-pubin", "-inkey", str(p_pub), "-rawin", "-in", str(p_in), "-sigfile", str(p_sig)])
    finally:
        for p in (p_in, p_sig, p_pub):
            p.unlink(missing_ok=True)

    parsed = json.loads(payload_bytes.decode("utf-8"))
    print(f"VERIFIED OK (key_id={env['key_id']}, schema_version={parsed.get('schema_version')}, config_version={parsed.get('config_version')}, nodes={len(parsed.get('nodes', []))})")


def cmd_make_node_link(args: argparse.Namespace) -> None:
    raw = Path(args.input).read_bytes()
    b64u = base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")
    print(f"mixlink://node?data={b64u}")


def main() -> None:
    p = argparse.ArgumentParser(description="MixLink static /config Ed25519 signing utility")
    sub = p.add_subparsers(dest="cmd", required=True)

    kg = sub.add_parser("keygen", help="Generate Ed25519 keypair")
    kg.add_argument("--private-out", required=True, help="Output path for private PEM (store offline)")
    kg.add_argument("--key-id", default="v1")
    kg.add_argument("--seed-endpoint", default="https://mixlink.cc/config")
    kg.set_defaults(func=cmd_keygen)

    sg = sub.add_parser("sign", help="Sign a MixLink /config JSON file into a static envelope")
    sg.add_argument("--input", required=True, help="Plaintext config JSON")
    sg.add_argument("--private-key", required=True, help="Ed25519 private PEM")
    sg.add_argument("--key-id", default="v1")
    sg.add_argument("--output", help="Output signed JSON path (defaults to stdout)")
    sg.set_defaults(func=cmd_sign)

    vf = sub.add_parser("verify", help="Verify a signed /config envelope")
    vf.add_argument("--input", required=True, help="Signed envelope JSON")
    vf.add_argument("--public-key", required=True, help="Base64 raw 32-byte Ed25519 public key")
    vf.set_defaults(func=cmd_verify)

    ql = sub.add_parser("make-node-link", help="Encode a node JSON or signed envelope as a mixlink://node QR URL")
    ql.add_argument("--input", required=True)
    ql.set_defaults(func=cmd_make_node_link)

    args = p.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
