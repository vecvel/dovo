#!/usr/bin/env python3
"""Removes internal planning notes from source comments in a release tree.

Run on an exported copy of the repository, never on a working branch:

    python3 -I strip_notes.py <tree>

Only comment lines change, never code: ticket and owner markers in file headers, and short
parentheticals that point at planning docs, ticket ids or decision dates. A line left empty by
that is dropped. Prints how many files and lines changed.
"""

import os
import re
import sys

SLASH = {".dart", ".swift", ".kt", ".kts", ".java", ".rs", ".c", ".h", ".cc", ".cpp", ".m", ".mm",
         ".js", ".mjs", ".ts", ".gradle", ".metal"}
HASH = {".py", ".sh", ".rb", ".yml", ".yaml", ".toml", ".cmake", ".podspec", ".ps1"}
HASH_NAMES = {"Fastfile", "Podfile", "Gemfile", "Appfile", "Deliverfile", "Matchfile", "CMakeLists.txt"}
SKIP_DIRS = {".git", "build", ".dart_tool", "Pods", "node_modules", "target", "third_party"}

HEADER = re.compile(r"^\s*(?://+|#)\s*(OWNER|EXTENDED|SPLIT FROM|ORIGIN)\s*:")
TICKET = r"[A-Z][A-Z0-9]{1,6}-[0-9]{1,3}[A-Za-z0-9]?"
PARENS = [
    re.compile(r"\s*\((?:[Oo]wner|[Oo]wner request|[Oo]wner decision|[Oo]wner rule)\b[^()]*\d{4}-\d{2}-\d{2}[^()]*\)"),
    re.compile(r"\s*\((?:[Ss]ee\s+)?docs/[^()]*\)"),
    re.compile(r"\s*\((?:DESIGN_SYSTEM|ARCH(?:ITECTURE)?|BUILD_PLAN|NATIVE_ENGINE|ENGINE_TODO|CI_LANES)\b[^()]*\)"),
    re.compile(r"\s*\(" + TICKET + r"(?:\s*(?:,|/|and|&)\s*" + TICKET + r")*\)"),
    re.compile(r"\s*\(§[^()]*\)"),
]
DOC_ONLY = re.compile(r"^(?:see\s+)?docs/\S+(?:\s+§[\d.]+)?\.?$", re.IGNORECASE)


def comment_prefix(line, hash_style, star=True):
    """The comment marker the line starts with, or None when the line is code."""
    s = line.lstrip()
    if hash_style:
        if s.startswith("#!") or not s.startswith("#"):
            return None
        return "#"
    # A leading "*" is a block comment's middle line, except in Rust, where a wrapped
    # multiplication can start a line.
    for p in ("///", "//", "/*", "*") if star else ("///", "//", "/*"):
        if s.startswith(p):
            return p
    return None


def clean_comment(line, prefix):
    indent = line[: len(line) - len(line.lstrip())]
    body = line.lstrip()[len(prefix):]
    text = body
    for p in PARENS:
        text = p.sub("", text)
    if DOC_ONLY.match(text.strip()):
        text = ""
    if text == body:
        return line, False
    if text.strip() == "" and body.strip() != "":
        return None, True
    return indent + prefix + text.rstrip(), True


def process(path, hash_style, star=True):
    with open(path, encoding="utf-8") as f:
        original = f.read()
    lines = original.split("\n")
    out = []
    changed = 0
    i = 0
    dropped_header = False
    while i < len(lines):
        line = lines[i]
        prefix = comment_prefix(line, hash_style, star)
        if prefix is not None and HEADER.match(line):
            depth = line.count("(") - line.count(")")
            i += 1
            changed += 1
            while depth > 0 and i < len(lines) and comment_prefix(lines[i], hash_style, star) is not None:
                depth += lines[i].count("(") - lines[i].count(")")
                i += 1
                changed += 1
            dropped_header = True
            continue
        if dropped_header:
            dropped_header = False
            # A bare separator left behind the removed markers goes too.
            if prefix is not None and line.strip() in ("//", "#") and (not out or out[-1].strip() in ("", "//", "#")):
                i += 1
                changed += 1
                continue
        if prefix is not None:
            new, did = clean_comment(line, prefix)
            if did:
                changed += 1
                if new is None:
                    i += 1
                    continue
                line = new
        out.append(line)
        i += 1
    if changed:
        text = "\n".join(out)
        # Nothing left above the first line of a file that only had markers on top.
        text = text.lstrip("\n") if original.startswith(("//", "#")) and not original.startswith("#!") else text
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
    return changed


def main():
    root = sys.argv[1]
    files = lines = 0
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for name in filenames:
            ext = os.path.splitext(name)[1]
            if ext in SLASH:
                hash_style = False
            elif ext in HASH or name in HASH_NAMES:
                hash_style = True
            else:
                continue
            path = os.path.join(dirpath, name)
            try:
                n = process(path, hash_style, star=ext != ".rs")
            except UnicodeDecodeError:
                continue
            if n:
                files += 1
                lines += n
    print(f"notes removed: {lines} lines in {files} files")


if __name__ == "__main__":
    main()
