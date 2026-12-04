#!/bin/sh
# Is this launchd agent loaded, and is its program running?
# usage: agent-status.sh <label> [process-substring]
#   agent-status.sh org.nix-community.home.syncthing 'syncthing serve'

label=$1
proc=$2
uid=$(id -u)

if [ -z "$label" ]; then
  echo "usage: agent-status.sh <label> [process-substring]" >&2
  exit 2
fi

echo "domain: gui/$uid"
echo "--- launchctl print gui/$uid/$label"
# stderr is kept: "Could not find service ... in domain" IS the answer when the
# agent was never bootstrapped.
launchctl print "gui/$uid/$label" 2>&1 | head -6

echo "--- launchctl list | grep $label"
launchctl list 2>/dev/null | grep -- "$label" || echo "(not in launchctl list)"

if [ -n "$proc" ]; then
  echo "--- pgrep -fl '$proc'"
  pgrep -fl "$proc" || echo "(no process matching)"
fi
