#!/usr/bin/env bash
# MCP server test — the interface Osaurus launches as a stdio provider.
#
# Everything here goes through the real shim (`bin/mem-mcp`) over a real
# subprocess, because the failures that matter are protocol-shaped: a server that
# answers `tools/list` but hangs on `tools/call` looks fine until a model calls
# it. Osaurus also called the probe tool twice in one session, so idempotence is
# asserted rather than assumed.
#
# Self-contained: a throwaway pi session is ingested and indexed in a temp store,
# and the curated docs are the repo's docs/learnings, so this runs in CI too.
#
#   bash ~/bin/tests/mcp-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"

python3 - "$HERE" <<'MCPEOF'
import json
import os
import pathlib
import shlex
import subprocess
import sys
import tempfile

HERE = pathlib.Path(sys.argv[1]).resolve()
ROOT = HERE.parent.parent
MEM = str(HERE.parent / "mem")
MCP = os.environ.get("MEM_MCP") or str(HERE.parent / "mem-mcp")

passed = 0
failed = 0


def check(label: str, condition: bool, detail: str = "") -> None:
    global passed, failed
    if condition:
        passed += 1
        print(f"  PASS  {label}")
    else:
        failed += 1
        print(f"  FAIL  {label}{(' — ' + detail) if detail else ''}")


tmp = tempfile.TemporaryDirectory(prefix="mcp-tests.")
T = pathlib.Path(tmp.name)
for sub in ("mem", "raw", "index"):
    (T / sub).mkdir()
sessions = T / "pi" / "sessions" / "proj"
sessions.mkdir(parents=True)
(sessions / "a.jsonl").write_text("\n".join([
    '{"type":"session","version":"1.4.0","id":"sess-a",'
    '"timestamp":"2026-10-25T10:00:00.000Z","cwd":"/tmp/x",'
    '"provider":"deepinfra","modelId":"model-a"}',
    '{"type":"message","timestamp":"2026-10-25T10:00:02.000Z",'
    '"message":{"role":"user","content":[{"type":"text",'
    '"text":"the flock syscall lives in fcntl and the lock holds"}]}}',
    '{"type":"message","timestamp":"2026-10-25T10:00:03.000Z",'
    '"message":{"role":"assistant","content":[{"type":"text","text":"ok"}],'
    '"model":"model-a","provider":"deepinfra",'
    '"usage":{"input":10,"output":5,"cacheRead":0,"cacheWrite":0,'
    '"reasoning":0,"cost":{"total":0.001}}}}',
]) + "\n")
embed = T / "embed.py"
embed.write_text("import json, sys\n"
                 "texts = json.load(sys.stdin)\n"
                 "print(json.dumps([[1.0, 0.0, 0.0] for _ in texts]))\n")

env = dict(os.environ)
env.update({
    "MEMORY_DIR": str(T / "mem"),
    "MEMORY_RAW": str(T / "raw"),
    "MEM_INDEX_DIR": str(T / "index"),
    "MEM_PI_SESSIONS": str(T / "pi" / "sessions"),
    "MEM_OMP_SESSIONS": str(T / "omp"),
    "MEM_OPENCODE_DB": str(T / "absent.db"),
    "MEM_HERMES_DB": str(T / "absent.db"),
    "MEM_OSAURUS_DB": str(T / "absent.db"),
    "MEM_DOCS": str(ROOT / "docs" / "learnings"),
    "MEM_EMBED_KEY_FILE": str(T / "absent-secret"),
    "MEM_EMBED_CMD": f"{shlex.quote(sys.executable)} {shlex.quote(str(embed))}",
})
for argv in (["ingest", "pi"], ["index"]):
    proc = subprocess.run([MEM, *argv], env=env, capture_output=True, text=True)
    if proc.returncode != 0:
        print(f"fixture setup failed: mem {' '.join(argv)}: "
              f"{(proc.stderr or proc.stdout).strip()}")
        sys.exit(1)

RAW = T / "raw"
server = subprocess.Popen([MCP], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, env=env)


def call(payload: dict) -> dict:
    server.stdin.write((json.dumps(payload) + "\n").encode())
    server.stdin.flush()
    line = server.stdout.readline()
    if not line:
        raise SystemExit("server closed the connection")
    return json.loads(line)


print("== mcp: handshake, tools, calls, errors ==")

init = call({"jsonrpc": "2.0", "id": 1, "method": "initialize",
             "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                        "clientInfo": {"name": "test", "version": "0"}}})
check("initialize names the server", init["result"]["serverInfo"]["name"] == "mem",
      str(init["result"].get("serverInfo")))

server.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
server.stdin.flush()

tools = call({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
names = sorted(t["name"] for t in tools["result"]["tools"])
check("exposes recall, show, query and learnings",
      names == ["learnings", "query", "recall", "show"], str(names))
check("every tool has a schema",
      all(t.get("inputSchema", {}).get("type") == "object" for t in tools["result"]["tools"]))

recall_payload = {"query": "flock launchd", "limit": 3}
first = call({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
              "params": {"name": "recall", "arguments": recall_payload}})
text = first["result"]["content"][0]["text"]
check("recall finds a known-item", "flock-missing-under-launchd" in text, text[:80])
check("recall is not marked as an error", not first["result"].get("isError"))

again = call({"jsonrpc": "2.0", "id": 4, "method": "tools/call",
              "params": {"name": "recall", "arguments": recall_payload}})
again_text = again["result"]["content"][0]["text"]
check("recall is idempotent (the client retries)", again_text == text,
      f"first={text[:200]!r} second={again_text[:200]!r}")

queried = call({"jsonrpc": "2.0", "id": 10, "method": "tools/call",
                "params": {"name": "query",
                           "arguments": {"sql": "select count(*) as n from sessions"}}})
qtext = queried["result"]["content"][0]["text"]
check("query runs read-only SQL",
      not queried["result"].get("isError")
      and any(line.strip() == "1" for line in qtext.splitlines()),
      qtext[:80])

manifest = next(iter(sorted(RAW.glob("sessions/*/*/*/*/session.json"))), None)
if manifest:
    harness = manifest.parts[-5]
    session = manifest.parent.name
    shown = call({"jsonrpc": "2.0", "id": 5, "method": "tools/call",
                  "params": {"name": "show",
                             "arguments": {"anchor": f"session://{harness}/{session}#turn-0"}}})
    body = shown["result"]["content"][0]["text"]
    check("show resolves a real anchor", session in body and not shown["result"].get("isError"),
          body[:80])

missing = call({"jsonrpc": "2.0", "id": 6, "method": "tools/call",
                "params": {"name": "show", "arguments": {"anchor": "session://nope/none"}}})
check("a bad anchor is an error result, not a crash",
      missing["result"].get("isError") is True, missing["result"]["content"][0]["text"])

unknown_tool = call({"jsonrpc": "2.0", "id": 7, "method": "tools/call",
                     "params": {"name": "nope", "arguments": {}}})
check("an unknown tool is an error result", unknown_tool["result"].get("isError") is True)

unknown_method = call({"jsonrpc": "2.0", "id": 8, "method": "nope/method"})
check("an unknown method returns -32601",
      unknown_method.get("error", {}).get("code") == -32601, str(unknown_method))

ping = call({"jsonrpc": "2.0", "id": 9, "method": "ping"})
check("ping answers", ping.get("result") == {})

server.terminate()
server.wait(timeout=10)
tmp.cleanup()
print(f"\nsummarized: {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
MCPEOF
