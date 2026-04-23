#!/usr/bin/env python3
"""ph6_storage_score.py — Layer 2: point-in-time storage health scorer.

Score starts at 0 (perfect). Each rule adds penalty points.
State: GREEN (score ≤ 1), YELLOW (≤ 5), RED (> 5).
"""

import json, sys, argparse
from pathlib import Path

LOG_DIR     = Path("/var/log/ph6_storage")
SCORE_FILE  = LOG_DIR / "storage_score_latest.json"


def score_snapshot(snapshot):
    score   = 0
    reasons = []

    def penalise(pts, tag):
        nonlocal score
        score += pts
        reasons.append(f"{tag}:+{pts}")

    # root mount noatime
    root_opts = snapshot.get("root_mount_options", "")
    if "noatime" not in root_opts and "relatime" not in root_opts:
        penalise(1, "root_mount_missing_noatime")

    for name, dev in snapshot.get("devices", {}).items():
        transport = dev.get("transport", "")
        smart     = dev.get("smart", {})
        prefix    = name

        # USB link quality
        if transport == "usb":
            if not dev.get("uasp", False):
                penalise(1, f"{prefix}:usb_without_uasp")
            if str(dev.get("usb_speed", "")) == "480":
                penalise(1, f"{prefix}:usb_not_superspeed")

        # SMART overall health
        passed = smart.get("smart_status", {}).get("passed")
        if passed is False:
            penalise(10, f"{prefix}:smart_failed")

        nvme = smart.get("nvme_smart_health_information_log", {})
        if nvme:
            crit = nvme.get("critical_warning", 0)
            if crit:
                penalise(10, f"{prefix}:nvme_critical_warning={crit}")

            merr = nvme.get("media_errors", 0)
            if merr:
                penalise(min(merr * 5, 20), f"{prefix}:media_errors={merr}")

            spare       = nvme.get("available_spare", 100)
            spare_thresh = nvme.get("available_spare_threshold", 5)
            if spare <= spare_thresh:
                penalise(5, f"{prefix}:spare_at_threshold({spare}%)")

            temp = nvme.get("temperature")
        else:
            attrs = {a["name"]: a.get("raw", {}).get("value", 0)
                     for a in smart.get("ata_smart_attributes", {}).get("table", [])
                     if "name" in a}
            for key, label, pts in [
                ("Reallocated_Sector_Ct",  "reallocated_sectors",   5),
                ("Current_Pending_Sector", "pending_sectors",        5),
                ("Offline_Uncorrectable",  "offline_uncorrectable",  5),
            ]:
                val = attrs.get(key, 0)
                if val:
                    penalise(pts, f"{prefix}:{label}={val}")

            temp = smart.get("temperature", {}).get("current") or \
                   attrs.get("Temperature_Celsius")

        if temp is not None:
            if temp > 75:
                penalise(5, f"{prefix}:temp_critical={temp}C")
            elif temp > 60:
                penalise(2, f"{prefix}:temp_warning={temp}C")

    state = "GREEN" if score <= 1 else ("YELLOW" if score <= 5 else "RED")
    return {"state": state, "score": score, "reasons": reasons}


def main():
    parser = argparse.ArgumentParser(description="Score Pi storage health")
    parser.add_argument("snapshot", nargs="?",
                        help="snapshot JSON path (default: latest)")
    parser.add_argument("--no-save", action="store_true",
                        help="skip writing storage_score_latest.json")
    args = parser.parse_args()

    snap_path = Path(args.snapshot) if args.snapshot \
                else LOG_DIR / "storage_status_latest.json"

    if not snap_path.exists():
        print(f"Snapshot not found: {snap_path}", file=sys.stderr)
        sys.exit(1)

    with open(snap_path) as f:
        snapshot = json.load(f)

    result = score_snapshot(snapshot)
    output = json.dumps(result, indent=2)
    print(output)

    if not args.no_save:
        LOG_DIR.mkdir(parents=True, exist_ok=True)
        SCORE_FILE.write_text(output + "\n")


if __name__ == "__main__":
    main()
