#!/usr/bin/env python3
"""Whether a file is the same in two commits but for its comments.

    comment-only.py BASE HEAD PATH    exit 0: only comments (or nothing); 1: code, or cannot tell

Each side is parsed and the results compared, so a `#` in a heredoc or a string is not taken for a
comment. changes.sh asks this of each file that is not documentation.
"""
import re
import subprocess
import sys


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def shell(text):
    """The script as bash prints it once parsed (it runs nothing), or as it is if bash cannot."""
    # In braces: on its own, a script is printed with blank lines where comments were.
    bash = subprocess.run(["bash", "--pretty-print"], input="{\n" + text + "\n}", capture_output=True, text=True)
    if bash.returncode:
        return text
    # The parser drops two things that are not comments: the interpreter, and what GitHub puts in
    # place of ${{ }} before bash sees the script, even in a comment.
    return re.findall(r"\A#!.*", text), re.findall(r"\$\{\{.*?\}\}", text, re.S), bash.stdout


def yaml(text):
    """The document as nested tuples, its `run:` scripts parsed as bash."""
    from yaml import MappingNode, SequenceNode, compose

    other_shell = re.search(r"\bshell:\s*(?!bash\b)", text)

    def tree(node, key=None):
        if isinstance(node, MappingNode):
            return [(tree(k), tree(v, k.value)) for k, v in node.value]
        if isinstance(node, SequenceNode):
            return [tree(item) for item in node.value]
        script = key == "run" and not other_shell
        return node.tag, shell(node.value) if script else node.value

    return tree(compose(text))


def zig(text):
    """The lines that are not comments. A line of a multi-line string starts with two backslashes."""
    return [line for line in text.splitlines() if line.strip() and not line.lstrip().startswith("//")]


def parser(path):
    if path.endswith(".sh") or path in (".githooks/pre-push", ".githooks/pre-commit"):
        return shell
    if path.endswith((".yml", ".yaml")):
        return yaml
    if path.endswith((".zig", ".zon")):
        return zig
    return None


def comment_only(base, head, path):
    change = git("--literal-pathspecs", "diff", "--raw", "--no-renames", "--abbrev=40", base, head, "--", path).split()
    old_mode, new_mode, old, new, status = change[:5]
    parse = parser(path)
    if status != "M" or old_mode != ":" + new_mode or not parse:
        return False
    return parse(git("cat-file", "blob", old)) == parse(git("cat-file", "blob", new))


if __name__ == "__main__":
    try:
        sys.exit(0 if comment_only(*sys.argv[1:]) else 1)
    except Exception as why:  # anything it cannot read is code
        sys.exit(f"comment-only: {sys.argv[-1]}: {why}")
