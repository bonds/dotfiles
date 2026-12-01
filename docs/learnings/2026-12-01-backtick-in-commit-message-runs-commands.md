# A backtick in a double-quoted git commit -m runs the command, so the message lands corrupted

**Date:** 2026-12-01

## Symptom

Committing with `git commit -m "… Declaring it in the `.packages` list … `pi install <url>` … `nr` …"` printed `bash: .packages: command not found`, `Missing install source.` (pi's own usage error), `bash: nr: command not found` and a full pi extension crash, then still exited 0 with the commit created. `git log -1 --format=%B` showed the message with every backticked phrase replaced by that command's output, and the `pi install` / `pi update` in the message had actually run as side effects (re-adding the package to settings.json).

## Cause

Double quotes do not suppress backtick command substitution — `git commit -m "…`cmd`…"` evaluates each pair before git ever sees the text, substituting stdout (or an empty string on failure). Exit status comes from git, so a corrupted message looks like a successful commit, and any command in the message executes with the committer's privileges.

## Fix / takeaway

Write the message to a file and use `git commit -F /tmp/msg.txt` (or `-F -` with a quoted heredoc, `<<'EOF'`). Backticks and `$` are then literal. Verify with `git log -1 --format=%B` before pushing, and `git commit --amend -F file` to repair one that is not pushed yet. Same trap applies to any `-m` body: prefer plain prose over backticks/quotes inside it.
