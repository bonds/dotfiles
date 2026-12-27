# DST on macOS leaves the pointer visible while playing with a controller

**Date:** 2026-12-27

## Symptom

Playing Don't Starve Together on macOS with a controller leaves the macOS arrow
pointer sitting over the borderless game window indefinitely. Moving the mouse
shows it as usual, but it never goes away on its own after the mouse stops.

## Cause

DST does not hide the Cocoa pointer for controller play, so the wrapper's SDL
shim has to do it. `CGDisplayHideCursor` only works from the foreground
application, which is DST in both plain borderless mode and the polyptych relay
(the relay app itself is an accessory). The relay originally had its own cursor
timer and sent hide/show commands over the input FIFO; plain borderless DST had
a separate idle timer in the shim. That duplicated the policy and its
configuration (`--hide-cursor-after` in polyptych vs `DST_CURSOR_IDLE_MS` in the
wrapper).

## Fix

`modules/home/dst-sdl-reconnect.c` owns idle cursor hiding for both modes. It
runs an idle cursor tick from the existing `SDL_PumpEvents` / `SDL_PollEvent`
hooks, throttled to 16 ms. It asks
`CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateCombinedSessionState, ...)`
for the newest mouse move, drag, button, or scroll event; once the mouse has
been idle for `DST_CURSOR_IDLE_MS` (default 3000 ms, `0` disables) it calls
`CGDisplayHideCursor`, and any mouse activity calls `CGDisplayShowCursor`
again.

- **Plain borderless DST:** hides only while DST's `NSApplication` is active and
  its window exists.
- **Relay:** polyptych no longer hides the cursor. It sends an overlay-visibility
  gate over the input FIFO (kind 4 = overlays shown, kind 5 = overlays hidden)
  whenever its overlays show or hide. The shim only hides while the gate says
  overlays are shown, so Cmd+Tab, Mission Control, Spaces, and system consent
  dialogs show the cursor (and suppress hiding) as soon as the relay hides its
  overlays.

`CGDisplayHideCursor`/`CGDisplayShowCursor` share one process-global hide count
(the display argument is ignored), so the shim keeps a single
`idle_cursor_hidden` flag for both modes and pairs every hide with a show. It
shows on focus loss, hidden overlays, window destruction, `SDL_Quit`, and when
something else shows the cursor behind its back. `dst-controller-wrapper` sets
`DST_CURSOR_IDLE_MS=3000` by default. Runtime transitions are logged as
`cursor idle: timeout=...`, `cursor idle: hide`, `cursor idle: show (...)`, and
`cursor idle: relay overlays shown|hidden` to `/tmp/dst-sdl-reconnect.log`
(plain) or `~/Library/Logs/polyptych-relay/shim.log` (relay).
