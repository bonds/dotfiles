# nr exits 0 when the build fails, because its last statement is an if block with no else

**Date:** 2026-12-03

## Symptom

A 48-minute nr run died in llama-cpp's checkPhase: nh printed "⚠ llama-cpp-1.0.0 failed with exit code 8", "Exited after 1 build failures" and "Failed to build Darwin configuration", and the tmux sentinel right after it printed NR_DONE rc=0. The generation was unchanged and nothing was built, yet the exit status said success — so any script or agent polling for the sentinel reads a dead build as a done one.

## Cause

The fish function nr collected the real answer in _nr_switch_ok (0 on success, pipestatus of the switch, or 1 when the build failed) but never returned it. Its final statement is a what-changed guard, and an if block whose condition is false with no else branch returns 0 in fish (verified: fish -c 'if false; echo x; end' → 0), so the function's status was 0 on every path that did not hit an explicit early return. The build-failure path is exactly such a path: _nr_switch_ok=1 skips the switch and the commit/push, then falls through to the tail.

## Fix

End nr with return $_nr_switch_ok (after the what-changed block). Nothing in bin/ depends on the old always-0 status. Note the non-interactive tmux path still returns 0 immediately — that one means "started", not "finished", so a caller that needs the result must read the pane or run nr in the foreground with fish -i -c 'nr'.
