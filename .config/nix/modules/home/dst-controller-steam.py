#!/usr/bin/env python3
"""Set Don't Starve Together's Steam launch option to the macOS launcher.

Steam keeps per-account launch options in
~/Library/Application Support/Steam/userdata/<id>/config/localconfig.vdf.
This helper patches Software/Valve/Steam/apps/322330/LaunchOptions in place,
leaving the rest of Steam's file byte-for-byte intact. It is idempotent.

The launcher is `dst-launch`, which chooses the polyptych relay on the three
monitor setup or the plain `dst-controller-wrapper` otherwise. Older
`dst-controller-wrapper` launch options are treated as ours and upgraded.

Steam rewrites localconfig.vdf when it exits, so changes are only written when
Steam is not running (steam_osx). When the option is already correct no write
is attempted, so this can run from `nr` even with Steam open.

This is macOS-only: Linux DST works without the wrapper.
"""

from __future__ import annotations

import argparse
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

APP_ID = "322330"
STEAM_USERDATA = Path("Library/Application Support/Steam/userdata")
MANAGED_LAUNCH_MARKERS = ("dst-launch", "dst-controller-wrapper")


@dataclass
class Token:
    kind: str  # "string", "bare", "open", "close"
    raw: str
    value: str
    start: int
    end: int


@dataclass
class Entry:
    key: Token
    value: Token | None = None
    children: list[Entry] = field(default_factory=list)
    open_brace: Token | None = None
    close_brace: Token | None = None


def tokenize(text: str) -> list[Token]:
    tokens: list[Token] = []
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if c in " \t\r\n":
            i += 1
            continue
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            newline = text.find("\n", i)
            i = n if newline == -1 else newline + 1
            continue
        if c in "{}":
            kind = "open" if c == "{" else "close"
            tokens.append(Token(kind, c, c, i, i + 1))
            i += 1
            continue
        if c == '"':
            start = i
            i += 1
            buf: list[str] = []
            while i < n:
                ch = text[i]
                if ch == "\\" and i + 1 < n:
                    nxt = text[i + 1]
                    buf.append({"n": "\n", "t": "\t", "\\": "\\", '"': '"'}.get(nxt, nxt))
                    i += 2
                    continue
                if ch == '"':
                    i += 1
                    break
                buf.append(ch)
                i += 1
            else:
                raise ValueError(f"unterminated string at offset {start}")
            tokens.append(Token("string", text[start:i], "".join(buf), start, i))
            continue
        start = i
        while i < n and text[i] not in ' \t\r\n{}"':
            i += 1
        tokens.append(Token("bare", text[start:i], text[start:i], start, i))
    return tokens


class Parser:
    def __init__(self, tokens: list[Token]) -> None:
        self.tokens = tokens
        self.pos = 0

    def parse(self) -> list[Entry]:
        entries, close = self._parse_entries(stop_at_close=False)
        if close is not None or self.pos != len(self.tokens):
            raise ValueError("unexpected trailing tokens")
        return entries

    def _parse_entries(self, *, stop_at_close: bool) -> tuple[list[Entry], Token | None]:
        entries: list[Entry] = []
        while self.pos < len(self.tokens):
            tok = self.tokens[self.pos]
            if tok.kind == "close":
                if not stop_at_close:
                    raise ValueError(f"unexpected '}}' at offset {tok.start}")
                self.pos += 1
                return entries, tok
            if tok.kind not in ("string", "bare"):
                raise ValueError(f"expected a key at offset {tok.start}")
            key = tok
            self.pos += 1
            if self.pos >= len(self.tokens):
                raise ValueError(f"missing value for key {key.value!r}")
            value_tok = self.tokens[self.pos]
            if value_tok.kind == "open":
                self.pos += 1
                children, close = self._parse_entries(stop_at_close=True)
                entries.append(
                    Entry(
                        key=key,
                        children=children,
                        open_brace=value_tok,
                        close_brace=close,
                    )
                )
            elif value_tok.kind == "close":
                raise ValueError(f"missing value for key {key.value!r} at offset {value_tok.start}")
            else:
                self.pos += 1
                entries.append(Entry(key=key, value=value_tok))
        if stop_at_close:
            raise ValueError("unterminated block")
        return entries, None


def find_child(entries: list[Entry], name: str) -> Entry | None:
    folded = name.casefold()
    for entry in entries:
        if entry.key.value.casefold() == folded:
            return entry
    return None


def line_start(text: str, pos: int) -> int:
    return text.rfind("\n", 0, pos) + 1


def line_indent(text: str, pos: int) -> str:
    start = line_start(text, pos)
    end = start
    while end < len(text) and text[end] in " \t":
        end += 1
    return text[start:end]


def child_indent(text: str, block: Entry) -> str:
    if block.children:
        return line_indent(text, block.children[0].key.start)
    if block.open_brace is None:
        raise ValueError("block has no opening brace")
    return line_indent(text, block.open_brace.start) + "\t"


def quote(value: str) -> str:
    escaped = value.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def insert_before_close(text: str, block: Entry, inserted: str) -> str:
    if block.close_brace is None:
        raise ValueError("block has no closing brace")
    start = line_start(text, block.close_brace.start)
    if text[start : block.close_brace.start].strip():
        raise ValueError("closing brace is not on its own line")
    return text[:start] + inserted + text[start:]


def insert_after_open(text: str, block: Entry, inserted: str) -> str:
    if block.open_brace is None:
        raise ValueError("block has no opening brace")
    newline = text.find("\n", block.open_brace.end)
    if newline == -1:
        raise ValueError("block opening brace line has no newline")
    if text[block.open_brace.end : newline].strip():
        raise ValueError("opening brace line has unexpected content")
    return text[: newline + 1] + inserted + text[newline + 1 :]


def patch_text(text: str, desired: str, *, force: bool) -> tuple[str, str]:
    tokens = tokenize(text)
    entries = Parser(tokens).parse()

    apps: Entry | None = None
    for path in (
        ("UserLocalConfigStore", "Software", "Valve", "Steam", "apps"),
        ("Software", "Valve", "Steam", "apps"),
    ):
        node_entries = entries
        candidate: Entry | None = None
        for name in path:
            candidate = find_child(node_entries, name)
            if candidate is None:
                break
            node_entries = candidate.children
        if candidate is not None:
            apps = candidate
            break
    if apps is None:
        return text, "skipped: no Software/Valve/Steam/apps section"
    if apps.open_brace is None or apps.close_brace is None:
        return text, "skipped: Steam apps is not a block"

    app = find_child(apps.children, APP_ID)
    if app is None:
        indent = child_indent(text, apps)
        block = (
            f'{indent}"{APP_ID}"\n'
            f"{indent}{{\n"
            f'{indent}\t"LaunchOptions"\t\t{quote(desired)}\n'
            f"{indent}}}\n"
        )
        return insert_before_close(text, apps, block), "updated"

    if app.open_brace is None or app.close_brace is None:
        return text, f"error: app {APP_ID} is not a block"

    launch = find_child(app.children, "LaunchOptions")
    if launch is None:
        indent = child_indent(text, app)
        line = f'{indent}"LaunchOptions"\t\t{quote(desired)}\n'
        return insert_after_open(text, app, line), "updated"
    if launch.value is None:
        return text, "error: LaunchOptions is not a scalar value"

    current = launch.value.value
    if current == desired:
        return text, "unchanged"
    if current and not any(marker in current for marker in MANAGED_LAUNCH_MARKERS) and not force:
        return text, f"conflict: LaunchOptions is {current!r}; left unchanged (use --force to replace)"
    return text[: launch.value.start] + quote(desired) + text[launch.value.end :], "updated"


def discover_configs() -> list[Path]:
    userdata = Path.home() / STEAM_USERDATA
    if not userdata.is_dir():
        return []
    return sorted(userdata.glob("*/config/localconfig.vdf"))


def pgrep_path() -> str | None:
    # home-manager activation runs with a PATH that has no /usr/bin, so a bare
    # "pgrep" lookup fails there. Fall back to the system path.
    for candidate in (shutil.which("pgrep"), "/usr/bin/pgrep", "/bin/pgrep"):
        if candidate and os.access(candidate, os.X_OK):
            return candidate
    return None


def steam_running() -> bool:
    pgrep = pgrep_path()
    if pgrep is None:
        # Cannot tell whether Steam is up; do not overwrite a file it may hold.
        return True
    for name in ("steam_osx", "Steam"):
        try:
            result = subprocess.run(
                [pgrep, "-x", name],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
        except OSError:
            return True
        if result.returncode == 0:
            return True
    return False


def write_atomic(path: Path, text: str) -> None:
    mode = stat.S_IMODE(path.stat().st_mode)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=path.parent)
    tmp = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Set DST's Steam launch options to dst-launch.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        "--config",
        action="append",
        dest="configs",
        metavar="PATH",
        help="patch this localconfig.vdf (repeatable; default: all Steam userdata accounts)",
    )
    parser.add_argument(
        "--launch-option",
        default=os.environ.get("DST_CONTROLLER_LAUNCH_OPTION"),
        help="LaunchOptions value (default: $DST_CONTROLLER_LAUNCH_OPTION)",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="replace a non-empty LaunchOptions value that does not reference dst-launch or dst-controller-wrapper",
    )
    parser.add_argument(
        "--quiet",
        action="store_true",
        help="only report changes and warnings",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="report changes without writing",
    )
    parser.add_argument(
        "--no-steam-check",
        action="store_true",
        help="skip the Steam-running guard (for tests/fixtures)",
    )
    args = parser.parse_args(argv)
    if not args.launch_option:
        parser.error("--launch-option is required (or set DST_CONTROLLER_LAUNCH_OPTION)")

    if args.configs:
        configs = [Path(p).expanduser() for p in args.configs]
        missing = [path for path in configs if not path.is_file()]
        for path in missing:
            print(f"dst-controller-setup: config not found: {path}", file=sys.stderr)
        if missing:
            return 1
    else:
        configs = discover_configs()
        if not configs:
            if not args.quiet:
                print(
                    "dst-controller-setup: no Steam localconfig.vdf found (launch Steam once, then rerun)",
                    file=sys.stderr,
                )
            return 0

    errors = False
    results: list[tuple[Path, str, str]] = []
    for path in configs:
        try:
            with path.open("r", encoding="utf-8", newline="") as handle:
                text = handle.read()
        except OSError as exc:
            print(f"dst-controller-setup: cannot read {path}: {exc}", file=sys.stderr)
            errors = True
            continue
        try:
            new_text, status = patch_text(text, args.launch_option, force=args.force)
        except ValueError as exc:
            print(f"dst-controller-setup: cannot parse {path}: {exc}", file=sys.stderr)
            errors = True
            continue
        results.append((path, new_text, status))

    pending = [item for item in results if item[2] == "updated"]
    if pending and not args.dry_run and not args.no_steam_check and steam_running():
        print(
            "dst-controller-setup: Steam is running; skipping launch option update "
            "(quit Steam, then rerun dst-controller-setup)",
            file=sys.stderr,
        )
        for path, _new_text, status in results:
            if status == "unchanged":
                if not args.quiet:
                    print(f"dst-controller-setup: already set in {path}")
            elif status != "updated":
                print(f"dst-controller-setup: {path}: {status}", file=sys.stderr)
                if not status.startswith("skipped:"):
                    errors = True
        return 1 if errors else 0

    for path, new_text, status in results:
        if status == "updated":
            if args.dry_run:
                print(f"dst-controller-setup: would update {path}")
                continue
            try:
                write_atomic(path, new_text)
            except OSError as exc:
                print(f"dst-controller-setup: cannot write {path}: {exc}", file=sys.stderr)
                errors = True
                continue
            print(f"dst-controller-setup: updated {path}")
        elif status == "unchanged":
            if not args.quiet:
                print(f"dst-controller-setup: already set in {path}")
        else:
            print(f"dst-controller-setup: {path}: {status}", file=sys.stderr)
            if not status.startswith("skipped:"):
                errors = True

    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
