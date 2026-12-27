# DST on macOS leaves the pointer visible while playing with a controller

**Date:** 2026-12-27

## Symptom

Playing Don't Starve Together on macOS with a controller leaves the macOS arrow
pointer sitting over the borderless game window indefinitely. Moving the mouse
shows it as usual, but it never goes away on its own after the mouse stops.

## Cause

DST does not hide the Cocoa pointer for controller play in plain borderless
mode, and the existing cursor-hiding path in `dst-sdl-reconnect.c` only runs
for the multi-display relay (`DST_SPAN_RELAY`), which plain borderless mode
does not use.

## Fix

`modules/home/dst-sdl-reconnect.c` now runs an idle cursor tick from the
existing `SDL_PumpEvents` / `SDL_PollEvent` hooks, throttled to 16 ms, only in
plain borderless mode. It asks
`CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState, ...)`
for the newest mouse move, drag, button, or scroll event; once the mouse has
been idle for `DST_CURSOR_IDLE_MS` (default 3000 ms, `0` disables), and only
while DST's `NSApplication` is active, it calls `CGDisplayHideCursor`. Any
mouse activity calls `CGDisplayShowCursor` again.

The shim tracks its own `idle_cursor_hidden` flag (separate from the relay
cursor path) and calls `CGDisplayShowCursor` on focus loss, window destruction,
and `SDL_Quit` so the desktop pointer is never left hidden. The
`dst-controller-wrapper` sets `DST_CURSOR_IDLE_MS=3000` by default. Runtime
transitions are logged to `/tmp/dst-sdl-reconnect.log` as `cursor idle:
timeout=...`, `cursor idle: hide`, and `cursor idle: show (...)`.
