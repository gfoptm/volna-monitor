"""Append only aggregate channel statistics, never viewing activity."""
import json
import sys
import time
from pathlib import Path


def summary(current, previous=None):
    def feeds(report):
        records = report["health"]["records"]
        return {c["id"]: records.get(c["id"], {}).get("failures", 2) < 2
                for c in report["channels"]}

    active = feeds(current)
    old = feeds(previous) if previous else {}
    common = active.keys() & old.keys()
    return [int(current["saved"]), len(active), sum(active.values()),
            current["checks"] - (previous or {}).get("checks", 0),
            sum(len(c["urls"]) for c in current["channels"]),
            sum(active[k] and not old[k] for k in common),
            sum(old[k] and not active[k] for k in common),
            len(active.keys() - old.keys()) if old else 0]


if __name__ == "__main__":
    history = Path("history.json")
    prior = Path("previous.json")
    rows = json.loads(history.read_text()) if history.exists() else []
    previous = json.loads(prior.read_text()) if prior.exists() else None
    if previous and not rows:
        rows.append(summary(previous))
    if sys.argv[1] == "success":
        rows.append(summary(json.loads(Path("monitor-v1.json").read_text()), previous))
    else:
        rows.append([int(time.time()), -1, 0, 0, 0, 0, 0, 0])
    history.write_text(json.dumps(rows, separators=(",", ":")))
