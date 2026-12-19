"""Cloud availability only. No viewing activity or stream URLs."""
import json
import sys
import time
from pathlib import Path


def feeds(report):
    records = report["health"]["records"]
    return {c["id"]: records.get(c["id"], {}).get("failures", 2) < 2
            for c in report["channels"]}


def changes(current, previous):
    if not previous:
        return [[], [], []]
    active, old = feeds(current), feeds(previous)
    names = {c["id"]: c.get("name") or c["id"] for c in current["channels"]}
    groups = [[], [], []]  # recovered, stopped, new (same order as columns 5–7)
    for key in sorted(active, key=lambda k: (names[k].casefold(), k)):
        if key not in old:
            group = 2
        elif active[key] != old[key]:
            group = 0 if active[key] else 1
        else:
            continue
        groups[group].append([names[key], key])
    return groups


def summary(current, previous=None):
    active = feeds(current)
    return [int(current["saved"]), len(active), sum(active.values()),
            current["checks"] - (previous or {}).get("checks", 0),
            sum(len(c["urls"]) for c in current["channels"]),
            *map(len, changes(current, previous))]


if __name__ == "__main__":
    history = Path("history.json")
    archive = Path("statistics.json")
    prior = Path("previous.json")
    rows = json.loads(history.read_text()) if history.exists() else []
    details = json.loads(archive.read_text())["changes"] if archive.exists() else {}
    previous = json.loads(prior.read_text()) if prior.exists() else None
    if previous and not rows:
        rows.append(summary(previous))
    if sys.argv[1] == "success":
        current = json.loads(Path("monitor-v1.json").read_text())
        rows.append(summary(current, previous))
        if any(rows[-1][5:]):
            details[str(rows[-1][0])] = changes(current, previous)
    else:
        rows.append([int(time.time()), -1, 0, 0, 0, 0, 0, 0])
    history.write_text(json.dumps(rows, separators=(",", ":")))
    archive.write_text(json.dumps(dict(rows=rows, changes=details),
                                  ensure_ascii=False, separators=(",", ":")))
