#!/usr/bin/env python3
"""Finds comments on a line of their own in YAML files. A comment after a value may stay.

    yaml-comments.py [--fix] [FILE...]    --fix removes them; no FILE means every tracked YAML file
"""
import os
import re
import runpy
import subprocess
import sys

parse = runpy.run_path(os.path.join(os.path.dirname(__file__), "../ci/comment-only.py"))["yaml"]
COMMENT = re.compile(r"\s*#")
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


def comments(lines):
    """The numbers of the comment lines. A `#` line that is part of a value is not a comment."""
    found = {n for n, line in enumerate(lines) if COMMENT.match(line) and not DIRECTIVE.match(line)}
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
        listed = subprocess.run(["git", "ls-files", "-z", "*.yml", "*.yaml"], check=True, capture_output=True, text=True)
        files = listed.stdout.split("\0")[:-1]
    total = 0
    for path in files:
        with open(path) as f:
            lines = f.readlines()
        found = comments(lines)
        total += len(found)
        if found and fix:
            with open(path, "w") as f:
                f.writelines(without(lines, found))
            print(f"{path}: removed {len(found)}")
        elif found:
            for n in sorted(found):
                print(f"{path}:{n + 1}: {lines[n].strip()}")
    print(f"yaml-comments: {total} comment lines {'removed' if fix else 'found'} in {len(files)} files")
    if total and not fix:
        sys.exit("Remove them with .github/scripts/lint/yaml-comments.py --fix")


if __name__ == "__main__":
    main(sys.argv[1:])
