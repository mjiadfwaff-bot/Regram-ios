#!/bin/bash
set -euo pipefail

# Start a local bazel-remote proxy backed by Cloudflare R2 (S3-compatible API).
# Works both in GitHub Actions (R2_DAEMON=1) and on local developer Macs (default foreground).

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
ENV_FILE="${R2_ENV_FILE:-$ROOT_DIR/build-input/r2-cache.env}"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

: "${R2_ENDPOINT:?R2_ENDPOINT is required (e.g. https://<ACCOUNT_ID>.r2.cloudflarestorage.com)}"
: "${R2_BUCKET:?R2_BUCKET is required}"
: "${R2_ACCESS_KEY_ID:?R2_ACCESS_KEY_ID is required}"
: "${R2_SECRET_ACCESS_KEY:?R2_SECRET_ACCESS_KEY is required}"

BAZEL_REMOTE_VERSION="${BAZEL_REMOTE_VERSION:-2.6.4}"
R2_PREFIX="${R2_PREFIX:-reza-bazel-v1}"
R2_CACHE_DIR="${R2_CACHE_DIR:-$ROOT_DIR/build-input/bazel-remote-cache}"
R2_CACHE_MAX_SIZE_GB="${R2_CACHE_MAX_SIZE_GB:-30}"
R2_GRPC_ADDR="${R2_GRPC_ADDR:-127.0.0.1:9092}"
R2_HTTP_ADDR="${R2_HTTP_ADDR:-127.0.0.1:8080}"
R2_UPDATE_TIMESTAMPS="${R2_UPDATE_TIMESTAMPS:-false}"
R2_DAEMON="${R2_DAEMON:-0}"
R2_PID_FILE="${R2_PID_FILE:-$ROOT_DIR/build-input/bazel-remote.pid}"
R2_LOG_FILE="${R2_LOG_FILE:-$ROOT_DIR/build-input/bazel-remote.log}"

# Normalize endpoint to bare host[:port] expected by bazel-remote --s3.endpoint.
endpoint="${R2_ENDPOINT#https://}"
endpoint="${endpoint#http://}"
endpoint="${endpoint%%/*}"
if [[ -z "$endpoint" ]]; then
  echo "Invalid R2_ENDPOINT" >&2
  exit 1
fi

# Fail fast if the R2 endpoint hostname cannot resolve (avoids silent 60-minute Bazel retry loops).
endpoint_host="${endpoint%%:*}"
if ! python3 -c "import socket, sys; socket.getaddrinfo(sys.argv[1], 443)" "$endpoint_host" >/dev/null 2>&1; then
  echo "ERROR: Cannot resolve R2 endpoint host '$endpoint_host'. Check R2_ENDPOINT (e.g. https://<ACCOUNT_ID>.r2.cloudflarestorage.com)." >&2
  exit 1
fi

# Fail fast if R2 credentials lack Object Read & Write permission on R2_BUCKET.
if [[ "${R2_SKIP_PREFLIGHT:-0}" != "1" ]]; then
  python3 - "$endpoint" "$R2_BUCKET" "$R2_PREFIX" <<'PY'
import datetime, hashlib, hmac, os, sys, urllib.error, urllib.request

endpoint, bucket, prefix = sys.argv[1], sys.argv[2], sys.argv[3].strip("/")
access_key = os.environ["R2_ACCESS_KEY_ID"]
secret_key = os.environ["R2_SECRET_ACCESS_KEY"]
region = "auto"
service = "s3"
key = f"{prefix}/.r2-healthcheck" if prefix else ".r2-healthcheck"

def sign(key_bytes: bytes, msg: str) -> bytes:
    return hmac.new(key_bytes, msg.encode("utf-8"), hashlib.sha256).digest()

def s3_request(method: str, body: bytes = b"") -> int:
    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date_stamp = now.strftime("%Y%m%d")
    payload_hash = hashlib.sha256(body).hexdigest()
    canonical_uri = f"/{bucket}/{key}"
    canonical_headers = (
        f"host:{endpoint}\n"
        f"x-amz-content-sha256:{payload_hash}\n"
        f"x-amz-date:{amz_date}\n"
    )
    signed_headers = "host;x-amz-content-sha256;x-amz-date"
    canonical_request = f"{method}\n{canonical_uri}\n\n{canonical_headers}\n{signed_headers}\n{payload_hash}"
    credential_scope = f"{date_stamp}/{region}/{service}/aws4_request"
    string_to_sign = (
        f"AWS4-HMAC-SHA256\n{amz_date}\n{credential_scope}\n"
        + hashlib.sha256(canonical_request.encode("utf-8")).hexdigest()
    )
    k_date = sign(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    k_region = sign(k_date, region)
    k_service = sign(k_region, service)
    k_signing = sign(k_service, "aws4_request")
    signature = hmac.new(k_signing, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
    auth = f"AWS4-HMAC-SHA256 Credential={access_key}/{credential_scope}, SignedHeaders={signed_headers}, Signature={signature}"
    req = urllib.request.Request(f"https://{endpoint}{canonical_uri}", data=(body if method == "PUT" else None), method=method)
    req.add_header("x-amz-content-sha256", payload_hash)
    req.add_header("x-amz-date", amz_date)
    req.add_header("Authorization", auth)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return resp.status
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", errors="replace")[:300]
        raise SystemExit(f"ERROR: R2 S3v4 {method} /{bucket}/{key} failed with HTTP {e.code}: {detail}")

put_code = s3_request("PUT", b"ok\n")
del_code = s3_request("DELETE")
print(f"R2 S3v4 write/delete preflight OK (PUT={put_code}, DELETE={del_code}, bucket={bucket}, prefix={prefix})")
PY
fi

os_name="$(uname -s | tr '[:upper:]' '[:lower:]')"
arch_name="$(uname -m)"
case "$arch_name" in
  arm64|aarch64) arch_name="arm64" ;;
  x86_64|amd64) arch_name="amd64" ;;
  *)
    echo "Unsupported architecture: $arch_name" >&2
    exit 1
    ;;
esac

mkdir -p "$ROOT_DIR/build-input" "$R2_CACHE_DIR"
bin_name="bazel-remote-${BAZEL_REMOTE_VERSION}-${os_name}-${arch_name}"
bin_path="$ROOT_DIR/build-input/$bin_name"

if [[ ! -x "$bin_path" ]]; then
  download_url="https://github.com/buchgr/bazel-remote/releases/download/v${BAZEL_REMOTE_VERSION}/${bin_name}"
  echo "Downloading ${bin_name}..."
  curl --fail --location --retry 3 "$download_url" -o "$bin_path.tmp"
  chmod +x "$bin_path.tmp"
  mv "$bin_path.tmp" "$bin_path"
fi

# Pass credentials strictly via environment variables so they never appear in process lists.
export BAZEL_REMOTE_S3_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
export BAZEL_REMOTE_S3_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"

args=(
  "--dir=$R2_CACHE_DIR"
  "--max_size=$R2_CACHE_MAX_SIZE_GB"
  "--grpc_address=$R2_GRPC_ADDR"
  "--http_address=$R2_HTTP_ADDR"
  "--experimental_remote_asset_api=true"
  "--s3.endpoint=$endpoint"
  "--s3.bucket=$R2_BUCKET"
  "--s3.prefix=$R2_PREFIX"
  "--s3.bucket_lookup_type=path"
  "--s3.auth_method=access_key"
  "--s3.signature_type=v4"
  "--s3.region=auto"
  "--s3.disable_ssl=false"
  "--s3.max_idle_conns=64"
  "--s3.update_timestamps=$R2_UPDATE_TIMESTAMPS"
)

if [[ "$R2_DAEMON" == "1" ]]; then
  if [[ -f "$R2_PID_FILE" ]] && kill -0 "$(cat "$R2_PID_FILE")" 2>/dev/null; then
    echo "bazel-remote is already running (PID $(cat "$R2_PID_FILE"))"
    exit 0
  fi
  nohup "$bin_path" "${args[@]}" </dev/null >"$R2_LOG_FILE" 2>&1 &
  pid=$!
  echo "$pid" >"$R2_PID_FILE"

  for _ in $(seq 1 30); do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "bazel-remote exited unexpectedly. Recent log:" >&2
      tail -n 40 "$R2_LOG_FILE" >&2 || true
      rm -f "$R2_PID_FILE"
      exit 1
    fi
    if curl -sf "http://${R2_HTTP_ADDR}/status" >/dev/null 2>&1; then
      echo "bazel-remote ready (PID $pid, gRPC: grpc://${R2_GRPC_ADDR}, prefix: ${R2_PREFIX})"
      exit 0
    fi
    sleep 1
  done

  echo "Timed out waiting for bazel-remote health check. Recent log:" >&2
  tail -n 40 "$R2_LOG_FILE" >&2 || true
  kill "$pid" 2>/dev/null || true
  rm -f "$R2_PID_FILE"
  exit 1
else
  echo "Starting bazel-remote (gRPC: grpc://${R2_GRPC_ADDR}, HTTP: http://${R2_HTTP_ADDR}, prefix: ${R2_PREFIX})"
  echo "$$" >"$R2_PID_FILE"
  exec "$bin_path" "${args[@]}"
fi
