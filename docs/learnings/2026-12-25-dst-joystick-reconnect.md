# DST on macOS only opens its SDL joystick once, so a controller power cycle needs an SDL_DYNAPI shim

**Date:** 2026-12-25

## Symptom

Turning an Xbox controller off and back on during DST on macOS leaves the game ignoring it until DST restarts, even though macOS and SDL see the controller again. Initial attempts to fix it in the shim then crashed DST when the controller was removed, and later when quitting the game.

## Cause

1. DST's SdlInputManager calls `SDL_Init(SDL_INIT_JOYSTICK)` and `SDL_JoystickOpen()` once at startup, disables joystick events, and polls that handle forever. SDL's macOS IOKit driver does detect removal/addition, but DST never rescans or opens the new handle, so it keeps polling a detached `SDL_Joystick`.
2. SDL 2.0.10 schedules its IOHIDManager hotplug callbacks on the run loop of the thread that initialized the joystick subsystem. DST calls `SDL_Init(flags=0x7220)` twice on the main thread, then polls `SDL_JoystickUpdate` on its `SDLInputManager` thread (`main=0`); that thread's run loop never services the main run loop, so SDL's hotplug callbacks never fire (`num=1 attached=1` throughout a physical power cycle).
3. SDL 2.0.10's IOKit joystick driver stores the `IOHIDDeviceRef` in `recDevice->deviceRef` (`SDL_Joystick->hwdata` at offset `0x80`, `recDevice->deviceRef` at offset `0x0`) without `CFRetain`ing it. When the controller is removed, IOKit can free the device object before SDL's removal callback marks the joystick detached, so the next `DARWIN_JoystickUpdate` calls `IOHIDDeviceGetValue()` on freed memory and crashes (`KERN_INVALID_ADDRESS at 0x0`/`0xb`). SDL also pumps the `SDLJoystick` run loop only at the end of `SDL_JoystickUpdate`, so a removal between polls is not processed before the next poll reads the stale ref.
4. Quitting crashed in `CFRunLoopRemoveSource`/`IOHIDManagerClose` from `IOHIDDeviceUnscheduleFromRunLoop`/`IOHIDManagerUnscheduleFromRunLoop`. DST joins its `SDLInputManager` thread before calling `SDL_Quit` on the main thread. Because the joystick subsystem was initialized on the input thread, SDL's `DARWIN_JoystickQuit`/`FreeDevice` and HIDAPI `hid_exit` unschedule the IOHID manager and devices from `CFRunLoopGetCurrent()` (the main run loop), which does not own those run-loop sources.

## Fix

`modules/home/dst-sdl-reconnect.c` is an `SDL_DYNAPI` shim loaded via `SDL_DYNAMIC_API` by `dst-controller-wrapper`. It finds DST's bundled SDL `initialize_jumptable` in the main executable by its unique prologue pattern (with a pinned x86_64 SDL2 dylib as fallback), fills the jump table, and wraps joystick functions with a proxy handle:

- Defers `SDL_INIT_JOYSTICK`/`SDL_INIT_GAMECONTROLLER` initialization until the first joystick call on DST's input thread, replaying `real_init_sub` there with the saved refcounts; `SDL_WasInit` reports pending refs until then.
- Pumps the `SDLJoystick` run loop before `real_update()` so pending hotplug callbacks mark removal/re-add before SDL polls any device.
- `CFRetain`s each opened/reconnected `IOHIDDeviceRef` and releases it only after SDL marks the handle detached or on close.
- When SDL marks the real handle detached, closes it and reopens a device with the same GUID string when it reappears on a later update. The controller must be connected when DST starts; if it was off at launch, DST never had a device to proxy.
- Hooks `SDL_Quit` (dynapi index 17): closes proxies, clears `recDevice->deviceRef` for every device in SDL's `gpDeviceList` so `FreeDevice` skips the wrong-run-loop unschedule, and nulls SDL's `hidman` and HIDAPI's `hid_mgr` globals so `DARWIN_JoystickQuit`/`hid_exit` skip unscheduling/closing them (the process is exiting; the input thread's run loop is gone). The globals are found by unique instruction patterns in DST's main executable (`gpDeviceList`/`hidman` in `DARWIN_JoystickQuit`, `hid_mgr` in HIDAPI `hid_exit`). If the patterns are not found, `state` in the log is not `3` and the quit crash can return on a game update.

The wrapper exports `SDL_GAMECONTROLLERCONFIG_FILE` (full pinned SDL_GameControllerDB), `SDL_DYNAMIC_API` (the shim), and `DST_SDL_RECONNECT_REAL_SDL` (fallback). Logging is concise event lines (`backend`, `lazy joystick init`, `open`, `disconnected`, `reconnected`, `SDL_Quit`) to `/tmp/dst-sdl-reconnect.log` or `DST_SDL_RECONNECT_LOG`. Physical verification: two power cycles reconnected in-game; local launch and SIGTERM quit left no new crash report, and a normal Steam launch + quit showed no crash popup.
