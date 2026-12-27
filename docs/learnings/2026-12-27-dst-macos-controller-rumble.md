# DST's macOS build stubs out controller vibration, so the Vibration setting is silent

**Date:** 2026-12-27

## Symptom

Enabling Vibration in DST on macOS does not buzz the controller as a test, and
in-game haptic events (UI clicks, damage, boss attacks) produce no rumble even
though the Xbox Wireless Controller is connected and mapped. The reconnect shim
already hooks SDL's `SDL_JoystickRumble` (`dynapi` index 627), but that hook is
never called.

## Cause

DST's macOS binary never calls `SDL_JoystickRumble`,
`SDL_GameControllerRumble`, or `SDL_HapticRumblePlay` — only their dynapi table
initialisation references them. Both `TheHaptics` and `TheInputProxy`'s
`Vibrator` call `InputDevice::SetVibration(double magnitude)` through vtable
slot `+0xd0`, but both SDL input-device subclasses inherit the base class's
empty `ret` stub at `0x100244a6e` (three vtable slots: base + keyboard/mouse +
controller). Console builds override that slot; the macOS build does not.
`Haptics::Manager` also gates wrapping an `InputDevice` on the vtable `+0x20`
capability query, which is the inherited `xor eax,eax; ret` stub returning
false, so `TheHaptics` uses a null device and never reaches `+0xd0` at all.
Finally, `Haptics::Device::Play` loads a vibration wav whose path is built from
a global `std::string` containing `haptics/vibration`, but the shipped files
are under `data/haptics/vibration/vibration/<name>.wav`; the loader returns
false for every sound event, so the active haptic list stays empty.

## Fix

`modules/home/dst-sdl-reconnect.c` finds the stub by its unique
`add rdi,0x968; jmp Vibrator::Update; ret` pattern in the main executable, makes
the three `__DATA` vtable slots writable with `vm_protect(VM_PROT_COPY)`, and
replaces the `+0xd0` stub pointer with a hook that sends the Xbox Bluetooth LE
rumble output report (`{0x03, 0x0F, 0, 0, motor, motor, 0xFF, 0x00, 0xEB}`) via
`IOHIDDeviceSetReport` on the retained `IOHIDDeviceRef` of the open controller.
It also replaces the matching `+0x20` slot (`xor eax,eax; ret`) with a function
returning true so `Haptics::Manager` builds its real device. It also hooks
`Haptics::Device::Play` (vtable `+0x10`) so that just before the wav loader
runs it rewrites the `"haptics/vibration"` short `std::string` to the long
libc++ string `"haptics/vibration/vibration"`. `dst-controller.nix` links
`-framework IOKit` for the shim. The hook is wired into DST's own `+0xd0`
callers, so no SDL rumble API is involved; the report uses motor bytes 0..100
scaled from the 0..1 magnitude.

`Haptics::Update` runs on the main thread every frame while a haptic is active
and calls `SetVibration` each frame. `IOHIDDeviceSetReport` is synchronous and
blocks for a Bluetooth LE connection interval (measured ~30ms per report, and
~320ms for the first one after idle), so calling it inline dropped frames and
hitched on every vibration event. The shim therefore hands the latest motor
value to a background pthread that coalesces intermediate values and performs
the HID write there; the main thread only updates a queued value under a mutex.
