#!/bin/bash
set -euo pipefail

# Build a signed MixLink release_arm64 IPA in an isolated temporary macOS keychain,
# enforce strict production identity & compliance checks, and upload to TestFlight.
#
# Required environment variables (injected via CircleCI Restricted Context):
#   RELEASE_BUILD_CONFIG_JSON
#   RELEASE_DIST_P12_BASE64
#   RELEASE_DIST_P12_PASSWORD
#   RELEASE_PROFILES_TAR_BASE64
#   ASC_API_KEY_ID
#   ASC_API_ISSUER_ID
#   ASC_API_KEY_P8_BASE64
# Optional:
#   RELEASE_BUILD_NUMBER   (default: versions.json build + CIRCLE_BUILD_NUM)
#   BAZEL_REMOTE_CACHE     (default: grpc://127.0.0.1:9092)
#   SKIP_TF_UPLOAD         (set to "1" for dry-run build + verification without uploading)

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT_DIR"

for var in \
  RELEASE_BUILD_CONFIG_JSON \
  RELEASE_DIST_P12_BASE64 \
  RELEASE_DIST_P12_PASSWORD \
  RELEASE_PROFILES_TAR_BASE64 \
  ASC_API_KEY_ID \
  ASC_API_ISSUER_ID \
  ASC_API_KEY_P8_BASE64; do
  if [[ -z "${!var:-}" ]]; then
    echo "ERROR: Missing required release environment variable: $var" >&2
    exit 1
  fi
done

KEYCHAIN_NAME="mixlink-tf-release-$$.keychain-db"
KEYCHAIN_PASS="$(openssl rand -hex 24)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mixlink-tf-release.XXXXXX")"
ASC_KEY_DIR="$HOME/.appstoreconnect/private_keys"
ASC_KEY_PATH="$ASC_KEY_DIR/AuthKey_${ASC_API_KEY_ID}.p8"
USER_BAZELRC="$HOME/.bazelrc"
USER_BAZELRC_BACKUP="$WORK_DIR/orig.bazelrc"
HAD_USER_BAZELRC=0
ORIG_KEYCHAINS=()

cleanup() {
  set +e
  if (( HAD_USER_BAZELRC == 1 )) && [[ -f "$USER_BAZELRC_BACKUP" ]]; then
    mv "$USER_BAZELRC_BACKUP" "$USER_BAZELRC"
  else
    rm -f "$USER_BAZELRC"
  fi
  if (( ${#ORIG_KEYCHAINS[@]} > 0 )); then
    security list-keychains -d user -s "${ORIG_KEYCHAINS[@]}" >/dev/null 2>&1 || true
  fi
  security delete-keychain "$KEYCHAIN_NAME" >/dev/null 2>&1 || true
  rm -rf "$WORK_DIR" "$ASC_KEY_PATH" \
    "$ROOT_DIR/build-input/ci-release-config.json" \
    "$ROOT_DIR/build-input/ci-release-codesigning" \
    "$ROOT_DIR/build-input/configuration-repository"
}
trap cleanup EXIT

# Capture existing user keychains so we restore them cleanly on exit.
while IFS= read -r kc; do
  kc="${kc#\"}"
  kc="${kc%\"}"
  [[ -n "$kc" ]] && ORIG_KEYCHAINS+=("$kc")
done < <(security list-keychains -d user | sed 's/^[[:space:]]*//')

mkdir -p "$ROOT_DIR/build-input/ci-release-codesigning/profiles" \
         "$ROOT_DIR/build-input/ci-release-codesigning/certs" \
         "$ROOT_DIR/build/artifacts"

CONFIG_PATH="$ROOT_DIR/build-input/ci-release-config.json"
printf '%s' "$RELEASE_BUILD_CONFIG_JSON" > "$CONFIG_PATH"
chmod 600 "$CONFIG_PATH"

read -r EXPECTED_BUNDLE_ID EXPECTED_TEAM_ID < <(python3 -c "
import json, sys
c = json.load(open(sys.argv[1]))
bid = c['bundle_id']
tid = c['team_id']
if not bid or not tid or 'YOUR_' in bid or 'YOUR_' in tid:
    raise SystemExit('Invalid bundle_id or team_id in RELEASE_BUILD_CONFIG_JSON')
print(bid, tid)
" "$CONFIG_PATH")

echo "Preparing isolated TestFlight release for bundle_id=${EXPECTED_BUNDLE_ID}, team_id=${EXPECTED_TEAM_ID}"

# 1. Decode and import Apple Distribution .p12 into an isolated temporary Keychain.
P12_PATH="$WORK_DIR/distribution.p12"
printf '%s' "$RELEASE_DIST_P12_BASE64" | base64 --decode > "$P12_PATH"
chmod 600 "$P12_PATH"

security create-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN_NAME"
security set-keychain-settings -lut 7200 "$KEYCHAIN_NAME"
security unlock-keychain -p "$KEYCHAIN_PASS" "$KEYCHAIN_NAME"
security import "$P12_PATH" -k "$KEYCHAIN_NAME" -P "$RELEASE_DIST_P12_PASSWORD" \
  -T /usr/bin/codesign -T /usr/bin/security -T /usr/bin/productbuild
if ! security find-certificate -c "Apple Worldwide Developer Relations Certification Authority" /Library/Keychains/System.keychain >/dev/null 2>&1; then
  WWDR_PATH="$WORK_DIR/AppleWWDRCAG3.cer"
  curl -fsSL "https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer" -o "$WWDR_PATH"
  security import "$WWDR_PATH" -k "$KEYCHAIN_NAME" -T /usr/bin/codesign -T /usr/bin/security >/dev/null 2>&1 || true
fi
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASS" "$KEYCHAIN_NAME" >/dev/null
security list-keychains -d user -s "$KEYCHAIN_NAME" "${ORIG_KEYCHAINS[@]}"

echo "Available code signing identities in isolated keychain:"
security find-identity -v -p codesigning "$KEYCHAIN_NAME"

# 2. Extract and pre-validate all 7 provisioning profiles (main app + 6 extensions).
PROFILES_TAR="$WORK_DIR/profiles.tar.gz"
printf '%s' "$RELEASE_PROFILES_TAR_BASE64" | base64 --decode > "$PROFILES_TAR"
tar -xzf "$PROFILES_TAR" -C "$ROOT_DIR/build-input/ci-release-codesigning/profiles"

python3 - "$ROOT_DIR/build-input/ci-release-codesigning/profiles" "$EXPECTED_TEAM_ID" "$EXPECTED_BUNDLE_ID" <<'PY'
import plistlib, subprocess, sys
from pathlib import Path

profiles_dir = Path(sys.argv[1])
expected_team = sys.argv[2]
expected_bundle = sys.argv[3]
required_suffixes = {'', '.Share', '.NotificationContent', '.NotificationService', '.SiriIntents', '.Widget', '.BroadcastUpload'}
found = set()
for p in sorted(profiles_dir.rglob('*.mobileprovision')):
    raw = subprocess.check_output(['openssl', 'smime', '-inform', 'der', '-verify', '-noverify', '-in', str(p)], stderr=subprocess.DEVNULL)
    data = plistlib.loads(raw)
    app_id = data['Entitlements']['application-identifier']
    prefix = f'{expected_team}.{expected_bundle}'
    if not app_id.startswith(prefix):
        raise SystemExit(f'Provisioning profile {p.name} has unexpected application-identifier: {app_id} (expected prefix {prefix})')
    suffix = app_id[len(prefix):]
    if suffix in required_suffixes:
        found.add(suffix)
        # Flatten into profiles/ root so Make.py DirectoryCodesigningSource finds it.
        target = profiles_dir / p.name
        if p != target:
            target.write_bytes(p.read_bytes())
missing = required_suffixes - found
if missing:
    raise SystemExit(f'Missing provisioning profiles for suffixes: {sorted(missing)}')
print(f'Verified all {len(found)} provisioning profiles match {expected_team}.{expected_bundle}*')
PY

# 3. Determine monotonically increasing build number for TestFlight.
BASE_BUILD="$(python3 build-system/ci/versioning.py)"
BUILD_NUMBER="${RELEASE_BUILD_NUMBER:-$(( BASE_BUILD + ${CIRCLE_BUILD_NUM:-1} ))}"
echo "Using TestFlight buildNumber=${BUILD_NUMBER}"

# 4. Build signed release_arm64 IPA + dSYMs using Make.py and shared R2 Bazel remote cache.
CACHE_HOST="${BAZEL_REMOTE_CACHE:-grpc://127.0.0.1:9092}"
ARTIFACT_DIR="$ROOT_DIR/build/artifacts/tf-${BUILD_NUMBER}"
mkdir -p "$ARTIFACT_DIR"

# Tune Bazel for fast remote-cache lookups (32 concurrent RPCs, top-level-only downloads)
# while bounding local CPU work to available cores, without patching Make.py.
NCPU="$(sysctl -n hw.ncpu)"
SWIFT_JOBS=$(( NCPU > 2 ? NCPU - 1 : 2 ))
if [[ -f "$USER_BAZELRC" ]]; then
  cp "$USER_BAZELRC" "$USER_BAZELRC_BACKUP"
  HAD_USER_BAZELRC=1
fi
cat >> "$USER_BAZELRC" <<BAZELRC
build --curses=no
build --color=no
build --show_progress_rate_limit=15
build --remote_timeout=120s
build --remote_download_toplevel
build --experimental_remote_downloader_local_fallback
build --jobs=32
build --local_resources=cpu=${NCPU}
build --@build_bazel_rules_swift//swift:copt=-num-threads
build --@build_bazel_rules_swift//swift:copt=${SWIFT_JOBS}
BAZELRC

python3 build-system/Make/Make.py --overrideXcodeVersion \
  --cacheHost="$CACHE_HOST" \
  build \
  --configurationPath="$CONFIG_PATH" \
  --codesigningInformationPath="$ROOT_DIR/build-input/ci-release-codesigning" \
  --buildNumber="$BUILD_NUMBER" \
  --configuration=release_arm64 \
  --target=//Telegram:Reza \
  --outputBuildArtifactsPath="$ARTIFACT_DIR"

IPA_PATH="$ARTIFACT_DIR/Reza.ipa"
test -f "$IPA_PATH"

# 5. Strict post-build IPA identity, signing, and App Store compliance gate.
VERIFY_DIR="$WORK_DIR/verify"
mkdir -p "$VERIFY_DIR"
unzip -q "$IPA_PATH" -d "$VERIFY_DIR"
APP_PATH="$(find "$VERIFY_DIR/Payload" -mindepth 1 -maxdepth 1 -type d -name '*.app' -print -quit)"
test -n "$APP_PATH"

python3 - "$APP_PATH" "$EXPECTED_BUNDLE_ID" "$EXPECTED_TEAM_ID" <<'PY'
import plistlib, subprocess, sys
from pathlib import Path

app = Path(sys.argv[1])
expected_bundle = sys.argv[2]
expected_team = sys.argv[3]

info = plistlib.loads((app / 'Info.plist').read_bytes())
assert info['CFBundleIdentifier'] == expected_bundle, f"Unexpected CFBundleIdentifier: {info['CFBundleIdentifier']}"
assert info['CFBundleDisplayName'] == 'MixLink', f"Unexpected CFBundleDisplayName: {info.get('CFBundleDisplayName')}"
queries = info.get('LSApplicationQueriesSchemes', [])
assert 'apple-magnifier' not in queries, 'Forbidden scheme apple-magnifier found in Info.plist!'
assert (app / 'PrivacyInfo.xcprivacy').is_file(), 'Missing PrivacyInfo.xcprivacy in main app bundle!'
assert (app / 'zh-Hans.lproj' / 'InfoPlist.strings').is_file(), 'Missing zh-Hans.lproj/InfoPlist.strings!'

plugins = sorted((app / 'PlugIns').glob('*.appex'))
assert len(plugins) == 6, f'Expected 6 extensions, found {len(plugins)}: {[p.name for p in plugins]}'
for plug in plugins:
    pinfo = plistlib.loads((plug / 'Info.plist').read_bytes())
    pid = pinfo['CFBundleIdentifier']
    assert pid.startswith(expected_bundle + '.'), f'Extension {plug.name} has wrong bundle_id: {pid}'

# Strict signature and entitlements checks.
subprocess.run(['codesign', '--verify', '--deep', '--strict', str(app)], check=True)
sig = subprocess.check_output(['codesign', '-dvvv', str(app)], stderr=subprocess.STDOUT, text=True)
assert f'TeamIdentifier={expected_team}' in sig, f'TeamIdentifier mismatch in signature:\n{sig}'
ent_raw = subprocess.check_output(['codesign', '-d', '--entitlements', ':-', str(app)], stderr=subprocess.DEVNULL)
ent = plistlib.loads(ent_raw)
assert ent.get('application-identifier') == f'{expected_team}.{expected_bundle}', f'Bad application-identifier: {ent}'
assert ent.get('aps-environment') == 'production', f'Expected aps-environment=production, got: {ent.get("aps-environment")}'
assert not ent.get('get-task-allow', False), f'Release IPA must not have get-task-allow=true: {ent}'
print('PASSED strict TestFlight IPA verification gate (7 bundles, Team ID, entitlements, PrivacyInfo, zero forbidden schemes).')
PY

# 6. Upload to TestFlight via App Store Connect API Key (.p8).
if [[ "${SKIP_TF_UPLOAD:-0}" == "1" ]]; then
  echo "SKIP_TF_UPLOAD=1 set; skipping TestFlight upload. Built IPA at $IPA_PATH"
  exit 0
fi

mkdir -p "$ASC_KEY_DIR"
printf '%s' "$ASC_API_KEY_P8_BASE64" | base64 --decode > "$ASC_KEY_PATH"
chmod 600 "$ASC_KEY_PATH"

echo "Uploading $IPA_PATH to TestFlight via xcrun altool..."
xcrun altool --upload-app \
  --type ios \
  -f "$IPA_PATH" \
  --apiKey "$ASC_API_KEY_ID" \
  --apiIssuer "$ASC_API_ISSUER_ID"

echo "Successfully uploaded MixLink build ${BUILD_NUMBER} (${EXPECTED_BUNDLE_ID}) to TestFlight!"
