#!/usr/bin/env bash
# install.sh — full deployment of ph6 storage monitor

set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"

if [[ $EUID -ne 0 ]]; then
    echo "Run as root: sudo $0" >&2; exit 1
fi

echo "=== ph6 Storage Monitor — Install ==="
echo ""

mkdir -p /var/log/ph6_storage/profiles
chmod 700 /var/log/ph6_storage
chmod 700 /var/log/ph6_storage/profiles

install -m 0755 "$DIR/storage_dashboard.sh"             /usr/local/bin/storage_dashboard.sh
install -m 0755 "$DIR/ph6_storage_score.py"             /usr/local/bin/ph6_storage_score.py
install -m 0755 "$DIR/ph6_storage_score_history.py"     /usr/local/bin/ph6_storage_score_history.py
install -m 0755 "$DIR/ph6_device_profile.sh"            /usr/local/bin/ph6_device_profile.sh
install -m 0644 "$DIR/ph6-storage-dashboard.service"    /etc/systemd/system/ph6-storage-dashboard.service
install -m 0644 "$DIR/ph6-storage-dashboard.timer"      /etc/systemd/system/ph6-storage-dashboard.timer

systemctl daemon-reload
systemctl enable --now ph6-storage-dashboard.timer

echo "✓ Scripts → /usr/local/bin/"
echo "✓ Logs    → /var/log/ph6_storage/"
echo "✓ Timer   → enabled (30-min cadence)"
echo ""
echo "Next steps:"
echo "  sudo storage_dashboard.sh                               # first snapshot"
echo "  ph6_storage_score.py                                    # score it"
echo "  sudo ph6_device_profile.sh /dev/nvme0n1 --label cram   # baseline (once)"
echo "  sudo ph6_device_profile.sh /dev/sda     --label boot   # baseline (once)"
echo ""
systemctl status ph6-storage-dashboard.timer --no-pager | grep -E "Active:|Trigger:" || true
