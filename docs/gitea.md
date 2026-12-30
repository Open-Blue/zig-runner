# Gitea and Forgejo

The runner can serve a Gitea or Forgejo instance instead of GitHub. This page says only what
differs. For the rest, read [running.md](running.md).

## Set it up

Follow the [quick start](../README.md#quick-start), with your repository's page on the instance:

```sh
sudo ./zig-runner setup --url https://git.example.com/OWNER/REPO
```

`setup` finds out whether it is Gitea or Forgejo, and opens the page that shows the registration
token, or gives its address. On Gitea, click **Create new Runner** there. On Forgejo, click **Show
registration token**, not "Create new runner". Paste the token, and the runner starts.

| `--url` | The runner takes jobs of |
|---|---|
| `https://git.example.com/OWNER/REPO` | That repository |
| `https://git.example.com/NAME` | Every repository of the organization, or of your own user |
| `https://git.example.com` | The whole instance, which needs an administrator |

**Without visiting the website,** paste an access token instead, or give it with `--token`. It needs
the write permission for that scope: `write:repository`, `write:organization`, `write:user` or
`write:admin`. `setup` uses it once and keeps neither token.

The instance must be at the root of its host, not under a path.

### By hand

In an [install by hand](running.md#install), put this in `/etc/zig-runner.env`, in place of
`GH_TOKEN` and `GH_SCOPE`:

```sh
RUNNER_PLATFORM=forgejo                    # or gitea
RUNNER_GITEA_URL=https://git.example.com   # no path after the host
RUNNER_GITEA_REGISTRATION_TOKEN=...
RUNNER_LABELS=self-hosted,linux,zig
RUNNER_TRUSTED_REFS=refs/heads/main
```

The registration token is under Actions, Runners, in the settings of the instance, an organization,
a user or a repository. It is needed once. The runner then keeps its own credentials in
`/var/lib/zig-runner`, and you can remove the token.

**With an access token** and a scope instead, the runner registers itself at its first start:

```sh
RUNNER_GITEA_API_TOKEN=...
RUNNER_GITEA_SCOPE=org:acme                # or repo:acme/app, user, admin
```

The access token needs the write permission for that scope, such as `write:organization`. It could
manage every runner there, so remove it once the runner has registered.

`zig-runner token --env-file=/etc/zig-runner.env --scope=org:acme` makes a registration token for
another machine.

Changing `RUNNER_LABELS` takes effect at the next restart. A label such as
`ubuntu-latest:docker://node:20` works, but the runner ignores the part after the name.

## Trust

The rules are [the same as on GitHub](running.md#choose-what-it-trusts). Reusable workflows are the
exception: before Gitea 28, the instance does not say which event started them, and the runner
refuses such jobs. Upgrade the instance if you can. Adding `workflow_call` to
`RUNNER_TRUSTED_EVENTS` also runs them, whatever event started them. So never do that on a runner
whose `RUNNER_TRUSTED_REFS` include pull requests.

## Where actions come from

| `uses:` | Fetched from |
|---|---|
| `owner/repo@ref` | The instance's default: github.com on Gitea, data.forgejo.org on Forgejo |
| `self:owner/repo@ref` | The instance |
| `https://host/owner/repo@ref` | That host, without a login |
| `$/path` | The workflow's own repository, at the job's commit |
| `./path` | The workspace |

## What differs inside a job

- **Tokens.** `secrets.GITHUB_TOKEN` is the instance's, so github.com refuses it with
  `HTTP 401: Bad credentials`. For steps that call github.com's API, make a fine-grained GitHub
  token with read access to public repositories. Store it as a secret, and pass it to those steps.
- **Third-party actions** get a token that can act for the job on the instance while the job runs.
  The instances' own runners do the same. Use only actions you trust.
- **`GITHUB_TOKEN` is not in the environment** by itself, unlike with Forgejo's runner. Pass it to
  the steps that need it.
- **Variables.** Gitea jobs also get `GITEA_ACTIONS`, and Forgejo jobs `FORGEJO_ACTIONS` with a
  `FORGEJO_` copy of most `GITHUB_` variables.
- **`actions/upload-artifact@v4`** refuses to run anywhere but on github.com. Use
  `https://code.forgejo.org/forgejo/upload-artifact@v4`, which works on both.
- **`actions/cache`** works. The runner keeps the caches on its own disk, so another machine does
  not see them. A fork's pull request has its own cache and cannot read the repository's.

A job can reach the instance, even one that runs on the same machine. If the instance's `ROOT_URL`
is a `localhost` address, artifacts fail: set it to the machine's network address.

## Choose jobs by memory

A runner normally takes whatever job the instance gives it, then waits until there is memory. On
Forgejo 15 and later, it can look at the waiting jobs first and take one that fits:

```sh
RUNNER_FORGEJO_JOB_PICK=repo:acme/app      # or org:acme, user, admin
RUNNER_FORGEJO_PEEK_TOKEN=...
```

The access token needs `read:repository`, and also `read:organization`, `read:user` or `read:admin`
to match the scope. If looking fails, the runner says so once and takes jobs the normal way.

**With several machines,** give each the same `RUNNER_CLUSTER_PEERS` list and its own
`RUNNER_CLUSTER_NAME`. A job then tends to go to a machine that has its caches, and one machine
keeps room for a large job that has waited. The number is the most memory in MB that one job could
have there:

```sh
RUNNER_CLUSTER_PEERS=big:12000,small:6000
RUNNER_CLUSTER_NAME=big
```

## What you see, and what to do

| What you see | What to do |
|---|---|
| `missing=RUNNER_GITEA_REGISTRATION_TOKEN` | Set the token, or the access token and scope. |
| `kind=gitea_runner_unknown` | The instance removed the runner. Set a new token and restart. |
| `kind=gitea_fetch_failed` | The instance does not answer. The runner tries again by itself. |
| `kind=forgejo_job_pick_failed` | Check the access token, its permissions and the Forgejo version. |
