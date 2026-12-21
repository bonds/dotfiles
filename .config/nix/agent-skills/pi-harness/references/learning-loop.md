# The learning loop

Two stores, because there are two kinds of lesson. Agent *conduct* goes to the
inbox and climbs the ladder; *domain knowledge* (a platform quirk, an API
lifetime rule) stays in the repo next to the code, indexed, and never climbs
anything.

1. **Capture** — `learnings-capture.ts` writes one line per distinct failure
   signature to the shared inbox at `~/.local/share/agents/memory/inbox.md` (immediately for policy/permission
   failures, on the second occurrence otherwise); `corrections-capture.ts`
   writes one line per correction or stated rule, tagged `correction`/`policy`,
   quoting the sentence and recording what it was correcting ("no" after
   `git push` is the lesson; "no" alone is not). Neither makes a model call.
2. **Distill** — `/distill` clusters the inbox and promotes each item up the
   ladder: `AGENTS.md` line → skill → hook/extension → automation. Seen twice
   means rung 3; `AGENTS.md` must not grow.
3. **Verify** — `pkgs/pi/evals/run.sh` runs the `pi --print` cases in
   `cases.txt` (one per routing fact) and checks
   the context still routes to the right files (`MODEL=` and case-name filters
   supported; scratch dirs under `~/.cache/pi-evals` because context files only
   load from the cwd downward, so running from `/tmp` would test bare pi).
   `PI_EVAL_ARGS="--no-skills --skill $HOME/.config/nix/agent-skills"` tests the
   repo copies before a rebuild. Two traps already handled there: pi reads stdin
   in print mode (a case loop must redirect it from `/dev/null`), and macOS
   bash 3.2 cannot expand an empty array under `set -u`. A single failure is not
   a regression — the case is answered by a model, and the observed flake is an
   answer truncated mid-sentence (the `domain-learnings` case stopped at "three
   sections: 1. **", missing all three). Re-run that case before editing
   anything; `run.sh cases.txt domain-learnings` takes seconds.
4. **Recall** — the `recall` tool searches session JSONL for earlier work on
   the same problem. Codemode exposure, so it costs nothing per request.

`learning` (tool) and `/learn` (prompt) handle domain knowledge: entry in
`<repo>/docs/learnings/YYYY-MM-DD-slug.md`, index line in its `README.md`,
README scaffolded on first use.

Trap: the tool decides "am I in a repo?" with `git rev-parse` against the cwd,
and the dotfiles work tree has **no `.git` in `$HOME`** (the git dir is bare at
`~/.local/share/dotfiles/bare`, and the checkout is
`~/.local/share/dotfiles/worktree`). So from `~` it refuses — "not inside a git
repository, so there is nowhere for this to live" — even though the lesson
belongs in `~/docs/learnings/`. That is a false negative, not a signal to
redirect the lesson: write the file and the index line by hand, in the same
format the tool would have produced.
