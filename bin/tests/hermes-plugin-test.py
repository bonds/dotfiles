#!/usr/bin/env python3
"""hermes hint test — the memory-hint plugin (`.config/nix/pkgs/hermes/plugins/memory-hint`).

`transform_tool_result` is the only hook that can put an answer into a hermes
tool result, and the plugin decides there what counts as a failure, which line
names it, and when not to ask at all. Those decisions are the difference
between a hint and noise, so they get regression coverage.

    python3 ~/bin/tests/hermes-plugin-test.py

A fake `mem` on MEM_BIN answers the lookups; the real store is never read.
"""

from __future__ import annotations

import importlib.util
import json
import os
import pathlib
import stat
import sys
import tempfile

PLUGIN = (
    pathlib.Path(os.environ.get("DOTFILES_ROOT", pathlib.Path(__file__).resolve().parents[2]))
    / ".config/nix/pkgs/hermes/plugins/memory-hint/__init__.py"
)
if not PLUGIN.exists():
    print(f"hermes-plugin-test: missing {PLUGIN}", file=sys.stderr)
    raise SystemExit(1)

pass_count = 0
fail_count = 0


def ok(label: str) -> None:
    global pass_count
    pass_count += 1
    print(f"  PASS  {label}")


def bad(label: str, extra: str = "") -> None:
    global fail_count
    fail_count += 1
    print(f"  FAIL  {label}" + (f" ({extra})" if extra else ""))


tmp = pathlib.Path(tempfile.mkdtemp(prefix="hermes-hint-test-"))
prior_file = tmp / "prior.json"
mem = tmp / "mem"
argv_file = tmp / "argv.txt"
calls_file = tmp / "calls.txt"
# The query is recorded too: "what did the plugin ask about" is half the contract.
# The call count covers the other half: when it asks, and when it stops asking.
mem.write_text(
    f'#!/bin/sh\nprintf "%s\\n" "$@" > "{argv_file}"\necho . >> "{calls_file}"\ncat "{prior_file}"\n'
)
mem.chmod(mem.stat().st_mode | stat.S_IEXEC)
os.environ["MEM_BIN"] = str(mem)

spec = importlib.util.spec_from_file_location("memory_hint", PLUGIN)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)  # type: ignore[union-attr]


def set_prior(payload: dict) -> None:
    prior_file.write_text(json.dumps(payload))


def fix() -> dict:
    return {
        "class": "fatal: unrecognized argument: --showuntrackedfiles",
        "fixes": [
            {
                "rel": "docs/learnings/2026-10-19-showuntrackedfiles-hides-worktree-files.md",
                "fix": "pass `-uall`",
            }
        ],
        "summaries": [],
        "seen": [],
    }


def summary_only() -> dict:
    return {
        "class": "stat: cannot read file system information for '%Sm'",
        "fixes": [],
        "summaries": [
            {
                "heading": "Gotchas",
                "text": "use plain `stat` output",
                "when": "2026-09-08",
                "anchor": "session://hermes/abc",
            }
        ],
        "seen": [],
    }


def miss() -> dict:
    return {"class": "nothing", "fixes": [], "summaries": [], "seen": []}


def reset() -> None:
    module._state.clear()


def transform(text: str, exit_code: int = 128, tool: str = "terminal", session: str = "s1", status=None):
    result = {"output": text, "exit_code": exit_code, "error": None}
    return module._on_transform_tool_result(
        tool_name=tool, result=result, session_id=session, status=status
    )


# --- the hint replaces the result ----------------------------------------
reset()
set_prior(fix())
out = transform("fatal: unrecognized argument: --showuntrackedfiles\n")
try:
    payload = json.loads(out)
    body = payload["output"]
    (ok("appends the fix to the result") if "pass `-uall`" in body else bad("no fix", body))
    (ok("names the entry to open") if "docs/learnings/2026-10-19" in body else bad("no path", body))
    (ok("keeps the original output") if body.startswith("fatal: unrecognized argument") else bad("dropped the output", body))
except (TypeError, ValueError):
    bad("returns a JSON string the hook accepts", repr(out))

reset()
set_prior(fix())
out = transform('{"output": "fatal: unrecognized argument: --showuntrackedfiles", "exit_code": 128}')
try:
    payload = json.loads(out)
    (ok("reads a JSON-string result") if "pass `-uall`" in payload["output"] else bad("no fix", payload["output"]))
    asked = argv_file.read_text().splitlines()[1] if argv_file.exists() else ""
    (
        ok("asks about the failure line, not the envelope")
        if "fatal: unrecognized argument" in asked and not asked.startswith("{")
        else bad("asked with the JSON envelope", asked[:120])
    )
except (TypeError, ValueError):
    bad("returns a JSON string for a JSON-string result", repr(out))

reset()
set_prior(summary_only())
out = transform("stat: cannot read file system information for '%Sm': No such file or directory\n", 1)
body = json.loads(out)["output"] if out else ""
(ok("cites a session summary when no lesson fits") if "session (Gotchas)" in body and "session://hermes/abc" in body else bad("no summary", body))
(ok("does not dress a summary as a fix") if "fix:" not in body else bad("labelled it a fix", body))

# --- gates ---------------------------------------------------------------
reset()
set_prior(fix())
ok("skips a search tool's exit 1") if transform("exit code 1", 1, tool="rg") is None else bad("asked about a search")
ok("skips a silent negative exit") if transform("exit code 141", 141) is None else bad("asked about exit 141")
ok("ignores a successful command") if transform("ok\n", 0) is None else bad("asked about a success")

reset()
set_prior(miss())
ok("injects nothing when the archive is silent") if transform("fatal: something unknown\n") is None else bad("injected a miss")

# A miss is not final: the first lookup can lose its 3 s to a loaded machine
# (2026-12-05: the Electron app's first turn), so the same class is asked again.
reset()
set_prior(miss())
transform("fatal: something unknown\n")
set_prior(fix())
out = transform("fatal: something unknown\n")
(ok("retries a miss once") if out and "pass `-uall`" in out else bad("miss was final", repr(out)))

reset()
set_prior(miss())
transform("fatal: never answered\n")
transform("fatal: never answered\n")
before = len(calls_file.read_text().splitlines())
transform("fatal: never answered\n")
after = len(calls_file.read_text().splitlines())
(ok("stops asking after the second miss") if after == before else bad("kept asking", f"{before}->{after}"))

reset()
set_prior(fix())
transform("fatal: unrecognized argument: --showuntrackedfiles\n")
ok("one lookup per failure class") if transform("fatal: unrecognized argument: --showuntrackedfiles\n") is None else bad("repeated the same hint")

reset()
set_prior(fix())
answers = [transform(f"rg: unrecognized flag --nope{i}\n") for i in range(4)]
injected = sum(1 for a in answers if a)
(ok(f"caps injections per session ({injected})") if injected == 3 else bad("cap did not hold", str(injected)))

reset()
set_prior(fix())
out = module._on_transform_tool_result(
    tool_name="terminal",
    result={"output": "", "exit_code": None, "error": None},
    session_id="s2",
    status="error",
    error_message="fatal: unrecognized argument: --showuntrackedfiles",
)
(ok("answers a tool-level error") if out and "pass `-uall`" in out else bad("no hint for status=error", repr(out)))

print(f"\n== summarized: {pass_count} passed, {fail_count} failed ==\n")
raise SystemExit(0 if fail_count == 0 else 1)
