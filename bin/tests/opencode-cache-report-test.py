#!/usr/bin/env python3
"""opencode-cache-report tests — session selection and cache-miss categories
against a fixture SQLite database.

    python3 ~/bin/tests/opencode-cache-report-test.py
"""

from __future__ import annotations

import json
import pathlib
import sqlite3
import subprocess
import sys
import tempfile

SCRIPT = pathlib.Path(__file__).resolve().parent.parent / "opencode-cache-report"

failures: list[str] = []
cases = 0


def check(label: str, cond: bool, detail: str = "") -> None:
    global cases
    cases += 1
    if not cond:
        failures.append(f"{label}: {detail}" if detail else label)


def make_db(path: pathlib.Path) -> sqlite3.Connection:
    con = sqlite3.connect(path)
    con.executescript(
        """
        CREATE TABLE session_v2 (
            id TEXT PRIMARY KEY,
            title TEXT,
            time_updated INTEGER,
            tokens_input INTEGER,
            tokens_cache_read INTEGER,
            tokens_output INTEGER,
            cost REAL
        );
        CREATE TABLE session_message (
            session_id TEXT,
            seq INTEGER,
            type TEXT,
            data TEXT
        );
        """
    )
    return con


def assistant(seq: int, inp: int, read: int, out: int, cost: float, created: int,
              agent: str = "build", variant: str = "high") -> tuple:
    return (
        seq,
        "assistant",
        {
            "tokens": {"input": inp, "cache": {"read": read}, "output": out},
            "cost": cost,
            "agent": agent,
            "model": {"variant": variant},
            "time": {"created": created},
        },
    )


def add_session(con: sqlite3.Connection, sid: str, title: str, updated: int,
                totals: tuple, messages: list[tuple]) -> None:
    con.execute(
        "insert into session_v2 values (?, ?, ?, ?, ?, ?, ?)",
        (sid, title, updated, *totals),
    )
    for seq, typ, data in messages:
        con.execute(
            "insert into session_message values (?, ?, ?, ?)",
            (sid, seq, typ, json.dumps(data)),
        )


def run(db: pathlib.Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(SCRIPT), "--db", str(db), *args],
        capture_output=True,
        text=True,
    )


with tempfile.TemporaryDirectory(prefix="opencode-cache-report-") as tmp:
    db = pathlib.Path(tmp) / "opencode.db"
    con = make_db(db)

    alpha_messages = [
        assistant(1, 5000, 0, 50, 0.005, 1_000_000),
        assistant(2, 6000, 1000, 20, 0.006, 1_001_000),
        (3, "agent-switched", {}),
        assistant(4, 7000, 2000, 10, 0.007, 1_002_000, agent="plan"),
        (5, "model-switched", {}),
        assistant(6, 8000, 3000, 10, 0.008, 1_003_000, variant="low"),
        (7, "system", {"metadata": {"instructionDelta": {"tools": True, "prompt": True}}}),
        assistant(8, 9000, 4000, 10, 0.009, 1_004_000),
        (
            9,
            "compaction",
            {
                "tokens": {"input": 800, "cache": {"read": 100}, "output": 30},
                "cost": 0.0008,
                "model": {"variant": "high"},
            },
        ),
        assistant(10, 10000, 5000, 40, 0.010, 1_005_000),
    ]
    add_session(
        con,
        "ses_alpha",
        "Fixture session",
        100,
        (45850, 15100, 175, 0.046),
        alpha_messages,
    )
    add_session(
        con,
        "ses_beta",
        "Newer session",
        200,
        (100, 0, 5, 0.0001),
        [assistant(1, 100, 0, 5, 0.0001, 2_000_000, variant="default")],
    )
    con.commit()
    con.close()

    # Default selection is newest first and includes every session with an assistant turn.
    res = run(db)
    check("default run exits 0", res.returncode == 0, res.stderr)
    check("default run shows both sessions", "ses_alpha" in res.stdout and "ses_beta" in res.stdout,
          res.stdout)
    check("default run orders newest first",
          res.stdout.find("ses_beta") < res.stdout.find("ses_alpha"), res.stdout)

    # --last limits the sessions considered.
    res = run(db, "--last", "1")
    check("--last 1 exits 0", res.returncode == 0, res.stderr)
    check("--last 1 shows only the newest", "ses_beta" in res.stdout and "ses_alpha" not in res.stdout,
          res.stdout)

    # A unique prefix selects the session.
    res = run(db, "ses_al")
    check("prefix selection exits 0", res.returncode == 0, res.stderr)
    check("prefix selects alpha only", "ses_alpha" in res.stdout and "ses_beta" not in res.stdout,
          res.stdout)

    # Categories and totals for the full fixture session.
    res = run(db, "--misses", "20", "ses_alpha")
    out = res.stdout
    check("alpha report exits 0", res.returncode == 0, res.stderr)
    for label in (
        "Cold start",
        "Compaction request",
        "Agent switch",
        "Model switch",
        "Instruction change",
        "First request after compaction",
        "New content (main loop)",
        "Other auxiliary calls",
    ):
        check(f"category {label}", label in out, out)
    check("whole-session totals", "input=45,850  cache_read=15,100  cost=$0.04600" in out, out)
    check("main-loop totals", "input=45,000  cache_read=15,000  cost=$0.04500" in out, out)
    check("compaction totals", "input=800  cache_read=100  cost=$0.00080" in out, out)
    check("cold start row", "seq=    1 cold_start" in out, out)
    check("agent switch row", "seq=    4 agent_switch" in out, out)
    check("model switch row", "seq=    6 model_switch" in out, out)
    check("instruction change row", "seq=    8 instruction_change" in out and "[tools, prompt]" in out,
          out)
    check("compaction row", "seq=    9 compaction" in out, out)
    check("post-compaction row", "seq=   10 post_compaction" in out, out)

    # --misses caps the ranked miss rows.
    res = run(db, "--misses", "1", "ses_alpha")
    rows = [line for line in res.stdout.splitlines() if "seq=" in line]
    check("--misses 1 shows one miss row", len(rows) == 1, "\n".join(rows))

    # Unknown session and empty database errors.
    res = run(db, "no-such-session")
    check("unknown session exits nonzero", res.returncode != 0, res.stdout)
    check("unknown session is named", "no session matching no-such-session" in res.stderr,
          res.stderr)

    missing = pathlib.Path(tmp) / "missing.db"
    res = run(missing)
    check("missing database exits nonzero", res.returncode != 0, res.stdout)
    check("missing database is named", "no database at" in res.stderr, res.stderr)

    empty = pathlib.Path(tmp) / "empty.db"
    con = make_db(empty)
    con.close()
    res = run(empty)
    check("empty database exits nonzero", res.returncode != 0, res.stdout)
    check("empty database is named", "no sessions found" in res.stderr, res.stderr)

if failures:
    for failure in failures:
        print(f"  FAIL  {failure}")
    print(f"\n{cases - len(failures)} passed, {len(failures)} failed")
    sys.exit(1)
print(f"\n{cases} passed, 0 failed")
