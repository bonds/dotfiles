"""Measuring whether sessions use the archive."""

from __future__ import annotations

import datetime as dt
import json
import subprocess
import sys

from .core import ARCHIVE_DB, QUERY_LOG, RECHECK_LOG, die
from .hot import archive_sql


RECHECK_SQL = """
select s.harness, count(distinct s.session) sessions, count(distinct e.session) used
from sessions s left join edges e
  on e.session = s.session and e.kind = 'command'
 and (e.dst like '%mem query%' or e.dst like '%mem recall%'
   or e.dst like '%mem prior%' or e.dst like '%mem show%')
group by 1 order by 2 desc
"""


def query_stats(days: int = 7) -> dict:
    """The searches in QUERY_LOG — the hooks' lookups the archive cannot show."""
    cutoff = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=days)).isoformat()
    by: dict[str, dict] = {}
    total = hits = 0
    if QUERY_LOG.exists():
        for line in QUERY_LOG.read_text(encoding="utf-8").splitlines():
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            if str(record.get("ts") or "") < cutoff:
                continue
            cmd = str(record.get("cmd") or "?")
            row = by.setdefault(cmd, {"cmd": cmd, "total": 0, "hits": 0})
            row["total"] += 1
            total += 1
            if record.get("hit"):
                row["hits"] += 1
                hits += 1
    return {"days": days, "total": total, "hits": hits,
            "by_cmd": sorted(by.values(), key=lambda row: row["total"], reverse=True)}


def recheck_snapshot() -> dict:
    """Totals per harness, plus the one ratio the check exists for."""
    rows = archive_sql(RECHECK_SQL, 100)
    by = [{"harness": str(row["harness"]), "sessions": int(row["sessions"] or 0),
           "used": int(row["used"] or 0)} for row in rows]
    sessions = sum(row["sessions"] for row in by)
    used = sum(row["used"] for row in by)
    return {
        "ts": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
        "sessions": sessions,
        "used": used,
        "pct": round(100.0 * used / sessions, 1) if sessions else 0.0,
        "by_harness": by,
        "queries": query_stats(),
    }


def recheck_last() -> dict | None:
    """The previous snapshot, or None. A corrupt line is skipped, not fatal."""
    if not RECHECK_LOG.exists():
        return None
    last = None
    for line in RECHECK_LOG.read_text(encoding="utf-8").splitlines():
        try:
            last = json.loads(line)
        except json.JSONDecodeError:
            continue
    return last


def notify_recheck(snap: dict) -> None:
    """A notification, because the monthly run happens when nobody is looking."""
    if sys.platform != "darwin":
        return
    body = (f"{snap['used']:,} of {snap['sessions']:,} sessions used the archive "
            f"({snap['pct']}%)")
    script = (f"display notification {json.dumps(body)} "
              f"with title {json.dumps('memory recheck')}")
    try:
        subprocess.run(["osascript", "-e", script], check=False,
                       capture_output=True, timeout=10)
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"mem: notification failed: {exc}", file=sys.stderr)


def cmd_recheck(args) -> int:
    if not ARCHIVE_DB.exists():
        die("no archive index yet - run `mem index` (or `mem catchup`)", 2)
    snap = recheck_snapshot()
    prev = recheck_last()
    if not args.no_save:
        RECHECK_LOG.parent.mkdir(parents=True, exist_ok=True)
        with open(RECHECK_LOG, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(snap, sort_keys=True) + "\n")
    if args.json:
        print(json.dumps({"now": snap, "previous": prev}, indent=2))
        return 0
    width = max([len(row["harness"]) for row in snap["by_harness"]] + [7])
    print(f"{'harness':{width}} {'sessions':>8} {'used':>6}")
    for row in snap["by_harness"]:
        print(f"{row['harness']:{width}} {row['sessions']:>8,} {row['used']:>6,}")
    print(f"{'total':{width}} {snap['sessions']:>8,} {snap['used']:>6,}  {snap['pct']}%")
    queries = snap["queries"]
    detail = ", ".join(f"{row['cmd']} {row['total']}" for row in queries["by_cmd"])
    print(f"searches (last {queries['days']}d): {queries['total']:,} — "
          f"{queries['hits']:,} hit" + (f" ({detail})" if detail else ""))
    if prev is None:
        print(f"baseline recorded {snap['ts'][:10]}: {snap['sessions']:,} sessions, "
              f"{snap['used']:,} used")
    else:
        print(f"since {str(prev.get('ts'))[:10]}: "
              f"{snap['sessions'] - int(prev.get('sessions') or 0):+,} sessions, "
              f"{snap['used'] - int(prev.get('used') or 0):+,} used")
    if args.notify:
        notify_recheck(snap)
    return 0
