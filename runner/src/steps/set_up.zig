//! "Set up job": the base container the job's steps start from (the image, provisioning of the
//! default image, the workspace, package cache volumes and the job's env), built in one query
//! with the job's actions loaded, and the `Exec` the steps run with.

const std = @import("std");
const builtin = @import("builtin");
const job_mod = @import("../job.zig");
const expr = @import("../expr.zig");
const trust = @import("../trust.zig");
const config = @import("../config.zig");
const zig_release = @import("../zig_release.zig");
const JobLog = @import("JobLog.zig");
const Evaluator = @import("Evaluator.zig");
const Exec = @import("Exec.zig");
const Secrets = @import("../steps.zig").Secrets;
const Options = @import("../steps.zig").Options;
const StepResult = @import("../steps.zig").StepResult;
const Result = @import("../steps.zig").Result;
const containsSecret = @import("../steps.zig").containsSecret;
const logSteps = @import("../steps.zig").logSteps;
const finish = @import("../steps.zig").finish;
const ubuntu = @import("ubuntu.zig");
const resolveImage = @import("../steps.zig").resolveImage;
const work_root = @import("../steps.zig").work_root;
const runner_user = @import("../steps.zig").runner_user;
const runner_home = @import("../steps.zig").runner_home;
const docker_home = @import("../steps.zig").docker_home;
const Backend = @import("../native/Backend.zig");
const container_options = @import("../native/container_options.zig");
const testStep = @import("../testing/steps.zig").testStep;
const testJob = @import("../testing/steps.zig").testJob;
const usesStep = @import("../testing/steps.zig").usesStep;

const Allocator = std.mem.Allocator;

/// What the default images (`ubuntu.zig`, pinned by digest) get before a job: what workflows written for GitHub's
/// `ubuntu-latest` most often assume without a setup action. `sudo` (steps run as `runner_user`, as
/// on GitHub, and many call `sudo apt-get`), compilers and `make`, Python with pip and venv (and
/// `python`), `psql` for a Postgres service, archive and transfer tools, and what composite actions
/// often use (`jq`, `curl`); and then `Tools` (Node.js, Yarn, Maven, the Docker CLI and
/// buildx, gh, PowerShell). Installed once per store: the native backend keeps the provisioned
/// base, and the pre-warm builds it before the first job.
///
/// The packages are not pinned: they come from the archive on the day this exec runs,
/// so the seed is "image-pinned, packages from the archive on build date". Pinning `pkg=version`
/// breaks provisioning within weeks, as noble-updates and noble-security list only their latest
/// versions; snapshot.ubuntu.com serves amd64 only (not ubuntu-ports, which arm64 installs from).
/// The pre-warm logs a fingerprint of what got installed (`package_fingerprint_script`), so a
/// seed is identifiable.
const provision_packages = [_][]const u8{
    "git",            "git-lfs",     "ca-certificates", "curl",              "wget",
    "xz-utils",       "bzip2",       "zstd",            "zip",               "unzip",
    "jq",             "sudo",        "gnupg",           "openssh-client",    "rsync",
    "file",           "lsb-release", "tzdata",          "build-essential",   "pkg-config",
    "python3",        "python3-pip", "python3-venv",    "python-is-python3", "postgresql-client",
    "netcat-openbsd", "procps",
    // In GitHub's image, though its list of apt packages does not name it (the base it is built
    // from has it). mendhak/docker-http-https-echo's tests.sh, green on ubuntu-latest, does its
    // arithmetic with it, and stopped at `bc: command not found` here (the compatibility sweep,
    // 2026-12-27).
         "bc",
    // The headers and libraries that native addons and builds most often link, as GitHub's image
    // has them: libpq (`pg_config`, node-postgres's `pg-native`), zlib (`libz.a`, GraalVM's
    // native-image), OpenSSL, libffi, libyaml and SQLite (Ruby's, Python's and Node's native
    // gems and modules).
                 "libpq-dev",         "zlib1g-dev",
    "libssl-dev",     "libffi-dev",  "libyaml-dev",     "libsqlite3-dev",
    // A display for browser tests (`xvfb-run`, which needs xauth), PowerShell's ICU, and what
    // MariaDB's client links. GitHub's image has each.
       "xvfb",
    "xauth",          "libncurses6",
    // What a browser that a job downloads links (Cypress's Electron, Playwright's and Puppeteer's
    // Chromium): GitHub's image has these through the browsers it ships. No browser is here.
    "libgtk-3-0t64",   "libgbm1",           "libnss3",
    "libasound2t64",
    // Small tools of GitHub's that workflows call without installing them.
     "acl",         "autoconf",        "automake",          "bison",
    "brotli",         "flex",        "iproute2",        "iputils-ping",      "libtool",
    "lz4",            "m4",          "net-tools",       "parallel",          "patchelf",
    "pigz",           "shellcheck",  "sqlite3",         "sshpass",           "telnet",
    "time",           "tree",        "yamllint",        "zsync",
    // C and C++ builds beside GCC. `cc` stays GCC.
                "cmake",
    "ninja-build",    "clang",
};

/// What each release has under a name of its own: PowerShell's ICU, `dig`, `7z`, and the JDK that
/// is GitHub's default there (`Java`).
fn releasePackages(comptime r: ubuntu.Release) []const []const u8 {
    return switch (r) {
        .noble => &.{ "libicu74", "dnsutils", "p7zip-full", Java.of(r).package },
        .resolute => &.{ "libicu78", "bind9-dnsutils", "7zip", Java.of(r).package },
    };
}

/// A release's JDK, and where Ubuntu's package puts it. A job there gets it as `JAVA_HOME` and
/// `env_name`, GitHub's name for it (on Arm as well, by its image's list).
pub const Java = struct {
    version: []const u8,
    package: []const u8,
    home: []const u8,
    env_name: []const u8,

    pub fn of(r: ubuntu.Release) Java {
        return switch (r) {
            .noble => comptime make("17"),
            .resolute => comptime make("25"),
        };
    }

    fn make(comptime v: []const u8) Java {
        return .{
            .version = v,
            .package = "openjdk-" ++ v ++ "-jdk-headless",
            .home = "/usr/lib/jvm/java-" ++ v ++ "-openjdk-" ++ switch (@import("builtin").cpu.arch) {
                .aarch64 => "arm64",
                else => "amd64",
            },
            .env_name = "JAVA_HOME_" ++ v ++ "_X64",
        };
    }
};

/// The tools that GitHub's `ubuntu-latest` has and the Ubuntu archive has no current version of,
/// at the versions its image lists (actions/runner-images: Ubuntu2404-Readme.md
/// 20261129.29.1, Ubuntu2604-Readme.md 20261214.36.1).
/// Each is pinned by version and by the SHA-256 of its download, for amd64 and arm64, and the
/// provisioning fails on any other digest. Where each digest was checked:
/// - Node.js: nodejs.org's SHASUMS256.txt, its signature by a release key (nodejs/release-keys).
///   With it `npm`, `npx` and `corepack` (`corepack enable pnpm` gives pnpm).
/// - Yarn 1: the npm registry's tarball, against the registry's sha512 `integrity`. No native
///   code and no dependencies, so unpacked as npm would (`npm i -g`), without asking the registry.
/// - Maven: Maven Central's tarball, the same file as archive.apache.org's, its signature by a key
///   in Maven's KEYS. It runs on the image's JDK (`Java`), or on setup-java's.
/// - The Docker CLI, buildx and Compose: download.docker.com's `docker-ce-cli`,
///   `docker-buildx-plugin` and `docker-compose-plugin` for the release, as Docker's apt repository
///   lists them in Packages, whose hash is in the InRelease signed by Docker's key (9DC8 5822 9FC7 DD38 854A E2D8 8D81 803C 0EBF CD88). The
///   CLI only: the job's Docker API answers it at /var/run/docker.sock (`native/docker_api.zig`).
/// - gh: the GitHub CLI's release tarball, against the release's checksums file.
/// - PowerShell (`shell: pwsh`): its release's tarball, against the release's hashes.sha256.
pub const Tools = struct {
    node: []const u8,
    yarn: []const u8 = "1.22.22",
    maven: []const u8,
    maven_sha: []const u8,
    docker_cli: []const u8,
    /// The CLI's package revision, and buildx's.
    docker_deb: []const u8,
    buildx_deb: []const u8,
    buildx: []const u8 = "0.39.1",
    compose_deb: []const u8,
    compose: []const u8,
    gh: []const u8,
    powershell: []const u8,
    amd64: Digests,
    arm64: Digests,

    const Digests = struct { node: []const u8, cli: []const u8, buildx: []const u8, compose: []const u8, gh: []const u8, pwsh: []const u8 };

    pub fn of(r: ubuntu.Release) Tools {
        return switch (r) {
            .noble => .{
                .node = "22.23.5",
                .maven = "3.10.2",
                .maven_sha = "8ba13121794243e604dbca50439f6ae649ce602675a167129556fd502947b249",
                .docker_cli = "28.0.4",
                .docker_deb = "1~ubuntu.24.04~noble",
                .buildx_deb = "1~ubuntu.24.04~noble",
                .compose_deb = "1~ubuntu.24.04~noble",
                .compose = "2.38.2",
                .gh = "2.106.0",
                .powershell = "7.6.10",
                .amd64 = .{
                    .node = "cdeb8670a0c81f51b4dc4ac61919f9b1ad917b304bf8221eb939570663d240f8",
                    .cli = "b1069d84a0b4d9ecb196df7890e0aa872a738c227403507d0e9cb5aa7ce1568f",
                    .buildx = "a9ecd4ab59dbd52f395d07712a840bc7d145c5f8bec4880d5531e0443aeceba5",
                    .compose = "098185f3421e8e734c1b016934937cf88da4cda5c78b76fe74e7340e26f490a0",
                    .gh = "a476449fa9625413c54a3734eded62e9e480e49f421ff08e7f3b3879c059a033",
                    .pwsh = "e261cabc91c78a9afe8d1e5f24731ab0d38204735ab2ec94b0af55102652e10d",
                },
                .arm64 = .{
                    .node = "2babb9eb5264860d540849f4b064a6fbdebcdc323657d9d382ce23d313fd5e09",
                    .cli = "9f021d54d3337167e2e2928be5bcbcc9226aa7a7c80e7475a1a59ffe6abb964f",
                    .buildx = "e9d8cb9bf7683a576c6ce4469799af65c78eec195bdc23ca3bc219cb3a83b35a",
                    .compose = "a260b04739b43fb5b297023c99c046b279a169e737c2f5873114d0a9dbfc7387",
                    .gh = "5e8a0c51e1a8345f36bd0b8bb88604b6a5388df16f3ab3e3b9b6d794fa223a67",
                    .pwsh = "439432cdecf4418413b9a8f547e3ab4d9b40e8e4258913ec3d15fc92c67a9235",
                },
            },
            .resolute => .{
                .node = "24.24.0",
                .maven = "3.9.15",
                .maven_sha = "36182f85e91128cd5c4608462ac92194e7a30638f65034de66f4e1b00600a6fc",
                .docker_cli = "29.4.2",
                .docker_deb = "2~ubuntu.26.04~resolute",
                .buildx_deb = "1~ubuntu.26.04~resolute",
                .compose_deb = "1~ubuntu.26.04~resolute",
                .compose = "5.1.3",
                .gh = "2.107.0",
                .powershell = "7.6.11",
                .amd64 = .{
                    .node = "e18f625c59096773a08eabc889e41a9b44a265478ca3ad36441b66f8216dde17",
                    .cli = "1b8b6ae143c302702914f0dc1871308b8dc977d5fa4b4dbef27f05ff83877a7d",
                    .buildx = "969bbbb85df032d7a3f79153e009fb42ad1e659fafcc2d15a8f73420bbde78a4",
                    .compose = "6bfa9f56d817bcd9a251aeafcee3ac524ec7b2d083e2a99327a95a82230dca17",
                    .gh = "3ff57ee1d323cf8ccb836f8fa4e59b9490aec0ebf596478e90f2ddd796bbb270",
                    .pwsh = "8c0150127a24e1d2058b725d205fde9c64217934f9ff7bb1b5e14ccc68a2d798",
                },
                .arm64 = .{
                    .node = "1d72b6c0f94bed300f455af7a57c373b1b899cf6768c51176b336a200db5de31",
                    .cli = "a13acad8bed9eb11898833a630c3c56f910eb597b20ae0ce6c5c6f1952b098fe",
                    .buildx = "be64ebeab8719c48135002b5d46c97e40a5e182c9b8471f659598473582a972b",
                    .compose = "1c31674a8c457abf21c84931c8f9ee7928965381049826e57b31fee8ba49662c",
                    .gh = "2aa49071b5cc4665ae6f3af7d513f874fa9a648daf0aa4107f0630444ffbca1f",
                    .pwsh = "92e565d57588b625d3f086b94101bc5b1250cc22d07f50b02b1f7313fee7ebb0",
                },
            },
        };
    }

    /// Each architecture's names and digests, set as shell variables.
    fn arches(comptime t: Tools) []const u8 {
        const S = struct {
            fn set(comptime node_arch: []const u8, comptime d: Digests) []const u8 {
                return "node_arch=" ++ node_arch ++ " node_sha=" ++ d.node ++ " cli_sha=" ++ d.cli ++
                    " buildx_sha=" ++ d.buildx ++ " compose_sha=" ++ d.compose ++ " gh_sha=" ++ d.gh ++ " pwsh_sha=" ++ d.pwsh ++ " ;; ";
            }
        };
        return "case $(dpkg --print-architecture) in " ++
            "amd64) " ++ S.set("x64", t.amd64) ++ "arm64) " ++ S.set("arm64", t.arm64) ++
            "*) echo \"provision: no pinned tools for $(dpkg --print-architecture)\" >&2; exit 1 ;; esac";
    }

    /// Downloads into a directory of its own, each checked before it is unpacked, which is then
    /// removed. Where each goes is where GitHub's image has it: node, npm and yarn under
    /// /usr/local, Maven under /usr/share with `mvn` in /usr/bin, docker and gh in /usr/bin and
    /// buildx and Compose as the CLI's plugins. Node's C headers (`include/`, 65 MB) are left out: node-gyp
    /// downloads them when an addon is built, as it does for a setup-node version without them.
    /// One line of commands joined by `&&`, as the rest of the script: the "provisioned image"
    /// workflow passes it as one build argument, and those are a list of lines.
    fn commands(comptime t: Tools) []const []const u8 {
        const docker_pool = "https://download.docker.com/linux/ubuntu/dists/" ++
            t.docker_deb[std.mem.lastIndexOfScalar(u8, t.docker_deb, '~').? + 1 ..] ++ "/pool/stable/";
        return &.{
            t.arches(),
            "arch=$(dpkg --print-architecture)",
            "tools=$(mktemp -d)",
            "fetch() { curl -fsSL --connect-timeout 20 --retry 3 -o \"$tools/$1\" \"$2\" && echo \"$3  $tools/$1\" | sha256sum -c --quiet -; }",
            "fetch node.tar.xz https://nodejs.org/dist/v" ++ t.node ++ "/node-v" ++ t.node ++ "-linux-$node_arch.tar.xz $node_sha",
            "fetch yarn.tgz https://registry.npmjs.org/yarn/-/yarn-" ++ t.yarn ++
                ".tgz c17d3797fb9a9115bf375e31bfd30058cac6bc9c3b8807a3d8cb2094794b51ca",
            "fetch maven.tar.gz https://repo.maven.apache.org/maven2/org/apache/maven/apache-maven/" ++ t.maven ++ "/apache-maven-" ++ t.maven ++
                "-bin.tar.gz " ++ t.maven_sha,
            "fetch cli.deb " ++ docker_pool ++ "$arch/docker-ce-cli_" ++ t.docker_cli ++ "-" ++ t.docker_deb ++ "_$arch.deb $cli_sha",
            "fetch buildx.deb " ++ docker_pool ++ "$arch/docker-buildx-plugin_" ++ t.buildx ++ "-" ++ t.buildx_deb ++ "_$arch.deb $buildx_sha",
            "fetch compose.deb " ++ docker_pool ++ "$arch/docker-compose-plugin_" ++ t.compose ++ "-" ++ t.compose_deb ++ "_$arch.deb $compose_sha",
            "fetch gh.tar.gz https://github.com/cli/cli/releases/download/v" ++ t.gh ++ "/gh_" ++ t.gh ++ "_linux_$arch.tar.gz $gh_sha",
            // Its names for the architectures are Node's.
            "fetch pwsh.tar.gz https://github.com/PowerShell/PowerShell/releases/download/v" ++ t.powershell ++
                "/powershell-" ++ t.powershell ++ "-linux-$node_arch.tar.gz $pwsh_sha",
            "tar -xJf \"$tools/node.tar.xz\" -C /usr/local --strip-components=1 --no-same-owner",
            "rm -rf /usr/local/include/node /usr/local/share/doc/node /usr/local/CHANGELOG.md /usr/local/README.md /usr/local/LICENSE",
            "mkdir -p /usr/local/lib/node_modules/yarn",
            "tar -xzf \"$tools/yarn.tgz\" -C /usr/local/lib/node_modules/yarn --strip-components=1 --no-same-owner",
            "ln -sf ../lib/node_modules/yarn/bin/yarn.js /usr/local/bin/yarn",
            "ln -sf ../lib/node_modules/yarn/bin/yarn.js /usr/local/bin/yarnpkg",
            "tar -xzf \"$tools/maven.tar.gz\" -C /usr/share --no-same-owner",
            "ln -sf /usr/share/apache-maven-" ++ t.maven ++ "/bin/mvn /usr/bin/mvn",
            "dpkg -i \"$tools/cli.deb\" \"$tools/buildx.deb\" \"$tools/compose.deb\" >/dev/null",
            "tar -xzf \"$tools/gh.tar.gz\" -C \"$tools\" --no-same-owner",
            "install -m 0755 \"$tools\"/gh_*/bin/gh /usr/bin/gh",
            "mkdir -p /opt/microsoft/powershell/7",
            "tar -xzf \"$tools/pwsh.tar.gz\" -C /opt/microsoft/powershell/7 --no-same-owner",
            "chmod 0755 /opt/microsoft/powershell/7/pwsh",
            "ln -sf /opt/microsoft/powershell/7/pwsh /usr/bin/pwsh",
            "rm -rf \"$tools\"",
        };
    }

    pub fn script(comptime t: Tools) []const u8 {
        comptime {
            var out: []const u8 = "";
            for (t.commands(), 0..) |c, n| out = out ++ (if (n == 0) "" else " && ") ++ c;
            return out;
        }
    }
};

const upgrade_packages = "DEBIAN_FRONTEND=noninteractive " ++
    "apt-get upgrade -y -qq --with-new-pkgs --no-install-recommends >/dev/null";

/// `provisionScript` as the runner runs it itself: a package list that cannot be fetched fails it, or
/// the image would lack Ubuntu's fixes and nobody would know. Not in the script, which the published
/// image's tag is a hash of.
pub fn strictly(arena: Allocator, script: []const u8) ![]const u8 {
    const conf = "/etc/apt/apt.conf.d/99zig-runner-strict";
    return std.mem.concat(arena, u8, &.{
        "echo 'APT::Update::Error-Mode \"any\";' > " ++ conf ++ " && ", script, " && rm " ++ conf,
    });
}

/// Brings an image provisioned earlier up to date (`Backend.provision`), or exits with
/// `up_to_date_code`. A package list that cannot be fetched is an error: apt only warns by default,
/// and would then find nothing to upgrade.
pub const update_script = "before=$(dpkg-query -W) && apt-get update -qq -o APT::Update::Error-Mode=any && " ++
    upgrade_packages ++ " && rm -rf /var/lib/apt/lists/* && " ++
    "{ [ \"$before\" != \"$(dpkg-query -W)\" ] || exit " ++ std.fmt.comptimePrint("{d}", .{up_to_date_code}) ++ "; }";
pub const up_to_date_code = 10;

/// The release's packages and tools installed, on its image: the root variant's whole script.
/// The image's own packages are upgraded first: Ubuntu publishes fixes sooner than images with them.
fn installScript(comptime r: ubuntu.Release) []const u8 {
    return "apt-get update -qq && " ++ upgrade_packages ++ " && " ++
        "DEBIAN_FRONTEND=noninteractive " ++
        "apt-get install -y -qq --no-install-recommends " ++ packageList(r) ++
        " >/dev/null && rm -rf /var/lib/apt/lists/* && " ++ Tools.of(r).script();
}

const runner_user_script = " && (id -u " ++ runner_user ++ " >/dev/null 2>&1 || " ++
    "useradd -m -u 1001 -s /bin/bash " ++ runner_user ++ ")" ++
    " && printf '%s\\n' '" ++ runner_user ++ " ALL=(ALL) NOPASSWD:ALL' > " ++
    "/etc/sudoers.d/" ++ runner_user ++ " && chmod 0440 /etc/sudoers.d/" ++ runner_user ++
    " && mkdir -p " ++ work_root ++ " " ++ docker_home ++ runnerCacheDirs() ++
    " && chown -R " ++ runner_user ++ ":" ++ runner_user ++ " /github " ++ runner_home;

/// What a release's image is provisioned with, and with `as_runner` the user that steps run as.
pub fn provisionScript(release: ubuntu.Release, as_runner: bool) []const u8 {
    switch (release) {
        inline else => |r| {
            const install = comptime installScript(r);
            return if (as_runner) install ++ runner_user_script else install;
        },
    }
}

/// The package caches' directories under the user's home, made in advance: a cache mount's
/// missing parents are made as root (`/home/runner/go` for `/home/runner/go/pkg/mod`), and then the
/// user could not create anything next to the mount (setup-go's `~/go/bin`).
fn runnerCacheDirs() []const u8 {
    comptime {
        var out: []const u8 = "";
        for (package_cache_dirs) |d| {
            if (std.mem.startsWith(u8, d.path, "/root/"))
                out = out ++ " " ++ runner_home ++ d.path["/root".len..];
        }
        return out ++ " " ++ runner_home ++ "/.cache/yarn";
    }
}

/// Where package cache `i` is mounted for steps that run as `runner_user`: its directory under the
/// user's home instead of root's.
pub fn runnerCachePath(arena: Allocator, i: usize) ![]const u8 {
    const p = package_cache_dirs[i].path;
    if (std.mem.startsWith(u8, p, "/root/"))
        return std.mem.concat(arena, u8, &.{ runner_home, p["/root".len..] });
    // Yarn's cache is under /usr/local/share for root, in the home directory for anyone else.
    if (std.mem.eql(u8, package_cache_dirs[i].name, "yarn")) return runner_home ++ "/.cache/yarn";
    return p;
}

/// Where Zig's local cache (`.zig-cache`) is mounted with `zig_local_cache`, instead of the workspace,
/// which goes with the job. Whose jobs share the volume is `builtPrefix`'s to say, and
/// Zig locks its cache entries, so jobs running at once share it safely.
pub fn zigLocalCacheDir(as_runner: bool) []const u8 {
    return if (as_runner) runner_home ++ "/.cache/zig-local" else "/root/.cache/zig-local";
}

/// ZIG_LOCAL_CACHE_DIR with `zig_local_cache`: the volume's root, or with a limit
/// (`zig_local_cache_max_mb`) the `current` link into its live generation (`rollZigLocal`). One
/// value for every job either way, so it never changes a step's cache key.
pub fn zigLocalCacheEnv(as_runner: bool, max_mb: u32) []const u8 {
    if (max_mb == 0) return zigLocalCacheDir(as_runner);
    return if (as_runner)
        runner_home ++ "/.cache/zig-local/current"
    else
        "/root/.cache/zig-local/current";
}

/// Keeps Zig's local cache under a limit without ever removing part of one (an `h/` manifest
/// whose `o/` outputs are gone breaks a Zig cache for good): the cache lives in `gen-<N>` and
/// `current` links to it. Past the limit the next job starts `gen-<N+1>` and moves the link
/// (`mv -T`, a rename: atomic); a `mkdir` of the new one decides between two jobs rolling at
/// once. No job's steps follow the link: each sees the generation that was current when it set
/// up, bound at `current` and held until it ends (`volumes.ZigLocal`), so a roll in the middle
/// of a build changes nothing under it (#908). An older generation goes once no job holds it:
/// the runner takes those generations' locks before the script runs and names them in $5. The
/// volume's root from before generations is removed (the runner's restart into this version
/// ended the jobs that used it); a `current` that Zig made as a directory after a failed roll
/// becomes the newest generation in place.
/// Arguments: $1 the volume, $2 the limit in KB, $3 the owner (or empty), $4 a nonce for the
/// temporary link (concurrent jobs' containers have the same PIDs), $5 the generations no job
/// holds, as ` <N> <M> `.
pub const zig_local_roll_script = @embedFile("../embedded/zig-local-roll.sh");

/// A cargo target directory's place in the workspace (`Backend.takeCargoTargets`) as the name of
/// its entry in a slot of the cargo target cache, `/` written `%`; null for a path the cache does
/// not keep. Only plain relative paths are kept: letters, digits, `.`, `-` and `_`, no part that
/// starts with a dot (so no `.`, `..` or `.git`), at most 8 parts and 200 bytes. What a job's
/// workspace holds is the job's choice, and the name comes back as a path the runner makes
/// directories along (`cargoTargetPath`).
pub fn cargoTargetName(arena: Allocator, rel: []const u8) !?[]const u8 {
    if (rel.len == 0 or rel.len > 200) return null;
    var parts: u32 = 0;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| {
        parts += 1;
        if (part.len == 0 or part[0] == '.' or parts > 8) return null;
        for (part) |c|
            if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_')) return null;
    }
    const out = try arena.dupe(u8, rel);
    std.mem.replaceScalar(u8, out, '/', '%');
    return out;
}

/// The workspace path a slot's entry `name` stands for (`cargoTargetName` undone), or null for a
/// name `cargoTargetName` never makes: whatever is in the slot is checked again.
pub fn cargoTargetPath(arena: Allocator, name: []const u8) !?[]const u8 {
    const rel = try arena.dupe(u8, name);
    std.mem.replaceScalar(u8, rel, '%', '/');
    const again = try cargoTargetName(arena, rel) orelse return null;
    if (!std.mem.eql(u8, again, name)) return null;
    return rel;
}

/// Fills the `builtin.zig` volume (`zigBuiltinDir`) with what the seed has in its own `b/`, which
/// the volume's mount hides: the seed's manifests name those files, and without them every job
/// would build Zig's build runner again. Files that are there stay. Arguments: $1 the volume, $2 the
/// seed's `b/`, $3 the owner (or empty).
pub const zig_builtin_seed_script =
    \\cp -an "$2/." "$1/" 2>/dev/null
    \\[ -z "$3" ] || chown -hR "$3" "$1"
    \\exit 0
;

/// Where Zig's global cache keeps the `builtin.zig` it generates for each compilation (`b/`).
/// Zig names these files in the *local* cache's manifests, so with the local cache in a volume and
/// this directory in the job's own container, every job found them gone and recompiled everything
/// the local cache held. It has a volume of its own, in the jobs that keep the local cache
/// (`builtPrefix`): what Zig reads from it is as trusted as the local cache's `o/`.
pub fn zigBuiltinDir(arena: Allocator, as_runner: bool) ![]const u8 {
    for (package_cache_dirs, 0..) |d, i| if (std.mem.eql(u8, d.name, zig_packages)) {
        const path = if (as_runner) try runnerCachePath(arena, i) else d.path;
        return std.mem.concat(arena, u8, &.{ path, "/b" });
    };
    unreachable;
}

/// Where uv's project environment goes with `uv_env_in_cache`: inside its own cache volume, the
/// only place a hardlink from that cache can reach (every mount is its own device, even two of one
/// volume). Keyed by the ref, so jobs on different branches do not reconcile one environment to
/// their own lockfiles in turn, and concurrent jobs on one branch want the same state anyway. Never
/// with step caching (see `uvEnvFor`).
pub fn uvEnvPath(arena: Allocator, cache_path: []const u8, ref: []const u8) ![]const u8 {
    var key: std.ArrayList(u8) = .empty;
    for (if (ref.len > 0) ref else "default") |c| {
        try key.append(
            arena,
            if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_') c else '-',
        );
    }
    const trimmed = std.mem.trim(u8, key.items, "-");
    return std.fmt.allocPrint(
        arena,
        "{s}/zig-runner-envs/{s}",
        .{ cache_path, if (trimmed.len > 0) trimmed else "default" },
    );
}

fn packageList(comptime r: ubuntu.Release) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (provision_packages ++ releasePackages(r), 0..) |p, n| out = out ++ (if (n == 0) "" else " ") ++ p;
        return out;
    }
}

/// What the base container is built from, decided before any query is sent.
const BasePlan = struct {
    job_image: []const u8,
    provision: bool,
    as_runner: bool,
    step_cache: bool,
    ran_marker: []const u8,
    /// The job's `mark_env` value (`JobLog.mark`).
    mark: []const u8,
    /// A `container:` job's own `env:` (`containerEnv`); empty for any other job.
    container_env: []const job_mod.EnvVar = &.{},
};

pub const Base = struct {
    id: []const u8,
    runtime_path: ?[]const u8,
    tool_trees_note: ?[]const u8 = null,
    /// `tool_trees_env`'s value, when the trees were checked (`Exec.tool_trees`).
    tool_trees: ?[]const u8 = null,
};

/// What steps are given: one `DIGEST TREE` line per tree of the tool cache checked in "Set up
/// job", TREE an absolute path (`native/tool_trees.zig`, #228).
pub const tool_trees_env = "ZIG_RUNNER_TOOL_TREES";
const tool_cache_index = for (package_cache_dirs, 0..) |d, i| {
    if (std.mem.eql(u8, d.name, "toolcache")) break i;
} else unreachable;
/// Where the tool cache volume (`toolcache` in `package_cache_dirs`) is mounted in the job's
/// container.
pub const tool_cache_dir = package_cache_dirs[tool_cache_index].path;

/// A `container:` job's own `env:`, evaluated, without the names the job's env sets: those win
/// on GitHub (`docker exec -e` over `docker create -e`), and a secret variable and a plain one of
/// one name would leave which of them a step sees to the order they are set in. Null when it cannot
/// be evaluated (the reason in `ev.diag`).
fn containerEnv(arena: Allocator, ev: *Evaluator, job: job_mod.Job) !?[]const job_mod.EnvVar {
    const jc = job.container orelse return &.{};
    const env = ev.renderEnv(jc.env, try ev.scope(&.{})) catch return null;
    var out: std.ArrayList(job_mod.EnvVar) = .empty;
    for (env) |e| {
        for (ev.job_env.items) |j| {
            if (std.mem.eql(u8, j.name, e.name)) break;
        } else try out.append(arena, e);
    }
    return out.items;
}

/// The job's name as GitHub shows it: its display name, else its key in the workflow, else "job".
fn jobLabel(job: job_mod.Job) []const u8 {
    if (job.display_name.len > 0) return job.display_name;
    return if (job.github.job.len > 0) job.github.job else "job";
}

/// What the job runs in, decided before any step: the image, whether it is provisioned and steps
/// run as the runner user, uv's environment, the package cache volumes, and this job's run marker.
/// On failure the message is in `err_msg` and the caller fails the job with it.
pub fn basePlan(
    arena: Allocator,
    io: std.Io,
    ev: *Evaluator,
    job: job_mod.Job,
    opts: Options,
    step_cache: bool,
    mark: []const u8,
    err_msg: *[]const u8,
) !BasePlan {
    // `container:` replaces the image every step runs in.
    // The default image's bare name (`container: ubuntu:24.04`) is the pinned default.
    const job_image: []const u8 = resolveImage(if (job.container) |jc| (ev.render(
        jc.image,
        try ev.scope(&.{}),
    ) catch "") else opts.image);
    if (job_image.len == 0) {
        err_msg.* = try std.fmt.allocPrint(arena, "container: has no image: {s}", .{ev.diag});
        return error.BaseContainerFailed;
    }
    const container_env = try containerEnv(arena, ev, job) orelse {
        err_msg.* = try std.fmt.allocPrint(
            arena,
            "could not evaluate the container's env: {s}",
            .{ev.diag},
        );
        return error.BaseContainerFailed;
    };
    const provision = opts.provision and ubuntu.Release.of(job_image) != null;
    const ran_marker = opts.test_ran_marker orelse ran: {
        var raw: [12]u8 = undefined;
        io.random(&raw);
        break :ran try arena.dupe(u8, &std.fmt.bytesToHex(raw, .lower));
    };
    return .{
        .container_env = container_env,
        .job_image = job_image,
        .provision = provision,
        .as_runner = provision and opts.step_user == .runner,
        .step_cache = step_cache,
        .ran_marker = ran_marker,
        .mark = mark,
    };
}

/// The job's container (`container:`) with what its `ports:`, `volumes:` and `options:`
/// expressions give put in place, as literals, when any has one: GitHub's runner evaluates them
/// when it creates the container (`EvaluateJobContainer`), in the contexts the image is. What they
/// give is then decided as literal ones are before the job (`Backend.containerUnsupported`, the
/// same function with the same inputs), so a value the native job would refuse as written (a
/// volume at the host's Docker socket, a range of ports, `--privileged`) is refused the same way,
/// by name, before anything is mounted, published or run. A whole list (`ports:
/// ${{ fromJSON(inputs.ports) }}`) evaluates to a list of strings and an entry (`- ${{
/// matrix.port }}`) or `options:` to one string, numbers written as text; anything else, or an
/// expression that fails, fails the job here, naming the field. On failure the reason is in
/// `err_msg`.
pub fn evaluateContainer(
    arena: Allocator,
    ev: *Evaluator,
    job: *job_mod.Job,
    opts: Options,
    err_msg: *[]const u8,
) !void {
    const jc = job.container orelse return;
    if (container_options.evaluated(jc)) return;
    const sc = try ev.scope(&.{});
    var out = jc;
    out.ports = try evaluateList(arena, ev, sc, "ports", jc.ports, jc.ports_expr, err_msg);
    out.ports_expr = null;
    out.volumes = try evaluateList(arena, ev, sc, "volumes", jc.volumes, jc.volumes_expr, err_msg);
    out.volumes_expr = null;
    if (jc.options) |t| out.options = .{ .lit = try evaluateText(arena, ev, sc, "options", t, err_msg) };
    // Fail closed: nothing evaluated is used unless all of it is literal now and decided.
    if (!container_options.evaluated(out)) {
        err_msg.* = "the job container's `ports:`, `volumes:` or `options:` could not be evaluated";
        return error.BaseContainerFailed;
    }
    var decided = job.*;
    decided.container = out;
    const cfg = opts.native orelse {
        err_msg.* = "this job cannot run natively: the job container's evaluated `ports:`, " ++
            "`volumes:` and `options:` cannot be checked without the native backend's settings.";
        return error.BaseContainerFailed;
    };
    if (Backend.containerUnsupported(decided, opts, cfg)) |why| {
        err_msg.* = try std.fmt.allocPrint(arena, "this job cannot run natively: {s} (as its " ++
            "expressions gave it).", .{why});
        return error.BaseContainerFailed;
    }
    job.container = out;
}

/// A job container's `ports:` or `volumes:` as literals: `whole`'s list when the field is one
/// expression, else each entry, an expression's evaluated.
fn evaluateList(
    arena: Allocator,
    ev: *Evaluator,
    sc: expr.Scope,
    comptime field: []const u8,
    list: []const job_mod.Template,
    whole: ?[]const u8,
    err_msg: *[]const u8,
) ![]const job_mod.Template {
    if (whole) |text| {
        const v = expr.evaluate(arena, text, sc) catch |e| return evalFailed(arena, ev, field, e, err_msg);
        const items: []const expr.Value = switch (v) {
            .array => |a| a,
            // As a field left out.
            .null => &.{},
            else => {
                err_msg.* = "the job container's `" ++ field ++ ":` expression gave " ++
                    "something other than a list of strings";
                return error.BaseContainerFailed;
            },
        };
        const out = try arena.alloc(job_mod.Template, items.len);
        for (items, out) |item, *o| o.* = .{ .lit = try scalarText(arena, item) orelse {
            err_msg.* = "the job container's `" ++ field ++ ":` expression gave a list with an " ++
                "entry that is not a string";
            return error.BaseContainerFailed;
        } };
        return out;
    }
    const out = try arena.alloc(job_mod.Template, list.len);
    for (list, out) |t, *o| o.* = .{ .lit = try evaluateText(arena, ev, sc, field, t, err_msg) };
    return out;
}

/// One template's text: a literal as it is, an expression's string (or number, as text).
fn evaluateText(
    arena: Allocator,
    ev: *Evaluator,
    sc: expr.Scope,
    comptime field: []const u8,
    t: job_mod.Template,
    err_msg: *[]const u8,
) ![]const u8 {
    const text = switch (t) {
        .lit => |l| return l,
        .expr => |e| e,
    };
    const v = expr.evaluate(arena, text, sc) catch |e| return evalFailed(arena, ev, field, e, err_msg);
    return try scalarText(arena, v) orelse {
        err_msg.* = "the job container's `" ++ field ++ ":` has an expression that gave no " ++
            "string (a list, an object or null)";
        return error.BaseContainerFailed;
    };
}

fn scalarText(arena: Allocator, v: expr.Value) Allocator.Error!?[]const u8 {
    return switch (v) {
        .string, .number, .boolean => try expr.toStr(arena, v),
        .null, .array, .object => null,
    };
}

fn evalFailed(
    arena: Allocator,
    ev: *Evaluator,
    comptime field: []const u8,
    e: expr.Error,
    err_msg: *[]const u8,
) error{ OutOfMemory, BaseContainerFailed } {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    err_msg.* = try std.fmt.allocPrint(arena, "could not evaluate the job container's `" ++ field ++
        ":`: {s}", .{if (ev.diag.len > 0) ev.diag else @errorName(e)});
    return error.BaseContainerFailed;
}

/// The Exec a job's steps run through, from everything decided before the first step.
pub fn execFor(
    arena: Allocator,
    io: std.Io,
    sh: *JobLog,
    ev: *Evaluator,
    job: *const job_mod.Job,
    opts: Options,
    plan: BasePlan,
    container_id: []const u8,
    secrets: Secrets,
    step_cache: bool,
    native: *Backend,
) !Exec {
    // What the job's env and the container's hold as secret variables.
    var secret_vars: std.StringHashMapUnmanaged(void) = .empty;
    const job_env = try ev.withoutReapplied(ev.job_env.items);
    for ([_][]const job_mod.EnvVar{ job_env, plan.container_env }) |env| for (env) |e| {
        if (containsSecret(job.*, e.value)) try secret_vars.put(arena, e.name, {});
    };
    return .{
        .arena = arena,
        .io = io,
        .sh = sh,
        .ev = ev,
        .job = job,
        .container_id = container_id,
        .secrets = secrets,
        .next_fc = @intCast(job.steps.len + 1),
        .js_runtime = opts.js_runtime,
        .step_cache = step_cache,
        // The native backend's `toolcache` volume, in no layer, so a replayed step that points at a
        // tree there runs again (#229), unless "Set up job" checked a tree that holds it
        // (`Backend.checkToolTrees`).
        .tool_cache = native.cache_plan.tool_cache,
        .enforce_volatile = step_cache and opts.enforce_volatile,
        .event_from_env = step_cache and (try ev.eventJson()).len <= max_event_env,
        .job_secret_env = secret_vars.count() > 0,
        .secret_vars = secret_vars,
        // Per job, not per run: a run's matrix jobs share its id and attempt, and a step that must
        // run in each of them would otherwise be replayed from the first one's result.
        .run_nonce = try std.fmt.allocPrint(
            arena,
            "{s}, job {s}",
            .{ try runNonce(arena, io, ev), plan.ran_marker },
        ),
        .ran_marker = plan.ran_marker,
        .dir_owner = if (plan.as_runner) runner_user else null,
        .execs = try zeroed(arena, u32, logSteps(job.steps.len)),
        .next_log_step = @intCast(job.steps.len + 1),
        .loaded = try nulls(arena, Exec.LoadResult, job.steps.len),
        .pre_state = try emptySlices(arena, job_mod.EnvVar, job.steps.len),
        .summaries = try emptySlices(arena, u8, logSteps(job.steps.len)),
        .job_image = plan.job_image,
        .observer = opts.observer,
        .native = native,
    };
}

/// "Set up job": what GitHub's runner logs before the first step, including fetching every action.
/// As on GitHub, an action that cannot be resolved (even one whose step would be skipped) fails
/// "Set up job" with one error naming them all, and no step runs: that is the Result returned. So
/// does `defaults.run` that cannot be read or evaluated.
pub fn setUpJob(x: *Exec, opts: Options, results: []StepResult) !?Result {
    const arena = x.arena;
    try x.logSetUp(opts);
    if (try evalRunDefaults(x)) |why| return try failSetUp(x, results, why);
    var downloaded: std.StringHashMapUnmanaged(void) = .empty;
    var unresolved: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (x.job.steps, 1..) |step, n| if (step.action == .uses and !step.action.uses.local) {
        const lr = try x.loadFor(@intCast(n), step.action.uses);
        if (lr == .unresolved) try unresolved.put(arena, lr.unresolved, {});
        if (lr != .ok) continue;
        const u = step.action.uses;
        const label = try std.fmt.allocPrint(arena, "{s}/{s}@{s}", .{ u.owner, u.name, u.ref });
        if ((try downloaded.getOrPut(arena, label)).found_existing) continue;
        x.setUpLine(if (lr.ok.sha.len > 0)
            try std.fmt.allocPrint(
                arena,
                "Download action repository '{s}' (SHA:{s})",
                .{ label, lr.ok.sha },
            )
        else
            try std.fmt.allocPrint(arena, "Download action repository '{s}'", .{label}));
    };
    if (unresolved.count() > 0)
        return try failSetUp(x, results, try std.mem.join(arena, ". ", unresolved.keys()));
    const job = x.job;
    x.setUpLine(try std.fmt.allocPrint(arena, "Complete job name: {s}", .{jobLabel(job.*)}));
    return null;
}

/// "Set up job" failed with `why`: logged as its error, and no step runs.
fn failSetUp(x: *Exec, results: []StepResult, why: []const u8) !Result {
    x.sh.errorLine(0, why);
    var failed = try finish(x.arena, x.sh, results, "");
    failed.succeeded = false;
    failed.runner_error = null;
    failed.set_up_failed = true;
    return failed;
}

/// Evaluates `defaults.run` into `Exec.default_shell` and `default_working_directory`, once for
/// the job as GitHub's runner does in "Set up job"; an empty value counts as unset (actions/runner
/// src/Runner.Worker/JobExtension.cs 277-293). Returns why, when it cannot.
fn evalRunDefaults(x: *Exec) !?[]const u8 {
    if (x.job.defaults_error) |why| return why;
    const d = x.job.defaults_run;
    const sc = try x.ev.scope(&.{});
    if (d.shell) |t| {
        const v = x.ev.render(t, sc) catch return try std.fmt.allocPrint(
            x.arena,
            "defaults.run.shell: {s}",
            .{x.ev.diag},
        );
        if (v.len > 0) x.default_shell = v;
    }
    if (d.working_directory) |t| {
        const v = x.ev.render(t, sc) catch return try std.fmt.allocPrint(
            x.arena,
            "defaults.run.working-directory: {s}",
            .{x.ev.diag},
        );
        if (v.len > 0) x.default_working_directory = v;
    }
    return null;
}

fn zeroed(arena: Allocator, comptime T: type, n: usize) ![]T {
    const s = try arena.alloc(T, n);
    @memset(s, 0);
    return s;
}

fn nulls(arena: Allocator, comptime T: type, n: usize) ![]?T {
    const s = try arena.alloc(?T, n);
    @memset(s, null);
    return s;
}

fn emptySlices(arena: Allocator, comptime T: type, n: usize) ![][]const T {
    const s = try arena.alloc([]const T, n);
    @memset(s, &.{});
    return s;
}

/// Linux limits one environment string to 128 KiB; larger payloads are written as a file instead.
pub const max_event_env = 100 * 1024;

/// `<run_id>.<run_attempt>`, or the time when the job has no run id (`--exec-job`).
fn runNonce(arena: Allocator, io: std.Io, ev: *const Evaluator) ![]const u8 {
    const id = ev.githubString("run_id");
    if (id.len > 0)
        return std.fmt.allocPrint(arena, "{s}.{s}", .{ id, ev.githubString("run_attempt") });
    return std.fmt.allocPrint(arena, "t{d}", .{std.Io.Clock.real.now(io).toMilliseconds()});
}

/// Package managers' cache directories (for root, the default images' user), each mounted from its
/// own cache volume. Many tools do not check again what is in theirs, so only jobs that may
/// trust each other share one (see `packageCacheScope`, `sharedPrefix`).
///
/// A `container:` image may put them elsewhere (the golang image's GOPATH is /go), so in a
/// container job a tool with a variable naming its cache directory gets the variable pointing at
/// the volume. The paths stay the default image's: Go keys compiled packages on their source
/// directory, so a module cache at one path everywhere lets every image share the build cache. The
/// container's or the workflow's own value wins (and the tool then works without the volume).
///
/// `tools` are the words that say a job uses one (`cachesUsed`).
pub const package_cache_dirs = [_]struct {
    name: []const u8,
    path: []const u8,
    env: []const u8 = "",
    tools: []const []const u8,
}{
    // RUNNER_TOOL_CACHE: what setup-node, setup-python, setup-go and the like download and unpack,
    // found again by the next job instead of fetched (GitHub's images come with it filled). Any
    // action may install into it, so every job with one mounts it.
    .{
        .name = "toolcache",
        .path = "/opt/hostedtoolcache",
        .tools = &.{ "hostedtoolcache", "runner_tool_cache" },
    },
    .{ .name = "npm", .path = "/root/.npm", .env = "npm_config_cache", .tools = &node_tools },
    .{ .name = "pnpm", .path = "/root/.local/share/pnpm/store", .tools = &.{ "pnpm", "corepack" } },
    .{ .name = "yarn", .path = "/usr/local/share/.cache/yarn", .tools = &.{ "yarn", "corepack" } },
    .{
        .name = "pip",
        .path = "/root/.cache/pip",
        .env = "PIP_CACHE_DIR",
        .tools = &.{ "pip", "pipx", "python" },
    },
    .{ .name = "uv", .path = "/root/.cache/uv", .env = "UV_CACHE_DIR", .tools = &.{ "uv", "uvx" } },
    .{ .name = "go-mod", .path = "/root/go/pkg/mod", .env = "GOMODCACHE", .tools = &go_tools },
    .{ .name = "go-build", .path = "/root/.cache/go-build", .env = "GOCACHE", .tools = &go_tools },
    .{ .name = "cargo-registry", .path = "/root/.cargo/registry", .tools = &rust_tools },
    .{ .name = "cargo-git", .path = "/root/.cargo/git", .tools = &rust_tools },
    .{
        .name = "bun",
        .path = "/root/.bun/install/cache",
        .env = "BUN_INSTALL_CACHE_DIR",
        .tools = &.{ "bun", "bunx" },
    },
    // Zig's global cache, of which only the package tarballs are in the volume (`volumes.plan`).
    // Decided by `usesZig`, as the seed is.
    .{
        .name = zig_packages,
        .path = "/root/.cache/zig",
        .env = "ZIG_GLOBAL_CACHE_DIR",
        .tools = &.{},
    },
    .{
        .name = "gradle",
        .path = "/root/.gradle/caches",
        .tools = &.{ "gradle", "gradlew", "java" },
    },
    .{
        .name = "maven",
        .path = "/root/.m2/repository",
        .tools = &.{ "mvn", "mvnw", "maven", "java" },
    },
    // Not package caches, but state tools rewrite on every run, kept out of the container's
    // filesystem so that what a step leaves there is what it produced.
    // Node's compile cache: V8 code npm and Node write and Node validates, which also lets them
    // start faster. No variable: NODE_COMPILE_CACHE would turn it on for every Node program; this
    // is where Node puts it when a program turns it on. And Go's local telemetry counters.
    .{
        .name = "node-compile-cache",
        .path = "/tmp/node-compile-cache",
        .tools = &(node_tools ++ .{ "pnpm", "yarn", "corepack" }),
    },
    .{ .name = "go-telemetry", .path = "/root/.config/go/telemetry", .tools = &go_tools },
};
/// The name of the `package_cache_dirs` entry that holds Zig's package cache.
pub const zig_packages = "zig-packages";
const node_tools = [_][]const u8{ "npm", "npx", "node", "nodejs" };
const go_tools = [_][]const u8{ "go", "golang", "gofmt" };
const rust_tools = [_][]const u8{ "cargo", "rust", "rustup", "rustc" };

/// Which package caches the job mounts: those whose `tools` a `run:` script or an action's owner or
/// name names as a word (`setup-node`, `python3 -m pip`), and Zig's when `usesZig`. Each mount costs
/// every step time, so a job pays only for those it plausibly uses: a miss there costs a cold
/// cache, the tool filling its directory under the home directory as on a fresh machine. The tool
/// cache is the exception, mounted for every job: it is under /opt, where the step user cannot make
/// it, so a miss there failed the job (v0.22.0: a script file that installs into it, such as
/// zig-runner's install-zig.sh, names it nowhere in the workflow). A step's key holds its mounts,
/// so a job's keys change only when its mounts do.
fn cachesUsed(job: job_mod.Job) [package_cache_dirs.len]bool {
    var used: [package_cache_dirs.len]bool = @splat(false);
    for (job.steps) |st| for (package_cache_dirs, &used) |d, *u| switch (st.action) {
        .script => |s| switch (s.script) {
            inline else => |t| u.* = u.* or namesAny(t, d.tools),
        },
        .uses => |a| u.* = u.* or std.mem.eql(u8, d.name, "toolcache") or
            namesAny(a.owner, d.tools) or namesAny(a.name, d.tools),
        else => {},
    };
    for (package_cache_dirs, &used) |d, *u| {
        if (std.mem.eql(u8, d.name, zig_packages)) u.* = usesZig(job);
        if (std.mem.eql(u8, d.name, "toolcache")) u.* = true;
    }
    return used;
}

/// `cachesUsed`, and in the `repo` scope the cargo registry and git volumes for a job that runs
/// Zig too: Zig's build system runs cargo for a project with Rust in it (zig-runner's own `zr-net`),
/// and the script that does so names neither. Not in `untrusted`: cargo does not check the sources
/// it finds unpacked in the registry again, and `build-zr-net.sh` builds from them offline, so one
/// run of a pull request could plant crate source that its later builds compile. An untrusted Zig
/// job keeps a `CARGO_HOME` of its own in the job's temp directory and downloads and checks every crate.
pub fn cachesUsedIn(job: job_mod.Job, repo_scope: bool) [package_cache_dirs.len]bool {
    var used = cachesUsed(job);
    if (repo_scope and usesZig(job)) for (package_cache_dirs, &used) |d, *u| {
        if (std.mem.startsWith(u8, d.name, "cargo-")) u.* = true;
    };
    return used;
}

/// Whether `text` holds one of `words` as a word of its own, ignoring case: no letter, digit or `_`
/// on either side, except digits after it (`python3`, `pip3`). So `go` is not in `cargo`.
fn namesAny(text: []const u8, words: []const []const u8) bool {
    for (words) |word| {
        var from: usize = 0;
        while (std.ascii.findIgnoreCasePos(text, from, word)) |at| : (from = at + 1) {
            const end = at + word.len;
            const before = at > 0 and
                (std.ascii.isAlphanumeric(text[at - 1]) or text[at - 1] == '_');
            const after = end < text.len and
                (std.ascii.isAlphabetic(text[end]) or text[end] == '_');
            if (!before and !after) return true;
        }
    }
    return false;
}

/// Which volumes the job shares: `repo`, the repository's trusted jobs', only for a job the runner
/// vouches for (`Options.trusted`, `trust.vouches`); every other job gets `untrusted`, so untrusted
/// code cannot plant content in the caches trusted jobs read (GitHub scopes its cache by branch for
/// the same reason). Several of them are not checked again on use (Go's module cache, Zig's local
/// cache, cargo's sources, the tool cache's binaries). It fails closed (#105): it used to give a
/// separate scope only to a pull request whose head repository was named and was another, so a
/// same-repository pull request, a `workflow_run` or `issue_comment` a fork triggered, or a fork's
/// pull request whose repository was deleted all shared `repo`. A fork's code stays apart even on a
/// runner that vouches for its event: an event that can bring in another repository's code
/// (`trust.headRepositoryPath`) must name the job's own as its head's, and one that names none is
/// `untrusted`, as `RUNNER_REFUSE_FORKS` refuses it.
pub fn packageCacheScope(
    arena: Allocator,
    ev: *Evaluator,
    repository: []const u8,
    trusted: bool,
) ![]const u8 {
    if (!trusted) return "untrusted";
    const ctxs = [_]expr.Value.Entry{.{ .key = "github", .value = ev.github }};
    const event_path = trust.headRepositoryPath(ev.job.github.event_name);
    // A pull request's head is looked at whatever the event is called (a forge's comment on one).
    const path = event_path orelse trust.headRepositoryPath("pull_request").?;
    const head = expr.evalString(arena, path, .{ .contexts = &ctxs }) catch "";
    if (head.len == 0) return if (event_path == null) "repo" else "untrusted";
    return if (std.ascii.eqlIgnoreCase(head, repository)) "repo" else "untrusted";
}

/// What starts the names of the volumes that keep what a job in `scope` compiled, or null for a job
/// that leaves them nothing. The merge queue's are nobody's: it must not merge on what a pull request
/// built.
pub fn builtPrefix(arena: Allocator, scope: []const u8, github: job_mod.Github) !?[]const u8 {
    if (std.mem.eql(u8, scope, "repo")) return "";
    const number = pullRequest(github) orelse return null;
    return try std.fmt.allocPrint(arena, "pr-{s}-", .{number});
}

/// What starts the names of every other volume a job in `scope` shares: nothing for the `repo`
/// scope's, and else its pull request, or its event (the merge queue's jobs share with each other).
/// Most tools run what they find in their cache without checking it again.
pub fn sharedPrefix(arena: Allocator, scope: []const u8, github: job_mod.Github) ![]const u8 {
    if (try builtPrefix(arena, scope, github)) |p| return p;
    return std.fmt.allocPrint(arena, "on-{s}-", .{github.event_name});
}

/// The number of the pull request whose code the job's ref is, whatever the event (a review's too),
/// but for `pull_request_target`, which runs the base branch's workflow. The forge writes both.
fn pullRequest(github: job_mod.Github) ?[]const u8 {
    if (std.mem.eql(u8, github.event_name, "pull_request_target")) return null;
    const ref = github.ref;
    const start = "refs/pull/";
    if (!std.mem.startsWith(u8, ref, start)) return null;
    const rest = ref[start.len..];
    const number = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse return null];
    if (number.len == 0) return null;
    for (number) |c| if (!std.ascii.isDigit(c)) return null;
    return number;
}

test "what a job built is kept for the repository's jobs, or for its pull request's" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    for ([_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "repo", "refs/heads/main", "" },
        .{ "repo", "refs/pull/7/merge", "" },
        .{ "untrusted", "refs/pull/7/merge", "pr-7-" },
        .{ "untrusted", "refs/pull/7/head", "pr-7-" },
        .{ "untrusted", "refs/pull/7", null },
        .{ "untrusted", "refs/pull//merge", null },
        .{ "untrusted", "refs/pull/7-zig/merge", null },
        .{ "untrusted", "refs/heads/main", null },
        .{ "untrusted", "refs/heads/refs/pull/7/merge", null },
        .{ "untrusted", "refs/heads/gh-readonly-queue/main/pr-7-abc", null },
        .{ "untrusted", "", null },
    }) |case| {
        const got = try builtPrefix(a.allocator(), case[0], .{ .event_name = "pull_request", .ref = case[1] });
        if (case[2]) |want| try std.testing.expectEqualStrings(want, got orelse "(null)") else try std.testing.expectEqual(null, got);
    }
    for ([_][2][]const u8{
        .{ "pull_request_target", "refs/pull/7/merge" },
        .{ "merge_group", "refs/heads/gh-readonly-queue/main/pr-7-abc" },
        .{ "issue_comment", "refs/heads/main" },
    }) |case| {
        const event = case[0];
        const github: job_mod.Github = .{ .event_name = event, .ref = case[1] };
        try std.testing.expectEqual(null, try builtPrefix(a.allocator(), "untrusted", github));
        try std.testing.expectEqualStrings("", try sharedPrefix(a.allocator(), "repo", github));
        const want = try std.fmt.allocPrint(a.allocator(), "on-{s}-", .{event});
        try std.testing.expectEqualStrings(want, try sharedPrefix(a.allocator(), "untrusted", github));
    }
    for ([_][]const u8{ "pull_request", "pull_request_review", "pull_request_review_comment" }) |event| {
        const pr: job_mod.Github = .{ .event_name = event, .ref = "refs/pull/7/merge" };
        try std.testing.expectEqualStrings("pr-7-", try sharedPrefix(a.allocator(), "untrusted", pr));
    }
}

test "a job shares the repository's volumes only when the code it runs is the repository's own" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const pr_head = "{\"k\":\"pull_request\",\"v\":{\"t\":2,\"d\":[{\"k\":\"head\",\"v\":" ++
        "{\"t\":2,\"d\":[{\"k\":\"repo\",\"v\":{\"t\":2,\"d\":[{\"k\":\"full_name\",\"v\":\"HEAD\"}]}}]}}]}}";
    // A deleted fork's pull request, as GitHub sends it.
    const pr_gone = "{\"k\":\"pull_request\",\"v\":{\"t\":2,\"d\":[{\"k\":\"head\",\"v\":" ++
        "{\"t\":2,\"d\":[{\"k\":\"repo\",\"v\":null}]}}]}}";
    const run_head = "{\"k\":\"workflow_run\",\"v\":{\"t\":2,\"d\":[{\"k\":\"head_repository\",\"v\":" ++
        "{\"t\":2,\"d\":[{\"k\":\"full_name\",\"v\":\"HEAD\"}]}}]}}";
    for ([_]struct { event: []const u8, payload: []const u8, head: []const u8 = "", scope: []const u8 }{
        .{ .event = "push", .payload = "", .scope = "repo" },
        .{ .event = "merge_group", .payload = "", .scope = "repo" },
        .{ .event = "pull_request", .payload = pr_head, .head = "O/r", .scope = "repo" },
        .{ .event = "pull_request", .payload = pr_head, .head = "someone/r", .scope = "untrusted" },
        .{ .event = "pull_request", .payload = pr_gone, .scope = "untrusted" },
        .{ .event = "pull_request_target", .payload = "", .scope = "untrusted" },
        .{ .event = "workflow_run", .payload = run_head, .head = "o/r", .scope = "repo" },
        .{ .event = "workflow_run", .payload = run_head, .head = "someone/r", .scope = "untrusted" },
        .{ .event = "workflow_run", .payload = "", .scope = "untrusted" },
        // An event with no head of its own that carries a fork's pull request.
        .{ .event = "issue_comment", .payload = pr_head, .head = "someone/r", .scope = "untrusted" },
    }) |case| {
        const payload = try std.mem.replaceOwned(u8, arena, case.payload, "HEAD", case.head);
        const text = try std.fmt.allocPrint(arena, "{{\"github\":{{\"t\":2,\"d\":[" ++
            "{{\"k\":\"event\",\"v\":{{\"t\":2,\"d\":[{s}]}}}}]}}}}", .{payload});
        const job: job_mod.Job = .{
            .plan_id = "p",
            .job_id = "j",
            .job_token = "t",
            .check_run_id = 7,
            .secrets = &.{},
            .steps = &.{},
            .github = .{ .repository = "o/r", .event_name = case.event },
            .context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}),
        };
        var ev = try Evaluator.init(arena, &job);
        errdefer std.debug.print("{s}: {s}\n", .{ case.event, payload });
        try std.testing.expectEqualStrings(case.scope, try packageCacheScope(arena, &ev, "o/r", true));
        try std.testing.expectEqualStrings("untrusted", try packageCacheScope(arena, &ev, "o/r", false));
    }
}

// The Zig cache seed (`Options.zig_seeds`): the global cache `zig build --help` leaves on a trivial
// `build.zig`, so no Zig job compiles the build runner (Zig 0.17's "maker") itself: 104 s on one
// core and about 1 GB; a cold `zig build test` of zig-runner went from 146 s to 49 s.
// Zig trusts what it finds in `o/` without checking it, so the seed comes from trusted inputs only:
// the Zig tarball, checked against the pinned sha256 inside the exec, and a `build.zig` the runner
// writes. Nothing a job produced or can write goes in, which is why one seed may go to every
// repository's jobs, `repo` and `untrusted` alike, and what a job adds to it stays in that job
// (`volumes.plan`). The native backend builds it once per store, under the seed's lock
// (`Backend.buildSeed`), and Zig builds it bit for bit the same. Zig keys it on its version, the
// OS and ABI and the CPU model, which the exec's `zig` detects in the default image on the runner's
// host just as a job's does there.

/// The project the seed is built from, outside where Zig is unpacked: Zig names a file in its
/// cache relative to the first of its directories that holds it.
pub const zig_seed_project = "/zig-runner-seed";
pub const zig_seed_build_zig =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    _ = b;
    \\}
    \\
;
/// Where the seed is built.
pub const zig_seed_dir = "/zig-seed";

/// The exec that builds the seed: Zig for the runner's architecture, checked against its pinned
/// sha256 before it runs, then `zig build --help`, and the cache without `tmp/`.
pub fn zigSeedScript(arena: Allocator, seed: config.ZigSeed) ![]const u8 {
    const tree = try std.fmt.allocPrint(
        arena,
        "zig-{s}-linux-{s}",
        .{ @tagName(builtin.cpu.arch), seed.version },
    );
    return std.fmt.allocPrint(
        arena,
        "set -e; cd /tmp; " ++
            "curl -fsSL -o zig.tar.xz {s}; " ++
            "echo '{s}  zig.tar.xz' | sha256sum -c --quiet; tar -xJf zig.tar.xz; cd {s}; " ++
            "ZIG_GLOBAL_CACHE_DIR={s} /tmp/{s}/zig build --help >/dev/null; rm -rf {s}/tmp",
        .{
            try zig_release.tarballUrl(arena, seed.version),
            seed.sha256,
            zig_seed_project,
            zig_seed_dir,
            tree,
            zig_seed_dir,
        },
    );
}

/// Whether a job looks like it runs Zig: a `run:` script or an action that names it
/// (`mlugg/setup-zig`). A miss runs the job unseeded, as before; a false hit costs its Zig volume
/// the seed's 60 MB.
pub fn usesZig(job: job_mod.Job) bool {
    for (job.steps) |st| switch (st.action) {
        .script => |s| switch (s.script) {
            inline else => |t| if (std.ascii.findIgnoreCase(t, "zig") != null) return true,
        },
        .uses => |u| if (std.ascii.findIgnoreCase(u.owner, "zig") != null or
            std.ascii.findIgnoreCase(u.name, "zig") != null) return true,
        else => {},
    };
    return false;
}

test "an image's own packages are upgraded before the runner's are installed" {
    for (std.enums.values(ubuntu.Release)) |r| for ([_]bool{ false, true }) |as_runner| {
        const script = provisionScript(r, as_runner);
        const upgrade = std.mem.indexOf(u8, script, "apt-get upgrade -y").?;
        try std.testing.expect(upgrade > std.mem.indexOf(u8, script, "apt-get update").?);
        try std.testing.expect(upgrade < std.mem.indexOf(u8, script, "apt-get install").?);
    };
}

test "every tool the provision script downloads is checked against a pinned digest, on amd64 and arm64" {
    for (std.enums.values(ubuntu.Release)) |r| switch (r) {
        inline else => |release| try expectPinned(release),
    };
}

fn expectPinned(comptime release: ubuntu.Release) !void {
    const script = comptime Tools.of(release).script();
    const root = provisionScript(release, false);
    const runner = provisionScript(release, true);
    var fetches: usize = 0;
    // One line, as the "provisioned image" workflow needs it.
    try std.testing.expect(std.mem.indexOfScalar(u8, runner, '\n') == null);
    var lines = std.mem.splitSequence(u8, script, " && ");
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "fetch ")) continue;
        fetches += 1;
        // `fetch NAME URL DIGEST`: a digest written out, or an architecture's.
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        _ = words.next();
        _ = words.next().?;
        try std.testing.expect(std.mem.startsWith(u8, words.next().?, "https://"));
        const digest = words.next().?;
        try std.testing.expect(words.next() == null);
        if (std.mem.startsWith(u8, digest, "$")) {
            // Set for both architectures, to 64 hex digits each.
            var buf: [32]u8 = undefined;
            const assign = try std.fmt.bufPrint(&buf, "{s}=", .{digest[1..]});
            for ([_][]const u8{ "amd64) ", "arm64) " }) |arch| {
                const from = std.mem.indexOf(u8, script, arch).?;
                const case = script[from..][0..std.mem.indexOf(u8, script[from..], ";;").?];
                const at = std.mem.indexOf(u8, case, assign).? + assign.len;
                const value = case[at..];
                const hex = value[0 .. std.mem.indexOfScalar(u8, value, ' ') orelse value.len];
                try std.testing.expectEqual(@as(usize, 64), hex.len);
                for (hex) |c| try std.testing.expect(std.ascii.isHex(c));
            }
        } else {
            try std.testing.expectEqual(@as(usize, 64), digest.len);
            for (digest) |c| try std.testing.expect(std.ascii.isHex(c));
        }
    }
    // Node, Yarn, Maven, the Docker CLI, buildx, Compose, gh and PowerShell.
    try std.testing.expectEqual(@as(usize, 8), fetches);
    // In both variants, and before the runner variant's user is made.
    try std.testing.expect(std.mem.indexOf(u8, root, script) != null);
    try std.testing.expect(std.mem.startsWith(u8, runner, root));
}

test "a repo-scope Zig job mounts cargo's crate caches (a Zig build may run cargo), an untrusted one and a plain one do not" {
    const zig = [_]job_mod.Step{testStep("zig build test")};
    const plain = [_]job_mod.Step{testStep("make")};
    const cargo = [_]job_mod.Step{testStep("cargo test")};
    for (package_cache_dirs, 0..) |d, i| {
        if (!std.mem.startsWith(u8, d.name, "cargo-")) continue;
        try std.testing.expect(cachesUsedIn(testJob(&zig), true)[i]);
        try std.testing.expect(!cachesUsedIn(testJob(&zig), false)[i]);
        try std.testing.expect(cachesUsedIn(testJob(&cargo), true)[i]);
        try std.testing.expect(cachesUsedIn(testJob(&cargo), false)[i]);
        try std.testing.expect(!cachesUsedIn(testJob(&plain), true)[i]);
    }
}

test "cargoTargetName: plain relative paths only, and back" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    try std.testing.expectEqualStrings("target", (try cargoTargetName(arena, "target")).?);
    try std.testing.expectEqualStrings("runner%rust%target", (try cargoTargetName(arena, "runner/rust/target")).?);
    try std.testing.expectEqualStrings("runner/rust/target", (try cargoTargetPath(arena, "runner%rust%target")).?);
    for ([_][]const u8{ "", "/target", "target/", "a//target", "../target", "a/../target", ".git/x", "a/.hidden", "a b", "a%b", "a\nb", "1/2/3/4/5/6/7/8/9" }) |bad| {
        try std.testing.expect(try cargoTargetName(arena, bad) == null);
    }
    for ([_][]const u8{ "", "%target", "a%%b", "..", ".x", "a/b", "a\x00" }) |bad| {
        try std.testing.expect(try cargoTargetPath(arena, bad) == null);
    }
}

test "usesZig: a script or an action that names Zig" {
    const uses_setup = usesStep("s", "mlugg", "setup-zig", "v2", &.{});
    const uses_node = usesStep("s", "actions", "setup-node", "v4", &.{});
    try std.testing.expect(usesZig(testJob(&.{testStep("zig build test --summary all")})));
    try std.testing.expect(usesZig(testJob(&.{ testStep("echo hi"), uses_setup })));
    try std.testing.expect(!usesZig(testJob(&.{ testStep("npm ci"), uses_node })));
}

test "cachesUsed: a job mounts the caches of the tools it names, Zig's as usesZig decides, and the tool cache always" {
    const zig_only = cachesUsed(testJob(&.{testStep("zig build test --summary all")}));
    for (package_cache_dirs, zig_only) |d, u| {
        const want = std.mem.eql(u8, d.name, zig_packages) or std.mem.eql(u8, d.name, "toolcache");
        try std.testing.expectEqual(want, u);
    }
    // A script file that installs into the tool cache names it nowhere in the workflow (v0.22.0).
    const nothing = cachesUsed(testJob(&.{testStep(".github/scripts/install-tools.sh")}));
    for (package_cache_dirs, nothing) |d, u| {
        try std.testing.expectEqual(std.mem.eql(u8, d.name, "toolcache"), u);
    }
    // `go` is a word of its own: not in `cargo`, though it is in `setup-go`.
    const cargo = cachesUsed(testJob(&.{testStep("cargo build --release")}));
    for (package_cache_dirs, cargo) |d, u| {
        const want = std.mem.startsWith(u8, d.name, "cargo-") or std.mem.eql(u8, d.name, "toolcache");
        try std.testing.expectEqual(want, u);
    }
    const setup_go = cachesUsed(testJob(&.{usesStep("s", "actions", "setup-go", "v5", &.{})}));
    for (package_cache_dirs, setup_go) |d, u| {
        const go = std.mem.startsWith(u8, d.name, "go-") or std.mem.eql(u8, d.name, "toolcache");
        try std.testing.expectEqual(go, u);
    }
    try std.testing.expect(cachesUsed(testJob(&.{testStep("python3 -m pip install .")}))[4]);
}
