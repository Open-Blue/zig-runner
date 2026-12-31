#!/usr/bin/env python3
"""Finds comments on a line of their own in YAML files and shell scripts. One at the end of a line may stay.

    comment-lines.py [--fix] [FILE...]    --fix removes them; no FILE means every tracked one

A shell script may start with a header: what it does, in one line.
"""
import os
import re
import runpy
import subprocess
import sys

PARSERS = runpy.run_path(os.path.join(os.path.dirname(__file__), "../ci/comment-only.py"))
HEADER_LINES = 1
COMMENT = re.compile(r"\s*#")
TRACKED = ["*.yml", "*.yaml", "*.sh", ".githooks/pre-commit", ".githooks/pre-push", ":!runner/vendor", ":!.github/tools/dockerfile_oracle"]
DIRECTIVE = re.compile(r"\s*#\s*(shellcheck|zizmor:|yaml-language-server:)")


def without(lines, remove):
    """The lines that stay, with no blank line left at the top or doubled by a removal."""
    kept, removed = [], False
    for number, line in enumerate(lines):
        if number in remove:
            removed = True
            continue
        doubled = removed and not line.strip() and (not kept or not kept[-1].strip())
        if not doubled:
            kept.append(line)
            removed = False
    return kept


def is_yaml(path):
    return path.endswith((".yml", ".yaml"))


def header(lines):
    """How many lines the comment at the top of a script takes, its `#!` line not counted."""
    first = 1 if lines and lines[0].startswith("#!") else 0
    rest = [n for n, line in enumerate(lines[first:]) if not line.startswith("#")]
    return first, rest[0] if rest else len(lines) - first


def comments(path, lines):
    """The numbers of the comment lines. A `#` line that is part of a value or a heredoc is not a comment."""
    parse = PARSERS["yaml" if is_yaml(path) else "shell"]
    start = 0 if is_yaml(path) else sum(header(lines))
    found = {n for n, line in enumerate(lines) if n >= start and COMMENT.match(line) and not DIRECTIVE.match(line)}
    before = parse("".join(lines))

    def same(remove):
        return parse("".join(without(lines, remove))) == before

    def removable(group):
        if not group or same(set(group)):
            return set(group)
        if len(group) == 1:
            return set()
        half = len(group) // 2
        return removable(group[:half]) | removable(group[half:])

    return removable(sorted(found))


def main(args):
    fix = "--fix" in args
    files = [a for a in args if a != "--fix"]
    if not files:
        listed = subprocess.run(["git", "ls-files", "-z", *TRACKED], check=True, capture_output=True, text=True)
        files = listed.stdout.split("\0")[:-1]
    total = long = 0
    for path in files:
        with open(path) as f:
            lines = f.readlines()
        first, count = header(lines)
        said = sum(not DIRECTIVE.match(line) for line in lines[first : first + count])
        if not is_yaml(path) and said > HEADER_LINES:
            long += 1
            print(f"{path}: its header is {said} lines, over {HEADER_LINES}: say less, or say it in docs/")
        found = comments(path, lines)
        total += len(found)
        if found and fix:
            with open(path, "w") as f:
                f.writelines(without(lines, found))
            print(f"{path}: removed {len(found)}")
        elif found:
            for n in sorted(found):
                print(f"{path}:{n + 1}: {lines[n].strip()}")
    print(f"comment-lines: {total} comment lines {'removed' if fix else 'found'} in {len(files)} files")
    if total and not fix:
        sys.exit("Remove them with .github/scripts/lint/comment-lines.py --fix")
    if long:
        sys.exit(1)


if __name__ == "__main__":
    main(sys.argv[1:])
