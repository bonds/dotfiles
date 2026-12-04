# mcp 2.x deleted `@server.list_tools()` — handlers go to the `Server` constructor

**Date:** 2026-12-04

## Symptom

`sophrosyne`'s three MCP services (`reel-summarize-mcp`, `mcp-fetch`,
`mcp-searxng-search`) had been crash-looping for hours — restart counters in the
hundreds, pi reporting `reel-summarize: failed: fetch failed` because nothing was
listening on port 8892. Every restart died at import time with:

```
File ".../reel_summarize_mcp/server.py", line 118, in <module>
    @server.list_tools()
     ^^^^^^^^^^^^^^^^^
AttributeError: 'Server' object has no attribute 'list_tools'
```

## Cause

A nixpkgs bump moved `mcp` to **2.3.0**, which dropped the decorator
registration API entirely. In 1.x, `mcp.server.lowlevel.Server` exposed
`@server.list_tools()`, `@server.call_tool()`, `@server.list_resources()` … and
handlers returned bare lists. In 2.x the handlers are **constructor arguments**
(`on_list_tools`, `on_call_tool`, …), each taking `(ctx: ServerRequestContext,
params)` and returning a result object (`ListToolsResult`, `CallToolResult`)
instead of a list. Nothing warns at build time: `writers.writePython3Bin` /
`buildPythonApplication` only compile the file, so the breakage appears as a
runtime crash loop.

Two smaller traps in the same migration:

- `Tool.inputSchema=` still works (pydantic `populate_by_name`), so tool
  definitions need no change — only the registration does.
- `StreamableHTTPSessionManager(app, json_response=…, stateless=…)`,
  `.run()` and `.handle_request(scope, receive, send)` are unchanged, so the
  ASGI/uvicorn half of these servers survives untouched.

## Fix

Keep the tool bodies as plain functions and pass them in:

```python
async def _list_tools(ctx, params) -> ListToolsResult:
    return ListToolsResult(tools=_tools())

async def _call_tool(ctx, params) -> CallToolResult:
    return CallToolResult(content=await _dispatch(params.name, params.arguments or {}))

server = Server("name", on_list_tools=_list_tools, on_call_tool=_call_tool)
```

A `_dispatch` that awaits `httpx` must itself be `async` (`'async with' outside
async function` otherwise). Verify without a rebuild by running the store binary
with `PYTHONPATH` pointed at the edited package dir on a spare port, then
speaking MCP to it (`initialize`, `tools/list`, `tools/call`); all three now
answer 200.
