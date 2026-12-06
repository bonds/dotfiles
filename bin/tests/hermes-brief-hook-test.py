#!/usr/bin/env python3
"""hermes-brief-hook test suite — what `bin/hermes-brief-hook` injects, and when.

The hook puts `mem brief` in front of a hermes session once. The cases here are
the ways that goes wrong: injecting on every turn (a prompt that grows by the
brief each time), injecting into the wrong session (a marker keyed by nothing),
injecting after `mem` failed (a session that never gets the brief because the
first attempt timed out), and briefing the gateway's cwd instead of the
session's.

    python3 ~/bin/tests/hermes-brief-hook-test.py

`MEM_BIN` points at a recorder, `MEM_STATE_DIR` at a throwaway marker directory
and `HERMES_HOME` at a fixture `state.db`, so no case touches the real brief,
the real markers or the real session store.
"""

from __future__ import annotations

import json
import os
import pathlib
import shlex
import sqlite3
import stat
import subprocess
import sys
import tempfile

HOOK = pathlib.Path(__file__).resolve().parent.parent / "hermes-brief-hook"
BRIEF = "repo: fixture\narchive: 2 sessions / 9 turns — `mem query \"select 1\"`"

failures: list[str] = []
cases = 0


def check(name: str, got, want) -> None:
    global cases
    cases += 1
    if got != want:
        failures.append(f"{name}\n    got:  {got!r}\n    want: {want!r}")


def write_executable(path: pathlib.Path, body: str) -> None:
    path.write_text(body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class Env:
    """A throwaway home: recorder `mem`, marker dir, fixture session store."""

    def __init__(self) -> None:
        self.dir = pathlib.Path(tempfile.mkdtemp(prefix="hermes-brief-"))
        self.calls = self.dir / "calls"
        self.state = self.dir / "state"
        self.hermes = self.dir / "hermes"
        self.hermes.mkdir()
        self.mem = self.dir / "mem"
        con = sqlite3.connect(self.hermes / "state.db")
        con.execute("create table sessions (id text primary key, cwd text)")
        con.execute("insert into sessions values ('sess-in-repo', '/work/repo')")
        con.commit()
        con.close()

    def recorder(self, exit_code: int = 0) -> None:
        """`mem` that records its argv and prints the fixture brief."""
        write_executable(self.mem, (
            "#!/bin/sh\n"
            f"printf '%s\\n' \"$*\" >> {shlex.quote(str(self.calls))}\n"
            f"printf '%s\\n' {shlex.quote(BRIEF)}\n"
            f"exit {exit_code}\n"
        ))

    def run(self, payload, *, mem_exit: int = 0) -> tuple[str, list[str]]:
        self.recorder(mem_exit)
        env = dict(os.environ, MEM_BIN=str(self.mem), MEM_STATE_DIR=str(self.state),
                   HERMES_HOME=str(self.hermes))
        proc = subprocess.run(
            [sys.executable, str(HOOK)],
            input=payload if isinstance(payload, str) else json.dumps(payload),
            capture_output=True, text=True, env=env, timeout=30,
        )
        calls = self.calls.read_text().splitlines() if self.calls.exists() else []
        if self.calls.exists():
            self.calls.unlink()
        return proc.stdout.strip(), calls

    def markers(self) -> list[str]:
        return sorted(p.name for p in (self.state / "brief").glob("*.json"))


def main() -> int:
    env = Env()
    payload = {"hook_event_name": "pre_llm_call", "session_id": "sess-in-repo", "cwd": "/gateway"}

    out, calls = env.run(payload)
    check("first turn injects", json.loads(out or "{}").get("context"), BRIEF)
    check("the session's cwd, not the gateway's", calls, ["brief --cwd /work/repo"])
    check("a marker is written", env.markers(), ["sess-in-repo.json"])

    out, calls = env.run(payload)
    check("second turn is silent", out, "")
    check("and does not call mem again", calls, [])

    out, _ = env.run(dict(payload, session_id="sess-new"))
    check("another session gets its own brief", json.loads(out or "{}").get("context"), BRIEF)

    out, calls = env.run(dict(payload, hook_event_name="post_tool_call"))
    check("a tool event is not a turn start", out, "")
    check("and calls nothing", calls, [])

    out, calls = env.run(dict(payload, session_id=""))
    check("no session id, no marker to key on", out, "")
    check("and calls nothing", calls, [])

    out, _ = env.run("{not json")
    check("garbage stdin is ignored", out, "")

    # A failed lookup must not be cached as "briefed": the next turn retries.
    out, _ = env.run(dict(payload, session_id="sess-fail"), mem_exit=1)
    check("a failing mem injects nothing", out, "")
    check("and leaves no marker", "sess-fail.json" in env.markers(), False)
    out, _ = env.run(dict(payload, session_id="sess-fail"))
    check("so the next turn retries", json.loads(out or "{}").get("context"), BRIEF)

    # No session row and no cwd in the payload: fall back to the process cwd.
    out, calls = env.run({"hook_event_name": "pre_llm_call", "session_id": "sess-nocwd"})
    check("falls back to the process cwd", calls, [f"brief --cwd {os.getcwd()}"])

    for line in failures:
        print(f"FAIL  {line}")
    print(f"{'FAIL' if failures else 'ok'}  hermes-brief-hook: {cases - len(failures)}/{cases} cases")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
