#!/usr/bin/env bash
# storage_dashboard.sh — Layer 1: raw storage collection → JSON snapshot
# Usage: [TEST_MB=256] [RUN_WRITE_TEST=1] storage_dashboard.sh

set -euo pipefail

LOG_DIR="/var/log/ph6_storage"
LATEST="${LOG_DIR}/storage_status_latest.json"
TIMESTAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)
HOSTNAME=$(hostname -s)
REPORT="${LOG_DIR}/storage_report_latest.txt"
TEST_MB="${TEST_MB:-256}"
RUN_WRITE_TEST="${RUN_WRITE_TEST:-0}"

mkdir -p "$LOG_DIR"
chmod 700 "$LOG_DIR"

# ── helpers ──────────────────────────────────────────────────────────────────

get_transport() {
    local sysdev
    sysdev=$(readlink -f "/sys/block/$1" 2>/dev/null || true)
    echo "$sysdev" | grep -q "/usb" && echo "usb" || echo "nvme"
}

get_usb_attr() {
    local dev=$1 attr=$2
    local sysdev
    sysdev=$(readlink -f "/sys/block/$dev" 2>/dev/null || true)
    local path="$sysdev"
    while [[ -n "$path" && "$path" != "/" ]]; do
        [[ -f "$path/$attr" ]] && { cat "$path/$attr"; return; }
        path=$(dirname "$path")
    done
    echo ""
}

get_usb_driver() {
    local sysdev
    sysdev=$(readlink -f "/sys/block/$1" 2>/dev/null || true)
    local path="$sysdev"
    while [[ -n "$path" && "$path" != "/" ]]; do
        local name; name=$(basename "$path")
        # USB interface nodes look like "1-1:1.0" — driver here is uas or usb-storage
        if [[ "$name" =~ ^[0-9]+-[0-9.]+:[0-9]+\.[0-9]+$ ]] && [[ -d "$path/driver" ]]; then
            basename "$(readlink -f "$path/driver")" 2>/dev/null || true
            return
        fi
        path=$(dirname "$path")
    done
    echo ""
}

clean_smart() {
    smartctl -a -j "/dev/$1" 2>/dev/null | python3 -c "
import json, sys
text = sys.stdin.read().strip()
try:
    d, _ = json.JSONDecoder().raw_decode(text)
    print(json.dumps(d))
except Exception:
    print('{}')
" 2>/dev/null || echo '{}'
}

root_opts() { findmnt -n -o OPTIONS / 2>/dev/null || echo ""; }

# ── discover devices ──────────────────────────────────────────────────────────

DEVICES=()
for dev in /sys/block/*; do
    name=$(basename "$dev")
    [[ "$name" =~ ^(loop|zram|ram|dm) ]] && continue
    DEVICES+=("$name")
done

# ── build JSON ────────────────────────────────────────────────────────────────

ROOT_OPTS=$(root_opts)

# Python generates the JSON (avoids bash-printf formatting issues) and writes
# atomically via a temp file so the snapshot is never partially-written.
python3 - "$LATEST" "$TIMESTAMP" "$HOSTNAME" "$ROOT_OPTS" \
          "$TEST_MB" "$RUN_WRITE_TEST" "${DEVICES[@]}" <<'PYEOF'
import json, os, re, subprocess, sys
from pathlib import Path

def sh(cmd, default=""):
    try:
        return subprocess.check_output(
            cmd, shell=True, stderr=subprocess.DEVNULL, text=True
        ).strip()
    except subprocess.SubprocessError:
        return default

def walk_sysfs(sysdev, attr):
    path = sysdev
    while path and path != "/":
        f = path + "/" + attr
        if os.path.isfile(f):
            return Path(f).read_text().strip()
        path = os.path.dirname(path)
    return ""

def get_usb_driver(sysdev):
    path = sysdev
    while path and path != "/":
        name = os.path.basename(path)
        if re.match(r'^[0-9]+-[0-9.]+:[0-9]+\.[0-9]+$', name):
            d = path + "/driver"
            if os.path.isdir(d):
                return os.path.basename(os.path.realpath(d))
        path = os.path.dirname(path)
    return ""

def clean_smart(dev):
    try:
        raw = sh(f"smartctl -a -j /dev/{dev}")
        if not raw:
            return {}
        d, _ = json.JSONDecoder().raw_decode(raw)
        return d
    except Exception:
        return {}

def writable_mount(dev):
    try:
        out = sh(f"lsblk -J -o NAME,MOUNTPOINTS /dev/{dev}")
        data = json.loads(out) if out else {}
    except Exception:
        return ""
    skip = {"", "[SWAP]", "/boot/firmware", "/boot"}
    def walk(nodes):
        for n in nodes:
            for mp in (n.get("mountpoints") or []):
                mp = (mp or "").strip()
                if mp not in skip:
                    return mp
            r = walk(n.get("children") or [])
            if r:
                return r
        return ""
    return walk(data.get("blockdevices") or [])

def run_write_test(mp, test_mb):
    tmpfile = f"{mp}/.ph6_write_{os.getpid()}"
    try:
        raw = sh(f"dd if=/dev/zero of={tmpfile} bs=1M count={test_mb} oflag=direct 2>&1")
        if not raw:
            raw = sh(f"dd if=/dev/zero of={tmpfile} bs=1M count={test_mb} 2>&1")
    finally:
        try:
            os.unlink(tmpfile)
        except OSError:
            pass
    m = re.search(r'([\d.]+)\s+([MG]B/s)', raw or "")
    if m:
        v = float(m.group(1))
        if m.group(2) == "GB/s":
            v *= 1024
        return round(v, 1)
    return None

args       = sys.argv[1:]
latest     = args[0]
timestamp  = args[1]
hostname   = args[2]
root_opts  = args[3]
test_mb    = int(args[4])
run_write  = args[5] == "1"
devices    = args[6:]

snap = {
    "timestamp":          timestamp,
    "hostname":           hostname,
    "root_mount_options": root_opts,
    "devices":            {},
}

for dev in devices:
    sysdev    = sh(f"readlink -f /sys/block/{dev}")
    transport = "usb" if "/usb" in sysdev else "nvme"
    size      = int(sh(f"cat /sys/block/{dev}/size", "0") or "0") * 512
    model     = sh(f"lsblk -ndo MODEL  /dev/{dev}")
    serial    = sh(f"lsblk -ndo SERIAL /dev/{dev}")

    entry = {
        "transport":  transport,
        "model":      model,
        "serial":     serial,
        "size_bytes": size,
    }

    if transport == "usb":
        usb_speed  = walk_sysfs(sysdev, "speed")
        usb_driver = get_usb_driver(sysdev)
        entry["usb_speed"]  = usb_speed
        entry["usb_driver"] = usb_driver
        entry["uasp"]       = usb_driver == "uas"

    write_mbps = None
    if run_write:
        mp = writable_mount(dev)
        if mp:
            print(f"  write test: {dev} → {mp} ({test_mb}MiB)...", file=sys.stderr)
            write_mbps = run_write_test(mp, test_mb)

    entry["tests"] = {"write_mbps": write_mbps}
    entry["smart"] = clean_smart(dev)
    snap["devices"][dev] = entry

# Atomic write: temp file → rename so the snapshot is never half-written
tmp = latest + ".tmp"
Path(tmp).write_text(json.dumps(snap, indent=2) + "\n")
os.replace(tmp, latest)
PYEOF

# ── human-readable report ────────────────────────────────────────────────────

python3 - "$LATEST" "$REPORT" <<'PYEOF'
import json, sys
from pathlib import Path

snap_path, report_path = sys.argv[1], sys.argv[2]
with open(snap_path) as f:
    d = json.load(f)

lines = [f"=== Ph6 Storage — {d['hostname']} @ {d['timestamp']} ===", ""]
for name, dev in d['devices'].items():
    t      = dev['transport']
    size   = dev['size_bytes'] / 1e9
    model  = dev.get('model', 'unknown')
    smart  = dev.get('smart', {})
    passed = smart.get('smart_status', {}).get('passed', '?')
    nvme_l = smart.get('nvme_smart_health_information_log', {})
    temp   = nvme_l.get('temperature') or smart.get('temperature', {}).get('current', '?')
    write  = dev.get('tests', {}).get('write_mbps', 'n/a')
    usb    = f"  USB {dev.get('usb_speed')}M  uasp={dev.get('uasp')}" if t == 'usb' else ''
    lines.append(f"  {name:<12} {model}  {size:.0f}G  {t}{usb}")
    lines.append(f"    SMART={passed}  temp={temp}°C  write={write} MB/s")
    lines.append("")

text = "\n".join(lines)
print(text)
Path(report_path).write_text(text)
PYEOF

echo "Snapshot: $LATEST" >&2
echo "Report:   $REPORT" >&2
