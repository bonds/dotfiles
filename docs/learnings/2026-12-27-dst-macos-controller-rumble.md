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

## Fix

`modules/home/dst-sdl-reconnect.c` finds the stub by its unique
`add rdi,0x968; jmp Vibrator::Update; ret` pattern in the main executable, makes
the three `__DATA` vtable slots writable with `vm_protect(VM_PROT_COPY)`, and
replaces the stub pointer with a hook that sends the Xbox Bluetooth LE rumble
output report (`{0x03, 0x0F, 0, 0, motor, motor, 0xFF, 0x00, 0xEB}`) via
`IOHIDDeviceSetReport` on the retained `IOHIDDeviceRef` of the open controller.
`dst-controller.nix` links `-framework IOKit` for the shim. The hook is wired
into DST's own `+0xd0` callers, so no SDL rumble API is involved; the report
uses motor bytes 0..100 scaled from the 0..1 magnitude.
