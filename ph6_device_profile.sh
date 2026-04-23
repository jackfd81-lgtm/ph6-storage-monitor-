#!/usr/bin/env bash
# ph6_device_profile.sh — commission-time golden baseline recorder
# Usage: sudo ph6_device_profile.sh /dev/nvme0n1 [--label LABEL]

set -euo pipefail

DEVICE=""; LABEL=""
LOG_DIR="/var/log/ph6_storage"
PROFILE_DIR="${LOG_DIR}/profiles"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --label) LABEL="$2"; shift 2 ;;
        /dev/*)  DEVICE="$1"; shift ;;
        *) echo "Usage: $0 /dev/DEVICE [--label LABEL]" >&2; exit 1 ;;
    esac
done

if [[ -z "$DEVICE" ]]; then
    echo "Error: device path required (e.g. /dev/nvme0n1 or /dev/sda)" >&2; exit 1
fi

# normalise controller path to namespace (nvme0 → nvme0n1)
[[ "$DEVICE" =~ ^/dev/nvme[0-9]+$ ]] && DEVICE="${DEVICE}n1"

if [[ ! -b "$DEVICE" ]]; then
    echo "Error: $DEVICE is not a block device" >&2; exit 1
fi

DEV=$(basename "$DEVICE")
TIMESTAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)
DATESTAMP=$(date -u +%Y-%m-%dT%H-%M-%SZ)
LABEL="${LABEL:-$DEV}"

json_str() { printf '%s' "$1" | python3 -c "import json,sys; print(json.dumps(sys.stdin.read()))"; }

mkdir -p "$PROFILE_DIR"
OUTFILE="${PROFILE_DIR}/${DATESTAMP}_${LABEL//[^a-zA-Z0-9_-]/-}.json"

echo "=== ph6 Device Profile: $LABEL ($DEVICE) @ $TIMESTAMP ==="
echo ""

# transport
sysdev=$(readlink -f "/sys/block/$DEV" 2>/dev/null || true)
transport="nvme"
echo "$sysdev" | grep -q "/usb" && transport="usb"

usb_speed=""; usb_driver=""; uasp="null"
if [[ "$transport" == "usb" ]]; then
    path="$sysdev"
    while [[ -n "$path" && "$path" != "/" ]]; do
        [[ -f "$path/speed" ]] && { usb_speed=$(cat "$path/speed"); break; }
        path=$(dirname "$path")
    done
    path="$sysdev"
    while [[ -n "$path" && "$path" != "/" ]]; do
        name=$(basename "$path")
        if [[ "$name" =~ ^[0-9]+-[0-9.]+:[0-9]+\.[0-9]+$ ]] && [[ -d "$path/driver" ]]; then
            usb_driver=$(basename "$(readlink -f "$path/driver")" 2>/dev/null || true)
            break
        fi
        path=$(dirname "$path")
    done
    [[ "$usb_driver" == "uas" ]] && uasp="true" || uasp="false"
    echo "  USB speed=${usb_speed}M  driver=${usb_driver}  uasp=${uasp}"
else
    echo "  Transport: PCIe NVMe"
fi

echo ""
echo "Collecting SMART data..."
smart=$(smartctl -a -j "$DEVICE" 2>/dev/null | python3 -c "
import json,sys
text=sys.stdin.read().strip()
try:
    d,_=json.JSONDecoder().raw_decode(text)
    print(json.dumps(d))
except Exception:
    print('{}')
" 2>/dev/null || echo '{}')
echo "$smart" | python3 -c "
import json,sys
d,_=json.JSONDecoder().raw_decode(sys.stdin.read().strip())
passed  = d.get('smart_status',{}).get('passed','?')
nvme    = d.get('nvme_smart_health_information_log',{})
temp    = nvme.get('temperature') or d.get('temperature',{}).get('current','?')
spare   = nvme.get('available_spare','?')
used    = nvme.get('percentage_used','?')
merr    = nvme.get('media_errors','?')
print(f'  SMART passed={passed}  temp={temp}°C  spare={spare}%  used={used}%  media_errors={merr}')
"

# writable mount
mp=$(lsblk -J -o NAME,MOUNTPOINT "$DEVICE" 2>/dev/null | python3 -c "
import json,sys
data=json.load(sys.stdin)
def walk(nodes):
    for n in nodes:
        mp=(n.get('mountpoint') or '').strip()
        if mp and mp not in ('[SWAP]', '/boot/firmware', '/boot'):
            print(mp)
        walk(n.get('children',[]))
walk(data.get('blockdevices',[]))
" 2>/dev/null | head -1 || true)

write_mbps="null"
echo ""
if [[ -n "$mp" ]]; then
    echo "Running 512 MiB write benchmark on $mp..."
    tmpfile="${mp}/.ph6_profile_$$"
    raw=$(dd if=/dev/zero of="$tmpfile" bs=1M count=512 oflag=direct 2>&1) \
        || raw=$(dd if=/dev/zero of="$tmpfile" bs=1M count=512 2>&1 || true)
    rm -f "$tmpfile"
    write_mbps=$(echo "$raw" | tail -1 | python3 -c "
import sys, re
m = re.search(r'([\d.]+)\s+([MG]B/s)', sys.stdin.read())
if m:
    v = float(m.group(1))
    if m.group(2) == 'GB/s': v *= 1024
    print(round(v, 1))
else:
    print('null')
" 2>/dev/null || echo "null")
    echo "  Baseline write speed: $write_mbps MB/s"
else
    echo "  No writable mount found — skipping write benchmark."
    echo "  Mount the device first, then re-run the profile."
fi

{
    printf '{\n'
    printf '  "timestamp": %s,\n' "$(json_str "$TIMESTAMP")"
    printf '  "label": %s,\n' "$(json_str "$LABEL")"
    printf '  "device": %s,\n' "$(json_str "$DEVICE")"
    printf '  "transport": %s,\n' "$(json_str "$transport")"
    [[ "$transport" == "usb" ]] && {
        printf '  "usb_speed": %s,\n' "$(json_str "$usb_speed")"
        printf '  "usb_driver": %s,\n' "$(json_str "$usb_driver")"
        printf '  "uasp": %s,\n' "$uasp"
    }
    printf '  "write_mbps_baseline": %s,\n' "$write_mbps"
    printf '  "smart": %s\n' "$smart"
    printf '}\n'
} > "$OUTFILE"

echo ""
echo "Profile saved: $OUTFILE"
if [[ "$write_mbps" != "null" ]]; then
    echo ""
    echo "Set the baseline for drift detection:"
    echo "  ph6_storage_score_history.py --set-baseline \"$LABEL\" $write_mbps"
fi
