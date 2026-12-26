# DST on macOS only opens its SDL joystick once, so a controller power cycle needs an SDL_DYNAPI shim

**Date:** 2026-12-25

## Symptom

Turning an Xbox controller off and back on during DST on macOS leaves the game ignoring it until DST restarts, even though macOS and SDL see the controller again.

## Cause

DST's SdlInputManager calls SDL_Init(SDL_INIT_JOYSTICK) and SDL_JoystickOpen once at startup, disables joystick events, and polls that handle forever. SDL's macOS IOKit driver does detect removal/addition, but DST never rescans or opens the new handle, so it keeps polling a detached SDL_Joystick.

## Fix

modules/home/dst-sdl-reconnect.c is an SDL_DYNAPI shim loaded via SDL_DYNAMIC_API by dst-controller-wrapper. It finds DST's bundled SDL initialize_jumptable in the main executable (with a pinned x86_64 SDL2 dylib as fallback), fills the jump table, and wraps joystick open/getters/update/close with a proxy that reopens the same controller GUID after SDL marks the old handle detached. Requires the controller to be connected when DST starts; if it was off at launch, DST never had a device to proxy.
