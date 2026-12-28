#!/usr/bin/env python3
"""One-click helper to fetch/validate production Apple signing material and push it to a CircleCI Context.

Usage examples:
  1. Using local files in build-input/release-secrets/:
     python3 build-system/ci/sync-circleci-release.py \
       --org gh/mjiadfwaff-bot \
       --context mixlink-apple-release \
       --config build-input/release-secrets/release-config.json \
       --p12 build-input/release-secrets/distribution.p12 \
       --p12-password-file build-input/release-secrets/p12.pass \
       --profiles-dir build-input/release-secrets/profiles \
       --asc-key-id XXXXXXXXXX \
       --asc-issuer-id xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx \
       --asc-p8 build-input/release-secrets/AuthKey_XXXXXXXXXX.p8

  2. Auto-fetch all 7 active App Store .mobileprovision profiles directly from Apple App Store Connect API:
     Omit --profiles-dir and pass --fetch-profiles-from-asc!
"""
import argparse
import base64
import getpass
import json
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.parse
import urllib.request
from pathlib import Path

REQUIRED_SUFFIXES = {
    '',
    '.Share',
    '.NotificationContent',
    '.NotificationService',
    '.SiriIntents',
    '.Widget',
    '.BroadcastUpload',
}


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b'=').decode('ascii')


def der_ecdsa_to_raw(der: bytes) -> bytes:
    """Convert ASN.1 DER ECDSA signature (P-256) to 64-byte raw (R || S) for ES256 JWT."""
    if len(der) < 8 or der[0] != 0x30:
        raise ValueError('Invalid DER ECDSA signature')
    idx = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
    if der[idx] != 0x02:
        raise ValueError('Invalid DER integer tag for R')
    r_len = der[idx + 1]
    r_bytes = der[idx + 2 : idx + 2 + r_len].lstrip(b'\x00')
    idx = idx + 2 + r_len
    if der[idx] != 0x02:
        raise ValueError('Invalid DER integer tag for S')
    s_len = der[idx + 1]
    s_bytes = der[idx + 2 : idx + 2 + s_len].lstrip(b'\x00')
    return r_bytes.rjust(32, b'\x00') + s_bytes.rjust(32, b'\x00')


def make_asc_jwt(key_id: str, issuer_id: str, p8_path: Path) -> str:
    now = int(time.time())
    header = b64url(json.dumps({'alg': 'ES256', 'kid': key_id, 'typ': 'JWT'}, separators=(',', ':')).encode())
    payload = b64url(json.dumps({
        'iss': issuer_id,
        'iat': now - 30,
        'exp': now + 600,
        'aud': 'appstoreconnect-v1',
    }, separators=(',', ':')).encode())
    signing_input = f'{header}.{payload}'.encode('ascii')
    der_sig = subprocess.check_output(
        ['openssl', 'dgst', '-sha256', '-sign', str(p8_path)],
        input=signing_input,
    )
    return f'{header}.{payload}.{b64url(der_ecdsa_to_raw(der_sig))}'


def fetch_profiles_from_asc(jwt_token: str, team_id: str, bundle_id: str, dest_dir: Path) -> None:
    """Download all active IOS_APP_STORE provisioning profiles matching team_id + bundle_id*."""
    dest_dir.mkdir(parents=True, exist_ok=True)
    url = 'https://api.appstoreconnect.apple.com/v1/profiles?' + urllib.parse.urlencode({
        'filter[profileType]': 'IOS_APP_STORE',
        'filter[profileState]': 'ACTIVE',
        'limit': '200',
    })
    matched = {}
    while url:
        req = urllib.request.Request(url, headers={'Authorization': f'Bearer {jwt_token}'})
        with urllib.request.urlopen(req) as resp:
            body = json.load(resp)
        for item in body.get('data', []):
            attrs = item.get('attributes', {})
            raw_b64 = attrs.get('profileContent')
            if not raw_b64:
                continue
            raw_bytes = base64.b64decode(raw_b64)
            decoded = subprocess.check_output(
                ['openssl', 'smime', '-inform', 'der', '-verify', '-noverify'],
                input=raw_bytes,
                stderr=subprocess.DEVNULL,
            )
            plist = plistlib.loads(decoded)
            app_id = plist['Entitlements']['application-identifier']
            prefix = f'{team_id}.{bundle_id}'
            if not app_id.startswith(prefix):
                continue
            suffix = app_id[len(prefix):]
            if suffix not in REQUIRED_SUFFIXES:
                continue
            exp = plist.get('ExpirationDate')
            prev = matched.get(suffix)
            if prev is None or (exp and prev[0] and exp > prev[0]):
                matched[suffix] = (exp, attrs.get('name', suffix or 'main'), raw_bytes)
        url = body.get('links', {}).get('next')

    missing = REQUIRED_SUFFIXES - set(matched.keys())
    if missing:
        raise SystemExit(
            f'App Store Connect API is missing active IOS_APP_STORE profiles for: '
            f'{[bundle_id + s for s in sorted(missing)]}'
        )
    for suffix, (exp, name, raw_bytes) in sorted(matched.items()):
        filename = (suffix.lstrip('.') or 'Telegram') + '.mobileprovision'
        (dest_dir / filename).write_bytes(raw_bytes)
        print(f'Fetched profile for {bundle_id}{suffix} ({name}, expires {exp})')


def validate_and_pack_profiles(profiles_dir: Path, team_id: str, bundle_id: str) -> str:
    found = {}
    for p in sorted(profiles_dir.rglob('*.mobileprovision')):
        decoded = subprocess.check_output(
            ['openssl', 'smime', '-inform', 'der', '-verify', '-noverify', '-in', str(p)],
            stderr=subprocess.DEVNULL,
        )
        plist = plistlib.loads(decoded)
        app_id = plist['Entitlements']['application-identifier']
        prefix = f'{team_id}.{bundle_id}'
        if not app_id.startswith(prefix):
            continue
        suffix = app_id[len(prefix):]
        if suffix in REQUIRED_SUFFIXES:
            found[suffix] = p
    missing = REQUIRED_SUFFIXES - set(found.keys())
    if missing:
        raise SystemExit(f'Missing required .mobileprovision files for: {[bundle_id + s for s in sorted(missing)]}')

    with tempfile.NamedTemporaryFile(suffix='.tar.gz') as tmp:
        with tarfile.open(tmp.name, 'w:gz') as tar:
            for suffix, path in sorted(found.items()):
                arcname = (suffix.lstrip('.') or 'Telegram') + '.mobileprovision'
                tar.add(path, arcname=arcname)
        return base64.b64encode(Path(tmp.name).read_bytes()).decode('ascii')


def ensure_context(org: str, context: str) -> None:
    out = subprocess.check_output(['circleci', 'context', 'list', '--org', org, '--json'], text=True)
    contexts = json.loads(out)
    if any(c.get('name') == context for c in contexts):
        print(f'Using existing CircleCI context: {context}')
        return
    subprocess.run(['circleci', 'context', 'create', context, '--org', org], check=True)
    print(f'Created CircleCI context: {context}')


def set_context_secret(org: str, context: str, name: str, value: str) -> None:
    subprocess.run(
        ['circleci', 'context', 'secret', 'set', context, '--org', org, '--name', name, '--value', value],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    print(f'Synced secret {name} -> context {context}')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--org', default='gh/mjiadfwaff-bot', help='CircleCI organization slug')
    parser.add_argument('--context', default='mixlink-apple-release', help='CircleCI context name')
    parser.add_argument('--config', type=Path, required=True, help='Path to production release JSON config')
    parser.add_argument('--p12', type=Path, required=True, help='Path to Apple Distribution .p12')
    parser.add_argument('--p12-password-file', type=Path, help='Optional file containing .p12 password (prompts if omitted)')
    parser.add_argument('--profiles-dir', type=Path, help='Directory containing 7 .mobileprovision files')
    parser.add_argument('--fetch-profiles-from-asc', action='store_true', help='Auto-fetch 7 App Store profiles from Apple ASC API')
    parser.add_argument('--asc-key-id', required=True, help='App Store Connect API Key ID')
    parser.add_argument('--asc-issuer-id', required=True, help='App Store Connect Issuer ID')
    parser.add_argument('--asc-p8', type=Path, required=True, help='Path to AuthKey_<KEY_ID>.p8')
    args = parser.parse_args()

    if not shutil.which('circleci'):
        raise SystemExit('circleci CLI is not installed')
    if not args.profiles_dir and not args.fetch_profiles_from_asc:
        raise SystemExit('Specify either --profiles-dir or --fetch-profiles-from-asc')

    cfg_text = args.config.read_text(encoding='utf-8')
    cfg = json.loads(cfg_text)
    bundle_id = cfg['bundle_id']
    team_id = cfg['team_id']
    if 'YOUR_' in bundle_id or 'YOUR_' in team_id:
        raise SystemExit('Fill real production values in release JSON config before syncing')

    p12_password = (
        args.p12_password_file.read_text(encoding='utf-8').strip()
        if args.p12_password_file
        else getpass.getpass('Apple Distribution .p12 password: ')
    )

    # Verify .p12 password locally before uploading to CircleCI.
    verify_p12 = subprocess.run(
        ['openssl', 'pkcs12', '-in', str(args.p12), '-passin', f'pass:{p12_password}', '-noout'],
        capture_output=True,
    )
    if verify_p12.returncode != 0:
        # Retry with -legacy for older Apple .p12 exports under OpenSSL 3.
        verify_legacy = subprocess.run(
            ['openssl', 'pkcs12', '-legacy', '-in', str(args.p12), '-passin', f'pass:{p12_password}', '-noout'],
            capture_output=True,
        )
        if verify_legacy.returncode != 0:
            raise SystemExit('Failed to decrypt .p12 with provided password')

    with tempfile.TemporaryDirectory(prefix='mixlink-asc-profiles-') as tmp_dir:
        profiles_dir = args.profiles_dir
        if args.fetch_profiles_from_asc:
            jwt_token = make_asc_jwt(args.asc_key_id, args.asc_issuer_id, args.asc_p8)
            profiles_dir = Path(tmp_dir)
            fetch_profiles_from_asc(jwt_token, team_id, bundle_id, profiles_dir)
        profiles_tar_b64 = validate_and_pack_profiles(profiles_dir, team_id, bundle_id)

    p12_b64 = base64.b64encode(args.p12.read_bytes()).decode('ascii')
    p8_b64 = base64.b64encode(args.asc_p8.read_bytes()).decode('ascii')

    ensure_context(args.org, args.context)
    secrets = {
        'RELEASE_BUILD_CONFIG_JSON': json.dumps(cfg, separators=(',', ':')),
        'RELEASE_DIST_P12_BASE64': p12_b64,
        'RELEASE_DIST_P12_PASSWORD': p12_password,
        'RELEASE_PROFILES_TAR_BASE64': profiles_tar_b64,
        'ASC_API_KEY_ID': args.asc_key_id,
        'ASC_API_ISSUER_ID': args.asc_issuer_id,
        'ASC_API_KEY_P8_BASE64': p8_b64,
    }
    for name, value in secrets.items():
        set_context_secret(args.org, args.context, name, value)

    print(f'Done! All 7 release secrets synced to CircleCI context "{args.context}" for {bundle_id} ({team_id}).')


if __name__ == '__main__':
    main()
