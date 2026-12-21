"""mem — one memory store for every agent harness (pi, omp, opencode, hermes, osaurus).

The store is files, so it is already harness-neutral; this CLI is the neutral
*interface* to it, so a lesson captured by one harness is readable, promotable
and recallable from any other:

  ~/.local/share/agents/memory/inbox.md   one inbox; every harness appends (flock'd)
  <repo>/docs/learnings/        one entry per domain lesson, indexed
  ~/DECISIONS.md                settled choices and their rationale
  agent-skills/memory/SKILL.md  the policy: when to capture, how to distill

Subcommands:
  mem learn <slug> --title T --symptom S --cause C --fix F [--repo DIR] [--allow-secret]
  mem inbox add <kind> <text> [--harness H --session S] [--allow-secret]
  mem inbox show
  mem distill [--json] [--stale-days N] [--no-check]
  mem recall <query> [--days N] [--limit N] [--tokens N] [--source pi|omp|opencode|hermes]
  mem prior <failure text> [--json]  what the archive knows: the fix, and who hit it before
  mem query [SQL] [--limit N]     read-only SQL over the archive index; no SQL prints the schema
  mem recheck [--json] [--notify] [--no-save]   is the archive used? per-harness, saved per run
  mem hot [--refresh] [--json]    the questions asked in more than one session, with archive anchors
  mem graph [--json]      the provenance graph: nodes, evidence edges and audit gaps
  mem trace <target> [--json]  the evidence chain around a memory, both directions
  mem thread <cmd>        curated threads: save, list, show, link, unlink, remove
  mem index [--days N] [--docs-only] [--rebuild]
  mem show session://<harness>/<id>[#turn-N]
  mem decisions
  mem completions fish|bash
  mem help

`recall` ranks through the archive index (FTS5 over turn text and session
summaries); `query` answers what text search cannot — which sessions touched a
path, where a command failed — and `show` opens the verbatim turn behind either.

Capture refuses text that looks like a credential: the inbox is plain text in a
public repo. Pass --allow-secret only when the value is a pattern, not a key.

Exit codes: 0 ok · 1 nothing to do / refused · 2 usage error.
"""

from __future__ import annotations

import argparse
import re
import sqlite3
import sys

from .brief import cmd_brief
from .core import (
    ARCHIVE_DB,
    EMBED_JOBS,
    INDEX_DAYS,
    NIGHTLY_HARNESSES,
    PRINCIPLES,
    SEMANTIC_MIN_SCORE,
    SNIPPET_CHARS,
    STORE_REMOTE,
    learnings_root,
)
from .distill import DISTILL_STALE_DAYS, cmd_distill
from .doctor import cmd_doctor
from .graph import _GRAPH_EDGE_KINDS, _thread_load_all, cmd_graph, cmd_thread, cmd_trace
from .hot import cmd_hot, cmd_query
from .inbox import cmd_inbox_add, cmd_inbox_show
from .ingest import cmd_ingest
from .learn import cmd_decisions, cmd_learn
from .mcp import cmd_mcp
from .nightly import cmd_catchup, cmd_nightly, cmd_store_commit
from .principles import cmd_principles, principle_sections
from .query import SESSION_SHOW_TURNS, show_anchor
from .recall import cmd_prior, cmd_recall
from .recheck import cmd_recheck
from .semantic import cmd_index, cmd_reextract_edges
from .summarize import cmd_summarize
from .why import cmd_backfill_evidence, cmd_why


HELP_PAGE = """\
mem — one memory store for every agent harness (pi, omp, opencode, hermes, osaurus)

usage: mem <command> [args]          mem <command> --help          man mem

The store is files, so every harness reads the same ones; this CLI is the
neutral interface to them. Ask the past before asking the user: a search costs
milliseconds, and the answer is already written down.

  inbox      ~/.local/share/agents/memory/inbox.md   conduct: what a tool or the user taught
  learnings  <repo>/docs/learnings/                  domain facts, one per file
  decisions  ~/DECISIONS.md                          settled choices and why
  archive    ~/.local/share/agents/raw/              every session, immutable
  index      ~/.local/share/agents/index/            FTS5 + vectors over the docs and the archive

Ask — the closed loop; a new question starts here
  recall <words>       docs and every past session; --mode hybrid fuses both
                       --days N  --source all|archive|docs|pi|…  --json
  query "<SQL>"        read-only SQL over the archive: turns, edges, scent, docs
                       no SQL prints the schema
  show <anchor>        one turn, verbatim: session://omp/<id>#turn-3
  why <slug|anchor>    the evidence behind a learning, or who used an anchor
  prior <failure>      what the archive knows about this failure (the hooks call it)
  hot                  the questions asked in more than one session, with their anchors
  recheck              is the archive actually used? per harness, saved per run
  graph [--json]       provenance graph: nodes, evidence edges, and audit gaps
  trace <target>       the evidence chain around a memory, in both directions
  thread <cmd>         curated threads: save, list, show, link, unlink, remove

Capture — at the moment it is learned
  learn <slug> --title … --symptom … --cause … --fix … [--repo DIR]
                       one docs/learnings entry, indexed immediately
  inbox add <kind> …   one conduct line; the hooks do this for you
  inbox show           print the inbox
  distill              audit the inbox; promote to learnings/ or DECISIONS.md
  decisions            print ~/DECISIONS.md

Keep it fresh — local first, network last
  index                archive.db + scent FTS + vectors, incremental
                       --days N  --docs-only  --rebuild  --dry-run
  reextract-edges      rebuild edges.jsonl from the log after an extractor change
  ingest [harness]     pull new sessions from the harness stores
  nightly | catchup    the scheduled pass: ingest, summarize, index, distill, commit
  summarize            session summaries (network, budgeted)
  principles           cluster summaries into principle proposals
  backfill-evidence    add Evidence anchors to learnings entries

Operate
  brief [--json]       the block a session starts with
  doctor               budget, skills, and reference audit
  store-commit         commit the curated store; --push also pushes
  mcp                  serve the store over MCP on stdio
  completions fish|bash  shell completion, generated from this parser

Examples
  mem recall "flock across processes" --days 90 --mode hybrid
  mem query "select session, ts, dst from edges where kind='error' and dst like '%EACCES%'"
  mem show session://omp/01a2…-…#turn-7
  mem learn nr-stale-home --repo ~/src/foo --title "…" --symptom "…" --cause "…" --fix "…"

Environment
  MEMORY_RAW      archive root        (default ~/.local/share/agents/raw)
  MEM_INDEX_DIR   index directory     (default ~/.local/share/agents/index)
  MEM_DOCS        curated docs root   (fixture override; pair with MEM_INDEX_DIR)
  MEM_EMBED_CMD   local embedder      (otherwise MEM_EMBED_KEY_FILE, a key file)
  MEM_BIN         what the hooks call (default: mem)

Exit status: 0 ok · 1 nothing found or refused · 2 usage or a broken store
  A recall miss prints "nothing in the last Nd matching …" and still exits 0.

Capture refuses credential-shaped text; --allow-secret only when it is a pattern.
See also: man mem · skill://memory · docs/learnings/README.md
"""


#
# One parser, two shells. The command surface is generated from the argparse
# tree below rather than written out twice, so a flag added here is completable
# the moment it parses. `mem completions fish|bash` prints the script; the
# tracked copies under .config/ are exactly that output (bin/tests/mem-test.sh
# diffs them), and fish loads its copy from its completions dir. Slots whose
# values live in the store are filled at TAB time by the hidden
# `mem __complete <kind> [prefix]`.

_COMPLETE_HARNESSES = ("pi", "omp", "opencode", "hermes", "osaurus")


_COMPLETE_KINDS = ("bash", "correction", "learning", "note")


# (subcommand path, option or positional dest) -> __complete kind, for a value
# the parser cannot list itself.
_COMPLETE_SLOTS = {
    ("why", "target"): "why",
    ("trace", "target"): "why",
    ("thread", "save", "root"): "why",
    ("thread", "show", "id"): "thread",
    ("thread", "remove", "id"): "thread",
    ("thread", "link", "id"): "thread",
    ("thread", "link", "source"): "why",
    ("thread", "link", "target"): "why",
    ("thread", "unlink", "id"): "thread",
    ("show", "anchor"): "anchor",
    ("principles", "--mark"): "proposal-slug",
    ("principles", "--status"): "status",
    ("learn", "--evidence"): "anchor",
    ("inbox", "add", "kind"): "kind",
}


_COMPLETE_DIRS = {("learn", "--repo"), ("brief", "--cwd")}


_COMPLETE_FILES = {("principles", "--file"), ("principles", "--audit")}


def _subparsers(parser) -> dict:
    for action in parser._actions:
        if isinstance(action, argparse._SubParsersAction):
            return {name: p for name, p in action.choices.items() if not name.startswith("__")}
    return {}


def _iter_parsers(parser, path=()):
    yield path, parser
    for name, child in _subparsers(parser).items():
        yield from _iter_parsers(child, path + (name,))


def _subparser_helps(parser) -> dict:
    for action in parser._actions:
        if isinstance(action, argparse._SubParsersAction):
            return {a.dest: (a.help or "") for a in action._choices_actions}
    return {}


def _is_subparsers(action) -> bool:
    return isinstance(action, argparse._SubParsersAction)


def _opt_key(action) -> str:
    longs = [s for s in action.option_strings if s.startswith("--")]
    return longs[0] if longs else (action.option_strings[0] if action.option_strings else action.dest)


def _takes_value(action) -> bool:
    return action.nargs != 0


def _learning_slugs() -> list:
    root = learnings_root()
    if not root.is_dir():
        return []
    return sorted({p.stem for p in root.glob("*.md") if p.name != "README.md"})


def _proposal_slugs() -> list:
    files = sorted(PRINCIPLES.glob("proposed-*.md"))
    if not files:
        return []
    try:
        text = files[-1].read_text(errors="replace")
    except OSError:
        return []
    return [slug for slug, _ in principle_sections(text)]


def _anchor_candidates(prefix: str) -> list:
    """`session://` prefixes: harness names, then that harness's session ids.

    Nothing is offered until `session://` is typed — a bare `mem show <TAB>`
    listing every session would be noise, and the anchor grammar is the point.
    """
    if not prefix.startswith("session://"):
        return []
    rest = prefix[len("session://"):]
    if "/" not in rest:
        return [f"session://{h}" for h in _COMPLETE_HARNESSES
                if f"session://{h}".startswith(prefix)]
    harness, _, session = rest.partition("/")
    if harness not in _COMPLETE_HARNESSES or not ARCHIVE_DB.exists():
        return []
    try:
        con = sqlite3.connect(f"file:{ARCHIVE_DB}?mode=ro", uri=True)
        try:
            rows = con.execute(
                "select session from sessions where harness = ? and session like ? "
                "order by started desc limit 50",
                (harness, session + "%"),
            ).fetchall()
        finally:
            con.close()
    except sqlite3.Error:
        return []
    return [f"session://{harness}/{row[0]}" for row in rows]


def cmd_complete(args) -> int:
    kind, prefix = args.kind, args.prefix or ""
    if kind == "kind":
        candidates = list(_COMPLETE_KINDS)
    elif kind == "status":
        candidates = ["promoted:", "rejected:"]
    elif kind == "why":
        candidates = _learning_slugs() + _anchor_candidates(prefix)
    elif kind == "thread":
        candidates = [thread["id"] for thread in _thread_load_all()]
    elif kind == "anchor":
        candidates = _anchor_candidates(prefix)
    elif kind == "proposal-slug":
        candidates = _proposal_slugs()
    else:
        candidates = []
    for candidate in candidates:
        if candidate.startswith(prefix):
            print(candidate)
    return 0


def _fish_quote(text: str) -> str:
    return "'" + text.replace("\\", "\\\\").replace("'", "\\'") + "'"


def _fish_cond(text: str) -> str:
    # fish_indent (the repo's pre-commit hook) drops the quotes around a bare
    # word; emitting it unquoted keeps `mem completions fish` byte-identical
    # to the tracked, formatted file.
    return text if re.fullmatch(r"[A-Za-z0-9_.-]+", text) else _fish_quote(text)


def _fish_seen(path) -> str:
    if not path:
        return "__fish_use_subcommand"
    return "; and ".join(f"__fish_seen_subcommand_from {name}" for name in path)


def _fish_value(kind: str) -> str:
    # Single-quoted: the substitution must run when the user hits TAB, not
    # while this script is sourced.
    return f"'(mem __complete {kind} (commandline -ct))'"


def completions_fish(parser) -> str:
    lines = [
        "# fish completion for mem — generated by `mem completions fish`.",
        "# Do not edit: change bin/mem and regenerate (bin/tests/mem-test.sh checks).",
        # Counts completed positionals for the active path: option values are
        # skipped (they are not positionals), so `--harness pi` does not push
        # the positional index around. Needed because `__fish_is_nth_token`
        # counts every non-flag token.
        "function __mem_at_positional",
        "    set -l idx $argv[1]",
        "    set -l path $argv[2]",
        "    set -l value_opts $argv[3..-1]",
        "    set -l words (commandline -opc)",
        "    set -e words[1]",
        "    if test \"$words[1]\" = help",
        "        set -e words[1]",
        "    end",
        "    set -l want (string split -n ' ' -- $path)",
        "    set -l skip 0",
        "    set -l pos 0",
        "    for w in $words",
        "        if test \"$skip\" = 1",
        "            set skip 0",
        "            continue",
        "        end",
        "        if string match -qr '^-' -- $w",
        "            if contains -- $w $value_opts",
        "                set skip 1",
        "            end",
        "            continue",
        "        end",
        "        if test (count $want) -gt 0; and test \"$w\" = \"$want[1]\"",
        "            set -e want[1]",
        "            continue",
        "        end",
        "        set pos (math $pos + 1)",
        "    end",
        "    test $pos -eq $idx",
        "end",
        "complete -c mem -f",
        "complete -c mem -n __fish_use_subcommand -a help -d 'show help for a command'",
    ]
    value_opts_by_path: dict = {}
    for path, sub in _iter_parsers(parser):
        cond = _fish_seen(path)
        children = _subparsers(sub)
        local_value_opts = [opt for action in sub._actions
                            if action.option_strings and _takes_value(action)
                            for opt in action.option_strings]
        value_opts = value_opts_by_path.get(" ".join(path[:-1]), []) + local_value_opts
        value_opts_by_path[" ".join(path)] = value_opts
        pos_index = {}
        npos = 0
        for action in sub._actions:
            if _is_subparsers(action) or action.option_strings:
                continue
            pos_index[action.dest] = npos
            npos += 1
        if children:
            child_cond = cond + "; and not __fish_seen_subcommand_from " + " ".join(children) if path else cond
            helps = _subparser_helps(sub)
            for name, child in children.items():
                desc = helps.get(name, "")
                lines.append(f"complete -c mem -n {_fish_cond(child_cond)} "
                             f"-a {name} -d {_fish_quote(desc)}")
        for action in sub._actions:
            if _is_subparsers(action):
                continue
            if isinstance(action, argparse._HelpAction):
                lines.append(f"complete -c mem -n {_fish_cond(cond)} -s h -l help "
                             "-d 'show this help'")
                continue
            key = _opt_key(action)
            slot = _COMPLETE_SLOTS.get(path + (key,))
            if action.option_strings:
                parts = ["complete", "-c", "mem", "-n", _fish_cond(cond)]
                for opt in action.option_strings:
                    if opt.startswith("--"):
                        parts += ["-l", opt[2:]]
                    else:
                        parts += ["-s", opt[1:]]
                if _takes_value(action):
                    if action.choices:
                        parts += ["-x", "-a", _fish_quote(" ".join(action.choices))]
                    elif slot:
                        parts += ["-x", "-a", _fish_value(slot)]
                    elif path + (key,) in _COMPLETE_DIRS:
                        parts += ["-x", "-a", "'(__fish_complete_directories)'"]
                    elif path + (key,) in _COMPLETE_FILES:
                        parts += ["-r"]
                    else:
                        parts += ["-x"]
                if action.help:
                    parts += ["-d", _fish_quote(action.help)]
                lines.append(" ".join(parts))
            elif slot or action.choices:
                # Offer a positional only while that positional is the token
                # being edited: a completed one (trailing space) must not draw
                # its candidates again for the next argument. The helper skips
                # option values, which are not positionals.
                opts = " ".join(value_opts)
                gate = (f"__mem_at_positional {pos_index[action.dest]} "
                        f"{_fish_quote(' '.join(path))}")
                if opts:
                    gate += " " + opts
                pos_cond = cond + "; and " + gate
                if opts:
                    pos_cond += "; and not __fish_prev_arg_in " + opts
                if action.choices:
                    parts = ["complete", "-c", "mem", "-n", _fish_cond(pos_cond),
                             "-x", "-a", _fish_quote(" ".join(action.choices))]
                else:
                    parts = ["complete", "-c", "mem", "-n", _fish_cond(pos_cond),
                             "-x", "-a", _fish_value(slot)]
                lines.append(" ".join(parts))
    return "\n".join(lines) + "\n"


def completions_bash(parser) -> str:
    children: dict = {}
    options: dict = {}
    values: dict = {}
    positionals: dict = {}
    transitions = []
    value_options = []
    bare_values = []
    for path, sub in _iter_parsers(parser):
        key = " ".join(path)
        kids = _subparsers(sub)
        children[key] = list(kids)
        for name in kids:
            transitions.append((key, name, f"{key} {name}".strip()))
            if not key:
                # `mem help <command>` is special-cased in main(), so its
                # argument is a top-level command, not a positional.
                transitions.append(("help", name, name))
        opts = []
        for action in sub._actions:
            if _is_subparsers(action):
                continue
            if isinstance(action, argparse._HelpAction):
                opts += ["-h", "--help"]
                continue
            if not action.option_strings:
                continue
            opts += action.option_strings
            if not _takes_value(action):
                continue
            option = _opt_key(action)
            for opt in action.option_strings:
                value_options.append((key, opt))
            slot = _COMPLETE_SLOTS.get(path + (option,))
            if action.choices:
                values[f"{key}|{option}"] = " ".join(action.choices)
            elif slot:
                values[f"{key}|{option}"] = f"@mem {slot}"
            elif path + (option,) in _COMPLETE_DIRS:
                values[f"{key}|{option}"] = "@dirs"
            elif path + (option,) in _COMPLETE_FILES:
                values[f"{key}|{option}"] = "@files"
            else:
                for opt in action.option_strings:
                    bare_values.append((key, opt))
        options[key] = opts
        pos = []
        index = 0
        for action in sub._actions:
            if _is_subparsers(action) or action.option_strings:
                continue
            slot = _COMPLETE_SLOTS.get(path + (action.dest,))
            spec = None
            if action.choices:
                spec = " ".join(action.choices)
            elif slot:
                spec = f"@mem {slot}"
            if spec:
                pos.append((index, spec))
            index += 1
        if pos:
            positionals[key] = pos

    def command(spec: str) -> str:
        if spec == "@dirs":
            return '$(compgen -d -- "$cur")'
        if spec == "@files":
            return '$(compgen -f -- "$cur")'
        if spec.startswith("@mem "):
            return f'$(mem __complete {spec[5:]} "$cur" 2>/dev/null)'
        return f'$(compgen -W \'{spec}\' -- "$cur")'

    out = [
        "# bash completion for mem — generated by `mem completions bash`.",
        "# Do not edit: change bin/mem and regenerate (bin/tests/mem-test.sh checks).",
        "_mem_completions() {",
        "    local cur prev path i w npos skip matched",
        "    COMPREPLY=()",
        '    cur="${COMP_WORDS[COMP_CWORD]}"',
        '    prev="${COMP_WORDS[COMP_CWORD-1]}"',
        '    path=""',
        "    npos=0",
        "    skip=0",
        "    i=1",
        '    while [ "$i" -lt "$COMP_CWORD" ]; do',
        '        w="${COMP_WORDS[$i]}"',
        '        if [ "$skip" = 1 ]; then',
        "            skip=0",
        "        else",
        "            matched=0",
        '            case "$path|$w" in',
    ]
    for parent, name, full in transitions:
        out.append(f'                "{parent}|{name}") path="{full}"; matched=1 ;;')
    out += [
        '                "|help") path="help"; matched=1 ;;',
        "            esac",
        '            if [ "$matched" = 1 ]; then',
        "                npos=0",
        "            else",
        '                case "$path|$w" in',
    ]
    for key, opt in value_options:
        out.append(f'                    "{key}|{opt}") skip=1 ;;')
    out += [
        "                esac",
        '                case "$w" in',
        "                    -*) ;;",
        "                    *) npos=$((npos + 1)) ;;",
        "                esac",
        "            fi",
        "        fi",
        "        i=$((i + 1))",
        "    done",
        '    case "$path" in',
        '        "help") path="" ;;',
        "    esac",
        '    case "$path|$prev" in',
    ]
    for key, spec in values.items():
        out.append(f'        "{key}") COMPREPLY=( {command(spec)} ); return 0 ;;')
    out += [
        "    esac",
        '    case "$path|$prev" in',
    ]
    for key, opt in bare_values:
        out.append(f'        "{key}|{opt}") return 0 ;;')
    out += [
        "    esac",
        '    case "$cur" in',
        "        -*)",
        '            case "$path" in',
    ]
    for key, opts in options.items():
        words = " ".join(opts)
        out.append(f'                "{key}") COMPREPLY=( $(compgen -W \'{words}\' -- "$cur") ) ;;')
    out += [
        "            esac",
        "            return 0",
        "            ;;",
        "    esac",
        '    case "$path" in',
    ]
    for key, kids in children.items():
        if key and kids:
            words = " ".join(kids)
            out.append(f'        "{key}") COMPREPLY=( $(compgen -W \'{words}\' -- "$cur") ) ;;')
    for key, specs in positionals.items():
        out += [f'        "{key}")', '            case "$npos" in']
        for index, spec in specs:
            out.append(f'                {index}) COMPREPLY=( {command(spec)} ) ;;')
        out += ["                *) COMPREPLY=() ;;", "            esac", "            ;;"]
    root_words = " ".join(children.get("", []) + ["help"])
    out += [
        f'        "") COMPREPLY=( $(compgen -W \'{root_words}\' -- "$cur") ) ;;',
        "        *) COMPREPLY=() ;;",
        "    esac",
        "}",
        "complete -F _mem_completions mem",
    ]
    return "\n".join(out) + "\n"


def cmd_completions(args) -> int:
    parser = build_parser()
    sys.stdout.write(completions_fish(parser) if args.shell == "fish" else completions_bash(parser))
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="mem", add_help=True, description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    learn = sub.add_parser("learn", help="write a docs/learnings entry and index it")
    learn.add_argument("slug", nargs="?")
    learn.add_argument("--repo", help="repo root (default: git toplevel of cwd)")
    learn.add_argument("--title", required=True)
    learn.add_argument("--symptom", required=True)
    learn.add_argument("--cause", required=True)
    learn.add_argument("--fix", required=True)
    learn.add_argument("--see", action="append", help="see-also reference (repeatable)")
    learn.add_argument("--evidence", action="append", metavar="ANCHOR",
                       help="session://<harness>/<id>#turn-N this entry came from (repeatable)")
    learn.add_argument("--force", action="store_true")
    learn.add_argument("--allow-secret", action="store_true",
                       help="store text that looks like a credential (it is a pattern, not a key)")
    learn.set_defaults(fn=cmd_learn)

    inbox = sub.add_parser("inbox", help="the shared inbox")
    inbox_sub = inbox.add_subparsers(dest="inbox_cmd", required=True)
    add = inbox_sub.add_parser("add", help="append a candidate line")
    add.add_argument("kind", help="bash, correction, learning, note, …")
    add.add_argument("text", nargs="+")
    add.add_argument("--session")
    add.add_argument("--harness", choices=["pi", "omp", "opencode", "hermes", "osaurus"],
                     help="with --session: write a resolvable session://<harness>/<id> anchor")
    add.add_argument("--allow-secret", action="store_true",
                     help="store text that looks like a credential (it is a pattern, not a key)")
    add.add_argument("--allow-dup", action="store_true",
                     help="capture even when an inbox line or a learnings entry already says it")
    add.set_defaults(fn=cmd_inbox_add)
    show = inbox_sub.add_parser("show", help="print the inbox")
    show.set_defaults(fn=cmd_inbox_show)

    distill = sub.add_parser("distill", help="print the inbox and the promotion ladder")
    distill.add_argument("--stale-days", type=int, default=DISTILL_STALE_DAYS,
                         help=f"flag candidates unresolved longer than this (default {DISTILL_STALE_DAYS})")
    distill.add_argument("--no-check", action="store_true",
                         help="skip the scan against AGENTS.md, DECISIONS.md and the skills")
    distill.add_argument("--json", action="store_true", help="emit records instead of text")
    distill.add_argument("--summary", action="store_true", help="one line of counts, for a report")
    distill.set_defaults(fn=cmd_distill)

    recall = sub.add_parser("recall", help="search past sessions of every harness")
    recall.add_argument("query")
    recall.add_argument("--days", type=int, default=30)
    recall.add_argument("--limit", type=int, default=6)
    recall.add_argument("--source", default="all",
                        choices=["all", "archive", "docs", "pi", "omp", "opencode", "hermes"])
    recall.add_argument("--json", action="store_true", help="emit records instead of text")
    recall.add_argument("--mode", default="keyword", choices=["keyword", "semantic", "hybrid"],
                        help="keyword (default), semantic (vectors), or hybrid (fusion)")
    recall.add_argument("--snippet", type=int, default=SNIPPET_CHARS,
                        help=f"characters of each hit's text to print (default {SNIPPET_CHARS})")
    recall.add_argument("--min-score", type=float, default=SEMANTIC_MIN_SCORE,
                        help=f"cosine floor for semantic hits (default {SEMANTIC_MIN_SCORE}, 0 keeps all)")
    recall.add_argument("--tokens", type=int, default=2000,
                        help="output budget in tokens, 0 for no cap (default 2000)")
    recall.add_argument("--include-archive", action="store_true",
                        help="also search docs/archive (abandoned approaches)")
    recall.set_defaults(fn=cmd_recall)

    prior = sub.add_parser("prior", help="what the archive knows about a failure (the failure hook calls it)")
    prior.add_argument("text", nargs="*", help="the failure text: stderr, or the whole tool result")
    prior.add_argument("--session", default="", help="the current session, never cited back")
    prior.add_argument("--harness", default="", help="the current harness")
    prior.add_argument("--json", action="store_true", help="emit records instead of text")
    prior.set_defaults(fn=cmd_prior)

    idx = sub.add_parser("index", help="build the archive index (FTS5 + edges) and embed for semantic recall")
    idx.add_argument("--days", type=int, default=INDEX_DAYS, help=f"only embed turns newer than this (default {INDEX_DAYS})")
    idx.add_argument("--limit", type=int, default=0, help="embed at most this many units (0 = all)")
    idx.add_argument("--docs-only", action="store_true", help="embed only the curated docs (the archive index is still built)")
    idx.add_argument("--rebuild", action="store_true", help="discard the index first (required to change models)")
    idx.add_argument("--jobs", type=int, default=EMBED_JOBS,
                     help=f"concurrent embed requests (default {EMBED_JOBS})")
    idx.add_argument("--dry-run", action="store_true", help="report what would be embedded")
    idx.set_defaults(fn=cmd_index)

    reex = sub.add_parser("reextract-edges",
                          help="rebuild edges.jsonl from the log after an extractor change")
    reex.add_argument("--dry-run", action="store_true", help="report what would be rewritten")
    reex.set_defaults(fn=cmd_reextract_edges)

    qry = sub.add_parser("query", help="run read-only SQL over the archive index")
    qry.add_argument("sql", nargs="*", help="one SELECT/WITH statement (no argument prints the schema)")
    qry.add_argument("--limit", type=int, default=100, help="rows to return (default 100)")
    qry.add_argument("--tokens", type=int, default=2000,
                     help="output budget in tokens, 0 for no cap (default 2000)")
    qry.add_argument("--json", action="store_true", help="emit records instead of TSV")
    qry.set_defaults(fn=cmd_query)

    rec = sub.add_parser("recheck", help="is the archive being used? per-harness ratio, saved per run")
    rec.add_argument("--json", action="store_true", help="emit this snapshot and the previous one")
    rec.add_argument("--notify", action="store_true", help="post a macOS notification with the ratio")
    rec.add_argument("--no-save", action="store_true",
                     help="print without appending to the history (an ad-hoc look)")
    rec.set_defaults(fn=cmd_recheck)

    hot = sub.add_parser("hot", help="the questions asked in more than one session, with archive anchors")
    hot.add_argument("--refresh", action="store_true", help="rebuild from the command edges first")
    hot.add_argument("--json", action="store_true", help="emit records instead of text")
    hot.set_defaults(fn=cmd_hot)

    ing = sub.add_parser("ingest", help="copy a harness's sessions into the archive")
    ing.add_argument("harness", nargs="?", default="pi", choices=["pi", "omp", "opencode", "hermes", "osaurus"])
    ing.add_argument("--dry-run", action="store_true", help="parse and report, write nothing")
    ing.set_defaults(fn=cmd_ingest)

    night = sub.add_parser("nightly", help="ingest, summarize and report (for launchd)")
    night.add_argument("--budget", type=float, default=0.25,
                       help="spend cap for summarizing (USD, default 0.25)")
    night.add_argument("--no-ingest", action="store_true")
    night.add_argument("--no-summarize", action="store_true")
    night.add_argument("--no-index", action="store_true",
                       help="skip the index update (archive.db and the vectors)")
    night.add_argument("--no-distill", action="store_true", help="skip the inbox audit")
    night.add_argument("--no-commit", action="store_true",
                       help="do not commit the curated store (never pushes)")
    night.add_argument("--dry-run", action="store_true", help="print the report, write nothing")
    night.set_defaults(fn=cmd_nightly)

    catch = sub.add_parser("catchup", help="ingest and index now, without spending")
    catch.add_argument("--harness", choices=NIGHTLY_HARNESSES, help="just one harness")
    catch.add_argument("--no-index", action="store_true",
                       help="skip the index update (archive.db and the vectors)")
    catch.add_argument("--no-commit", action="store_true",
                       help="do not commit the curated store")
    catch.set_defaults(fn=cmd_catchup)

    store_p = sub.add_parser("store-commit",
                             help="commit the curated store, and optionally push it")
    store_p.add_argument("--push", action="store_true",
                         help=f"also push to {STORE_REMOTE} (needs TouchID)")
    store_p.add_argument("--message", help="commit message")
    store_p.set_defaults(fn=cmd_store_commit)

    doc = sub.add_parser("doctor", help="audit the budget, skills and skill references")
    doc.add_argument("--budget", type=int, default=4000, help="always-loaded token target")
    doc.add_argument("--json", action="store_true")
    doc.set_defaults(fn=cmd_doctor)

    brf = sub.add_parser("brief", help="print the session-start context for a harness to inject")
    brf.add_argument("--cwd", default=None, help="directory to describe (default: the process cwd)")
    brf.add_argument("--json", action="store_true")
    brf.set_defaults(fn=cmd_brief)

    why = sub.add_parser("why", help="trace a learning to its evidence, or an anchor to its users")
    why.add_argument("target", help="a docs/learnings slug, or session://<harness>/<id>#turn-N")
    why.set_defaults(fn=cmd_why)

    graph = sub.add_parser("graph", help="the provenance graph: nodes, evidence edges and audit gaps")
    graph.add_argument("--json", action="store_true", help="emit the graph as JSON")
    graph.add_argument("--repo", help="read <repo>/docs/learnings instead of the shared store")
    graph.set_defaults(fn=cmd_graph)

    trace = sub.add_parser("trace", help="the evidence chain upstream and forward from a memory")
    trace.add_argument("target", help="a node id, anchor, slug, or title fragment")
    trace.add_argument("--depth", type=int, default=6, help="maximum undirected hops (default 6)")
    trace.add_argument("--json", action="store_true", help="emit the trace as JSON")
    trace.add_argument("--repo", help="read <repo>/docs/learnings instead of the shared store")
    trace.set_defaults(fn=cmd_trace)

    thread = sub.add_parser("thread", help="curated provenance threads: saved roots, notes and links")
    thread_sub = thread.add_subparsers(dest="thread_cmd", required=True)
    thread_list = thread_sub.add_parser("list", help="list curated threads")
    thread_list.add_argument("--json", action="store_true")
    thread_list.set_defaults(fn=cmd_thread)
    thread_show = thread_sub.add_parser("show", help="show one curated thread")
    thread_show.add_argument("id")
    thread_show.add_argument("--json", action="store_true")
    thread_show.set_defaults(fn=cmd_thread)
    thread_save = thread_sub.add_parser("save", help="save a thread rooted at a memory")
    thread_save.add_argument("root", help="node id, anchor, slug, or title fragment")
    thread_save.add_argument("--id", help="thread id (default: slug of the title)")
    thread_save.add_argument("--title")
    thread_save.add_argument("--note", help="why this chain matters")
    thread_save.add_argument("--tag", action="append", help="tag (repeatable)")
    thread_save.add_argument("--force", action="store_true", help="replace an existing thread")
    thread_save.add_argument("--json", action="store_true")
    thread_save.add_argument("--repo", help="read <repo>/docs/learnings instead of the shared store")
    thread_save.set_defaults(fn=cmd_thread)
    thread_link = thread_sub.add_parser("link", help="add a verified link to a thread")
    thread_link.add_argument("id")
    thread_link.add_argument("source")
    thread_link.add_argument("target")
    thread_link.add_argument("--kind", default="derived_from", choices=sorted(_GRAPH_EDGE_KINDS))
    thread_link.add_argument("--note")
    thread_link.add_argument("--json", action="store_true")
    thread_link.add_argument("--repo")
    thread_link.set_defaults(fn=cmd_thread)
    thread_unlink = thread_sub.add_parser("unlink", help="remove a verified link from a thread")
    thread_unlink.add_argument("id")
    thread_unlink.add_argument("source")
    thread_unlink.add_argument("target")
    thread_unlink.add_argument("--kind", default="derived_from", choices=sorted(_GRAPH_EDGE_KINDS))
    thread_unlink.add_argument("--json", action="store_true")
    thread_unlink.add_argument("--repo")
    thread_unlink.set_defaults(fn=cmd_thread)
    thread_remove = thread_sub.add_parser("remove", help="delete a curated thread")
    thread_remove.add_argument("id")
    thread_remove.add_argument("--json", action="store_true")
    thread_remove.set_defaults(fn=cmd_thread)

    back = sub.add_parser("backfill-evidence", help="add Evidence anchors to learnings entries")
    back.add_argument("--dry-run", action="store_true")
    back.add_argument("--verbose", action="store_true")
    back.add_argument("--window-days", type=int, default=3,
                      help="only cite sessions within this many days of the entry's date")
    back.set_defaults(fn=cmd_backfill_evidence)

    mcp_p = sub.add_parser("mcp", help="serve memory over MCP on stdio (for Osaurus)")
    mcp_p.set_defaults(fn=cmd_mcp)

    prin = sub.add_parser("principles", help="cluster summaries into principle proposals")
    prin.add_argument("--min-sessions", type=int, default=2)
    prin.add_argument("--max-clusters", type=int, default=12)
    prin.add_argument("--budget", type=float, default=0.50)
    prin.add_argument("--cluster-only", action="store_true", help="cluster, no model call")
    prin.add_argument("--generate", action="store_true",
                      help="cluster the archive into a new proposal file (costs a model call)")
    prin.add_argument("--force", action="store_true",
                      help="regenerate even when today's file already has decisions")
    prin.add_argument("--audit", nargs="?", const="latest", help="dedupe an existing proposal file")
    prin.add_argument("--dry-run", action="store_true")
    prin.add_argument("--mark", metavar="SLUG",
                      help="record a decision on one proposal: promoted:<path> or rejected:<why>")
    prin.add_argument("--status",
                      help="the decision for --mark, e.g. promoted:agent-skills/memory/SKILL.md")
    prin.add_argument("--file", help="proposal file to mark (default: the newest)")
    prin.set_defaults(fn=cmd_principles)

    summ = sub.add_parser("summarize", help="summarize archived sessions (network)")
    summ.add_argument("--harness", choices=["pi", "opencode", "hermes", "osaurus"])
    summ.add_argument("--session", help="only this session id (for targeted re-runs)")
    summ.add_argument("--min-age-hours", type=float, default=2.0,
                      help="skip sessions modified more recently than this (default 2)")
    summ.add_argument("--limit", type=int, default=50)
    summ.add_argument("--budget", type=float, default=1.0)
    summ.add_argument("--force", action="store_true", help="redo existing summaries")
    summ.add_argument("--jobs", type=int, default=4, help="concurrent requests (default 4)")
    summ.add_argument("--dry-run", action="store_true", help="list what would be done")
    summ.set_defaults(fn=cmd_summarize)

    show = sub.add_parser("show", help="print a turn from the archive by anchor")
    show.add_argument("anchor", help="session://<harness>/<session-id>[#turn-N]")
    show.add_argument("--all", action="store_true",
                      help=f"print every turn of a session anchor, not the first {SESSION_SHOW_TURNS}")
    show.set_defaults(fn=lambda a: show_anchor(a.anchor, a.all))

    dec = sub.add_parser("decisions", help="print ~/DECISIONS.md")
    dec.set_defaults(fn=cmd_decisions)

    comp = sub.add_parser("completions", help="print a shell completion script")
    comp.add_argument("shell", choices=["fish", "bash"])
    comp.set_defaults(fn=cmd_completions)

    # Called by the completion scripts, never typed.
    hidden = sub.add_parser("__complete", help=argparse.SUPPRESS)
    hidden.add_argument("kind", help=argparse.SUPPRESS)
    hidden.add_argument("prefix", nargs="?", default="", help=argparse.SUPPRESS)
    hidden.set_defaults(fn=cmd_complete)

    return p


def main(argv: list[str]) -> int:
    # One curated page, not argparse's: the command set is large enough that
    # the flat usage line, the positional list and the epilog each repeated it.
    # `mem help <command>` keeps the per-command flags, which are argparse's.
    if argv and argv[0] == "help":
        if len(argv) == 1:
            sys.stdout.write(HELP_PAGE)
            return 0
        argv = [argv[1], "--help"]
    if argv and argv[0] in ("-h", "--help"):
        sys.stdout.write(HELP_PAGE)
        return 0
    if not argv:
        sys.stderr.write(HELP_PAGE)
        return 2
    args = build_parser().parse_args(argv)
    return args.fn(args)
