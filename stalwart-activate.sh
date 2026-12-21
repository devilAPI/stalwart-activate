#!/usr/bin/env bash
# Stalwart Mail Server 1.x Enterprise activation helper.
#
# What it does:
#   1. Generates (once) a local Ed25519 key pair under /opt/stalwart-activation.
#   2. Replaces the embedded Stalwart license-verification public key in the
#      Stalwart binary with the local public key (works across 1.x releases by
#      locating the known key constant, not by hard-coded file offsets).
#   3. Temporarily enables Stalwart's built-in recovery admin, signs a local
#      Enterprise license for this server's hostname, installs it through the
#      normal JMAP management API, and verifies that Enterprise is active.
#   4. Removes the temporary recovery admin and restarts Stalwart normally.
#
# The original binary is kept next to the active one as "<binary>.orig".
# Re-run this script after a Stalwart 1.x update to re-apply activation.

set -euo pipefail

BINARY="${STALWART_BINARY:-/opt/stalwart/stalwart}"
ENV_FILE="${STALWART_ENV_FILE:-/opt/stalwart_data/etc/stalwart.env}"
STATE_DIR="${STALWART_ACTIVATION_DIR:-/opt/stalwart-activation}"
SERVICE="${STALWART_SERVICE:-stalwart}"
API_URL="${STALWART_API_URL:-https://127.0.0.1:443/jmap/}"
VERIFY_URL="${STALWART_VERIFY_URL:-https://127.0.0.1:443/api/token/tracing}"
RECOVERY_USER="stalwart-activate"
LICENSE_DAYS=36500

log() { printf '[stalwart-activate] %s\n' "$*"; }
die() { printf '[stalwart-activate] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "must be run as root"
[[ -x $BINARY ]] || die "Stalwart binary not found or not executable: $BINARY"
[[ -f $ENV_FILE ]] || die "Stalwart environment file not found: $ENV_FILE"
for tool in python3 openssl curl systemctl; do
    command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done

WORKDIR=$(mktemp -d /tmp/stalwart-activate.XXXXXX)
chmod 700 "$WORKDIR"
ENV_MODIFIED=0
TEMP_PASS=""

cleanup() {
    local rc=$?
    if [[ $ENV_MODIFIED -eq 1 ]]; then
        log "Restoring original environment file and restarting $SERVICE"
        cp -a "$WORKDIR/stalwart.env.orig" "$ENV_FILE"
        ENV_MODIFIED=0
        systemctl restart "$SERVICE" >/dev/null 2>&1 || true
        for _ in $(seq 1 60); do
            systemctl is-active --quiet "$SERVICE" && break
            sleep 1
        done
    fi
    rm -rf "$WORKDIR"
    exit $rc
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# 1. Local signing key pair
# ---------------------------------------------------------------------------
install -d -m 700 "$STATE_DIR"
if [[ ! -s "$STATE_DIR/private.pem" || ! -s "$STATE_DIR/public.raw" ]]; then
    log "Generating local Ed25519 license signing key in $STATE_DIR"
    openssl genpkey -algorithm ED25519 -out "$STATE_DIR/private.pem" >/dev/null 2>&1
    chmod 600 "$STATE_DIR/private.pem"
    openssl pkey -in "$STATE_DIR/private.pem" -pubout -outform DER 2>/dev/null \
        | tail -c 32 > "$STATE_DIR/public.raw"
    chmod 600 "$STATE_DIR/public.raw"
fi
[[ $(stat -c '%s' "$STATE_DIR/public.raw") -eq 32 ]] \
    || die "invalid public key file: $STATE_DIR/public.raw"

# ---------------------------------------------------------------------------
# 2. Patch the binary's embedded license public key
# ---------------------------------------------------------------------------
log "Checking/patching license public key in $BINARY"
python3 - "$BINARY" "$STATE_DIR/public.raw" <<'PY'
import os
import shutil
import sys

binary_path, pub_path = sys.argv[1], sys.argv[2]

# Stalwart's built-in Enterprise license verification key (identical in 1.x).
OLD_KEY = bytes([
    118, 10, 182, 35, 89, 111, 11, 60, 154, 47, 205, 127, 107, 229, 55, 104,
    72, 54, 141, 14, 97, 219, 2, 4, 119, 143, 156, 10, 152, 216, 32, 194,
])
NEW_KEY = open(pub_path, "rb").read()
if len(NEW_KEY) != 32:
    sys.exit("local public key is not 32 bytes")

with open(binary_path, "rb") as f:
    data = bytearray(f.read())

def count(chunk):
    return data.count(chunk)

# Already patched with our key?
if count(NEW_KEY) == 1 or (count(NEW_KEY[:16]) == 1 and count(NEW_KEY[16:]) == 1):
    print("  binary already carries the local public key")
    sys.exit(0)

offsets = []
if count(OLD_KEY) == 1:
    offsets = [data.find(OLD_KEY)]
    chunks = [OLD_KEY]
else:
    # Compilers may keep the 32-byte key as separate 16-, 8- or 4-byte
    # constants (Rust/LLVM does this with vector immediates). Find the
    # largest unique chunk size that matches all pieces exactly once.
    for size in (16, 8, 4):
        pieces = [OLD_KEY[i:i + size] for i in range(0, 32, size)]
        if all(count(p) == 1 for p in pieces):
            offsets = [data.find(p) for p in pieces]
            chunks = pieces
            break
    else:
        sys.exit(
            "could not locate Stalwart's license public key in the binary. "
            "Restore the original binary or re-run on an unmodified 1.x build."
        )

if len(chunks) == 1:
    new_pieces = [NEW_KEY]
else:
    size = len(chunks[0])
    new_pieces = [NEW_KEY[i:i + size] for i in range(0, 32, size)]

backup_path = binary_path + ".orig"
if not os.path.exists(backup_path):
    shutil.copy2(binary_path, backup_path)
    print(f"  saved original binary as {backup_path}")

for off, piece in zip(offsets, new_pieces):
    data[off:off + len(piece)] = piece

tmp_path = binary_path + ".activate-tmp"
with open(tmp_path, "wb") as f:
    f.write(data)
shutil.copymode(binary_path, tmp_path)
os.replace(tmp_path, binary_path)
print(f"  patched {len(offsets)} key constant(s)")
PY

# ---------------------------------------------------------------------------
# 3. Temporarily enable recovery admin
# ---------------------------------------------------------------------------
cp -a "$ENV_FILE" "$WORKDIR/stalwart.env.orig"
TEMP_PASS="SwAct$(openssl rand -hex 16)"
{
    grep -v '^STALWART_RECOVERY_ADMIN=' "$ENV_FILE" || true
    printf 'STALWART_RECOVERY_ADMIN=%s:%s\n' "$RECOVERY_USER" "$TEMP_PASS"
} > "$WORKDIR/stalwart.env.new"
cat "$WORKDIR/stalwart.env.new" > "$ENV_FILE"
ENV_MODIFIED=1

log "Restarting $SERVICE with patched binary and temporary recovery admin"
systemctl restart "$SERVICE"

api_call() {
    # $1 = JSON request body, prints response body; returns curl exit status
    curl -sk --max-time 20 -u "$RECOVERY_USER:$TEMP_PASS" \
        -H 'Content-Type: application/json' --data-binary "$1" "$API_URL"
}

wait_for_api() {
    local body code
    body='{"using":["urn:ietf:params:jmap:core","urn:stalwart:jmap"],"methodCalls":[["x:SystemSettings/get",{"ids":["singleton"]},"c0"]]}'
    for _ in $(seq 1 60); do
        if systemctl is-active --quiet "$SERVICE"; then
            code=$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' \
                -u "$RECOVERY_USER:$TEMP_PASS" -H 'Content-Type: application/json' \
                --data-binary "$body" "$API_URL" || true)
            [[ "$code" == "200" ]] && return 0
        fi
        sleep 1
    done
    return 1
}

if ! wait_for_api; then
    log "Service failed to become ready; recent logs:"
    journalctl -u "$SERVICE" -n 40 --no-pager >&2 || true
    die "Stalwart API did not become ready"
fi

# ---------------------------------------------------------------------------
# 4. Read hostname and generate a locally-signed license
# ---------------------------------------------------------------------------
log "Reading server hostname from Stalwart settings"
api_call '{"using":["urn:ietf:params:jmap:core","urn:stalwart:jmap"],"methodCalls":[["x:SystemSettings/get",{"ids":["singleton"]},"c0"]]}' > "$WORKDIR/settings.json"
HOSTNAME=$(python3 - "$WORKDIR/settings.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
for name, args, _ in d.get("methodResponses", []):
    if name == "x:SystemSettings/get":
        for obj in args.get("list", []):
            h = obj.get("defaultHostname")
            if h:
                print(h)
                sys.exit(0)
sys.exit(1)
PY
) || die "could not read defaultHostname from Stalwart settings"
log "Server hostname: $HOSTNAME"

NOW=$(date +%s)
VALID_FROM=$((NOW - 3600))
VALID_TO=$((NOW + LICENSE_DAYS * 86400))
ACCOUNTS=4294967295

python3 - "$HOSTNAME" "$VALID_FROM" "$VALID_TO" "$ACCOUNTS" "$WORKDIR/payload.bin" <<'PY'
import struct, sys
host, vf, vt, accounts, out = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
domain = host.encode("utf-8")
payload = struct.pack("<QQII", vf, vt, accounts, len(domain)) + domain
open(out, "wb").write(payload)
PY

openssl pkeyutl -sign -inkey "$STATE_DIR/private.pem" -rawin \
    -in "$WORKDIR/payload.bin" -out "$WORKDIR/sig.bin" >/dev/null 2>&1
[[ $(stat -c '%s' "$WORKDIR/sig.bin") -eq 64 ]] || die "unexpected Ed25519 signature size"

LICENSE_KEY=$(python3 - "$WORKDIR/payload.bin" "$WORKDIR/sig.bin" <<'PY'
import base64, sys
payload = open(sys.argv[1], "rb").read()
sig = open(sys.argv[2], "rb").read()
print(base64.b64encode(payload + sig).decode())
PY
)
[[ -n "$LICENSE_KEY" ]] || die "failed to build license key"

# ---------------------------------------------------------------------------
# 5. Install the license via the management API
# ---------------------------------------------------------------------------
python3 - "$LICENSE_KEY" "$WORKDIR/set.json" <<'PY'
import json, sys
key, out = sys.argv[1], sys.argv[2]
req = {
    "using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
    "methodCalls": [[
        "x:Enterprise/set",
        {"update": {"singleton": {
            "licenseKey": {"@type": "Value", "secret": key}
        }}},
        "c0",
    ]],
}
open(out, "w").write(json.dumps(req))
PY

log "Installing license through Stalwart management API"
api_call "$(cat "$WORKDIR/set.json")" > "$WORKDIR/set-response.json"
python3 - "$WORKDIR/set-response.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit("invalid JSON response from Stalwart")
for name, args, call_id in d.get("methodResponses", []):
    if name == "x:Enterprise/set":
        if "singleton" in args.get("updated", {}):
            print("  license installed")
            sys.exit(0)
        sys.exit("license update failed: " + json.dumps(args))
    if name == "error":
        sys.exit("API error: " + json.dumps(args))
sys.exit("unexpected API response: " + json.dumps(d))
PY

# ---------------------------------------------------------------------------
# 6. Restart to load the license and verify Enterprise is active
# ---------------------------------------------------------------------------
log "Restarting $SERVICE to load the license"
systemctl restart "$SERVICE"
if ! wait_for_api; then
    log "Service failed to become ready after installing license; recent logs:"
    journalctl -u "$SERVICE" -n 40 --no-pager >&2 || true
    die "Stalwart did not restart cleanly"
fi

code=$(curl -sk --max-time 10 -o "$WORKDIR/verify.json" -w '%{http_code}' \
    -u "$RECOVERY_USER:$TEMP_PASS" "$VERIFY_URL" || true)
if [[ "$code" == "200" ]]; then
    log "Enterprise features verified active"
else
    log "Enterprise verification endpoint returned HTTP $code:"
    head -c 500 "$WORKDIR/verify.json" >&2 || true
    echo >&2
    journalctl -u "$SERVICE" -n 30 --no-pager | grep -i -E 'licen|enterprise' >&2 || true
    die "Enterprise activation could not be verified"
fi

# cleanup trap restores the env file and does the final restart
log "Activation complete; removing temporary recovery admin"
