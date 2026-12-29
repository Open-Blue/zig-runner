# zig-runner

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/Open-Blue/zig-runner/badge)](https://scorecard.dev/viewer/?uri=github.com/Open-Blue/zig-runner)

A self-hosted runner for GitHub Actions, Gitea and Forgejo, written in Zig. You install one program
on a Linux machine of yours, and it runs your workflows' jobs there.

- **No Docker needed.** Each step runs in a sandbox that the runner makes itself. Services and job
  containers work too, and so does `docker build` once you turn it on.
- **Reruns are fast.** The runner keeps what each step changed. A step whose inputs are the same is
  replayed instead of run.
- **It protects the machine.** It takes a job only when there is memory for it, and refuses jobs
  from branches and events you did not name.

**Use it for** trusted jobs on machines you own.

**Do not use it for** running strangers' code beside anything you care about, or for macOS and
Windows jobs. A job that needs something the runner lacks fails in "Set up job", which says what.

## Quick start

You need a Linux machine (kernel 5.19 or later, x86_64 or arm64), root, about 40 GB of free disk,
and a repository you administer.

**1. Install the latest release and the example settings.**

```sh
git clone https://github.com/Open-Blue/zig-runner && cd zig-runner
file=zig-runner-linux-$(uname -m)
url=https://github.com/Open-Blue/zig-runner/releases/latest/download
curl -fLO "$url/$file" -fLO "$url/SHA256SUMS"
sha256sum --check --ignore-missing SHA256SUMS
sudo install -m 0755 "$file" /usr/local/bin/zig-runner
sudo install -m 0600 deploy/runner.env.example /etc/zig-runner.env
```

**2. Check the machine.** This changes nothing.

```sh
sudo zig-runner --check --env-file=/etc/zig-runner.env
```

The last line should be `check: ready`. A new machine often fails `forward-policy`, because it has
no firewall yet: [Check the machine](docs/running.md#check-the-machine) has the two commands to run.

**3. Give it a token.** Make a [fine-grained
token](https://github.com/settings/personal-access-tokens/new) for your repository, with the
permission "Administration: Read and write". Put it in the settings as `GH_TOKEN`, and the
repository as `GH_SCOPE=owner/repo`:

```sh
sudoedit /etc/zig-runner.env
```

**4. Start it.**

```sh
sudo install -m 0644 deploy/zig-runner.service /etc/systemd/system/
sudo systemctl enable --now zig-runner
journalctl -u zig-runner -f
```

**5. Send it a job.** Push this to `main` as `.github/workflows/hello.yml`:

```yaml
on: push
jobs:
  hello:
    runs-on: [self-hosted, zig]
    steps:
      - run: echo "Hello from $(hostname)"
```

The example settings run jobs from `main` and version tags only. Pull requests are refused until you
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
