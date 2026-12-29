---
status: accepted
date: 2026-10-26
governs: [Expressions, Logs]
issues: [46, 50, 53, 56]
---

# 2. GitHub's behaviour is ported to Zig and compared with another implementation

## Why

A workflow must give the same answer here as on GitHub. Something close is not enough. Our first
regular expressions agreed with .NET, which GitHub's runner uses for problem matchers, on 1,016 of
2,077 patterns. `hashFiles()` first used a ready-made file search, and it missed files and could
not give GitHub's hash.

## Decision

The runner has its own Zig versions of expressions, YAML, `hashFiles()` and problem matchers. Every
week `compare.yml` compares each with the implementation it follows, on random input. Node, .NET and
Go run only in those tests, never in the runner. We rejected near equivalents, because every
difference is a bug someone meets in a workflow.

## What follows

- A new port comes with a comparison in `.github/scripts/compare/` and seeds for the fuzzer in
  `runner/src/testing/fuzz.zig`: a crash in a parser takes down every job of the process.
- A reference stays at the version GitHub's runner uses. A newer one is just another answer.
- Expressions are compared weekly with Gitea's evaluator, which is not GitHub's, and on every
  change with GitHub's own test cases (`expr-conformance.sh`).
