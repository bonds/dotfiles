"""The provenance graph, trace, and curated threads."""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import pathlib
import re

from .brief import _BRIEF_ENTRY
from .core import (
    DECISIONS,
    HOME,
    INBOX,
    PRINCIPLES,
    THREADS,
    _DOC_ENV,
    die,
    learnings_root,
)
from .learn import slugify
from .principles import principle_sections, principle_status


#
# The Atlas needs the same store the brief reads, but in the other direction:
# not "what might help this task" but "where did this belief come from". The
# graph is derived on demand from the curated files and their Evidence anchors;
# it is not a second store and it writes nothing. A learning with no anchor is
# a gap, not a plausible edge.

_GRAPH_ANCHOR_RE = re.compile(
    r"session://([A-Za-z0-9_.-]+)/([^\s,)\]`#]+)(?:#turn-(\d+))?"
)


_GRAPH_KIND_GROUP = {
    "session": 0,
    "evidence": 1,
    "candidate": 2,
    "learning": 3,
    "decision": 4,
    "principle": 5,
    "skill": 6,
}


_GRAPH_COVERAGE_KINDS = {"learning", "decision", "principle", "skill"}


_GRAPH_INBOX_LINE = re.compile(r"^- \[(\d{4}-\d{2}-\d{2})[^\]]*\]\s*(.*)$")


_GRAPH_EDGE_KINDS = {
    "derived_from", "captured_in", "promoted_to", "corrects", "supersedes",
    "contradicts", "used_in", "cites", "proposed", "evidence", "supports",
}


_THREAD_META_RE = re.compile(r"^- ([a-z_]+):\s*(.*)$")


_THREAD_LINK_RE = re.compile(
    r"^- `([^`]+)` -> `([^`]+)` `([^`]+)`(?: — (.*))?$"
)


def _graph_display_path(path: pathlib.Path) -> str:
    try:
        return str(path.relative_to(HOME))
    except ValueError:
        return str(path)


def _graph_learnings_root(repo: str | None = None) -> pathlib.Path:
    if repo:
        return pathlib.Path(repo).expanduser().resolve() / "docs" / "learnings"
    if _DOC_ENV:
        return pathlib.Path(_DOC_ENV)
    return learnings_root()


def _graph_paragraph(text: str) -> str:
    for block in re.split(r"\n\s*\n", text):
        line = " ".join(block.split())
        if not line or line.startswith(("#", "---", "**Date")):
            continue
        return line[:180]
    return ""


def _graph_node(nodes: dict, ident: str, kind: str, title: str, subtitle: str,
                anchor: str, date: str | None = None, confidence: float = 0.5,
                is_gap: bool = False) -> None:
    nodes.setdefault(ident, {
        "id": ident,
        "kind": kind,
        "title": title.strip()[:140],
        "subtitle": subtitle.strip()[:180],
        "anchor": anchor,
        "date": date,
        "confidence": round(float(confidence), 3),
        "is_gap": bool(is_gap),
        "group": _GRAPH_KIND_GROUP.get(kind, 6),
    })


def _graph_edge(edges: dict, source: str, target: str, kind: str,
                evidence: str, confidence: float = 0.95,
                curated: bool = False) -> None:
    if not source or not target:
        return
    key = (source, target, kind)
    existing = edges.get(key)
    if existing is not None:
        if curated:
            existing["curated"] = True
            if evidence and evidence not in existing["evidence"]:
                existing["evidence"] = f"{existing['evidence']} · {evidence}"
            existing["confidence"] = max(existing["confidence"], round(float(confidence), 3))
        return
    edges[key] = {
        "source": source,
        "target": target,
        "kind": kind,
        "evidence": evidence,
        "confidence": round(float(confidence), 3),
        "curated": bool(curated),
    }


def _graph_add_evidence(nodes: dict, edges: dict, source: str,
                        anchors: list[tuple[str, str, str | None]],
                        kind: str = "derived_from") -> None:
    for harness, session, turn in anchors:
        sid = f"session:{harness}/{session}"
        _graph_node(
            nodes, sid, "session",
            f"session {harness} {session[:12]}",
            "archived session evidence",
            f"session://{harness}/{session}",
            confidence=0.99,
        )
        if turn:
            tid = f"turn:{harness}/{session}#turn-{turn}"
            _graph_node(
                nodes, tid, "evidence",
                f"turn {turn} · {harness}",
                "verbatim tool conversation",
                f"session://{harness}/{session}#turn-{turn}",
                confidence=0.99,
            )
            _graph_edge(edges, source, tid, kind,
                        f"session://{harness}/{session}#turn-{turn}", 0.99)
            _graph_edge(edges, tid, sid, "captured_in",
                        f"session://{harness}/{session}#turn-{turn}", 0.99)
        else:
            _graph_edge(edges, source, sid, kind,
                        f"session://{harness}/{session}", 0.95)


def _graph_learning_nodes(root: pathlib.Path, nodes: dict, edges: dict) -> None:
    if not root.is_dir():
        return
    entries = []
    index = root / "README.md"
    try:
        for line in index.read_text(errors="replace").splitlines():
            match = _BRIEF_ENTRY.match(line.strip())
            if match:
                entries.append(match.groups())
    except OSError:
        pass
    if not entries:
        for path in sorted(root.glob("*.md")):
            if path.name == "README.md":
                continue
            match = re.match(r"(\d{4}-\d{2}-\d{2})-(.+)\.md$", path.name)
            entries.append((match.group(1), match.group(2).replace("-", " "), path.name)
                           if match else ("", path.stem.replace("-", " "), path.name))

    for date, title, name in entries:
        path = root / name
        if not path.is_file():
            continue
        body = path.read_text(errors="replace")
        heading = re.search(r"(?m)^#\s+(.+)$", body)
        if heading:
            title = heading.group(1).strip()
        stem = path.stem
        anchors = list(dict.fromkeys(_GRAPH_ANCHOR_RE.findall(body)))
        ident = f"learning:{stem}"
        _graph_node(
            nodes, ident, "learning", title,
            _graph_paragraph(re.search(r"(?ms)^## Symptom\s*(.*?)(?=^## |\Z)", body).group(1)
                             if re.search(r"(?ms)^## Symptom\s*(.*?)(?=^## |\Z)", body)
                             else body),
            _graph_display_path(path), date or None,
            0.96 if anchors else 0.45, not anchors,
        )
        _graph_add_evidence(nodes, edges, ident, anchors)


def _graph_candidate_nodes(nodes: dict, edges: dict) -> None:
    try:
        lines = INBOX.read_text(errors="replace").splitlines()
    except OSError:
        return
    for line in lines:
        match = _GRAPH_INBOX_LINE.match(line.strip())
        if not match:
            continue
        date, rest = match.groups()
        text = re.sub(r"<!--.*?-->", "", rest).strip()
        if not text:
            continue
        anchors = list(dict.fromkeys(_GRAPH_ANCHOR_RE.findall(text)))
        digest = hashlib.sha1(text.encode("utf-8")).hexdigest()[:10]
        ident = f"candidate:{digest}"
        _graph_node(
            nodes, ident, "candidate", text[:130],
            "inbox candidate · not yet promoted",
            f"inbox.md · {date}", date,
            0.7 if anchors else 0.3, not anchors,
        )
        _graph_add_evidence(nodes, edges, ident, anchors, "captured_in")


def _graph_decision_nodes(nodes: dict, edges: dict) -> None:
    try:
        text = DECISIONS.read_text(errors="replace")
    except OSError:
        return
    section = ""
    for block in re.split(r"\n\s*\n", text):
        block = block.strip()
        heading = re.match(r"^##\s+(.+)$", block)
        if heading:
            section = heading.group(1).strip()
            continue
        bold = re.match(r"^\*\*(.+?)\*\*", block)
        if not bold or not section:
            continue
        title = bold.group(1).strip().rstrip(".")
        if title.lower() in {"status", "evidence", "date"}:
            continue
        slug = slugify(title)[:64] or hashlib.sha1(title.encode()).hexdigest()[:10]
        ident = f"decision:{slug}"
        if ident in nodes:
            ident += "-" + hashlib.sha1(block.encode()).hexdigest()[:6]
        _graph_node(
            nodes, ident, "decision", title,
            f"{section} · settled decision",
            f"DECISIONS.md · {section}", None, 0.9, False,
        )
        anchors = list(dict.fromkeys(_GRAPH_ANCHOR_RE.findall(block)))
        _graph_add_evidence(nodes, edges, ident, anchors)


def _graph_principle_nodes(nodes: dict, edges: dict) -> None:
    files = sorted(PRINCIPLES.glob("proposed-*.md"))
    if not files:
        return
    path = files[-1]
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return
    for slug, section in principle_sections(text):
        statement = re.search(r"\*\*Statement\*\*:\s*(.+)", section)
        title = statement.group(1).strip() if statement else slug
        status = principle_status(section)
        anchors = list(dict.fromkeys(_GRAPH_ANCHOR_RE.findall(section)))
        ident = f"principle:{slug}"
        _graph_node(
            nodes, ident, "principle", title,
            f"principle · {status}",
            f"{_graph_display_path(path)}#{slug}", None,
            0.9 if status.startswith("promoted") else 0.65,
            not anchors,
        )
        _graph_add_evidence(nodes, edges, ident, anchors)


def _thread_now() -> str:
    return dt.datetime.now().isoformat(timespec="seconds")


def _thread_path(ident: str) -> pathlib.Path:
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", ident) or ".." in ident:
        die(f"invalid thread id {ident!r}", 2)
    return THREADS / f"{ident}.md"


def _thread_parse(path: pathlib.Path) -> dict | None:
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return None
    title = ""
    meta: dict[str, str] = {}
    section = ""
    note_lines: list[str] = []
    links: list[dict] = []
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("# ") and not title:
            title = stripped[2:].strip()
            continue
        if stripped.startswith("## "):
            heading = stripped[3:].strip().lower()
            if heading == "links":
                section = "links"
                continue
            if section in {"why", "note"}:
                note_lines.append(line)
                continue
            section = heading
            continue
        if section in {"why", "note"}:
            note_lines.append(line)
            continue
        if section == "links":
            match = _THREAD_LINK_RE.match(stripped)
            if match:
                source, target, kind, note = match.groups()
                links.append({
                    "source": source.strip(),
                    "target": target.strip(),
                    "kind": kind.strip(),
                    "note": (note or "").strip(),
                })
            continue
        match = _THREAD_META_RE.match(stripped)
        if match:
            meta[match.group(1)] = match.group(2).strip()
    ident = meta.get("id") or path.stem
    root = meta.get("root") or ""
    if not title or not root:
        return None
    return {
        "id": ident,
        "title": title,
        "root": root,
        "note": "\n".join(note_lines).strip(),
        "created": meta.get("created") or "",
        "updated": meta.get("updated") or meta.get("created") or "",
        "tags": [tag.strip() for tag in meta.get("tags", "").split(",") if tag.strip()],
        "links": sorted(links, key=lambda link: (link["source"], link["target"], link["kind"])),
        "graph": meta.get("graph", ""),
        "path": _graph_display_path(path),
        "file": str(path),
    }


def _thread_load_all() -> list[dict]:
    if not THREADS.is_dir():
        return []
    threads = []
    for path in sorted(THREADS.glob("*.md")):
        thread = _thread_parse(path)
        if thread:
            threads.append(thread)
    return sorted(threads, key=lambda thread: (thread.get("updated") or "", thread["id"]), reverse=True)


def _thread_find(ident: str) -> dict:
    for thread in _thread_load_all():
        if thread["id"] == ident:
            return thread
    die(f"no curated thread {ident!r} under {_graph_display_path(THREADS)}", 1)


def _thread_write(thread: dict) -> None:
    THREADS.mkdir(parents=True, exist_ok=True)
    thread["updated"] = _thread_now()
    thread.setdefault("created", thread["updated"])
    lines = [
        f"# {thread['title']}",
        "",
        f"- id: {thread['id']}",
        f"- root: {thread['root']}",
        f"- created: {thread['created']}",
        f"- updated: {thread['updated']}",
    ]
    if thread.get("graph"):
        lines.append(f"- graph: {thread['graph']}")
    if thread.get("tags"):
        lines.append(f"- tags: {', '.join(thread['tags'])}")
    lines += ["", "## Why", "", thread.get("note", "").strip(), "", "## Links", ""]
    for link in sorted(thread.get("links", []), key=lambda item: (item["source"], item["target"], item["kind"])):
        suffix = f" — {link['note']}" if link.get("note") else ""
        lines.append(f"- `{link['source']}` -> `{link['target']}` `{link['kind']}`{suffix}")
    path = pathlib.Path(thread.get("file") or _thread_path(thread["id"]))
    temporary = path.with_suffix(".md.tmp")
    temporary.write_text("\n".join(lines).rstrip() + "\n")
    temporary.replace(path)


def _graph_find_node(graph: dict, target: str) -> dict:
    nodes = graph["nodes"]
    target = target.strip()
    exact = [node for node in nodes if target in (node["id"], node["anchor"])]
    if len(exact) == 1:
        return exact[0]
    if len(exact) > 1:
        choices = ", ".join(f"{node['id']} ({node['title'][:48]})" for node in exact[:6])
        die(f"{target!r} is ambiguous: {choices}", 1)
    matches = [
        node for node in nodes
        if target.lower() in node["id"].lower()
        or target.lower() in node["title"].lower()
        or target.lower() in node["anchor"].lower()
    ]
    if len(matches) == 1:
        return matches[0]
    if not matches:
        die(f"no graph node matches {target!r}", 1)
    choices = ", ".join(f"{node['id']} ({node['title'][:48]})" for node in matches[:6])
    die(f"{target!r} is ambiguous: {choices}", 1)


def _graph_thread_edges(nodes: dict, edges: dict, root: pathlib.Path) -> None:
    for thread in _thread_load_all():
        if thread.get("graph") and thread["graph"] != str(root):
            continue
        for link in thread.get("links", []):
            source, target = link["source"], link["target"]
            if source not in nodes or target not in nodes:
                continue
            note = link.get("note") or thread["title"]
            _graph_edge(
                edges, source, target, link["kind"],
                f"{thread['path']} · {note}", 0.9, True,
            )


def _graph_recompute_gaps(nodes: dict, edges: dict) -> None:
    outgoing: dict[str, list[str]] = {}
    for edge in edges.values():
        outgoing.setdefault(edge["source"], []).append(edge["target"])

    def reaches_evidence(start: str) -> bool:
        stack = [start]
        seen: set[str] = set()
        while stack:
            current = stack.pop()
            if current in seen:
                continue
            seen.add(current)
            node = nodes.get(current)
            if node is None:
                continue
            if node["kind"] in {"session", "evidence"}:
                return True
            stack.extend(outgoing.get(current, []))
        return False

    for node in nodes.values():
        if node["kind"] in _GRAPH_COVERAGE_KINDS:
            node["is_gap"] = not reaches_evidence(node["id"])
            if node["is_gap"]:
                node["confidence"] = min(node["confidence"], 0.45)


def _trace_walk(start: str, adjacency: dict, max_depth: int,
                max_nodes: int) -> tuple[set[str], dict[str, str | None], bool]:
    visited = {start}
    parent: dict[str, str | None] = {start: None}
    depth = {start: 0}
    queue = [start]
    index = 0
    truncated = False
    while index < len(queue):
        current = queue[index]
        index += 1
        if depth[current] >= max_depth:
            if any(neighbour not in visited for neighbour, _ in adjacency.get(current, [])):
                truncated = True
            continue
        for neighbour, _ in adjacency.get(current, []):
            if neighbour in visited:
                continue
            if len(visited) >= max_nodes:
                truncated = True
                break
            visited.add(neighbour)
            parent[neighbour] = current
            depth[neighbour] = depth[current] + 1
            queue.append(neighbour)
        if truncated:
            break
    return visited, parent, truncated


def _trace_graph(graph: dict, root: dict, max_depth: int = 6,
                 max_nodes: int = 120) -> dict:
    outgoing: dict[str, list[tuple[str, dict]]] = {}
    incoming: dict[str, list[tuple[str, dict]]] = {}
    for edge in graph["edges"]:
        outgoing.setdefault(edge["source"], []).append((edge["target"], edge))
        incoming.setdefault(edge["target"], []).append((edge["source"], edge))

    # Outward: what the root derives from.
    forward, parent, forward_truncated = _trace_walk(root["id"], outgoing, max_depth, max_nodes)
    # Inward: what points at the root. Follow each of those outward to its own
    # evidence, but never cross a shared session into unrelated siblings: a
    # session's other turns are not part of this memory's chain.
    backward, _, backward_truncated = _trace_walk(root["id"], incoming, max_depth, max_nodes)
    upstream = backward - {root["id"]}
    truncated = forward_truncated or backward_truncated
    for seed in list(upstream):
        reached, _, cut = _trace_walk(seed, outgoing, max_depth, max_nodes)
        upstream |= reached
        truncated = truncated or cut

    visited = forward | upstream | {root["id"]}
    by_id = {node["id"]: node for node in graph["nodes"]}
    nodes = [by_id[ident] for ident in visited if ident in by_id]
    edges = [
        edge for edge in graph["edges"]
        if edge["source"] in visited and edge["target"] in visited
    ]

    # Only directed outward paths are chains: a root-to-evidence chain that
    # walked back through a session would claim the session caused the memory.
    paths = []
    leaves = [node for node in nodes if node["kind"] in {"session", "evidence"}]
    for leaf in sorted(leaves, key=lambda node: (len(_chain(node["id"], parent)), node["id"])):
        chain = _chain(leaf["id"], parent)
        if len(chain) > 1 and chain[0] == root["id"] and len(paths) < 12:
            paths.append(chain)
        elif len(paths) >= 12:
            truncated = True
            break
    paths = [
        chain for chain in paths
        if not any(len(other) > len(chain) and other[:len(chain)] == chain for other in paths)
    ]

    return {
        "version": 1,
        "generated_at": dt.datetime.now().isoformat(timespec="seconds"),
        "target_id": root["id"],
        "target": root,
        "nodes": sorted(nodes, key=lambda node: (node["group"], node["title"].lower(), node["id"])),
        "edges": sorted(edges, key=lambda edge: (edge["source"], edge["target"], edge["kind"])),
        "paths": paths,
        "gaps": sorted(node["id"] for node in nodes if node["is_gap"]),
        "truncated": truncated,
    }


def _chain(node: str, parent: dict[str, str | None]) -> list[str]:
    result = []
    current: str | None = node
    while current is not None:
        result.append(current)
        current = parent.get(current)
    result.reverse()
    return result


def cmd_trace(args) -> int:
    graph = build_graph(_graph_learnings_root(args.repo))
    root = _graph_find_node(graph, args.target)
    trace = _trace_graph(graph, root, max_depth=max(args.depth, 1))
    if args.json:
        print(json.dumps(trace, indent=2))
        return 0
    print(f"trace: {root['kind']} · {root['title']}")
    print(f"  {len(trace['nodes'])} node(s) · {len(trace['edges'])} edge(s) · {len(trace['paths'])} path(s)")
    for chain in trace["paths"]:
        labels = []
        for ident in chain:
            node = next((item for item in trace["nodes"] if item["id"] == ident), None)
            labels.append(node["title"][:42] if node else ident)
        print("  " + " -> ".join(labels))
    if trace["gaps"]:
        print(f"  gaps: {', '.join(trace['gaps'][:8])}")
    if trace["truncated"]:
        print("  truncated: the chain is wider than this trace; open a narrower node")
    return 0


def cmd_thread(args) -> int:
    action = args.thread_cmd
    if action == "list":
        threads = _thread_load_all()
        if args.json:
            print(json.dumps({"version": 1, "threads": threads}, indent=2))
            return 0
        if not threads:
            print("no curated threads")
            return 0
        for thread in threads:
            print(f"{thread['id']:28} {thread['title'][:56]}")
            print(f"  root {thread['root']} · {len(thread['links'])} link(s) · {thread['updated'][:10]}")
        return 0

    if action == "show":
        thread = _thread_find(args.id)
        if args.json:
            print(json.dumps(thread, indent=2))
            return 0
        print(f"# {thread['title']}")
        print(f"root: {thread['root']}")
        print(f"updated: {thread['updated']}")
        if thread.get("note"):
            print(f"\n{thread['note']}")
        for link in thread["links"]:
            print(f"\n  {link['source']} -> {link['target']} {link['kind']}")
            if link.get("note"):
                print(f"    {link['note']}")
        return 0

    if action == "save":
        graph_root = _graph_learnings_root(args.repo)
        graph = build_graph(graph_root)
        root = _graph_find_node(graph, args.root)
        title = (args.title or root["title"]).strip()
        ident = (args.id or slugify(title)[:64] or hashlib.sha1(title.encode()).hexdigest()[:10])
        path = _thread_path(ident)
        if path.exists() and not args.force:
            die(f"thread {ident!r} already exists (use --force to replace it)", 1)
        now = _thread_now()
        existing = _thread_parse(path) if path.exists() else None
        thread = {
            "id": ident,
            "title": title,
            "root": root["id"],
            "note": (args.note or "").strip(),
            "created": existing["created"] if existing else now,
            "updated": now,
            "graph": str(graph_root),
            "tags": args.tag if args.tag is not None else (existing["tags"] if existing else []),
            "links": existing["links"] if existing else [],
            "file": existing["file"] if existing else str(path),
        }
        _thread_write(thread)
        thread = _thread_parse(path) or thread
        if args.json:
            print(json.dumps(thread, indent=2))
        else:
            print(f"thread: {thread['id']} · {thread['title']}")
            print(f"  {_graph_display_path(path)}")
        return 0

    thread = _thread_find(args.id)
    if action == "remove":
        path = pathlib.Path(thread["file"])
        path.unlink(missing_ok=True)
        if args.json:
            print(json.dumps({"removed": thread["id"]}, indent=2))
        else:
            print(f"removed thread: {thread['id']}")
        return 0
    graph = build_graph(_graph_learnings_root(args.repo))
    source = _graph_find_node(graph, args.source)["id"]
    target = _graph_find_node(graph, args.target)["id"]
    kind = args.kind
    if kind not in _GRAPH_EDGE_KINDS:
        die(f"unknown edge kind {kind!r}; choose {', '.join(sorted(_GRAPH_EDGE_KINDS))}", 2)
    if action == "link":
        thread["links"] = [
            link for link in thread["links"]
            if not (link["source"] == source and link["target"] == target and link["kind"] == kind)
        ]
        thread["links"].append({
            "source": source,
            "target": target,
            "kind": kind,
            "note": (args.note or "").strip(),
        })
    elif action == "unlink":
        before = len(thread["links"])
        thread["links"] = [
            link for link in thread["links"]
            if not (link["source"] == source and link["target"] == target and link["kind"] == kind)
        ]
        if len(thread["links"]) == before:
            die("no matching curated link", 1)
    _thread_write(thread)
    thread = _thread_parse(_thread_path(thread["id"])) or thread
    if args.json:
        print(json.dumps(thread, indent=2))
    else:
        print(f"thread: {thread['id']} · {thread['title']} · {len(thread['links'])} link(s)")
    return 0


def build_graph(root: pathlib.Path) -> dict:
    nodes: dict = {}
    edges: dict = {}
    _graph_learning_nodes(root, nodes, edges)
    _graph_candidate_nodes(nodes, edges)
    _graph_decision_nodes(nodes, edges)
    _graph_principle_nodes(nodes, edges)
    _graph_thread_edges(nodes, edges, root)
    _graph_recompute_gaps(nodes, edges)

    scoped = [node for node in nodes.values() if node["kind"] in _GRAPH_COVERAGE_KINDS]
    traced = sum(1 for node in scoped if not node["is_gap"])
    gaps = len(scoped) - traced
    stats = {
        "nodes": len(nodes),
        "edges": len(edges),
        "traced": traced,
        "gaps": gaps,
        "coverage": round(traced / len(scoped), 3) if scoped else 0.0,
    }
    return {
        "version": 1,
        "generated_at": dt.datetime.now().isoformat(timespec="seconds"),
        "root": str(root),
        "nodes": sorted(nodes.values(), key=lambda n: (n["group"], n["title"].lower(), n["id"])),
        "edges": sorted(edges.values(), key=lambda e: (e["source"], e["target"], e["kind"])),
        "stats": stats,
    }


def cmd_graph(args) -> int:
    root = _graph_learnings_root(args.repo)
    graph = build_graph(root)
    if args.json:
        print(json.dumps(graph, indent=2))
        return 0
    stats = graph["stats"]
    print(f"graph: {stats['nodes']} nodes · {stats['edges']} edges · "
          f"{stats['traced']}/{stats['traced'] + stats['gaps']} traced · "
          f"{stats['gaps']} gap(s)")
    for node in graph["nodes"]:
        if node["is_gap"]:
            print(f"  gap  {node['kind']:9} {node['title'][:72]}  {node['anchor']}")
    return 0
