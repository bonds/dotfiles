# DST borderless fullscreen on macOS needs a CGDisplay mode switch, not just a borderless window

**Date:** 2026-12-27

## Symptom

With DST forced borderless fullscreen on macOS (so Cmd+Tab works), the game
rendered at the desktop's scaled 1024x666 point size instead of the display's
native 2560x1664: the image was zoomed in, and windowed mode left a grey bar.
The in-game settings screen also reported 1024x666 after the shim had switched
the display to 2560x1664.

## Cause

DST sets `SDL_VIDEO_HIGHDPI_DISABLED=1`, so SDL window coordinates and render
pixels are 1:1. The Mac's default desktop mode is a HiDPI scaled mode
(1024x666 points, 2048x1332 backing pixels), so a borderless window covering
the desktop bounds is only 1024x666 points and DST renders at that size. Native
2560x1664 requires switching the `CGDisplay` to its 1x 2560x1664 mode. DST's
`WindowManager::SetFullscreen` stores its requested width/height and expects the
SDL window to match, so forcing a different window size causes zoom/cropping or
grey bars. Real SDL's cached display/window mode stays at the desktop mode when
the shim changes `CGDisplay` directly, which is why the settings screen showed
the old resolution.

## Fix

`modules/home/dst-sdl-reconnect.c` gates this behind `DST_BORDERLESS=1` (set by
`dst-controller-wrapper`; `DST_SPAN_RELAY=1` keeps the virtual-display relay
behavior):

- On fullscreen, switch the window's `CGDisplay` to the mode DST requested via
  `CGDisplaySetDisplayMode`, then make the window borderless and size it to the
  display bounds, which now equal DST's internal width/height. Never enter an
  SDL fullscreen Space or capture the display.
- Save the desktop mode before switching and restore it on focus loss, switch
  to windowed, window destruction, and `SDL_Quit`; reapply the game mode on
  focus regain. Log the transitions to `/tmp/dst-sdl-reconnect.log`.
- In windowed mode, create a borderless window at DST's requested window
  size/position instead of forcing fullscreen, avoiding the grey bar.
- Hook `SDL_GetWindowDisplayMode`, `SDL_GetCurrentDisplayMode`, and
  `SDL_GetDesktopDisplayMode` (SDL dynapi indices 468, 464, 463) to report the
  borderless window's actual mode so DST's options screen shows the right
  resolution.

Verified at runtime: starts borderless fullscreen at 2560x1664, Cmd+Tab works,
focus loss restores 1024x666 and regain switches back, resolution changes in
the options screen work, no grey bars, and the controller reconnect shim still
works.
