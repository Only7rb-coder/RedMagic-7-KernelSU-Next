#!/usr/bin/env python3
"""Append Kconfig lines or named sections to a kernel defconfig fragment.

Deduplicates symbols cleanly and supports `--prune` after all patches have been
applied so any undeclared Kconfig symbol is dropped with a clear warning instead
of causing Kconfig errors.

Usage:
    append_fragment.py <source-file> --dest <dest-fragment> [--section NAME] [--label NAME]
    append_fragment.py --prune --dest <dest-fragment> [--tree <kernel/common>]
"""

import argparse
import os
import re
import sys

SYMBOL_RE = re.compile(r"^(?:# )?(CONFIG_[A-Za-z0-9_]+)(?:=.*| is not set)$")
KCONFIG_ENTRY_RE = re.compile(r"^[ \t]*(?:menu)?config[ \t]+([A-Za-z0-9_]+)")
SECTION_RE = re.compile(r"^#\s*---\s*Section:\s*([A-Za-z0-9_-]+)\s*---$")


def read_symbols(path: str) -> dict[str, str]:
    symbols: dict[str, str] = {}
    if not os.path.exists(path):
        return symbols
    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            m = SYMBOL_RE.match(line)
            if m:
                symbols[m.group(1)] = line
    return symbols


def scan_declared_symbols(tree_root: str) -> set[str]:
    declared: set[str] = set()
    visited: set[str] = set()
    roots = [tree_root]
    parent = os.path.dirname(os.path.abspath(tree_root))
    for extra in ("KernelSU-Next", "KernelSU", "Baseband-guard", "NoMount"):
        cand = os.path.join(parent, extra)
        if os.path.isdir(cand):
            roots.append(cand)

    for base in roots:
        for dirpath, dirnames, filenames in os.walk(base, followlinks=True):
            real = os.path.realpath(dirpath)
            if real in visited:
                dirnames[:] = []
                continue
            visited.add(real)
            dirnames[:] = [d for d in dirnames if d not in {".git", "out", "bazel-out", "bazel-bin"}]
            for fname in filenames:
                if not fname.startswith("Kconfig"):
                    continue
                fpath = os.path.join(dirpath, fname)
                try:
                    with open(fpath, encoding="utf-8", errors="replace") as fh:
                        for line in fh:
                            m = KCONFIG_ENTRY_RE.match(line)
                            if m:
                                declared.add("CONFIG_" + m.group(1))
                except OSError:
                    continue
    return declared


def extract_lines(source_path: str, section: str | None) -> list[str]:
    if source_path == "-":
        raw_lines = sys.stdin.read().splitlines()
    else:
        with open(source_path, encoding="utf-8") as fh:
            raw_lines = fh.read().splitlines()

    if section is None:
        return raw_lines

    out: list[str] = []
    in_section = False
    found = False
    for raw in raw_lines:
        m = SECTION_RE.match(raw.strip())
        if m:
            if m.group(1) == section:
                in_section = True
                found = True
            else:
                in_section = False
            continue
        if in_section:
            out.append(raw)
    if not found:
        sys.exit(f"ERROR: section '{section}' not found in {source_path}")
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("source", nargs="?", help="Source fragment path or '-' for stdin")
    ap.add_argument("--dest", required=True, help="Destination fragment path")
    ap.add_argument("--section", default=None, help="Optional named section inside source")
    ap.add_argument("--label", default=None, help="Label for build logs")
    ap.add_argument("--prune", action="store_true", help="Drop symbols not declared in Kconfig")
    ap.add_argument("--tree", default=".", help="Kernel common root for --prune")
    args = ap.parse_args()

    if args.prune:
        existing = read_symbols(args.dest)
        declared = scan_declared_symbols(args.tree)
        if not declared:
            print("WARNING: no Kconfig files found; skipping prune", file=sys.stderr)
            return 0
        kept: dict[str, str] = {}
        dropped = 0
        for sym, line in existing.items():
            if sym in declared:
                kept[sym] = f"# {sym} is not set" if line.endswith("=n") else line
            else:
                print(f"WARNING: prune dropped undeclared symbol {sym} ({line})")
                dropped += 1
        with open(args.dest, "w", encoding="utf-8") as fh:
            fh.write("\n".join(kept.values()) + "\n")
        print(f"prune -> {args.dest}: kept={len(kept)}, dropped={dropped}")
        return 0

    if not args.source:
        sys.exit("ERROR: provide a source fragment or --prune")

    label = args.label or args.section or os.path.basename(args.source)
    symbols = read_symbols(args.dest)
    added = overridden = 0

    for raw in extract_lines(args.source, args.section):
        item = raw.strip()
        if not item or (item.startswith("#") and "is not set" not in item):
            continue
        m = SYMBOL_RE.match(item)
        if not m:
            continue
        sym = m.group(1)
        if item.endswith("=n"):
            item = f"# {sym} is not set"
        if sym in symbols:
            if symbols[sym] != item:
                print(f"note: {label} overrides {sym}: {symbols[sym]} -> {item}")
                overridden += 1
            symbols[sym] = item
        else:
            symbols[sym] = item
            added += 1

    os.makedirs(os.path.dirname(os.path.abspath(args.dest)), exist_ok=True)
    with open(args.dest, "w", encoding="utf-8") as fh:
        fh.write("\n".join(symbols.values()) + "\n")
    print(f"{label} -> {args.dest}: +{added} new, {overridden} overridden, {len(symbols)} total")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
