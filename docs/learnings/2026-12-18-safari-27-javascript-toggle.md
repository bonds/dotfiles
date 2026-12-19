# Safari 27 removed Develop → Disable JavaScript

**Date:** 2026-12-18

## Symptom

Develop menu has no 'Disable JavaScript' item; no such string exists in Safari.framework or Safari.app resources on macOS 27.3.

## Cause

Safari 27 dropped the global Develop-menu JavaScript toggle and has no per-site JavaScript switch (Websites pane only covers camera, mic, location, notifications, pop-ups).

## Fix

Global switch is Safari → Settings → Security → Web content → Enable JavaScript (uncheck; global, breaks most sites — re-check when done).
