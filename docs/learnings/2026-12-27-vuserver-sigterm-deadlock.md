# vuserver deadlocks on SIGTERM mid serial transaction, wedging the dials and the sqlite lock

**Date:** 2026-12-27

## Symptom

VU dials freeze and their backlights stay on when the Mac locks or the display sleeps. vuclient logs 'cannot connect to vuserver at 127.0.0.1:5340'; launchd's org.nixos.vu-server job has thousands of runs, every new vuserver dying with sqlite3.OperationalError: database is locked while one old process still holds /tmp/vuserver/state/vudials.db and /dev/cu.usbserial-DQ0164KM.

## Cause

vuserver's signal_handler did serial I/O directly (shut_down_dials -> serial_transaction -> non-reentrant SerialHardware.lock). If SIGTERM arrived while the main thread was already inside a serial transaction holding that lock, the handler deadlocked trying to re-acquire it. The process never exited, so launchd kept spawning replacements that all died on the held sqlite lock. Its shutdown_server also read Tornado 6.5's removed IOLoop._callbacks/_timeouts, so even a successful handler crashed instead of stopping. Separately, vuclient only sent backlights-off on the asleep transition and swallowed failures, so a failed call was never retried while asleep.

## Fix

In nix-vudials: patch vuserver to defer signal work to the IOLoop via add_callback_from_signal, replace shutdown_server with add_timeout(io_loop.stop), and add a heartbeat watchdog thread that os._exit(1)s if the loop stalls >60s. In vuclient, retry all_backlights_off() every 2s while the display is asleep until requests succeed, check HTTP status, use a 2s timeout, and rate-limit error logs. Recovery for a wedged instance: kill -KILL the old vuserver PID so sqlite rolls back the hot journal and launchd's fresh instance can start.

## See also

- nix-vudials pkgs/vuserver/server-watchdog.patch
- nix-vudials pkgs/vuclient/default.nix
