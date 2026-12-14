//! CPU-bound microbenchmarks of the runner's hot paths, for comparing builds of the same code
//! (docs/BENCHMARKS.md, "Position-independent executable", "CPU features"): expression evaluation
//! (src/expr.zig), workflow YAML parsing (src/yaml.zig), the hashFiles() glob's walk over an
//! in-memory tree (src/glob.zig), secret masking (src/redact.zig), SHA-256 of a 32 MiB buffer with
//! std's (what a baseline build of std gives) and with the runner's own (src/sha256.zig, what the
//! store and the layer path hash with: the CPU's SHA-2 instructions when it has them), and a
//! layer's decoding with libzstd and zlib-ng (src/native/oci), when given its zstd and gzip files.
//!
//!     zig build hotbench -Doptimize=ReleaseSafe -Dstrip [-Dcpu=...]
//!     zig-out/bin/hotbench <rounds> [--zst layer.tar.zst] [--gz layer.tar.gz] <workflow.yml>...
//!
//! `tools/hotbench.sh` builds several variants and runs them in turn. Each benchmark runs `rounds`
//! timed rounds of a fixed amount of work, after one untimed round, and prints one line per round:
//! `<benchmark>\t<nanoseconds>`. Every result is checked once before timing starts, so a benchmark
//! cannot be measuring an early error.
const std = @import("std");
const expr = @import("expr");
const yaml = @import("yaml");
const redact = @import("redact");
const sha256 = @import("sha256");
const glob = @import("glob");
comptime {
    // `runner_malloc` and its kin, which the vendored C allocates through.
    _ = @import("c_alloc");
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len < 3) {
        std.debug.print("usage: hotbench <rounds> [--zst F] [--gz F] <workflow.yml>...\n", .{});
        return 2;
    }
    const rounds = try std.fmt.parseInt(u32, args[1], 10);
    var workflows: std.ArrayList([]const u8) = .empty;
    var zst: ?[]const u8 = null;
    var gz: ?[]const u8 = null;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const read = struct {
            fn read(io_: std.Io, a: std.mem.Allocator, path: []const u8) ![]const u8 {
                return std.Io.Dir.cwd().readFileAlloc(io_, path, a, .limited(1 << 31));
            }
        }.read;
        if (std.mem.eql(u8, args[i], "--zst") and i + 1 < args.len) {
            i += 1;
            zst = try read(io, gpa, args[i]);
        } else if (std.mem.eql(u8, args[i], "--gz") and i + 1 < args.len) {
            i += 1;
            gz = try read(io, gpa, args[i]);
        } else try workflows.append(gpa, try read(io, gpa, args[i]));
    }

    var out_buf: [4096]u8 = undefined;
    var out_w: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const out = &out_w.interface;
    // A result that cannot be written is said: a benchmark whose numbers vanish is worse than none.
    defer out.flush() catch |err| std.debug.print("hotbench: writing the results: {t}\n", .{err});

    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();

    // The log the masking benchmark writes: the workflows, line by line, 20 times over.
    var log: std.ArrayList(u8) = .empty;
    for (0..20) |_| for (workflows.items) |w| try log.appendSlice(gpa, w);

    const ctx: Ctx = .{
        .arena = &arena_state,
        .contexts = try contexts(gpa),
        .workflows = workflows.items,
        .tree = try Tree.init(gpa),
        .big = try bigBuffer(gpa),
        .masks = try masks(gpa),
        .log = log.items,
        .zst = zst,
        .gz = gz,
    };
    try out.print("# sha256 instructions: {}\n", .{sha256.detect().accelerated});
    inline for (benchmarks) |b| {
        const skip = if (b.needs) |field| @field(ctx, field) == null else false;
        if (!skip) {
            try b.run(ctx, 1); // checks the results, warms caches
            for (0..rounds) |_| {
                const start = std.Io.Clock.awake.now(io);
                try b.run(ctx, b.iterations);
                const ns = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
                try out.print("{s}\t{d}\n", .{ b.name, ns });
            }
        }
    }
    return 0;
}

const Bench = struct {
    name: []const u8,
    iterations: u32,
    run: fn (Ctx, u32) anyerror!void,
    /// The input file it needs (`Ctx`'s field), skipped without.
    needs: ?[]const u8 = null,
};

/// Iterations per round: each round takes roughly 50-200 ms on a laptop.
const benchmarks = [_]Bench{
    .{ .name = "expr", .iterations = 4000, .run = Ctx.evaluate },
    .{ .name = "yaml", .iterations = 200, .run = Ctx.parseYaml },
    .{ .name = "glob", .iterations = 6, .run = Ctx.walkGlob },
    .{ .name = "redact", .iterations = 60, .run = Ctx.mask },
    .{ .name = "sha256-std", .iterations = 1, .run = Ctx.hashStd },
    .{ .name = "sha256-runner", .iterations = 4, .run = Ctx.hashRunner },
    .{ .name = "zstd", .iterations = 1, .run = Ctx.decodeZstd, .needs = "zst" },
    .{ .name = "gzip", .iterations = 1, .run = Ctx.decodeGzip, .needs = "gz" },
};

const Ctx = struct {
    arena: *std.heap.ArenaAllocator,
    contexts: []const expr.Value.Entry,
    workflows: []const []const u8,
    tree: Tree,
    big: []const u8,
    masks: redact.Set,
    log: []const u8,
    zst: ?[]const u8,
    gz: ?[]const u8,

    fn evaluate(c: Ctx, n: u32) !void {
        for (0..n) |_| {
            defer _ = c.arena.reset(.retain_capacity);
            const a = c.arena.allocator();
            var diag: []const u8 = "";
            const scope: expr.Scope = .{ .contexts = c.contexts, .diag = &diag };
            for (expressions) |e| {
                const v = expr.evaluate(a, e.text, scope) catch |err| {
                    std.debug.print("{s}: {s} ({s})\n", .{ e.text, @errorName(err), diag });
                    return err;
                };
                const got = try expr.toStr(a, v);
                if (!std.mem.eql(u8, got, e.want)) {
                    std.debug.print("{s}: {s}, not {s}\n", .{ e.text, got, e.want });
                    return error.WrongResult;
                }
            }
            const s = try expr.interpolate(a, "zig-${{ runner.os }}-${{ matrix.zig }}-${{ github.sha }}", scope);
            std.mem.doNotOptimizeAway(s.ptr);
        }
    }

    fn parseYaml(c: Ctx, n: u32) !void {
        for (0..n) |_| {
            for (c.workflows) |w| {
                defer _ = c.arena.reset(.retain_capacity);
                var diag: yaml.Diag = .{};
                const node = yaml.parse(c.arena.allocator(), w, &diag) catch |err| {
                    std.debug.print("yaml: {s} at line {d}: {s}\n", .{ @errorName(err), diag.line, diag.message });
                    return err;
                };
                std.mem.doNotOptimizeAway(&node);
            }
        }
    }

    fn walkGlob(c: Ctx, n: u32) !void {
        for (0..n) |_| {
            defer _ = c.arena.reset(.retain_capacity);
            const a = c.arena.allocator();
            const args = [_][]const u8{"**/package-lock.json\n**/*.zig\n!**/node_modules/**\nbuild.zig.zon"};
            const parsed = switch (try glob.parse(a, &args, Tree.ws, "/root")) {
                .ok => |p| p,
                .invalid => |why| {
                    std.debug.print("glob: {s}\n", .{why});
                    return error.WrongResult;
                },
            };
            var why: []const u8 = "";
            var tree = c.tree;
            switch (try glob.walk(a, tree.fs(), parsed.patterns, parsed.follow, Tree.ws, &why)) {
                .files => |files| if (files.len != Tree.matching) {
                    std.debug.print("glob: {d} files, not {d}\n", .{ files.len, Tree.matching });
                    return error.WrongResult;
                },
                .failed => |f| {
                    std.debug.print("glob: {s}\n", .{f});
                    return error.WrongResult;
                },
            }
        }
    }

    fn hashStd(c: Ctx, n: u32) !void {
        for (0..n) |_| {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(c.big, &digest, .{});
            std.mem.doNotOptimizeAway(&digest);
        }
    }

    fn hashRunner(c: Ctx, n: u32) !void {
        for (0..n) |_| {
            var digest: [32]u8 = undefined;
            sha256.Sha256.hash(c.big, &digest, .{});
            std.mem.doNotOptimizeAway(&digest);
        }
    }

    fn mask(c: Ctx, n: u32) !void {
        var sink: std.Io.Writer.Discarding = .init(&.{});
        for (0..n) |_| {
            var lines = std.mem.splitScalar(u8, c.log, '\n');
            while (lines.next()) |line| try c.masks.write(&sink.writer, line);
        }
        if (sink.fullCount() < c.log.len / 2) return error.WrongResult;
    }

    /// Decodes the whole layer to nothing, through the reader the layer path uses.
    fn decodeZstd(c: Ctx, n: u32) !void {
        for (0..n) |_| {
            // libzstd's calls as `libzstd.zig` makes them, without its reader: that file and
            // `zlibng.zig` import the layer code for their tests, and with it most of the runner.
            const dctx = ZSTD_createDCtx() orelse return error.OutOfMemory;
            defer _ = ZSTD_freeDCtx(dctx);
            var out_buf: [128 * 1024]u8 = undefined;
            var in: ZstdBuffer = .{ .ptr = @constCast(c.zst.?.ptr), .size = c.zst.?.len, .pos = 0 };
            var total: usize = 0;
            while (true) {
                var out: ZstdBuffer = .{ .ptr = &out_buf, .size = out_buf.len, .pos = 0 };
                const code = ZSTD_decompressStream(dctx, &out, &in);
                if (ZSTD_isError(code) != 0) return error.WrongResult;
                total += out.pos;
                if (code == 0 and in.pos == in.size) break;
                if (out.pos == 0 and in.pos == in.size) return error.WrongResult;
            }
            if (total == 0) return error.WrongResult;
        }
    }

    fn decodeGzip(c: Ctx, n: u32) !void {
        for (0..n) |_| {
            var z: ZStream = .{};
            if (zng_inflateInit2(&z, 15 + 16) != 0) return error.OutOfMemory;
            defer _ = zng_inflateEnd(&z);
            var out_buf: [128 * 1024]u8 = undefined;
            var rest = c.gz.?;
            var total: usize = 0;
            while (true) {
                const given: u32 = @intCast(@min(rest.len, 64 * 1024));
                z.next_in = rest.ptr;
                z.avail_in = given;
                z.next_out = &out_buf;
                z.avail_out = out_buf.len;
                const code = zng_inflate(&z, 0);
                rest = rest[given - z.avail_in ..];
                total += out_buf.len - z.avail_out;
                if (code == 1) break; // Z_STREAM_END
                if (code != 0 and code != -5) return error.WrongResult;
                if (rest.len == 0 and z.avail_out == out_buf.len) return error.WrongResult;
            }
            if (total == 0) return error.WrongResult;
        }
    }
};

const ZstdBuffer = extern struct { ptr: ?*anyopaque, size: usize, pos: usize };
extern fn ZSTD_createDCtx() ?*anyopaque;
extern fn ZSTD_freeDCtx(ctx: ?*anyopaque) usize;
extern fn ZSTD_decompressStream(ctx: *anyopaque, out: *ZstdBuffer, in: *ZstdBuffer) usize;
extern fn ZSTD_isError(code: usize) c_uint;

/// zlib-ng's `zng_stream`, as `zlibng.zig` declares it.
const ZStream = extern struct {
    next_in: ?[*]const u8 = null,
    avail_in: u32 = 0,
    total_in: usize = 0,
    next_out: ?[*]u8 = null,
    avail_out: u32 = 0,
    total_out: usize = 0,
    msg: ?[*:0]const u8 = null,
    state: ?*anyopaque = null,
    zalloc: ?*anyopaque = null,
    zfree: ?*anyopaque = null,
    opaque_: ?*anyopaque = null,
    data_type: c_int = 0,
    adler: u32 = 0,
    reserved: c_ulong = 0,
};
extern fn zng_inflateInit2(strm: *ZStream, window_bits: i32) i32;
extern fn zng_inflate(strm: *ZStream, flush: i32) i32;
extern fn zng_inflateEnd(strm: *ZStream) i32;

/// 20 random 40-byte secrets in every form the runner masks (`redact.expand`), none in the log.
fn masks(gpa: std.mem.Allocator) !redact.Set {
    var prng: std.Random.DefaultPrng = .init(42);
    var plain: [20][]const u8 = undefined;
    for (&plain) |*p| {
        const secret = try gpa.alloc(u8, 40);
        const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
        for (secret) |*ch| ch.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        p.* = secret;
    }
    var set: redact.Set = .{};
    for (try redact.expand(gpa, &plain)) |s| try set.add(gpa, s);
    return set;
}

// --- expressions ---

const Case = struct { text: []const u8, want: []const u8 };

/// What workflows' `if:`s, `runs-on:`s and `with:`s commonly hold.
const expressions = [_]Case{
    .{ .text = "github.event_name == 'push' && startsWith(github.ref, 'refs/tags/')", .want = "false" },
    .{ .text = "contains(github.event.pull_request.labels.*.name, 'ci:full')", .want = "true" },
    .{ .text = "github.event.pull_request.base.sha || github.event.merge_group.base_sha", .want = "1111111111111111111111111111111111111111" },
    .{ .text = "format('{0}-{1}-{2}', runner.os, matrix.zig, matrix.target)", .want = "Linux-0.17.0-x86_64-linux-musl" },
    .{ .text = "fromJSON(env.MATRIX).include[1].os", .want = "ubuntu-26.04-arm" },
    .{ .text = "join(github.event.commits.*.message, ', ')", .want = "one, two, three" },
    .{ .text = "steps.scope.outputs.run == 'true' && !cancelled()", .want = "true" },
    .{ .text = "toJSON(matrix)", .want = "{\n  \"zig\": \"0.17.0\",\n  \"target\": \"x86_64-linux-musl\"\n}" },
    .{ .text = "github.event_name == 'pull_request' && github.event.pull_request.head.repo.fork == false", .want = "true" },
    .{ .text = "endsWith(github.repository, '/zig-runner') && (github.run_attempt > 1 || env.FORCE == 'yes')", .want = "true" },
};

fn contexts(gpa: std.mem.Allocator) ![]const expr.Value.Entry {
    const json =
        \\{"github": {"event_name": "pull_request", "ref": "refs/pull/281/merge", "repository": "Open-Blue/zig-runner",
        \\   "sha": "0123456789abcdef0123456789abcdef01234567", "run_attempt": 2,
        \\   "event": {"pull_request": {"number": 281, "base": {"sha": "1111111111111111111111111111111111111111"},
        \\     "head": {"repo": {"fork": false}},
        \\     "labels": [{"name": "packaging"}, {"name": "ci:full"}, {"name": "security"}]},
        \\     "commits": [{"message": "one"}, {"message": "two"}, {"message": "three"}]}},
        \\ "runner": {"os": "Linux", "arch": "X64", "temp": "/tmp/runner"},
        \\ "matrix": {"zig": "0.17.0", "target": "x86_64-linux-musl"},
        \\ "env": {"FORCE": "no", "MATRIX": "{\"include\": [{\"os\": \"ubuntu-26.04\"}, {\"os\": \"ubuntu-26.04-arm\"}]}"},
        \\ "steps": {"scope": {"outputs": {"run": "true"}, "outcome": "success", "conclusion": "success"}}}
    ;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, gpa, json, .{});
    return (try expr.fromJsonValue(gpa, parsed)).object;
}

// --- the glob's tree ---

/// A workspace like a JavaScript and Zig monorepo's: `packages` packages, each with a lockfile, a
/// src/ of Zig files and a node_modules/ the patterns exclude.
const Tree = struct {
    dirs: std.StringHashMapUnmanaged([]const []const u8),

    const ws = "/ws";
    const packages = 40;
    const zig_files = 12;
    const modules = 30;
    /// Each package's lockfile and Zig files, and the root's build.zig.zon.
    const matching = packages * (1 + zig_files) + 1;

    fn init(gpa: std.mem.Allocator) !Tree {
        var t: Tree = .{ .dirs = .empty };
        var root: std.ArrayList([]const u8) = .empty;
        try root.appendSlice(gpa, &.{ "build.zig.zon", "README.md", "packages" });
        try t.dirs.put(gpa, ws, root.items);
        var pkgs: std.ArrayList([]const u8) = .empty;
        for (0..packages) |p| {
            const name = try std.fmt.allocPrint(gpa, "pkg{d}", .{p});
            try pkgs.append(gpa, name);
            const dir = try std.fmt.allocPrint(gpa, ws ++ "/packages/{s}", .{name});
            try t.dirs.put(gpa, dir, &.{ "package-lock.json", "package.json", "src", "node_modules" });
            var src: std.ArrayList([]const u8) = .empty;
            for (0..zig_files) |f| try src.append(gpa, try std.fmt.allocPrint(gpa, "file{d}.zig", .{f}));
            try src.append(gpa, "notes.txt");
            try t.dirs.put(gpa, try std.fmt.allocPrint(gpa, "{s}/src", .{dir}), src.items);
            var nm: std.ArrayList([]const u8) = .empty;
            for (0..modules) |m| {
                const mod = try std.fmt.allocPrint(gpa, "mod{d}", .{m});
                try nm.append(gpa, mod);
                try t.dirs.put(gpa, try std.fmt.allocPrint(gpa, "{s}/node_modules/{s}", .{ dir, mod }), &.{ "package.json", "index.js", "lib.zig" });
            }
            try t.dirs.put(gpa, try std.fmt.allocPrint(gpa, "{s}/node_modules", .{dir}), nm.items);
        }
        try t.dirs.put(gpa, ws ++ "/packages", pkgs.items);
        return t;
    }

    fn fs(t: *Tree) glob.Fs {
        return .{ .ptr = t, .vtable = &.{ .stat = stat, .list = list, .realpath = null } };
    }

    fn stat(ptr: *anyopaque, arena: std.mem.Allocator, paths: []const []const u8, follow: bool) glob.Fs.Error![]const glob.Kind {
        _ = follow;
        const t: *Tree = @ptrCast(@alignCast(ptr));
        const kinds = try arena.alloc(glob.Kind, paths.len);
        for (paths, kinds) |p, *k| k.* = if (t.dirs.contains(p)) .directory else .file;
        return kinds;
    }

    fn list(ptr: *anyopaque, arena: std.mem.Allocator, dirs: []const []const u8) glob.Fs.Error![]const []const []const u8 {
        const t: *Tree = @ptrCast(@alignCast(ptr));
        const out = try arena.alloc([]const []const u8, dirs.len);
        for (dirs, out) |d, *o| o.* = t.dirs.get(d) orelse &.{};
        return out;
    }
};

fn bigBuffer(gpa: std.mem.Allocator) ![]const u8 {
    const buf = try gpa.alloc(u8, 32 << 20);
    var rng: std.Random.DefaultPrng = .init(0x5eed);
    rng.random().bytes(buf);
    return buf;
}
