# zig-runner

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/Open-Blue/zig-runner/badge)](https://scorecard.dev/viewer/?uri=github.com/Open-Blue/zig-runner)

A self-hosted runner for GitHub Actions, Gitea and Forgejo, written in Zig. You install one program
on a Linux machine of yours, and it runs your workflows' jobs there.

- **No Docker needed.** Each step runs in a sandbox that the runner makes itself. Services and job
  containers work too, and so does `docker build` once you turn it on.
- **Reruns are fast.** The runner keeps what each step changed. Press "Re-run jobs" on the same day,
  and a step whose inputs are the same is replayed instead of run. A new run always runs it.
- **It protects the machine.** It takes a job only when there is memory for it, and refuses jobs
  from branches and events you did not name.

**Use it for** trusted jobs on machines you own.

**Do not use it for** running strangers' code beside anything you care about, or for macOS and
Windows jobs. A job that needs something the runner lacks fails in "Set up job", which says what.

## Quick start

You need a Linux machine (kernel 5.19 or later, x86_64 or arm64), root, about 40 GB of free disk,
and a repository you administer.

**1. Download the latest release.**

```sh
file=zig-runner-linux-$(uname -m)
url=https://github.com/Open-Blue/zig-runner/releases/latest/download
curl -fLO "$url/$file" -fLO "$url/SHA256SUMS"
sha256sum --check --ignore-missing SHA256SUMS && install -m 0755 "$file" zig-runner
```

**2. Set it up.**

```sh
sudo ./zig-runner setup --url https://github.com/OWNER/REPO
```

It gets a registration token with your `gh` login if you agree. Without `gh`, it opens the page on
GitHub to copy one from, or shows its address where there is no browser.

For Gitea or Forgejo, give your repository's page there, such as
`--url https://git.example.com/OWNER/REPO`. It finds out which of the two it is.

It checks the machine, registers the runner, and starts it as a service that comes back after a
reboot. It asks before it adds a firewall rule. If something is missing, it says what and stops. Run
it again to add another runner, for the same repository or another. With `--vm`, each runner gets
a [virtual machine of its own](docs/running.md#install).

**3. Send it a job.** Push this to `main` as `.github/workflows/hello.yml`:

```yaml
on: push
jobs:
  hello:
    runs-on: [self-hosted, zig]
    steps:
      - run: echo "Hello from $(hostname)"
```

It runs jobs from `main` and version tags only. Pull requests are refused until you
[choose otherwise](docs/running.md#choose-what-it-trusts).

## Where to go next

- **Run it:** [docs/running.md](docs/running.md), and [docs/gitea.md](docs/gitea.md) for Gitea and
  Forgejo. Settings are explained in [deploy/runner.env.example](deploy/runner.env.example).
- **Learn how it works:** [docs/README.md](docs/README.md) maps the parts, words and decisions.
- **Change it:** [CONTRIBUTING.md](CONTRIBUTING.md) and the [code of conduct](CODE_OF_CONDUCT.md).
- **Report a vulnerability:** [docs/SECURITY.md](docs/SECURITY.md).

## Origin and license

The runner began in [zig-actions-runner](https://github.com/Lementknight/zig-actions-runner). Code
comments that cite SPEC, DESIGN or STUDY mean [that project's
documents](https://github.com/Lementknight/zig-actions-runner/tree/7641a69/docs). See
[LICENSE](LICENSE), and [docs/THIRD_PARTY.md](docs/THIRD_PARTY.md) for vendored code.
