#!/usr/bin/env bash
# Stalwart Mail Server 1.x Enterprise activation helper.
#
# What it does:
#   1. Generates (once) a local Ed25519 key pair under /opt/stalwart-activation.
#   2. Replaces the embedded Stalwart license-verification public key in the
#      Stalwart binary with the local public key. The known 1.x key constant is
#      located by content, not by fixed file offsets, and the patch is only
#      applied if the key layout is found unambiguously.
#   3. Temporarily enables Stalwart's built-in recovery admin, signs a local
#      Enterprise license for this server's hostname, installs it through the
#      normal JMAP management API, and verifies that Enterprise is active.
#   4. Removes the temporary recovery admin and restarts Stalwart normally.
#
# The original binary is kept next to the active one as "<binary>.orig".
# Re-run this script after a Stalwart 1.x update to re-apply activation.
#
# Tested against the official x86_64 Linux binaries of Stalwart 1.0.0 through
# 1.3.2; the license format, embedded key, recovery admin and JMAP API are
# unchanged across all 1.x releases.

set -Eeuo pipefail

log()  { printf '[stalwart-activate] %s\n' "$*"; }
warn() { printf '[stalwart-activate] WARNING: %s\n' "$*" >&2; }
die()  { printf '[stalwart-activate] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "must be run as root"

SERVICE="${STALWART_SERVICE:-stalwart}"
STATE_DIR="${STALWART_ACTIVATION_DIR:-/opt/stalwart-activation}"
RECOVERY_USER="stalwart-activate"
LICENSE_DAYS=36500

for tool in python3 openssl curl systemctl; do
    command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done

install -d -m 700 "$STATE_DIR"
if command -v flock >/dev/null 2>&1; then
    exec 9>"$STATE_DIR/.lock"
    flock -n 9 || die "another activation is already running"
fi

# ---------------------------------------------------------------------------
# Locate binary / config / environment file (systemd service, with overrides)
# ---------------------------------------------------------------------------
UNIT_EXEC=$(systemctl show "$SERVICE" -p ExecStart --value 2>/dev/null || true)
UNIT_ENV=$(systemctl show "$SERVICE" -p EnvironmentFiles --value 2>/dev/null || true)

BINARY="${STALWART_BINARY:-}"
if [[ -z $BINARY ]]; then
    BINARY=$(python3 - "$UNIT_EXEC" <<'PY'
import re, sys
s = sys.argv[1]
m = re.search(r'path=([^;\s]+)', s) or re.search(r'argv\[\]=([^\s;]+)', s)
print(m.group(1) if m else '')
PY
)
    [[ -n $BINARY ]] || BINARY=/opt/stalwart/stalwart
fi
BINARY=$(readlink -f "$BINARY" 2>/dev/null || printf '%s' "$BINARY")
[[ -x $BINARY ]] || die "Stalwart binary not found or not executable: $BINARY"

CONFIG_FILE="${STALWART_CONFIG_FILE:-}"
if [[ -z $CONFIG_FILE ]]; then
    CONFIG_FILE=$(python3 - "$UNIT_EXEC" <<'PY'
import re, sys
s = sys.argv[1]
m = re.search(r'(?:--config[=\s]+|(?:^|\s)-c[=\s]+)([^\s;]+)', s)
print(m.group(1) if m else '')
PY
)
fi

ENV_FILE="${STALWART_ENV_FILE:-}"
if [[ -z $ENV_FILE ]]; then
    ENV_FILE=$(python3 - "$UNIT_ENV" <<'PY'
import re, sys
s = sys.argv[1]
m = re.match(r'\s*([^\s(]+)', s)
print(m.group(1) if m else '')
PY
)
fi
if [[ -z $ENV_FILE ]]; then
    if [[ -n $CONFIG_FILE && -e "$(dirname "$CONFIG_FILE")/stalwart.env" ]]; then
        ENV_FILE="$(dirname "$CONFIG_FILE")/stalwart.env"
    else
        ENV_FILE=/opt/stalwart_data/etc/stalwart.env
    fi
fi
[[ -d $(dirname "$ENV_FILE") ]] || die "environment file directory does not exist: $(dirname "$ENV_FILE")"

VERSION=$("$BINARY" --version 2>/dev/null | head -n 1 | tr -d '\r' || true)
if [[ -n $VERSION ]]; then
    [[ $VERSION == 1.* ]] || die "unsupported Stalwart version '$VERSION' (this script supports 1.x only)"
    log "Detected Stalwart $VERSION"
else
    warn "could not determine Stalwart version; continuing"
fi

WORKDIR=$(mktemp -d /tmp/stalwart-activate.XXXXXX)
chmod 700 "$WORKDIR"
ENV_EXISTED=0
ENV_DIRTY=0
SERVICE_TEMP_ENV=0
RESTARTED_WITH_PATCH=0
PATCHED_THIS_RUN=0
LICENSE_INSTALLED=0
CLEANUP_DONE=0
TEMP_PASS=""
API_URL="${STALWART_API_URL:-}"

wait_active() {
    local tries="${1:-60}" i
    for ((i = 0; i < tries; i++)); do
        systemctl is-active --quiet "$SERVICE" && return 0
        sleep 1
    done
    return 1
}

restore_env() {
    [[ $ENV_DIRTY -eq 1 ]] || return 0
    if [[ $ENV_EXISTED -eq 1 && -f "$WORKDIR/stalwart.env.orig" ]]; then
        cat "$WORKDIR/stalwart.env.orig" > "$ENV_FILE" || warn "failed to restore $ENV_FILE"
    else
        rm -f "$ENV_FILE"
    fi
    ENV_DIRTY=0
}

cleanup() {
    local rc=$? tmp
    trap - EXIT INT TERM
    if [[ $CLEANUP_DONE -eq 1 ]]; then
        exit "$rc"
    fi
    CLEANUP_DONE=1
    set +e

    restore_env

    if [[ $rc -ne 0 && $LICENSE_INSTALLED -eq 0 && $PATCHED_THIS_RUN -eq 1 && -f "$BINARY.orig" ]]; then
        log "Rolling back patched binary from $BINARY.orig"
        tmp="$BINARY.rollback.$$"
        if cp -a "$BINARY.orig" "$tmp" && mv -f "$tmp" "$BINARY"; then
            if [[ $RESTARTED_WITH_PATCH -eq 1 ]]; then
                SERVICE_TEMP_ENV=1
            fi
        else
            rm -f "$tmp"
            warn "failed to roll back $BINARY from $BINARY.orig"
        fi
    fi

    if [[ $SERVICE_TEMP_ENV -eq 1 ]]; then
        log "Restarting $SERVICE without temporary recovery admin"
        systemctl restart "$SERVICE" >/dev/null 2>&1
        wait_active 60 || warn "$SERVICE did not become active after cleanup"
    fi

    rm -rf "$WORKDIR"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------
# 1. Local signing key pair
# ---------------------------------------------------------------------------
PRIV="$STATE_DIR/private.pem"
PUB="$STATE_DIR/public.raw"
NEED_KEYGEN=0
if [[ ! -s $PRIV || ! -s $PUB ]]; then
    NEED_KEYGEN=1
else
    DERIVED=$(openssl pkey -in "$PRIV" -pubout -outform DER 2>/dev/null | tail -c 32 | od -An -tx1 | tr -d ' \n' || true)
    STORED=$(od -An -tx1 "$PUB" | tr -d ' \n')
    if [[ -z $DERIVED || $DERIVED != "$STORED" ]]; then
        warn "existing key pair in $STATE_DIR is inconsistent; regenerating"
        NEED_KEYGEN=1
    fi
fi
if [[ $NEED_KEYGEN -eq 1 ]]; then
    log "Generating local Ed25519 license signing key in $STATE_DIR"
    (
        umask 077
        openssl genpkey -algorithm ED25519 -out "$PRIV.new" >/dev/null 2>&1
        openssl pkey -in "$PRIV.new" -pubout -outform DER 2>/dev/null | tail -c 32 > "$PUB.new"
    )
    [[ -s $PRIV.new && $(stat -c '%s' "$PUB.new") -eq 32 ]] || die "failed to generate Ed25519 key pair"
    chmod 600 "$PRIV.new" "$PUB.new"
    mv -f "$PRIV.new" "$PRIV"
    mv -f "$PUB.new" "$PUB"
fi
[[ $(stat -c '%s' "$PUB") -eq 32 ]] || die "invalid public key file: $PUB"

# ---------------------------------------------------------------------------
# 2. Patch the binary's embedded license public key
# ---------------------------------------------------------------------------
log "Checking license public key in $BINARY"
python3 - "$BINARY" "$PUB" "$WORKDIR/binary-state" <<'PY'
import os
import shutil
import struct
import sys

binary_path, pub_path, state_path = sys.argv[1], sys.argv[2], sys.argv[3]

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

if data[:4] != b"\x7fELF" or data[4] != 2:
    sys.exit("Stalwart binary is not an ELF64 executable")

# Only accept key fragments located inside allocated, read-only, non-executable
# sections (the constant pool / .rodata), which avoids false positives in code.
e_shoff = struct.unpack_from("<Q", data, 0x28)[0]
e_shentsize = struct.unpack_from("<H", data, 0x3a)[0]
e_shnum = struct.unpack_from("<H", data, 0x3c)[0]
rodata = []
for i in range(e_shnum):
    off = e_shoff + i * e_shentsize
    if off + 64 > len(data):
        break
    _name, sh_type, flags, _addr, sh_offset, sh_size = struct.unpack_from("<IIQQQQ", data, off)
    if (flags & 0x2) and not (flags & 0x1) and not (flags & 0x4) and sh_type != 8 and sh_size:
        rodata.append((sh_offset, sh_offset + sh_size))
if not rodata:
    sys.exit("could not locate read-only data sections in Stalwart binary")

def in_rodata(pos):
    return any(start <= pos < end for start, end in rodata)

def find_layout(key):
    # LLVM may keep the 32-byte key as one constant or split it into 16- or
    # 8-byte vector/scalar constants stored at different addresses.
    for size in (32, 16, 8):
        pieces = [key[i:i + size] for i in range(0, 32, size)]
        offsets = []
        ok = True
        for piece in pieces:
            if data.count(piece) != 1:
                ok = False
                break
            pos = data.find(piece)
            if not in_rodata(pos):
                ok = False
                break
            offsets.append(pos)
        if not ok:
            continue
        spans = sorted((pos, pos + size) for pos in offsets)
        if any(spans[i][1] > spans[i + 1][0] for i in range(len(spans) - 1)):
            continue
        return size, offsets
    return None

old_layout = find_layout(OLD_KEY)
if old_layout is not None:
    size, offsets = old_layout
    new_pieces = [NEW_KEY[i:i + size] for i in range(0, 32, size)]
    backup_path = binary_path + ".orig"
    shutil.copy2(binary_path, backup_path)
    for pos, piece in zip(offsets, new_pieces):
        data[pos:pos + len(piece)] = piece
    tmp_path = f"{binary_path}.activate-tmp.{os.getpid()}"
    with open(tmp_path, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    shutil.copymode(binary_path, tmp_path)
    os.replace(tmp_path, binary_path)
    open(state_path, "w").write("patched")
    print(f"  saved original binary as {backup_path}")
    print(f"  patched {len(offsets)} key constant(s) ({size}-byte layout)")
else:
    new_layout = find_layout(NEW_KEY)
    if new_layout is not None:
        open(state_path, "w").write("already")
        print("  binary already carries the local public key")
    else:
        sys.exit(
            "could not locate Stalwart's license public key in the binary; "
            "binary left unchanged. Restore the original 1.x binary and retry."
        )
PY
BINARY_STATE=$(cat "$WORKDIR/binary-state")
if [[ $BINARY_STATE == patched ]]; then
    PATCHED_THIS_RUN=1
fi

# ---------------------------------------------------------------------------
# 3. Temporarily enable recovery admin (restored on disk immediately after start)
# ---------------------------------------------------------------------------
if [[ -f $ENV_FILE ]]; then
    cp -a "$ENV_FILE" "$WORKDIR/stalwart.env.orig"
    ENV_EXISTED=1
fi
TEMP_PASS="SwAct$(openssl rand -hex 16)"
{
    if [[ $ENV_EXISTED -eq 1 ]]; then
        grep -v -E '^[[:space:]]*(export[[:space:]]+)?STALWART_RECOVERY_ADMIN=' "$ENV_FILE" || true
    fi
    printf 'STALWART_RECOVERY_ADMIN=%s:%s\n' "$RECOVERY_USER" "$TEMP_PASS"
} > "$WORKDIR/stalwart.env.new"
if [[ $ENV_EXISTED -eq 1 ]]; then
    cat "$WORKDIR/stalwart.env.new" > "$ENV_FILE"
else
    install -m 600 "$WORKDIR/stalwart.env.new" "$ENV_FILE"
fi
ENV_DIRTY=1

log "Restarting $SERVICE with patched binary and temporary recovery admin"
systemctl restart "$SERVICE"
RESTARTED_WITH_PATCH=1
SERVICE_TEMP_ENV=1

CANDIDATES=()
if [[ -n $API_URL ]]; then
    CANDIDATES+=("$API_URL")
fi
CANDIDATES+=(
    "https://127.0.0.1:443/jmap/"
    "http://127.0.0.1:8080/jmap/"
    "https://127.0.0.1:8443/jmap/"
    "http://127.0.0.1:80/jmap/"
)

api_call() {
    curl -sk --max-time 20 -u "$RECOVERY_USER:$TEMP_PASS" \
        -H 'Content-Type: application/json' --data-binary "$1" "$API_URL"
}

discover_api() {
    local body='{"using":["urn:ietf:params:jmap:core","urn:stalwart:jmap"],"methodCalls":[["x:SystemSettings/get",{"ids":["singleton"]},"c0"]]}'
    local url code _i
    for _i in $(seq 1 60); do
        if systemctl is-active --quiet "$SERVICE"; then
            for url in "${CANDIDATES[@]}"; do
                code=$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' \
                    -u "$RECOVERY_USER:$TEMP_PASS" -H 'Content-Type: application/json' \
                    --data-binary "$body" "$url" || true)
                if [[ $code == 200 ]]; then
                    API_URL=$url
                    return 0
                fi
            done
        fi
        sleep 1
    done
    return 1
}

if ! discover_api; then
    log "Stalwart did not become ready with the patched binary; recent logs:"
    journalctl -u "$SERVICE" -n 40 --no-pager >&2 || true
    die "Stalwart API did not become ready"
fi
log "Using management API at $API_URL"

# ---------------------------------------------------------------------------
# 4. Read hostname and generate a locally-signed license
# ---------------------------------------------------------------------------
log "Reading server hostname from Stalwart settings"
api_call '{"using":["urn:ietf:params:jmap:core","urn:stalwart:jmap"],"methodCalls":[["x:SystemSettings/get",{"ids":["singleton"]},"c0"]]}' > "$WORKDIR/settings1.json"
api_call '{"using":["urn:ietf:params:jmap:core","urn:stalwart:jmap"],"methodCalls":[["x:SystemSettings/get",{"ids":null},"c0"]]}' > "$WORKDIR/settings2.json"
HOSTNAME=$(python3 - "$WORKDIR/settings1.json" "$WORKDIR/settings2.json" <<'PY'
import json, sys
for path in sys.argv[1:]:
    try:
        d = json.load(open(path))
    except Exception:
        continue
    for name, args, _ in d.get("methodResponses", []):
        if name == "x:SystemSettings/get":
            for obj in args.get("list", []):
                h = (obj.get("defaultHostname") or "").strip()
                if h:
                    print(h)
                    sys.exit(0)
sys.exit(1)
PY
) || die "could not read defaultHostname from Stalwart settings"
log "Server hostname: $HOSTNAME"

python3 - "$HOSTNAME" <<'PY' || die "defaultHostname '$HOSTNAME' is not a valid domain name"
import ipaddress, sys
h = sys.argv[1].strip().lower().rstrip(".")
if not h or "." not in h:
    sys.exit(1)
try:
    ipaddress.ip_address(h)
    sys.exit(1)
except ValueError:
    pass
PY

NOW=$(date +%s)
VALID_FROM=$((NOW - 3600))
VALID_TO=$((NOW + LICENSE_DAYS * 86400))
ACCOUNTS=4294967295

python3 - "$HOSTNAME" "$VALID_FROM" "$VALID_TO" "$ACCOUNTS" "$WORKDIR/payload.bin" <<'PY'
import struct, sys
host = sys.argv[1].strip().encode("utf-8")
vf, vt, accounts = int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
open(sys.argv[5], "wb").write(struct.pack("<QQII", vf, vt, accounts, len(host)) + host)
PY

openssl pkeyutl -sign -inkey "$PRIV" -rawin \
    -in "$WORKDIR/payload.bin" -out "$WORKDIR/sig.bin" >/dev/null 2>&1 \
    || die "Ed25519 signing failed (OpenSSL 3.x is required)"
[[ $(stat -c '%s' "$WORKDIR/sig.bin") -eq 64 ]] || die "unexpected Ed25519 signature size"

openssl pkey -in "$PRIV" -pubout -out "$WORKDIR/pub.pem" >/dev/null 2>&1
openssl pkeyutl -verify -pubin -inkey "$WORKDIR/pub.pem" -rawin \
    -in "$WORKDIR/payload.bin" -sigfile "$WORKDIR/sig.bin" >/dev/null 2>&1 \
    || die "generated license signature failed verification"

LICENSE_KEY=$(python3 - "$WORKDIR/payload.bin" "$WORKDIR/sig.bin" <<'PY'
import base64, sys
payload = open(sys.argv[1], "rb").read()
sig = open(sys.argv[2], "rb").read()
print(base64.b64encode(payload + sig).decode())
PY
)
[[ -n $LICENSE_KEY ]] || die "failed to build license key"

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
api_call "$(cat "$WORKDIR/set.json")" > "$WORKDIR/set-response.json" \
    || die "API request failed while installing license"
python3 - "$WORKDIR/set-response.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit("invalid JSON response from Stalwart")
for name, args, call_id in d.get("methodResponses", []):
    if name == "x:Enterprise/set":
        updated = args.get("updated") or {}
        not_updated = args.get("notUpdated") or {}
        if "singleton" in updated or (updated and "singleton" not in not_updated):
            print("  license installed")
            sys.exit(0)
        sys.exit("license update failed: " + json.dumps(args))
    if name == "error":
        sys.exit("API error: " + json.dumps(args))
sys.exit("unexpected API response: " + json.dumps(d))
PY
LICENSE_INSTALLED=1

# ---------------------------------------------------------------------------
# 6. Restart to load the license and verify Enterprise is active
# ---------------------------------------------------------------------------
log "Restarting $SERVICE to load the license"
systemctl restart "$SERVICE"
if ! discover_api; then
    log "Stalwart did not become ready after installing license; recent logs:"
    journalctl -u "$SERVICE" -n 40 --no-pager >&2 || true
    die "Stalwart did not restart cleanly after installing license"
fi

VERIFY_URL="${STALWART_VERIFY_URL:-${API_URL%/jmap/}/api/token/tracing}"
code=$(curl -sk --max-time 10 -o "$WORKDIR/verify.json" -w '%{http_code}' \
    -u "$RECOVERY_USER:$TEMP_PASS" "$VERIFY_URL" || true)
if [[ $code == 200 ]]; then
    log "Enterprise features verified active"
else
    log "Enterprise verification endpoint returned HTTP $code:"
    head -c 500 "$WORKDIR/verify.json" >&2 || true
    echo >&2
    journalctl -u "$SERVICE" -n 30 --no-pager | grep -i -E 'licen|enterprise' >&2 || true
    die "Enterprise activation could not be verified"
fi

# ---------------------------------------------------------------------------
# 7. Final restart with the original environment (no recovery admin)
# ---------------------------------------------------------------------------
restore_env
log "Restarting $SERVICE normally (recovery admin removed)"
FINAL_START=$(date +%s)
systemctl restart "$SERVICE"
SERVICE_TEMP_ENV=0

wait_service_up() {
    local url code _i
    for _i in $(seq 1 60); do
        if systemctl is-active --quiet "$SERVICE"; then
            for url in "${CANDIDATES[@]}"; do
                code=$(curl -sk --max-time 3 -o /dev/null -w '%{http_code}' \
                    -H 'Content-Type: application/json' \
                    --data-binary '{"using":["urn:ietf:params:jmap:core"],"methodCalls":[]}' \
                    "$url" || true)
                if [[ -n $code && $code != 000 ]]; then
                    return 0
                fi
            done
        fi
        sleep 1
    done
    return 1
}

if ! wait_service_up; then
    log "Stalwart did not become ready after removing the recovery admin; recent logs:"
    journalctl -u "$SERVICE" -n 40 --no-pager >&2 || true
    die "Stalwart failed to restart cleanly"
fi

if command -v journalctl >/dev/null 2>&1; then
    if journalctl -u "$SERVICE" --since "@$FINAL_START" --no-pager 2>/dev/null \
        | grep -q -E 'Failed to (parse|validate|decode) license|License is expired|License issued to domain|License key is valid but only allows'; then
        log "License errors found in recent journal entries:"
        journalctl -u "$SERVICE" --since "@$FINAL_START" --no-pager 2>/dev/null \
            | grep -i -E 'licen|enterprise' >&2 || true
        die "Stalwart reported a license error after the final restart"
    fi
fi

log "Activation complete"
exit 0
