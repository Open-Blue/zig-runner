#!/usr/bin/env python3
"""The cases yaml-comments.py is held to: (before, after --fix)."""
import os
import subprocess
import sys
import tempfile

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "yaml-comments.py")
STEP = "steps:\n  - run: |\n"
CASES = [
    ("# why\n\non: push # when\n", "on: push # when\n"),
    ("a: 1\n\n# why\n\nb: 2\n", "a: 1\n\nb: 2\n"),
    ("a: 1\n\n\nb: 2\n", "a: 1\n\n\nb: 2\n"),
    ("a:\n  # why\n  - '# b'\n", "a:\n  - '# b'\n"),
    ("text: |\n  # a value\n", "text: |\n  # a value\n"),
    (STEP + "      # why\n      echo a\n", STEP + "      echo a\n"),
    (STEP + "      # why\n      cat <<X\n      # text\n      X\n", STEP + "      cat <<X\n      # text\n      X\n"),
    (STEP + "      # shellcheck disable=SC2086\n      echo $a\n", STEP + "      # shellcheck disable=SC2086\n      echo $a\n"),
]

failed = 0
with tempfile.TemporaryDirectory() as tmp:
    path = os.path.join(tmp, "a.yml")
    for before, want in CASES:
        with open(path, "w") as f:
            f.write(before)
        check = subprocess.run([sys.executable, SCRIPT, path], capture_output=True).returncode
        subprocess.run([sys.executable, SCRIPT, "--fix", path], check=True, capture_output=True)
        with open(path) as f:
            got = f.read()
        if got != want or check != (before != want):
            failed += 1
            print(f"{before!r} -> {got!r}, not {want!r} (check exited {check})")
print(f"{len(CASES) - failed} of {len(CASES)} cases pass")
sys.exit(failed > 0)
