function nr
    # Wrapper around __nr_run: handles `--wait`, the non-interactive tmux
    # detach, and records the build's exit status in ~/.cache/nr/last.rc on
    # every exit path. The tmux worker runs this function with TMUX set, so the
    # status file is written by the run that actually builds.
    set -l _nr_wait no
    set -l _nr_args
    for _nr_arg in $argv
        if test "$_nr_arg" = --wait
            set _nr_wait yes
        else
            set -a _nr_args $_nr_arg
        end
    end
    command mkdir -p $HOME/.cache/nr
    set -l _nr_rc_file $HOME/.cache/nr/last.rc
    set -l _nr_run_id_file $HOME/.cache/nr/run.id
    # Run in the foreground when invoked interactively (output streams live
    # to the terminal). When invoked non-interactively (agents, scripts,
    # cron), re-exec inside a named tmux session so the full build output
    # survives and can be inspected afterwards.
    if not status is-interactive; and not set -q TMUX; and not set -q NR_TMUX_GUARD
        set -x NR_TMUX_GUARD 1
        set -l _nr_expected_id
        # An existing session means a run that has not finished. Reporting it as
        # "started" made a retried run look like it had done the work when it had
        # done nothing at all — the worst possible answer after an interruption.
        if tmux has-session -t nr-build 2>/dev/null
            if test "$_nr_wait" = no
                echo "nr: a run is already in the 'nr-build' session — not starting another" >&2
                echo "nr: peek with:    tmux capture-pane -e -t nr-build -p | tail -30" >&2
                echo "nr: if that session is a leftover: tmux kill-session -t nr-build" >&2
                return 1
            end
            echo "nr: waiting for the existing 'nr-build' session" >&2
            if test -f $_nr_run_id_file
                set _nr_expected_id (string trim < $_nr_run_id_file)
            end
        else
            # Pass the arguments through a NUL-separated file: the tmux command
            # stays a constant shell string, so spaces, quotes and an empty
            # argv survive without nesting another layer of shell quoting.
            if test (count $_nr_args) -gt 0
                printf '%s\0' $_nr_args >$HOME/.cache/nr/args
            else
                printf '' >$HOME/.cache/nr/args
            end
            # Tag this run with a fresh id and drop the previous result, so
            # --wait can tell a missing status (the worker never ran) from a
            # stale one left by an earlier run or a joined legacy session.
            set _nr_expected_id (printf '%s-%s-%s' (date +%s) $fish_pid (random))
            printf '%s\n' $_nr_expected_id >$_nr_run_id_file
            command rm -f $_nr_rc_file
            set -l _nr_worker "env NR_RUN_ID=$_nr_expected_id fish -c 'nr (string split0 < ~/.cache/nr/args)'"
            if not tmux new-session -d -s nr-build "$_nr_worker"
                echo "nr: could not start the tmux session 'nr-build'" >&2
                return 1
            end
            if test "$_nr_wait" = no
                echo "nr: started in tmux session 'nr-build'"
                echo "nr: attach with:  tmux attach -t nr-build"
                echo "nr: peek with:    tmux capture-pane -e -t nr-build -p | tail -30"
                echo "nr: result file:  $_nr_rc_file"
                return 0
            end
            echo "nr: waiting for tmux session 'nr-build'"
        end
        if test "$_nr_wait" = yes
            while tmux has-session -t nr-build 2>/dev/null
                sleep 1
            end
            if test -z "$_nr_expected_id"
                echo "nr: tmux session 'nr-build' has no run id — cannot tell which run finished" >&2
                return 1
            end
            set -l _nr_result_file $HOME/.cache/nr/result.$_nr_expected_id
            if not test -f $_nr_result_file
                echo "nr: tmux session 'nr-build' ended without writing a result for this run — the run did not finish" >&2
                return 1
            end
            set -l _nr_rc (string trim < $_nr_result_file)
            if not string match -qr '^[0-9]+$' -- "$_nr_rc"
                echo "nr: invalid exit status in $_nr_result_file: '$_nr_rc'" >&2
                return 1
            end
            return $_nr_rc
        end
        return 0
    end
    # Do not let a failed run before the build starts inherit last.log from an
    # earlier run; __nr_run's `tee` recreates it as soon as the build begins.
    command rm -f $HOME/.cache/nr/last.log
    __nr_run $_nr_args
    set -l _nr_status $status
    if set -q NR_RUN_ID; and test -n "$NR_RUN_ID"
        printf '%s\n' $_nr_status >$HOME/.cache/nr/result.$NR_RUN_ID
        # Per-run result files are tiny but accumulate forever; keep the newest
        # 20 so --wait can still resolve a just-finished or joined run.
        set -l _nr_results (command ls -1t $HOME/.cache/nr/result.* 2>/dev/null)
        if test (count $_nr_results) -gt 20
            for _nr_old in $_nr_results[21..-1]
                command rm -f -- $_nr_old
            end
        end
        # Keep a log for failed runs too, not only the overwritten last.log.
        if test $_nr_status -ne 0; and test -s $HOME/.cache/nr/last.log
            set -l _nr_failed_log $HOME/.cache/nr/run.$NR_RUN_ID.log
            command cp $HOME/.cache/nr/last.log $_nr_failed_log
            echo "nr: build failed; log saved at $_nr_failed_log" >&2
            set -l _nr_logs (command ls -1t $HOME/.cache/nr/run.*.log 2>/dev/null)
            if test (count $_nr_logs) -gt 20
                for _nr_old in $_nr_logs[21..-1]
                    command rm -f -- $_nr_old
                end
            end
        end
    end
    printf '%s\n' $_nr_status >$_nr_rc_file
    return $_nr_status
end

function __nr_run
    # Resolve the dotfiles git dir by existence, the same way the `config` alias
    # in 10-aliases.fish does. `nr` must NOT go through that alias: an alias is
    # fixed when the shell starts, so a session older than a layout change keeps
    # pointing at the old path — and `nr --update`'s commit/push step would then
    # die with "fatal: not a git repository: ~/.local/share/dotfiles/".
    set -l _nr_git $HOME/.local/share/dotfiles
    if test -d $_nr_git/bare
        set _nr_git $_nr_git/bare
    else if not test -d $_nr_git
        set _nr_git $HOME/.config/dotfiles
    end
    # ---- guard both checkouts before building -------------------------------
    # Bring $HOME up to `main` (the apply step, done for you) unless it holds
    # local edits, and say when worktree/ (the edit tree) must not be committed
    # from. That logic is git plumbing with enough edge cases to deserve tests,
    # so it lives in bin/nr-guard; see bin/tests/nr-guard-test.sh. It also undoes
    # an interrupted --update's own half-written files before judging $HOME —
    # there rather than here, so it never depends on how old this function is.
    if test -x $HOME/bin/nr-guard
        if not $HOME/bin/nr-guard
            return 1
        end
    else if test -d $_nr_git
        # A $HOME that predates the script: run the committed copy from main.
        git --git-dir=$_nr_git --work-tree=$HOME show main:bin/nr-guard | bash
        if test $pipestatus[1] -ne 0
            return 1
        end
    end

    # (A) tee log: build output truncates last.log, switch output appends.
    command mkdir -p $HOME/.cache/nr
    set -l _nr_log $HOME/.cache/nr/last.log
    set -l _nr_old_system
    set -l _nr_new_system
    set -l _nr_update no
    set -l _nr_committed no
    set -l _nr_args
    set -l _nr_inputs
    set -l _nr_switch_ok 0
    set -l _nr_unpinned no
    # Unattended runs (tmux worker / agent / timer) lower the priority of the
    # update work and pin probes; an interactive run keeps them at full speed.
    # Use nice alone here, not taskpolicy: the background QoS throttle slows
    # whole-system Nix evals ~5x (nr-pins check 232s vs 48s), while nice -n 19
    # costs nothing measurable and still yields to foreground work. `env` is
    # the no-op prefix so the command is never empty.
    set -l _nr_nice env
    if not status is-interactive
        if command -q nice
            set _nr_nice nice -n 19
        end
    end
    # The speculative push gate always runs in the background, so it is always
    # niced (taskpolicy adds macOS background I/O throttle; nice lowers CPU).
    set -l _nr_check_nice env
    if command -q taskpolicy
        set _nr_check_nice taskpolicy -b -d throttle nice -n 19
    else if command -q nice
        set _nr_check_nice nice -n 19
    end
    set -l _nr_check_pid ""
    set -l _nr_check_dir ""
    set -l _nr_check_tree ""
    set -l _nr_check_log $HOME/.cache/nr/last-check.log
    set -l _nr_check_rcfile ""
    set -l _nr_cand_tree ""
    set -l _nr_head_tree ""
    if test "$_os" = darwin
        set _nr_old_system (command readlink -f /nix/var/nix/profiles/system 2>/dev/null)
    else
        set _nr_old_system (command readlink -f /run/current-system 2>/dev/null)
    end
    # Peel off nr-specific flags. --update and -U/--update-input are handled
    # here (update scripts + `nix flake update`); everything else is passed
    # through to darwin-rebuild / nixos-rebuild.
    set -l i 1
    while test $i -le (count $argv)
        switch "$argv[$i]"
            case --update
                set _nr_update yes
            case -U --update-input
                set -l _nr_input $argv[(math $i + 1)]
                if test -z "$_nr_input"
                    echo "nr: $argv[$i] requires an input name" >&2
                    return 1
                end
                set -a _nr_inputs $_nr_input
                set i (math $i + 1)
            case '*'
                set -a _nr_args $argv[$i]
        end
        set i (math $i + 1)
    end
    if test "$_nr_update" = yes
        # The update scripts touch independent pin files, so run them in
        # parallel (niced when unattended). Each writes to its own log, printed
        # in fixed order below; a failing script is named but does not stop the
        # others, matching the old sequential behavior.
        set -l _pwd $PWD
        cd $HOME/.config/nix
        set -l _nr_update_scripts pkgs/pi/update.sh pkgs/swival/update.sh
        if test "$_os" = darwin
            set -a _nr_update_scripts pkgs/rea/update.sh pkgs/xboxctl/update.sh modules/overlays/zen-browser/update.sh modules/overlays/opencode/update.sh modules/overlays/osaurus/update.sh modules/overlays/openfang/update.sh modules/overlays/ghostty/update.sh modules/overlays/orca-ade/update.sh modules/overlays/secretive/update.sh
        else
            set -a _nr_update_scripts pkgs/bedrock-server/update.sh pkgs/rsync-tmbackup/update.sh
        end
        set -l _nr_upd_dir (mktemp -d $HOME/.cache/nr/update.XXXXXX)
        set -l _nr_upd_pids
        set -l _nr_upd_logs
        set -l _nr_upd_rcs
        set -l _nr_upd_names
        for _nr_script in $_nr_update_scripts
            set -l _nr_key (string replace -a / _ -- $_nr_script)
            set -l _nr_log $_nr_upd_dir/$_nr_key.log
            set -l _nr_rc $_nr_upd_dir/$_nr_key.rc
            $_nr_nice sh -c 'bash "$1" >"$2" 2>&1; printf "%s\n" "$?" >"$3"' sh $_nr_script $_nr_log $_nr_rc &
            set -a _nr_upd_pids $last_pid
            set -a _nr_upd_logs $_nr_log
            set -a _nr_upd_rcs $_nr_rc
            set -a _nr_upd_names $_nr_script
        end
        for _nr_pid in $_nr_upd_pids
            wait $_nr_pid 2>/dev/null
        end
        for _nr_i in (seq 1 (count $_nr_upd_names))
            cat $_nr_upd_logs[$_nr_i]
            set -l _nr_rc (string trim < $_nr_upd_rcs[$_nr_i] 2>/dev/null)
            if test "$_nr_rc" != 0
                echo "nr: $_nr_upd_names[$_nr_i] FAILED (exit $_nr_rc)" >&2
            end
        end
        command rm -rf $_nr_upd_dir
        if test "$_os" = darwin
            alejandra pkgs/rea/default.nix pkgs/xboxctl/default.nix modules/overlays/opencode/default.nix modules/overlays/osaurus/default.nix modules/overlays/openfang/default.nix modules/overlays/ghostty/default.nix modules/overlays/orca-ade/default.nix modules/overlays/secretive/default.nix
        else
            alejandra pkgs/bedrock-server/default.nix pkgs/rsync-tmbackup/default.nix
        end
        cd $_pwd
    end
    # Refresh flake inputs as the invoking user (never as root, so flake.lock
    # stays owned by scott), then switch with direct sudo/doas elevation.
    if test "$_nr_update" = yes; or set -q _nr_inputs[1]
        set -l _pwd $PWD
        cd $HOME/.config/nix
        if test "$_nr_update" = yes
            # Self-expiring flake input pins. `nr-pins` (.config/nix/nr-pins)
            # owns the registry .config/nix/flake-pins.json and renders the
            # delimited pin block in flake.nix from it.
            #   snapshot — remember the revs that build right now, so a failed
            #              update can pin the culprit back to the last rev that
            #              worked
            #   check    — probe each existing pin against its branch head and
            #              drop the ones whose blocker has cleared, so pins
            #              expire on their own
            # The other half — CREATING a pin when an update breaks the build —
            # runs in the retry loop below.
            $_nr_nice bash $HOME/.config/nix/nr-pins snapshot
            if test $status -ne 0
                echo "nr: WARNING — could not snapshot the current input revs;" >&2
                echo "    if this update breaks the build, the culprit cannot be pinned back." >&2
            end
            $_nr_nice bash $HOME/.config/nix/nr-pins check
            if test $status -eq 2
                set _nr_unpinned yes
            end
            $_nr_nice nix flake update
        else
            $_nr_nice nix flake update $_nr_inputs
        end
        cd $_pwd
    end
    # Speculatively run the push gate in the background while `nh` builds: the
    # update tree is final once `nix flake update` has run (unless a failed build
    # later reverts a pin), and a check that fails is discovered at the same
    # elapsed time as running it at push time. The check runs niced and writes
    # its output to ~/.cache/nr/last-check.log; after the switch the committed
    # tree is compared with the checked tree before reusing the verdict.
    if test "$_nr_update" = yes
        set -l _nr_branch (git --git-dir=$_nr_git --work-tree=$HOME symbolic-ref --quiet --short HEAD 2>/dev/null)
        if test -n "$_nr_branch"
            set -l _nr_tmp_index (mktemp)
            if test -n "$_nr_tmp_index"
                command rm -f $_nr_tmp_index
                set -l _nr_stage_ok 0
                if env GIT_INDEX_FILE=$_nr_tmp_index git --git-dir=$_nr_git --work-tree=$HOME read-tree HEAD >/dev/null 2>&1
                    set -l _nr_files (__nr_update_files $_nr_git)
                    if test (count $_nr_files) -eq 0
                        set _nr_stage_ok 1
                    else if env GIT_INDEX_FILE=$_nr_tmp_index git --git-dir=$_nr_git --work-tree=$HOME add $_nr_files >/dev/null 2>&1
                        set _nr_stage_ok 1
                    end
                end
                if test $_nr_stage_ok -eq 1
                    set _nr_cand_tree (env GIT_INDEX_FILE=$_nr_tmp_index git --git-dir=$_nr_git --work-tree=$HOME write-tree 2>/dev/null)
                    set _nr_head_tree (git --git-dir=$_nr_git --work-tree=$HOME rev-parse 'HEAD^{tree}' 2>/dev/null)
                    set -l _nr_ahead_now 1
                    if git --git-dir=$_nr_git --work-tree=$HOME rev-parse --verify -q origin/main >/dev/null 2>&1
                        set _nr_ahead_now (git --git-dir=$_nr_git --work-tree=$HOME rev-list --count origin/main..HEAD 2>/dev/null)
                        test -n "$_nr_ahead_now"; or set _nr_ahead_now 1
                    end
                    if test -n "$_nr_cand_tree"
                        if test "$_nr_cand_tree" != "$_nr_head_tree"; or test "$_nr_ahead_now" != 0
                            # Same split as the pre-push hook / bin/push-both.
                            set -l _nr_run_nix 0
                            if test "$_nr_cand_tree" != "$_nr_head_tree"
                                set _nr_run_nix 1
                            else
                                for _nr_remote in origin sophrosyne
                                    set -l _nr_ref refs/remotes/$_nr_remote/$_nr_branch
                                    if not git --git-dir=$_nr_git --work-tree=$HOME rev-parse --verify -q $_nr_ref >/dev/null 2>&1
                                        set _nr_run_nix 1
                                    else
                                        set -l _nr_changed (git --git-dir=$_nr_git --work-tree=$HOME diff --name-only $_nr_ref HEAD 2>/dev/null)
                                        if test (count $_nr_changed) -gt 0; and string match -q '.config/nix/*' -- $_nr_changed
                                            set _nr_run_nix 1
                                        end
                                    end
                                end
                            end
                            set -l _nr_new_check_dir (mktemp -d $HOME/.cache/nr/check.XXXXXX)
                            if test -n "$_nr_new_check_dir"
                                git --git-dir=$_nr_git --work-tree=$HOME archive $_nr_cand_tree 2>/dev/null | tar -x -C $_nr_new_check_dir 2>/dev/null
                                set -l _nr_arc_status $pipestatus
                                if test $_nr_arc_status[1] -eq 0; and test $_nr_arc_status[2] -eq 0; and test -x $_nr_new_check_dir/bin/check
                                    set _nr_check_dir $_nr_new_check_dir
                                    set _nr_check_tree $_nr_cand_tree
                                    set -l _nr_check_flags
                                    if test $_nr_run_nix -eq 0
                                        set _nr_check_flags --skip-nix
                                    end
                                    command rm -f $_nr_check_log
                                    set _nr_check_rcfile $_nr_check_dir/rc
                                    printf '%s\n' '#!/bin/sh' 'NR_CHECK_BACKGROUND=1 "$@" >"$NR_CHECK_LOG" 2>&1' 'printf "%s\n" "$?" >"$NR_CHECK_RC"' >$_nr_check_dir/run-check.sh
                                    env NR_CHECK_LOG=$_nr_check_log NR_CHECK_RC=$_nr_check_rcfile $_nr_check_nice sh $_nr_check_dir/run-check.sh bash $_nr_check_dir/bin/check $_nr_check_flags &
                                    set _nr_check_pid $last_pid
                                    echo "nr: bin/check started in the background on the candidate tree (log: $_nr_check_log)"
                                else
                                    command rm -rf $_nr_new_check_dir
                                end
                            end
                        end
                    end
                    command rm -f $_nr_tmp_index
                else
                    command rm -f $_nr_tmp_index
                end
            end
        end
    end
    # NOTE: a build failure during --update is triaged automatically (see the
    # retry loop below). Two things get undone without asking:
    #   - a flake input whose branch head would force a from-source build
    #     (`nr-pins` pins it back to the snapshot rev), and
    #   - a prebuilt-overlay bump whose package is the failing derivation
    #     (`nr-pins` restores that overlay directory from git — the last
    #     committed pin).
    # Anything else — our own modules, a stale FOD hash, an eval error — is left
    # alone: fix it by hand.
    # Split build from activation, each as its least-privileged user:
    #   1. `nh build` — full nh/nix-output-monitor output (pretty bars,
    #      eval/build) running as scott. NEVER as root: build hooks and
    #      provider flags would all run privileged.
    #   2. exact-path sudo/doas switch — same cached build, only the
    #      profile-set + activation step elevates. Matches the scoped
    #      NOPASSWD/noPass rules (nh can't be scoped safely: it wraps
    #      elevated commands in `sudo env … <cmd>`).
    # `darwin-rebuild`/`nixos-rebuild` re-use nh's cached build, so the
    # switch phase is near-instant.
    set -l _nr_pinned no
    set -l _nr_reverted no
    set -l _nr_verify_failed no
    set -l _nr_attempt 0
    set -l _nr_build_ok 1
    set -l _nr_skipped_build 0
    # If an update produced no changes at all and this exact HEAD was already
    # built and switched to the current system, there is nothing to rebuild.
    if test "$_nr_update" = yes; and test (count $_nr_args) -eq 0; and test (count $_nr_inputs) -eq 0
        if test -n "$_nr_cand_tree"; and test "$_nr_cand_tree" = "$_nr_head_tree"
            if test -z (git --git-dir=$_nr_git --work-tree=$HOME status --porcelain --untracked-files=all -- .config/nix 2>/dev/null)
                set -l _nr_stamp_file $HOME/.cache/nr/last-built
                if test -f $_nr_stamp_file
                    set -l _nr_stamp (string split \n -- (string trim < $_nr_stamp_file))
                    set -l _nr_cur_system
                    if test "$_os" = darwin
                        set _nr_cur_system (command readlink -f /nix/var/nix/profiles/system 2>/dev/null)
                    else
                        set _nr_cur_system (command readlink -f /run/current-system 2>/dev/null)
                    end
                    set -l _nr_head_sha (git --git-dir=$_nr_git --work-tree=$HOME rev-parse HEAD 2>/dev/null)
                    if test (count $_nr_stamp) -ge 2; and test -n "$_nr_cur_system"; and test "$_nr_stamp[1]" = "$_nr_head_sha"; and test "$_nr_stamp[2]" = "$_nr_cur_system"
                        set _nr_skipped_build 1
                    end
                end
            end
        end
    end
    if test $_nr_skipped_build -eq 1
        set -l _nr_skip_msg "nr: already built "(git --git-dir=$_nr_git --work-tree=$HOME rev-parse --short HEAD 2>/dev/null)"; skipping build and switch"
        printf '%s\n' $_nr_skip_msg | tee $_nr_log
        set _nr_build_ok 0
        set _nr_switch_ok 0
    else
        while true
            set _nr_attempt (math $_nr_attempt + 1)
            if test "$_os" = darwin
                nh darwin build $HOME/.config/nix $_nr_args 2>&1 | tee $_nr_log
                set _nr_build_ok $pipestatus[1]
            else
                nh os build $HOME/.config/nix $_nr_args 2>&1 | tee $_nr_log
                set _nr_build_ok $pipestatus[1]
            end
            if test $_nr_build_ok -eq 0
                # The build succeeded. Smoke-test the prebuilt packages it produced
                # before switching to them: a release can build and still be broken
                # (won't start, wrong payload, broken code signature, a config the
                # new binary rejects). `nr-pins verify` runs each overlay's optional
                # verify.sh against the freshly built store path and, on failure,
                # reverts that bump the same way diagnose undoes a failed build — so
                # exit 3 means "rebuild with the last-good pin".
                #
                # The new system path comes from nh's own output (`>>> /nix/store/…`)
                # in the log we already tee. A no-change build prints no such line,
                # and then there is nothing new to verify.
                set -l _nr_sys (grep -oE '/nix/store/[a-z0-9]{32}-(darwin|nixos)-system[0-9A-Za-z._-]*' $_nr_log 2>/dev/null | tail -1)
                if test -n "$_nr_sys"
                    bash $HOME/.config/nix/nr-pins verify $_nr_sys
                    set -l _nr_verify $status
                    if test $_nr_verify -eq 3
                        set _nr_reverted yes
                        echo "nr: a package failed its smoke test — rolled back to its last-good pin, rebuilding"
                        # The tree changed, so the speculative check is stale.
                        if test -n "$_nr_check_pid"
                            __nr_kill_tree $_nr_check_pid
                            wait $_nr_check_pid 2>/dev/null
                            set _nr_check_pid ""
                        end
                        if test -n "$_nr_check_dir"; and test -d "$_nr_check_dir"
                            command rm -rf "$_nr_check_dir"
                            set _nr_check_dir ""
                            set _nr_check_tree ""
                        end
                        continue
                    else if test $_nr_verify -ne 0
                        echo "nr: a package failed its smoke test and could not be rolled back; not switching" >&2
                        set _nr_verify_failed yes
                        set _nr_build_ok 1
                        break
                    end
                end
                break
            end
            # The build failed. If this run updated the inputs, ask nr-pins whether
            # the failure is a regression it can undo: it reads the failing
            # derivation out of the log and either
            #   - restores a prebuilt-overlay directory whose just-bumped package is
            #     the failing derivation (git checkout of the last committed pin), or
            #   - for each nixpkgs-family input that moved, probes whether that
            #     input's branch head would have to BUILD the failing package from
            #     source; if so it pins the input back to the snapshot rev (the last
            #     rev that worked).
            # Either way we rebuild. A failure that neither explains — i.e. our own
            # code — is never touched. Bounded, so an undo that does not actually
            # help cannot loop forever.
            if test "$_nr_update" = yes; and test $_nr_attempt -lt 3
                bash $HOME/.config/nix/nr-pins diagnose $_nr_log
                set -l _nr_diag $status
                # 2 = an input was pinned (registry + flake.nix changed);
                # 3 = an overlay bump was reverted (working tree restored, no
                #     registry change). Both mean "rebuild"; the commit message
                #     below has to say which actually happened.
                if test $_nr_diag -eq 2 -o $_nr_diag -eq 3
                    if test $_nr_diag -eq 3
                        set _nr_reverted yes
                    else
                        set _nr_pinned yes
                    end
                    echo "nr: rolled a dependency back to its last-good pin — rebuilding"
                    # The tree changed, so the speculative check is stale.
                    if test -n "$_nr_check_pid"
                        __nr_kill_tree $_nr_check_pid
                        wait $_nr_check_pid 2>/dev/null
                        set _nr_check_pid ""
                    end
                    if test -n "$_nr_check_dir"; and test -d "$_nr_check_dir"
                        command rm -rf "$_nr_check_dir"
                        set _nr_check_dir ""
                        set _nr_check_tree ""
                    end
                    continue
                end
            end
            break
        end
        if test $_nr_build_ok -eq 0
            if test "$_os" = darwin
                sudo /run/current-system/sw/bin/darwin-rebuild switch --flake $HOME/.config/nix $_nr_args 2>&1 | tee -a $_nr_log
                set _nr_switch_ok $pipestatus[1]
            else
                doas /run/current-system/sw/bin/nixos-rebuild switch --flake $HOME/.config/nix $_nr_args 2>&1 | tee -a $_nr_log
                set _nr_switch_ok $pipestatus[1]
            end
        else
            # Build failed — treat as a failed switch (skips commit/push)
            set _nr_switch_ok 1
        end
    end
    if test "$_nr_update" = yes; and test "$_nr_switch_ok" -eq 0
        # Commit the version bumps the update scripts + nh generated, then push.
        # Deliberately staged in the APPLY tree: $HOME is both $_nr_git's work
        # tree and the tree the update scripts wrote and `nh` just
        # verified, so this commits what was built and verified — never whatever
        # happens to be checked out for editing in ~/.local/share/dotfiles/worktree.
        # Every call below spells out --git-dir/--work-tree from $_nr_git rather
        # than using the `config` alias: the alias is frozen when the shell
        # starts, so a session older than a git-dir move would aim these at the
        # old path ("fatal: not a git repository").
        # Paths stay $HOME-absolute so the block is cwd-independent (--work-tree
        # does not scope pathspecs, and a path outside the work tree is refused).
        # The pin registry and the pin engine ride along, so a pin that nr-pins
        # added or dropped this run is committed and pushed with the bump.
        # Guarded: `git add` fails the whole pathspec list if one path is
        # missing (e.g. a machine whose work tree predates the file).
        #
        # Reset the index FIRST: `bare/index` is $HOME's index, and it goes
        # stale the moment a commit lands in the EDIT worktree — it keeps
        # describing the tree $HOME last received, not HEAD. Committing it then
        # records every file that commit added as a DELETION, which is how
        # a0a80e4 silently reverted a whole commit (docs/learnings/
        # 2026-11-14-nr-update-commits-the-apply-index.md). --mixed (the
        # default) touches no files, only the index, so the tree `nh` just
        # built and verified is untouched — and the `diff --quiet` probe below
        # then asks the right question ("did this run change flake.nix?")
        # instead of comparing against a stale index.
        git --git-dir=$_nr_git --work-tree=$HOME reset -q
        # The set of files this update owns comes from bin/nr-update-recover, the
        # same list it resets at the start of an --update, so what gets committed
        # and what gets discarded cannot drift apart. It also fixes a standing
        # hole: pkgs/swival/sources.nix is regenerated by update.sh but was never
        # listed here, so every swival bump left $HOME dirty and the next `nr`
        # refused to apply main. Fall back to the committed copy, like nr-guard
        # does, for a $HOME that predates the script.
        set -l _nr_files (__nr_update_files $_nr_git)
        if test (count $_nr_files) -gt 0
            git --git-dir=$_nr_git --work-tree=$HOME add $_nr_files
        end
        if git --git-dir=$_nr_git --work-tree=$HOME diff --cached --quiet
            echo "nr: no dependency bumps to commit"
        else
            set _nr_committed yes
            set -l _nr_msg "nr --update: bump nightly dependency versions"
            if test "$_nr_pinned" = yes
                set _nr_msg "nr --update: pin a nixpkgs input to its last-good rev + bump nightly dependency versions"
            else if test "$_nr_unpinned" = yes
                set _nr_msg "nr --update: drop temporary nixpkgs pin(s) + bump nightly dependency versions"
            else if test "$_nr_reverted" = yes
                set _nr_msg "nr --update: keep the last-good pin for a bad dependency bump + bump nightly dependency versions"
            end
            git --git-dir=$_nr_git --work-tree=$HOME commit -m "$_nr_msg"
        end
        # Push whatever the branch holds, not just what this run committed. An
        # interrupted run — or a push whose TouchID prompt went unanswered —
        # leaves the bump committed and unpushed, and the old shape skipped the
        # push whenever there was nothing NEW to commit, so that commit stayed
        # unpushed forever. Keyed on being ahead, so a re-run finishes the job.
        set -l _nr_ahead 1
        if git --git-dir=$_nr_git --work-tree=$HOME rev-parse --verify -q origin/main >/dev/null 2>&1
            set _nr_ahead (git --git-dir=$_nr_git --work-tree=$HOME rev-list --count origin/main..HEAD 2>/dev/null)
            test -n "$_nr_ahead"; or set _nr_ahead 1
        end
        set -l _nr_push_log $HOME/.cache/nr/last-push.log
        if test "$_nr_ahead" != 0
            set -l _nr_head_tree (git --git-dir=$_nr_git --work-tree=$HOME rev-parse 'HEAD^{tree}' 2>/dev/null)
            set -l _nr_check_ok 1
            if test -n "$_nr_check_pid"; and test "$_nr_check_tree" = "$_nr_head_tree"
                if kill -0 $_nr_check_pid 2>/dev/null
                    echo "nr: waiting for the background check to finish..."
                end
                wait $_nr_check_pid 2>/dev/null
                set _nr_check_pid ""
                set -l _nr_rc (string trim < $_nr_check_rcfile 2>/dev/null)
                if test "$_nr_rc" = 0
                    echo "nr: background check passed"
                else
                    set _nr_check_ok 0
                    echo "nr: background check FAILED — push aborted." >&2
                    if test -s $_nr_check_log
                        tail -n 40 $_nr_check_log >&2
                    end
                    echo "nr: full check output saved at $_nr_check_log" >&2
                end
                if test -n "$_nr_check_dir"; and test -d "$_nr_check_dir"
                    command rm -rf "$_nr_check_dir"
                    set _nr_check_dir ""
                end
            else
                # Tree changed (revert/pin) or the check never started: stop the
                # stale job and run the gate synchronously on the committed tree.
                if test -n "$_nr_check_pid"
                    __nr_kill_tree $_nr_check_pid
                    wait $_nr_check_pid 2>/dev/null
                    set _nr_check_pid ""
                end
                if test -n "$_nr_check_dir"; and test -d "$_nr_check_dir"
                    command rm -rf "$_nr_check_dir"
                    set _nr_check_dir ""
                end
                set -l _nr_fb_dir (mktemp -d $HOME/.cache/nr/check.XXXXXX)
                set -l _nr_fb_ok 0
                if test -n "$_nr_fb_dir"
                    git --git-dir=$_nr_git --work-tree=$HOME archive HEAD 2>/dev/null | tar -x -C $_nr_fb_dir 2>/dev/null
                    set -l _nr_fb_arc $pipestatus
                    if test $_nr_fb_arc[1] -eq 0; and test $_nr_fb_arc[2] -eq 0; and test -x $_nr_fb_dir/bin/check
                        echo "nr: running bin/check on the committed tree..."
                        command rm -f $_nr_check_log
                        bash $_nr_fb_dir/bin/check 2>&1 | command tee $_nr_check_log
                        set _nr_fb_ok $pipestatus[1]
                    end
                    command rm -rf "$_nr_fb_dir"
                end
                if test $_nr_fb_ok -ne 0
                    set _nr_check_ok 0
                    echo "nr: check FAILED — push aborted." >&2
                    echo "nr: full check output saved at $_nr_check_log" >&2
                end
            end
            if test $_nr_check_ok -eq 1
                set -l _nr_branch (git --git-dir=$_nr_git --work-tree=$HOME symbolic-ref --quiet --short HEAD 2>/dev/null)
                set -l _nr_head_sha (git --git-dir=$_nr_git --work-tree=$HOME rev-parse HEAD 2>/dev/null)
                command rm -f $_nr_push_log
                if test -n "$_nr_branch"
                    # The gate above ran on this exact tree, so push both remotes
                    # with --no-verify and verify each remote-tracking ref like
                    # bin/push-both does. Never force-push.
                    for _nr_remote in origin sophrosyne
                        if test "$_nr_remote" = sophrosyne; and test "$_os" != darwin
                            continue
                        end
                        git --git-dir=$_nr_git --work-tree=$HOME push --no-verify $_nr_remote $_nr_branch 2>&1 | command tee -a $_nr_push_log
                        set -l _nr_push_ok $pipestatus[1]
                        if test $_nr_push_ok -ne 0
                            echo "nr: push to $_nr_remote FAILED — the bump is committed but not pushed; re-run nr" >&2
                            echo "nr: push output saved at $_nr_push_log" >&2
                        end
                    end
                    for _nr_remote in origin sophrosyne
                        if test "$_nr_remote" = sophrosyne; and test "$_os" != darwin
                            continue
                        end
                        set -l _nr_ref refs/remotes/$_nr_remote/$_nr_branch
                        set -l _nr_got (git --git-dir=$_nr_git --work-tree=$HOME rev-parse --verify -q $_nr_ref 2>/dev/null)
                        if test "$_nr_got" != "$_nr_head_sha"
                            printf 'nr: %s/%s is at %s, expected %s\n' "$_nr_remote" "$_nr_branch" "$_nr_got" "$_nr_head_sha" >&2
                            echo "nr: push output saved at $_nr_push_log" >&2
                        end
                    end
                else
                    echo "nr: push skipped — detached HEAD has no branch to push" >&2
                end
            end
        else
            # Nothing to push: no need to keep the speculative check running.
            if test -n "$_nr_check_pid"
                __nr_kill_tree $_nr_check_pid
                wait $_nr_check_pid 2>/dev/null
                set _nr_check_pid ""
            end
            if test -n "$_nr_check_dir"; and test -d "$_nr_check_dir"
                command rm -rf "$_nr_check_dir"
                set _nr_check_dir ""
            end
        end
        # The commit above moved main from $HOME, which leaves worktree/'s index
        # describing the previous main: git there reports the bump as staged
        # reverts of flake.lock & co. nr-guard already syncs that shape, but at
        # the START of a run, so an --update that commits left a fresh one behind
        # every time and `git status` in the edit tree read as uncommitted work.
        # Sync it now, where it was created, through the guard's own predicate so
        # a tree holding real edits is still left alone. Runs on a failed push
        # too: main moved either way.
        if test "$_nr_committed" = yes; and test -x $HOME/bin/nr-guard
            $HOME/bin/nr-guard --edit-tree-only
        end
    else if test "$_nr_update" = yes
        if test "$_nr_verify_failed" = yes
            echo "nr: a package failed its smoke test; skipping commit and push"
            echo "nr: working tree has uncommitted bumps — fix or revert that package, then re-run nr"
        else
            echo "nr: nh switch failed (exit $_nr_switch_ok); skipping commit and push"
            echo "nr: working tree has uncommitted bumps — fix the build, then re-run nr"
        end
    end
    # Remember the HEAD and system generation this run left active, so a later
    # `nr --update` that produces no diff can skip the build and switch.
    if test "$_nr_switch_ok" -eq 0
        set -l _nr_now_system
        if test "$_os" = darwin
            set _nr_now_system (command readlink -f /nix/var/nix/profiles/system 2>/dev/null)
        else
            set _nr_now_system (command readlink -f /run/current-system 2>/dev/null)
        end
        set -l _nr_now_head (git --git-dir=$_nr_git --work-tree=$HOME rev-parse HEAD 2>/dev/null)
        set -l _nr_dirty (git --git-dir=$_nr_git --work-tree=$HOME status --porcelain --untracked-files=all -- .config/nix 2>/dev/null)
        if test -n "$_nr_now_system"; and test -n "$_nr_now_head"; and test (count $_nr_dirty) -eq 0
            set -l _nr_stamp_tmp $HOME/.cache/nr/last-built.tmp
            printf '%s\n%s\n' "$_nr_now_head" "$_nr_now_system" >$_nr_stamp_tmp && command mv -f $_nr_stamp_tmp $HOME/.cache/nr/last-built
        end
    end
    # A photo-export rebuild changes the app's code signature, and macOS keys
    # the Photos (TCC) grant to the app's designated requirement — so a rebuild
    # can silently cost the nightly photo backup its access, discovered only
    # when the 30h login monitor fires (2026-11-18). Check now, while the
    # machine is attended. Never fatal: the check only reports.
    if test "$_os" = darwin; and test "$_nr_switch_ok" -eq 0
        if test -x $HOME/bin/photo-export-grant-check
            $HOME/bin/photo-export-grant-check
        end
    end
    if test "$_os" = darwin
        set _nr_new_system (command readlink -f /nix/var/nix/profiles/system 2>/dev/null)
    else
        set _nr_new_system (command readlink -f /run/current-system 2>/dev/null)
    end
    if test "$_nr_old_system" != "$_nr_new_system"; and command --query what-changed
        what-changed "$_nr_old_system" "$_nr_new_system"
    end
    # A failed build/switch never reaches the push block above; make sure a
    # speculative check is not left running in the background.
    if test -n "$_nr_check_pid"
        __nr_kill_tree $_nr_check_pid
        wait $_nr_check_pid 2>/dev/null
        set _nr_check_pid ""
    end
    if test -n "$_nr_check_dir"; and test -d "$_nr_check_dir"
        command rm -rf "$_nr_check_dir"
        set _nr_check_dir ""
    end
    # Report the switch, not the last thing printed. Without this the function's
    # exit status is that of the `if` block above, and an unmatched `if` returns
    # 0 — so a failed build exited 0 while nh had just printed "Exited after 1
    # build failures". Observed 2026-12-03: a llama-cpp checkPhase failure left a
    # tmux sentinel reading `NR_DONE rc=0`, which is the worst possible answer
    # after a 48-minute build (see docs/learnings/2026-12-03-nr-exits-zero-on-a-
    # failed-build.md). The build/switch status is already collected above
    # (_nr_switch_ok = 0 on success, non-zero on a failed build or switch), so
    # this only makes the existing answer visible to callers.
    return $_nr_switch_ok
end

function __nr_update_files
    # Print the update-owned paths (absolute, existing) that nr commits and
    # resets, including the nr-pins engine itself when it changed.
    set -l _nr_git $argv[1]
    set -l _nr_files
    if test -x $HOME/bin/nr-update-recover
        set _nr_files ($HOME/bin/nr-update-recover --paths)
    else
        set _nr_files (git --git-dir=$_nr_git --work-tree=$HOME show main:bin/nr-update-recover 2>/dev/null | bash -s -- --paths)
    end
    for _nr_f in $HOME/.config/nix/nr-pins
        if test -e $_nr_f
            set -a _nr_files $_nr_f
        end
    end
    if test (count $_nr_files) -gt 0
        printf '%s\n' $_nr_files
    end
end

function __nr_kill_tree
    # Recursively terminate a background process tree (best effort). Used to
    # abandon a speculative bin/check when a rebuild reverts the tree it checks.
    set -l _nr_pid $argv[1]
    if test -z "$_nr_pid"
        return 0
    end
    if command -q pgrep
        for _nr_child in (command pgrep -P $_nr_pid 2>/dev/null)
            __nr_kill_tree $_nr_child
        end
    end
    command kill -TERM $_nr_pid 2>/dev/null
end
