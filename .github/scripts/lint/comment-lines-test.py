#!/usr/bin/env python3
"""The cases comment-lines.py is held to: (before, after --fix)."""
import os
import subprocess
import sys
import tempfile

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "comment-lines.py")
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
TOP = "#!/usr/bin/env bash\n# What it does.\n"
SCRIPTS = [
    (TOP + "set -e\n\n# why\necho a # b\n", TOP + "set -e\n\necho a # b\n"),
    (TOP + "# shellcheck disable=SC2086\nb $c\n", TOP + "# shellcheck disable=SC2086\nb $c\n"),
    (TOP + "cat <<X\n# text\nX\n", TOP + "cat <<X\n# text\nX\n"),
    (TOP + "a='\n# text\n'\n", TOP + "a='\n# text\n'\n"),
    (TOP + "if a; then\n\t# why\n\t# shellcheck disable=SC2086\n\tb $c\nfi\n", TOP + "if a; then\n\t# shellcheck disable=SC2086\n\tb $c\nfi\n"),
]

failed = 0
with tempfile.TemporaryDirectory() as tmp:
    for name, before, want in [("a.yml", *c) for c in CASES] + [("a.sh", *c) for c in SCRIPTS]:
        path = os.path.join(tmp, name)
        with open(path, "w") as f:
            f.write(before)
        check = subprocess.run([sys.executable, SCRIPT, path], capture_output=True).returncode
        subprocess.run([sys.executable, SCRIPT, "--fix", path], check=True, capture_output=True)
        with open(path) as f:
            got = f.read()
        if got != want or check != (before != want):
            failed += 1
            print(f"{before!r} -> {got!r}, not {want!r} (check exited {check})")
    path = os.path.join(tmp, "long.sh")
    with open(path, "w") as f:
        f.write("#!/bin/bash\n" + "# more\n" * 2 + "a\n")
    if subprocess.run([sys.executable, SCRIPT, path], capture_output=True).returncode == 0:
        failed += 1
        print("a header of 2 lines passes")
total = len(CASES) + len(SCRIPTS) + 1
print(f"{total - failed} of {total} cases pass")
sys.exit(failed > 0)
