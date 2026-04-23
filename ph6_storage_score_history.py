#!/usr/bin/env python3
"""ph6_storage_score_history.py — Layer 3: drift, trend, and history."""

import json, sys, argparse
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from ph6_storage_score import score_snapshot

LOG_DIR        = Path("/var/log/ph6_storage")
HISTORY_FILE   = LOG_DIR / "ph6_score_history.jsonl"
SUMMARY_FILE   = LOG_DIR / "ph6_history_summary.txt"
BASELINES_FILE = LOG_DIR / "ph6_baselines.json"


def load_baselines():
    return json.loads(BASELINES_FILE.read_text()) if BASELINES_FILE.exists() else {}


def save_baselines(bl):
    BASELINES_FILE.write_text(json.dumps(bl, indent=2))


def load_history(n=None):
    if not HISTORY_FILE.exists():
        return []
    entries = []
    for line in HISTORY_FILE.read_text().splitlines():
        line = line.strip()
        if line:
            try:
                entries.append(json.loads(line))
            except Exception:
                pass
    return entries[-n:] if n else entries


def append_entry(snapshot, result):
    entry = {
        "timestamp": snapshot.get("timestamp", ""),
        "hostname":  snapshot.get("hostname", ""),
        "score":     result["score"],
        "state":     result["state"],
        "reasons":   result["reasons"],
    }
    with open(HISTORY_FILE, "a") as f:
        f.write(json.dumps(entry) + "\n")


def _seed_history_if_empty(snap_path, score_path):
    if HISTORY_FILE.exists() or not snap_path.exists() or not score_path.exists():
        return
    with open(snap_path) as f:
        snapshot = json.load(f)
    with open(score_path) as f:
        result = json.load(f)
    append_entry(snapshot, result)


SPARK = "▁▂▃▄▅▆▇█"

def sparkline(scores, width=32):
    recent = scores[-width:]
    hi = max(recent) if recent else 1
    return "".join(SPARK[min(int(s / max(hi, 1) * 8), 7)] for s in recent)


def write_summary(entries):
    scores = [e["score"] for e in entries]
    latest = entries[-1]
    avg    = sum(scores) / len(scores)

    lines = [
        "Ph6 Storage History",
        "=" * 40,
        f"Snapshots : {len(entries)}",
        f"First     : {entries[0].get('timestamp','')}",
        f"Last      : {latest.get('timestamp','')}",
        "",
        f"State     : {latest['state']}  score={latest['score']}",
        f"Avg score : {avg:.1f}  range={min(scores)}–{max(scores)}",
        f"Trend     : {sparkline(scores)}",
    ]
    if latest.get("reasons"):
        lines += ["", "Current issues:"] + [f"  {r}" for r in latest["reasons"]]

    text = "\n".join(lines) + "\n"
    SUMMARY_FILE.write_text(text)
    return text


def main():
    parser = argparse.ArgumentParser(description="Storage score history and drift")
    parser.add_argument("--last",          type=int,   default=48,
                        help="last N snapshots (default 48 = 24 h)")
    parser.add_argument("--dir",           type=Path,  default=None)
    parser.add_argument("--summary",       action="store_true",
                        help="print summary and exit")
    parser.add_argument("--no-report",     action="store_true",
                        help="skip writing ph6_history_summary.txt")
    parser.add_argument("--set-baseline",  nargs=2,
                        metavar=("LABEL", "WRITE_MBPS"),
                        help="store a throughput baseline")
    parser.add_argument("--record",        action="store_true",
                        help="score latest snapshot and append to history")
    parser.add_argument("--json",          action="store_true")
    args = parser.parse_args()

    global LOG_DIR, HISTORY_FILE, SUMMARY_FILE, BASELINES_FILE
    if args.dir:
        LOG_DIR        = args.dir
        HISTORY_FILE   = LOG_DIR / "ph6_score_history.jsonl"
        SUMMARY_FILE   = LOG_DIR / "ph6_history_summary.txt"
        BASELINES_FILE = LOG_DIR / "ph6_baselines.json"

    if args.set_baseline:
        label, mbps = args.set_baseline
        bl = load_baselines()
        bl[label] = float(mbps)
        save_baselines(bl)
        print(f"Baseline set: {label} = {mbps} MB/s")
        return

    snap_path  = LOG_DIR / "storage_status_latest.json"
    score_path = LOG_DIR / "storage_score_latest.json"

    if args.record:
        if not snap_path.exists():
            print("No snapshot found. Run storage_dashboard.sh first.", file=sys.stderr)
            sys.exit(1)
        with open(snap_path) as f:
            snapshot = json.load(f)
        result = score_snapshot(snapshot)
        append_entry(snapshot, result)
    else:
        _seed_history_if_empty(snap_path, score_path)

    entries = load_history(args.last)

    if not entries:
        print("No history yet. Run with --record after collecting a snapshot.")
        return

    if args.json:
        print(json.dumps(entries, indent=2))
        return

    summary = write_summary(entries) if not args.no_report else None

    if args.summary:
        print(summary or write_summary(entries))
        return

    scores = [e["score"] for e in entries]
    latest = entries[-1]
    print(f"\n{'='*60}")
    print(f"  Storage History — last {len(entries)} snapshots")
    print(f"{'='*60}")
    print(f"\n  State : {latest['state']}  score={latest['score']}")
    print(f"  Trend : {sparkline(scores)}")
    print(f"  Range : {min(scores)}–{max(scores)}  avg={sum(scores)/len(scores):.1f}")
    if latest.get("reasons"):
        print("\n  Current issues:")
        for r in latest["reasons"]:
            print(f"    {r}")
    print(f"\n{'='*60}\n")


if __name__ == "__main__":
    main()
