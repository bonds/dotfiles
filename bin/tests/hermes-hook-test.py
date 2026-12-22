#!/usr/bin/env python3
"""hermes-hook test suite — what `bin/hermes-memory-hook` is allowed to capture.

The hook writes into the shared inbox, so a false positive is not free: one
session on 2026-12-03 filed 26 candidates, 11 of them *successful* tool calls
whose output merely mentioned an error phrase (a `read_file` of an AGENTS.md
that discusses "exit code", a `skill_view` of a skill that says "no such file",
a `terminal` result whose JSON envelope carries `"exit_code": 0`). Every case
here is a payload shape hermes actually sends.

    python3 ~/bin/tests/hermes-hook-test.py

Run by `capture-test.sh` alongside the pi/opencode cases. It never touches the
real inbox: the end-to-end cases point the hook's `MEM` at a recorder script.
"""

from __future__ import annotations

import io
import json
import pathlib
import stat
import sys
import tempfile

HOOK = pathlib.Path(__file__).resolve().parent.parent / "hermes-memory-hook"

failures: list[str] = []
cases = 0


def check(name: str, got, want) -> None:
    global cases
    cases += 1
    if got != want:
        failures.append(f"{name}\n    got:  {got!r}\n    want: {want!r}")


def load_hook():
    """Load the hook by path — its name has a hyphen, so it is not importable."""
    ns: dict = {"__name__": "hermes_memory_hook", "__file__": str(HOOK)}
    exec(compile(HOOK.read_text(), str(HOOK), "exec"), ns)
    return ns


def main() -> int:
    if not HOOK.exists():
        print(f"FAIL  hermes-hook-test: no hook at {HOOK}")
        return 1
    hook = load_hook()
    looks = hook["looks_like_failure"]

    # --- a successful call is never a candidate, whatever its output says ----
    # The result of a successful read_file/skill_view is file content, and our
    # own docs are full of the phrases the free-text scan looks for.
    check(
        "success: read_file of a doc that mentions 'exit code'",
        looks({"result": json.dumps({"content": "never pipe; check the exit code alone"}),
               "status": "ok", "error_type": None, "error_message": None}),
        None,
    )
    check(
        "success: skill_view whose text says 'no such file'",
        looks({"result": json.dumps({"success": True, "description": "rg: no such file or directory"}),
               "status": "ok", "error_type": None, "error_message": None}),
        None,
    )
    check(
        "success: terminal result carrying exit_code 0",
        looks({"result": json.dumps({"output": "done", "exit_code": 0, "error": None}),
               "status": "ok", "error_type": None, "error_message": None}),
        None,
    )
    check("success: status 'success'", looks({"status": "success", "result": "traceback in a log"}), None)

    # --- a real failure is still captured ------------------------------------
    check(
        "failure: status error",
        looks({"status": "error", "error_message": "rg: no such file or directory"}),
        "rg: no such file or directory",
    )
    check("failure: bare error field", looks({"error": "boom"}), "boom")
    check("failure: exception", looks({"exception": "ValueError: x"}), "ValueError: x")
    check("failure: is_error", looks({"is_error": True, "result": "nope"}), "nope")
    check("failure: ok is False", looks({"ok": False, "result": "nope"}), "nope")
    check("failure: status failed", looks({"status": "failed", "output": "nope"}), "nope")

    # --- no structured status at all: the legacy text scan is the last resort -
    check(
        "legacy: no status, traceback in the result",
        looks({"result": "Traceback (most recent call last):"}),
        "Traceback (most recent call last):",
    )
    check("legacy: no status, clean result", looks({"result": "all good"}), None)
    check("empty extra", looks({}), None)

    # --- the kind groups candidates by tool, not by 'bash' -------------------
    kind_of = hook.get("inbox_kind")
    if kind_of is None:  # the pre-fix hook wrote every candidate as kind 'bash'
        failures.append("hook has no inbox_kind() — every candidate lands as kind 'bash'")

        def kind_of(_tool):
            return "bash"
    check("kind: tool name", kind_of("read_file"), "read_file")
    check("kind: punctuation", kind_of("MCP.tool-call"), "mcp_tool_call")
    check("kind: empty", kind_of(""), "tool")

    # --- end to end: one line, right kind, and nothing on success ------------
    with tempfile.TemporaryDirectory() as tmp:
        rec = pathlib.Path(tmp) / "mem"
        rec.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "$(dirname "$0")/calls"\n')
        rec.chmod(rec.stat().st_mode | stat.S_IEXEC)
        hook = load_hook()
        hook["MEM"] = rec  # main() resolves MEM from the module namespace

        def run(payload: dict) -> list[str]:
            calls = rec.parent / "calls"
            calls.unlink(missing_ok=True)
            saved = sys.stdin
            sys.stdin = io.StringIO(json.dumps(payload))
            try:
                rc = hook["main"]()
            finally:
                sys.stdin = saved
            check("e2e: hook always exits 0", rc, 0)
            return calls.read_text().splitlines() if calls.exists() else []

        ok_payload = {
            "hook_event_name": "post_tool_call", "tool_name": "read_file",
            "session_id": "abcdef0123", "cwd": "/Users/scott",
            "extra": {"status": "ok", "error_type": None, "error_message": None,
                      "result": json.dumps({"content": "check the exit code alone"})},
        }
        check("e2e: successful call writes nothing", run(ok_payload), [])

        bad_payload = dict(ok_payload, tool_name="terminal", extra={
            "status": "error", "error_type": "tool_error",
            "error_message": "exit code 127: nr: command not found",
            "result": "exit code 127",
        })
        calls = run(bad_payload)
        check("e2e: failure writes one line", len(calls), 1)
        if calls:
            argv = calls[0].split()
            check("e2e: kind is the tool", argv[2], "terminal")
            # Full id plus the harness: the line becomes a `session://` anchor
            # that `mem why` can resolve. Eight characters resolved nothing.
            check("e2e: session tag", argv[-1], "abcdef0123")
            check("e2e: harness named", argv[-4:-2], ["--harness", "hermes"])
            check("e2e: detail carried", "command not found" in calls[0], True)

    for line in failures:
        print(f"FAIL  {line}")
    print(f"{'FAIL' if failures else 'ok'}  hermes-hook: {cases - len(failures)}/{cases} cases")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
