const std = @import("std");

pub fn build(b: *std.Build) void {
    // `zig build test -Dsanitize-thread`: ThreadSanitizer reports data races the tests run into.
    const sanitize_thread = b.option(bool, "sanitize-thread", "Build with ThreadSanitizer") orelse null;
    // musl, as the release is, whatever the machine's libc: the network library is built for musl and
    // two libcs in one process is a crash (zig-modules.sh has the same default). ThreadSanitizer's
    // runtime needs glibc's loader (.github/scripts/test/zig-test.sh), so its builds take glibc.
    const target = b.standardTargetOptions(.{ .default_target = .{ .abi = if (sanitize_thread == true) .gnu else .musl } });
    const optimize = b.standardOptimizeOption(.{});
    // Release builds for deployment drop debug info (`zig build -Doptimize=ReleaseSafe -Dstrip`).
    // The release's binaries are built with it and stripped after, the debug info kept beside them
    // (.github/scripts/build/split-debug.sh): a -Dstrip build is other code, which no debug info fits.
    const strip = b.option(bool, "strip", "Omit debug information") orelse null;
    // A position-independent executable, static still: the kernel loads it at a random address, so
    // its code is not where an exploit of the runner (root on prod, reading untrusted input) knows
    // to find it. On by default, so the release (build-binaries.sh, zig-modules.sh's -fPIE), the
    // image and a developer's build are the same binary; it costs 0-3% on the hot paths
    // (docs/decisions/0025-one-baseline-build.md).
    const pie = b.option(bool, "pie", "Build a position-independent executable (default: true)") orelse true;

    // The build's own version, in every job's "Set up job" and in `--version`. Answering "which
    // binary is on that machine?" by comparing file sizes and timestamps is how an hour went
    // missing once; `git describe` answers it exactly.
    const version = b.createModule(.{ .root_source_file = versionFile(b) });

    const exe = b.addExecutable(.{
        .name = "runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .sanitize_thread = sanitize_thread,
            .imports = &.{
                .{ .name = "build_version", .module = version },
                .{ .name = "service_unit", .module = b.createModule(.{ .root_source_file = b.path("../deploy/zig-runner.service") }) },
            },
        }),
    });
    addLibzstd(exe.root_module);
    addLibzlibng(exe.root_module, target.result.cpu.arch);
    addZrNet(exe.root_module, target.result.cpu.arch, target.result.abi, sanitize_thread == true);
    exe.pie = pie;
    b.installArtifact(exe);
    const hooks_note = hooksNote(b);
    b.getInstallStep().dependOn(hooks_note);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the runner").dependOn(&run_cmd.step);

    // `zig build hotbench -Doptimize=ReleaseSafe -Dstrip`: the hot-path microbenchmarks
    // (.github/tools/hotbench.zig, .github/tools/hotbench.sh), with the vendored C as the runner builds it.
    const hotbench = b.addExecutable(.{
        .name = "hotbench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("../.github/tools/hotbench.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = false,
        }),
    });
    inline for (.{ "expr", "yaml", "glob", "redact", "sha256", "c_alloc" }) |name|
        hotbench.root_module.addAnonymousImport(name, .{ .root_source_file = b.path("src/" ++ name ++ ".zig") });
    addLibzstd(hotbench.root_module);
    addLibzlibng(hotbench.root_module, target.result.cpu.arch);
    hotbench.pie = pie;
    b.step("hotbench", "Build the hot-path microbenchmarks (.github/tools/hotbench.zig)").dependOn(&b.addInstallArtifact(hotbench, .{}).step);

    // `zig build test -Dtest-filter='fuzz: ' -Dfuzz-target=YAML --fuzz=100K`: one fuzz target at a
    // time from a build of them all, as the analysis workflow runs them (.github/scripts/test/zig-fuzz.sh).
    const test_filters = b.option([]const []const u8, "test-filter", "Only the tests whose names contain this") orelse &.{};
    // `-Dllvm`: the tests compiled by LLVM rather than Zig's own x86_64 backend, which instruments
    // no code for the fuzzer (`--fuzz` then fails on an empty coverage file).
    const use_llvm = b.option(bool, "llvm", "Compile the tests with LLVM (needed by --fuzz on x86_64)") orelse null;
    const tests = b.addTest(.{ .root_module = exe.root_module, .filters = test_filters, .use_llvm = use_llvm });
    tests.pie = pie;
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(hooks_note);
    // The tests run in as many processes as the machine has cores (`.github/tools/test_shards.zig`), which
    // the build system's runner, one test at a time, does not. `--fuzz` needs that runner, and so
    // `-Dllvm`, which it needs too, turns this off.
    const shard_tests = b.option(bool, "shard-tests", "Run the tests in several processes (default: unless -Dllvm)") orelse
        (use_llvm != true);
    // `zig build test-compile`: everything `test` compiles, without running it, so that CI can
    // report the memory peak of the compile and of the run apart (.github/scripts/test/memory-peak.sh).
    // `test` after it only runs: its compiles are in the cache.
    const compile_step = b.step("test-compile", "Compile the tests, the runner and the test runner without running them");
    compile_step.dependOn(&tests.step);
    compile_step.dependOn(&exe.step);
    const run_tests = if (shard_tests) run: {
        const shards = b.addExecutable(.{
            .name = "test_shards",
            .root_module = b.createModule(.{
                .root_source_file = b.path("../.github/tools/test_shards.zig"),
                .target = target,
            }),
        });
        compile_step.dependOn(&shards.step);
        const run_shards = b.addRunArtifact(shards);
        run_shards.addArtifactArg(tests);
        break :run run_shards;
    } else b.addRunArtifact(tests);
    // Which tests run depends on the environment (ZIG_TEST_*), which the cache does not see.
    run_tests.has_side_effects = true;
    // The native backend's tests run steps in sandboxes, which the runner binary makes
    // (`native/sandbox.zig`, `zig-runner native-step`): they are told where it is installed.
    // The test runner takes no arguments of ours and the install prefix is not known here, so
    // the binary is copied to a fixed place under the build's cache directory.
    const native_exe = b.addUpdateSourceFiles();
    native_exe.addCopyFileToSource(exe.getEmittedBin(), ".zig-cache/native-step/runner");
    run_tests.step.dependOn(&native_exe.step);
    // Not on the sharding step, which does it itself (.github/tools/test_shards.zig, `child_env`): a variable
    // set here fixes the step's whole environment at configure time, so ZIG_TEST_FULL, PG* and the
    // rest would be those of the first `zig build` after the build script last changed.
    if (!shard_tests) run_tests.setEnvironmentVariable("ZIG_RUNNER_TEST_EXE", ".zig-cache/native-step/runner");
    // One fuzz target of the build's (src/testing/fuzz.zig, `fuzz`). An option and not a variable of the
    // caller's: the line above fixes the run's environment when the build is configured, so a second
    // target's variable would not be seen. It reaches the run alone, so every target shares a compile.
    const fuzz_target = b.option([]const u8, "fuzz-target", "The one fuzz target to run, by its test's name after \"fuzz: \"");
    if (fuzz_target) |name| run_tests.setEnvironmentVariable("ZIG_FUZZ_TARGET", name);
    test_step.dependOn(&run_tests.step);
    // The shard runner's own tests (its leak check): they work in directories of their own.
    const shards_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("../.github/tools/test_shards.zig"),
        .target = target,
    }), .filters = test_filters });
    const run_shards_tests = b.addRunArtifact(shards_tests);
    run_shards_tests.has_side_effects = true;
    test_step.dependOn(&run_shards_tests.step);
    // The runner itself too. Zig compiles only what is reached, and the tests never reach the
    // runner's main loop (`loop.cycle`): a type error there passed `zig build test`, and CI with
    // it, and turned up only when the release image was built.
    test_step.dependOn(&exe.step);
}

/// One line on stderr when this clone's git hooks are off (`.githooks/lib/hooks-note.sh`, silent in
/// CI and outside a checkout): turning them on is a step of its own in every clone, and a build is
/// where a new contributor first looks. It runs every build, a few milliseconds, and nothing is
/// compiled from it, so it costs no cache hit. Where the script is not there (a copy of `runner/`
/// alone), nothing runs.
fn hooksNote(b: *std.Build) *std.Build.Step {
    const note = b.addSystemCommand(&.{ "sh", "-c", "[ ! -f ../.githooks/lib/hooks-note.sh ] || exec bash ../.githooks/lib/hooks-note.sh" });
    note.stdio = .inherit;
    note.has_side_effects = true;
    return &note.step;
}

/// A file holding the version, for `src/version.zig` to `@embedFile`: `v0.2.0-118-g5063ae36`, with
/// `-dirty` when the tree has uncommitted changes — the release it follows, how far past it, and
/// the exact commit.
///
/// Computed when the build *runs*, not when it is configured. `zig build` caches its configuration
/// per set of `-D` options, so a version read while configuring survives HEAD moving: the first
/// version of this produced an aarch64 binary that named the commit before the one it was built
/// from, which is worse than no version at all. `has_side_effects` makes git run every build, and
/// the compilation downstream of it only redo itself when the output actually changes: an
/// `@embedFile` is compared by its bytes (a linked object is not: `addZrNet`).
///
/// `-Dversion=...` skips git, which is how the builds with no history to read get a real version:
/// the release workflow passes the tag, the image build takes a build argument. Where there is
/// neither git nor a flag, the package's version stands in — honest, and visibly not a build.
fn versionFile(b: *std.Build) std.Build.LazyPath {
    if (b.option([]const u8, "version", "The version in the job log and --version")) |v|
        return b.addWriteFiles().add("version", v);
    // Whether git works here is a property of the checkout, not of HEAD, so this probe can be
    // cached with the configuration; what must not be cached is the answer it produces.
    var code: u8 = 0;
    _ = b.runAllowFail(&.{ "git", "rev-parse", "--git-dir" }, &code, .ignore) catch
        return b.addWriteFiles().add("version", @import("build.zig.zon").version);
    const git = b.addSystemCommand(&.{ "git", "describe", "--tags", "--always", "--dirty", "--abbrev=8" });
    git.has_side_effects = true;
    return git.captureStdOut(.{ .basename = "version" });
}

/// libzstd's decompressor (`vendor/zstd`, 1.6.0) for the layer path (`src/native/oci/libzstd.zig`),
/// compiled without a libc, as the runner links none. The files and flags are
/// `.github/scripts/build/zig-modules.sh`'s too: "Binaries (same as zig build)" compares the two builds
/// byte for byte.
///
/// `-fno-sanitize=undefined`: Zig's trapping checks cost libzstd a fifth of its speed. `-O3` and not
/// the optimize mode's, so the two builds and every mode compile it alike. No assembly
/// (`ZSTD_DISABLE_ASM`): the x86_64-only Huffman routine gained nothing measurable, and the same
/// source then builds for aarch64.
fn addLibzstd(module: *std.Build.Module) void {
    const b = module.owner;
    module.addCSourceFiles(.{
        .root = b.path("vendor/zstd"),
        .files = &.{
            "common/debug.c",
            "common/entropy_common.c",
            "common/error_private.c",
            "common/fse_decompress.c",
            "common/xxhash.c",
            "common/zstd_common.c",
            "decompress/huf_decompress.c",
            "decompress/zstd_ddict.c",
            "decompress/zstd_decompress.c",
            "decompress/zstd_decompress_block.c",
        },
        .flags = &.{
            "-O3",
            "-ffreestanding",
            "-fno-sanitize=undefined",
            "-fno-sanitize-coverage=edge,trace-pc-guard,inline-8bit-counters,pc-table,trace-cmp,trace-div,trace-gep",
            "-DDEBUGLEVEL=0",
            "-DZSTD_LEGACY_SUPPORT=0",
            "-DZSTD_DISABLE_ASM",
            "-DXXH_NAMESPACE=ZSTD_",
        },
    });
    module.addIncludePath(b.path("vendor/shim"));
    module.addIncludePath(b.path("vendor/zstd"));
    module.addIncludePath(b.path("vendor/zstd/common"));
}

/// zlib-ng's inflater (`vendor/zlib-ng`, 2.3.3) for gzip layers (`src/native/oci/zlibng.zig`),
/// built like libzstd above (`.github/scripts/build/zig-modules.sh`, `zig_libzlibng_args`, has the same
/// files and flags). Without runtime CPU detection: the SIMD each architecture's baseline has
/// (SSE2, NEON) is compiled in, which a release binary may rely on and which measured 3 times
/// std's inflater; the AVX2 and other newer code zlib-ng would choose at run time is left out
/// (`-DDISABLE_RUNTIME_CPU_DETECTION`, and the files that hold it are not vendored).
fn addLibzlibng(module: *std.Build.Module, arch: std.Target.Cpu.Arch) void {
    const b = module.owner;
    const common: []const []const u8 = &.{
        "adler32.c",
        "crc32_braid_comb.c",
        "crc32.c",
        "functable.c",
        "inflate.c",
        "inftrees.c",
        "zutil.c",
        "arch/generic/adler32_c.c",
        "arch/generic/adler32_fold_c.c",
        "arch/generic/crc32_braid_c.c",
        "arch/generic/crc32_chorba_c.c",
        "arch/generic/crc32_fold_c.c",
    };
    const base_flags: []const []const u8 = &.{
        "-O3",
        "-ffreestanding",
        "-fno-sanitize=undefined",
        "-fno-sanitize-coverage=edge,trace-pc-guard,inline-8bit-counters,pc-table,trace-cmp,trace-div,trace-gep",
        "-DNDEBUG",
        "-DZLIBNG_NATIVE_API",
        "-DDISABLE_RUNTIME_CPU_DETECTION",
        "-DWITH_OPTIM",
        "-DHAVE_ATTRIBUTE_ALIGNED",
        "-DHAVE_BUILTIN_ASSUME_ALIGNED",
        "-DHAVE_BUILTIN_CTZ",
        "-DHAVE_BUILTIN_CTZLL",
        "-DHAVE_VISIBILITY_HIDDEN",
    };
    // What the architecture's files are for, and which of them `functable.c` binds: every file
    // gets the flags, as zlib-ng's own build gives them.
    const flags: []const []const u8, const arch_files: []const []const u8 = switch (arch) {
        .x86_64 => .{
            base_flags ++ &[_][]const u8{ "-DX86_FEATURES", "-DX86_SSE2" },
            &.{ "arch/x86/chunkset_sse2.c", "arch/x86/chorba_sse2.c" },
        },
        .aarch64 => .{
            base_flags ++ &[_][]const u8{ "-DARM_FEATURES", "-DARM_NEON", "-DARM_NEON_HASLD4" },
            &.{ "arch/arm/chunkset_neon.c", "arch/arm/adler32_neon.c" },
        },
        else => @panic("zlib-ng is vendored for x86_64 and aarch64"),
    };
    const root = b.path("vendor/zlib-ng");
    module.addCSourceFiles(.{ .root = root, .files = common, .flags = flags });
    module.addCSourceFiles(.{ .root = root, .files = arch_files, .flags = flags });
    module.addIncludePath(b.path("vendor/zlib-ng"));
}

/// The network library (`rust/zr-net`, docs/decisions/0013-one-network-library-in-rust.md): cargo
/// builds it as a static archive for the target with `zig cc`
/// (`.github/scripts/build/build-zr-net.sh`, which the release runs too), and the module links it.
/// Rust's standard library is built on libc, so this is where the runner starts linking musl (Zig's
/// own), and Rust's unwinder (Zig's bundled libunwind) for the symbols std references even with
/// `panic = "abort"`.
///
/// The step is cached on what the archive is built from, which the script names in a dependency
/// file: the crate's sources (cargo's dep-info), Cargo.toml, Cargo.lock and the scripts. It does not
/// run on every build, as the version's step does, because the compilations after it do not look
/// at an object's bytes: Zig's cache takes a link input whose mtime moved as changed, so an
/// archive copied again with the same bytes relinked the runner and recompiled the tests every
/// time. Not inputs here: the environment (RUSTFLAGS, CARGO_TARGET_DIR), and crates of the
/// registry, which Cargo.lock pins by checksum.
fn addZrNet(module: *std.Build.Module, arch: std.Target.Cpu.Arch, abi: std.Target.Abi, sanitize_thread: bool) void {
    const b = module.owner;
    const cargo = b.addSystemCommand(&.{ "../.github/scripts/build/build-zr-net.sh", @tagName(arch) });
    const archive = cargo.addOutputFileArg("libzr_net.a");
    // Under ThreadSanitizer the archive is built instrumented too (nightly Rust, `-Zsanitizer=thread`).
    cargo.addArg(if (sanitize_thread) "tsan" else if (abi.isMusl()) "musl" else "gnu");
    _ = cargo.addDepFileOutputArg("libzr_net.d");
    module.addObjectFile(archive);
    module.link_libc = true;
    // Zig's own libunwind, never the host's through pkg-config: a host libunwind-dev (Ubuntu's adds
    // -I/usr/include/x86_64-linux-gnu) puts glibc's headers into a musl build, and the vendored C
    // fails to compile (cowbird, 2026-11-19).
    module.linkSystemLibrary("unwind", .{ .use_pkg_config = .no });
}
