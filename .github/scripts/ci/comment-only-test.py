#!/usr/bin/env python3
"""The cases comment-only.py and changes.sh are held to: (path, before, after, only comments?)."""
import os
import subprocess
import sys
import tempfile

SCRIPTS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STEP = "jobs:\n  a:\n    steps:\n      - run: |\n          %s\n"
CASES = [
    ("a.sh", "#!/bin/sh\n# why\necho a # b\n", "#!/bin/sh\n\necho a\n", True),
    ("a.sh", "echo a\n", "echo b\n", False),
    ("a.sh", "#!/bin/sh\necho\n", "#!/bin/bash\necho\n", False),
    ("a.sh", "cat <<X\n# text\nX\n", "cat <<X\nX\n", False),
    ("a.sh", "a='\n# text\n'\n", "a='\n'\n", False),
    ("a.sh", "echo a \\\n  # why\necho b\n", "echo a \\\n  echo b\n", False),
    ("a.sh", "echo a#b\n", "echo a\n", False),
    ("a.sh", "# why\nif x\n", "if x\n", False),  # bash cannot parse either
    ("w.yml", "# why\non: push # when\n", "on: push\n", True),
    ("w.yml", "on: push\n", "on: pull_request\n", False),
    ("w.yml", "a: 1\n", "a: '1'\n", False),
    ("w.yml", "a: '#b'\n", "a: ''\n", False),
    ("w.yml", "text: |\n  # kept\n  a\n", "text: |\n  a\n", False),
    ("w.yml", "# why\na: [\n", "a: [\n", False),
    ("w.yml", STEP % "# why\n          echo a", STEP % "echo a", True),
    ("w.yml", STEP % "echo a", STEP % "echo b", False),
    ("w.yml", STEP % "echo a", STEP % "# ${{ github.head_ref }}\n          echo a", False),
    ("w.yml", "shell: python\n" + STEP % "# why\n          a", "shell: python\n" + STEP % "a", False),
    ("w.yml", "shell: bash\n" + STEP % "# why\n          a", "shell: bash\n" + STEP % "a", True),
    ("a.zig", "// why\nconst a = 1;\n", "const a = 1;\n", True),
    ("a.zig", "const a =\n    \\\\// text\n;\n", "const a =\n    \\\\\n;\n", False),
    ("a.zig", 'const a = "//b";\n', 'const a = "//c";\n', False),
    ("a.py", "# why\n", "\n", False),  # no parser for it
    ("a.sh", None, "# new\n", False),
    ("a.sh", "# old\n", None, False),
    ("docs/a.md", "a\n", "b\n", True),
    ("README.md", "a\n", "b\n", True),
    ("runner/a.md", "a\n", "b\n", False),
]


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout.strip()


def commit(path, text, mode=0o600):
    git("rm", "-rq", "--ignore-unmatch", ".")
    if text is not None:
        os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
        os.chmod(path, mode)
        git("add", path)
    git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "t")
    return git("rev-parse", "HEAD")


def code(base, head):
    env = {k: v for k, v in os.environ.items() if k != "GITHUB_OUTPUT"}
    run = subprocess.run([".github/scripts/ci/changes.sh", base, head], capture_output=True, text=True, env=env)
    return run.stdout.strip() != "code=false"


def native(base, head):
    with tempfile.NamedTemporaryFile("r") as out:
        env = {**os.environ, "GITHUB_OUTPUT": out.name}
        subprocess.run([".github/scripts/ci/changes.sh", base, head], check=True, capture_output=True, env=env)
        return out.read().split("native=")[1].strip()


failed = 0
os.environ["GIT_CONFIG_GLOBAL"] = "/dev/null"  # not this machine's git settings (signed commits, hooks)
with tempfile.TemporaryDirectory() as repo:
    os.chdir(repo)
    git("init", "-q")
    git("config", "maintenance.auto", "false")  # nothing in the background when the directory goes
    # Ignored, not committed: each case's commits hold its own file and nothing else.
    os.makedirs(".github")
    os.symlink(SCRIPTS, ".github/scripts")
    with open(".git/info/exclude", "w") as f:
        f.write(".github\n")
    results = [(c, not code(commit(c[0], c[1]), commit(c[0], c[2]))) for c in CASES]
    mode = commit("a.sh", "# why\necho\n"), commit("a.sh", "echo\n", 0o700)
    results.append((("a.sh", "a changed mode", "", False), not code(*mode)))
    same = commit("a.sh", "echo\n")
    for path, text, want in (
        ("runner/src/native/a.zig", "const a = 1;\n", "true"),
        ("runner/src/a.zig", "const a = 1;\n", "false"),
        ("docs/a.md", "a\n", "false"),
    ):
        git("checkout", "-q", same)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
        git("add", path)
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "t")
        results.append(((path, "native code", "", want), native(same, "HEAD")))
    git("checkout", "-q", same)
    results.append((("(nothing)", "native, no file changed", "", "true"), native(same, same)))
    results.append((("(nothing)", "no file changed", "", False), not code(same, same)))
    for (path, before, after, want), got in results:
        if got != want:
            failed += 1
            print(f"{path}: {before!r} -> {after!r}: only comments {got}, not {want}")
print(f"{len(results) - failed} of {len(results)} cases pass")
sys.exit(failed > 0)
