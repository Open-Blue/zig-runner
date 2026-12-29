# For agents

[CONTRIBUTING.md](CONTRIBUTING.md) has the commands and the rules, for people and agents alike. This
page is what agents have got wrong here.

## Before you change anything

- Read the decisions behind the file: `.github/scripts/lint/docs.sh why PATH`.
- Look for the whole class of the bug, not the one case: every caller, and the code beside it that
  makes the same assumption. One pull request fixes them all, not a chain of them.
- Search for what already does it. Most helpers exist.

## Tests

- Write one test first and see it fail for the reason you expect.
- When you are done, switch your change off and see each new test fail. A test that passes either
  way, or skips itself, proves nothing.
- Check outcomes, never how long something took. Don't add a retry, a longer limit or a skip to
  get past a failure: find its cause.
- Never lower a baseline or `ZIG_TEST_MIN_PASSED` to pass, unless the change is meant to, and the
  pull request says why.

## What you write

- As little as does the job. No option, layer or script for a need nobody has yet.
- A comment says why, in one line, where the code cannot. A script's header is one line.
- Replacing something means deleting the old one in the same pull request.
- No machine names, addresses or other private details, in files, commits or pull requests.

## Before you say it is done

- Say what you ran and what it printed. Say what you did not run.
- Have it reviewed by a new agent that has not seen your reasoning, with
  [.claude/agents/reviewer.md](.claude/agents/reviewer.md) as its instructions. Give it the diff and
  the pull request's text, nothing else. Answer each finding in the pull request.
- Don't merge, tag, or change a ruleset, a secret or a setting. Those are the maintainer's.
- Never use `--no-verify`. A vulnerability goes where [docs/SECURITY.md](docs/SECURITY.md) says,
  never in a public issue or pull request.
