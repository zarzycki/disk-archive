#!/usr/bin/env python3
"""Find files with identical hashes across two hashes_*.txt files from parallel_hash.sh."""

import re
import sys
import argparse
from pathlib import Path
from collections import defaultdict

# <hash>  path/to/file | size: 12345 bytes | modified: 2026-01-01 12:00:00
# xxhsum/sha256sum prefix the hash with '\' when the filename contains escaped characters
LINE_RE = re.compile(r'^\\?(\S+)  (.+?) \| size: (\S+) bytes \| modified: (.*)$')
# Legacy macOS md5 format: MD5 (path/to/file) = <hash> | size: ...
MD5_RE = re.compile(r'^MD5 \((.+)\) = (\S+) \| size: (\S+) bytes \| modified: (.*)$')


def parse_hash_file(path):
    """Return {hash: [(path, size, modified), ...]} for one hash file."""
    entries = defaultdict(list)
    bad = 0
    with open(path, encoding='utf-8', errors='replace') as fh:
        for line in fh:
            line = line.rstrip('\n')
            if not line.strip():
                continue
            m = LINE_RE.match(line)
            if m:
                h, fpath, size, modified = m.groups()
            else:
                m = MD5_RE.match(line)
                if not m:
                    bad += 1
                    continue
                fpath, h, size, modified = m.groups()
            size = int(size) if size.isdigit() else None
            entries[h.lower()].append((fpath, size, modified))
    if bad:
        print(f"Warning: {bad} unparseable line(s) skipped in {path}", file=sys.stderr)
    return entries


def human(b):
    if b is None:
        return "N/A"
    for unit, scale in [('T', 1e12), ('G', 1e9), ('M', 1e6), ('K', 1e3)]:
        if b >= scale:
            return f"{b / scale:.1f}{unit}"
    return f"{b:.0f}B"


def label_for(path):
    """hashes_CPT01.txt -> CPT01"""
    stem = Path(path).stem
    return stem[len("hashes_"):] if stem.startswith("hashes_") else stem


def main():
    parser = argparse.ArgumentParser(description="Find files with identical hashes across two hash files.")
    parser.add_argument("file_a", help="First hashes_*.txt file")
    parser.add_argument("file_b", help="Second hashes_*.txt file")
    parser.add_argument("--out", help="Write report to this file instead of stdout")
    args = parser.parse_args()

    for f in (args.file_a, args.file_b):
        if not Path(f).is_file():
            print(f"Error: '{f}' does not exist or is not a file.", file=sys.stderr)
            sys.exit(1)

    a = parse_hash_file(args.file_a)
    b = parse_hash_file(args.file_b)
    name_a, name_b = label_for(args.file_a), label_for(args.file_b)
    if name_a == name_b:
        name_a, name_b = args.file_a, args.file_b

    # Hashes from different tools (e.g. xxhsum vs md5) have different lengths and will never match
    len_a = {len(h) for h in a}
    len_b = {len(h) for h in b}
    if len_a and len_b and not (len_a & len_b):
        print(f"Warning: hash lengths differ ({sorted(len_a)} vs {sorted(len_b)}); "
              "the files were likely made with different hash tools, so nothing will match.",
              file=sys.stderr)

    shared = set(a) & set(b)

    def group_size(h):
        sizes = [s for _, s, _ in a[h] + b[h] if s is not None]
        return max(sizes) if sizes else 0

    # Largest files first, since those matter most for freeing space
    ordered = sorted(shared, key=lambda h: (-group_size(h), h))

    width = max(len(name_a), len(name_b))
    lines = []
    for h in ordered:
        lines.append(f"{h}  ({human(group_size(h))})")
        for fpath, _, modified in sorted(a[h]):
            lines.append(f"  {name_a:<{width}}  {fpath}  [{modified}]")
        for fpath, _, modified in sorted(b[h]):
            lines.append(f"  {name_b:<{width}}  {fpath}  [{modified}]")
        lines.append("")

    files_a = sum(len(a[h]) for h in shared)
    files_b = sum(len(b[h]) for h in shared)
    bytes_b = sum(s or 0 for h in shared for _, s, _ in b[h])
    total_a = sum(len(v) for v in a.values())
    total_b = sum(len(v) for v in b.values())

    lines += [
        "Summary",
        f"  {name_a}: {total_a} files hashed, {files_a} have a match in {name_b}",
        f"  {name_b}: {total_b} files hashed, {files_b} have a match in {name_a}",
        f"  Unique shared hashes: {len(shared)}",
        f"  Size of matched files in {name_b}: {human(bytes_b)} ({bytes_b} bytes)",
    ]

    report = "\n".join(lines) + "\n"
    if args.out:
        Path(args.out).write_text(report)
        print(f"Saved: {args.out}")
    else:
        sys.stdout.write(report)


if __name__ == "__main__":
    main()
